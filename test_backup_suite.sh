#!/bin/bash
# Testsuite für backup_full_db_files_zip.sh: Datenbank-Dump, Wiederherstellung, Selbstprüfung,
# Projekt-Erkennung, Sperren, Datei-Sicherung sowie SFTP-/rsync-Übertragung.
#
# Die Datenbank-Tests legen eine eigene Testdatenbank an, sichern sie mit jedem Dump-Verfahren
# (mysqldump/mariadb-dump, PHP mysqli, PHP PDO), spielen das Backup über die Restore-Funktion des
# Skripts wieder ein und vergleichen anschließend Prüfsummen. Nur so fällt ein Dump auf, der
# "plausibel aussieht", sich aber nicht wiederherstellen lässt.
#
# Zugangsdaten der Test-Datenbank (Standard: root/root auf localhost), bei Bedarf überschreiben:
#   TEST_DB_HOST=localhost TEST_DB_USER=root TEST_DB_PASSWORD=root ./test_backup_suite.sh
#   TEST_DB_HOST=127.0.0.1:3307   (Port)      TEST_DB_HOST=localhost:/pfad/mysql.sock   (Socket)
#   MAMP (macOS):  TEST_DB_HOST=127.0.0.1:8889  oder  TEST_DB_HOST=localhost:/Applications/MAMP/tmp/mysql/mysql.sock
# Es wird ausschließlich die eigens angelegte Datenbank "backuptest_<pid>" (und "..._b") verwendet und am Ende gelöscht.
#
# Die SFTP-/rsync-Tests starten einen eigenen, privaten sshd auf 127.0.0.1 (ohne root-Rechte, nur
# Key-Login des aktuellen Benutzers). Fehlt sshd/sftp, werden diese Tests übersprungen.
#
# Hinweis: Das Hauptskript ist nicht für "set -u" geschrieben. Wird es hier in einer Subshell eingebunden,
# steht davor immer "set +u" (unter Bash 3.2 auf macOS bricht "set -u" sonst bei leeren Arrays ab).
#
# Aufruf einzelner Tests:  ./test_backup_suite.sh <teil-des-testnamens> [...]
# Exit-Code: 0 = alle ausgeführten Tests bestanden, 1 = mindestens ein Test fehlgeschlagen

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAIN_SCRIPT="$SCRIPT_DIR/backup_full_db_files_zip.sh"

TEST_DB_HOST="${TEST_DB_HOST:-localhost}"
TEST_DB_USER="${TEST_DB_USER:-root}"
TEST_DB_PASSWORD="${TEST_DB_PASSWORD-root}"
TEST_DB_NAME="backuptest_$$"
# Datenbankbenutzer mit wenigen Rechten (für Tests zu fehlenden Rechten), wird am Ende gelöscht
TEST_ARM_USER="bt_arm_$$"
TEST_ARM_PASSWORD="arm-$$-Passwort"

TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/backup_suite_test.XXXXXX")"
TEST_TMP="$(cd "$TEST_TMP" && pwd -P)"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
FAILED_TESTS=()
SKIPPED_TESTS=()
ONLY_FILTERS=("$@")

SSHD_PID=""
SSHD_PORT=""
SSHD_DIR="$TEST_TMP/sshd"
SSH_TEST_USER="$(id -un)"

echo "======================================"
echo "Starte Testsuite für Backup, Restore und Übertragung"
echo "Arbeitsverzeichnis: $TEST_TMP"
echo "======================================"

# ---------------------------------------------------------------------------
# Hilfsfunktionen
# ---------------------------------------------------------------------------

MYSQL_CLIENT="$(command -v mysql 2>/dev/null || command -v mariadb 2>/dev/null || true)"
if [ -z "$MYSQL_CLIENT" ]; then
    # Übliche Sonderpfade (z. B. MAMP oder Homebrew auf macOS), falls der Client nicht im Suchpfad liegt
    for client_candidate in /Applications/MAMP/Library/bin/mysql /Applications/MAMP/Library/bin/mysql80/bin/mysql /Applications/MAMP/Library/bin/mysql57/bin/mysql /opt/homebrew/bin/mysql /opt/homebrew/opt/mysql-client/bin/mysql /usr/local/bin/mysql /usr/local/mysql/bin/mysql; do
        if [ -x "$client_candidate" ]; then
            MYSQL_CLIENT="$client_candidate"
            # Auch das Backup-Skript (Restore, mysqldump) soll die Werkzeuge aus diesem Ordner finden
            PATH="$(dirname "$client_candidate"):$PATH"
            export PATH
            break
        fi
    done
fi
DB_AVAILABLE="false"
DB_CLIENT_ARGS=()

# Zerlegt TEST_DB_HOST wie das Skript selbst (Host, Host:Port, Host:/Socket)
setup_db_client_args() {
    local raw="$TEST_DB_HOST"
    local host="$raw" rest=""
    DB_CLIENT_ARGS=()
    if [[ "$raw" == *:* ]]; then
        host="${raw%%:*}"
        rest="${raw#*:}"
    fi
    [ -z "$host" ] && host="localhost"
    DB_CLIENT_ARGS+=("-h$host")
    if [[ "$rest" == /* ]]; then
        DB_CLIENT_ARGS+=("-S$rest")
    elif [[ "$rest" =~ ^[0-9]+$ ]]; then
        DB_CLIENT_ARGS+=("-P$rest")
    fi
    DB_CLIENT_ARGS+=("-u$TEST_DB_USER")
}

sql() {
    # sql <datenbank|""> <statement>
    local db="$1"
    shift
    if [ -n "$db" ]; then
        MYSQL_PWD="$TEST_DB_PASSWORD" "$MYSQL_CLIENT" "${DB_CLIENT_ARGS[@]}" --default-character-set=utf8mb4 -N -B "$db" -e "$*"
    else
        MYSQL_PWD="$TEST_DB_PASSWORD" "$MYSQL_CLIENT" "${DB_CLIENT_ARGS[@]}" --default-character-set=utf8mb4 -N -B -e "$*"
    fi
}

cleanup() {
    if [ "$DB_AVAILABLE" = "true" ]; then
        sql "" "DROP DATABASE IF EXISTS \`$TEST_DB_NAME\`; DROP DATABASE IF EXISTS \`${TEST_DB_NAME}_b\`;" >/dev/null 2>&1 || true
        sql "" "DROP USER IF EXISTS '$TEST_ARM_USER'@'localhost'; DROP USER IF EXISTS '$TEST_ARM_USER'@'%';" >/dev/null 2>&1 || true
    fi
    if [ -n "$SSHD_PID" ]; then
        kill "$SSHD_PID" >/dev/null 2>&1 || true
    fi
    if [ -n "$SSHD_PORT" ] && command -v ssh-keygen >/dev/null 2>&1; then
        ssh-keygen -R "[127.0.0.1]:$SSHD_PORT" >/dev/null 2>&1 || true
    fi
    rm -rf "$TEST_TMP"
}
trap cleanup EXIT

fail() {
    echo "    FEHLER: $*" >&2
    return 1
}

# run_test <name> <funktion>
run_test() {
    local name="$1"
    local fn="$2"
    if [ "${#ONLY_FILTERS[@]}" -gt 0 ]; then
        local matched="false" flt
        for flt in "${ONLY_FILTERS[@]}"; do
            [[ "$name" == *"$flt"* || "$fn" == *"$flt"* ]] && matched="true"
        done
        [ "$matched" = "true" ] || return 0
    fi
    printf '[%s] %s ... ' "$fn" "$name"
    local out rc=0
    out="$( "$fn" 2>&1 )" || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "OK"
        PASS_COUNT=$((PASS_COUNT + 1))
    elif [ "$rc" -eq 77 ]; then
        local skip_reason
        skip_reason="$(printf '%s\n' "$out" | tail -n 1)"
        echo "ÜBERSPRUNGEN ($skip_reason)"
        SKIP_COUNT=$((SKIP_COUNT + 1))
        SKIPPED_TESTS+=("$fn: $skip_reason")
    else
        echo "FEHLGESCHLAGEN"
        printf '%s\n' "$out" | tail -n 25 | sed 's/^/      /'
        FAIL_COUNT=$((FAIL_COUNT + 1))
        FAILED_TESTS+=("$fn: $name")
    fi
}

skip() {
    echo "$*"
    return 77
}

need_db() {
    [ "$DB_AVAILABLE" = "true" ] || skip "keine Test-Datenbank erreichbar ($TEST_DB_USER@$TEST_DB_HOST)"
}

need_php() {
    command -v php >/dev/null 2>&1 || skip "php nicht installiert"
}

# Legt ein isoliertes Skriptverzeichnis an und gibt dessen Pfad aus
new_workdir() {
    local dir="$TEST_TMP/$1"
    mkdir -p "$dir"
    cp "$MAIN_SCRIPT" "$dir/backup_full_db_files_zip.sh"
    chmod +x "$dir/backup_full_db_files_zip.sh"
    echo "$dir"
}

# Schreibt eine Projekt-Konfiguration; zusätzliche Zeilen werden über stdin angehängt
write_env() {
    local dir="$1"
    local project="$2"
    cat > "$dir/.env.$project" <<EOF
PROJECT_NAME='$project'
PROJEKT_BASIS_DATEINAME='$project'
DEFAULT_SCOPE='alles'
RETENTION_MODE='aus'
EOF
    cat >> "$dir/.env.$project"
    chmod 600 "$dir/.env.$project"
}

db_env_lines() {
    # db_env_lines [host] [dbname]
    local host="${1:-$TEST_DB_HOST}"
    local dbname="${2:-$TEST_DB_NAME}"
    cat <<EOF
DB_COUNT='1'
DB_1_HOST='$host'
DB_1_NAME='$dbname'
DB_1_USER='$TEST_DB_USER'
DB_1_PASSWORD='$TEST_DB_PASSWORD'
EOF
}

# Erzeugt die Testdatenbank mit bewusst "schwierigen" Inhalten
create_test_database() {
    local dbname="${1:-$TEST_DB_NAME}"
    sql "" "DROP DATABASE IF EXISTS \`$dbname\`; CREATE DATABASE \`$dbname\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;" || return 1
    sql "$dbname" "
        CREATE TABLE a_grosse_zeile (id INT PRIMARY KEY, inhalt LONGTEXT) ENGINE=InnoDB;
        INSERT INTO a_grosse_zeile VALUES (1, REPEAT('Lorem ipsum dolor sit amet. ', 15000));

        CREATE TABLE wp_options (
            option_id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
            option_name VARCHAR(191) NOT NULL DEFAULT '',
            option_value LONGTEXT NOT NULL,
            autoload VARCHAR(20) NOT NULL DEFAULT 'yes',
            UNIQUE KEY option_name (option_name)
        ) ENGINE=InnoDB;
        INSERT INTO wp_options (option_name, option_value) VALUES
            ('siteurl', 'https://example.test'),
            ('hochkomma', 'It''s a \"Test\" mit ''einfachen'' und \"doppelten\" Anführungszeichen'),
            ('backslash', 'C:\\\\Pfad\\\\zur\\\\Datei und ein \\\\n ohne Umbruch'),
            ('umlaute', 'Größe, Maß, Übermut – „Zitat“ und Emoji 🚀🎉'),
            ('mehrzeilig', 'Zeile 1\nZeile 2\r\nZeile 3\tTab'),
            ('serialisiert', 'a:2:{s:3:\"key\";s:5:\"value\";s:4:\"list\";a:1:{i:0;s:1:\"x\";}}'),
            ('definer_text', 'Dieser Text enthält DEFINER=admin@localhost und muss unverändert bleiben'),
            ('leer', ''),
            ('sql_text', 'DROP TABLE wp_posts; -- Kommentar; INSERT INTO x VALUES (1);');

        CREATE TABLE wp_posts (
            ID BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
            post_title TEXT NOT NULL,
            post_content LONGTEXT,
            menu_order INT NOT NULL DEFAULT 0,
            preis DECIMAL(10,2) DEFAULT NULL,
            post_date DATETIME DEFAULT NULL
        ) ENGINE=InnoDB;
        INSERT INTO wp_posts (post_title, post_content, menu_order, preis, post_date) VALUES
            ('Hallo Welt', '<p>Inhalt mit ''Quotes''</p>', 0, 19.99, '2026-01-02 03:04:05'),
            ('NULL-Werte', NULL, -5, NULL, NULL),
            ('Null als Zahl', '0', 0, 0.00, '1999-12-31 23:59:59');
        INSERT INTO wp_posts (post_title, post_content, menu_order)
            SELECT CONCAT('Massendaten ', a.ID, '-', b.ID), REPEAT('Absatz mit Text. ', 200), a.ID FROM wp_posts a, wp_posts b, wp_posts c, wp_posts d, wp_posts e;

        CREATE TABLE binaerdaten (id INT PRIMARY KEY, daten BLOB, kurz VARBINARY(16), bits BIT(8));
        INSERT INTO binaerdaten VALUES
            (1, UNHEX('00FF27225C0A0D1A80C3287FFE'), UNHEX('DEADBEEF'), b'10100101'),
            (2, NULL, NULL, NULL),
            (3, UNHEX(REPEAT('00017F80FF275C', 500)), UNHEX('00'), b'00000000');

        CREATE TABLE \`tabelle mit leerzeichen\` (\`spalte eins\` INT, \`from\` VARCHAR(20));
        INSERT INTO \`tabelle mit leerzeichen\` VALUES (1, 'select'), (2, NULL);

        CREATE TABLE leere_tabelle (id INT PRIMARY KEY);

        CREATE VIEW v_titel AS SELECT ID, post_title FROM wp_posts WHERE menu_order >= 0;
        -- View auf eine View, im Alphabet VOR ihrer Grundlage: Beim Wiederherstellen zählt die Abhängigkeit, nicht der Name
        CREATE VIEW a_view_auf_view AS SELECT ID FROM v_titel WHERE ID > 1;

        -- Trigger, Prozedur, Funktion und Event, jeweils mit mehreren Anweisungen und Semikolons im Rumpf
        CREATE TABLE protokoll (id INT AUTO_INCREMENT PRIMARY KEY, eintrag VARCHAR(100));
        CREATE TABLE auftraege (id INT PRIMARY KEY, betrag DECIMAL(10,2));
        DELIMITER ;;
        CREATE TRIGGER auftrag_neu AFTER INSERT ON auftraege FOR EACH ROW BEGIN
            INSERT INTO protokoll (eintrag) VALUES (CONCAT('neu ', NEW.id));
            INSERT INTO protokoll (eintrag) VALUES ('Text mit ; Semikolon und ''Hochkomma''');
        END;;
        CREATE TRIGGER auftrag_weg BEFORE DELETE ON auftraege FOR EACH ROW INSERT INTO protokoll (eintrag) VALUES (CONCAT('weg ', OLD.id));;
        CREATE PROCEDURE summe_auftraege(OUT gesamt DECIMAL(12,2)) BEGIN
            DECLARE zwischen DECIMAL(12,2);
            SELECT COALESCE(SUM(betrag), 0) INTO zwischen FROM auftraege;
            SET gesamt = zwischen;
        END;;
        CREATE FUNCTION doppelt(x INT) RETURNS INT DETERMINISTIC BEGIN
            DECLARE y INT;
            SET y = x * 2;
            RETURN y;
        END;;
        CREATE EVENT aufraeumen ON SCHEDULE EVERY 1 DAY STARTS '2030-01-01 00:00:00' ON COMPLETION PRESERVE DISABLE DO BEGIN
            DELETE FROM protokoll WHERE id < 0;
            DELETE FROM protokoll WHERE eintrag = 'nie; vorhanden';
        END;;
        DELIMITER ;
        -- Der Trigger schreibt beim Einfügen ins Protokoll: Ein Restore darf diese Einträge nicht verdoppeln
        INSERT INTO auftraege VALUES (1, 10.50), (2, 20.00), (3, 0.25);
        DELETE FROM auftraege WHERE id = 3;
        -- Besitzer mit Leerzeichen im Namen (den Benutzer gibt es nicht; die Datenbank warnt nur)
        CREATE DEFINER=\`test benutzer\`@\`localhost\` SQL SECURITY INVOKER VIEW v_fremder_besitzer AS SELECT id FROM auftraege;
    " || return 1
}

# Liefert einen Fingerabdruck aller Basistabellen (Prüfsummen + Zeilenzahlen) sowie der View
db_fingerprint() {
    local dbname="${1:-$TEST_DB_NAME}"
    local tables
    tables="$(sql "$dbname" "SELECT table_name FROM information_schema.tables WHERE table_schema='$dbname' AND table_type='BASE TABLE' ORDER BY table_name;")" || return 1
    local t
    while IFS= read -r t; do
        [ -n "$t" ] || continue
        printf '%s|%s|%s\n' "$t" \
            "$(sql "$dbname" "CHECKSUM TABLE \`$t\` EXTENDED;" | awk '{print $NF}')" \
            "$(sql "$dbname" "SELECT COUNT(*) FROM \`$t\`;")"
    done <<< "$tables"
    printf 'view|%s\n' "$(sql "$dbname" "SELECT COUNT(*) FROM v_titel;" 2>&1)"
    printf 'view2|%s\n' "$(sql "$dbname" "SELECT CONCAT((SELECT COUNT(*) FROM a_view_auf_view), '/', (SELECT COUNT(*) FROM v_fremder_besitzer));" 2>&1)"
    printf 'trigger|%s\n' "$(sql "$dbname" "SELECT GROUP_CONCAT(CONCAT(TRIGGER_NAME, ':', ACTION_TIMING, ':', EVENT_MANIPULATION, ':', EVENT_OBJECT_TABLE, ':', MD5(ACTION_STATEMENT), ':', SQL_MODE) ORDER BY TRIGGER_NAME SEPARATOR '|') FROM information_schema.triggers WHERE TRIGGER_SCHEMA='$dbname';" 2>&1)"
    printf 'routinen|%s\n' "$(sql "$dbname" "SELECT GROUP_CONCAT(CONCAT(ROUTINE_TYPE, ':', ROUTINE_NAME, ':', MD5(ROUTINE_DEFINITION), ':', SQL_MODE) ORDER BY ROUTINE_NAME SEPARATOR '|') FROM information_schema.routines WHERE ROUTINE_SCHEMA='$dbname';" 2>&1)"
    printf 'events|%s\n' "$(sql "$dbname" "SELECT GROUP_CONCAT(CONCAT(EVENT_NAME, ':', STATUS, ':', INTERVAL_VALUE, INTERVAL_FIELD, ':', STARTS, ':', ON_COMPLETION, ':', MD5(EVENT_DEFINITION)) ORDER BY EVENT_NAME SEPARATOR '|') FROM information_schema.events WHERE EVENT_SCHEMA='$dbname';" 2>&1)"
    printf 'funktion|%s\n' "$(sql "$dbname" "SELECT doppelt(21);" 2>&1)"
    printf 'hex|%s\n' "$(sql "$dbname" "SELECT CONCAT(MD5(GROUP_CONCAT(HEX(daten) ORDER BY id)), ' kurz=', GROUP_CONCAT(HEX(kurz) ORDER BY id), ' bits=', GROUP_CONCAT(HEX(bits) ORDER BY id)) FROM binaerdaten;" 2>&1)"
    printf 'opt|%s\n' "$(sql "$dbname" "SELECT MD5(GROUP_CONCAT(option_name, '=', option_value ORDER BY option_id SEPARATOR '|')) FROM wp_options;" 2>&1)"
}

# Leert die Testdatenbank vollständig (vor einer Wiederherstellung)
wipe_test_database() {
    local dbname="${1:-$TEST_DB_NAME}"
    sql "" "DROP DATABASE IF EXISTS \`$dbname\`; CREATE DATABASE \`$dbname\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
}

# Führt das Backup-Skript in einem Arbeitsverzeichnis aus (stdin leer = nicht-interaktiv)
run_script() {
    local dir="$1"
    shift
    ( cd "$dir" && bash ./backup_full_db_files_zip.sh "$@" < /dev/null )
}

# Sichert die Testdatenbank, löscht sie, stellt sie über --restore wieder her und vergleicht den Fingerabdruck
roundtrip() {
    local dir="$1"
    local project="$2"
    shift 2

    create_test_database || { fail "Testdatenbank konnte nicht angelegt werden"; return 1; }
    local before
    before="$(db_fingerprint)" || { fail "Fingerabdruck (vorher) fehlgeschlagen"; return 1; }

    local out rc=0
    out="$( cd "$dir" && env "$@" bash ./backup_full_db_files_zip.sh --project="$project" --scope=db < /dev/null 2>&1 )" || rc=$?
    [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 15; fail "Backup-Lauf endete mit Exit-Code $rc"; return 1; }

    local dump_zip
    dump_zip="$(ls "$dir/$project/${project}_"*"_${TEST_DB_NAME}.sql.zip" 2>/dev/null | tail -n 1)"
    [ -n "$dump_zip" ] && [ -s "$dump_zip" ] || { fail "Kein Dump-ZIP erzeugt"; return 1; }
    ROUNDTRIP_DUMP_ZIP="$dump_zip"

    wipe_test_database || { fail "Testdatenbank konnte nicht geleert werden"; return 1; }
    [ "$(sql "$TEST_DB_NAME" "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$TEST_DB_NAME';")" = "0" ] || { fail "Testdatenbank ist vor dem Restore nicht leer"; return 1; }

    local rout rrc=0
    rout="$( cd "$dir" && printf '1\nja\n' | bash ./backup_full_db_files_zip.sh --restore --project="$project" 2>&1 )" || rrc=$?
    [ "$rrc" -eq 0 ] || { printf '%s\n' "$rout" | tail -n 15; fail "Restore endete mit Exit-Code $rrc"; return 1; }

    local after
    after="$(db_fingerprint)" || { fail "Fingerabdruck (nachher) fehlgeschlagen"; return 1; }
    if [ "$before" != "$after" ]; then
        echo "--- vorher"; printf '%s\n' "$before"
        echo "--- nachher"; printf '%s\n' "$after"
        fail "Wiederhergestellte Datenbank weicht vom Original ab"
        return 1
    fi
    return 0
}

# Extrahiert ein Feld aus dem Status-JSON (über PHP, falls vorhanden)
json_get() {
    # json_get <datei> <php-ausdruck auf $j>
    php -r '$j = json_decode(file_get_contents($argv[1]), true); if ($j === null) { fwrite(STDERR, "ungültiges JSON\n"); exit(3); } $v = eval("return " . $argv[2] . ";"); echo is_bool($v) ? ($v ? "true" : "false") : (is_array($v) ? json_encode($v) : $v);' "$1" "$2"
}

# ---------------------------------------------------------------------------
# Vorbereitung: Datenbank
# ---------------------------------------------------------------------------

setup_db_client_args
if [ -n "$MYSQL_CLIENT" ] && sql "" "SELECT 1;" >/dev/null 2>&1; then
    DB_AVAILABLE="true"
    echo "Test-Datenbank: $TEST_DB_USER@$TEST_DB_HOST erreichbar (Testdatenbank: $TEST_DB_NAME)"
else
    echo "HINWEIS: Test-Datenbank $TEST_DB_USER@$TEST_DB_HOST nicht erreichbar - Datenbank-Tests werden übersprungen."
    echo "         (Zugang per TEST_DB_HOST / TEST_DB_USER / TEST_DB_PASSWORD einstellbar)"
fi
echo

# ---------------------------------------------------------------------------
# Vorbereitung: privater sshd für SFTP-/rsync-Tests
# ---------------------------------------------------------------------------

start_private_sshd() {
    local sshd_bin=""
    sshd_bin="$(command -v sshd 2>/dev/null || true)"
    [ -z "$sshd_bin" ] && [ -x /usr/sbin/sshd ] && sshd_bin="/usr/sbin/sshd"
    [ -n "$sshd_bin" ] || return 1
    command -v sftp >/dev/null 2>&1 || return 1
    command -v ssh-keygen >/dev/null 2>&1 || return 1

    mkdir -p "$SSHD_DIR" && chmod 700 "$SSHD_DIR"
    ssh-keygen -q -t ed25519 -N "" -f "$SSHD_DIR/host_key" || return 1
    ssh-keygen -q -t ed25519 -N "" -f "$SSHD_DIR/client_key" || return 1
    cp "$SSHD_DIR/client_key.pub" "$SSHD_DIR/authorized_keys"
    chmod 600 "$SSHD_DIR/authorized_keys" "$SSHD_DIR/client_key"
    [ "$(id -u)" -eq 0 ] && mkdir -p /run/sshd 2>/dev/null

    local attempt port
    for attempt in 1 2 3 4 5; do
        port=$(( 20000 + (RANDOM % 20000) ))
        cat > "$SSHD_DIR/sshd_config" <<EOF
Port $port
ListenAddress 127.0.0.1
HostKey $SSHD_DIR/host_key
PidFile $SSHD_DIR/sshd.pid
AuthorizedKeysFile $SSHD_DIR/authorized_keys
StrictModes no
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitRootLogin yes
Subsystem sftp internal-sftp
LogLevel ERROR
EOF
        ssh-keygen -R "[127.0.0.1]:$port" >/dev/null 2>&1 || true
        "$sshd_bin" -f "$SSHD_DIR/sshd_config" -E "$SSHD_DIR/sshd.log" >/dev/null 2>&1 || continue
        local waited=0
        while [ ! -s "$SSHD_DIR/sshd.pid" ] && [ "$waited" -lt 20 ]; do sleep 0.2; waited=$((waited + 1)); done
        [ -s "$SSHD_DIR/sshd.pid" ] || continue
        SSHD_PID="$(cat "$SSHD_DIR/sshd.pid")"
        SSHD_PORT="$port"
        if printf 'pwd\nexit\n' | sftp -q -o "Port=$port" -o "IdentityFile=$SSHD_DIR/client_key" -o "BatchMode=yes" -o "StrictHostKeyChecking=no" -o "UserKnownHostsFile=/dev/null" -b - "$SSH_TEST_USER@127.0.0.1" >/dev/null 2>&1; then
            return 0
        fi
        kill "$SSHD_PID" >/dev/null 2>&1 || true
        SSHD_PID=""
        SSHD_PORT=""
    done
    return 1
}

SSHD_AVAILABLE="false"
if start_private_sshd; then
    SSHD_AVAILABLE="true"
    echo "Privater Test-sshd läuft auf 127.0.0.1:$SSHD_PORT (Benutzer: $SSH_TEST_USER)"
else
    echo "HINWEIS: Privater Test-sshd konnte nicht gestartet werden - SFTP-/rsync-Tests werden übersprungen."
fi
echo

need_sshd() {
    [ "$SSHD_AVAILABLE" = "true" ] || skip "kein Test-sshd verfügbar"
}

sftp_env_lines() {
    # sftp_env_lines <remote-verzeichnis>
    cat <<EOF
SFTP_HOST='127.0.0.1'
SFTP_PORT='$SSHD_PORT'
SFTP_USER='$SSH_TEST_USER'
SFTP_KEY='$SSHD_DIR/client_key'
SFTP_PASSWORD=''
SFTP_DIRECTORY='$1'
SFTP_PATH_TO_SSH_BINARY=''
EOF
}

rsync_env_lines() {
    cat <<EOF
RSYNC_HOST='127.0.0.1'
RSYNC_PORT='$SSHD_PORT'
RSYNC_USER='$SSH_TEST_USER'
RSYNC_KEY='$SSHD_DIR/client_key'
RSYNC_PASSWORD=''
RSYNC_DIRECTORY='$1'
EOF
}

# Zeitstempel "vor N Tagen, 03:00 Uhr" portabel erzeugen (GNU und BSD date)
ts_days_ago() {
    local epoch=$(( $(date +%s) - $1 * 86400 ))
    date -r "$epoch" "+%Y-%m-%d_03-00-00" 2>/dev/null || date -d "@$epoch" "+%Y-%m-%d_03-00-00"
}

# ===========================================================================
# Teil A: Statische Prüfungen
# ===========================================================================

t_syntax() {
    bash -n "$MAIN_SCRIPT" || fail "bash -n meldet Syntaxfehler"
}

t_help() {
    local out
    out="$(bash "$MAIN_SCRIPT" --help 2>&1)" || { fail "--help endete mit Fehler"; return 1; }
    [[ "$out" == *"--project="* ]] || fail "--help listet --project nicht auf"
}

# Der PHP-Code steht in einem einfach gequoteten Bash-String. Ein einzelnes Hochkomma im PHP-Code beendet
# diesen String unbemerkt (bash -n bleibt grün) und zerstört den Code. Hier wird der Code geprüft, der
# tatsächlich bei PHP ankommt.
t_php_code_intakt() {
    need_php || return $?
    local dir
    dir="$(new_workdir php_code)"
    local captured="$dir/captured"
    mkdir -p "$captured"
    (
        cd "$dir" || exit 1
        set +u
        # shellcheck source=/dev/null
        source ./backup_full_db_files_zip.sh --source-only >/dev/null 2>&1
        PHP_CAPTURE_N=0
        find_php_cli() { return 0; }
        php_cli() {
            if [ "${1:-}" = "-r" ]; then
                PHP_CAPTURE_N=$((PHP_CAPTURE_N + 1))
                printf '<?php\n%s\n' "$2" > "$captured/code_$PHP_CAPTURE_N.php"
                echo "$PHP_CAPTURE_N" > "$captured/count"
            fi
            return 0
        }
        php_mysql_available() { return 0; }
        : > "$dir/wp-config.php"
        parse_wp_config_file "$dir/wp-config.php" >/dev/null 2>&1
    )
    [ -s "$captured/count" ] || { fail "Es wurde kein PHP-Code abgefangen"; return 1; }
    local f
    for f in "$captured"/code_*.php; do
        command php -l "$f" >/dev/null 2>&1 || { command php -l "$f" 2>&1 | tail -n 3; fail "PHP-Syntaxfehler im übergebenen Code ($(basename "$f"))"; return 1; }
    done
}

t_parse_db_host() {
    (
        set +u
        # shellcheck source=/dev/null
        source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1 || exit 1
        check() {
            parse_db_host "$1"
            local got="$DB_CONN_HOST|$DB_CONN_PORT|$DB_CONN_SOCKET|${DB_CONN_ARGS[*]}"
            [ "$got" = "$2" ] || { echo "    FEHLER: parse_db_host '$1' -> '$got', erwartet '$2'" >&2; exit 1; }
        }
        check "localhost" "localhost|||-hlocalhost"
        check "db.example.com" "db.example.com|||-hdb.example.com"
        check "127.0.0.1:3307" "127.0.0.1|3307||-h127.0.0.1 -P3307"
        check "localhost:/tmp/mysql5.sock" "localhost||/tmp/mysql5.sock|-hlocalhost -S/tmp/mysql5.sock"
        check ":/var/run/mysqld/mysqld.sock" "localhost||/var/run/mysqld/mysqld.sock|-hlocalhost -S/var/run/mysqld/mysqld.sock"
        check "db:" "db|||-hdb"
        check "" "localhost|||-hlocalhost"
    )
}

t_projektdateien_erkennung() {
    local dir
    dir="$(new_workdir envscan)"
    local n
    for n in kunde kunde.de single.example.org; do echo "PROJECT_NAME='x'" > "$dir/.env.$n"; done
    for n in example kunde.bak kunde.bak.1 kunde.orig kunde.tmp.12345 kunde.save "kunde~" kunde.swp; do echo "PROJECT_NAME='x'" > "$dir/.env.$n"; done
    local got
    got="$(
        cd "$dir" || exit 1
        set +u
        # shellcheck source=/dev/null
        source ./backup_full_db_files_zip.sh --source-only >/dev/null 2>&1
        refresh_env_files
        for f in "${env_files[@]}"; do project_name_from_env_file "$f"; done | sort | tr '\n' ' '
    )"
    [ "$got" = "kunde kunde.de single.example.org " ] || fail "Erkannte Projekte: '$got' (erwartet: 'kunde kunde.de single.example.org ')"
}

t_ssh_hostkey_modus() {
    command -v ssh >/dev/null 2>&1 || { skip "ssh nicht installiert"; return $?; }
    local dir
    dir="$(new_workdir hostkey)"
    # Altes OpenSSH nachstellen: ssh-Attrappe, die 'accept-new' nicht kennt
    mkdir -p "$dir/fakebin"
    cat > "$dir/fakebin/ssh" <<'EOF'
#!/bin/bash
for a in "$@"; do [ "$a" = "StrictHostKeyChecking=accept-new" ] && { echo "command-line: line 0: unsupported option \"accept-new\"." >&2; exit 255; }; done
exit 0
EOF
    cat > "$dir/fakebin/ssh-keygen" <<'EOF'
#!/bin/bash
exit 0
EOF
    chmod +x "$dir/fakebin/ssh" "$dir/fakebin/ssh-keygen"
    local modern old
    modern="$(
        set +u
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        build_ssh_common_opts "127.0.0.1" "22" "" "" ""
        printf '%s\n' "${SSH_COMMON_OPTS[@]}" | tr '\n' ' '
    )"
    old="$(
        PATH="$dir/fakebin:$PATH"
        set +u
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        build_ssh_common_opts "127.0.0.1" "22" "" "" ""
        printf '%s\n' "${SSH_COMMON_OPTS[@]}" | tr '\n' ' '
    )"
    if ssh -o StrictHostKeyChecking=accept-new -G localhost >/dev/null 2>&1; then
        [[ "$modern" == *"StrictHostKeyChecking=accept-new"* ]] || { fail "Aktuelles OpenSSH: accept-new erwartet, erhalten: $modern"; return 1; }
    fi
    [[ "$old" == *"StrictHostKeyChecking=yes"* ]] || { fail "Altes OpenSSH: StrictHostKeyChecking=yes erwartet, erhalten: $old"; return 1; }
    [[ "$old" != *"accept-new"* ]] || { fail "Altes OpenSSH: accept-new darf nicht verwendet werden"; return 1; }
    [[ "$modern" == *"ServerAliveInterval=30"* ]] || fail "ServerAliveInterval fehlt in den SSH-Optionen"
}

# ===========================================================================
# Teil B: Selbstprüfung (verify_backup)
# ===========================================================================

make_dump_file() {
    # make_dump_file <datei> <mit_grosser_zeile> <mit_abschluss> <mit_wp_tabellen>
    {
        echo "-- MySQL dump (PHP Fallback)"
        echo "-- Host: localhost    Database: test"
        echo
        if [ "$4" = "1" ]; then echo "CREATE TABLE \`wp_options\` (a int);"; fi
        if [ "$2" = "1" ]; then printf 'INSERT INTO `wp_options` VALUES (1,%s);\n' "$(head -c 400000 /dev/zero | tr '\0' 'a')"; fi
        if [ "$4" = "1" ]; then echo "CREATE TABLE \`wp_posts\` (a int);"; echo "INSERT INTO \`wp_posts\` VALUES (1);"; fi
        if [ "$3" = "1" ]; then echo "-- Dump completed on 2026-12-03 20:00:00"; fi
    } > "$1"
}

verify_rc() {
    # verify_rc <datei> <typ> [prefix] [vorherige-datei]
    local rc=0
    (
        set +u
        # shellcheck source=/dev/null
        source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1 || exit 99
        verify_backup "$1" "$2" "test" "${3:-}" "${4:-}" "/dev/null" >/dev/null 2>&1
    ) || rc=$?
    echo "$rc"
}

t_verify_grosse_zeile_kein_fehlalarm() {
    local dir="$TEST_TMP/verify_big"
    mkdir -p "$dir"
    make_dump_file "$dir/big.sql" 1 1 1
    ( cd "$dir" && zip -q big.sql.zip big.sql )
    local i rc
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        rc="$(verify_rc "$dir/big.sql" db "wp_")"
        [ "$rc" = "0" ] || { fail "Durchlauf $i (.sql): verify_backup meldet $rc statt 0 (SIGPIPE-Fehlalarm?)"; return 1; }
    done
    for i in 1 2 3 4 5 6 7 8 9 10; do
        rc="$(verify_rc "$dir/big.sql.zip" db "wp_")"
        [ "$rc" = "0" ] || { fail "Durchlauf $i (.zip): verify_backup meldet $rc statt 0"; return 1; }
    done
}

t_verify_erkennt_defekte() {
    local dir="$TEST_TMP/verify_bad"
    mkdir -p "$dir"
    local rc

    make_dump_file "$dir/abgeschnitten.sql" 0 0 1
    rc="$(verify_rc "$dir/abgeschnitten.sql" db "wp_")"
    [ "$rc" = "2" ] || { fail "Abgeschnittener Dump (kein 'Dump completed') -> $rc statt 2"; return 1; }

    make_dump_file "$dir/ohne_wp.sql" 0 1 0
    rc="$(verify_rc "$dir/ohne_wp.sql" db "wp_")"
    [ "$rc" = "2" ] || { fail "Dump ohne WordPress-Tabellen -> $rc statt 2"; return 1; }
    rc="$(verify_rc "$dir/ohne_wp.sql" db "")"
    [ "$rc" = "0" ] || { fail "Dump ohne WP-Prüfung -> $rc statt 0"; return 1; }

    echo "kein dump" > "$dir/kein_dump.sql"
    rc="$(verify_rc "$dir/kein_dump.sql" db "")"
    [ "$rc" = "2" ] || { fail "Datei ohne Dump-Kopf -> $rc statt 2"; return 1; }

    : > "$dir/leer.sql"
    rc="$(verify_rc "$dir/leer.sql" db "")"
    [ "$rc" = "2" ] || { fail "Leere Datei -> $rc statt 2"; return 1; }

    head -c 5000 /dev/urandom > "$dir/kaputt_files.zip"
    rc="$(verify_rc "$dir/kaputt_files.zip" files "")"
    [ "$rc" = "2" ] || { fail "Defektes ZIP -> $rc statt 2"; return 1; }

    # Größenabweichung > 30 % zum Vorgänger ist nur eine Warnung (1)
    make_dump_file "$dir/gross.sql" 1 1 1
    make_dump_file "$dir/klein.sql" 0 1 1
    rc="$(verify_rc "$dir/klein.sql" db "wp_" "$dir/gross.sql")"
    [ "$rc" = "1" ] || { fail "Größenabweichung -> $rc statt 1"; return 1; }
}

# ===========================================================================
# Teil C: Datenbank sichern und wiederherstellen (Roundtrip)
# ===========================================================================

t_roundtrip_mysqldump() {
    need_db || return $?
    # Maßgeblich ist, ob das Skript selbst ein Dump-Werkzeug findet (inkl. seiner Sonderpfade)
    local found_bin
    found_bin="$( set +u; source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1; find_mysqldump_bin 2>/dev/null || true )"
    [ -n "$found_bin" ] && [ "$found_bin" != "php-fallback" ] || { skip "weder mysqldump noch mariadb-dump gefunden"; return $?; }
    local dir
    dir="$(new_workdir rt_mysqldump)"
    db_env_lines | write_env "$dir" "rtdump"
    roundtrip "$dir" "rtdump" || return 1
    grep -q "PHP-Datenbank-Dumper" "$dir"/log/*.log && { fail "Es wurde unerwartet der PHP-Dumper verwendet"; return 1; }

    # DEFINER der View wurde neutralisiert, der Text in den Daten blieb unverändert
    local dump
    dump="$(unzip -p "$ROUNDTRIP_DUMP_ZIP")"
    local struct_definer
    struct_definer="$(grep -E '^(/\*![0-9]|CREATE )' <<< "$dump" | grep 'DEFINER=' || true)"
    [ -n "$struct_definer" ] || { fail "Im Dump fehlt die DEFINER-Angabe der View (Testaufbau prüfen)"; return 1; }
    if grep -v 'DEFINER=CURRENT_USER' <<< "$struct_definer" | grep -q 'DEFINER='; then
        fail "DEFINER in Strukturzeilen wurde nicht auf CURRENT_USER gesetzt"; return 1
    fi
    grep -q 'DEFINER=admin@localhost' <<< "$dump" || { fail "Datentext 'DEFINER=admin@localhost' wurde durch die Nachbearbeitung verändert"; return 1; }
    return 0
}



# Server ohne mysqldump: Der Lauf scheitert laut (Exit-Code 2), es gibt keinen Ersatz mehr (PHP-Dumper seit 3.0.0 entfernt)
t_ohne_mysqldump_ist_fehler() {
    need_db || return $?
    local dir old_ts
    dir="$(new_workdir rt_auto)"
    make_site "$dir/site_src"
    # Alte Projektdatei (php-fallback), Datenbank und Website: Das Datei-Backup darf den gescheiterten Dump nicht überdecken
    {
        db_env_lines
        echo "MYSQLDUMP_BIN='php-fallback'"
        echo "SOURCE_FILES_DIR='$dir/site_src'"
        echo "RETENTION_MODE='tage'"
        echo "KEEP_DAILY_DAYS=14"
        echo "KEEP_MIN_SETS=1"
    } | write_env "$dir" "rtauto"
    mkdir -p "$dir/rtauto"
    old_ts="$(ts_days_ago 40)"
    echo "alt" > "$dir/rtauto/rtauto_${old_ts}_files.zip"
    # find_mysqldump_bin so überschreiben, als gäbe es kein Dump-Werkzeug; danach wie das Hauptprogramm enden
    cat > "$dir/ohne_mysqldump.sh" <<'SKRIPT'
#!/bin/bash
cd "$(dirname "$0")" || exit 1
source ./backup_full_db_files_zip.sh --source-only >/dev/null 2>&1
find_mysqldump_bin() { return 1; }
overall_exitcode=0
all_project_json_results=()
run_backup_for_project "$PWD/.env.rtauto" < /dev/null
exit "$overall_exitcode"
SKRIPT
    create_test_database || { fail "Testdatenbank konnte nicht angelegt werden"; return 1; }
    local out rc=0
    out="$(bash "$dir/ohne_mysqldump.sh" 2>&1)" || rc=$?
    [ "$rc" -eq 2 ] || { printf '%s\n' "$out" | tail -n 12; fail "Lauf ohne mysqldump endete mit $rc statt 2"; return 1; }
    [[ "$out" == *"Ohne mysqldump/mariadb-dump gibt es kein Datenbank-Backup"* ]] || { printf '%s\n' "$out" | tail -n 8; fail "Klare Meldung ohne mysqldump fehlt"; return 1; }
    [[ "$out" == *"Den PHP-Dumper gibt es seit 3.0.0 nicht mehr"* ]] || { fail "Hinweis auf die alte Einstellung php-fallback fehlt"; return 1; }
    ! ls "$dir"/rtauto/*.sql* >/dev/null 2>&1 || { fail "Ohne mysqldump blieb eine Dump-Datei liegen"; return 1; }
    [ "$(json_get "$dir/status/rtauto.last.json" '$j["status"]')" = "fehler" ] || { fail "Statusdatei meldet keinen Fehler"; return 1; }
    [ "$(json_get "$dir/status/rtauto.last.json" '$j["exitcode"]')" = "2" ] || { fail "Statusdatei: Exit-Code nicht 2"; return 1; }
    [ -f "$dir/rtauto/rtauto_${old_ts}_files.zip" ] || { fail "Nach gescheitertem Dump wurde ein altes Backup gelöscht"; return 1; }
    # Die Suche nach dem Dump-Werkzeug gibt „php-fallback“ nie mehr zurück
    local gefunden
    gefunden="$( set +u; source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1; MYSQLDUMP_BIN='php-fallback'; find_mysqldump_bin 2>/dev/null || true )"
    [ "$gefunden" != "php-fallback" ] || fail "find_mysqldump_bin liefert noch php-fallback"
}

# Eine alte Projektdatei mit MYSQLDUMP_BIN='php-fallback': Es wird mysqldump genommen, die Prüfung weist auf die Zeile hin
t_alte_einstellung_php_fallback() {
    need_db || return $?
    local found_bin
    found_bin="$( set +u; source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1; MYSQLDUMP_BIN=''; find_mysqldump_bin 2>/dev/null || true )"
    [ -n "$found_bin" ] || { skip "weder mysqldump noch mariadb-dump gefunden"; return $?; }
    local dir
    dir="$(new_workdir alt_fallback)"
    { db_env_lines; echo "MYSQLDUMP_BIN='php-fallback'"; } | write_env "$dir" "altfb"
    roundtrip "$dir" "altfb" || return 1
    local out
    out="$(run_script "$dir" --check --project=altfb 2>&1 || true)"
    [[ "$out" == *"Den PHP-Dumper gibt es seit 3.0.0 nicht mehr"* ]] || { printf '%s\n' "$out" | tail -n 8; fail "Die Prüfung weist nicht auf die veraltete Zeile hin"; return 1; }
}

t_db_host_mit_port_und_socket() {
    need_db || return $?
    create_test_database || { fail "Testdatenbank konnte nicht angelegt werden"; return 1; }
    local port socket
    port="$(sql "" "SELECT @@port;")"
    socket="$(sql "" "SELECT @@socket;")"
    local dir out rc

    if [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -gt 0 ] && MYSQL_PWD="$TEST_DB_PASSWORD" "$MYSQL_CLIENT" -h127.0.0.1 -P"$port" -u"$TEST_DB_USER" -e "SELECT 1" >/dev/null 2>&1; then
        dir="$(new_workdir host_port)"
        db_env_lines "127.0.0.1:$port" | write_env "$dir" "hport"
        rc=0; out="$(run_script "$dir" --project=hport --scope=db 2>&1)" || rc=$?
        [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 8; fail "Backup über Host:Port (127.0.0.1:$port) endete mit $rc"; return 1; }
    fi

    if [ -n "$socket" ] && [ -S "$socket" ]; then
        dir="$(new_workdir host_socket)"
        db_env_lines "localhost:$socket" | write_env "$dir" "hsock"
        rc=0; out="$(run_script "$dir" --project=hsock --scope=db 2>&1)" || rc=$?
        [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 8; fail "Backup über Socket (localhost:$socket) per mysqldump endete mit $rc"; return 1; }

    fi
    return 0
}

# Legt den Benutzer mit wenigen Rechten an. $1: Liste der Rechte auf der Testdatenbank
arm_benutzer_anlegen() {
    local rechte="$1"
    sql "" "DROP USER IF EXISTS '$TEST_ARM_USER'@'localhost'; DROP USER IF EXISTS '$TEST_ARM_USER'@'%';
            CREATE USER '$TEST_ARM_USER'@'localhost' IDENTIFIED BY '$TEST_ARM_PASSWORD';
            CREATE USER '$TEST_ARM_USER'@'%' IDENTIFIED BY '$TEST_ARM_PASSWORD';
            GRANT $rechte ON \`$TEST_DB_NAME\`.* TO '$TEST_ARM_USER'@'localhost';
            GRANT $rechte ON \`$TEST_DB_NAME\`.* TO '$TEST_ARM_USER'@'%';" 2>/dev/null
}

arm_env_lines() {
    cat <<EOF
DB_COUNT='1'
DB_1_HOST='$TEST_DB_HOST'
DB_1_NAME='$TEST_DB_NAME'
DB_1_USER='$TEST_ARM_USER'
DB_1_PASSWORD='$TEST_ARM_PASSWORD'
EOF
}

t_uploads_php_einstufung() {
    local dir up
    dir="$(new_workdir uploads_php)"
    up="$dir/site/wp-content/uploads"
    mkdir -p "$up/2026/12" "$up/aios/firewall-rules" "$up/cache/wpml/twig/06" "$up/cache/wpml/twig/ab" "$up/a/b/c/d/e/f/g" "$up/wpforms"
    local hash64="0643d7dfd8ef1d85365c5900e139d418d476ebbad0ceecc308f86afb21d2dc28"
    # Platzhalter
    printf '<?php\n// Silence is golden.\n' > "$up/index.php"
    printf '<?php\n// Silence is golden.\n' > "$up/wpforms/index.php"
    # Erwartet: Vorlagen-Cache von WPML (Pfad UND Inhalt passen), 40 Stück - mehr als die frühere Grenze von 30 Treffern
    local i name
    for i in $(seq 10 49); do
        name="${i}${hash64:2}"
        printf '<?php\n\nuse WPML\\Core\\Twig\\Template;\n\nclass __TwigTemplate_%s extends Template\n{\n    protected function doDisplay(array $context, array $blocks = [])\n    {\n        echo "<p>Hallo</p>";\n    }\n}\n' "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcd${i}" > "$up/cache/wpml/twig/06/$name.php"
    done
    # Am erwarteten Ort, aber ohne die Kennung des Vorlagen-Caches: bleibt unbekannt
    printf '<?php\necho "nur so";\n' > "$up/cache/wpml/twig/ab/ab${hash64:2}.php"
    # Am erwarteten Ort MIT Kennung, aber mit Schadcode: auffällig, nicht erwartet
    printf '<?php\nclass __TwigTemplate_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef extends Template {}\n@eval($_POST["c"]);\n' > "$up/cache/wpml/twig/ab/cd${hash64:2}.php"
    # Erwartet: Regeln von All-In-One Security (reine Daten)
    printf '<?php __halt_compiler();\n{"rules":{"6g":true},"ip":["203.0.113.5"]}\n' > "$up/aios/firewall-rules/settings.php"
    # Unbekannt, harmlos
    printf '<?php\necho date("Y");\n' > "$up/2026/12/harmlos.php"
    # Unbekannt, sehr tief (früher jenseits der Suchtiefe)
    printf '<?php\nreturn [1, 2, 3];\n' > "$up/a/b/c/d/e/f/g/tief.php"
    # Auffällig: klassische Hintertüren
    printf '<?php eval(base64_decode("ZWNobyAxOw=="));\n' > "$up/2026/12/bild.php"
    printf '<?php\n$a = "x";\nsystem( $_GET["cmd"] );\n' > "$up/2026/shell.phtml"
    # Kein PHP: wird nicht betrachtet
    echo "bild" > "$up/2026/12/foto.jpg"

    local ergebnis
    ergebnis="$( set +u; source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1; uploads_php_pruefen "$up" "$dir/liste.txt"; echo "$UPLOADS_PHP_AUFFAELLIG|$UPLOADS_PHP_UNBEKANNT|$UPLOADS_PHP_ERWARTET|$UPLOADS_PHP_PLATZHALTER|$UPLOADS_PHP_ERWARTET_TEXT|$UPLOADS_PHP_ABGESCHNITTEN" )"
    [ "$ergebnis" = "3|3|41|2|WPML-Cache: 40, All-In-One Security: 1|false" ] || { cat "$dir/liste.txt" | grep -v ERWARTET; fail "Einstufung: '$ergebnis' statt '3|3|41|2|WPML-Cache: 40, All-In-One Security: 1|false'"; return 1; }
    [ "$(wc -l < "$dir/liste.txt" | tr -d ' ')" = "49" ] || { fail "Die Liste ist nicht vollständig ($(wc -l < "$dir/liste.txt") statt 49 Zeilen)"; return 1; }
    local liste
    liste="$(cat "$dir/liste.txt")"
    [[ "$liste" == *$'AUFFAELLIG\t2026/12/bild.php\tentschlüsselt Code zur Laufzeit und führt ihn aus'* ]] || { fail "eval(base64_decode) wird nicht als auffällig gelistet"; return 1; }
    [[ "$liste" == *$'AUFFAELLIG\t2026/shell.phtml\tführt Eingaben aus der Anfrage aus'* ]] || { fail "system(\$_GET) wird nicht als auffällig gelistet"; return 1; }
    [[ "$liste" == *$'AUFFAELLIG\tcache/wpml/twig/ab/cd'* ]] || { fail "Schadcode im Cache-Ordner versteckt sich hinter der Erwartet-Liste"; return 1; }
    [[ "$liste" == *$'UNBEKANNT\ta/b/c/d/e/f/g/tief.php'* ]] || { fail "Tief liegende Datei fehlt in der Liste"; return 1; }
    [[ "$liste" == *$'UNBEKANNT\tcache/wpml/twig/ab/ab'* ]] || { fail "Datei im Cache-Ordner ohne Kennung gilt fälschlich als erwartet"; return 1; }

    # Ausgabe einer Stufe: jede Datei einzeln, relativ zum Upload-Ordner
    local ausgabe
    ausgabe="$( set +u; source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1; uploads_php_zeilen_ausgeben "$dir/liste.txt" "UNBEKANNT" )"
    [ "$(printf '%s\n' "$ausgabe" | wc -l | tr -d ' ')" = "3" ] && [[ "$ausgabe" == *"- 2026/12/harmlos.php (keinem bekannten Plugin zugeordnet)"* ]] || { echo "$ausgabe"; fail "Die unbekannten Dateien werden nicht einzeln ausgegeben"; return 1; }

    # Leerer Upload-Ordner: nichts gefunden, keine Fehler
    mkdir -p "$dir/leer"
    ergebnis="$( set +u; source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1; uploads_php_pruefen "$dir/leer" "$dir/liste_leer.txt"; echo "$UPLOADS_PHP_AUFFAELLIG|$UPLOADS_PHP_UNBEKANNT|$UPLOADS_PHP_ERWARTET|$UPLOADS_PHP_PLATZHALTER" )"
    [ "$ergebnis" = "0|0|0|0" ] || fail "Leerer Upload-Ordner: '$ergebnis' statt '0|0|0|0'"
}

t_definer_schreibweisen() {
    local dir
    dir="$(new_workdir definer)"
    cat > "$dir/ein.sql" <<'EOF'
/*M!999999\- enable the sandbox mode */ 
/*!50013 DEFINER=`root`@`localhost` SQL SECURITY DEFINER */
/*!50003 CREATE*/ /*!50017 DEFINER=`web`@`%`*/ /*!50003 TRIGGER `t` BEFORE INSERT ON `a` FOR EACH ROW SET NEW.x=1 */;;
CREATE DEFINER=`dbu123`@`10.0.0.%` PROCEDURE `p`()
CREATE ALGORITHM=UNDEFINED DEFINER=`u`@`h` SQL SECURITY DEFINER VIEW `v` AS select 1 AS `a`;
/*!50106 CREATE*/ /*!50117 DEFINER=`u`@`h`*/ /*!50106 EVENT `e` ON SCHEDULE EVERY 1 DAY DO select 1 */ ;;
CREATE DEFINER=`mein benutzer`@`localhost` FUNCTION `f`() RETURNS int
CREATE DEFINER=root@localhost FUNCTION g() RETURNS int
CREATE DEFINER='hoch komma'@'%' FUNCTION h() RETURNS int
CREATE DEFINER="doppelt"@"host.example" FUNCTION i() RETURNS int
CREATE DEFINER=`gemischt`@'localhost' FUNCTION j() RETURNS int
CREATE DEFINER = `mit leerraum` @ `localhost` FUNCTION k() RETURNS int
CREATE DEFINER=CURRENT_USER FUNCTION l() RETURNS int
CREATE DEFINER=CURRENT_USER() FUNCTION m() RETURNS int
CREATE DEFINER=<seltsam>@<host> FUNCTION n() RETURNS int
INSERT INTO `wp_posts` VALUES (1,'Text mit DEFINER=`root`@`localhost` im Inhalt'),(2,'CREATE DEFINER=`a`@`b` x');
(3,'neue Zeile je Datensatz, DEFINER=`root`@`localhost`'),
  `spalte` varchar(50) DEFAULT 'DEFINER=a@b',
EOF
    cat > "$dir/soll.sql" <<'EOF'
/*M!999999\- enable the sandbox mode */ 
/*!50013 DEFINER=CURRENT_USER SQL SECURITY DEFINER */
/*!50003 CREATE*/ /*!50017 DEFINER=CURRENT_USER*/ /*!50003 TRIGGER `t` BEFORE INSERT ON `a` FOR EACH ROW SET NEW.x=1 */;;
CREATE DEFINER=CURRENT_USER PROCEDURE `p`()
CREATE ALGORITHM=UNDEFINED DEFINER=CURRENT_USER SQL SECURITY DEFINER VIEW `v` AS select 1 AS `a`;
/*!50106 CREATE*/ /*!50117 DEFINER=CURRENT_USER*/ /*!50106 EVENT `e` ON SCHEDULE EVERY 1 DAY DO select 1 */ ;;
CREATE DEFINER=CURRENT_USER FUNCTION `f`() RETURNS int
CREATE DEFINER=CURRENT_USER FUNCTION g() RETURNS int
CREATE DEFINER=CURRENT_USER FUNCTION h() RETURNS int
CREATE DEFINER=CURRENT_USER FUNCTION i() RETURNS int
CREATE DEFINER=CURRENT_USER FUNCTION j() RETURNS int
CREATE DEFINER=CURRENT_USER FUNCTION k() RETURNS int
CREATE DEFINER=CURRENT_USER FUNCTION l() RETURNS int
CREATE DEFINER=CURRENT_USER() FUNCTION m() RETURNS int
CREATE DEFINER=<seltsam>@<host> FUNCTION n() RETURNS int
INSERT INTO `wp_posts` VALUES (1,'Text mit DEFINER=`root`@`localhost` im Inhalt'),(2,'CREATE DEFINER=`a`@`b` x');
(3,'neue Zeile je Datensatz, DEFINER=`root`@`localhost`'),
  `spalte` varchar(50) DEFAULT 'DEFINER=a@b',
EOF
    local unbekannt
    unbekannt="$( set +u; source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1; sql_dump_definer_bereinigen "$dir/ein.sql" || { echo "fehlgeschlagen"; exit 0; }; echo "$DEFINER_UNBEKANNT" )"
    if ! diff "$dir/soll.sql" "$dir/ein.sql" > "$dir/diff.txt"; then
        cat "$dir/diff.txt"
        fail "DEFINER-Bereinigung liefert nicht das erwartete Ergebnis"
        return 1
    fi
    [ "$unbekannt" = "1" ] || { fail "Unbekannte Schreibweisen: gemeldet '$unbekannt' statt 1"; return 1; }
    [ -z "$(ls "$dir"/ein.sql.tmp.* 2>/dev/null)" ] || { fail "Temporäre Datei blieb liegen"; return 1; }

    # Scheitert die Bearbeitung (hier: leere Datei), bleibt die Datei unangetastet und es wird ein Fehler gemeldet
    : > "$dir/leer.sql"
    local rc=0
    ( set +u; source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1; sql_dump_definer_bereinigen "$dir/leer.sql" ) || rc=$?
    [ "$rc" -eq 1 ] || { fail "Gescheiterte Bearbeitung meldet Exit-Code $rc statt 1"; return 1; }
    [ -z "$(ls "$dir"/leer.sql.tmp.* 2>/dev/null)" ] || fail "Temporäre Datei blieb nach dem Fehler liegen"
}

t_nachbearbeitung_scheitert_ist_warnung() {
    need_db || return $?
    local dir
    dir="$(new_workdir nachb)"
    db_env_lines | write_env "$dir" "nachb"
    cat > "$dir/nachbearbeitung_defekt.sh" <<'EOF'
#!/bin/bash
cd "$(dirname "$0")" || exit 1
source ./backup_full_db_files_zip.sh --source-only >/dev/null 2>&1
sql_dump_definer_bereinigen() { return 1; }
overall_exitcode=0
all_project_json_results=()
run_backup_for_project "$PWD/.env.nachb" < /dev/null
exit "$overall_exitcode"
EOF
    create_test_database || { fail "Testdatenbank konnte nicht angelegt werden"; return 1; }
    local out rc=0
    out="$(DEFAULT_SCOPE=db bash "$dir/nachbearbeitung_defekt.sh" 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] || { printf '%s\n' "$out" | tail -n 12; fail "Gescheiterte Nachbearbeitung -> Exit-Code $rc statt 1 (Warnung)"; return 1; }
    [[ "$out" == *"Nachbearbeitung des Dumps ist fehlgeschlagen"* ]] || { fail "Die gescheiterte Nachbearbeitung wird nicht gemeldet"; return 1; }
    [[ "$out" != *"erledigt."* ]] || { fail "Trotz Fehler steht 'erledigt.' in der Ausgabe"; return 1; }
    local dump_zip
    dump_zip="$(ls "$dir/nachb/nachb_"*"_${TEST_DB_NAME}.sql.zip" 2>/dev/null | tail -n 1)"
    # Bewusst über eine Variable statt 'unzip -p | grep -q' (SIGPIPE unter pipefail)
    local dump_ende=""
    [ -n "$dump_zip" ] && dump_ende="$(unzip -p "$dump_zip" | tail -n 5)"
    [[ "$dump_ende" == *"Dump completed"* ]] || fail "Der unbearbeitete Dump fehlt oder ist unvollständig"
}

t_events_ohne_recht() {
    need_db || return $?
    need_php || return $?
    create_test_database || { fail "Testdatenbank konnte nicht angelegt werden"; return 1; }
    arm_benutzer_anlegen "SELECT, LOCK TABLES, SHOW VIEW, TRIGGER" || { skip "Test-Datenbankbenutzer darf keine Benutzer anlegen"; return $?; }
    local dir out rc
    # mysqldump / mariadb-dump
    local found_bin
    found_bin="$( set +u; source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1; find_mysqldump_bin 2>/dev/null || true )"
    if [ -n "$found_bin" ] && [ "$found_bin" != "php-fallback" ]; then
        dir="$(new_workdir ev_dump)"
        arm_env_lines | write_env "$dir" "evdump"
        rc=0
        out="$(run_script "$dir" --project=evdump --scope=db 2>&1)" || rc=$?
        [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 12; fail "mysqldump ohne Recht EVENT -> Exit-Code $rc statt 0"; return 1; }
        [[ "$out" == *"Die Datenbank wird ohne Events gesichert"* ]] || { fail "mysqldump: Hinweis auf fehlende Events fehlt"; return 1; }
        local dump_text
        dump_text="$(unzip -p "$dir"/evdump/evdump_*.sql.zip)"
        [[ "$dump_text" == *"auftrag_neu"* ]] || { fail "mysqldump ohne Recht EVENT: Trigger fehlt im Dump"; return 1; }
        [ "$(json_get "$dir/status/evdump.last.json" '$j["status"]')" = "ok" ] || { fail "mysqldump ohne Recht EVENT: Status ist nicht ok"; return 1; }
        [[ "$(json_get "$dir/status/evdump.last.json" '$j["hinweise"][0] ?? ""')" == *"Events der Datenbank"*"Recht EVENT fehlt"* ]] || { fail "mysqldump ohne Recht EVENT: Hinweis fehlt in der Statusdatei"; return 1; }
    fi
}


t_restore_mit_altem_client() {
    need_db || return $?
    local found_bin
    found_bin="$( set +u; source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1; find_mysqldump_bin 2>/dev/null || true )"
    [ -n "$found_bin" ] && [ "$found_bin" != "php-fallback" ] || { skip "weder mysqldump noch mariadb-dump gefunden"; return $?; }
    local dir
    dir="$(new_workdir alt_client)"
    db_env_lines | write_env "$dir" "altclient"
    create_test_database || { fail "Testdatenbank konnte nicht angelegt werden"; return 1; }
    local before
    before="$(db_fingerprint)"
    run_script "$dir" --project=altclient --scope=db >/dev/null 2>&1 || { fail "Backup für den Test fehlgeschlagen"; return 1; }
    local dump_zip
    dump_zip="$(ls "$dir"/altclient/altclient_*.sql.zip | tail -n 1)"
    # Für den Test braucht der Dump die Sandbox-Zeile. Schreibt das vorhandene Dump-Werkzeug sie nicht, wird sie ergänzt.
    local dump_anfang
    dump_anfang="$(unzip -p "$dump_zip" 2>/dev/null | head -n 1 || true)"
    if [[ "$dump_anfang" != *"enable the sandbox mode"* ]]; then
        ( cd / && unzip -q -o "$dump_zip" -d "$dir/umbau" ) || { fail "Dump ließ sich nicht entpacken"; return 1; }
        local sql_pfad
        sql_pfad="$(find "$dir/umbau" -name '*.sql' -type f | head -n 1)"
        { printf '%s\n' '/*M!999999\- enable the sandbox mode */ '; cat "$sql_pfad"; } > "$sql_pfad.neu" && mv "$sql_pfad.neu" "$sql_pfad"
        rm -f "$dump_zip"
        ( cd "$(dirname "$sql_pfad")" && zip -q "$dump_zip" "$(basename "$sql_pfad")" ) || { fail "Dump ließ sich nicht neu packen"; return 1; }
    fi

    # Nachgestellter alter Client: kennt --sandbox nicht und scheitert an der Sandbox-Zeile wie ein echter
    mkdir -p "$dir/altbin"
    cat > "$dir/altbin/mysql" <<EOF
#!/bin/bash
echo "\$*" >> "$dir/altbin/aufrufe.txt"
for arg in "\$@"; do
    if [ "\$arg" = "--sandbox" ]; then echo "mysql: unknown option '--sandbox'" >&2; exit 2; fi
done
for arg in "\$@"; do
    if [ "\$arg" = "--help" ]; then exec "$MYSQL_CLIENT" "\$@"; fi
done
eingabe="$dir/altbin/eingabe.\$\$"
cat > "\$eingabe"
if head -n 1 "\$eingabe" | grep -q 'enable the sandbox mode'; then
    echo "ERROR at line 1: Unknown command '\\-'." >&2
    rm -f "\$eingabe"
    exit 1
fi
"$MYSQL_CLIENT" "\$@" < "\$eingabe"
rc=\$?
rm -f "\$eingabe"
exit \$rc
EOF
    chmod +x "$dir/altbin/mysql"

    wipe_test_database || { fail "Testdatenbank konnte nicht geleert werden"; return 1; }
    local rout rrc=0
    rout="$( cd "$dir" && printf '1\nja\n' | PATH="$dir/altbin:$PATH" bash ./backup_full_db_files_zip.sh --restore --project=altclient 2>&1 )" || rrc=$?
    [ "$rrc" -eq 0 ] || { printf '%s\n' "$rout" | tail -n 12; fail "Restore mit altem Client endete mit Exit-Code $rrc"; return 1; }
    [[ "$rout" == *"Sandbox-Zeile am Anfang des Dumps wird beim Einspielen übersprungen"* ]] || { fail "Hinweis auf die übersprungene Sandbox-Zeile fehlt"; return 1; }
    grep -q -- "--binary-mode" "$dir/altbin/aufrufe.txt" || { fail "Der alte Client wurde ohne --binary-mode aufgerufen"; return 1; }
    grep -q -- "--default-character-set=utf8mb4" "$dir/altbin/aufrufe.txt" || { fail "Restore ohne festen Zeichensatz (utf8mb4)"; return 1; }
    local after
    after="$(db_fingerprint)"
    [ "$before" = "$after" ] || { fail "Mit altem Client wiederhergestellte Datenbank weicht vom Original ab"; return 1; }
}

t_db_fehler_falsches_passwort() {
    need_db || return $?
    create_test_database || { fail "Testdatenbank konnte nicht angelegt werden"; return 1; }
    local dir
    dir="$(new_workdir db_fail)"
    cat <<EOF | write_env "$dir" "dbfail"
DB_COUNT='1'
DB_1_HOST='$TEST_DB_HOST'
DB_1_NAME='$TEST_DB_NAME'
DB_1_USER='$TEST_DB_USER'
DB_1_PASSWORD='definitiv-falsches-passwort-$$'
EOF
    local rc=0
    run_script "$dir" --project=dbfail --scope=db >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || { fail "Falsches DB-Passwort -> Exit-Code $rc statt 2"; return 1; }
    local leftover
    leftover="$(find "$dir/dbfail" -type f ! -name '.htaccess' 2>/dev/null | wc -l | tr -d ' ')"
    [ "$leftover" = "0" ] || fail "Nach fehlgeschlagenem Dump liegen noch $leftover Datei(en) im Backup-Ordner"
}

t_zwei_datenbanken() {
    need_db || return $?
    create_test_database "$TEST_DB_NAME" || { fail "Testdatenbank 1 konnte nicht angelegt werden"; return 1; }
    sql "" "DROP DATABASE IF EXISTS \`${TEST_DB_NAME}_b\`; CREATE DATABASE \`${TEST_DB_NAME}_b\`;" || return 1
    sql "${TEST_DB_NAME}_b" "CREATE TABLE zweite (id INT PRIMARY KEY, t VARCHAR(20)); INSERT INTO zweite VALUES (1,'eins'),(2,'zwei');" || return 1
    local dir
    dir="$(new_workdir zwei_dbs)"
    cat <<EOF | write_env "$dir" "zweidb"
DB_COUNT='2'
DB_1_HOST='$TEST_DB_HOST'
DB_1_NAME='$TEST_DB_NAME'
DB_1_USER='$TEST_DB_USER'
DB_1_PASSWORD='$TEST_DB_PASSWORD'
DB_2_HOST='$TEST_DB_HOST'
DB_2_NAME='${TEST_DB_NAME}_b'
DB_2_USER='$TEST_DB_USER'
DB_2_PASSWORD='$TEST_DB_PASSWORD'
EOF
    local rc=0 out
    out="$(run_script "$dir" --project=zweidb --scope=db 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 8; fail "Backup mit zwei Datenbanken endete mit $rc"; return 1; }
    local n
    n="$(ls "$dir/zweidb/"*.sql.zip 2>/dev/null | wc -l | tr -d ' ')"
    [ "$n" = "2" ] || { fail "Erwartet 2 Dump-Dateien, gefunden $n"; return 1; }
    # Beide Dumps tragen denselben Laufzeitstempel (ein Satz)
    local stamps
    stamps="$(ls "$dir/zweidb/" | grep '\.sql\.zip$' | sed 's/^zweidb_\([0-9_-]\{19\}\)_.*/\1/' | sort -u | wc -l | tr -d ' ')"
    [ "$stamps" = "1" ] || fail "Die Dumps eines Laufs tragen unterschiedliche Zeitstempel"
}

# ===========================================================================
# Teil D: Ablauf, Projekte, Sperren, Datei-Sicherung
# ===========================================================================

make_site() {
    local site="$1"
    mkdir -p "$site/wp-content/uploads/2026" "$site/wp-content/cache/seiten" "$site/unterordner"
    echo "<?php // index" > "$site/index.php"
    echo "bild" > "$site/wp-content/uploads/2026/bild.jpg"
    echo "cache" > "$site/wp-content/cache/seiten/cache.html"
    echo "log" > "$site/unterordner/debug.log"
    echo "inhalt mit leerzeichen" > "$site/unterordner/datei mit leerzeichen.txt"
}

t_dateien_sichern_und_ausschluesse() {
    local dir
    dir="$(new_workdir files_basic)"
    make_site "$dir/site_src"
    cat <<EOF | write_env "$dir" "dateien"
DB_COUNT='0'
SOURCE_FILES_DIR='$dir/site_src'
SOURCE_FILES_DIR_IGNORE=('*/wp-content/cache/*' '*/*.log')
EOF
    local rc=0 out
    out="$(run_script "$dir" --project=dateien --scope=dateien 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 10; fail "Datei-Backup endete mit $rc"; return 1; }
    local zipf
    zipf="$(ls "$dir/dateien/"*_files.zip 2>/dev/null | tail -n 1)"
    [ -n "$zipf" ] || { fail "Kein Datei-ZIP erzeugt"; return 1; }
    local listing
    listing="$(unzip -Z1 "$zipf")"
    grep -q 'site_src/index.php$' <<< "$listing" || { fail "index.php fehlt im ZIP"; return 1; }
    grep -q 'uploads/2026/bild.jpg$' <<< "$listing" || { fail "Upload fehlt im ZIP"; return 1; }
    grep -q 'datei mit leerzeichen.txt$' <<< "$listing" || { fail "Datei mit Leerzeichen fehlt im ZIP"; return 1; }
    grep -q 'cache.html$' <<< "$listing" && { fail "Ausgeschlossener Cache ist im ZIP"; return 1; }
    grep -q 'debug.log$' <<< "$listing" && { fail "Ausgeschlossene Log-Datei ist im ZIP"; return 1; }
    # Status-JSON
    [ -s "$dir/status/dateien.last.json" ] || { fail "Status-JSON fehlt"; return 1; }
    if command -v php >/dev/null 2>&1; then
        [ "$(json_get "$dir/status/dateien.last.json" '$j["exitcode"]')" = "0" ] || { fail "Status-JSON: exitcode != 0"; return 1; }
        [ "$(json_get "$dir/status/dateien.last.json" 'json_encode($j["hinweise"] ?? null)')" = "[]" ] || { fail "Status-JSON: Feld hinweise fehlt oder ist nicht leer"; return 1; }
        [ "$(json_get "$dir/status/dateien.last.json" '$j["dateien"][0]["geprueft"]')" = "true" ] || { fail "Status-JSON: Datei nicht als geprüft markiert"; return 1; }
    fi
    return 0
}

# Liegt der Skriptordner im gesicherten Website-Ordner, dürfen frühere Backups nicht mit eingepackt werden
t_kein_backup_im_backup() {
    local site="$TEST_TMP/selbst/site"
    make_site "$site"
    mkdir -p "$site/backup"
    cp "$MAIN_SCRIPT" "$site/backup/backup_full_db_files_zip.sh"
    local dir="$site/backup"
    cat <<EOF | write_env "$dir" "selbst"
DB_COUNT='0'
SOURCE_FILES_DIR='$site'
EOF
    cat <<EOF | write_env "$dir" "anderes"
DB_COUNT='0'
SOURCE_FILES_DIR='$site'
EOF
    mkdir -p "$dir/anderes"
    echo "altes backup eines anderen projekts" > "$dir/anderes/anderes_2026-01-01_03-00-00_files.zip"

    local rc=0
    run_script "$dir" --project=selbst --scope=dateien >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ] || { fail "Erster Lauf endete mit $rc"; return 1; }
    sleep 1
    rc=0
    run_script "$dir" --project=selbst --scope=dateien >/dev/null 2>&1 || rc=$?
    [ "$rc" -le 1 ] || { fail "Zweiter Lauf endete mit $rc"; return 1; }

    local newest listing
    newest="$(ls "$dir/selbst/"*_files.zip | tail -n 1)"
    [ "$(ls "$dir/selbst/"*_files.zip | wc -l | tr -d ' ')" = "2" ] || { fail "Es wurden nicht zwei Datei-ZIPs erzeugt"; return 1; }
    listing="$(unzip -Z1 "$newest")"
    grep -q '_files\.zip$' <<< "$listing" && { grep '_files\.zip$' <<< "$listing" | head -n 3; fail "Das neue ZIP enthält frühere Backup-ZIPs"; return 1; }
    grep -q '/backup/log/' <<< "$listing" && { fail "Das neue ZIP enthält den Log-Ordner des Skripts"; return 1; }
    grep -q 'site/index.php$' <<< "$listing" || { fail "Website-Dateien fehlen im ZIP"; return 1; }
    grep -q 'site/wp-content/uploads/2026/bild.jpg$' <<< "$listing" || { fail "Uploads fehlen im ZIP"; return 1; }
    return 0
}

t_bak_wird_nicht_gesichert() {
    need_php || return $?
    local dir
    dir="$(new_workdir bak)"
    make_site "$dir/site_src"
    cat <<EOF | write_env "$dir" "kunde"
DB_COUNT='0'
SOURCE_FILES_DIR='$dir/site_src'
EOF
    cp "$dir/.env.kunde" "$dir/.env.kunde.bak"
    cp "$dir/.env.kunde" "$dir/.env.kunde.tmp.4711"
    local json rc=0
    json="$(run_script "$dir" --project=alle --scope=dateien --json 2>/dev/null)" || rc=$?
    [ "$rc" -eq 0 ] || { fail "--project=alle endete mit $rc"; return 1; }
    echo "$json" > "$dir/out.json"
    local count
    count="$(json_get "$dir/out.json" 'count($j)')" || { fail "--json lieferte kein gültiges JSON"; return 1; }
    [ "$count" = "1" ] || { fail "Es wurden $count Projekte gesichert, erwartet 1 (ohne .bak/.tmp)"; return 1; }
    [ "$(ls "$dir/kunde/"*_files.zip | wc -l | tr -d ' ')" = "1" ] || fail "Im Backup-Ordner liegt nicht genau ein Datei-ZIP"
}

t_json_und_quiet() {
    need_php || return $?
    local dir
    dir="$(new_workdir jsonquiet)"
    make_site "$dir/site_src"
    cat <<EOF | write_env "$dir" "jq"
DB_COUNT='0'
SOURCE_FILES_DIR='$dir/site_src'
EOF
    local out rc=0
    out="$(run_script "$dir" --project=jq --json 2>/dev/null)" || rc=$?
    [ "$rc" -eq 0 ] || { fail "--json-Lauf endete mit $rc"; return 1; }
    echo "$out" > "$dir/single.json"
    [ "$(json_get "$dir/single.json" '$j["projekt"]')" = "jq" ] || { fail "stdout bei --json ist kein reines Projekt-JSON"; return 1; }
    [ "$(json_get "$dir/single.json" '$j["retention"]["modus"]')" = "aus" ] || { fail "retention.modus fehlt/falsch"; return 1; }

    sleep 1
    rc=0
    out="$(run_script "$dir" --project=jq --quiet 2>/dev/null)" || rc=$?
    [ "$rc" -le 1 ] || { fail "--quiet-Lauf endete mit $rc"; return 1; }
    [ "$(printf '%s\n' "$out" | grep -c .)" = "1" ] || { printf '%s\n' "$out" | head -n 5; fail "--quiet gibt nicht genau eine Zeile aus"; return 1; }
    [[ "$out" == "Backup beendet:"* ]] || fail "--quiet-Zusammenfassung fehlt"
}

t_sperre_gegen_parallele_laeufe() {
    local dir
    dir="$(new_workdir lock)"
    make_site "$dir/site_src"
    cat <<EOF | write_env "$dir" "lockp"
DB_COUNT='0'
SOURCE_FILES_DIR='$dir/site_src'
EOF
    # 1. Sperre eines laufenden Prozesses -> Lauf wird mit Exit-Code 2 übersprungen
    sleep 60 &
    local holder=$!
    mkdir "$dir/.lockp.backup.lock"
    echo "$holder" > "$dir/.lockp.backup.lock/pid.lock"
    local rc=0 out
    out="$(run_script "$dir" --project=lockp --scope=dateien 2>&1)" || rc=$?
    kill "$holder" >/dev/null 2>&1; wait "$holder" 2>/dev/null
    [ "$rc" -eq 2 ] || { fail "Lauf trotz aktiver Sperre: Exit-Code $rc statt 2"; return 1; }
    [[ "$out" == *"läuft bereits ein Backup"* ]] || { fail "Hinweis auf laufendes Backup fehlt"; return 1; }
    ls "$dir/lockp/"*_files.zip >/dev/null 2>&1 && { fail "Trotz Sperre wurde ein Backup erzeugt"; return 1; }
    [ -d "$dir/.lockp.backup.lock" ] || { fail "Fremde Sperre wurde entfernt"; return 1; }

    # 2. Verwaiste Sperre (Prozess existiert nicht mehr) -> wird übernommen, Lauf klappt, Sperre danach weg
    echo "$holder" > "$dir/.lockp.backup.lock/pid.lock"
    rc=0
    out="$(run_script "$dir" --project=lockp --scope=dateien 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 8; fail "Lauf mit verwaister Sperre endete mit $rc"; return 1; }
    ls "$dir/lockp/"*_files.zip >/dev/null 2>&1 || { fail "Kein Backup nach Übernahme der verwaisten Sperre"; return 1; }
    [ ! -e "$dir/.lockp.backup.lock" ] || { fail "Sperre wurde nach dem Lauf nicht freigegeben"; return 1; }
    return 0
}

t_sperre_wird_bei_abbruch_entfernt() {
    local dir
    dir="$(new_workdir lock_abbruch)"
    mkdir -p "$dir/site_src"
    # Großer Quellordner, damit zip lange genug läuft
    local i
    for i in 1 2 3 4 5 6; do head -c 30000000 /dev/urandom > "$dir/site_src/gross_$i.bin"; done
    cat <<EOF | write_env "$dir" "abbruch"
DB_COUNT='0'
SOURCE_FILES_DIR='$dir/site_src'
EOF
    ( cd "$dir" && exec bash ./backup_full_db_files_zip.sh --project=abbruch --scope=dateien < /dev/null >/dev/null 2>&1 ) &
    local pid=$!
    local waited=0
    while [ ! -d "$dir/.abbruch.backup.lock" ] && [ "$waited" -lt 50 ]; do sleep 0.1; waited=$((waited + 1)); done
    [ -d "$dir/.abbruch.backup.lock" ] || { kill "$pid" 2>/dev/null; fail "Sperre wurde nicht angelegt"; return 1; }
    kill -TERM "$pid" 2>/dev/null
    waited=0
    while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt 100 ]; do sleep 0.1; waited=$((waited + 1)); done
    wait "$pid" 2>/dev/null
    waited=0
    while [ -e "$dir/.abbruch.backup.lock" ] && [ "$waited" -lt 30 ]; do sleep 0.1; waited=$((waited + 1)); done
    [ ! -e "$dir/.abbruch.backup.lock" ] || fail "Sperre blieb nach Abbruch (SIGTERM) liegen"
}

# Eine Datei mit fehlgeschlagener Selbstprüfung wird als .defekt markiert und zählt nicht als Satz
t_defekte_datei_wird_markiert() {
    local dir
    dir="$(new_workdir defekt)"
    make_site "$dir/site_src"
    cat <<EOF | write_env "$dir" "defekt"
DB_COUNT='0'
SOURCE_FILES_DIR='$dir/site_src'
EOF
    # zip-Attrappe: erzeugt eine Datei, die kein gültiges ZIP ist
    mkdir -p "$dir/fakebin"
    cat > "$dir/fakebin/zip" <<'EOF'
#!/bin/bash
for a in "$@"; do case "$a" in *.zip) echo "das ist kein zip-archiv" > "$a"; exit 0 ;; esac; done
exit 0
EOF
    chmod +x "$dir/fakebin/zip"
    local rc=0
    ( cd "$dir" && PATH="$dir/fakebin:$PATH" bash ./backup_full_db_files_zip.sh --project=defekt --scope=dateien < /dev/null >/dev/null 2>&1 ) || rc=$?
    [ "$rc" -eq 2 ] || { fail "Lauf mit defektem ZIP endete mit $rc statt 2"; return 1; }
    ls "$dir/defekt/"*_files.zip.defekt >/dev/null 2>&1 || { ls -la "$dir/defekt"; fail "Defekte Datei wurde nicht als .defekt markiert"; return 1; }
    ls "$dir/defekt/"*_files.zip >/dev/null 2>&1 && { fail "Defekte Datei liegt weiterhin unter ihrem regulären Namen vor"; return 1; }
    if command -v php >/dev/null 2>&1; then
        [ "$(json_get "$dir/status/defekt.last.json" '$j["dateien"][0]["geprueft"]')" = "false" ] || { fail "Status-JSON markiert die Datei nicht als ungeprüft"; return 1; }
        [[ "$(json_get "$dir/status/defekt.last.json" '$j["dateien"][0]["pfad"]')" == *.defekt ]] || { fail "Status-JSON nennt nicht den .defekt-Pfad"; return 1; }
    fi
    # In der Aufbewahrungs-Vorschau taucht die defekte Datei nicht als Satz auf
    local dry
    dry="$(run_script "$dir" --retention-dry-run --project=defekt 2>&1)"
    grep -q '^lokal .*keine Backups' <<< "$dry" || { printf '%s\n' "$dry" | grep '^lokal'; fail "Defekte Datei zählt in der Vorschau als Satz"; return 1; }
    return 0
}

t_abschluss_groesse_und_dauer() {
    need_php || return $?
    local dir
    dir="$(new_workdir abschluss_groesse)"
    make_site "$dir/site_a"
    make_site "$dir/site_b"
    # Eine etwas größere Datei (> 2 KB), damit Formatierung in KB/MB greift
    dd if=/dev/zero bs=1024 count=8 2>/dev/null | tr '\0' 'A' > "$dir/site_a/daten.txt"
    cat <<EOF | write_env "$dir" "alpha"
DB_COUNT='0'
SOURCE_FILES_DIR='$dir/site_a'
EOF
    cat <<EOF | write_env "$dir" "beta"
DB_COUNT='0'
SOURCE_FILES_DIR='$dir/site_b'
EOF

    # 1. Einzelprojekt: Dauer + menschenlesbare Einzel- und Gesamtgröße auf Konsole, im Log und im Status-JSON
    local out rc=0
    out="$(run_script "$dir" --project=alpha --scope=dateien 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 10; fail "Einzelprojekt-Backup endete mit $rc"; return 1; }
    [[ "$out" == *"Dauer des gesamten Backup-Vorgangs:"*" Sekunden"* ]] || { fail "Dauer fehlt in Abschlussausgabe"; return 1; }
    [[ "$out" == *"Größe der Backup-Dateien:"*"(1 Datei(en))"* ]] || { printf '%s\n' "$out" | tail -n 10; fail "Gesamtgröße fehlt in Abschlussausgabe"; return 1; }
    [[ "$out" == *"alpha_"*"_files.zip:"*" (Dateien)"* ]] || { printf '%s\n' "$out" | tail -n 10; fail "Einzeldatei mit menschenlesbarer Größe fehlt in Abschlussausgabe"; return 1; }
    grep -q "Zusammenfassung für Projekt 'alpha':" "$dir"/log/alpha_*.log || { fail "Projekt-Zusammenfassung fehlt im Logfile"; return 1; }
    grep -q "Backup-Dateien: " "$dir"/log/alpha_*.log || { fail "Backup-Größe fehlt im Logfile"; return 1; }
    [ -n "$(json_get "$dir/status/alpha.last.json" '$j["dateien"][0]["groesse_lesbar"]')" ] || { fail "groesse_lesbar fehlt im Status-JSON"; return 1; }
    [ "$(json_get "$dir/status/alpha.last.json" '($j["gesamt_bytes"] ?? 0) > 0')" = "true" ] || { fail "gesamt_bytes fehlt oder 0 im Status-JSON"; return 1; }
    [ -n "$(json_get "$dir/status/alpha.last.json" '$j["gesamt_groesse_lesbar"]')" ] || { fail "gesamt_groesse_lesbar fehlt im Status-JSON"; return 1; }

    # 2. Mehrere Projekte (--project=alle): zeigt beide Projekte und Gesamtzahl Dateien
    sleep 1
    rc=0
    out="$(run_script "$dir" --project=alle --scope=dateien 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 10; fail "--project=alle endete mit $rc"; return 1; }
    [[ "$out" == *"Größe der Backup-Dateien:"*"(2 Datei(en))"* ]] || { printf '%s\n' "$out" | tail -n 10; fail "Gesamtgröße über alle Projekte falsch"; return 1; }
    [[ "$out" == *"[alpha] alpha_"*"_files.zip:"* ]] || { printf '%s\n' "$out" | tail -n 10; fail "Projektzuordnung [alpha] fehlt in Gesamtausgabe"; return 1; }
    [[ "$out" == *"[beta] beta_"*"_files.zip:"* ]] || { printf '%s\n' "$out" | tail -n 10; fail "Projektzuordnung [beta] fehlt in Gesamtausgabe"; return 1; }

    # 3. --quiet enthält einzeilig Dauer und Backup-Größe
    sleep 1
    rc=0
    out="$(run_script "$dir" --project=alle --scope=dateien --quiet 2>/dev/null)" || rc=$?
    [ "$rc" -eq 0 ] || { fail "--quiet Lauf endete mit $rc"; return 1; }
    [ "$(printf '%s\n' "$out" | grep -c .)" = "1" ] || { fail "--quiet gibt nicht genau eine Zeile aus"; return 1; }
    [[ "$out" == *"Dauer "*" s, Backup-Größe "*"(2 Datei(en))"* ]] || { printf '%s\n' "$out"; fail "--quiet Ausgabe enthält nicht Dauer + Backup-Größe"; return 1; }

    # 4. Defekte Datei wird als DEFEKT markiert und nicht zur gültigen Gesamtgröße addiert
    mkdir -p "$dir/fakebin"
    cat > "$dir/fakebin/zip" <<'EOF'
#!/bin/bash
for a in "$@"; do case "$a" in *.zip) echo "kaputt" > "$a"; exit 0 ;; esac; done
exit 0
EOF
    chmod +x "$dir/fakebin/zip"
    rc=0
    out="$( cd "$dir" && PATH="$dir/fakebin:$PATH" bash ./backup_full_db_files_zip.sh --project=alpha --scope=dateien < /dev/null 2>&1 )" || rc=$?
    [ "$rc" -eq 2 ] || { fail "Defektes ZIP endete mit $rc statt 2"; return 1; }
    [[ "$out" == *"Größe der Backup-Dateien: 0 B (0 gültige Datei(en), 1 defekt)"* ]] || { printf '%s\n' "$out" | tail -n 10; fail "Defekte Datei falsch in Gesamtgröße gezählt"; return 1; }
    [[ "$out" == *".defekt:"*"DEFEKT"* ]] || { printf '%s\n' "$out" | tail -n 10; fail "DEFEKT-Kennzeichnung fehlt in Dateiliste"; return 1; }
    return 0
}

t_nicht_interaktiv_unbekanntes_projekt() {
    local dir
    dir="$(new_workdir unbekannt)"
    make_site "$dir/site_src"
    echo "DB_COUNT='0'" | write_env "$dir" "vorhanden"
    local rc=0
    run_script "$dir" --project=gibtsnicht >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || { fail "Unbekanntes Projekt im Cron-Modus -> $rc statt 2"; return 1; }
    [ ! -e "$dir/.env.gibtsnicht" ] || fail "Im nicht-interaktiven Modus wurde eine Konfiguration angelegt"
}

t_restore_ungueltige_auswahl() {
    need_db || return $?
    create_test_database || { fail "Testdatenbank konnte nicht angelegt werden"; return 1; }
    local dir
    dir="$(new_workdir restore_auswahl)"
    db_env_lines | write_env "$dir" "rsel"
    run_script "$dir" --project=rsel --scope=db >/dev/null 2>&1 || { fail "Backup für Restore-Test fehlgeschlagen"; return 1; }
    local before rc
    before="$(db_fingerprint)"
    # Leere Eingabe, 0, zu große Zahl und Text dürfen nie zu einem Import führen
    local answer
    for answer in "" "0" "99" "abc" "-1"; do
        rc=0
        ( cd "$dir" && printf '%s\nja\n' "$answer" | bash ./backup_full_db_files_zip.sh --restore --project=rsel >/dev/null 2>&1 ) || rc=$?
        [ "$rc" -ne 0 ] || { fail "Restore mit ungültiger Auswahl '$answer' wurde ausgeführt"; return 1; }
    done
    # Gültige Auswahl, aber Bestätigung verweigert
    rc=0
    ( cd "$dir" && printf '1\nnein\n' | bash ./backup_full_db_files_zip.sh --restore --project=rsel >/dev/null 2>&1 ) || rc=$?
    [ "$rc" -ne 0 ] || { fail "Restore ohne Bestätigung 'ja' wurde ausgeführt"; return 1; }
    [ "$before" = "$(db_fingerprint)" ] || fail "Datenbank wurde trotz ungültiger Auswahl verändert"
}

# Defektes Archiv, abgeschnittener Dump, Abbruch mitten im Restore: nie ein Import, kein entpackter Dump bleibt liegen
t_restore_prueft_archiv_und_raeumt_auf() {
    need_db || return $?
    create_test_database || { fail "Testdatenbank konnte nicht angelegt werden"; return 1; }
    local dir
    dir="$(new_workdir restore_pruef)"
    db_env_lines | write_env "$dir" "rprf"
    run_script "$dir" --project=rprf --scope=db >/dev/null 2>&1 || { fail "Backup für Restore-Test fehlgeschlagen"; return 1; }
    local dump_zip
    dump_zip="$(ls "$dir"/rprf/rprf_*.sql.zip | tail -n 1)"
    local before rc out
    before="$(db_fingerprint)"
    local tmpd="$dir/tmp_restore"
    mkdir -p "$tmpd"

    # 1. Archiv abgeschnitten (defekt): unzip scheitert, nichts wird eingespielt
    local kaputt="$dir/rprf/kaputt.sql.zip"
    head -c "$(( $(wc -c < "$dump_zip") / 2 ))" "$dump_zip" > "$kaputt"
    rc=0; out="$( cd "$dir" && printf 'm\n%s\nja\n' "$kaputt" | TMPDIR="$tmpd" bash ./backup_full_db_files_zip.sh --restore --project=rprf 2>&1 )" || rc=$?
    [ "$rc" -ne 0 ] || { fail "Restore aus defektem Archiv endete mit 0"; return 1; }
    [[ "$out" == *"nicht vollständig entpacken"* || "$out" == *"unvollständig"* ]] || { printf '%s\n' "$out" | tail -n 6; fail "Keine Meldung zum defekten Archiv"; return 1; }
    [ "$before" = "$(db_fingerprint)" ] || { fail "Defektes Archiv hat die Datenbank verändert"; return 1; }
    [ -z "$(ls -A "$tmpd")" ] || { fail "Nach defektem Archiv blieb etwas im temporären Ordner"; return 1; }

    # 2. Dump ohne Schluss (abgeschnitten, aber gültiges Archiv): wird abgelehnt
    mkdir -p "$dir/halb"
    unzip -p "$dump_zip" | head -n 20 > "$dir/halb/halb.sql"
    rc=0; out="$( cd "$dir" && printf 'm\n%s\nja\n' "$dir/halb/halb.sql" | TMPDIR="$tmpd" bash ./backup_full_db_files_zip.sh --restore --project=rprf 2>&1 )" || rc=$?
    [ "$rc" -ne 0 ] && [[ "$out" == *"Dump completed"* ]] || { printf '%s\n' "$out" | tail -n 6; fail "Abgeschnittener Dump wurde nicht abgelehnt (Exit $rc)"; return 1; }
    [ "$before" = "$(db_fingerprint)" ] || { fail "Abgeschnittener Dump hat die Datenbank verändert"; return 1; }

    # 3. Abbruch (TERM) an der Rückfrage: Der entpackte Dump wird gelöscht
    mkfifo "$dir/ein"
    ( cd "$dir" && TMPDIR="$tmpd" exec bash ./backup_full_db_files_zip.sh --restore --project=rprf < "$dir/ein" > /dev/null 2>&1 ) &
    local pid=$!
    exec 7> "$dir/ein"
    printf '1\n' >&7
    local w=0
    while [ -z "$(ls -A "$tmpd")" ] && [ "$w" -lt 50 ]; do sleep 0.2; w=$((w + 1)); done
    [ -n "$(ls -A "$tmpd")" ] || { exec 7>&-; kill "$pid" 2>/dev/null; fail "Restore hat nicht entpackt (Test kann den Abbruch nicht prüfen)"; return 1; }
    sleep 0.5
    kill -TERM "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    exec 7>&-
    [ -z "$(ls -A "$tmpd")" ] || { ls -la "$tmpd"; fail "Nach Abbruch blieb der entpackte Dump liegen"; return 1; }
    [ "$before" = "$(db_fingerprint)" ] || fail "Abbruch an der Rückfrage hat die Datenbank verändert"
}

# ===========================================================================
# Teil E: Übertragung per SFTP / rsync (privater sshd)
# ===========================================================================

t_sftp_verbindungstest() {
    need_sshd || return $?
    local dir
    dir="$(new_workdir sftp_test)"
    mkdir -p "$dir/remote"
    { echo "DB_COUNT='0'"; sftp_env_lines "$dir/remote"; } | write_env "$dir" "conn"
    local rc=0 out
    out="$(run_script "$dir" --test-remote --project=conn 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 8; fail "--test-remote meldet Fehler bei funktionierendem Ziel"; return 1; }
    { echo "DB_COUNT='0'"; sftp_env_lines "$dir/gibt_es_nicht"; } | write_env "$dir" "conn"
    rc=0
    run_script "$dir" --test-remote --project=conn >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "--test-remote meldet Erfolg bei fehlendem Zielverzeichnis"
}

t_sftp_upload_nur_neue_dateien() {
    need_sshd || return $?
    local dir
    dir="$(new_workdir sftp_upload)"
    make_site "$dir/site_src"
    mkdir -p "$dir/remote"
    { echo "DB_COUNT='0'"; echo "SOURCE_FILES_DIR='$dir/site_src'"; sftp_env_lines "$dir/remote"; } | write_env "$dir" "up"

    local rc=0 out
    out="$(run_script "$dir" --project=up --scope=dateien 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 12; fail "Erster Lauf mit SFTP endete mit $rc"; return 1; }
    local first
    first="$(ls "$dir/up/"*_files.zip | head -n 1)"
    [ -f "$dir/remote/$(basename "$first")" ] || { fail "Datei kam nicht auf dem Zielserver an"; return 1; }
    cmp -s "$first" "$dir/remote/$(basename "$first")" || { fail "Übertragene Datei unterscheidet sich vom Original"; return 1; }
    [ ! -e "$dir/remote/.htaccess" ] || { fail ".htaccess wurde übertragen"; return 1; }

    # Fremddatei und defekte Datei im Backup-Ordner dürfen nicht übertragen werden
    echo "fremd" > "$dir/up/notiz.txt"
    echo "defekt" > "$dir/up/up_2026-01-01_03-00-00_files.zip.defekt"
    # Unvollständig übertragene Datei (abweichende Größe) muss erneut übertragen werden
    echo "alt, vollständig lokal" > "$dir/up/up_2026-02-02_03-00-00_files.zip"
    echo "alt" > "$dir/remote/up_2026-02-02_03-00-00_files.zip"

    # Zeitstempel der bereits übertragenen Datei merken: sie darf nicht erneut hochgeladen werden
    touch -t 202001010000 "$dir/remote/$(basename "$first")"
    local mtime_before
    mtime_before="$(ls -l "$dir/remote/$(basename "$first")")"

    sleep 1
    rc=0
    out="$(run_script "$dir" --project=up --scope=dateien 2>&1)" || rc=$?
    [ "$rc" -le 1 ] || { printf '%s\n' "$out" | tail -n 12; fail "Zweiter Lauf mit SFTP endete mit $rc"; return 1; }
    [[ "$out" == *"zu übertragen: 2 Datei(en), bereits vollständig auf dem Zielserver: 1"* ]] || { printf '%s\n' "$out" | grep -i "übertragen"; fail "Zweiter Lauf: erwartet 2 neue + 1 vorhandene Datei"; return 1; }
    [ "$(ls -l "$dir/remote/$(basename "$first")")" = "$mtime_before" ] || { fail "Bereits vorhandene Datei wurde erneut hochgeladen"; return 1; }
    [ "$(ls "$dir/remote/" | grep -c '_files\.zip$')" = "3" ] || { ls "$dir/remote"; fail "Auf dem Zielserver liegen nicht genau 3 Backup-Dateien"; return 1; }
    cmp -s "$dir/up/up_2026-02-02_03-00-00_files.zip" "$dir/remote/up_2026-02-02_03-00-00_files.zip" || { fail "Unvollständige Remote-Datei wurde nicht ersetzt"; return 1; }
    [ ! -e "$dir/remote/notiz.txt" ] || { fail "Fremddatei wurde übertragen"; return 1; }
    ls "$dir/remote/"*.defekt >/dev/null 2>&1 && { fail "Defekte Datei wurde übertragen"; return 1; }
    ls "$dir"/.up_sftp_upload_batchfile_* >/dev/null 2>&1 && { fail "SFTP-Batchdatei blieb liegen"; return 1; }
    return 0
}

t_sftp_ziel_nicht_erreichbar_ist_warnung() {
    local dir
    dir="$(new_workdir sftp_down)"
    make_site "$dir/site_src"
    cat <<EOF | write_env "$dir" "down"
DB_COUNT='0'
SOURCE_FILES_DIR='$dir/site_src'
SFTP_HOST='127.0.0.1'
SFTP_PORT='1'
SFTP_USER='niemand'
SFTP_KEY='/nonexistent_key'
SFTP_PATH_TO_SSH_BINARY=''
DELETE_IF_TRANSMITTED='true'
EOF
    command -v sftp >/dev/null 2>&1 || { skip "sftp nicht installiert"; return $?; }
    local rc=0
    run_script "$dir" --project=down --scope=dateien >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ] || { fail "Unerreichbares SFTP-Ziel -> Exit-Code $rc statt 1 (Warnung)"; return 1; }
    ls "$dir/down/"*_files.zip >/dev/null 2>&1 || fail "Lokales Backup wurde trotz fehlgeschlagener Übertragung gelöscht"
}

t_loeschen_nach_uebertragung() {
    need_sshd || return $?
    local dir
    dir="$(new_workdir sftp_delete)"
    make_site "$dir/site_src"
    mkdir -p "$dir/remote" "$dir/del"
    { echo "DB_COUNT='0'"; echo "SOURCE_FILES_DIR='$dir/site_src'"; echo "DELETE_IF_TRANSMITTED='true'"; sftp_env_lines "$dir/remote"; } | write_env "$dir" "del"
    echo "fremd" > "$dir/del/notiz.txt"
    echo "defekt" > "$dir/del/del_$(ts_days_ago 1)_files.zip.defekt"
    echo "uralt defekt" > "$dir/del/del_$(ts_days_ago 30)_files.zip.defekt"
    local rc=0 out
    out="$(run_script "$dir" --project=del --scope=dateien 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 12; fail "Lauf endete mit $rc"; return 1; }
    ls "$dir/del/"*_files.zip >/dev/null 2>&1 && { fail "Lokale Backup-Datei wurde nach Übertragung nicht gelöscht"; return 1; }
    [ "$(ls "$dir/remote/" | grep -c '_files\.zip$')" = "1" ] || { fail "Backup liegt nicht auf dem Zielserver"; return 1; }
    [ -f "$dir/del/.htaccess" ] || { fail ".htaccess wurde gelöscht"; return 1; }
    [ -f "$dir/del/notiz.txt" ] || { fail "Fremddatei wurde gelöscht"; return 1; }
    [ -f "$dir/del/del_$(ts_days_ago 1)_files.zip.defekt" ] || { fail "Frische .defekt-Datei wurde gelöscht"; return 1; }
    [ ! -f "$dir/del/del_$(ts_days_ago 30)_files.zip.defekt" ] || { fail "30 Tage alte .defekt-Datei wurde nicht entfernt"; return 1; }
    return 0
}

# Aufbewahrung auf dem Zielserver: alte Sätze werden per SFTP gelöscht, fremde Dateien bleiben
t_remote_aufbewahrung() {
    need_sshd || return $?
    local dir
    dir="$(new_workdir remote_ret)"
    make_site "$dir/site_src"
    mkdir -p "$dir/remote"
    {
        echo "DB_COUNT='0'"
        echo "SOURCE_FILES_DIR='$dir/site_src'"
        echo "RETENTION_MODE='tage'"
        echo "KEEP_DAILY_DAYS=14"
        echo "KEEP_MIN_SETS=1"
        echo "RETENTION_REMOTE='yes'"
        sftp_env_lines "$dir/remote"
    } | write_env "$dir" "rret"
    local old_ts mid_ts
    old_ts="$(ts_days_ago 40)"
    mid_ts="$(ts_days_ago 5)"
    echo "alt" > "$dir/remote/rret_${old_ts}_files.zip"
    echo "mittel" > "$dir/remote/rret_${mid_ts}_files.zip"
    echo "fremd" > "$dir/remote/anderesprojekt_${old_ts}_files.zip"
    echo "fremd" > "$dir/remote/rret_notizen.txt"

    # Vorschau verändert nichts
    local dry
    dry="$(run_script "$dir" --retention-dry-run --project=rret 2>&1)"
    [ -f "$dir/remote/rret_${old_ts}_files.zip" ] || { fail "Dry-Run hat auf dem Zielserver gelöscht"; return 1; }
    grep -q "^remote .*${old_ts}.*LOESCHEN" <<< "$dry" || { printf '%s\n' "$dry" | grep '^remote'; fail "Dry-Run zeigt den alten Remote-Satz nicht als zu löschen"; return 1; }

    local rc=0 out
    out="$(run_script "$dir" --project=rret --scope=dateien 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 12; fail "Lauf endete mit $rc"; return 1; }
    [ ! -f "$dir/remote/rret_${old_ts}_files.zip" ] || { fail "40 Tage alter Remote-Satz wurde nicht gelöscht"; return 1; }
    [ -f "$dir/remote/rret_${mid_ts}_files.zip" ] || { fail "5 Tage alter Remote-Satz wurde gelöscht"; return 1; }
    [ -f "$dir/remote/anderesprojekt_${old_ts}_files.zip" ] || { fail "Backup eines anderen Projekts wurde auf dem Zielserver gelöscht"; return 1; }
    [ -f "$dir/remote/rret_notizen.txt" ] || { fail "Fremddatei wurde auf dem Zielserver gelöscht"; return 1; }
    [ "$(ls "$dir/remote/" | grep -c '^rret_.*_files\.zip$')" = "2" ] || { ls "$dir/remote"; fail "Erwartet 2 Sätze auf dem Zielserver"; return 1; }
    if command -v php >/dev/null 2>&1; then
        [ "$(json_get "$dir/status/rret.last.json" '$j["retention"]["remote"]["geloescht"]')" = "1" ] || { fail "Status-JSON: remote.geloescht != 1"; return 1; }
    fi
    return 0
}

t_rsync_upload_und_aufbewahrung() {
    need_sshd || return $?
    command -v rsync >/dev/null 2>&1 || { skip "rsync nicht installiert"; return $?; }
    local dir
    dir="$(new_workdir rsync_up)"
    make_site "$dir/site_src"
    mkdir -p "$dir/remote_rsync" "$dir/remote_sftp"
    {
        echo "DB_COUNT='0'"
        echo "SOURCE_FILES_DIR='$dir/site_src'"
        echo "RETENTION_MODE='tage'"
        echo "KEEP_DAILY_DAYS=14"
        echo "KEEP_MIN_SETS=1"
        rsync_env_lines "$dir/remote_rsync"
        sftp_env_lines "$dir/remote_sftp"
    } | write_env "$dir" "rs"
    local old_ts
    old_ts="$(ts_days_ago 40)"
    echo "alt" > "$dir/remote_rsync/rs_${old_ts}_files.zip"
    echo "alt" > "$dir/remote_sftp/rs_${old_ts}_files.zip"
    mkdir -p "$dir/rs"
    echo "defekt" > "$dir/rs/rs_$(ts_days_ago 1)_files.zip.defekt"

    local rc=0 out
    out="$(run_script "$dir" --project=rs --scope=dateien 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 15; fail "Lauf mit rsync + SFTP endete mit $rc"; return 1; }
    local f
    f="$(basename "$(ls "$dir/rs/"*_files.zip | tail -n 1)")"
    [ -f "$dir/remote_rsync/$f" ] || { fail "Datei kam per rsync nicht an"; return 1; }
    [ -f "$dir/remote_sftp/$f" ] || { fail "Datei kam per SFTP nicht an"; return 1; }
    [ ! -e "$dir/remote_rsync/.htaccess" ] || { fail ".htaccess wurde per rsync übertragen"; return 1; }
    ls "$dir/remote_rsync/"*.defekt >/dev/null 2>&1 && { fail "Defekte Datei wurde per rsync übertragen"; return 1; }
    # Aufbewahrung muss auf BEIDEN Zielen greifen
    [ ! -f "$dir/remote_sftp/rs_${old_ts}_files.zip" ] || { fail "Alter Satz auf dem SFTP-Ziel wurde nicht gelöscht"; return 1; }
    [ ! -f "$dir/remote_rsync/rs_${old_ts}_files.zip" ] || { fail "Alter Satz auf dem rsync-Ziel wurde nicht gelöscht"; return 1; }
    return 0
}

# ===========================================================================
# Teil F: Komplettlauf (Datenbank + Dateien + Übertragung + Aufbewahrung)
# ===========================================================================

t_komplettlauf() {
    need_db || return $?
    need_sshd || return $?
    need_php || return $?
    create_test_database || { fail "Testdatenbank konnte nicht angelegt werden"; return 1; }
    local dir
    dir="$(new_workdir komplett)"
    make_site "$dir/site_src"
    # WordPress-Konfiguration, damit die WP-Tabellenprüfung und die Pre-Checks greifen
    cat > "$dir/site_src/wp-config.php" <<EOF
<?php
define( 'DB_NAME', '$TEST_DB_NAME' );
define( 'DB_USER', '$TEST_DB_USER' );
define( 'DB_PASSWORD', '$TEST_DB_PASSWORD' );
define( 'DB_HOST', '$TEST_DB_HOST' );
\$table_prefix = 'wp_';
define( 'WP_DEBUG', false );
EOF
    mkdir -p "$dir/remote"
    {
        db_env_lines
        echo "SOURCE_FILES_DIR='$dir/site_src'"
        echo "SOURCE_FILES_DIR_IGNORE=('*/wp-content/cache/*')"
        echo "RETENTION_MODE='staffel'"
        echo "KEEP_DAILY_DAYS=30"
        echo "KEEP_WEEKLY_DAYS=90"
        echo "KEEP_MONTHLY_DAYS=365"
        echo "KEEP_MIN_SETS=3"
        sftp_env_lines "$dir/remote"
    } | write_env "$dir" "komplett"
    # RETENTION_MODE steht doppelt in der Datei (write_env setzt 'aus' vor) - die letzte Zuweisung gewinnt
    local old_ts
    old_ts="$(ts_days_ago 500)"
    mkdir -p "$dir/komplett"
    local n
    for n in 500 501 502 503; do
        echo "alt" > "$dir/komplett/komplett_$(ts_days_ago "$n")_files.zip"
        echo "alt" > "$dir/komplett/komplett_$(ts_days_ago "$n")_${TEST_DB_NAME}.sql.zip"
    done

    local json rc=0
    json="$(run_script "$dir" --project=komplett --json 2>"$dir/stderr.txt")" || rc=$?
    [ "$rc" -eq 1 ] || [ "$rc" -eq 0 ] || { tail -n 15 "$dir/stderr.txt"; fail "Komplettlauf endete mit $rc"; return 1; }
    echo "$json" > "$dir/out.json"
    [ "$(json_get "$dir/out.json" '$j["projekt"]')" = "komplett" ] || { fail "Kein gültiges JSON auf stdout"; return 1; }
    [ "$(json_get "$dir/out.json" 'count($j["dateien"])')" = "2" ] || { fail "Erwartet 2 erzeugte Dateien (DB + Dateien)"; return 1; }
    [ "$(json_get "$dir/out.json" '$j["dateien"][0]["geprueft"] && $j["dateien"][1]["geprueft"]')" = "true" ] || { fail "Nicht alle Dateien wurden erfolgreich geprüft"; return 1; }
    [ "$(json_get "$dir/out.json" 'count($j["fehler"])')" = "0" ] || { json_get "$dir/out.json" '$j["fehler"]'; fail "Lauf meldet Fehler"; return 1; }
    [ "$(json_get "$dir/out.json" '$j["uebertragen"]["ok"]')" = "true" ] || { fail "Übertragung nicht als erfolgreich gemeldet"; return 1; }
    [ "$(json_get "$dir/out.json" '$j["retention"]["modus"]')" = "staffel" ] || { fail "Aufbewahrungsmodus nicht 'staffel'"; return 1; }
    # 4 uralte Sätze: 3 fallen unter den Mindestbestand (neuer Satz + 2 alte), 2 werden gelöscht
    [ "$(json_get "$dir/out.json" '$j["retention"]["lokal"]["geloescht"]')" = "2" ] || { json_get "$dir/out.json" '$j["retention"]'; fail "Lokale Aufbewahrung: erwartet 2 gelöschte Sätze"; return 1; }
    [ "$(json_get "$dir/out.json" '$j["retention"]["remote"]["geloescht"]')" = "2" ] || { json_get "$dir/out.json" '$j["retention"]'; fail "Remote-Aufbewahrung: erwartet 2 gelöschte Sätze"; return 1; }
    [ "$(ls "$dir/komplett/" | grep -c '_files\.zip$')" = "3" ] || { fail "Lokal liegen nicht 3 Datei-ZIPs"; return 1; }
    [ "$(ls "$dir/remote/" | grep -c '_files\.zip$')" = "3" ] || { ls "$dir/remote"; fail "Remote liegen nicht 3 Datei-ZIPs"; return 1; }
    [ "$(ls "$dir/remote/" | grep -c '\.sql\.zip$')" = "3" ] || { fail "Remote liegen nicht 3 DB-Dumps"; return 1; }
    [ ! -e "$dir/.komplett.backup.lock" ] || { fail "Sperre blieb nach dem Lauf liegen"; return 1; }
    grep -q "WordPress erkannt" "$dir"/log/komplett_*.log || { fail "Pre-Check hat WordPress nicht erkannt"; return 1; }
    return 0
}

# ===========================================================================
# Teil G: Selbst-Aktualisierung (Self-Update)
# ===========================================================================
# Als "Repository" dient ein lokaler Ordner, der per file:// angesprochen wird (benötigt curl).

need_curl() {
    command -v curl >/dev/null 2>&1 || skip "curl nicht installiert (für file://-Testquelle nötig)"
}

installed_version() {
    sed -n "s/^SCRIPT_VERSION='\([0-9][0-9.]*\)'.*/\1/p" "$MAIN_SCRIPT" | head -n 1
}

file_sum() {
    cksum < "$1" | awk '{print $1 "-" $2}'
}

# Legt eine Test-Quelle an: make_update_source <ordner> <tag> [<tag> ...]
# Für jedes Tag wird eine Kopie des Skripts mit passender SCRIPT_VERSION abgelegt.
make_update_source() {
    local src="$1"
    shift
    mkdir -p "$src/raw"
    {
        echo "["
        local t first=1
        for t in "$@"; do
            [ "$first" -eq 1 ] || echo "  ,"
            first=0
            echo "  {"
            echo "    \"name\": \"$t\","
            echo "    \"commit\": { \"sha\": \"0000000000000000000000000000000000000000\", \"url\": \"https://example.invalid/x\" }"
            echo "  }"
        done
        echo "]"
    } > "$src/tags.json"
    local t
    for t in "$@"; do
        mkdir -p "$src/raw/$t"
        sed "s/^SCRIPT_VERSION='[0-9.]*'/SCRIPT_VERSION='${t#v}'/" "$MAIN_SCRIPT" > "$src/raw/$t/backup_full_db_files_zip.sh"
        printf '#!/bin/bash\n# update_wp %s\necho "update_wp %s"\n' "$t" "$t" > "$src/raw/$t/update_wp.sh"
        printf '# Changelog\n\n## [%s] - 2099-01-01\n\n### Behoben\n- Testeintrag fuer %s\n\n## [0.0.1] - 2000-01-01\n\n- uralt\n' "${t#v}" "$t" > "$src/raw/$t/CHANGELOG.md"
    done
}

# Führt das Skript mit der Test-Quelle aus: run_update <arbeitsordner> <quelle> <argumente...>
run_update() {
    local dir="$1"
    local src="$2"
    shift 2
    ( cd "$dir" && BACKUP_UPDATE_API_URL="file://$src/tags.json" BACKUP_UPDATE_RAW_BASE="file://$src/raw" bash ./backup_full_db_files_zip.sh "$@" < /dev/null )
}

# Arbeitsordner wie auf einem Kundenserver: beide Skripte, eine Projekt-Konfiguration, kein .git
new_update_workdir() {
    local dir
    dir="$(new_workdir "$1")"
    printf '#!/bin/bash\n# update_wp alt\necho "update_wp alt"\n' > "$dir/update_wp.sh"
    chmod 700 "$dir/update_wp.sh"
    echo "DB_COUNT='0'" | write_env "$dir" "kunde"
    echo "# Changelog alt" > "$dir/CHANGELOG.md"
    echo "$dir"
}

t_update_versionsvergleich() {
    (
        set +u
        # shellcheck source=/dev/null
        source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1 || exit 1
        newer() { version_is_newer "$1" "$2" || { echo "    FEHLER: $1 sollte neuer sein als $2" >&2; exit 1; }; }
        not_newer() { if version_is_newer "$1" "$2"; then echo "    FEHLER: $1 darf nicht neuer sein als $2" >&2; exit 1; fi; }
        newer "2.4.1" "2.4.0"
        newer "v2.10.0" "2.9.9"
        newer "3.0.0" "v2.99.99"
        newer "2.4.10" "2.4.9"
        not_newer "2.4.0" "2.4.0"
        not_newer "2.3.9" "2.4.0"
        not_newer "v1.99.0" "2.0.0"
        not_newer "2.4.08" "2.4.9"
        for ok in "2.4.0" "v2.4.0" "10.20.30"; do
            is_release_version "$ok" || { echo "    FEHLER: '$ok' sollte als Version gelten" >&2; exit 1; }
        done
        for bad in "main" "v2.4" "2.4.0-beta" "v2.4.0.1" "nightly" "" "v2.4.x" "../../etc"; do
            if is_release_version "$bad"; then echo "    FEHLER: '$bad' darf nicht als Version gelten" >&2; exit 1; fi
        done
    )
}

t_update_neuestes_tag() {
    need_curl || return $?
    local src="$TEST_TMP/upd_tags"
    make_update_source "$src" "v2.9.0" "v2.10.1" "v2.10.0"
    # Zusätzliche Tags, die keine Veröffentlichung sind, müssen ignoriert werden
    sed -i.bak 's/^\[$/[ { "name": "nightly" }, { "name": "v99.0.0-beta" }, { "name": "v3" },/' "$src/tags.json"
    local got
    got="$(
        set +u
        export BACKUP_UPDATE_API_URL="file://$src/tags.json"
        # shellcheck source=/dev/null
        source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1
        fetch_latest_release_tag 5
        echo "$?|$SELF_UPDATE_LATEST_TAG"
    )"
    [ "$got" = "0|v2.10.1" ] || { fail "Neuestes Tag: '$got' (erwartet '0|v2.10.1')"; return 1; }

    # Einzeilige (minifizierte) Antwort
    echo '[{"name":"v1.0.0","commit":{"sha":"a"}},{"name":"v1.2.0","commit":{"sha":"b"}}]' > "$src/mini.json"
    got="$(
        set +u
        export BACKUP_UPDATE_API_URL="file://$src/mini.json"
        # shellcheck source=/dev/null
        source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1
        fetch_latest_release_tag 5
        echo "$?|$SELF_UPDATE_LATEST_TAG"
    )"
    [ "$got" = "0|v1.2.0" ] || { fail "Minifizierte Tag-Liste: '$got'"; return 1; }

    # Keine Versions-Tags -> 2, Quelle nicht erreichbar -> 1
    echo '[ { "name": "nightly" } ]' > "$src/leer.json"
    got="$(
        set +u
        export BACKUP_UPDATE_API_URL="file://$src/leer.json"
        # shellcheck source=/dev/null
        source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1
        fetch_latest_release_tag 5
        echo "$?"
    )"
    [ "$got" = "2" ] || { fail "Ohne Versions-Tags: Rückgabe '$got' statt 2"; return 1; }
    got="$(
        set +u
        export BACKUP_UPDATE_API_URL="file://$src/gibt_es_nicht.json"
        # shellcheck source=/dev/null
        source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1
        fetch_latest_release_tag 5
        echo "$?"
    )"
    [ "$got" = "1" ] || { fail "Quelle nicht erreichbar: Rückgabe '$got' statt 1"; return 1; }
}

t_update_pruefen() {
    need_curl || return $?
    local cur
    cur="$(installed_version)"
    [ -n "$cur" ] || { fail "SCRIPT_VERSION im Skript nicht gefunden"; return 1; }
    [ "$(bash "$MAIN_SCRIPT" --version)" = "backup_full_db_files_zip.sh $cur" ] || { fail "--version gibt nicht '$cur' aus"; return 1; }

    local dir src rc out
    dir="$(new_update_workdir upd_check)"
    src="$TEST_TMP/upd_check_src"
    make_update_source "$src" "v99.1.0"
    rc=0; out="$(run_update "$dir" "$src" --check-update 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] || { echo "$out"; fail "--check-update bei neuerer Version: Exit-Code $rc statt 1"; return 1; }
    [[ "$out" == *"99.1.0"* ]] || { fail "--check-update nennt die neue Version nicht"; return 1; }

    src="$TEST_TMP/upd_check_src_gleich"
    make_update_source "$src" "v$cur" "v0.0.9"
    rc=0; out="$(run_update "$dir" "$src" --check-update 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { echo "$out"; fail "--check-update bei aktueller Version: Exit-Code $rc statt 0"; return 1; }

    rc=0; run_update "$dir" "$TEST_TMP/gibt_es_nicht" --check-update >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || { fail "--check-update ohne erreichbare Quelle: Exit-Code $rc statt 2"; return 1; }
    [ "$(bash "$dir/backup_full_db_files_zip.sh" --version)" = "backup_full_db_files_zip.sh $cur" ] || fail "--check-update hat das Skript verändert"
}

t_self_update_und_rollback() {
    need_curl || return $?
    local cur dir src rc out
    cur="$(installed_version)"
    dir="$(new_update_workdir upd_ok)"
    src="$TEST_TMP/upd_ok_src"
    make_update_source "$src" "v99.2.0" "v99.1.0"
    local env_before
    env_before="$(file_sum "$dir/.env.kunde")"

    rc=0; out="$(run_update "$dir" "$src" --self-update --yes 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { echo "$out" | tail -n 15; fail "--self-update --yes endete mit $rc"; return 1; }
    [ "$(bash "$dir/backup_full_db_files_zip.sh" --version)" = "backup_full_db_files_zip.sh 99.2.0" ] || { fail "Nach dem Update läuft nicht Version 99.2.0"; return 1; }
    [ -x "$dir/backup_full_db_files_zip.sh" ] || { fail "Neues Skript ist nicht ausführbar"; return 1; }
    cmp -s "$dir/backup_full_db_files_zip.sh" "$src/raw/v99.2.0/backup_full_db_files_zip.sh" || { fail "Installierte Datei entspricht nicht dem Tag v99.2.0"; return 1; }
    grep -q "update_wp v99.2.0" "$dir/update_wp.sh" || { fail "update_wp.sh wurde nicht mit aktualisiert"; return 1; }
    [ -x "$dir/update_wp.sh" ] || { fail "update_wp.sh ist nicht ausführbar"; return 1; }
    grep -q "Testeintrag fuer v99.2.0" "$dir/CHANGELOG.md" || { fail "CHANGELOG.md wurde nicht aktualisiert"; return 1; }
    [[ "$out" == *"Testeintrag fuer v99.2.0"* ]] || { fail "Änderungsübersicht wurde nicht angezeigt"; return 1; }
    [[ "$out" != *"uralt"* ]] || { fail "Änderungsübersicht zeigt auch ältere Versionen"; return 1; }
    # Vorversion gesichert, Konfiguration unberührt, keine Reste
    cmp -s "$dir/.vorversion/backup_full_db_files_zip.sh" "$MAIN_SCRIPT" || { fail "Vorversion wurde nicht korrekt gesichert"; return 1; }
    grep -q "update_wp alt" "$dir/.vorversion/update_wp.sh" || { fail "Vorversion von update_wp.sh fehlt"; return 1; }
    [ "$(cat "$dir/.vorversion/VERSION")" = "$cur" ] || { fail "VERSION der Vorversion falsch"; return 1; }
    [ -f "$dir/.vorversion/.htaccess" ] || { fail "Ordner .vorversion ist nicht per .htaccess geschützt"; return 1; }
    [ "$env_before" = "$(file_sum "$dir/.env.kunde")" ] || { fail "Projekt-Konfiguration wurde verändert"; return 1; }
    ls -d "$dir"/.self_update_tmp.* >/dev/null 2>&1 && { fail "Temporärer Update-Ordner blieb liegen"; return 1; }

    # Zweiter Aufruf: bereits aktuell, nichts passiert
    rc=0; out="$(run_update "$dir" "$src" --self-update --yes 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] && [[ "$out" == *"aktuell"* ]] || { fail "Zweiter Update-Aufruf meldet nicht 'aktuell' (Exit $rc)"; return 1; }
    [ "$(cat "$dir/.vorversion/VERSION")" = "$cur" ] || { fail "Zweiter Aufruf hat die Vorversion überschrieben"; return 1; }

    # Die neue Version muss weiterhin arbeiten. Das Projekt hat weder Datenbank noch Website-Ordner:
    # Der Lauf muss das sauber als Fehler melden (nichts zu sichern), nicht abstürzen.
    rc=0; out="$( cd "$dir" && bash ./backup_full_db_files_zip.sh --project=kunde < /dev/null 2>&1 )" || rc=$?
    [ "$rc" -eq 2 ] && [[ "$out" == *"Nichts zu sichern"* ]] || { printf '%s\n' "$out" | tail -n 8; fail "Backup-Lauf mit der aktualisierten Version endete mit $rc"; return 1; }

    # Rollback
    rc=0; out="$(run_update "$dir" "$src" --self-update-rollback 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { echo "$out" | tail -n 8; fail "--self-update-rollback endete mit $rc"; return 1; }
    cmp -s "$dir/backup_full_db_files_zip.sh" "$MAIN_SCRIPT" || { fail "Rollback hat die Vorversion nicht wiederhergestellt"; return 1; }
    grep -q "update_wp alt" "$dir/update_wp.sh" || { fail "Rollback hat update_wp.sh nicht wiederhergestellt"; return 1; }
    [ -x "$dir/backup_full_db_files_zip.sh" ] || { fail "Skript nach Rollback nicht ausführbar"; return 1; }
    return 0
}

# Jede Art von defektem Download muss abgelehnt werden - das installierte Skript bleibt unverändert
t_self_update_lehnt_defekte_downloads_ab() {
    need_curl || return $?
    local dir src rc
    local variant
    for variant in syntaxfehler falsche_version fehlerseite leer update_wp_fehlt update_wp_defekt; do
        dir="$(new_update_workdir "upd_bad_$variant")"
        src="$TEST_TMP/upd_bad_src_$variant"
        make_update_source "$src" "v99.3.0"
        case "$variant" in
            syntaxfehler)     printf '\nif then fi ((( kaputt\n' >> "$src/raw/v99.3.0/backup_full_db_files_zip.sh" ;;
            falsche_version)  sed -i.bak "s/^SCRIPT_VERSION='99.3.0'/SCRIPT_VERSION='98.0.0'/" "$src/raw/v99.3.0/backup_full_db_files_zip.sh" ;;
            fehlerseite)      echo "<html><body>404: Not Found</body></html>" > "$src/raw/v99.3.0/backup_full_db_files_zip.sh" ;;
            leer)             : > "$src/raw/v99.3.0/backup_full_db_files_zip.sh" ;;
            update_wp_fehlt)  mv "$src/raw/v99.3.0/update_wp.sh" "$src/raw/v99.3.0/update_wp.sh.weg" ;;
            update_wp_defekt) printf '#!/bin/bash\nif then ((( kaputt\n' > "$src/raw/v99.3.0/update_wp.sh" ;;
        esac
        rc=0
        run_update "$dir" "$src" --self-update --yes >/dev/null 2>&1 || rc=$?
        [ "$rc" -eq 2 ] || { fail "Variante '$variant': Exit-Code $rc statt 2"; return 1; }
        cmp -s "$dir/backup_full_db_files_zip.sh" "$MAIN_SCRIPT" || { fail "Variante '$variant': installiertes Skript wurde verändert"; return 1; }
        grep -q "update_wp alt" "$dir/update_wp.sh" || { fail "Variante '$variant': update_wp.sh wurde verändert"; return 1; }
        [ ! -e "$dir/.vorversion" ] || { fail "Variante '$variant': Vorversion wurde angelegt, obwohl nichts getauscht wurde"; return 1; }
        ls -d "$dir"/.self_update_tmp.* >/dev/null 2>&1 && { fail "Variante '$variant': temporärer Ordner blieb liegen"; return 1; }
    done
    return 0
}

t_self_update_schutzbedingungen() {
    need_curl || return $?
    local dir src rc out
    src="$TEST_TMP/upd_guard_src"
    make_update_source "$src" "v99.4.0"

    # 1. Ohne --yes und ohne Terminal: Abbruch (kein unbeaufsichtigtes Update aus Versehen, z. B. im Cronjob)
    dir="$(new_update_workdir upd_guard_noyes)"
    rc=0; run_update "$dir" "$src" --self-update >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ] || { fail "Ohne --yes und ohne Terminal: Exit-Code $rc statt 1"; return 1; }
    cmp -s "$dir/backup_full_db_files_zip.sh" "$MAIN_SCRIPT" || { fail "Ohne Bestätigung wurde aktualisiert"; return 1; }
    ls -d "$dir"/.self_update_tmp.* >/dev/null 2>&1 && { fail "Temporärer Ordner blieb nach Abbruch liegen"; return 1; }

    # 2. Git-Arbeitsverzeichnis: wird nie per Self-Update überschrieben
    dir="$(new_update_workdir upd_guard_git)"
    mkdir "$dir/.git"
    rc=0; out="$(run_update "$dir" "$src" --self-update --yes 2>&1)" || rc=$?
    [ "$rc" -eq 2 ] || { fail "Git-Arbeitsverzeichnis: Exit-Code $rc statt 2"; return 1; }
    [[ "$out" == *"git pull"* ]] || { fail "Hinweis auf 'git pull' fehlt"; return 1; }
    cmp -s "$dir/backup_full_db_files_zip.sh" "$MAIN_SCRIPT" || { fail "Git-Arbeitsverzeichnis wurde überschrieben"; return 1; }

    # 3. Laufendes Backup: kein Austausch währenddessen
    dir="$(new_update_workdir upd_guard_lock)"
    sleep 60 &
    local holder=$!
    mkdir "$dir/.kunde.backup.lock"
    echo "$holder" > "$dir/.kunde.backup.lock/pid.lock"
    rc=0; run_update "$dir" "$src" --self-update --yes >/dev/null 2>&1 || rc=$?
    kill "$holder" >/dev/null 2>&1; wait "$holder" 2>/dev/null
    [ "$rc" -eq 2 ] || { fail "Laufendes Backup: Exit-Code $rc statt 2"; return 1; }
    cmp -s "$dir/backup_full_db_files_zip.sh" "$MAIN_SCRIPT" || { fail "Während eines laufenden Backups wurde aktualisiert"; return 1; }

    # 4. Quelle nicht erreichbar / keine Tags: Fehler, nichts verändert
    dir="$(new_update_workdir upd_guard_offline)"
    rc=0; run_update "$dir" "$TEST_TMP/gibt_es_nicht" --self-update --yes >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || { fail "Quelle nicht erreichbar: Exit-Code $rc statt 2"; return 1; }
    cmp -s "$dir/backup_full_db_files_zip.sh" "$MAIN_SCRIPT" || { fail "Ohne Quelle wurde das Skript verändert"; return 1; }

    # 5. Rollback ohne Vorversion: Fehler
    rc=0; run_update "$dir" "$src" --self-update-rollback >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || { fail "Rollback ohne Vorversion: Exit-Code $rc statt 2"; return 1; }

    # 6. Kein Hinweis und keine Netzabfrage in normalen, nicht-interaktiven Läufen (Cron)
    out="$( cd "$dir" && BACKUP_UPDATE_API_URL="file://$src/tags.json" bash ./backup_full_db_files_zip.sh --project=kunde < /dev/null 2>&1 )"
    [[ "$out" != *"Hinweis: Version"* ]] || { fail "Update-Hinweis erscheint im nicht-interaktiven Lauf"; return 1; }
    return 0
}

# Die neue Version läuft erst nach der Zustimmung; nur https; eigene Sperre; halber Austausch wird zurückgeholt
t_self_update_sicherheit() {
    need_curl || return $?
    local dir src rc out
    src="$TEST_TMP/upd_sec_src"
    make_update_source "$src" "v99.5.0"
    # Die neue Version hinterlässt beim Start eine Markierung
    local datei="$src/raw/v99.5.0/backup_full_db_files_zip.sh"
    { head -n 1 "$datei"; echo '[ -n "${BACKUP_TEST_MARKER:-}" ] && touch "$BACKUP_TEST_MARKER"'; tail -n +2 "$datei"; } > "$datei.neu" && mv "$datei.neu" "$datei"

    # 1. Ohne Zustimmung läuft nichts von der neuen Version
    dir="$(new_update_workdir upd_sec_nein)"
    rc=0; BACKUP_TEST_MARKER="$dir/gestartet" run_update "$dir" "$src" --self-update >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ] || { fail "Ohne Zustimmung: Exit-Code $rc statt 1"; return 1; }
    [ ! -e "$dir/gestartet" ] || { fail "Die heruntergeladene Version wurde vor der Zustimmung ausgeführt"; return 1; }
    # Mit Zustimmung: Probelauf, dann Austausch; keine Sperre bleibt zurück
    rc=0; BACKUP_TEST_MARKER="$dir/gestartet" run_update "$dir" "$src" --self-update --yes >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ] && [ -e "$dir/gestartet" ] || { fail "Mit Zustimmung: Exit $rc, Probelauf gelaufen: $([ -e "$dir/gestartet" ] && echo ja || echo nein)"; return 1; }
    [ ! -e "$dir/.self_update.lock" ] || { fail "Sperre der Aktualisierung blieb liegen"; return 1; }

    # 2. Nur https: http-Adressen werden nicht abgerufen
    dir="$(new_update_workdir upd_sec_http)"
    rc=0; out="$( cd "$dir" && BACKUP_UPDATE_API_URL="file://$src/tags.json" BACKUP_UPDATE_RAW_BASE="http://127.0.0.1:9/raw" bash ./backup_full_db_files_zip.sh --self-update --yes < /dev/null 2>&1 )" || rc=$?
    [ "$rc" -eq 2 ] && [[ "$out" == *"nur https"* ]] || { printf '%s\n' "$out" | tail -n 5; fail "http-Adresse: Exit $rc oder Meldung fehlt"; return 1; }
    cmp -s "$dir/backup_full_db_files_zip.sh" "$MAIN_SCRIPT" || { fail "http-Adresse: Skript wurde verändert"; return 1; }
    rc=0; ( cd "$dir" && BACKUP_UPDATE_API_URL="http://127.0.0.1:9/tags.json" bash ./backup_full_db_files_zip.sh --check-update < /dev/null >/dev/null 2>&1 ) || rc=$?
    [ "$rc" -eq 2 ] || { fail "http-Versionsliste: Exit-Code $rc statt 2"; return 1; }

    # 3. Eigene Sperre: zweite Aktualisierung bricht ab, ein Backup wartet und überspringt dann
    dir="$(new_update_workdir upd_sec_sperre)"
    sleep 60 &
    local holder=$!
    mkdir "$dir/.self_update.lock"
    echo "$holder" > "$dir/.self_update.lock/pid.lock"
    rc=0; out="$(run_update "$dir" "$src" --self-update --yes 2>&1)" || rc=$?
    [ "$rc" -eq 2 ] && [[ "$out" == *"bereits eine Aktualisierung"* ]] || { kill "$holder" 2>/dev/null; fail "Zweite Aktualisierung: Exit $rc oder Meldung fehlt"; return 1; }
    rc=0; out="$( cd "$dir" && BACKUP_SELF_UPDATE_WAIT_S=2 bash ./backup_full_db_files_zip.sh --project=kunde < /dev/null 2>&1 )" || rc=$?
    kill "$holder" >/dev/null 2>&1; wait "$holder" 2>/dev/null
    [ "$rc" -eq 2 ] && [[ "$out" == *"Aktualisierung der Skripte läuft noch"* ]] || { printf '%s\n' "$out" | tail -n 5; fail "Backup während Aktualisierung: Exit $rc oder Meldung fehlt"; return 1; }
    [ ! -e "$dir/.kunde.backup.lock" ] || { fail "Übersprungenes Backup ließ seine Projektsperre liegen"; return 1; }
    # Verwaiste Sperre (Prozess beendet) hindert nicht
    rc=0; run_update "$dir" "$src" --self-update --yes >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ] || { fail "Verwaiste Sperre blockiert die Aktualisierung (Exit $rc)"; return 1; }

    # 4. Austausch scheitert mittendrin: die schon ersetzte Datei wird zurückgeholt
    dir="$(new_update_workdir upd_sec_halb)"
    rc=0; out="$( BACKUP_TEST_FAIL_MV=backup_full_db_files_zip.sh run_update "$dir" "$src" --self-update --yes 2>&1 )" || rc=$?
    [ "$rc" -eq 2 ] || { fail "Halber Austausch: Exit-Code $rc statt 2"; return 1; }
    [[ "$out" == *"wieder vollständig aktiv"* ]] || { printf '%s\n' "$out" | tail -n 5; fail "Halber Austausch: Meldung fehlt"; return 1; }
    cmp -s "$dir/backup_full_db_files_zip.sh" "$MAIN_SCRIPT" || { fail "Halber Austausch: Hauptskript verändert"; return 1; }
    grep -q "update_wp alt" "$dir/update_wp.sh" || { fail "Halber Austausch: update_wp.sh nicht zurückgeholt"; return 1; }
    ls -d "$dir"/.self_update_tmp.* >/dev/null 2>&1 && { fail "Halber Austausch: temporärer Ordner blieb liegen"; return 1; }
    return 0
}

# ===========================================================================
# Teil H: wp-config.php auslesen und PHP-CLI-Erkennung
# ===========================================================================

# Schreibt eine wp-config.php wie vom WordPress-Installer: bearbeitete Zeilen enden auf CRLF, der Rest auf LF
make_wp_config() {
    local file="$1"
    {
        printf '<?php\n'
        printf "define('RSSSL_KEY', 'abc');\n"
        printf '/**\n * Grundeinstellungen für WordPress – „Kommentar“ mit Umlauten\n */\n'
        printf "define( 'DB_NAME', 'dbs1234567' );\r\n"
        printf '\n'
        printf "define( 'DB_USER', 'dbu7654321' );\r\n"
        printf "define( 'DB_PASSWORD', 'ge\$heim-Pa\$\$_W0rt!' );\r\n"
        printf "define( 'DB_HOST', 'rdbms.example.test' );\r\n"
        printf "define( 'DB_CHARSET', 'utf8mb4' );\r\n"
        printf "define( 'AUTH_KEY',         'W&pm*!4 !nY+c*oCYY:..og GX' );\r\n"
        printf "\$table_prefix = 'wpx_';\r\n"
        printf "define( 'WP_DEBUG', false );\n"
        printf "if ( ! defined( 'ABSPATH' ) ) {\n\tdefine( 'ABSPATH', __DIR__ . '/' );\n}\n"
        printf "require_once ABSPATH . 'wp-settings.php';\n"
    } > "$file"
}

# Gibt die ausgelesenen Werte in einer Zeile aus (Passwort nur als Vergleichsergebnis)
wp_parse_result() {
    local pw="falsch"
    [ "$WP_PARSED_DB_PASSWORD" = 'ge$heim-Pa$$_W0rt!' ] && pw="ok"
    echo "$WP_PARSED_METHOD|$WP_PARSED_DB_NAME|$WP_PARSED_DB_USER|$WP_PARSED_DB_HOST|$WP_PARSED_PREFIX|$WP_PARSED_DEBUG|pw=$pw"
}

# Attrappe eines CGI-PHP wie bei Strato: kennt -r nicht und schreibt die Fehlermeldung auf die Standardausgabe
make_fake_cgi_php() {
    local bindir="$1"
    mkdir -p "$bindir"
    {
        echo '#!/bin/bash'
        echo 'if [ "$1" = "-v" ]; then echo "PHP 8.3.37 (cgi-fcgi) (built: Nov 19 2026)"; exit 0; fi'
        echo 'echo "Error in argument 1, char 2: option not found r"'
        echo 'echo "Usage: php83 [-q] [-h] [-s] [-v] [-i] [-f <file>]"'
        echo 'exit 1'
    } > "$bindir/php"
    chmod +x "$bindir/php"
}

t_wp_config_ohne_php() {
    local dir
    dir="$(new_workdir wpcfg_sed)"
    make_wp_config "$dir/wp-config.php"
    local got
    got="$(
        set +u
        export BACKUP_PHP_BIN="none"
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        parse_wp_config_file "$dir/wp-config.php"
        wp_parse_result
    )"
    [ "$got" = "sed|dbs1234567|dbu7654321|rdbms.example.test|wpx_|false|pw=ok" ] || fail "Ohne PHP (sed-Weg): '$got'"
}

t_wp_config_mit_php() {
    local dir
    dir="$(new_workdir wpcfg_php)"
    make_wp_config "$dir/wp-config.php"
    local got
    got="$(
        set +u
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        find_php_cli || { echo "KEIN_PHP"; exit 0; }
        parse_wp_config_file "$dir/wp-config.php"
        wp_parse_result
    )"
    [ "$got" != "KEIN_PHP" ] || { skip "kein PHP-CLI gefunden"; return $?; }
    [ "$got" = "php|dbs1234567|dbu7654321|rdbms.example.test|wpx_|false|pw=ok" ] || fail "Mit PHP-CLI: '$got'"
}

# Der Fall Strato: "php" im Suchpfad ist die CGI-Variante. Früher: "Erfolg" mit leeren Werten.
t_wp_config_mit_cgi_php() {
    local dir
    dir="$(new_workdir wpcfg_cgi)"
    make_wp_config "$dir/wp-config.php"
    make_fake_cgi_php "$dir/fakebin"
    local got
    got="$(
        set +u
        PATH="$dir/fakebin:$PATH"
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        if php_binary_is_cli "$dir/fakebin/php"; then echo "CGI_ALS_CLI_ERKANNT"; exit 0; fi
        find_php_cli
        [ "$PHP_CLI_BIN" != "$dir/fakebin/php" ] || { echo "CGI_GEWAEHLT"; exit 0; }
        parse_wp_config_file "$dir/wp-config.php"
        wp_parse_result
    )"
    case "$got" in
        "php|dbs1234567|dbu7654321|rdbms.example.test|wpx_|false|pw=ok") ;;   # anderes, echtes PHP-CLI gefunden
        "sed|dbs1234567|dbu7654321|rdbms.example.test|wpx_|false|pw=ok") ;;   # kein PHP-CLI -> sed-Weg
        *) fail "Mit CGI-PHP im Suchpfad: '$got'"; return 1 ;;
    esac

    # Selbst wenn ein ungeeignetes PHP als CLI durchginge: Antwort ohne Kennung wird verworfen
    got="$(
        set +u
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        find_php_cli() { return 0; }
        php_cli() { printf 'X-Powered-By: PHP/8.3\nContent-type: text/html\n\nParse error: syntax error\n'; return 0; }
        parse_wp_config_file "$dir/wp-config.php"
        wp_parse_result
    )"
    [ "$got" = "sed|dbs1234567|dbu7654321|rdbms.example.test|wpx_|false|pw=ok" ] || fail "Ungültige PHP-Antwort wurde nicht verworfen: '$got'"
}

t_php_cli_erkennung() {
    local dir
    dir="$(new_workdir php_cli)"
    make_fake_cgi_php "$dir/cgi"
    mkdir -p "$dir/good"
    {
        echo '#!/bin/bash'
        echo 'if [ "$1" = "-r" ]; then case "$2" in *CLI_OK*) printf "CLI_OK"; exit 0 ;; esac; fi'
        echo 'exit 0'
    } > "$dir/good/php-ok"
    chmod +x "$dir/good/php-ok"
    local got
    got="$(
        set +u
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        php_binary_is_cli "$dir/cgi/php" && echo "cgi=ja" || echo "cgi=nein"
        php_binary_is_cli "$dir/good/php-ok" && echo "ok=ja" || echo "ok=nein"
        php_binary_is_cli "$dir/gibt/es/nicht" && echo "fehlt=ja" || echo "fehlt=nein"
        php_binary_is_cli "" && echo "leer=ja" || echo "leer=nein"
    )"
    [ "$(echo "$got" | tr '\n' ' ')" = "cgi=nein ok=ja fehlt=nein leer=nein " ] || { fail "php_binary_is_cli: $(echo "$got" | tr '\n' ' ')"; return 1; }

    # BACKUP_PHP_BIN hat Vorrang, "none" schaltet PHP ab
    got="$(
        set +u
        export BACKUP_PHP_BIN="$dir/good/php-ok"
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        find_php_cli; echo "$?|$PHP_CLI_BIN"
    )"
    [ "$got" = "0|$dir/good/php-ok" ] || { fail "BACKUP_PHP_BIN wird nicht verwendet: '$got'"; return 1; }
    got="$(
        set +u
        export BACKUP_PHP_BIN="none"
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        find_php_cli; echo "$?|$PHP_CLI_BIN"
        php_mysql_available; echo "mysql=$?"
    )"
    [ "$(echo "$got" | tr '\n' ' ')" = "1| mysql=1 " ] || fail "BACKUP_PHP_BIN=none: '$(echo "$got" | tr '\n' ' ')'"
}

t_wp_config_nicht_lesbare_werte() {
    local dir
    dir="$(new_workdir wpcfg_dyn)"
    printf "<?php\ndefine( 'DB_NAME', getenv('WP_TEST_UNGESETZT_%s') );\ndefine( 'DB_USER', \$_ENV['X'] );\n\$table_prefix = 'wp_';\n" "$$" > "$dir/wp-config.php"
    printf "<?php\nrequire __DIR__ . '/../geheim/config.php';\n" > "$dir/wp-config-huelle.php"
    local got
    got="$(
        set +u
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        parse_wp_config_file "$dir/wp-config.php"; echo "rc=$? name=[$WP_PARSED_DB_NAME]"
        print_wp_config_parse_hint "$dir/wp-config.php"
        parse_wp_config_file "$dir/wp-config-huelle.php"; echo "rc=$? name=[$WP_PARSED_DB_NAME]"
        print_wp_config_parse_hint "$dir/wp-config-huelle.php"
    )"
    [[ "$got" == *"rc=0 name=[]"* ]] || { fail "Dynamische Werte: unerwartetes Ergebnis: $got"; return 1; }
    [[ "$got" == *"zur Laufzeit gesetzt"* ]] || { echo "$got"; fail "Hinweis auf getenv/\$_ENV fehlt"; return 1; }
    [[ "$got" == *"bindet sie eine andere Konfigurationsdatei ein"* ]] || { echo "$got"; fail "Hinweis auf require/include fehlt"; return 1; }
    # Bei lesbaren Werten erscheint kein Hinweis
    make_wp_config "$dir/ok.php"
    got="$(
        set +u
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        parse_wp_config_file "$dir/ok.php"
        print_wp_config_parse_hint "$dir/ok.php"
    )"
    [ -z "$got" ] || fail "Hinweis erscheint, obwohl die Werte lesbar sind: $got"
}

t_wp_scan_inkl_html() {
    local root dir
    root="$TEST_TMP/scan_html_layout"
    dir="$root/scripts/backup"
    mkdir -p "$dir" "$root/scripts/site_a" "$root/html/kunde_html"
    cp "$MAIN_SCRIPT" "$dir/backup_full_db_files_zip.sh"
    chmod +x "$dir/backup_full_db_files_zip.sh"
    make_wp_config "$root/scripts/site_a/wp-config.php"
    make_wp_config "$root/html/kunde_html/wp-config.php"

    # 1. Standard-Suchordner schließt ../../html ein, wenn vorhanden und verschieden von ..
    local got
    got="$(
        set +u
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        basename="$dir"
        lbl="$(default_wp_scan_dirs_label "$dir")"
        echo "LABEL=$lbl"
        scan_wp_configs_in_dirs "$lbl" 3 "$dir" >/dev/null
        echo "RC=$?"
        printf '%s\n' "${WP_SCAN_FOUND_CONFIGS[@]}" | sort
    )"
    [[ "$got" == *"LABEL=.., ../../html"* ]] || { fail "Standard-Suchordner enthält ../../html nicht: $got"; return 1; }
    [[ "$got" == *"RC=0"* ]] || { fail "scan_wp_configs_in_dirs fehlgeschlagen: $got"; return 1; }
    [[ "$got" == *"/scripts/site_a/wp-config.php"* ]] || { fail "Site in .. nicht gefunden: $got"; return 1; }
    [[ "$got" == *"/html/kunde_html/wp-config.php"* ]] || { fail "Site in ../../html nicht gefunden: $got"; return 1; }

    # 2. Wenn nur in ../../html eine WordPress-Installation liegt (.. ohne Treffer)
    rm -f "$root/scripts/site_a/wp-config.php"
    local rc=0 out=""
    out="$( cd "$dir" && printf '\n\n' | bash ./backup_full_db_files_zip.sh --scan-wp 2>&1 )" || rc=$?
    [[ "$out" == *"$root/html"* ]] || { fail "--scan-wp hat ../../html nicht durchsucht: $out"; return 1; }
    [[ "$out" == *"$root/html/kunde_html"* ]] || { fail "--scan-wp hat Installation in ../../html nicht aufgelistet: $out"; return 1; }

    # 3. Deduplizierung, wenn .. und ../../html derselbe Ordner sind (Skript in .../html/backup)
    local same_root="$TEST_TMP/scan_same_dir"
    local same_dir="$same_root/html/backup"
    mkdir -p "$same_dir" "$same_root/html/site_one"
    make_wp_config "$same_root/html/site_one/wp-config.php"
    got="$(
        set +u
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        basename="$same_dir"
        lbl="$(default_wp_scan_dirs_label "$same_dir")"
        scan_wp_configs_in_dirs ".., ../../html" 3 "$same_dir" >/dev/null
        echo "LABEL=$lbl|COUNT=${#WP_SCAN_FOUND_CONFIGS[@]}"
    )"
    [ "$got" = "LABEL=..|COUNT=1" ] || { fail "Deduplizierung bei identischem .. und ../../html fehlgeschlagen: '$got'"; return 1; }

    # 4. Fehlendes ../../html erzeugt keinen Fehler und durchsucht .. normal
    local nohtml_root="$TEST_TMP/scan_no_html"
    local nohtml_dir="$nohtml_root/scripts/backup"
    mkdir -p "$nohtml_dir" "$nohtml_root/scripts/only_parent"
    make_wp_config "$nohtml_root/scripts/only_parent/wp-config.php"
    got="$(
        set +u
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        basename="$nohtml_dir"
        lbl="$(default_wp_scan_dirs_label "$nohtml_dir")"
        scan_wp_configs_in_dirs "$lbl" 3 "$nohtml_dir" >/dev/null
        echo "RC=$?|LABEL=$lbl|COUNT=${#WP_SCAN_FOUND_CONFIGS[@]}"
    )"
    [ "$got" = "RC=0|LABEL=..|COUNT=1" ] || { fail "Scan ohne ../../html unerwartet: '$got'"; return 1; }

    # 5. find_wp_config_in_path erkennt <basis>/html/wp-config.php direkt
    local cand_dir="$TEST_TMP/scan_cand_html"
    mkdir -p "$cand_dir/html"
    make_wp_config "$cand_dir/html/wp-config.php"
    got="$(
        set +u
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        find_wp_config_in_path "$cand_dir"
    )"
    [ "$got" = "$cand_dir/html/wp-config.php" ] || { fail "find_wp_config_in_path mit html/ fehlgeschlagen: '$got'"; return 1; }

    # 6. update_wp.sh Syntax & gemeinsame Suchlogik prüfen
    bash -n "$SCRIPT_DIR/update_wp.sh" || { fail "update_wp.sh hat Syntaxfehler"; return 1; }
    got="$(
        set +u
        eval "$(sed -n '/^function resolve_dir_path()/,/^function suggest_project_name_from_wp()/p' "$SCRIPT_DIR/update_wp.sh" | sed '$d')"
        basename="$dir"
        lbl="$(default_wp_scan_dirs_label "$dir")"
        scan_wp_configs_in_dirs "$lbl" 3 "$dir" >/dev/null
        echo "UPD_LABEL=$lbl|UPD_COUNT=${#WP_SCAN_FOUND_CONFIGS[@]}"
    )"
    [ "$got" = "UPD_LABEL=.., ../../html|UPD_COUNT=1" ] || { fail "update_wp.sh Scan-Logik unerwartet: '$got'"; return 1; }
}

# ===========================================================================
# Ausführung

# ===========================================================================
# Teil H: Falscher Erfolg und Datenverlust (Prüfung Dezember 2026, Paket 1)
# ===========================================================================

t_nichts_zu_sichern_ist_fehler() {
    local dir rc out
    dir="$(new_workdir nichts)"
    make_site "$dir/site_src"
    echo "DB_COUNT='0'" | write_env "$dir" "leer"
    rc=0; out="$(run_script "$dir" --project=leer 2>&1)" || rc=$?
    [ "$rc" -eq 2 ] || { fail "Projekt ohne Datenbank und ohne Website-Ordner endete mit $rc statt 2"; return 1; }
    [[ "$out" == *"Nichts zu sichern"* ]] || { fail "Meldung 'Nichts zu sichern' fehlt"; return 1; }
    grep -q '"status": "fehler"' "$dir/status/leer.last.json" || { fail "Statusdatei meldet keinen Fehler"; return 1; }

    { echo "DB_COUNT='0'"; echo "SOURCE_FILES_DIR='$dir/site_src'"; } | write_env "$dir" "nurdateien"
    rc=0; run_script "$dir" --project=nurdateien --scope=db >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || { fail "Umfang 'db' ohne konfigurierte Datenbank endete mit $rc statt 2"; return 1; }
    rc=0; run_script "$dir" --project=nurdateien --scope=alles >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ] || { fail "Umfang 'alles' mit nur einem Website-Ordner endete mit $rc statt 0"; return 1; }

    # Projektdatei mit Syntaxfehler: kein Lauf mit halber Konfiguration
    printf "PROJECT_NAME='kaputt'\nPROJEKT_BASIS_DATEINAME='kaputt'\nSOURCE_FILES_DIR='%s\n" "$dir/site_src" > "$dir/.env.kaputt"
    chmod 600 "$dir/.env.kaputt"
    rc=0; out="$(run_script "$dir" --project=kaputt 2>&1)" || rc=$?
    [ "$rc" -eq 2 ] || { fail "Projektdatei mit Syntaxfehler endete mit $rc statt 2"; return 1; }
    ls "$dir/kaputt/"*_files.zip >/dev/null 2>&1 && { fail "Trotz fehlerhafter Projektdatei wurde gesichert"; return 1; }
    return 0
}

t_zip_fehler_ist_kein_backup() {
    local dir rc out fake
    dir="$(new_workdir zipfehler)"
    make_site "$dir/site_src"
    { echo "DB_COUNT='0'"; echo "SOURCE_FILES_DIR='$dir/site_src'"; } | write_env "$dir" "zf"
    fake="$dir/fakebin"
    mkdir -p "$fake"
    # zip-Attrappe: schreibt ein halbes Archiv und endet mit 18 (Dateien nicht lesbar)
    cat > "$fake/zip" <<'ATTRAPPE'
#!/bin/bash
for a in "$@"; do
    case "$a" in *_files.zip) printf 'PK halb' > "$a" ;; esac
done
exit "${FAKE_ZIP_RC:-18}"
ATTRAPPE
    chmod +x "$fake/zip"
    rc=0; out="$( cd "$dir" && PATH="$fake:$PATH" FAKE_ZIP_RC=18 bash ./backup_full_db_files_zip.sh --project=zf --scope=dateien < /dev/null 2>&1 )" || rc=$?
    [ "$rc" -eq 2 ] || { fail "zip mit Exit-Code 18 führte zu Exit-Code $rc statt 2"; return 1; }
    ls "$dir/zf/"*_files.zip >/dev/null 2>&1 && { fail "Halbes Archiv liegt weiter wie ein Backup im Ordner"; return 1; }
    ls "$dir/zf/"*_files.zip.defekt >/dev/null 2>&1 || { fail "Halbes Archiv wurde nicht als defekt markiert"; return 1; }
    grep -q '"status": "fehler"' "$dir/status/zf.last.json" || { fail "Statusdatei meldet keinen Fehler"; return 1; }

    # Exit-Code 12 (nichts zu tun) galt bisher als Erfolg
    rm -f "$dir/zf/"*
    cat > "$fake/zip" <<'ATTRAPPE'
#!/bin/bash
exit 12
ATTRAPPE
    sleep 1
    rc=0; out="$( cd "$dir" && PATH="$fake:$PATH" bash ./backup_full_db_files_zip.sh --project=zf --scope=dateien < /dev/null 2>&1 )" || rc=$?
    [ "$rc" -eq 2 ] || { fail "zip mit Exit-Code 12 führte zu Exit-Code $rc statt 2"; return 1; }
    [[ "$out" == *"keine Dateien zum Sichern"* ]] || { fail "Grund für Exit-Code 12 wird nicht genannt"; return 1; }

    # Projektdatei, deren Laden mit einem Fehler endet: Der Lauf sichert, gilt aber nicht als fehlerfrei
    { echo "DB_COUNT='0'"; echo "SOURCE_FILES_DIR='$dir/site_src'"; echo "false"; } | write_env "$dir" "halb"
    rc=0; out="$(run_script "$dir" --project=halb --scope=dateien 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] && [[ "$out" == *"Laden der Projektdatei"* ]] || { fail "Projektdatei mit gescheitertem Befehl am Ende: Exit-Code $rc statt 1 mit Warnung"; return 1; }
    ls "$dir/halb/"*_files.zip >/dev/null 2>&1 || { fail "Trotz Warnung hätte gesichert werden sollen"; return 1; }
    return 0
}

t_zugangsdaten_nicht_im_archiv() {
    local site="$TEST_TMP/geheim/site"
    make_site "$site"
    mkdir -p "$site/backup" "$site/unterordner"
    cp "$MAIN_SCRIPT" "$site/backup/backup_full_db_files_zip.sh"
    local dir="$site/backup"
    { echo "DB_COUNT='0'"; echo "SOURCE_FILES_DIR='$site'"; } | write_env "$dir" "geheim"
    { echo "DB_COUNT='0'"; echo "SOURCE_FILES_DIR='$site'"; } | write_env "$dir" "zweites"
    echo "UPDATE_TOKEN='geheim'" > "$dir/.update.geheim"
    echo "GOTENBERG_URL='https://beispiel.invalid'" > "$dir/.gotenberg"
    cp "$dir/.env.geheim" "$dir/.env.geheim.bak"
    cp "$dir/.env.geheim" "$dir/.env.geheim.tmp.4711"
    # Eine gleich benannte Datei der Website selbst gehört weiter ins Archiv
    echo "APP_ENV=production" > "$site/unterordner/.env.production"
    local rc=0 listing
    run_script "$dir" --project=geheim --scope=dateien >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ] || { fail "Lauf endete mit $rc"; return 1; }
    listing="$(unzip -Z1 "$(ls "$dir/geheim/"*_files.zip | tail -n 1)")"
    grep -q 'backup/\.env\.geheim$' <<< "$listing" && { fail "Die eigene Projektdatei (.env.geheim) liegt im Archiv"; return 1; }
    grep -q 'backup/\.env\.zweites$' <<< "$listing" && { fail "Die Projektdatei eines anderen Projekts liegt im Archiv"; return 1; }
    grep -q 'backup/\.update\.geheim$' <<< "$listing" && { fail "Die Update-Konfiguration liegt im Archiv"; return 1; }
    grep -q 'backup/\.env\.geheim\.' <<< "$listing" && { fail "Eine Kopie der Projektdatei (.bak, .tmp) liegt im Archiv"; return 1; }
    grep -q 'backup/\.gotenberg$' <<< "$listing" && { fail "Die Screenshot-Konfiguration liegt im Archiv"; return 1; }
    grep -q 'unterordner/\.env\.production$' <<< "$listing" || { fail "Eine .env-Datei der Website selbst fehlt im Archiv"; return 1; }
    grep -q 'site/index.php$' <<< "$listing" || { fail "Website-Dateien fehlen im Archiv"; return 1; }
    return 0
}

t_statusdatei_vollstaendig_geschrieben() {
    local dir rc
    dir="$(new_workdir statusatomar)"
    make_site "$dir/site_src"
    { echo "DB_COUNT='0'"; echo "SOURCE_FILES_DIR='$dir/site_src'"; } | write_env "$dir" "st"
    mkdir -p "$dir/status"
    echo '{"alt": true}' > "$dir/status/st.last.json"
    rc=0; run_script "$dir" --project=st --scope=dateien >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ] || { fail "Lauf endete mit $rc"; return 1; }
    grep -q '"status": "ok"' "$dir/status/st.last.json" || { fail "Statusdatei wurde nicht ersetzt"; return 1; }
    [ "$(tail -c 2 "$dir/status/st.last.json" | head -c 1)" = "}" ] || { fail "Statusdatei endet nicht mit der schließenden Klammer"; return 1; }
    ls "$dir/status/"*.tmp.* >/dev/null 2>&1 && { fail "Temporäre Statusdatei blieb liegen"; return 1; }
    [ "$(ls "$dir/status/" | grep -vc '^\.htaccess$')" = "1" ] || { ls -la "$dir/status"; fail "Im Statusordner liegt mehr als die eine Statusdatei"; return 1; }
    return 0
}

t_rsync_scheitert_sftp_gelingt() {
    need_sshd || return $?
    command -v rsync >/dev/null 2>&1 || { skip "rsync nicht installiert"; return $?; }
    local dir rc out old_ts
    dir="$(new_workdir zweiziele)"
    make_site "$dir/site_src"
    mkdir -p "$dir/remote_sftp"
    {
        echo "DB_COUNT='0'"
        echo "SOURCE_FILES_DIR='$dir/site_src'"
        echo "RETENTION_MODE='tage'"
        echo "KEEP_DAILY_DAYS=14"
        echo "KEEP_MIN_SETS=1"
        echo "DELETE_IF_TRANSMITTED='true'"
        # rsync-Ziel unterhalb einer Datei: Das kann kein rsync anlegen (openrsync auf macOS legt fehlende
        # Elternordner an, ein fehlender Ordner allein lässt es also nicht scheitern). rsync scheitert, SFTP gelingt.
        rsync_env_lines "$dir/eine_datei/ziel"
        sftp_env_lines "$dir/remote_sftp"
    } | write_env "$dir" "zz"
    echo "keine Ordner" > "$dir/eine_datei"
    old_ts="$(ts_days_ago 40)"
    echo "alt" > "$dir/remote_sftp/zz_${old_ts}_files.zip"
    rc=0; out="$(run_script "$dir" --project=zz --scope=dateien 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] || { printf '%s\n' "$out" | tail -n 15; fail "Lauf mit gescheitertem rsync endete mit $rc statt 1"; return 1; }
    ls "$dir/zz/"*_files.zip >/dev/null 2>&1 || { fail "Lokales Backup wurde gelöscht, obwohl das rsync-Ziel es nicht hat"; return 1; }
    [ -f "$dir/remote_sftp/zz_${old_ts}_files.zip" ] || { fail "Auf dem SFTP-Ziel wurde aufgeräumt, obwohl die Übertragung nicht vollständig gelungen ist"; return 1; }
    grep -A3 '"uebertragen"' "$dir/status/zz.last.json" | grep -q '"ok": false' || { fail "Statusdatei meldet die Übertragung als gelungen"; return 1; }
    [[ "$out" == *"Aufbewahrungsbereinigung auf dem Zielserver wird übersprungen"* ]] || { fail "Hinweis auf übersprungene Bereinigung fehlt"; return 1; }
    return 0
}


# ===========================================================================

echo "--- Teil A: Statische Prüfungen ---"
run_test "Bash-Syntax des Skripts" t_syntax
run_test "--help funktioniert" t_help
run_test "PHP-Code kommt unverstümmelt bei PHP an (Quote-Fehler)" t_php_code_intakt
run_test "DB-Host-Angaben: Host, Port, Socket" t_parse_db_host
run_test ".bak/.tmp/.example sind keine Projekte" t_projektdateien_erkennung
run_test "SSH-Optionen: accept-new nur bei aktuellem OpenSSH, Timeouts gesetzt" t_ssh_hostkey_modus

echo "--- Teil B: Selbstprüfung ---"
run_test "Kein Fehlalarm bei großer INSERT-Zeile am Dateianfang" t_verify_grosse_zeile_kein_fehlalarm
run_test "Defekte/abgeschnittene Dumps und ZIPs werden erkannt" t_verify_erkennt_defekte

echo "--- Teil C: Datenbank sichern und wiederherstellen ---"
run_test "Roundtrip mit mysqldump/mariadb-dump" t_roundtrip_mysqldump
run_test "Ohne mysqldump: Fehler (Exit-Code 2), kein Ersatz" t_ohne_mysqldump_ist_fehler
run_test "Alte Einstellung MYSQLDUMP_BIN='php-fallback': mysqldump wird genommen" t_alte_einstellung_php_fallback
run_test "PHP-Dateien im Upload-Ordner: erwartet, unbekannt, auffällig; vollständige Liste" t_uploads_php_einstufung
run_test "DEFINER-Bereinigung: alle Schreibweisen, Daten bleiben unberührt" t_definer_schreibweisen
run_test "Gescheiterte Nachbearbeitung: Warnung, Dump bleibt vollständig" t_nachbearbeitung_scheitert_ist_warnung
run_test "Ohne Recht EVENT: Backup läuft, Hinweis statt Abbruch" t_events_ohne_recht
run_test "Restore mit Client ohne Sandbox-Modus (MySQL, ältere MariaDB)" t_restore_mit_altem_client
run_test "DB-Host mit Port und mit Socket" t_db_host_mit_port_und_socket
run_test "Falsches DB-Passwort: Exit-Code 2, keine Reste" t_db_fehler_falsches_passwort
run_test "Zwei Datenbanken in einem Satz" t_zwei_datenbanken
run_test "Restore: ungültige Auswahl führt nie zu einem Import" t_restore_ungueltige_auswahl
run_test "Restore: defektes Archiv, abgeschnittener Dump, Abbruch räumt auf" t_restore_prueft_archiv_und_raeumt_auf

echo "--- Teil D: Ablauf, Projekte, Sperren, Dateien ---"
run_test "Dateien sichern, Ausschlussmuster, Status-JSON" t_dateien_sichern_und_ausschluesse
run_test "Kein Backup im Backup (Skriptordner im Website-Ordner)" t_kein_backup_im_backup
run_test "--project=alle sichert keine .bak/.tmp-Dateien" t_bak_wird_nicht_gesichert
run_test "--json liefert reines JSON, --quiet eine Zeile" t_json_und_quiet
run_test "Sperre gegen parallele Läufe, verwaiste Sperre" t_sperre_gegen_parallele_laeufe
run_test "Sperre wird bei Abbruch (SIGTERM) entfernt" t_sperre_wird_bei_abbruch_entfernt
run_test "Datei mit fehlgeschlagener Prüfung wird .defekt" t_defekte_datei_wird_markiert
run_test "Abschlussausgabe zeigt Dauer und menschenlesbare Backup-Größen" t_abschluss_groesse_und_dauer
run_test "Unbekanntes Projekt im Cron-Modus: Exit-Code 2, kein Assistent" t_nicht_interaktiv_unbekanntes_projekt

echo "--- Teil E: Übertragung ---"
run_test "--test-remote: Erfolg und Fehler" t_sftp_verbindungstest
run_test "SFTP: nur neue/unvollständige Dateien werden übertragen" t_sftp_upload_nur_neue_dateien
run_test "SFTP-Ziel nicht erreichbar: Warnung, lokales Backup bleibt" t_sftp_ziel_nicht_erreichbar_ist_warnung
run_test "DELETE_IF_TRANSMITTED löscht nur eigene Backup-Dateien" t_loeschen_nach_uebertragung
run_test "Aufbewahrung auf dem Zielserver (SFTP)" t_remote_aufbewahrung
run_test "rsync-Upload und Aufbewahrung auf beiden Zielen" t_rsync_upload_und_aufbewahrung

echo "--- Teil F: Komplettlauf ---"
run_test "DB + Dateien + SFTP + Staffel-Aufbewahrung + JSON" t_komplettlauf

echo "--- Teil G: Selbst-Aktualisierung ---"
run_test "Versionsvergleich und Erkennung von Versions-Tags" t_update_versionsvergleich
run_test "Neuestes Tag aus der Tag-Liste (inkl. Fremd-Tags, Fehlerfälle)" t_update_neuestes_tag
run_test "--version und --check-update" t_update_pruefen
run_test "--self-update installiert neue Version, --self-update-rollback stellt alte wieder her" t_self_update_und_rollback
run_test "Defekte Downloads werden abgelehnt, nichts wird verändert" t_self_update_lehnt_defekte_downloads_ab
run_test "Kein Update ohne Bestätigung, im Git-Ordner, bei laufendem Backup, ohne Quelle" t_self_update_schutzbedingungen
run_test "Self-Update: Probelauf erst nach Zustimmung, nur https, eigene Sperre, halber Austausch" t_self_update_sicherheit

echo "--- Teil H: wp-config.php und PHP-CLI ---"
run_test "wp-config.php ohne PHP auslesen (sed-Weg, gemischte Zeilenenden)" t_wp_config_ohne_php
run_test "wp-config.php mit PHP-CLI auslesen" t_wp_config_mit_php
run_test "wp-config.php, wenn 'php' die CGI-Variante ist (Strato)" t_wp_config_mit_cgi_php
run_test "Erkennung eines nutzbaren PHP-CLI, BACKUP_PHP_BIN" t_php_cli_erkennung
run_test "Hinweis, wenn Werte nicht in der Datei stehen (getenv, require)" t_wp_config_nicht_lesbare_werte
run_test "WordPress-Suche durchsucht auch ../../html/ ohne Duplikate" t_wp_scan_inkl_html

echo
echo "--- Falscher Erfolg und Datenverlust ---"
run_test "Nichts zu sichern ist ein Fehler, fehlerhafte Projektdatei auch" t_nichts_zu_sichern_ist_fehler
run_test "zip scheitert (12, 18): kein Backup, halbes Archiv wird .defekt" t_zip_fehler_ist_kein_backup
run_test "Projektdateien mit Zugangsdaten liegen nicht im Archiv" t_zugangsdaten_nicht_im_archiv
run_test "Statusdatei wird vollständig geschrieben und ersetzt" t_statusdatei_vollstaendig_geschrieben
run_test "rsync scheitert, SFTP gelingt: nichts löschen, weder lokal noch entfernt" t_rsync_scheitert_sftp_gelingt

echo
echo "======================================"
echo "Ergebnis: $PASS_COUNT bestanden, $FAIL_COUNT fehlgeschlagen, $SKIP_COUNT übersprungen"
if [ "$SKIP_COUNT" -gt 0 ]; then
    echo "Übersprungen:"
    printf '  - %s\n' "${SKIPPED_TESTS[@]}"
fi
if [ "$FAIL_COUNT" -gt 0 ]; then
    echo "Fehlgeschlagen:"
    printf '  - %s\n' "${FAILED_TESTS[@]}"
    echo "======================================"
    exit 1
fi
if [ "$SKIP_COUNT" -gt 0 ]; then
    echo "ACHTUNG: Nicht alle Tests wurden ausgeführt (siehe oben)."
else
    echo "Alle Backup-Tests ERFOLGREICH BESTANDEN!"
fi
echo "======================================"
exit 0
