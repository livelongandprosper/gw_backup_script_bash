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
# Aufruf einzelner Tests:  ./test_backup_suite.sh <teil-des-testnamens> [...]
# Exit-Code: 0 = alle ausgeführten Tests bestanden, 1 = mindestens ein Test fehlgeschlagen

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAIN_SCRIPT="$SCRIPT_DIR/backup_full_db_files_zip.sh"

TEST_DB_HOST="${TEST_DB_HOST:-localhost}"
TEST_DB_USER="${TEST_DB_USER:-root}"
TEST_DB_PASSWORD="${TEST_DB_PASSWORD-root}"
TEST_DB_NAME="backuptest_$$"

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
        echo "ÜBERSPRUNGEN (${out##*$'\n'})"
        SKIP_COUNT=$((SKIP_COUNT + 1))
        SKIPPED_TESTS+=("$fn: ${out##*$'\n'}")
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
        # shellcheck source=/dev/null
        source ./backup_full_db_files_zip.sh --source-only >/dev/null 2>&1
        PHP_CAPTURE_N=0
        php() {
            if [ "${1:-}" = "-r" ]; then
                PHP_CAPTURE_N=$((PHP_CAPTURE_N + 1))
                printf '<?php\n%s\n' "$2" > "$captured/code_$PHP_CAPTURE_N.php"
                echo "$PHP_CAPTURE_N" > "$captured/count"
            fi
            return 0
        }
        php_mysql_available() { return 0; }
        backup_db_via_php "h" "3306" "u" "p" "db" "$dir/x.sql" "/dev/null" ""
        : > "$dir/wp-config.php"
        parse_wp_config_file "$dir/wp-config.php" >/dev/null 2>&1
    )
    [ -s "$captured/count" ] || { fail "Es wurde kein PHP-Code abgefangen"; return 1; }
    local f found_dump="false"
    for f in "$captured"/code_*.php; do
        command php -l "$f" >/dev/null 2>&1 || { command php -l "$f" 2>&1 | tail -n 3; fail "PHP-Syntaxfehler im übergebenen Code ($(basename "$f"))"; return 1; }
        if grep -q 'PHP_DUMP_HOST' "$f"; then
            found_dump="true"
            grep -q '\$mysqli->real_escape_string((string)\$val)' "$f" || { fail "Im Dumper fehlt der Aufruf \$mysqli->real_escape_string((string)\$val) - Quote-Fehler im Bash-String?"; return 1; }
            grep -q '\$pdo->quote((string)\$val)' "$f" || { fail "Im Dumper fehlt der Aufruf \$pdo->quote((string)\$val)"; return 1; }
            if grep -q ' \. ->' "$f"; then fail "Verstümmelter PHP-Code (' . ->') im Dumper"; return 1; fi
        fi
    done
    [ "$found_dump" = "true" ] || fail "Dumper-Code wurde nicht abgefangen"
}

t_parse_db_host() {
    (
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
        # shellcheck source=/dev/null
        source "$dir/backup_full_db_files_zip.sh" --source-only >/dev/null 2>&1
        build_ssh_common_opts "127.0.0.1" "22" "" "" ""
        printf '%s\n' "${SSH_COMMON_OPTS[@]}" | tr '\n' ' '
    )"
    old="$(
        PATH="$dir/fakebin:$PATH"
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
    found_bin="$( source "$MAIN_SCRIPT" --source-only >/dev/null 2>&1; find_mysqldump_bin 2>/dev/null || true )"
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

t_roundtrip_php_mysqli() {
    need_db || return $?
    need_php || return $?
    php -r 'exit(extension_loaded("mysqli") ? 0 : 1);' || { skip "PHP ohne mysqli"; return $?; }
    local dir
    dir="$(new_workdir rt_mysqli)"
    { db_env_lines; echo "MYSQLDUMP_BIN='php-fallback'"; } | write_env "$dir" "rtmysqli"
    roundtrip "$dir" "rtmysqli" "PHP_DUMP_DRIVER=mysqli" || return 1
    grep -q "PHP-Datenbank-Dumper" "$dir"/log/*.log || { fail "PHP-Dumper wurde laut Log nicht verwendet"; return 1; }
    unzip -p "$ROUNDTRIP_DUMP_ZIP" | grep -q 'real_escape_string' && { fail "Dump enthält PHP-Code-Fragmente statt Daten"; return 1; }
    return 0
}

t_roundtrip_php_pdo() {
    need_db || return $?
    need_php || return $?
    php -r 'exit(extension_loaded("pdo_mysql") ? 0 : 1);' || { skip "PHP ohne pdo_mysql"; return $?; }
    local dir
    dir="$(new_workdir rt_pdo)"
    { db_env_lines; echo "MYSQLDUMP_BIN='php-fallback'"; } | write_env "$dir" "rtpdo"
    roundtrip "$dir" "rtpdo" "PHP_DUMP_DRIVER=pdo" || return 1
}

# Server ohne mysqldump: im nicht-interaktiven Lauf (Cronjob) muss automatisch der PHP-Dumper greifen
t_roundtrip_automatischer_php_fallback() {
    need_db || return $?
    need_php || return $?
    local dir
    dir="$(new_workdir rt_auto)"
    db_env_lines | write_env "$dir" "rtauto"
    # find_mysqldump_bin so überschreiben, als gäbe es kein Dump-Werkzeug
    cat > "$dir/ohne_mysqldump.sh" <<'EOF'
#!/bin/bash
cd "$(dirname "$0")" || exit 1
source ./backup_full_db_files_zip.sh --source-only >/dev/null 2>&1
find_mysqldump_bin() { [ "${MYSQLDUMP_BIN:-}" = "php-fallback" ] && { echo "php-fallback"; return 0; }; return 1; }
overall_exitcode=0
all_project_json_results=()
run_backup_for_project "$PWD/.env.rtauto" < /dev/null
EOF
    create_test_database || { fail "Testdatenbank konnte nicht angelegt werden"; return 1; }
    local before out rc=0
    before="$(db_fingerprint)"
    out="$(bash "$dir/ohne_mysqldump.sh" 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 12; fail "Lauf ohne mysqldump endete mit $rc"; return 1; }
    [[ "$out" == *"Weiche automatisch auf integrierten PHP-Datenbank-Dumper aus"* ]] || { fail "Automatischer PHP-Fallback wurde nicht gemeldet"; return 1; }
    wipe_test_database
    ( cd "$dir" && printf '1\nja\n' | bash ./backup_full_db_files_zip.sh --restore --project=rtauto >/dev/null 2>&1 ) || { fail "Restore fehlgeschlagen"; return 1; }
    [ "$before" = "$(db_fingerprint)" ] || fail "Wiederhergestellte Datenbank weicht vom Original ab"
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

        if command -v php >/dev/null 2>&1; then
            dir="$(new_workdir host_socket_php)"
            { db_env_lines "localhost:$socket"; echo "MYSQLDUMP_BIN='php-fallback'"; } | write_env "$dir" "hsockphp"
            rc=0; out="$(run_script "$dir" --project=hsockphp --scope=db 2>&1)" || rc=$?
            [ "$rc" -eq 0 ] || { printf '%s\n' "$out" | tail -n 8; fail "Backup über Socket per PHP-Dumper endete mit $rc"; return 1; }
        fi
    fi
    return 0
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
# Ausführung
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
run_test "Roundtrip mit PHP-Dumper (mysqli)" t_roundtrip_php_mysqli
run_test "Roundtrip mit PHP-Dumper (PDO)" t_roundtrip_php_pdo
run_test "Roundtrip: automatischer PHP-Fallback ohne mysqldump (Cron)" t_roundtrip_automatischer_php_fallback
run_test "DB-Host mit Port und mit Socket" t_db_host_mit_port_und_socket
run_test "Falsches DB-Passwort: Exit-Code 2, keine Reste" t_db_fehler_falsches_passwort
run_test "Zwei Datenbanken in einem Satz" t_zwei_datenbanken
run_test "Restore: ungültige Auswahl führt nie zu einem Import" t_restore_ungueltige_auswahl

echo "--- Teil D: Ablauf, Projekte, Sperren, Dateien ---"
run_test "Dateien sichern, Ausschlussmuster, Status-JSON" t_dateien_sichern_und_ausschluesse
run_test "Kein Backup im Backup (Skriptordner im Website-Ordner)" t_kein_backup_im_backup
run_test "--project=alle sichert keine .bak/.tmp-Dateien" t_bak_wird_nicht_gesichert
run_test "--json liefert reines JSON, --quiet eine Zeile" t_json_und_quiet
run_test "Sperre gegen parallele Läufe, verwaiste Sperre" t_sperre_gegen_parallele_laeufe
run_test "Sperre wird bei Abbruch (SIGTERM) entfernt" t_sperre_wird_bei_abbruch_entfernt
run_test "Datei mit fehlgeschlagener Prüfung wird .defekt" t_defekte_datei_wird_markiert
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
