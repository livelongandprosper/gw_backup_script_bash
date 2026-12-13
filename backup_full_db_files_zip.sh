#!/bin/bash
basename=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
set -o pipefail
umask 077

# Farbdefinitionen für interaktive Terminalausgabe (wird für Log-Dateien automatisch bereinigt)
if [ -t 1 ] && [ -z "${CLR_RESET+x}" ]; then
    CLR_RESET=$'\033[0m'
    CLR_BOLD=$'\033[1m'
    CLR_GREEN=$'\033[0;32m'
    CLR_RED=$'\033[0;31m'
    CLR_YELLOW=$'\033[0;33m'
    CLR_BLUE=$'\033[0;34m'
    CLR_CYAN=$'\033[0;36m'
    CLR_GRAY=$'\033[0;90m'
elif [ -z "${CLR_RESET+x}" ]; then
    CLR_RESET=''
    CLR_BOLD=''
    CLR_GREEN=''
    CLR_RED=''
    CLR_YELLOW=''
    CLR_BLUE=''
    CLR_CYAN=''
    CLR_GRAY=''
fi

before=$(date +%s)

# Versionsnummer dieses Skripts (Semantic Versioning). Sie muss dem Git-Tag der Veröffentlichung entsprechen
# (z. B. Tag v2.4.1 <-> SCRIPT_VERSION='2.4.1'); das Self-Update prüft genau diese Zeile.
SCRIPT_VERSION='3.1.2'

###
# BackupScript zum Backup von Websites
# Version: 2.4.1 (maßgeblich ist SCRIPT_VERSION weiter unten)
#
# - Dateien einer Website
# - - optional können Dateien ausgeschlossen werden (SOURCE_FILES_DIR_IGNORE)
# - Datenbank(en) einer Website
# - Automatische WordPress-Erkennung & wp-config-Import
# - Automatische Integritäts- und Strukturselbstprüfung (verify_backup)
# - Maschinenlesbare Statusdateien (<scriptordner>/status/<PROJEKT>.last.json)
# - Healthchecks.io Alarmierung (HEALTHCHECK_URL) bei Laufbeginn (/start) und Ende (/<exitcode>)
# - Backup-Dateien können an entfernten Server via sftp oder rsync übertragen werden
#
# Dieses eine Skript kann für beliebig viele Projekte im selben Ordner verwendet werden.
# Jedes Projekt bekommt seine eigene Konfigurationsdatei nach dem Muster .env.<projektname>
# (z.B. .env.kundeA, .env.kundeB, ...). Eine alte einzelne .env-Datei (ohne Projektnamen)
# wird weiterhin als "default"-Projekt unterstützt.
#
# Exit-Codes:
#   0 = Alles erfolgreich (Backups erstellt, geprüft und ggf. übertragen)
#   1 = Warnungen (z.B. Übertragung fehlgeschlagen, Backups lokal aber vorhanden; Größenabweichung > 30 %)
#   2 = Fehler (ein DB-Dump oder das Datei-ZIP fehlt/ist defekt; mysqldump/zip fehlgeschlagen)
#   Bei --project=alle gilt der schlechteste Status aller Projekte.
#
# (c) Gregor Wendland 2017-2026 /// free to use, free to change, do what you want with this file, no warranty
###
#
# Wieder-einspielen der Datenbank:
# ./backup_full_db_files_zip.sh --restore [--project=<name>]
# (fragt interaktiv nach Datenbank und Backup-Datei, entpackt .zip-Backups automatisch)
#
# Dateien müssen bei einer Wiederherstellung mit unzip entpackt werden.
#
###
#
# Aufruf-Beispiele:
#   ./backup_full_db_files_zip.sh
#       -> interaktiv: zeigt ein Hauptmenü an (Projekt sichern, alle sichern, neues Projekt
#          einrichten, Datenbank wiederherstellen, Datengröße/Übersicht anzeigen, Beenden)
#   ./backup_full_db_files_zip.sh --project=kundeA
#       -> sichert nur das Projekt "kundeA" ohne Menü (existiert keine .env.kundeA, wird der Setup-Assistent dafür gestartet)
#   ./backup_full_db_files_zip.sh --project=alle --scope=db
#       -> sichert bei allen konfigurierten Projekten nur die Datenbank(en) (z.B. für Cronjobs)
#   ./backup_full_db_files_zip.sh --project=kundeA --json
#       -> sichert "kundeA", gibt Ausgaben nach stderr und das Status-JSON auf stdout aus
#   ./backup_full_db_files_zip.sh --restore --project=kundeA
#       -> stellt interaktiv eine Datenbank des Projekts "kundeA" aus einem vorhandenen Backup wieder her
#
# Wird das Skript ohne jegliche Parameter in einem Terminal aufgerufen, erscheint immer
# das interaktive Hauptmenü. Werden Parameter übergeben (z.B. --project/--scope/--restore/--json),
# wird das Menü übersprungen und direkt wie angegeben verfahren - das hält Cronjobs unangetastet.
#
###

################################
################################
################################
## CLI-Parameter einlesen (optional, für nicht-interaktive Aufrufe z.B. per Cron)

cli_project=''
cli_scope=''
restore_mode='false'
check_mode='false'
test_remote_mode='false'
cli_scan_wp='false'
cli_scan_wp_path=''
cli_size_mode='false'
cli_json='false'
cli_quiet='false'
retention_dry_run='false'
cli_source_only='false'
self_update_mode='false'
self_update_rollback_mode='false'
check_update_mode='false'
cli_assume_yes='false'

for cli_arg in "$@"; do
    case "$cli_arg" in
        --project=*)
            cli_project="${cli_arg#*=}"
            ;;
        --scope=*)
            cli_scope="${cli_arg#*=}"
            ;;
        --restore)
            restore_mode='true'
            ;;
        --retention-dry-run)
            retention_dry_run='true'
            ;;
        --check|--pre-check)
            check_mode='true'
            ;;
        --test-remote)
            test_remote_mode='true'
            ;;
        --size|--disk-usage)
            cli_size_mode='true'
            ;;
        --scan-wp)
            cli_scan_wp='true'
            cli_scan_wp_path=''
            ;;
        --scan-wp=*)
            cli_scan_wp='true'
            cli_scan_wp_path="${cli_arg#*=}"
            ;;
        --discover-wp)
            cli_scan_wp='true'
            cli_scan_wp_path=''
            ;;
        --discover-wp=*)
            cli_scan_wp='true'
            cli_scan_wp_path="${cli_arg#*=}"
            ;;
        --json)
            cli_json='true'
            ;;
        --quiet|-q)
            cli_quiet='true'
            ;;
        --source-only)
            cli_source_only='true'
            ;;
        --self-update)
            self_update_mode='true'
            ;;
        --self-update-rollback)
            self_update_rollback_mode='true'
            ;;
        --check-update)
            check_update_mode='true'
            ;;
        --yes|-y)
            cli_assume_yes='true'
            ;;
        --version|-V)
            echo "backup_full_db_files_zip.sh $SCRIPT_VERSION"
            exit 0
            ;;
        --help|-h)
            echo "Verwendung: $0 [OPTIONEN]"
            echo
            echo "Optionen:"
            echo "  --project=<name>|alle   Projekt-Konfiguration (.env.<name>), die verwendet werden soll."
            echo "                          'alle' verarbeitet nacheinander alle gefundenen Projekte."
            echo "  --scope=alles|db|dateien Was gesichert werden soll: alles (Standard), db oder dateien."
            echo "  --retention-dry-run     Prüft Aufbewahrungsregeln (Staffel/GVS) und zeigt Tabellenvorschau."
            echo "  --restore               Datenbank aus vorhandenem Backup wiederherstellen (interaktiv)."
            echo "  --check|--pre-check     Pre-Backup & Sicherheitsprüfungen für das Projekt durchführen."
            echo "  --test-remote           Testet konfigurierte SFTP- und rsync-Verbindungen für das Projekt."
            echo "  --size                  Analysiert Projekt-Datengröße mit Clustern, größten Ordnern & Dateien."
            echo "  --scan-wp[=<ordner>]    Sucht nach WordPress-Installationen (Standard: .. und ../../html) und richtet .env ein."
            echo "  --json                  Gibt am Ende den Laufstatus als JSON auf stdout aus."
            echo "                          Fortschritts- und Logausgaben werden nach stderr umgeleitet."
            echo "  --quiet, -q             Unterdrückt normale Informationsausgaben (nur Fehler/Zusammenfassung)."
            echo "  --check-update          Prüft, ob eine neuere getaggte Version verfügbar ist (ändert nichts)."
            echo "  --self-update [--yes]   Aktualisiert die Skripte auf die neueste getaggte Version aus dem"
            echo "                          GitHub-Repository (mit Prüfung und Rückfrage; --yes überspringt die Rückfrage)."
            echo "  --self-update-rollback  Stellt die vor der letzten Aktualisierung gesicherte Version wieder her."
            echo "  --version, -V           Zeigt die Versionsnummer an."
            echo "  --help, -h              Zeigt diesen Hilfetext an."
            echo
            echo "Exit-Codes:"
            echo "  0 = Alles in Ordnung (Backups erfolgreich erstellt und verifiziert)"
            echo "  1 = Warnungen (z. B. Übertragung fehlgeschlagen, aber lokale Backups vorhanden)"
            echo "  2 = Fehler (ein DB-Dump oder Datei-ZIP fehlt, ist beschädigt oder Abbruch)"
            echo
            echo "Ohne Parameter im Terminal wird das interaktive Hauptmenü angezeigt."
            exit 0
            ;;
        *)
            echo "Unbekannter Parameter '$cli_arg' wird ignoriert (siehe --help)." >&2
            ;;
    esac
done

# Wenn --json aktiv ist, leiten wir alle normalen Ausgaben (stdout) nach stderr um,
# damit stdout sauber für das finale JSON-Objekt / -Array reserviert bleibt.
if [ "$cli_json" == "true" ]; then
    exec 3>&1
    exec 1>&2
fi

# Wenn --quiet aktiv ist (und nicht --json), unterdrücken wir Standardausgaben
if [ "$cli_quiet" == "true" ] && [ "$cli_json" != "true" ]; then
    exec 4>&1
    exec 1>/dev/null
fi

# Escaped einen String sicher für JSON ohne externe Abhängigkeiten wie jq
function json_escape() {
    local input="$1"
    local output=""
    # Backslash, Anführungszeichen und Steuerzeichen maskieren
    output="${input//\\/\\\\}"
    output="${output//\"/\\\"}"
    output="${output//$'\n'/\\n}"
    output="${output//$'\r'/\\r}"
    output="${output//$'\t'/\\t}"
    output="${output//$'\b'/\\b}"
    output="${output//$'\f'/\\f}"
    printf '%s' "$output"
}

# Erzeugt ein JSON-String-Array aus den übergebenen Argumenten
function json_string_array() {
    [ $# -eq 0 ] && { printf "[]"; return 0; }
    local items=("$@")
    local out="["
    local first=1
    for item in "${items[@]}"; do
        [ -z "$item" ] && continue
        if [ "$first" -eq 1 ]; then
            first=0
        else
            out+=", "
        fi
        out+="\"$(json_escape "$item")\""
    done
    out+="]"
    printf '%s' "$out"
}

# Ermittelt die Dateigröße in Bytes portabel (stat / wc)
function get_file_size_bytes() {
    local file="$1"
    if [ ! -f "$file" ]; then
        echo 0
        return 0
    fi
    local size=0
    # GNU stat (-c %s), BSD/macOS stat (-f %z) oder wc -c als Fallback
    if size=$(stat -c%s "$file" 2>/dev/null); then
        echo "$size"
    elif size=$(stat -f%z "$file" 2>/dev/null); then
        echo "$size"
    else
        size=$(wc -c < "$file" 2>/dev/null || echo 0)
        echo "${size// /}"
    fi
}

# normalisiert Eingaben für den Umfang auf 'alles' / 'db' / 'dateien'
function normalize_scope() {
    case "$1" in
        alles|all|"")
            echo "alles"
            ;;
        db|datenbank|nurdb)
            echo "db"
            ;;
        dateien|files|nurdateien)
            echo "dateien"
            ;;
        *)
            echo ""
            ;;
    esac
}

function quote_shell_value() {
    local value="$1"
    value=${value//\'/\'\\\'\'}
    printf '%s' "$value"
}

function is_valid_project_selection() {
    local choice="$1"
    local count="$2"
    [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] 2>/dev/null && [ "$choice" -le "$count" ] 2>/dev/null
}

function reset_project_config_variables() {
    local config_var
    for config_var in PROJECT_NAME PROJEKT_BASIS_DATEINAME DEFAULT_SCOPE DB_COUNT MYSQLDUMP_BIN SOURCE_FILES_DIR SFTP_HOST SFTP_PORT SFTP_KEY SFTP_PASSWORD SFTP_USER SFTP_DIRECTORY SFTP_PATH_TO_SSH_BINARY RSYNC_HOST RSYNC_PORT RSYNC_USER RSYNC_DIRECTORY RSYNC_KEY RSYNC_PASSWORD RETENTION_MODE KEEP_DAILY_DAYS KEEP_WEEKLY_DAYS KEEP_MONTHLY_DAYS KEEP_MIN_SETS RETENTION_REMOTE BACKUP_LIVE_TIME DELETE_IF_TRANSMITTED HEALTHCHECK_URL STATUS_EMAIL_ADDRESS ALERT_EMAIL_ADDRESS; do
        printf -v "$config_var" '%s' ''
    done
    unset SOURCE_FILES_DIR_IGNORE

    for config_var in ${!DB_@}; do
        if [[ "$config_var" =~ ^DB_[0-9]+_(HOST|NAME|USER|PASSWORD)$ ]]; then
            printf -v "$config_var" '%s' ''
        fi
    done
}

# Setzt oder aktualisiert einen einzelnen Konfigurationsschlüssel sicher in einer .env-Datei
function set_env_config_key() {
    local env_file="$1"
    local key="$2"
    local value="$3"
    [ -f "$env_file" ] || return 1

    local escaped_val
    escaped_val="$(quote_shell_value "$value")"
    local tmp_f="${env_file}.tmp.$$"

    grep -v "^${key}=" "$env_file" > "$tmp_f" 2>/dev/null || true
    printf "%s='%s'\n" "$key" "$escaped_val" >> "$tmp_f"
    mv "$tmp_f" "$env_file"
    chmod 600 "$env_file" 2>/dev/null || true
    return 0
}

# Gibt eine klar hervorgehobene Schritt-Überschrift auf Konsole und im Log aus
function print_backup_step() {
    local step_title="$1"
    local log_target="${2:-}"

    echo
    printf "%b--------------------------------------------------%b\n" "${CLR_CYAN}" "${CLR_RESET}"
    printf "%b[%s]%b\n" "${CLR_CYAN}${CLR_BOLD}" "$step_title" "${CLR_RESET}"
    printf "%b--------------------------------------------------%b\n" "${CLR_CYAN}" "${CLR_RESET}"

    if [ -n "$log_target" ] && [ -f "$log_target" ]; then
        {
            echo ""
            echo "--------------------------------------------------"
            echo "[$step_title]"
            echo "--------------------------------------------------"
        } >> "$log_target"
    fi
}

function normalize_nonnegative_integer() {
    local value="$1"
    local fallback="$2"
    if [[ "$value" =~ ^[0-9]+$ ]]; then
        printf '%s' "$value"
    else
        printf '%s' "$fallback"
    fi
}

# Prüft, ob eine Datei nach dem Muster .env.<name> eine echte Projekt-Konfiguration ist.
# Sicherungskopien und temporäre Dateien (.bak, .orig, .tmp.<pid>, Editor-Reste) sowie
# die Beispieldatei .env.example sind KEINE Projekte und dürfen nie als solche gesichert werden.
function is_project_env_file() {
    local file_basename
    file_basename="$(basename "$1")"
    case "$file_basename" in
        .env.example) return 1 ;;
        .env.*.bak|.env.*.bak.*|.env.*.orig|.env.*.save|.env.*.old|.env.*.swp|.env.*.swo|.env.*~) return 1 ;;
        .env.*.tmp|.env.*.tmp.*) return 1 ;;
        .env.?*) return 0 ;;
    esac
    return 1
}

# Zerlegt eine DB-Host-Angabe im WordPress-Stil in Host, Port und Socket.
# Unterstützt: "host", "host:3307", "localhost:/pfad/zum/mysql.sock", ":/pfad/zum/mysql.sock"
# Rückgabe via globale Variablen:
#   DB_CONN_HOST, DB_CONN_PORT (leer = Standard), DB_CONN_SOCKET (leer = keiner)
#   DB_CONN_ARGS (Array mit den passenden Client-Argumenten für mysql/mysqldump)
function parse_db_host() {
    local raw="$1"
    DB_CONN_HOST="$raw"
    DB_CONN_PORT=""
    DB_CONN_SOCKET=""

    if [[ "$raw" == *:* ]]; then
        local host_part="${raw%%:*}"
        local rest_part="${raw#*:}"
        if [[ "$rest_part" == /* ]]; then
            DB_CONN_SOCKET="$rest_part"
            DB_CONN_HOST="${host_part:-localhost}"
        elif [[ "$rest_part" =~ ^[0-9]+$ ]]; then
            DB_CONN_PORT="$rest_part"
            DB_CONN_HOST="$host_part"
        elif [ -z "$rest_part" ]; then
            DB_CONN_HOST="$host_part"
        fi
    fi
    [ -z "$DB_CONN_HOST" ] && DB_CONN_HOST="localhost"

    DB_CONN_ARGS=("-h$DB_CONN_HOST")
    if [ -n "$DB_CONN_SOCKET" ]; then
        DB_CONN_ARGS+=("-S$DB_CONN_SOCKET")
    elif [ -n "$DB_CONN_PORT" ]; then
        DB_CONN_ARGS+=("-P$DB_CONN_PORT")
    fi
}

# Ermittelt die wirksamen Aufbewahrungseinstellungen aus den aktuell geladenen .env-Variablen.
# Rückgabe via globale Variablen: RET_MODE, RET_DAILY, RET_WEEKLY, RET_MONTHLY, RET_MIN
# Abwärtskompatibilität: Projekte ohne RETENTION_MODE fallen auf 'tage' zurück, wenn das alte
# BACKUP_LIVE_TIME > 0 gesetzt ist, sonst auf 'aus'. Unbekannte Modi werden sicherheitshalber als 'aus' behandelt.
function resolve_retention_settings() {
    RET_MODE="${RETENTION_MODE:-}"
    RET_DAILY="$(normalize_nonnegative_integer "${KEEP_DAILY_DAYS:-}" 30)"
    RET_WEEKLY="$(normalize_nonnegative_integer "${KEEP_WEEKLY_DAYS:-}" 90)"
    RET_MONTHLY="$(normalize_nonnegative_integer "${KEEP_MONTHLY_DAYS:-}" 365)"
    RET_MIN="$(normalize_nonnegative_integer "${KEEP_MIN_SETS:-}" 3)"

    if [ -z "$RET_MODE" ]; then
        if [[ "${BACKUP_LIVE_TIME:-}" =~ ^[0-9]+$ ]] && [ "$((10#${BACKUP_LIVE_TIME}))" -gt 0 ]; then
            RET_MODE="tage"
            [ -z "${KEEP_DAILY_DAYS:-}" ] && RET_DAILY="$((10#${BACKUP_LIVE_TIME}))"
        else
            RET_MODE="aus"
        fi
    fi

    case "$RET_MODE" in
        staffel|tage|aus) ;;
        *) RET_MODE="aus" ;;
    esac
}

# Ermittelt den passenden Wert für StrictHostKeyChecking (Rückgabe via globale Variable SSH_HOSTKEY_MODE).
# 'accept-new' gibt es erst ab OpenSSH 7.6. Auf älteren Systemen wird dasselbe Verhalten nachgebildet:
# ein noch unbekannter Host-Key wird einmalig per ssh-keyscan in known_hosts eingetragen, danach gilt 'yes'.
SSH_ACCEPT_NEW_SUPPORTED=""
SSH_HOSTKEY_MODE="yes"
function ssh_hostkey_checking_mode() {
    local host="$1"
    local port="${2:-22}"
    local ssh_bin="${3:-}"
    [ -n "$ssh_bin" ] && [ -x "$ssh_bin" ] || ssh_bin="$(command -v ssh 2>/dev/null)"

    if [ -z "$SSH_ACCEPT_NEW_SUPPORTED" ]; then
        if [ -n "$ssh_bin" ] && "$ssh_bin" -o StrictHostKeyChecking=accept-new -G localhost >/dev/null 2>&1; then
            SSH_ACCEPT_NEW_SUPPORTED="yes"
        else
            SSH_ACCEPT_NEW_SUPPORTED="no"
        fi
    fi

    if [ "$SSH_ACCEPT_NEW_SUPPORTED" = "yes" ]; then
        SSH_HOSTKEY_MODE="accept-new"
        return 0
    fi

    if [ -n "$host" ] && command -v ssh-keygen >/dev/null 2>&1 && command -v ssh-keyscan >/dev/null 2>&1; then
        local lookup="$host"
        [ "$port" != "22" ] && lookup="[$host]:$port"
        if ! ssh-keygen -F "$lookup" >/dev/null 2>&1; then
            mkdir -p "$HOME/.ssh" 2>/dev/null && chmod 700 "$HOME/.ssh" 2>/dev/null
            ssh-keyscan -T 10 -p "$port" "$host" >> "$HOME/.ssh/known_hosts" 2>/dev/null || true
        fi
    fi
    SSH_HOSTKEY_MODE="yes"
}

# Baut die gemeinsamen SSH-Optionen für sftp (-o ...) auf. Rückgabe via globales Array SSH_COMMON_OPTS.
# Enthält Port, Timeouts (auch gegen hängende Übertragungen), Host-Key-Prüfung und die Authentifizierungsart.
function build_ssh_common_opts() {
    local host="$1"
    local port="${2:-22}"
    local key="${3:-}"
    local password="${4:-}"
    local ssh_bin="${5:-}"

    ssh_hostkey_checking_mode "$host" "$port" "$ssh_bin"
    SSH_COMMON_OPTS=(
        -o "Port=$port"
        -o "ConnectTimeout=15"
        -o "ServerAliveInterval=30"
        -o "ServerAliveCountMax=4"
        -o "StrictHostKeyChecking=$SSH_HOSTKEY_MODE"
    )
    if [ -n "$key" ]; then
        SSH_COMMON_OPTS+=(-o "PubkeyAuthentication=yes" -o "IdentityFile=$key")
        if [ -n "$password" ]; then
            SSH_COMMON_OPTS+=(-o "BatchMode=no")
        else
            SSH_COMMON_OPTS+=(-o "BatchMode=yes")
        fi
    elif [ -n "$password" ]; then
        SSH_COMMON_OPTS+=(-o "BatchMode=no" -o "PubkeyAuthentication=no" -o "NumberOfPasswordPrompts=1")
    else
        SSH_COMMON_OPTS+=(-o "BatchMode=yes")
    fi
}

# Baut das ssh-Kommando für rsync (-e "...") auf. Rückgabe via globale Variable RSYNC_SSH_CMD.
function build_rsync_ssh_cmd() {
    local host="$1"
    local port="${2:-22}"
    local key="${3:-}"
    local password="${4:-}"

    ssh_hostkey_checking_mode "$host" "$port"
    RSYNC_SSH_CMD="ssh -p $port -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=4 -o StrictHostKeyChecking=$SSH_HOSTKEY_MODE"
    if [ -n "$key" ]; then
        RSYNC_SSH_CMD="$RSYNC_SSH_CMD -i '$key' -o PubkeyAuthentication=yes"
        [ -z "$password" ] && RSYNC_SSH_CMD="$RSYNC_SSH_CMD -o BatchMode=yes"
    elif [ -n "$password" ]; then
        RSYNC_SSH_CMD="$RSYNC_SSH_CMD -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1"
    else
        RSYNC_SSH_CMD="$RSYNC_SSH_CMD -o BatchMode=yes"
    fi
}

# Listet die Dateien eines Remote-Verzeichnisses per SFTP auf.
# Parameter: host port user key password directory ssh_bin
# Rückgabe via globale Arrays SFTP_LIST_NAMES / SFTP_LIST_SIZES sowie SFTP_LIST_OUTPUT (Rohausgabe)
# Rückgabewert: Exit-Status von sftp (0 = Liste gültig)
function sftp_list_remote_files() {
    local host="$1"
    local port="${2:-22}"
    local user="$3"
    local key="${4:-}"
    local password="${5:-}"
    local directory="${6:-}"
    local ssh_bin="${7:-}"

    SFTP_LIST_NAMES=()
    SFTP_LIST_SIZES=()
    SFTP_LIST_OUTPUT=""

    local ls_batch
    ls_batch="$(mktemp 2>/dev/null || mktemp -t 'sftpls')" || return 1
    chmod 600 "$ls_batch" 2>/dev/null || true
    register_temp_file "$ls_batch"
    if [ -n "$directory" ]; then
        printf 'cd "%s"\n' "$directory" > "$ls_batch"
    else
        : > "$ls_batch"
    fi
    printf 'ls -l\nexit\n' >> "$ls_batch"

    build_ssh_common_opts "$host" "$port" "$key" "$password" "$ssh_bin"

    local ls_rc=0
    if [ -n "$password" ]; then
        SFTP_LIST_OUTPUT=$(run_with_ssh_password "$password" sftp ${ssh_bin:+-S "$ssh_bin"} "${SSH_COMMON_OPTS[@]}" -b "$ls_batch" "$user@$host" 2>&1) || ls_rc=$?
    else
        SFTP_LIST_OUTPUT=$(sftp ${ssh_bin:+-S "$ssh_bin"} "${SSH_COMMON_OPTS[@]}" -b "$ls_batch" "$user@$host" 2>&1) || ls_rc=$?
    fi
    rm -f "$ls_batch"
    [ "$ls_rc" -ne 0 ] && return "$ls_rc"

    local line
    while IFS= read -r line; do
        [[ "$line" =~ ^[-l] ]] || continue
        local f_size
        local f_name
        f_size=$(awk '{print $5}' <<< "$line")
        f_name=$(awk '{for(i=9;i<=NF;++i) printf "%s%s", $i, (i==NF?"":" ")}' <<< "$line")
        [ -z "$f_name" ] && continue
        # Nicht lesbare Größe heißt "unbekannt", nicht "leer": Sonst gälte die Datei später als kaputtes Backup.
        [[ "$f_size" =~ ^[0-9]+$ ]] || f_size="?"
        SFTP_LIST_NAMES+=("$f_name")
        SFTP_LIST_SIZES+=("$f_size")
    done <<< "$SFTP_LIST_OUTPUT"
    return 0
}

# Temporäre Dateien und Projekt-Sperren, die beim Beenden (auch bei Abbruch) aufgeräumt werden
BACKUP_TEMP_FILES=()
BACKUP_TEMP_DIRS=()
BACKUP_ACTIVE_LOCKS=()

function register_temp_file() {
    BACKUP_TEMP_FILES+=("$1")
}

# Ordner, die beim Beenden des Skripts samt Inhalt gelöscht werden (z. B. ein entpackter Dump beim Wiederherstellen)
function register_temp_dir() {
    BACKUP_TEMP_DIRS+=("$1")
}

# Sperrt ein Projekt gegen parallele Läufe (z. B. Cronjob + manueller Start oder überlappende Cron-Läufe).
# Die Sperre ist ein Verzeichnis (atomar per mkdir) mit der PID des Besitzers; verwaiste Sperren
# (Prozess existiert nicht mehr) werden automatisch übernommen.
# Rückgabewert: 0 = Sperre erhalten, 1 = Projekt wird gerade von einem anderen Lauf gesichert
function acquire_project_lock() {
    local basis="$1"
    local lock_dir="$basename/.${basis}.backup.lock"
    local attempt
    for attempt in 1 2; do
        if mkdir "$lock_dir" 2>/dev/null; then
            echo "$$" > "$lock_dir/pid.lock"
            BACKUP_ACTIVE_LOCKS+=("$lock_dir")
            return 0
        fi
        local lock_pid=""
        lock_pid="$(cat "$lock_dir/pid.lock" 2>/dev/null || true)"
        if [[ "$lock_pid" =~ ^[0-9]+$ ]] && kill -0 "$lock_pid" 2>/dev/null; then
            PROJECT_LOCK_HOLDER_PID="$lock_pid"
            return 1
        fi
        # Verwaiste Sperre entfernen und erneut versuchen
        rm -f "$lock_dir/pid.lock" 2>/dev/null
        rmdir "$lock_dir" 2>/dev/null || true
    done
    PROJECT_LOCK_HOLDER_PID=""
    return 1
}

# Sperre der Selbst-Aktualisierung (ein Ordner, atomar per mkdir, mit PID wie die Projektsperren)
SELF_UPDATE_LOCK_DIRNAME=".self_update.lock"

# Rückgabewert 0, wenn gerade ein lebender Prozess die Skripte aktualisiert
function self_update_lock_active() {
    local lock_dir="$basename/$SELF_UPDATE_LOCK_DIRNAME"
    [ -d "$lock_dir" ] || return 1
    local lock_pid=""
    lock_pid="$(cat "$lock_dir/pid.lock" 2>/dev/null || true)"
    [[ "$lock_pid" =~ ^[0-9]+$ ]] && [ "$lock_pid" != "$$" ] && kill -0 "$lock_pid" 2>/dev/null
}

# Übernimmt die Sperre der Selbst-Aktualisierung. Rückgabewert: 0 = erhalten, 1 = läuft schon
function acquire_self_update_lock() {
    local lock_dir="$basename/$SELF_UPDATE_LOCK_DIRNAME"
    local attempt
    for attempt in 1 2; do
        if mkdir "$lock_dir" 2>/dev/null; then
            echo "$$" > "$lock_dir/pid.lock"
            BACKUP_ACTIVE_LOCKS+=("$lock_dir")
            return 0
        fi
        self_update_lock_active && return 1
        # Verwaiste Sperre (Prozess gibt es nicht mehr) entfernen und erneut versuchen
        rm -f "$lock_dir/pid.lock" 2>/dev/null
        rmdir "$lock_dir" 2>/dev/null || true
    done
    return 1
}

function release_project_lock() {
    local basis="$1"
    local lock_dir="$basename/.${basis}.backup.lock"
    local remaining=()
    local l
    for l in ${BACKUP_ACTIVE_LOCKS[@]+"${BACKUP_ACTIVE_LOCKS[@]}"}; do
        if [ "$l" = "$lock_dir" ]; then
            rm -f "$l/pid.lock" 2>/dev/null
            rmdir "$l" 2>/dev/null || true
        else
            remaining+=("$l")
        fi
    done
    BACKUP_ACTIVE_LOCKS=(${remaining[@]+"${remaining[@]}"})
}

# Räumt beim Beenden des Skripts temporäre Dateien und eigene Sperren auf (per trap EXIT)
function cleanup_on_exit() {
    local item
    for item in ${BACKUP_TEMP_FILES[@]+"${BACKUP_TEMP_FILES[@]}"}; do
        [ -n "$item" ] && rm -f "$item" 2>/dev/null
    done
    for item in ${BACKUP_TEMP_DIRS[@]+"${BACKUP_TEMP_DIRS[@]}"}; do
        [ -n "$item" ] && [ "$item" != "/" ] && rm -rf "$item" 2>/dev/null
    done
    for item in ${BACKUP_ACTIVE_LOCKS[@]+"${BACKUP_ACTIVE_LOCKS[@]}"}; do
        rm -f "$item/pid.lock" 2>/dev/null
        rmdir "$item" 2>/dev/null || true
    done
    BACKUP_TEMP_FILES=()
    BACKUP_TEMP_DIRS=()
    BACKUP_ACTIVE_LOCKS=()
}

# Formatiert Byte-Werte lesbar (z.B. "142.50 MB", "1.20 GB")
function format_bytes_human() {
    local b="${1:-0}"
    if ! [[ "$b" =~ ^[0-9]+$ ]]; then
        echo "0 B"
        return
    fi
    if [ "$b" -ge 1073741824 ]; then
        awk "BEGIN {printf \"%.2f GB\", $b / 1073741824}"
    elif [ "$b" -ge 1048576 ]; then
        awk "BEGIN {printf \"%.2f MB\", $b / 1048576}"
    elif [ "$b" -ge 1024 ]; then
        awk "BEGIN {printf \"%.2f KB\", $b / 1024}"
    else
        echo "${b} B"
    fi
}

# Parst einen Backup-Dateinamen und extrahiert Metadaten
# Rückgabe via globale Variablen:
#   PARSED_BACKUP_VALID (1=gültig, 0=ungültig/fremd)
#   PARSED_BACKUP_TS (YYYY-MM-DD_HH-MM-SS)
#   PARSED_BACKUP_TYPE ("db" / "files")
#   PARSED_BACKUP_DBNAME (Name der Datenbank bei Typ "db")
function parse_backup_filename() {
    local filename="$1"
    local project_basis="$2"

    filename="${filename##*/}"
    PARSED_BACKUP_VALID=0
    PARSED_BACKUP_TS=""
    PARSED_BACKUP_TYPE=""
    PARSED_BACKUP_DBNAME=""

    # Muss zwingend mit dem Projekt-Basisdateinamen + "_" beginnen
    local prefix="${project_basis}_"
    if [[ "$filename" != "$prefix"* ]]; then
        return 1
    fi

    local rest="${filename#$prefix}"
    # Zeitstempel YYYY-MM-DD_HH-MM-SS prüfen
    if [[ "$rest" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2})_(.*)$ ]]; then
        local ts="${BASH_REMATCH[1]}"
        local suffix="${BASH_REMATCH[2]}"

        if [ "$suffix" = "files.zip" ] || [ "$suffix" = "files" ]; then
            PARSED_BACKUP_VALID=1
            PARSED_BACKUP_TS="$ts"
            PARSED_BACKUP_TYPE="files"
            PARSED_BACKUP_DBNAME=""
            return 0
        elif [[ "$suffix" == *.sql.zip ]]; then
            PARSED_BACKUP_VALID=1
            PARSED_BACKUP_TS="$ts"
            PARSED_BACKUP_TYPE="db"
            PARSED_BACKUP_DBNAME="${suffix%.sql.zip}"
            return 0
        elif [[ "$suffix" == *.sql ]]; then
            PARSED_BACKUP_VALID=1
            PARSED_BACKUP_TS="$ts"
            PARSED_BACKUP_TYPE="db"
            PARSED_BACKUP_DBNAME="${suffix%.sql}"
            return 0
        fi
    fi

    return 1
}

# Berechnet die Tage seit 1970-01-01 für ein Kalenderdatum rein in Bash (ohne externes date-Kommando)
# Rückgabe via globale Variable DAYS_FROM_CIVIL_RESULT
function days_from_civil() {
    local y=$((10#$1))
    local m=$((10#$2))
    local d=$((10#$3))
    [ "$m" -le 2 ] && y=$((y - 1))
    local era=$(( (y >= 0 ? y : y - 399) / 400 ))
    local yoe=$(( y - era * 400 ))
    local mp=$(( (m + 9) % 12 ))
    local doy=$(( (153 * mp + 2) / 5 + d - 1 ))
    local doe=$(( yoe * 365 + yoe / 4 - yoe / 100 + doy ))
    DAYS_FROM_CIVIL_RESULT=$(( era * 146097 + doe - 719468 ))
}

# Wandelt einen Zeitstempel YYYY-MM-DD_HH-MM-SS in "naive" Sekunden um (lokale Uhrzeit ohne Zeitzonenbezug)
# Rückgabe via globale Variablen NAIVE_TS_SECONDS und NAIVE_TS_DAYS; Rückgabewert 1 bei ungültigem Zeitstempel
function naive_seconds_from_timestamp() {
    local ts="$1"
    NAIVE_TS_SECONDS=0
    NAIVE_TS_DAYS=0
    if ! [[ "$ts" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})_([0-9]{2})-([0-9]{2})-([0-9]{2})$ ]]; then
        return 1
    fi
    local y=$((10#${BASH_REMATCH[1]}))
    local mo=$((10#${BASH_REMATCH[2]}))
    local d=$((10#${BASH_REMATCH[3]}))
    local h=$((10#${BASH_REMATCH[4]}))
    local mi=$((10#${BASH_REMATCH[5]}))
    local s=$((10#${BASH_REMATCH[6]}))
    if [ "$y" -lt 1970 ] || [ "$mo" -lt 1 ] || [ "$mo" -gt 12 ] || [ "$d" -lt 1 ] || [ "$d" -gt 31 ] || [ "$h" -gt 23 ] || [ "$mi" -gt 59 ] || [ "$s" -gt 60 ]; then
        return 1
    fi
    days_from_civil "$y" "$mo" "$d"
    NAIVE_TS_DAYS="$DAYS_FROM_CIVIL_RESULT"
    NAIVE_TS_SECONDS=$(( DAYS_FROM_CIVIL_RESULT * 86400 + h * 3600 + mi * 60 + s ))
    return 0
}

# Ermittelt Alter in Tagen, ISO-Woche und Monat eines Zeitstempels.
# Die Berechnung erfolgt rein in Bash und ist damit unabhängig von GNU-/BSD-/SunOS-Varianten von date.
# Rückgabe via globale Variablen:
#   PARSED_TS_VALID (1=lesbar, 0=nicht lesbar), PARSED_TS_EPOCH, PARSED_TS_AGE_DAYS, PARSED_TS_ISO_WEEK, PARSED_TS_MONTH
# Ist der Zeitstempel nicht lesbar, bleibt PARSED_TS_VALID=0; Aufrufer dürfen solche Sätze NICHT löschen.
# Der Rückgabewert ist immer 0 (auch unter 'set -e' gefahrlos aufrufbar) - maßgeblich ist PARSED_TS_VALID.
function parse_timestamp_date_info() {
    local ts="$1"
    local now_epoch="${2:-}"

    PARSED_TS_VALID=0
    PARSED_TS_EPOCH=0
    PARSED_TS_AGE_DAYS=0
    PARSED_TS_ISO_WEEK="${ts:0:4}-W00"
    PARSED_TS_MONTH="${ts:0:7}"

    # Aktuelle lokale Zeit einmal je Skriptlauf ermitteln (portabel: nur Formatangaben, keine Datumsarithmetik)
    if [ -z "${RETENTION_NOW_NAIVE:-}" ] || [ -z "${RETENTION_NOW_EPOCH:-}" ]; then
        local now_ts
        now_ts="$(date +%Y-%m-%d_%H-%M-%S 2>/dev/null)"
        if ! naive_seconds_from_timestamp "$now_ts"; then
            return 0
        fi
        RETENTION_NOW_NAIVE="$NAIVE_TS_SECONDS"
        RETENTION_NOW_EPOCH="$(date +%s 2>/dev/null)"
        [[ "$RETENTION_NOW_EPOCH" =~ ^[0-9]+$ ]] || RETENTION_NOW_EPOCH=0
    fi

    local now_naive="$RETENTION_NOW_NAIVE"
    if [[ "$now_epoch" =~ ^[0-9]+$ ]] && [ "$RETENTION_NOW_EPOCH" -gt 0 ]; then
        now_naive=$(( RETENTION_NOW_NAIVE + now_epoch - RETENTION_NOW_EPOCH ))
    fi

    if ! naive_seconds_from_timestamp "$ts"; then
        return 0
    fi
    local ts_naive="$NAIVE_TS_SECONDS"
    local ts_days="$NAIVE_TS_DAYS"
    local year=$((10#${ts:0:4}))

    local age_s=$(( now_naive - ts_naive ))
    local age_days=0
    if [ "$age_s" -gt 0 ]; then
        age_days=$(( age_s / 86400 ))
    fi

    # ISO-8601-Kalenderwoche: maßgeblich ist der Donnerstag der Woche (1970-01-01 war ein Donnerstag)
    local weekday=$(( (ts_days + 3) % 7 ))          # 0 = Montag ... 6 = Sonntag
    local thursday=$(( ts_days - weekday + 3 ))
    local iso_year="$year"
    days_from_civil $((year + 1)) 1 1
    if [ "$thursday" -ge "$DAYS_FROM_CIVIL_RESULT" ]; then
        iso_year=$((year + 1))
    else
        days_from_civil "$year" 1 1
        if [ "$thursday" -lt "$DAYS_FROM_CIVIL_RESULT" ]; then
            iso_year=$((year - 1))
        fi
    fi
    days_from_civil "$iso_year" 1 1
    local iso_week=$(( (thursday - DAYS_FROM_CIVIL_RESULT) / 7 + 1 ))

    PARSED_TS_VALID=1
    PARSED_TS_EPOCH="$ts_naive"
    PARSED_TS_AGE_DAYS="$age_days"
    printf -v PARSED_TS_ISO_WEEK '%04d-W%02d' "$iso_year" "$iso_week"
    PARSED_TS_MONTH="${ts:0:7}"
    return 0
}

# Fasst gefundene Dateien zu atomaren Backup-Sätzen nach Zeitstempel zusammen
# Eingabe:
#   $1: project_basis
#   $2: expect_files (true/false)
#   $3..$N: expected_db_names
# Liest globale Arrays RAW_FILES und RAW_SIZES
# Füllt globale Ergebnis-Arrays (sortiert absteigend nach Zeitstempel):
#   SET_TIMESTAMPS, SET_IS_COMPLETE, SET_HAS_DBS, SET_HAS_FILES, SET_BYTES, SET_FILES_COUNT, SET_FILE_LIST, SET_SCOPE_DESC
#
# Vollständigkeit: Ein Satz gilt als vollständig, wenn er einem gültigen Sicherungsumfang entspricht:
#   - "alles":   alle erwarteten Datenbanken + Datei-Archiv
#   - "db":      alle erwarteten Datenbanken (Lauf mit --scope=db)
#   - "dateien": nur das Datei-Archiv (Lauf mit --scope=dateien)
# Unvollständig ist ein Satz nur, wenn Datenbank-Dumps vorhanden sind, aber erwartete Datenbanken fehlen.
# ($2 expect_files bleibt aus Kompatibilitätsgründen in der Signatur erhalten, wird aber nicht mehr ausgewertet.)
function group_backup_sets() {
    local project_basis="$1"
    : "${2:-}" # expect_files: nicht mehr ausgewertet
    shift 2
    local expected_dbs=("$@")

    SET_TIMESTAMPS=()
    SET_IS_COMPLETE=()
    SET_HAS_DBS=()
    SET_HAS_FILES=()
    SET_BYTES=()
    SET_FILES_COUNT=()
    SET_FILE_LIST=()
    SET_SCOPE_DESC=()

    local raw_count="${#RAW_FILES[@]}"
    [ "$raw_count" -eq 0 ] && return 0

    local parsed_lines=()
    local i
    for ((i=0; i<raw_count; i++)); do
        local fname="${RAW_FILES[$i]}"
        # "?" = Größe unbekannt (zählt als vorhanden), "0" = leere Datei (zählt nicht als Backup)
        local fsize="${RAW_SIZES[$i]:-?}"
        if parse_backup_filename "$fname" "$project_basis"; then
            local dbname_clean="${PARSED_BACKUP_DBNAME:--}"
            parsed_lines+=("$PARSED_BACKUP_TS|$PARSED_BACKUP_TYPE|$dbname_clean|$fsize|$(basename "$fname")")
        fi
    done

    [ "${#parsed_lines[@]}" -eq 0 ] && return 0

    local sorted_records
    sorted_records="$(printf "%s\n" "${parsed_lines[@]}" | sort -r -t'|' -k1,1)"

    local current_ts=""
    local set_bytes=0
    local set_files_count=0
    local set_file_list=()
    local set_dbs=()
    local set_has_files=0
    local set_empty=()

    _finalize_set() {
        [ -z "$current_ts" ] && return 0

        local is_complete=1
        local has_all_dbs=0
        local missing_items=()

        # Datenbanken nur prüfen, wenn der Satz überhaupt Dumps enthält
        # (ein reiner Datei-Satz aus einem Lauf mit --scope=dateien ist vollständig)
        if [ "${#set_dbs[@]}" -gt 0 ]; then
            has_all_dbs=1
            local exp_db
            for exp_db in "${expected_dbs[@]}"; do
                [ -z "$exp_db" ] && continue
                local found_db=0
                local s_db
                for s_db in "${set_dbs[@]}"; do
                    if [ "$s_db" = "$exp_db" ]; then
                        found_db=1
                        break
                    fi
                done
                if [ "$found_db" -ne 1 ]; then
                    is_complete=0
                    has_all_dbs=0
                    missing_items+=("DB:$exp_db")
                fi
            done
        fi

        # Eine Datei mit 0 Bytes ist kein Backup und wird behandelt, als gäbe es sie nicht. Was im selben Satz
        # brauchbar ist (z. B. das Datei-Archiv neben einem leeren Dump), behält seinen Schutz. Bleibt gar nichts
        # Brauchbares übrig, gilt der Satz als unvollständig: Er zählt dann weder zum Mindestbestand noch
        # "deckt" er eine Woche oder einen Monat ab.
        if [ "${#set_empty[@]}" -gt 0 ]; then
            local e_f
            for e_f in "${set_empty[@]}"; do
                missing_items+=("leer:$e_f")
            done
            if [ "${#set_dbs[@]}" -eq 0 ] && [ "$set_has_files" -ne 1 ]; then
                is_complete=0
            fi
        fi

        local scope_desc=""
        if [ "${#set_dbs[@]}" -gt 0 ] && [ "$set_has_files" -eq 1 ]; then
            scope_desc="${#set_dbs[@]} DBs + files"
        elif [ "${#set_dbs[@]}" -gt 0 ]; then
            scope_desc="${#set_dbs[@]} DB(s)"
        elif [ "$set_has_files" -eq 1 ]; then
            scope_desc="files"
        else
            scope_desc="leer"
        fi

        if [ "$is_complete" -ne 1 ] && [ "${#missing_items[@]}" -gt 0 ]; then
            scope_desc="unvollständig: fehlt ${missing_items[*]}"
        elif [ "${#set_empty[@]}" -gt 0 ]; then
            scope_desc="$scope_desc (ohne ${#set_empty[@]} leere Datei(en))"
        fi

        SET_TIMESTAMPS+=("$current_ts")
        SET_IS_COMPLETE+=("$is_complete")
        SET_HAS_DBS+=("$has_all_dbs")
        SET_HAS_FILES+=("$set_has_files")
        SET_BYTES+=("$set_bytes")
        SET_FILES_COUNT+=("$set_files_count")
        SET_FILE_LIST+=("${set_file_list[*]}")
        SET_SCOPE_DESC+=("$scope_desc")
    }

    while IFS='|' read -r r_ts r_type r_dbname r_size r_fname; do
        [ -z "$r_ts" ] && continue
        if [ "$r_ts" != "$current_ts" ]; then
            _finalize_set
            current_ts="$r_ts"
            set_bytes=0
            set_files_count=0
            set_file_list=()
            set_dbs=()
            set_has_files=0
            set_empty=()
        fi

        set_files_count=$((set_files_count + 1))
        set_file_list+=("$r_fname")
        if [ "$r_size" = "0" ]; then
            set_empty+=("$r_fname")
            continue
        fi
        [[ "$r_size" =~ ^[0-9]+$ ]] && set_bytes=$((set_bytes + r_size))
        if [ "$r_type" = "db" ]; then
            [ "$r_dbname" != "-" ] && set_dbs+=("$r_dbname")
        elif [ "$r_type" = "files" ]; then
            set_has_files=1
        fi
    done <<< "$sorted_records"
    _finalize_set
}

# Wendet Aufbewahrungsregeln (Großvater-Vater-Sohn / Staffel, Tage oder Aus) auf gruppierte Sätze an
# Parameter:
#   $1: mode ('staffel', 'tage', 'aus')
#   $2: daily_days (Standard: 30)
#   $3: weekly_days (Standard: 90)
#   $4: monthly_days (Standard: 365, 0 = unbegrenzt)
#   $5: min_sets (Standard: 3)
#   $6: now_epoch (Standard: aktuelle Zeit)
# Füllt globale Ergebnis-Arrays:
#   SET_DECISIONS ("BEHALTEN" / "LOESCHEN")
#   SET_REASONS ("taeglich", "woechentlich", "monatlich", "minimum", "unvollstaendig_alt", "unvollstaendig_neu", "tage_abgelaufen", "zu_alt", "retention_aus", "datum_unlesbar")
#   SET_AGE_DAYS, SET_ISO_WEEKS, SET_MONTHS
function evaluate_retention_sets() {
    local mode="${1:-staffel}"
    local daily_days="${2:-30}"
    local weekly_days="${3:-90}"
    local monthly_days="${4:-365}"
    local min_sets="${5:-3}"
    local now_epoch="${6:-}"

    local count="${#SET_TIMESTAMPS[@]}"
    SET_DECISIONS=()
    SET_REASONS=()
    SET_AGE_DAYS=()
    SET_ISO_WEEKS=()
    SET_MONTHS=()
    local set_ts_valid=()

    local i
    for ((i=0; i<count; i++)); do
        local ts="${SET_TIMESTAMPS[$i]}"
        parse_timestamp_date_info "$ts" "$now_epoch"
        set_ts_valid[$i]="$PARSED_TS_VALID"
        SET_AGE_DAYS[$i]="$PARSED_TS_AGE_DAYS"
        SET_ISO_WEEKS[$i]="$PARSED_TS_ISO_WEEK"
        SET_MONTHS[$i]="$PARSED_TS_MONTH"
    done

    if [ "$mode" = "aus" ]; then
        for ((i=0; i<count; i++)); do
            SET_DECISIONS[$i]="BEHALTEN"
            SET_REASONS[$i]="retention_aus"
        done
        return 0
    fi

    # Abgedeckte Wochen/Monate getrennt für Datenbank- und Datei-Sicherungen merken, damit z. B. ein
    # täglicher Nur-DB-Satz nicht das einzige Datei-Archiv einer Woche bzw. eines Monats verdrängt.
    local seen_weeks_db=" "
    local seen_weeks_files=" "
    local seen_months_db=" "
    local seen_months_files=" "
    local succ_rank=0
    local rank_db=0
    local rank_files=0
    local has_newer_complete=0
    local kept_any_db=0
    local kept_any_files=0

    for ((i=0; i<count; i++)); do
        local is_comp="${SET_IS_COMPLETE[$i]}"
        local age="${SET_AGE_DAYS[$i]}"
        local week="${SET_ISO_WEEKS[$i]}"
        local month="${SET_MONTHS[$i]}"
        # Ohne Angabe (z. B. bei direktem Aufruf aus Tests) gilt ein Satz als Voll-Satz
        local has_db="${SET_HAS_DBS[$i]:-1}"
        local has_files="${SET_HAS_FILES[$i]:-1}"

        # Sicherheitsnetz: Sätze mit nicht lesbarem Datum werden niemals gelöscht
        if [ "${set_ts_valid[$i]}" != "1" ]; then
            SET_DECISIONS[$i]="BEHALTEN"
            SET_REASONS[$i]="datum_unlesbar"
            continue
        fi

        if [ "$is_comp" != "1" ] && [ "$is_comp" != "true" ]; then
            if [ "$age" -le 7 ]; then
                SET_DECISIONS[$i]="BEHALTEN"
                SET_REASONS[$i]="unvollstaendig_neu"
            elif [ "$has_newer_complete" -eq 1 ]; then
                SET_DECISIONS[$i]="LOESCHEN"
                SET_REASONS[$i]="unvollstaendig_alt"
            else
                SET_DECISIONS[$i]="BEHALTEN"
                SET_REASONS[$i]="minimum"
            fi
            continue
        fi

        # Vollständiger Satz
        succ_rank=$((succ_rank + 1))
        [ "$has_db" = "1" ] && rank_db=$((rank_db + 1))
        [ "$has_files" = "1" ] && rank_files=$((rank_files + 1))
        has_newer_complete=1

        local decision="LOESCHEN"
        local reason="zu_alt"
        [ "$mode" = "tage" ] && reason="tage_abgelaufen"

        if [ "$mode" = "tage" ]; then
            if [ "$daily_days" -eq 0 ] || [ "$age" -le "$daily_days" ]; then
                decision="BEHALTEN"
                reason="taeglich"
            fi
        else
            # mode == "staffel"
            # 1. Tägliche Staffel (alle Sätze bis daily_days)
            if [ "$age" -le "$daily_days" ]; then
                decision="BEHALTEN"
                reason="taeglich"

            # 2. Wöchentliche Staffel (bis weekly_days: jüngster Satz der ISO-Woche je Sicherungsart)
            elif [ "$age" -le "$weekly_days" ]; then
                if { [ "$has_db" = "1" ] && [[ "$seen_weeks_db" != *" $week "* ]]; } || { [ "$has_files" = "1" ] && [[ "$seen_weeks_files" != *" $week "* ]]; }; then
                    decision="BEHALTEN"
                    reason="woechentlich"
                fi

            # 3. Monatliche Staffel (bis monthly_days oder unbegrenzt wenn 0: jüngster Satz des Kalendermonats je Sicherungsart)
            elif [ "$monthly_days" -eq 0 ] || [ "$age" -le "$monthly_days" ]; then
                if { [ "$has_db" = "1" ] && [[ "$seen_months_db" != *" $month "* ]]; } || { [ "$has_files" = "1" ] && [[ "$seen_months_files" != *" $month "* ]]; }; then
                    decision="BEHALTEN"
                    reason="monatlich"
                fi
            fi
        fi

        # Mindestbestand: die jüngsten N Sätze mit Datenbank(en) und die jüngsten N Sätze mit Datei-Archiv
        # bleiben unabhängig vom Alter erhalten, je Sicherungsart getrennt gezählt. Sonst verbrauchen tägliche
        # Nur-Datenbank-Sätze den Mindestbestand, und von den selteneren Datei-Archiven bliebe nur eines.
        if [ "$decision" != "BEHALTEN" ]; then
            if { [ "$has_db" = "1" ] && [ "$rank_db" -le "$min_sets" ]; } || { [ "$has_files" = "1" ] && [ "$rank_files" -le "$min_sets" ]; }; then
                decision="BEHALTEN"
                reason="minimum"
            elif { [ "$has_db" = "1" ] && [ "$kept_any_db" -eq 0 ]; } || { [ "$has_files" = "1" ] && [ "$kept_any_files" -eq 0 ]; }; then
                decision="BEHALTEN"
                reason="minimum"
            fi
        fi

        if [ "$decision" = "BEHALTEN" ]; then
            if [ "$has_db" = "1" ]; then
                kept_any_db=1
                seen_weeks_db="${seen_weeks_db}${week} "
                seen_months_db="${seen_months_db}${month} "
            fi
            if [ "$has_files" = "1" ]; then
                kept_any_files=1
                seen_weeks_files="${seen_weeks_files}${week} "
                seen_months_files="${seen_months_files}${month} "
            fi
        fi

        SET_DECISIONS[$i]="$decision"
        SET_REASONS[$i]="$reason"
    done
}

# Führt die lokale Aufbewahrungsbereinigung für ein Projekt durch
# Parameter:
#   $1: project_env_file
#   $2: is_dry_run ("true"/"false")
#   $3: log_target (Standard: /dev/null)
#   $4: allow_delete ("true"/"false", Standard: "true")
function apply_retention_local() {
    local p_env="$1"
    local is_dry_run="${2:-false}"
    local log_target="${3:-/dev/null}"
    local allow_delete="${4:-true}"

    RETENTION_LOCAL_KEPT=0
    RETENTION_LOCAL_DELETED=0
    RETENTION_LOCAL_FREED_BYTES=0

    [ -f "$p_env" ] || return 0
    local p_name
    p_name="$(project_name_from_env_file "$p_env")"

    local PROJEKT_BASIS_DATEINAME=""
    local RETENTION_MODE=""
    local BACKUP_LIVE_TIME=""
    local KEEP_DAILY_DAYS=""
    local KEEP_WEEKLY_DAYS=""
    local KEEP_MONTHLY_DAYS=""
    local KEEP_MIN_SETS=""
    local SOURCE_FILES_DIR=""
    local DB_COUNT=""

    reset_project_config_variables
    # shellcheck source=/dev/null
    source "$p_env"

    local p_env_dir
    p_env_dir="$(cd "$(dirname "$p_env")" && pwd)"
    local p_basis="${PROJEKT_BASIS_DATEINAME:-$p_name}"
    local backup_dir="$p_env_dir/$p_basis/"
    [ -d "$backup_dir" ] || return 0

    resolve_retention_settings
    local ret_mode="$RET_MODE"
    local daily_days="$RET_DAILY"
    local weekly_days="$RET_WEEKLY"
    local monthly_days="$RET_MONTHLY"
    local min_sets="$RET_MIN"

    local expect_files="false"
    [ -n "$SOURCE_FILES_DIR" ] && expect_files="true"

    local exp_dbs=()
    if [ -n "$DB_COUNT" ] && [ "$DB_COUNT" -gt 0 ] 2>/dev/null; then
        local d_i
        for ((d_i=1; d_i<=DB_COUNT; d_i++)); do
            local d_var="DB_${d_i}_NAME"
            [ -n "${!d_var:-}" ] && exp_dbs+=("${!d_var}")
        done
    fi

    RAW_FILES=()
    RAW_SIZES=()
    local f
    for f in "$backup_dir"*; do
        [ -f "$f" ] || continue
        local fname
        fname="$(basename "$f")"
        if parse_backup_filename "$fname" "$p_basis"; then
            RAW_FILES+=("$fname")
            RAW_SIZES+=("$(get_file_size_bytes "$f")")
        fi
    done

    if [ "${#RAW_FILES[@]}" -gt 0 ]; then
        group_backup_sets "$p_basis" "$expect_files" "${exp_dbs[@]}"
        evaluate_retention_sets "$ret_mode" "$daily_days" "$weekly_days" "$monthly_days" "$min_sets"

        local delete_timestamps=" "
        local s_idx
        for ((s_idx=0; s_idx<${#SET_TIMESTAMPS[@]}; s_idx++)); do
            local ts="${SET_TIMESTAMPS[$s_idx]}"
            local dec="${SET_DECISIONS[$s_idx]}"
            local rsn="${SET_REASONS[$s_idx]}"
            local s_bytes="${SET_BYTES[$s_idx]}"
            local s_fcount="${SET_FILES_COUNT[$s_idx]}"

            if [ "$dec" = "BEHALTEN" ]; then
                RETENTION_LOCAL_KEPT=$((RETENTION_LOCAL_KEPT + 1))
            else
                RETENTION_LOCAL_DELETED=$((RETENTION_LOCAL_DELETED + 1))
                RETENTION_LOCAL_FREED_BYTES=$((RETENTION_LOCAL_FREED_BYTES + s_bytes))

                if [ "$is_dry_run" != "true" ] && [ "$allow_delete" = "true" ]; then
                    echo "[RETENTION][LOKAL] Lösche Satz $ts (Grund: $rsn, $s_fcount Dateien, $(format_bytes_human "$s_bytes"))" | tee -a "$log_target"
                    delete_timestamps="${delete_timestamps}${ts} "
                fi
            fi
        done

        # Dateien der zu löschenden Sätze in einem Durchlauf über den Zeitstempel im Dateinamen bestimmen
        # (robust auch bei Leerzeichen im Namen; nur Dateien, die dem Projektmuster entsprechen)
        if [ "$delete_timestamps" != " " ]; then
            local r_i
            for ((r_i=0; r_i<${#RAW_FILES[@]}; r_i++)); do
                local del_f="${RAW_FILES[$r_i]}"
                if parse_backup_filename "$del_f" "$p_basis" && [[ "$delete_timestamps" == *" $PARSED_BACKUP_TS "* ]]; then
                    rm -f "$backup_dir$del_f"
                    echo "  [LOKAL] gelöscht: $del_f" | tee -a "$log_target"
                fi
            done
        fi
    fi

    if [ "$is_dry_run" != "true" ] && [ "$allow_delete" = "true" ]; then
        # Als defekt markierte Dateien (fehlgeschlagene Selbstprüfung) nach 7 Tagen entfernen
        cleanup_defect_backup_files "$backup_dir" "$p_basis" "$log_target"

        # Alte Logs bereinigen
        local log_clean_days="$daily_days"
        [ "$log_clean_days" -lt 30 ] && log_clean_days=30
        cleanup_old_project_logs "$p_basis" "$log_clean_days"
    fi

    return 0
}

# Entfernt als defekt markierte Backup-Dateien (<basis>_<zeitstempel>_*.defekt), die älter als 7 Tage sind.
# Diese Dateien stammen aus Läufen mit fehlgeschlagener Selbstprüfung und zählen nie als gültiger Satz.
function cleanup_defect_backup_files() {
    local backup_dir="$1"
    local p_basis="$2"
    local log_target="${3:-/dev/null}"
    [ -d "$backup_dir" ] || return 0

    local f
    for f in "${backup_dir%/}/${p_basis}_"*.defekt; do
        [ -f "$f" ] || continue
        local fname
        fname="$(basename "$f")"
        local rest="${fname#"${p_basis}_"}"
        local ts="${rest:0:19}"
        parse_timestamp_date_info "$ts"
        if [ "$PARSED_TS_VALID" = "1" ] && [ "$PARSED_TS_AGE_DAYS" -gt 7 ]; then
            rm -f "$f"
            echo "  [LOKAL] defekte Datei nach 7 Tagen entfernt: $fname" | tee -a "$log_target"
        fi
    done
}

# Löscht Logdateien eines Projekts, die älter als N Tage sind. Das Alter wird aus dem Zeitstempel im
# Dateinamen bestimmt (<basis>_<YYYY-MM-DD_HH-MM-SS>.log), damit keine Logs anderer Projekte mit
# ähnlichem Namensanfang (z. B. "kunde" und "kunde_alt") getroffen werden.
function cleanup_old_project_logs() {
    local p_basis="$1"
    local max_age_days="$2"
    local log_dir="$basename/log"
    [ -d "$log_dir" ] || return 0

    local f
    for f in "$log_dir/${p_basis}_"*.log; do
        [ -f "$f" ] || continue
        local fname
        fname="$(basename "$f")"
        local rest="${fname#"${p_basis}_"}"
        [ "${#rest}" -eq 23 ] || continue          # exakt "<zeitstempel>.log"
        parse_timestamp_date_info "${rest%.log}"
        if [ "$PARSED_TS_VALID" = "1" ] && [ "$PARSED_TS_AGE_DAYS" -gt "$max_age_days" ]; then
            rm -f "$f"
        fi
    done
}

# Führt die entfernte Aufbewahrungsbereinigung via SFTP-Batch durch
# Parameter:
#   $1: project_env_file
#   $2: is_dry_run ("true"/"false")
#   $3: log_target (Standard: /dev/null)
#   $4: allow_delete ("true"/"false", Standard: "true")
function apply_retention_remote() {
    local p_env="$1"
    local is_dry_run="${2:-false}"
    local log_target="${3:-/dev/null}"
    local allow_delete="${4:-true}"

    RETENTION_REMOTE_KEPT=0
    RETENTION_REMOTE_DELETED=0
    RETENTION_REMOTE_FREED_BYTES=0
    RETENTION_REMOTE_ERROR=""
    RETENTION_REMOTE_TARGETS=0

    # Ergebnis-Arrays leeren, damit Aufrufer (z. B. die Dry-Run-Vorschau) keine lokalen Sätze als "remote" anzeigen
    SET_TIMESTAMPS=()
    SET_IS_COMPLETE=()
    SET_HAS_DBS=()
    SET_HAS_FILES=()
    SET_BYTES=()
    SET_FILES_COUNT=()
    SET_FILE_LIST=()
    SET_SCOPE_DESC=()
    SET_DECISIONS=()
    SET_REASONS=()

    [ -f "$p_env" ] || return 0
    local p_name
    p_name="$(project_name_from_env_file "$p_env")"

    local PROJEKT_BASIS_DATEINAME=""
    local RETENTION_MODE=""
    local BACKUP_LIVE_TIME=""
    local KEEP_DAILY_DAYS=""
    local KEEP_WEEKLY_DAYS=""
    local KEEP_MONTHLY_DAYS=""
    local KEEP_MIN_SETS=""
    local RETENTION_REMOTE="yes"
    local SOURCE_FILES_DIR=""
    local DB_COUNT=""

    local SFTP_HOST=""
    local SFTP_PORT="22"
    local SFTP_USER=""
    local SFTP_KEY=""
    local SFTP_PASSWORD=""
    local SFTP_DIRECTORY=""
    local SFTP_PATH_TO_SSH_BINARY=""

    local RSYNC_HOST=""
    local RSYNC_PORT="22"
    local RSYNC_USER=""
    local RSYNC_KEY=""
    local RSYNC_PASSWORD=""
    local RSYNC_DIRECTORY=""

    reset_project_config_variables
    # shellcheck source=/dev/null
    source "$p_env"

    local p_basis="${PROJEKT_BASIS_DATEINAME:-$p_name}"

    # Prüfen, ob RETENTION_REMOTE auf 'no' steht
    if [ "$RETENTION_REMOTE" = "no" ] || [ "$RETENTION_REMOTE" = "false" ]; then
        return 0
    fi

    resolve_retention_settings
    local ret_mode="$RET_MODE"
    local daily_days="$RET_DAILY"
    local weekly_days="$RET_WEEKLY"
    local monthly_days="$RET_MONTHLY"
    local min_sets="$RET_MIN"

    local expect_files="false"
    [ -n "$SOURCE_FILES_DIR" ] && expect_files="true"

    local exp_dbs=()
    if [ -n "$DB_COUNT" ] && [ "$DB_COUNT" -gt 0 ] 2>/dev/null; then
        local d_i
        for ((d_i=1; d_i<=DB_COUNT; d_i++)); do
            local d_var="DB_${d_i}_NAME"
            [ -n "${!d_var:-}" ] && exp_dbs+=("${!d_var}")
        done
    fi

    # Alle konfigurierten Remote-Ziele bereinigen (SFTP und rsync; identische Ziele nur einmal)
    local overall_rc=0
    local done_target=""

    if [ -n "$SFTP_HOST" ]; then
        done_target="$SFTP_USER@$SFTP_HOST:${SFTP_PORT:-22}:$SFTP_DIRECTORY"
        _apply_retention_remote_target "SFTP" "$SFTP_HOST" "${SFTP_PORT:-22}" "$SFTP_USER" "$SFTP_KEY" "$SFTP_PASSWORD" "$SFTP_DIRECTORY" "${SFTP_PATH_TO_SSH_BINARY:-}" || overall_rc=1
    fi
    if [ -n "$RSYNC_HOST" ] && [ "$RSYNC_USER@$RSYNC_HOST:${RSYNC_PORT:-22}:$RSYNC_DIRECTORY" != "$done_target" ]; then
        _apply_retention_remote_target "rsync" "$RSYNC_HOST" "${RSYNC_PORT:-22}" "$RSYNC_USER" "$RSYNC_KEY" "$RSYNC_PASSWORD" "$RSYNC_DIRECTORY" "" || overall_rc=1
    fi

    return "$overall_rc"
}

# Bereinigt ein einzelnes Remote-Ziel per SFTP. Wird nur von apply_retention_remote aufgerufen und nutzt
# dessen lokale Variablen (p_name, p_basis, Aufbewahrungswerte, is_dry_run, allow_delete, log_target).
function _apply_retention_remote_target() {
    local t_label="$1"
    local r_host="$2"
    local r_port="$3"
    local r_user="$4"
    local r_key="$5"
    local r_pass="$6"
    local r_dir="$7"
    local r_ssh="$8"

    RETENTION_REMOTE_TARGETS=$((RETENTION_REMOTE_TARGETS + 1))

    local ls_rc=0
    sftp_list_remote_files "$r_host" "$r_port" "$r_user" "$r_key" "$r_pass" "$r_dir" "$r_ssh" || ls_rc=$?
    if [ "$ls_rc" -ne 0 ]; then
        RETENTION_REMOTE_ERROR="SFTP-Verbindungsfehler beim Auflisten ($t_label-Ziel, Status: $ls_rc)"
        echo "Warnung: Remote-Dateiliste für '$p_name' ($t_label-Ziel) konnte nicht per SFTP abgefragt werden (Status: $ls_rc)." | tee -a "$log_target" >&2
        return 1
    fi

    RAW_FILES=()
    RAW_SIZES=()
    local l_i
    for ((l_i=0; l_i<${#SFTP_LIST_NAMES[@]}; l_i++)); do
        if parse_backup_filename "${SFTP_LIST_NAMES[$l_i]}" "$p_basis"; then
            RAW_FILES+=("${SFTP_LIST_NAMES[$l_i]}")
            RAW_SIZES+=("${SFTP_LIST_SIZES[$l_i]:-?}")
        fi
    done

    [ "${#RAW_FILES[@]}" -eq 0 ] && return 0

    group_backup_sets "$p_basis" "$expect_files" "${exp_dbs[@]}"
    evaluate_retention_sets "$ret_mode" "$daily_days" "$weekly_days" "$monthly_days" "$min_sets"

    local files_to_delete_remote=()
    local delete_timestamps=" "
    local s_idx
    for ((s_idx=0; s_idx<${#SET_TIMESTAMPS[@]}; s_idx++)); do
        local ts="${SET_TIMESTAMPS[$s_idx]}"
        local dec="${SET_DECISIONS[$s_idx]}"
        local rsn="${SET_REASONS[$s_idx]}"
        local s_bytes="${SET_BYTES[$s_idx]}"
        local s_fcount="${SET_FILES_COUNT[$s_idx]}"

        if [ "$dec" = "BEHALTEN" ]; then
            RETENTION_REMOTE_KEPT=$((RETENTION_REMOTE_KEPT + 1))
        else
            RETENTION_REMOTE_DELETED=$((RETENTION_REMOTE_DELETED + 1))
            RETENTION_REMOTE_FREED_BYTES=$((RETENTION_REMOTE_FREED_BYTES + s_bytes))

            if [ "$is_dry_run" != "true" ] && [ "$allow_delete" = "true" ]; then
                echo "[RETENTION][REMOTE][$t_label] Lösche Satz $ts (Grund: $rsn, $s_fcount Dateien, $(format_bytes_human "$s_bytes"))" | tee -a "$log_target"
                delete_timestamps="${delete_timestamps}${ts} "
            fi
        fi
    done

    if [ "$delete_timestamps" != " " ]; then
        local r_i
        for ((r_i=0; r_i<${#RAW_FILES[@]}; r_i++)); do
            local del_f="${RAW_FILES[$r_i]}"
            if parse_backup_filename "$del_f" "$p_basis" && [[ "$delete_timestamps" == *" $PARSED_BACKUP_TS "* ]]; then
                files_to_delete_remote+=("$del_f")
            fi
        done
    fi

    # Löschungen per SFTP-Batch ausführen
    if [ "$is_dry_run" != "true" ] && [ "$allow_delete" = "true" ] && [ "${#files_to_delete_remote[@]}" -gt 0 ]; then
        local sftp_rm_batch
        sftp_rm_batch="$(mktemp 2>/dev/null || mktemp -t 'sftprm')" || return 1
        chmod 600 "$sftp_rm_batch" 2>/dev/null || true
        register_temp_file "$sftp_rm_batch"
        if [ -n "$r_dir" ]; then
            printf 'cd "%s"\n' "$r_dir" > "$sftp_rm_batch"
        else
            : > "$sftp_rm_batch"
        fi
        local rf
        for rf in "${files_to_delete_remote[@]}"; do
            printf 'rm "%s"\n' "$rf" >> "$sftp_rm_batch"
        done
        echo "exit" >> "$sftp_rm_batch"

        build_ssh_common_opts "$r_host" "$r_port" "$r_key" "$r_pass" "$r_ssh"
        local rm_out
        local rm_rc=0
        if [ -n "$r_pass" ]; then
            rm_out=$(run_with_ssh_password "$r_pass" sftp ${r_ssh:+-S "$r_ssh"} "${SSH_COMMON_OPTS[@]}" -b "$sftp_rm_batch" "$r_user@$r_host" 2>&1) || rm_rc=$?
        else
            rm_out=$(sftp ${r_ssh:+-S "$r_ssh"} "${SSH_COMMON_OPTS[@]}" -b "$sftp_rm_batch" "$r_user@$r_host" 2>&1) || rm_rc=$?
        fi
        rm -f "$sftp_rm_batch"

        if [ "$rm_rc" -ne 0 ]; then
            RETENTION_REMOTE_ERROR="SFTP-Löschfehler ($t_label-Ziel, Status: $rm_rc)"
            echo "Warnung: Fehler beim Remote-Löschen per SFTP ($t_label-Ziel, Status: $rm_rc): $rm_out" | tee -a "$log_target" >&2
            return 1
        else
            for rf in "${files_to_delete_remote[@]}"; do
                echo "  [REMOTE][$t_label] gelöscht: $rf" | tee -a "$log_target"
            done
        fi
    fi

    return 0
}

# Erstellt/aktualisiert Apache-Schutzregeln (.htaccess) für Verzeichnisse (Webroot-Sicherheit für Apache 2.4 & 2.2)
function ensure_webroot_protection() {
    local target_dir="$1"
    local mode="${2:-deny_all}" # 'deny_all' für Backup-/Log-Ordner, 'sensitive_only' für Skript-Wurzelordner
    [ -d "$target_dir" ] || mkdir -p "$target_dir"
    chmod 700 "$target_dir" 2>/dev/null || true

    local htaccess_path="${target_dir%/}/.htaccess"
    if [ ! -f "$htaccess_path" ]; then
        if [ "$mode" == "sensitive_only" ]; then
            cat > "$htaccess_path" <<'EOF'
# Schutz sensibler Dateien vor direktem Web-Aufruf (Apache 2.4 & 2.2)
<FilesMatch "^(\.env.*|\.update.*|\.gotenberg.*|\.git.*|.*\.log|.*\.sh|.*\.json|.*\.lock|.*\.key|.*\.pub|id_.*)$">
    <IfModule mod_authz_core.c>
        Require all denied
    </IfModule>
    <IfModule !mod_authz_core.c>
        Order allow,deny
        Deny from all
    </IfModule>
</FilesMatch>
EOF
        else
            cat > "$htaccess_path" <<'EOF'
# Vollständigen Zugriff auf Backups/Logs verweigern (Apache 2.4 & 2.2)
<IfModule mod_authz_core.c>
    Require all denied
</IfModule>
<IfModule !mod_authz_core.c>
    Order allow,deny
    Deny from all
</IfModule>
EOF
        fi
        chmod 644 "$htaccess_path" 2>/dev/null || true
    fi
}

# Zeigt den öffentlichen SSH-Key (.pub) samt Copy-Paste-Befehlen für Zielprovider an
function show_ssh_public_key() {
    local key_path="$1"
    local remote_host="${2:-}"
    local remote_port="${3:-22}"
    local remote_user="${4:-}"
    local pub_path="${key_path}.pub"

    if [ ! -f "$pub_path" ]; then
        echo "Hinweis: Öffentlicher Key '$pub_path' wurde nicht gefunden." >&2
        return 1
    fi

    local pub_key_content
    pub_key_content="$(tr -d '\r\n' < "$pub_path")"
    local escaped_pub_key="${pub_key_content//\'/\'\\\'\'}"
    local target_conn="<user>@<host>"
    local effective_port="${remote_port:-22}"

    if [ -n "$remote_host" ] && [ -n "$remote_user" ]; then
        target_conn="$remote_user@$remote_host"
    fi

    echo
    echo "=================================================="
    echo "Öffentlicher SSH-Key (Public Key) für Zielserver"
    echo "=================================================="
    echo "$pub_key_content"
    echo "=================================================="
    echo "Privater Key: $key_path"
    echo "Öffentl. Key: $pub_path"
    echo
    echo "Copy-Paste-Befehle zum Hinterlegen des Schlüssels:"
    echo "  1) Direkt auf dem Zielserver (in ~/.ssh/authorized_keys eintragen):"
    echo "     mkdir -p ~/.ssh && chmod 700 ~/.ssh && printf '%s\\n' '$escaped_pub_key' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
    echo
    echo "  2) Von diesem Server aus per ssh-copy-id:"
    echo "     ssh-copy-id -p $effective_port -i \"$pub_path\" \"$target_conn\""
    echo
    echo "  3) Per SFTP mit Passwort (wenn kein direkter SSH-Login / Web-UI-Key-Feld möglich ist):"
    echo "     Im Assistenten oder Hauptmenü Punkt 10 direkt auswählbar (trägt den Key in .ssh/authorized_keys ein)."
    echo
    return 0
}

# Führt einen SSH-/SFTP-/rsync-Befehl mit Passwort über OpenSSH SSH_ASKPASS aus (ohne sshpass, ohne Passwort in CLI-Argumenten)
function run_with_ssh_password() {
    local password="$1"
    shift

    local askpass_script
    askpass_script="$(mktemp 2>/dev/null || mktemp -t 'askpass')" || return 1
    chmod 700 "$askpass_script" 2>/dev/null || true
    cat > "$askpass_script" <<'EOF'
#!/bin/sh
printf '%s\n' "$BACKUP_SSH_ASKPASS_SECRET"
EOF

    local rc=0
    BACKUP_SSH_ASKPASS_SECRET="$password" \
    SSH_ASKPASS="$askpass_script" \
    SSH_ASKPASS_REQUIRE="force" \
    DISPLAY="${DISPLAY:-none:0}" \
    "$@" || rc=$?

    rm -f "$askpass_script"
    return "$rc"
}

# Testet eine SFTP-Verbindung nicht-destruktiv (Login + optionaler Wechsel ins Zielverzeichnis)
function test_sftp_connection() {
    local host="$1"
    local port="${2:-22}"
    local user="$3"
    local key="${4:-}"
    local password="${5:-}"
    local directory="${6:-}"
    local ssh_bin="${7:-}"

    if [ -z "$host" ] || [ -z "$user" ]; then
        echo "  [FEHLER] SFTP-Test nicht möglich: Host oder Benutzername fehlt." >&2
        return 1
    fi
    if ! command -v sftp >/dev/null 2>&1; then
        echo "  [FEHLER] 'sftp' ist auf diesem System nicht verfügbar." >&2
        return 1
    fi

    local auth_info="Passwort/Standard-SSH"
    if [ -n "$key" ] && [ -n "$password" ]; then
        auth_info="SSH-Key ($key) + Passwort-Fallback"
    elif [ -n "$key" ]; then
        auth_info="SSH-Key ($key)"
        if [ ! -f "$key" ]; then
            echo "  [FEHLER] SFTP SSH-Key '$key' wurde nicht gefunden." >&2
            return 1
        fi
    elif [ -n "$password" ]; then
        auth_info="Passwort (SSH_ASKPASS)"
    fi

    echo
    echo "======================================"
    echo "SFTP-Verbindungstest"
    echo "======================================"
    echo "Endpunkt:        $user@$host:$port"
    echo "Authentifizierung: $auth_info"
    echo "Zielverzeichnis: ${directory:-<Homeverzeichnis>}"

    local sftp_test_batch
    sftp_test_batch="$(mktemp 2>/dev/null || mktemp -t 'sftptest')" || return 1
    chmod 600 "$sftp_test_batch" 2>/dev/null || true
    if [ -n "$directory" ]; then
        printf 'pwd\ncd "%s"\nls\nexit\n' "$directory" > "$sftp_test_batch"
    else
        printf 'pwd\nls\nexit\n' > "$sftp_test_batch"
    fi

    build_ssh_common_opts "$host" "$port" "$key" "$password" "$ssh_bin"
    local ssh_opts=("${SSH_COMMON_OPTS[@]}")

    local sftp_out=""
    local sftp_rc=0
    if [ -n "$password" ]; then
        sftp_out=$(run_with_ssh_password "$password" sftp ${ssh_bin:+-S "$ssh_bin"} "${ssh_opts[@]}" -b "$sftp_test_batch" "$user@$host" 2>&1) || sftp_rc=$?
    else
        sftp_out=$(sftp ${ssh_bin:+-S "$ssh_bin"} "${ssh_opts[@]}" -b "$sftp_test_batch" "$user@$host" 2>&1) || sftp_rc=$?
    fi
    rm -f "$sftp_test_batch"

    if [ "$sftp_rc" -eq 0 ]; then
        if [ -n "$directory" ]; then
            echo "  [  OK  ] SFTP-Verbindung zu '$user@$host:$port' erfolgreich und Zielverzeichnis '$directory' erreichbar!"
        else
            echo "  [  OK  ] SFTP-Verbindung zu '$user@$host:$port' erfolgreich!"
        fi
        return 0
    else
        echo "  [FEHLER] SFTP-Verbindung zu '$user@$host:$port' fehlgeschlagen (Status: $sftp_rc)." >&2
        if [ -n "$sftp_out" ]; then
            echo "  Details: $(printf '%s\n' "$sftp_out" | tail -n 5 | tr '\n' ' ')" >&2
        fi
        if [ -n "$directory" ] && [[ "$sftp_out" == *"No such file"* || "$sftp_out" == *"Couldn't canonicalize"* ]]; then
            echo "  Hinweis: Das Zielverzeichnis '$directory' existiert auf dem Zielserver möglicherweise noch nicht." >&2
        fi
        return 1
    fi
}

# Testet eine rsync-Verbindung über SSH nicht-destruktiv (--list-only)
function test_rsync_connection() {
    local host="$1"
    local port="${2:-22}"
    local user="$3"
    local key="${4:-}"
    local password="${5:-}"
    local directory="${6:-}"

    if [ -z "$host" ] || [ -z "$user" ]; then
        echo "  [FEHLER] rsync-Test nicht möglich: Host oder Benutzername fehlt." >&2
        return 1
    fi
    if ! command -v rsync >/dev/null 2>&1; then
        echo "  [FEHLER] 'rsync' ist auf diesem System nicht verfügbar." >&2
        return 1
    fi

    local auth_info="Passwort/Standard-SSH"
    if [ -n "$key" ] && [ -n "$password" ]; then
        auth_info="SSH-Key ($key) + Passwort-Fallback"
    elif [ -n "$key" ]; then
        auth_info="SSH-Key ($key)"
        if [ ! -f "$key" ]; then
            echo "  [FEHLER] rsync SSH-Key '$key' wurde nicht gefunden." >&2
            return 1
        fi
    elif [ -n "$password" ]; then
        auth_info="Passwort (SSH_ASKPASS)"
    fi

    echo
    echo "======================================"
    echo "rsync-Verbindungstest"
    echo "======================================"
    echo "Endpunkt:        $user@$host:$port"
    echo "Authentifizierung: $auth_info"
    echo "Zielverzeichnis: ${directory:-<Homeverzeichnis>}"

    build_rsync_ssh_cmd "$host" "$port" "$key" "$password"
    local rsync_ssh_cmd="$RSYNC_SSH_CMD"

    local remote_target="$user@$host:${directory:+$directory/}"
    local rsync_out=""
    local rsync_rc=0
    if [ -n "$password" ]; then
        rsync_out=$(run_with_ssh_password "$password" rsync --list-only -e "$rsync_ssh_cmd" "$remote_target" 2>&1) || rsync_rc=$?
    else
        rsync_out=$(rsync --list-only -e "$rsync_ssh_cmd" "$remote_target" 2>&1) || rsync_rc=$?
    fi

    if [ "$rsync_rc" -eq 0 ]; then
        if [ -n "$directory" ]; then
            echo "  [  OK  ] rsync-Verbindung zu '$user@$host:$port' erfolgreich und Zielverzeichnis '$directory' erreichbar!"
        else
            echo "  [  OK  ] rsync-Verbindung zu '$user@$host:$port' erfolgreich!"
        fi
        return 0
    else
        echo "  [FEHLER] rsync-Verbindung zu '$user@$host:$port' fehlgeschlagen (Status: $rsync_rc)." >&2
        if [ -n "$rsync_out" ]; then
            echo "  Details: $(printf '%s\n' "$rsync_out" | tail -n 5 | tr '\n' ' ')" >&2
        fi
        if [ -n "$directory" ] && [[ "$rsync_out" == *"No such file"* || "$rsync_out" == *"link_stat"* ]]; then
            echo "  Hinweis: Das Zielverzeichnis '$directory' existiert auf dem Zielserver möglicherweise noch nicht." >&2
        fi
        return 1
    fi
}

# Testet alle konfigurierten Remote-Verbindungen (SFTP/rsync) für eine .env.<projekt>-Datei
function test_remote_connections_for_env() {
    local project_env_file="$1"
    local p_name
    p_name="$(project_name_from_env_file "$project_env_file")"

    reset_project_config_variables
    source "$project_env_file"

    echo
    echo "--------------------------------------------------"
    echo "Remote-Verbindungstest für Projekt '$p_name'"
    echo "--------------------------------------------------"

    if [ -z "${SFTP_HOST:-}" ] && [ -z "${RSYNC_HOST:-}" ]; then
        echo "  [INFO ] Für Projekt '$p_name' ist weder SFTP noch rsync konfiguriert."
        return 0
    fi

    local overall_rc=0
    if [ -n "${SFTP_HOST:-}" ]; then
        if ! test_sftp_connection "$SFTP_HOST" "${SFTP_PORT:-22}" "$SFTP_USER" "${SFTP_KEY:-}" "${SFTP_PASSWORD:-}" "${SFTP_DIRECTORY:-}" "${SFTP_PATH_TO_SSH_BINARY:-}"; then
            overall_rc=1
        fi
    fi

    if [ -n "${RSYNC_HOST:-}" ]; then
        if ! test_rsync_connection "$RSYNC_HOST" "${RSYNC_PORT:-22}" "$RSYNC_USER" "${RSYNC_KEY:-}" "${RSYNC_PASSWORD:-}" "${RSYNC_DIRECTORY:-}"; then
            overall_rc=1
        fi
    fi

    return "$overall_rc"
}

# Lädt den öffentlichen SSH-Key per SFTP (mit Passwortabfrage) nach .ssh/authorized_keys hoch,
# ohne bestehende Einträge in .ssh/authorized_keys zu überschreiben.
function upload_ssh_key_via_sftp() {
    local key_path="$1"
    local remote_host="${2:-}"
    local remote_port="${3:-22}"
    local remote_user="${4:-}"
    local ssh_bin="${5:-}"
    local pub_path="${key_path}.pub"

    if [ ! -f "$pub_path" ]; then
        echo "FEHLER: Öffentlicher SSH-Key '$pub_path' wurde nicht gefunden." >&2
        return 1
    fi
    if ! command -v sftp >/dev/null 2>&1; then
        echo "FEHLER: 'sftp' ist auf diesem System nicht verfügbar." >&2
        return 1
    fi

    if [ -z "$remote_host" ]; then
        read -rp "SFTP Ziel-Host (z. B. backup.example.com): " remote_host
    fi
    if [ -z "$remote_host" ]; then
        echo "Abbruch: Kein Ziel-Host angegeben." >&2
        return 1
    fi
    if [ -z "$remote_port" ]; then
        read -rp "SFTP Port [22]: " remote_port
        remote_port="${remote_port:-22}"
    fi
    if [ -z "$remote_user" ]; then
        read -rp "SFTP Benutzername: " remote_user
    fi
    if [ -z "$remote_user" ]; then
        echo "Abbruch: Kein Benutzername angegeben." >&2
        return 1
    fi

    local tmp_sftp_dir
    tmp_sftp_dir="$(mktemp -d 2>/dev/null || mktemp -d -t 'sftpkey')"
    chmod 700 "$tmp_sftp_dir" 2>/dev/null || true

    local local_auth_file="$tmp_sftp_dir/authorized_keys"
    local append_script="$tmp_sftp_dir/append_key.sh"
    local pub_key_b64
    pub_key_b64="$(awk '{print $2}' "$pub_path" | tr -d '\r\n')"

    cat > "$append_script" <<EOF
#!/bin/bash
AUTH_FILE="$local_auth_file"
PUB_FILE="$pub_path"
KEY_B64="$pub_key_b64"
touch "\$AUTH_FILE"
chmod 600 "\$AUTH_FILE" 2>/dev/null || true
if [ -n "\$KEY_B64" ] && grep -F -q "\$KEY_B64" "\$AUTH_FILE" 2>/dev/null; then
    echo "-> Hinweis: SSH-Key ist bereits in .ssh/authorized_keys vorhanden."
    exit 0
fi
if [ -s "\$AUTH_FILE" ]; then
    tail -c 1 "\$AUTH_FILE" | read -r _ || printf '\\n' >> "\$AUTH_FILE"
fi
cat "\$PUB_FILE" >> "\$AUTH_FILE"
EOF
    chmod 700 "$append_script"

    echo
    echo "Verbinde per SFTP mit '$remote_user@$remote_host' (Port $remote_port) ..."
    echo "Bitte jetzt das SFTP-Passwort eingeben (Eingabe bleibt unsichtbar):"

    # Sicherheitsnetz: Die bisherige authorized_keys wird vor dem Überschreiben auf dem Zielserver als
    # authorized_keys.vor_backup_key aufbewahrt. Schlägt der Download aus einem anderen Grund fehl als
    # "Datei existiert noch nicht", gehen vorhandene Schlüssel dadurch nicht verloren.
    ssh_hostkey_checking_mode "$remote_host" "$remote_port" "$ssh_bin"
    local sftp_cmd_status=0
    sftp -P "$remote_port" ${ssh_bin:+-S "$ssh_bin"} -o "PubkeyAuthentication=no" -o "ConnectTimeout=15" -o "StrictHostKeyChecking=$SSH_HOSTKEY_MODE" "$remote_user@$remote_host" <<EOF
mkdir .ssh
chmod 700 .ssh
get .ssh/authorized_keys "$local_auth_file"
!"$append_script"
rm .ssh/authorized_keys.vor_backup_key
rename .ssh/authorized_keys .ssh/authorized_keys.vor_backup_key
put "$local_auth_file" .ssh/authorized_keys
chmod 600 .ssh/authorized_keys
bye
EOF
    sftp_cmd_status=$?

    rm -rf "$tmp_sftp_dir"

    if [ "$sftp_cmd_status" -ne 0 ]; then
        echo "FEHLER: SFTP-Übertragung des SSH-Keys fehlgeschlagen (Exit-Code: $sftp_cmd_status)." >&2
        return 1
    fi

    echo "-> Öffentlicher SSH-Key erfolgreich per SFTP in '.ssh/authorized_keys' hinterlegt."
    echo "   (Die vorherige Datei liegt, falls vorhanden, als '.ssh/authorized_keys.vor_backup_key' auf dem Zielserver.)"

    if [ -f "$key_path" ]; then
        if sftp -P "$remote_port" ${ssh_bin:+-S "$ssh_bin"} -o "PubkeyAuthentication=yes" -o "IdentityFile=$key_path" -o "BatchMode=yes" -o "ConnectTimeout=15" -o "StrictHostKeyChecking=$SSH_HOSTKEY_MODE" "$remote_user@$remote_host" <<< "bye" >/dev/null 2>&1; then
            echo "  [✓ OK] Passwortloser SFTP-Login mit '$key_path' erfolgreich verifiziert!"
        else
            echo "  [⚠ WARNUNG] Key wurde hochgeladen, aber der sofortige Key-Test auf Port $remote_port schlug fehl (ggf. Port oder SSH-Zugriff beim Zielserver prüfen)." >&2
        fi
    fi

    return 0
}

# Erzeugt ein SSH-Key-Paar (ed25519, Fallback rsa-4096) ohne Passphrase und schützt das Verzeichnis
function generate_backup_ssh_key() {
    local target_key_path="$1"
    local remote_host="${2:-}"
    local remote_port="${3:-22}"
    local remote_user="${4:-}"

    if ! command -v ssh-keygen >/dev/null 2>&1; then
        echo "FEHLER: 'ssh-keygen' ist auf diesem System nicht verfügbar." >&2
        return 1
    fi

    local key_dir
    key_dir="$(dirname "$target_key_path")"
    if [[ "$key_dir" == "$basename" || "$key_dir" == "$basename/"* ]]; then
        ensure_webroot_protection "$key_dir" "deny_all"
    else
        [ -d "$key_dir" ] || mkdir -p "$key_dir"
        chmod 700 "$key_dir" 2>/dev/null || true
    fi

    if [ -f "$target_key_path" ]; then
        read -rp "SSH-Key '$target_key_path' existiert bereits. Überschreiben? (j/N): " overwrite_key
        if [[ ! "$overwrite_key" =~ ^[jJyY]$ ]]; then
            echo "-> Vorhandener SSH-Key wird beibehalten."
            show_ssh_public_key "$target_key_path" "$remote_host" "$remote_port" "$remote_user" || true
            return 0
        fi
        rm -f "$target_key_path" "${target_key_path}.pub"
    fi

    local key_comment
    key_comment="backup@$(hostname 2>/dev/null || echo 'server')"
    if ! ssh-keygen -q -t ed25519 -N "" -f "$target_key_path" -C "$key_comment" 2>/dev/null; then
        if ! ssh-keygen -q -t rsa -b 4096 -N "" -f "$target_key_path" -C "$key_comment"; then
            echo "FEHLER: SSH-Key konnte nicht erzeugt werden." >&2
            return 1
        fi
    fi

    chmod 600 "$target_key_path" 2>/dev/null || true
    [ -f "${target_key_path}.pub" ] && chmod 644 "${target_key_path}.pub" 2>/dev/null || true

    echo "-> Neuer SSH-Key erfolgreich erstellt: $target_key_path"
    show_ssh_public_key "$target_key_path" "$remote_host" "$remote_port" "$remote_user" || true
    read -rp "Öffentlichen SSH-Key jetzt direkt per SFTP (mit Passwort) hinterlegen? (j/N): " upload_sftp_choice
    if [[ "$upload_sftp_choice" =~ ^[jJyY]$ ]]; then
        upload_ssh_key_via_sftp "$target_key_path" "$remote_host" "$remote_port" "$remote_user" || true
    fi
    return 0
}

# Interaktive Auswahl oder Neuerstellung eines SSH-Keys bei der Einrichtung (setzt SELECTED_SSH_KEY_PATH)
SELECTED_SSH_KEY_PATH=""
function prompt_ssh_key_setup() {
    local protocol_label="$1"
    local suggested_key_path="$2"
    local remote_host="${3:-}"
    local remote_port="${4:-22}"
    local remote_user="${5:-}"

    local script_ssh_dir="$basename/.ssh"
    local script_default_key="$script_ssh_dir/id_ed25519_backup"
    local effective_key="${suggested_key_path:-$script_default_key}"

    SELECTED_SSH_KEY_PATH=""
    echo
    echo "--- SSH-Key für $protocol_label ---"
    if [ -f "$effective_key" ]; then
        echo "  1) Vorhandenen SSH-Key verwenden ($effective_key) [Empfohlen]"
        echo "  2) Neuen SSH-Key im Backup-Verzeichnis generieren ($script_default_key)"
        echo "  3) Anderen SSH-Key-Pfad angeben"
        echo "  4) Ohne SSH-Key (Passwort-Authentifizierung)"
        read -rp "Auswahl [1]: " key_menu_choice
        case "${key_menu_choice:-1}" in
            1)
                SELECTED_SSH_KEY_PATH="$effective_key"
                if [ -f "${effective_key}.pub" ]; then
                    read -rp "Öffentlichen SSH-Key anzeigen oder per SFTP hinterlegen? (a=anzeigen, s=per SFTP hinterlegen, N=nein): " show_pub_choice
                    case "$show_pub_choice" in
                        [aA])
                            show_ssh_public_key "$effective_key" "$remote_host" "$remote_port" "$remote_user" || true
                            read -rp "Öffentlichen SSH-Key jetzt direkt per SFTP (mit Passwort) hinterlegen? (j/N): " upload_sftp_choice
                            if [[ "$upload_sftp_choice" =~ ^[jJyY]$ ]]; then
                                upload_ssh_key_via_sftp "$effective_key" "$remote_host" "$remote_port" "$remote_user" || true
                            fi
                            ;;
                        [sS])
                            upload_ssh_key_via_sftp "$effective_key" "$remote_host" "$remote_port" "$remote_user" || true
                            ;;
                    esac
                fi
                ;;
            2)
                if generate_backup_ssh_key "$script_default_key" "$remote_host" "$remote_port" "$remote_user"; then
                    SELECTED_SSH_KEY_PATH="$script_default_key"
                fi
                ;;
            3)
                read -rp "Pfad zum privaten SSH-Key [$effective_key]: " custom_key_path
                SELECTED_SSH_KEY_PATH="${custom_key_path:-$effective_key}"
                [ "$SELECTED_SSH_KEY_PATH" = "-" ] && SELECTED_SSH_KEY_PATH=""
                ;;
            4)
                SELECTED_SSH_KEY_PATH=""
                ;;
            *)
                SELECTED_SSH_KEY_PATH="$effective_key"
                ;;
        esac
    else
        echo "  1) Neuen SSH-Key im Backup-Verzeichnis generieren ($script_default_key) [Empfohlen]"
        echo "  2) Vorhandenen SSH-Key-Pfad angeben"
        echo "  3) Ohne SSH-Key (Passwort-Authentifizierung)"
        read -rp "Auswahl [1]: " key_menu_choice
        case "${key_menu_choice:-1}" in
            1)
                if generate_backup_ssh_key "$script_default_key" "$remote_host" "$remote_port" "$remote_user"; then
                    SELECTED_SSH_KEY_PATH="$script_default_key"
                fi
                ;;
            2)
                read -rp "Pfad zum privaten SSH-Key [$script_default_key]: " custom_key_path
                SELECTED_SSH_KEY_PATH="${custom_key_path:-$script_default_key}"
                [ "$SELECTED_SSH_KEY_PATH" = "-" ] && SELECTED_SSH_KEY_PATH=""
                ;;
            3)
                SELECTED_SSH_KEY_PATH=""
                ;;
            *)
                if generate_backup_ssh_key "$script_default_key" "$remote_host" "$remote_port" "$remote_user"; then
                    SELECTED_SSH_KEY_PATH="$script_default_key"
                fi
                ;;
        esac
    fi
}

# Sendet Pings an Healthchecks.io (Laufbeginn: /start, Laufende: /<exitcode>, Test: ohne Suffix)
# Timeout 10s. Netzwerkfehler beeinträchtigen das Backup nicht.
function send_healthcheck_ping() {
    local hc_url="$1"
    local endpoint_suffix="${2:-}"
    local log_target="${3:-/dev/null}"

    [ -z "$hc_url" ] && return 0
    local ping_url="${hc_url%/}"
    [ -n "$endpoint_suffix" ] && ping_url="${ping_url}/${endpoint_suffix#/}"

    if command -v curl >/dev/null 2>&1; then
        curl -fsS -m 10 --retry 1 "$ping_url" >/dev/null 2>&1 || true
    elif command -v wget >/dev/null 2>&1; then
        wget -q -O /dev/null --timeout=10 --tries=1 --no-check-certificate "$ping_url" >/dev/null 2>&1 || true
    fi
}

# Formatiert und gibt eine Prüfzeile für Pre-Checks / Statusanzeigen aus
# Ausgabe auf dem Terminal farbig (grün / gelb / rot / cyan), in Log-Dateien sauber als Text
function log_check_item() {
    local status="$1"    # "OK", "WARN", "ALERT", "INFO"
    local message="$2"
    local log_file="${3:-}"
    local details="${4:-}"

    local symbol=""
    local color=""
    case "$status" in
        OK)
            symbol="[✓ OK]"
            color="${CLR_GREEN}"
            ;;
        WARN)
            symbol="[⚠ WARNUNG]"
            color="${CLR_YELLOW}"
            ;;
        ALERT|ERROR)
            symbol="[✖ ACHTUNG]"
            color="${CLR_RED}"
            ;;
        INFO)
            symbol="[ℹ INFO]"
            color="${CLR_CYAN}"
            ;;
        *)
            symbol="[•]"
            color="${CLR_GRAY}"
            ;;
    esac

    # Terminal-Ausgabe mit Farbe
    printf "  %b%-12s%b %s\n" "${color}${CLR_BOLD}" "$symbol" "${CLR_RESET}" "$message"
    if [ -n "$details" ]; then
        printf "               %b%s%b\n" "${CLR_GRAY}" "$details" "${CLR_RESET}"
    fi

    # Saubere Log-Ausgabe ohne ANSI-Steuerzeichen
    if [ -n "$log_file" ] && [ -f "$log_file" ]; then
        printf "  %-12s %s\n" "$symbol" "$message" >> "$log_file"
        if [ -n "$details" ]; then
            printf "               %s\n" "$details" >> "$log_file"
        fi
    fi
}

# Prüft den freien Festplattenspeicher und warnt bei Knappheit (< 500 MB)
function check_disk_space() {
    local target_dir="$1"
    local log_target="${2:-/dev/null}"
    if command -v df >/dev/null 2>&1; then
        local available_kb
        available_kb=$(df -Pk "$target_dir" 2>/dev/null | awk 'NR==2 {print $4}')
        if [ -n "$available_kb" ] && [ "$available_kb" -eq "$available_kb" ] 2>/dev/null; then
            if [ "$available_kb" -lt 512000 ]; then
                local avail_mb=$((available_kb / 1024))
                log_check_item "ALERT" "Geringer freier Speicherplatz auf Ziellaufwerk ($avail_mb MB verbleibend)!" "$log_target"
            fi
        fi
    fi
}

# Basisverzeichnisse für Webroot-Betrieb absichern
ensure_webroot_protection "$basename" "sensitive_only"
ensure_webroot_protection "$basename/log" "deny_all"

if [ -n "$cli_scope" ]; then
    normalized_cli_scope="$(normalize_scope "$cli_scope")"
    if [ -z "$normalized_cli_scope" ]; then
        echo "Ungültiger --scope Wert '$cli_scope'. Erlaubt: alles, db, dateien" >&2
        exit 1
    fi
    cli_scope="$normalized_cli_scope"
fi

if [ "$cli_project" == "all" ]; then
    cli_project="alle"
fi

################################
################################
################################
## Hilfsfunktionen für Pfad-Auflösung, WordPress-Erkennung & wp-config-Parsing

# Löst relative Pfade (relativ zu $basename) oder absolute Pfade inklusive ~ auf
function resolve_dir_path() {
    local input_path="$1"
    local base_ref="${2:-$basename}"
    [ -z "$input_path" ] && echo "" && return 1

    if [[ "$input_path" == ~* ]]; then
        input_path="${input_path/#\~/$HOME}"
    fi

    if [[ "$input_path" = /* ]]; then
        if [ -d "$input_path" ]; then
            (cd "$input_path" 2>/dev/null && pwd)
        else
            echo "$input_path"
        fi
    else
        if [ -d "$base_ref/$input_path" ]; then
            (cd "$base_ref/$input_path" 2>/dev/null && pwd)
        else
            echo "$base_ref/$input_path"
        fi
    fi
}

# Regex-Fallback zum Auslesen von Konstanten aus wp-config.php via sed (POSIX-kompatibel)
function extract_wp_constant_sed() {
    local file="$1"
    local const_name="$2"
    local val
    # Format mit einfachen Anführungszeichen: define('NAME', 'wert');
    val=$(tr -d '\r' < "$file" 2>/dev/null | sed -n "s/^[[:space:]]*define[[:space:]]*([[:space:]]*['\"]${const_name}['\"][[:space:]]*,[[:space:]]*'\([^']*\)'.*/\1/p" | head -n 1)
    if [ -z "$val" ]; then
        # Format mit doppelten Anführungszeichen: define('NAME', "wert");
        val=$(tr -d '\r' < "$file" 2>/dev/null | sed -n "s/^[[:space:]]*define[[:space:]]*([[:space:]]*['\"]${const_name}['\"][[:space:]]*,[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1)
    fi
    if [ -z "$val" ]; then
        # Format ohne Anführungszeichen (z.B. booleans/zahlen): define('NAME', true);
        val=$(tr -d '\r' < "$file" 2>/dev/null | sed -n "s/^[[:space:]]*define[[:space:]]*([[:space:]]*['\"]${const_name}['\"][[:space:]]*,[[:space:]]*\([a-zA-Z0-9_]*\)[[:space:]]*);.*/\1/p" | head -n 1)
    fi
    echo "$val"
}

# Prüft, ob ein PHP-Binary ein echtes Kommandozeilen-PHP (CLI) ist.
# Auf manchen Hostern (z. B. Strato) ist "php" die CGI-/FastCGI-Variante: Sie kennt "php -r" nicht und gibt
# stattdessen eine Fehlermeldung oder HTTP-Kopfzeilen aus. Deshalb wird die Ausgabe exakt geprüft.
function php_binary_is_cli() {
    local bin="$1"
    [ -n "$bin" ] || return 1
    local probe=""
    probe="$("$bin" -r 'echo "CLI_OK";' 2>/dev/null)" || return 1
    [ "$probe" = "CLI_OK" ]
}

# Sucht ein nutzbares PHP-CLI. Rückgabe via globale Variable PHP_CLI_BIN (leer = keines gefunden).
# Reihenfolge: BACKUP_PHP_BIN (Umgebungsvariable; "none" schaltet PHP ab), php, php-cli, danach übliche
# Sonderpfade der Hoster (bei mehreren Versionen die höchste).
PHP_CLI_BIN=""
PHP_CLI_SEARCHED="false"
function find_php_cli() {
    if [ "$PHP_CLI_SEARCHED" = "true" ]; then
        [ -n "$PHP_CLI_BIN" ]
        return $?
    fi
    PHP_CLI_SEARCHED="true"
    PHP_CLI_BIN=""

    if [ "${BACKUP_PHP_BIN:-}" = "none" ]; then
        return 1
    fi
    if [ -n "${BACKUP_PHP_BIN:-}" ]; then
        if php_binary_is_cli "$BACKUP_PHP_BIN"; then
            PHP_CLI_BIN="$BACKUP_PHP_BIN"
            return 0
        fi
        echo "Warnung: BACKUP_PHP_BIN='$BACKUP_PHP_BIN' ist kein nutzbares PHP-CLI - es wird automatisch gesucht." >&2
    fi

    local cand
    for cand in php php-cli; do
        if command -v "$cand" >/dev/null 2>&1 && php_binary_is_cli "$(command -v "$cand")"; then
            PHP_CLI_BIN="$(command -v "$cand")"
            return 0
        fi
    done

    # Versionierte Sonderpfade: höchste Versionsnummer zuerst (Strato: /opt/RZphp83/bin/php-cli usw.)
    local best_bin=""
    local best_num=-1
    for cand in /opt/RZphp*/bin/php-cli /opt/plesk/php/*/bin/php /opt/alt/php*/usr/bin/php /opt/cpanel/ea-php*/root/usr/bin/php /usr/bin/php[0-9]* /usr/local/bin/php[0-9]* /usr/local/php*/bin/php; do
        [ -x "$cand" ] || continue
        local digits="${cand//[^0-9]/}"
        [ -n "$digits" ] || digits="0"
        # "5" -> 50, "56" -> 56, "83" -> 83, "8.3" -> 83, "8.3.1" (zu lang) -> auf zwei Stellen kürzen
        digits="${digits:0:2}"
        [ "${#digits}" -eq 1 ] && digits="${digits}0"
        local num=$((10#$digits))
        if [ "$num" -gt "$best_num" ] && php_binary_is_cli "$cand"; then
            best_num="$num"
            best_bin="$cand"
        fi
    done
    if [ -n "$best_bin" ]; then
        PHP_CLI_BIN="$best_bin"
        return 0
    fi

    for cand in /usr/bin/php-cli /usr/local/bin/php-cli /usr/bin/php /usr/local/bin/php /opt/homebrew/bin/php /Applications/MAMP/bin/php/php*/bin/php; do
        if [ -x "$cand" ] && php_binary_is_cli "$cand"; then
            PHP_CLI_BIN="$cand"
            return 0
        fi
    done
    return 1
}

# Führt PHP-Code mit dem gefundenen PHP-CLI aus (Ersatz für den direkten Aufruf von "php").
# Rückgabewert 127, wenn kein nutzbares PHP-CLI vorhanden ist.
function php_cli() {
    find_php_cli || return 127
    "$PHP_CLI_BIN" "$@"
}

# Liest die WordPress-Konstanten per sed aus (Ersatzweg ohne PHP). Füllt nur Werte, die noch leer bzw. Standard sind.
function parse_wp_config_file_sed() {
    local wp_config_file="$1"
    local val=""

    [ -n "$WP_PARSED_DB_NAME" ] || WP_PARSED_DB_NAME="$(extract_wp_constant_sed "$wp_config_file" DB_NAME)"
    [ -n "$WP_PARSED_DB_USER" ] || WP_PARSED_DB_USER="$(extract_wp_constant_sed "$wp_config_file" DB_USER)"
    [ -n "$WP_PARSED_DB_PASSWORD" ] || WP_PARSED_DB_PASSWORD="$(extract_wp_constant_sed "$wp_config_file" DB_PASSWORD)"
    val="$(extract_wp_constant_sed "$wp_config_file" DB_HOST)"
    [ -n "$val" ] && WP_PARSED_DB_HOST="$val"
    WP_PARSED_DB_HOST="${WP_PARSED_DB_HOST:-localhost}"
    [ -n "$WP_PARSED_SITEURL" ] || WP_PARSED_SITEURL="$(extract_wp_constant_sed "$wp_config_file" WP_SITEURL)"
    [ -n "$WP_PARSED_HOME" ] || WP_PARSED_HOME="$(extract_wp_constant_sed "$wp_config_file" WP_HOME)"

    local parsed_prefix
    parsed_prefix=$(tr -d '\r' < "$wp_config_file" 2>/dev/null | sed -n 's/^[[:space:]]*\$table_prefix[[:space:]]*=[[:space:]]*'\''\([^'\'']*\)'\''[[:space:]]*;.*/\1/p' | head -n 1)
    if [ -z "$parsed_prefix" ]; then
        parsed_prefix=$(tr -d '\r' < "$wp_config_file" 2>/dev/null | sed -n 's/^[[:space:]]*\$table_prefix[[:space:]]*=[[:space:]]*"\([^"]*\)"[[:space:]]*;.*/\1/p' | head -n 1)
    fi
    [ -n "$parsed_prefix" ] && WP_PARSED_PREFIX="$parsed_prefix"
    WP_PARSED_PREFIX="${WP_PARSED_PREFIX:-wp_}"

    val="$(extract_wp_constant_sed "$wp_config_file" WP_DEBUG)"
    [ -n "$val" ] && WP_PARSED_DEBUG="$val"
    val="$(extract_wp_constant_sed "$wp_config_file" WP_DEBUG_LOG)"
    [ -n "$val" ] && WP_PARSED_DEBUG_LOG="$val"
    val="$(extract_wp_constant_sed "$wp_config_file" WP_DEBUG_DISPLAY)"
    [ -n "$val" ] && WP_PARSED_DEBUG_DISPLAY="$val"
    val="$(extract_wp_constant_sed "$wp_config_file" SCRIPT_DEBUG)"
    [ -n "$val" ] && WP_PARSED_SCRIPT_DEBUG="$val"
    return 0
}

# Gibt einen Hinweis aus, wenn aus einer wp-config.php keine Datenbank-Zugangsdaten gelesen werden konnten
function print_wp_config_parse_hint() {
    local wp_config_file="$1"
    [ -z "$WP_PARSED_DB_NAME" ] || return 0
    echo "Hinweis: Aus '$wp_config_file' konnten keine Datenbank-Zugangsdaten gelesen werden (Auswertung: ${WP_PARSED_METHOD:-keine})."
    if grep -Eq "define[[:space:]]*\([[:space:]]*['\"]DB_NAME['\"][[:space:]]*,[[:space:]]*(getenv|env|\\\$_ENV|\\\$_SERVER)" "$wp_config_file" 2>/dev/null; then
        echo "         Die Werte werden dort zur Laufzeit gesetzt (getenv/\$_ENV/\$_SERVER) und stehen nicht in der Datei."
    elif ! grep -q "DB_NAME" "$wp_config_file" 2>/dev/null; then
        echo "         Die Datei enthält kein DB_NAME - vermutlich bindet sie eine andere Konfigurationsdatei ein (require/include)."
    else
        echo "         DB_NAME ist dort nicht als einfacher Text hinterlegt (z. B. zusammengesetzter Ausdruck)."
    fi
    echo "         Bitte die Zugangsdaten von Hand eingeben."
}

# Liest Datenbank-, Website- und Debug-Parameter aus einer wp-config.php aus
function parse_wp_config_file() {
    local wp_config_file="$1"
    [ -f "$wp_config_file" ] || return 1
    if [ ! -r "$wp_config_file" ]; then
        echo "Warnung: '$wp_config_file' ist nicht lesbar (fehlende Dateirechte)." >&2
        return 1
    fi

    WP_PARSED_DB_NAME=""
    WP_PARSED_DB_USER=""
    WP_PARSED_DB_PASSWORD=""
    WP_PARSED_DB_HOST="localhost"
    WP_PARSED_SITEURL=""
    WP_PARSED_HOME=""
    WP_PARSED_PREFIX="wp_"
    WP_PARSED_DEBUG="false"
    WP_PARSED_DEBUG_LOG="false"
    WP_PARSED_DEBUG_DISPLAY="false"
    WP_PARSED_SCRIPT_DEBUG="false"
    WP_PARSED_METHOD=""

    # Bevorzugt: PHP Token-Parsing (für 100% PHP-Syntax- und String-Kompatibilität).
    # Voraussetzung ist ein echtes PHP-CLI (nicht die CGI-Variante, siehe find_php_cli).
    if find_php_cli; then
        local parsed_output
        parsed_output=$(php_cli -r '
        if (!function_exists("token_get_all")) exit(2);
        $file = $argv[1];
        $content = @file_get_contents($file);
        if ($content === false) exit(1);
        $tokens = @token_get_all($content);
        $count = count($tokens);
        $data = [
            "DB_NAME" => "",
            "DB_USER" => "",
            "DB_PASSWORD" => "",
            "DB_HOST" => "localhost",
            "WP_SITEURL" => "",
            "WP_HOME" => "",
            "table_prefix" => "wp_",
            "WP_DEBUG" => "false",
            "WP_DEBUG_LOG" => "false",
            "WP_DEBUG_DISPLAY" => "false",
            "SCRIPT_DEBUG" => "false"
        ];
        $vars = [];
        $unescape = function($raw) {
            $quote = $raw[0];
            $inner = substr($raw, 1, -1);
            if ($quote === "\x27") {
                return str_replace(["\\\\", "\\\x27"], ["\\", "\x27"], $inner);
            }
            return stripcslashes($inner);
        };
        $next_non_ws = function($idx) use ($tokens, $count) {
            while ($idx < $count) {
                $t = $tokens[$idx];
                if (is_array($t) && ($t[0] === T_WHITESPACE || $t[0] === T_COMMENT || $t[0] === T_DOC_COMMENT)) {
                    $idx++;
                    continue;
                }
                return $idx;
            }
            return $count;
        };
        for ($i = 0; $i < $count; $i++) {
            if (is_array($tokens[$i])) {
                if ($tokens[$i][0] === T_STRING && strtolower($tokens[$i][1]) === "define") {
                    $name = null;
                    $val = null;
                    $j = $next_non_ws($i + 1);
                    if ($j < $count && $tokens[$j] === "(") {
                        $j = $next_non_ws($j + 1);
                        if ($j < $count && is_array($tokens[$j]) && $tokens[$j][0] === T_CONSTANT_ENCAPSED_STRING) {
                            $name = $unescape($tokens[$j][1]);
                            $j = $next_non_ws($j + 1);
                            if ($j < $count && $tokens[$j] === ",") {
                                $j = $next_non_ws($j + 1);
                                if ($j < $count && is_array($tokens[$j])) {
                                    $tok_type = $tokens[$j][0];
                                    $raw = $tokens[$j][1];
                                    if ($tok_type === T_CONSTANT_ENCAPSED_STRING) {
                                        $val = $unescape($raw);
                                    } elseif ($tok_type === T_VARIABLE && array_key_exists($raw, $vars)) {
                                        $val = $vars[$raw];
                                    } elseif ($tok_type === T_STRING) {
                                        $after = $next_non_ws($j + 1);
                                        if ($after < $count && $tokens[$after] === "(") {
                                            // Funktionsaufruf (z. B. getenv("DB_NAME")): nur bei getenv prüfen, sonst leer lassen
                                            if (strtolower($raw) === "getenv") {
                                                $arg_idx = $next_non_ws($after + 1);
                                                if ($arg_idx < $count && is_array($tokens[$arg_idx]) && $tokens[$arg_idx][0] === T_CONSTANT_ENCAPSED_STRING) {
                                                    $env_val = getenv($unescape($tokens[$arg_idx][1]));
                                                    if ($env_val !== false) $val = $env_val;
                                                }
                                            }
                                        } else {
                                            $lower = strtolower($raw);
                                            if ($lower === "true") $val = "true";
                                            elseif ($lower === "false") $val = "false";
                                            elseif ($lower === "null") $val = "null";
                                            else $val = $raw;
                                        }
                                    } elseif ($tok_type === T_LNUMBER || $tok_type === T_DNUMBER) {
                                        $val = $raw;
                                    }
                                }
                            }
                        }
                    }
                    if ($name !== null && $val !== null && array_key_exists($name, $data)) {
                        $data[$name] = $val;
                    }
                } elseif ($tokens[$i][0] === T_VARIABLE) {
                    $var_name = $tokens[$i][1];
                    $j = $next_non_ws($i + 1);
                    if ($j < $count && $tokens[$j] === "=") {
                        $j = $next_non_ws($j + 1);
                        if ($j < $count && is_array($tokens[$j]) && $tokens[$j][0] === T_CONSTANT_ENCAPSED_STRING) {
                            $var_val = $unescape($tokens[$j][1]);
                            $vars[$var_name] = $var_val;
                            if ($var_name === "\$table_prefix") {
                                $data["table_prefix"] = $var_val;
                            }
                        }
                    }
                }
            }
        }
        // Kennung in der ersten Zeile: Nur damit gilt die Ausgabe als gültig (und nicht z. B. eine
        // Fehlermeldung oder HTTP-Kopfzeilen eines ungeeigneten PHP-Binarys)
        echo "WPCFG_OK\n";
        foreach ($data as $k => $v) {
            echo $k . "\t" . rawurlencode((string)$v) . "\n";
        }
        ' "$wp_config_file" 2>/dev/null)

        local parsed_first_line=""
        IFS= read -r parsed_first_line <<< "$parsed_output" || true
        if [ "$parsed_first_line" = "WPCFG_OK" ]; then
            WP_PARSED_METHOD="php"
            while IFS=$'\t' read -r k enc_v; do
                [ "$k" = "WPCFG_OK" ] && continue
                local v=""
                if [ -n "$enc_v" ]; then
                    printf -v v '%b' "${enc_v//%/\\x}"
                fi
                case "$k" in
                    DB_NAME) WP_PARSED_DB_NAME="$v" ;;
                    DB_USER) WP_PARSED_DB_USER="$v" ;;
                    DB_PASSWORD) WP_PARSED_DB_PASSWORD="$v" ;;
                    DB_HOST) WP_PARSED_DB_HOST="${v:-localhost}" ;;
                    WP_SITEURL) WP_PARSED_SITEURL="$v" ;;
                    WP_HOME) WP_PARSED_HOME="$v" ;;
                    table_prefix) WP_PARSED_PREFIX="${v:-wp_}" ;;
                    WP_DEBUG) WP_PARSED_DEBUG="$v" ;;
                    WP_DEBUG_LOG) WP_PARSED_DEBUG_LOG="$v" ;;
                    WP_DEBUG_DISPLAY) WP_PARSED_DEBUG_DISPLAY="$v" ;;
                    SCRIPT_DEBUG) WP_PARSED_SCRIPT_DEBUG="$v" ;;
                esac
            done <<< "$parsed_output"
            # Hat PHP den Datenbanknamen nicht gefunden, zusätzlich den sed-Weg versuchen
            if [ -z "$WP_PARSED_DB_NAME" ]; then
                parse_wp_config_file_sed "$wp_config_file"
                [ -n "$WP_PARSED_DB_NAME" ] && WP_PARSED_METHOD="php+sed"
            fi
            return 0
        fi
    fi

    # Ersatzweg: sed / regex (kein nutzbares PHP-CLI oder keine gültige Antwort)
    WP_PARSED_METHOD="sed"
    parse_wp_config_file_sed "$wp_config_file"
    return 0
}

# Sucht portabel (ohne /dev/fd und ohne GNU/BSD-find-Erweiterungen wie -maxdepth/-print0)
# nach wp-config.php Dateien bis zur angegebenen Tiefe (Standard: 3 Unterordner-Ebenen).
function scan_wp_configs_portable() {
    local root_dir="$1"
    local max_depth="${2:-3}"
    local cur_depth="${3:-0}"
    [ "$root_dir" != "/" ] && root_dir="${root_dir%/}"
    [ -d "$root_dir" ] || return 0

    if [ -f "$root_dir/wp-config.php" ]; then
        printf '%s\n' "$root_dir/wp-config.php"
    fi

    if [ "$cur_depth" -ge "$max_depth" ]; then
        return 0
    fi

    local entry name
    for entry in "$root_dir"/*; do
        [ -d "$entry" ] || continue
        name="${entry##*/}"
        case "$name" in
            node_modules|vendor|log|backup*|wp-content) continue ;;
        esac
        scan_wp_configs_portable "$entry" "$max_depth" $((cur_depth + 1))
    done
}

# Sucht in einem Ordner, dessen Unterordnern (bis 3. Ebene, inkl. Symlinks) oder übergeordnetem Ordner nach wp-config.php
function find_wp_config_in_path() {
    local base_dir="$1"
    [ -d "$base_dir" ] || return 1

    local candidates=(
        "$base_dir/wp-config.php"
        "$base_dir/html/wp-config.php"
        "$base_dir/public_html/wp-config.php"
        "$base_dir/htdocs/wp-config.php"
        "$base_dir/httpdocs/wp-config.php"
        "$base_dir/web/wp-config.php"
        "$base_dir/www/wp-config.php"
        "$base_dir/wordpress/wp-config.php"
        "$base_dir/wp/wp-config.php"
    )

    for cand in "${candidates[@]}"; do
        if [ -f "$cand" ]; then
            echo "$cand"
            return 0
        fi
    done

    # Auch in weiteren Unterordnern bis zur dritten Ebene suchen (inkl. Symlinks, kürzesten Pfad bevorzugen)
    local found_nested=""
    found_nested=$(scan_wp_configs_portable "$base_dir" 3 | awk -F'/' '{print NF "\t" $0}' | sort -n | head -n 1 | cut -f2-)
    if [ -n "$found_nested" ] && [ -f "$found_nested" ]; then
        echo "$found_nested"
        return 0
    fi

    if [ -f "$(dirname "$base_dir")/wp-config.php" ]; then
        echo "$(dirname "$base_dir")/wp-config.php"
        return 0
    fi
    return 1
}

# Erstellt einen sauberen Namensvorschlag für das Projekt anhand URL / Blogname / Ordnername
function suggest_project_name_from_wp() {
    local wp_dir="$1"
    local site_url="${2:-$WP_PARSED_HOME}"
    site_url="${site_url:-$WP_PARSED_SITEURL}"
    local db_name="${3:-$WP_PARSED_DB_NAME}"
    local db_user="${4:-$WP_PARSED_DB_USER}"
    local db_pass="${5:-$WP_PARSED_DB_PASSWORD}"
    local db_host="${6:-$WP_PARSED_DB_HOST}"
    local prefix="${7:-$WP_PARSED_PREFIX}"

    local raw_name=""

    # Optional: MySQL-Schnellabfrage für SiteURL / Blogname, falls Client installiert und erreichbar
    if [ -z "$site_url" ] && [ -n "$db_name" ] && [ -n "$db_user" ] && command -v mysql >/dev/null 2>&1; then
        parse_db_host "$db_host"
        local query_res
        query_res=$(MYSQL_PWD="$db_pass" mysql "${DB_CONN_ARGS[@]}" -u"$db_user" "$db_name" --connect-timeout=2 -s -N -e "SELECT option_value FROM ${prefix}options WHERE option_name IN ('blogname', 'siteurl') ORDER BY option_name DESC LIMIT 2;" 2>/dev/null)
        if [ -n "$query_res" ]; then
            raw_name=$(echo "$query_res" | head -n 1)
        fi
    fi

    if [ -z "$raw_name" ] && [ -n "$site_url" ]; then
        raw_name="$site_url"
    fi

    if [ -z "$raw_name" ]; then
        raw_name="$(basename "$wp_dir")"
    fi

    # Bereinigung: Schema, www, Pfade und Sonderzeichen entfernen
    raw_name="${raw_name#http://}"
    raw_name="${raw_name#https://}"
    raw_name="${raw_name#www.}"
    raw_name="${raw_name%%/*}"
    raw_name="${raw_name%%:*}"

    local clean_name
    clean_name=$(echo "$raw_name" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9_.-]/_/g' -e 's/^[._-]*//' -e 's/[._-]*$//')
    echo "${clean_name:-wordpress}"
}

# Schreibt eine vollständige .env.<projektname> Konfigurationsdatei mit Umask 077 und chmod 600
function write_project_env_file() {
    local target_file="$1"
    local proj_name="$2"
    local basis_name="$3"
    local def_scope="$4"
    local src_dir="$5"
    local ignore_literal="$6"
    local del_transmitted="$7"
    local s_host="$8"
    local s_port="$9"
    local s_user="${10}"
    local s_key="${11}"
    local s_pass="${12}"
    local s_dir="${13}"
    local s_ssh_bin="${14}"
    local r_host="${15}"
    local r_port="${16}"
    local r_user="${17}"
    local r_dir="${18}"
    local r_key="${19}"
    local r_pass="${20}"
    local healthcheck_url="${21:-}"
    local ret_mode="${22:-staffel}"
    local k_daily="${23:-30}"
    local k_weekly="${24:-90}"
    local k_monthly="${25:-365}"
    local k_min="${26:-3}"
    local ret_remote="${27:-yes}"
    shift 27 2>/dev/null || shift $#
    local dbs=("$@")

    local count=${#dbs[@]}
    if [ $((count % 4)) -ne 0 ]; then
        echo "FEHLER: Datenbank-Argumente für '$proj_name' müssen in Vierergruppen (Host, Name, User, Passwort) übergeben werden." >&2
        return 1
    fi
    if ! [[ "$ret_mode" =~ ^(staffel|tage|aus)$ ]]; then
        echo "FEHLER: Ungültiger Aufbewahrungsmodus '$ret_mode' für '$proj_name' (erlaubt: staffel, tage, aus)." >&2
        return 1
    fi
    for retention_value in "$k_daily" "$k_weekly" "$k_monthly" "$k_min"; do
        if ! [[ "$retention_value" =~ ^[0-9]+$ ]]; then
            echo "FEHLER: Aufbewahrungswerte für '$proj_name' müssen nichtnegative Ganzzahlen sein." >&2
            return 1
        fi
    done

    local quoted_proj_name="$(quote_shell_value "$proj_name")"
    local quoted_basis_name="$(quote_shell_value "$basis_name")"
    local quoted_def_scope="$(quote_shell_value "$def_scope")"
    local quoted_src_dir="$(quote_shell_value "$src_dir")"
    local quoted_s_host="$(quote_shell_value "$s_host")"
    local quoted_s_port="$(quote_shell_value "${s_port:-22}")"
    local quoted_s_user="$(quote_shell_value "$s_user")"
    local quoted_s_key="$(quote_shell_value "$s_key")"
    local quoted_s_pass="$(quote_shell_value "$s_pass")"
    local quoted_s_dir="$(quote_shell_value "$s_dir")"
    local quoted_s_ssh_bin="$(quote_shell_value "${s_ssh_bin:-/usr/bin/ssh}")"
    local quoted_r_host="$(quote_shell_value "$r_host")"
    local quoted_r_port="$(quote_shell_value "${r_port:-22}")"
    local quoted_r_user="$(quote_shell_value "$r_user")"
    local quoted_r_dir="$(quote_shell_value "$r_dir")"
    local quoted_r_key="$(quote_shell_value "$r_key")"
    local quoted_r_pass="$(quote_shell_value "$r_pass")"
    local quoted_ret_mode="$(quote_shell_value "$ret_mode")"
    local quoted_ret_remote="$(quote_shell_value "$ret_remote")"
    local quoted_del_transmitted="$(quote_shell_value "$del_transmitted")"
    local quoted_healthcheck_url="$(quote_shell_value "$healthcheck_url")"
    local num_dbs=$((count / 4))

    cat > "$target_file" <<EOF
# Zugangsdaten & Konfiguration für ein Projekt
# automatisch erstellt am $(date) durch das Backup-Skript
# Diese Datei enthält Zugangsdaten und sollte NICHT ins Git-Repository eingecheckt werden (siehe .gitignore).

PROJECT_NAME='$quoted_proj_name'
PROJEKT_BASIS_DATEINAME='$quoted_basis_name'

# Was soll standardmäßig gesichert werden, wenn nicht per --scope angegeben: alles / db / dateien
DEFAULT_SCOPE='$quoted_def_scope'

# Datenbank-Konfiguration
# Bei mehreren Datenbanken wird DB_COUNT sowie DB_1_*, DB_2_*, etc. verwendet.
DB_COUNT='$num_dbs'
EOF

    local db_idx=1
    for ((i=0; i<count; i+=4)); do
        local h="$(quote_shell_value "${dbs[i]}")"
        local n="$(quote_shell_value "${dbs[i+1]}")"
        local u="$(quote_shell_value "${dbs[i+2]}")"
        local p="$(quote_shell_value "${dbs[i+3]}")"
        cat >> "$target_file" <<EOF
DB_${db_idx}_HOST='$h'
DB_${db_idx}_NAME='$n'
DB_${db_idx}_USER='$u'
DB_${db_idx}_PASSWORD='$p'
EOF
        db_idx=$((db_idx + 1))
    done

    cat >> "$target_file" <<EOF

SOURCE_FILES_DIR='$quoted_src_dir'
# Auszuschließende Muster als Bash-Array - je Element ein Muster.
# Beispiel: SOURCE_FILES_DIR_IGNORE=('*/cache/*' '*/backups/*')
SOURCE_FILES_DIR_IGNORE=($ignore_literal)

SFTP_HOST='$quoted_s_host'
SFTP_PORT='$quoted_s_port'
SFTP_KEY='$quoted_s_key'
SFTP_PASSWORD='$quoted_s_pass'
SFTP_USER='$quoted_s_user'
SFTP_DIRECTORY='$quoted_s_dir'
SFTP_PATH_TO_SSH_BINARY='$quoted_s_ssh_bin'

RSYNC_HOST='$quoted_r_host'
RSYNC_PORT='$quoted_r_port'
RSYNC_USER='$quoted_r_user'
RSYNC_DIRECTORY='$quoted_r_dir'
RSYNC_KEY='$quoted_r_key'
RSYNC_PASSWORD='$quoted_r_pass'

# Aufbewahrungsregeln (Retention / Großvater-Vater-Sohn)
RETENTION_MODE='$quoted_ret_mode'
KEEP_DAILY_DAYS=$k_daily
KEEP_WEEKLY_DAYS=$k_weekly
KEEP_MONTHLY_DAYS=$k_monthly
KEEP_MIN_SETS=$k_min
RETENTION_REMOTE='$quoted_ret_remote'

DELETE_IF_TRANSMITTED='$quoted_del_transmitted'

# Healthchecks.io Alarmierung (Ping bei Start mit /start, bei Ende mit /<exitcode>)
# Leer lassen, um Healthchecks-Ping zu deaktivieren
HEALTHCHECK_URL='$quoted_healthcheck_url'

# E-Mail-Benachrichtigung (aktuell noch nicht implementiert)
STATUS_EMAIL_ADDRESS=''
ALERT_EMAIL_ADDRESS=''
EOF
    chmod 600 "$target_file" 2>/dev/null || true
}

# Gibt die Standard-Ausschlussmuster für WordPress (Caches, Backup-Plugins, Logs, VCS, OS-Metadaten) zeilenweise aus
function get_default_wp_ignore_patterns() {
    printf '%s\n' \
        '*/wp-content/cache/*' \
        '*/wp-content/uploads/cache/*' \
        '*/wp-content/updraft/*' \
        '*/wp-content/backups/*' \
        '*/wp-content/backupwordpress-*/*' \
        '*/wp-content/uploads/backwpup*/*' \
        '*/wp-content/backwpup*/*' \
        '*/wp-content/ai1wm-backups/*' \
        '*/wp-content/plugins/all-in-one-wp-migration/storage/*' \
        '*/wp-content/backups-dup-lite/*' \
        '*/wp-content/backups-dup-pro/*' \
        '*/wp-content/wpvividbackups/*' \
        '*/wp-content/uploads/wp-staging/backups/*' \
        '*/wp-content/uploads/wp-clone/*' \
        '*/wp-content/uploads/backupbuddy_backups/*' \
        '*/wp-content/uploads/pb_backupbuddy/*' \
        '*/wp-content/uploads/snapshots/*' \
        '*/wp-content/backuply/*' \
        '*/wp-content/boldgrid_backup/*' \
        '*/wp-content/uploads/wp-time-capsule/*' \
        '*/wp-content/uploads/backup-guard/*' \
        '*/wp-content/wflogs/*' \
        '*/wp-content/debug.log' \
        '*/error_log' \
        '*/*.log' \
        '*/.git/*' \
        '*/.svn/*' \
        '*/node_modules/*' \
        '*/.DS_Store' \
        '*/Thumbs.db'
}

# Ermittelt die Standard-Suchordner für die WordPress-Erkennung (immer '..', sowie '../../html', falls vorhanden)
function default_wp_scan_dirs_label() {
    local base_ref="${1:-$basename}"
    local parent_dir html_dir parent_canon html_canon
    parent_dir="$(resolve_dir_path ".." "$base_ref")"
    html_dir="$(resolve_dir_path "../../html" "$base_ref")"
    if [ -d "$html_dir" ]; then
        parent_canon="$(cd "$parent_dir" 2>/dev/null && pwd -P || echo "$parent_dir")"
        html_canon="$(cd "$html_dir" 2>/dev/null && pwd -P || echo "$html_dir")"
        if [ "$html_canon" != "$parent_canon" ]; then
            echo ".., ../../html"
            return 0
        fi
    fi
    echo ".."
}

# Löst eine kommagetrennte Liste von Suchordnern auf, prüft Existenz und sammelt eindeutige wp-config.php-Pfade
# Rückgabe über globale Arrays: WP_SCAN_RESOLVED_DIRS, WP_SCAN_FOUND_CONFIGS
function scan_wp_configs_in_dirs() {
    local scan_spec="$1"
    local max_depth="${2:-3}"
    local base_ref="${3:-$basename}"
    WP_SCAN_RESOLVED_DIRS=()
    WP_SCAN_FOUND_CONFIGS=()

    local seen_scan_canons=()
    local seen_cfg_canons=()
    local tmp_entry=""
    while IFS= read -r tmp_entry; do
        tmp_entry="${tmp_entry#"${tmp_entry%%[![:space:]]*}"}"
        tmp_entry="${tmp_entry%"${tmp_entry##*[![:space:]]}"}"
        [ -n "$tmp_entry" ] || continue

        local resolved_dir=""
        resolved_dir="$(resolve_dir_path "$tmp_entry" "$base_ref")"
        if [ -z "$resolved_dir" ] || [ ! -d "$resolved_dir" ]; then
            echo "Fehler: Ordner '$tmp_entry' existiert nicht oder ist kein Verzeichnis." >&2
            return 1
        fi

        local canon_dir=""
        canon_dir="$(cd "$resolved_dir" 2>/dev/null && pwd -P || echo "$resolved_dir")"
        local already_seen=0
        local sc=""
        for sc in ${seen_scan_canons[@]+"${seen_scan_canons[@]}"}; do
            if [ "$sc" = "$canon_dir" ]; then
                already_seen=1
                break
            fi
        done
        if [ "$already_seen" -eq 0 ]; then
            seen_scan_canons+=("$canon_dir")
            WP_SCAN_RESOLVED_DIRS+=("$resolved_dir")
        fi
    done <<< "$(printf '%s\n' "$scan_spec" | tr ',' '\n')"

    if [ "${#WP_SCAN_RESOLVED_DIRS[@]}" -eq 0 ]; then
        echo "Fehler: Kein gültiger Suchordner angegeben." >&2
        return 1
    fi

    local scan_dir_item=""
    for scan_dir_item in "${WP_SCAN_RESOLVED_DIRS[@]}"; do
        echo "Durchsuche '$scan_dir_item' nach WordPress-Installationen (wp-config.php) ..."
        local scan_output=""
        scan_output="$(scan_wp_configs_portable "$scan_dir_item" "$max_depth")"
        if [ -n "$scan_output" ]; then
            local cfg=""
            while IFS= read -r cfg; do
                [ -n "$cfg" ] || continue
                local cfg_dir_canon="" cfg_canon=""
                cfg_dir_canon="$(cd "$(dirname "$cfg")" 2>/dev/null && pwd -P || dirname "$cfg")"
                cfg_canon="$cfg_dir_canon/$(basename "$cfg")"
                local cfg_seen=0
                local existing_c=""
                for existing_c in ${seen_cfg_canons[@]+"${seen_cfg_canons[@]}"}; do
                    if [ "$existing_c" = "$cfg_canon" ]; then
                        cfg_seen=1
                        break
                    fi
                done
                if [ "$cfg_seen" -eq 0 ]; then
                    seen_cfg_canons+=("$cfg_canon")
                    WP_SCAN_FOUND_CONFIGS+=("$cfg")
                fi
            done <<< "$scan_output"
        fi
    done
    return 0
}

# Sucht in angegebenen Verzeichnissen nach WordPress-Installationen und richtet diese ein
function scan_and_setup_wordpress_sites() {
    local explicit_scan_dir="${1:-}"
    local default_scan_dir=""
    if [ -n "$explicit_scan_dir" ]; then
        default_scan_dir="$explicit_scan_dir"
    else
        default_scan_dir="$(default_wp_scan_dirs_label "$basename")"
    fi
    echo
    echo "======================================"
    echo "WordPress-Erkennung & Auto-Import"
    echo "======================================"
    echo "Das Skript sucht in einem oder mehreren Ordnern nach vorhandenen WordPress-Installationen,"
    echo "liest Datenbank-Zugangsdaten aus der wp-config.php aus und schlägt"
    echo "Projekt-Namen und Dateipfade automatisch vor."
    echo

    read -rp "Suchordner für WordPress-Installationen (relativ oder absolut, mehrere kommagetrennt) [$default_scan_dir]: " input_scan_dir
    input_scan_dir=${input_scan_dir:-$default_scan_dir}

    if ! scan_wp_configs_in_dirs "$input_scan_dir" 3 "$basename"; then
        return 1
    fi

    local found_configs=(${WP_SCAN_FOUND_CONFIGS[@]+"${WP_SCAN_FOUND_CONFIGS[@]}"})

    if [ "${#found_configs[@]}" -eq 0 ]; then
        local searched_dirs_str=""
        local sd=""
        for sd in "${WP_SCAN_RESOLVED_DIRS[@]}"; do
            [ -n "$searched_dirs_str" ] && searched_dirs_str+=", "
            searched_dirs_str+="'$sd'"
        done
        echo "Keine WordPress-Installationen in $searched_dirs_str gefunden."
        return 1
    fi

    echo
    echo "Es wurden ${#found_configs[@]} WordPress-Installation(en) gefunden:"
    echo "--------------------------------------------------"
    local site_dirs=()
    local suggested_names=()
    local idx=1
    for cfg in "${found_configs[@]}"; do
        local cur_site_dir
        cur_site_dir="$(dirname "$cfg")"
        parse_wp_config_file "$cfg"
        local cur_suggested_name
        cur_suggested_name="$(suggest_project_name_from_wp "$cur_site_dir")"
        site_dirs+=("$cur_site_dir")
        suggested_names+=("$cur_suggested_name")
        echo "  [$idx] Pfad: $cur_site_dir"
        echo "      Projektname-Vorschlag: '$cur_suggested_name' | DB: '${WP_PARSED_DB_NAME:-keine}' (${WP_PARSED_DB_HOST:-localhost})"
        [ -n "$WP_PARSED_DB_NAME" ] || print_wp_config_parse_hint "$cfg" | sed 's/^/      /'
        idx=$((idx + 1))
    done
    echo "--------------------------------------------------"

    read -rp "Welche Installationen sollen eingerichtet werden? (z.B. 'alle', '1,2' oder '1-3') [alle]: " selection_input
    selection_input=${selection_input:-alle}

    local selected_indices=()
    if [[ "$selection_input" =~ ^(alle|all|a)$ ]]; then
        for ((i=1; i<=${#found_configs[@]}; i++)); do
            selected_indices+=("$i")
        done
    else
        local clean_selection="${selection_input//,/ }"
        for part in $clean_selection; do
            if [[ "$part" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                local start="${BASH_REMATCH[1]}"
                local end="${BASH_REMATCH[2]}"
                for ((k=start; k<=end; k++)); do
                    if [ "$k" -ge 1 ] && [ "$k" -le "${#found_configs[@]}" ]; then
                        selected_indices+=("$k")
                    fi
                done
            elif [[ "$part" =~ ^[0-9]+$ ]]; then
                if [ "$part" -ge 1 ] && [ "$part" -le "${#found_configs[@]}" ]; then
                    selected_indices+=("$part")
                fi
            fi
        done
    fi

    if [ "${#selected_indices[@]}" -eq 0 ]; then
        echo "Keine gültige Auswahl getroffen."
        return 1
    fi

    local created_count=0
    local prev_remote_configured="false"
    local prev_sftp_host=""
    local prev_sftp_port="22"
    local prev_sftp_user=""
    local prev_sftp_key="$basename/.ssh/id_ed25519_backup"
    local prev_sftp_password=""
    local prev_sftp_directory=""
    local prev_sftp_ssh_bin="/usr/bin/ssh"
    local prev_rsync_host=""
    local prev_rsync_port="22"
    local prev_rsync_user=""
    local prev_rsync_directory=""
    local prev_rsync_key="$basename/.ssh/id_ed25519_backup"
    local prev_rsync_password=""
    local prev_delete_if_transmitted="false"

    for sel_idx in "${selected_indices[@]}"; do
        local arr_idx=$((sel_idx - 1))
        local cur_cfg="${found_configs[$arr_idx]}"
        local cur_site_dir="${site_dirs[$arr_idx]}"
        local cur_suggested_name="${suggested_names[$arr_idx]}"

        parse_wp_config_file "$cur_cfg"

        echo
        echo "======================================"
        echo "Einrichtung für [$sel_idx]: $cur_site_dir"
        echo "======================================"

        read -rp "Projektname (für .env.<name>) [$cur_suggested_name]: " input_project_name
        local project_name="${input_project_name:-$cur_suggested_name}"
        project_name="${project_name// /_}"

        read -rp "Projekt-Basisdateiname für Backups [$project_name]: " input_basis_name
        local basis_name="${input_basis_name:-$project_name}"

        # DB-Parameter aus WP-Config
        local wp_db_host="${WP_PARSED_DB_HOST:-localhost}"
        local wp_db_name="${WP_PARSED_DB_NAME}"
        local wp_db_user="${WP_PARSED_DB_USER}"
        local wp_db_pass="${WP_PARSED_DB_PASSWORD}"

        echo
        echo "--- Datenbankzugangsdaten (aus wp-config.php) ---"
        read -rp "DB 1 Host [$wp_db_host]: " input_db_host
        local db_host="${input_db_host:-$wp_db_host}"

        read -rp "DB 1 Name [$wp_db_name]: " input_db_name
        local db_name="${input_db_name:-$wp_db_name}"

        read -rp "DB 1 User [$wp_db_user]: " input_db_user
        local db_user="${input_db_user:-$wp_db_user}"

        local db_pass=""
        if [ -n "$wp_db_pass" ]; then
            read -rsp "DB 1 Passwort [Enter = aus wp-config.php übernehmen]: " input_db_pass
            echo
            db_pass="${input_db_pass:-$wp_db_pass}"
        else
            read -rsp "DB 1 Passwort: " db_pass
            echo
        fi

        echo
        read -rp "Website-Ordner, der gesichert werden soll [$cur_site_dir]: " input_source_files_dir
        local source_files_dir="${input_source_files_dir:-$cur_site_dir}"

        echo
        read -rp "Standard-Ausschlussmuster für WordPress (Cache, Backups, Logs, .DS_Store) verwenden? (J/n) [J]: " wp_ignore_choice
        wp_ignore_choice=${wp_ignore_choice:-J}
        local source_files_dir_ignore_literal=""
        if [[ "$wp_ignore_choice" =~ ^[jJyY]$ ]]; then
            local def_pat=""
            while IFS= read -r def_pat; do
                [ -n "$def_pat" ] || continue
                local escaped_def_pat=${def_pat//\'/\'\\\'\'}
                source_files_dir_ignore_literal+=" '$escaped_def_pat'"
            done <<< "$(get_default_wp_ignore_patterns)"
            source_files_dir_ignore_literal="${source_files_dir_ignore_literal# }"
            echo " -> Ausschlüsse gesetzt: Cache, Upload-Caches, Backup-Plugins (u.a. BackWPup, Updraft, Duplicator, WPvivid, Ai1wm), Debug-/Error-Logs, .git, .DS_Store"
        fi

        echo
        read -rp "Standard-Umfang - alles/db/dateien [alles]: " default_scope
        default_scope=${default_scope:-alles}
        default_scope="$(normalize_scope "$default_scope")"
        default_scope="${default_scope:-alles}"

        local sftp_host=""
        local sftp_port=""
        local sftp_user=""
        local sftp_key=""
        local sftp_password=""
        local sftp_directory=""
        local sftp_path_to_ssh_binary="/usr/bin/ssh"
        local rsync_host=""
        local rsync_port=""
        local rsync_user=""
        local rsync_directory=""
        local rsync_key=""
        local rsync_password=""
        local delete_if_transmitted="false"

        echo
        local sync_choice="N"
        if [ "$prev_remote_configured" = "true" ]; then
            read -rp "Sollen die Backup-Dateien extern gesichert/gesynct werden (SFTP/rsync)? (J/n) [J]: " sync_choice
            sync_choice=${sync_choice:-J}
        else
            read -rp "Sollen die Backup-Dateien extern gesichert/gesynct werden (SFTP/rsync)? (j/N) [N]: " sync_choice
            sync_choice=${sync_choice:-N}
        fi

        if [[ "$sync_choice" =~ ^[jJyY]$ ]]; then
            echo
            echo "--- sftp-Übertragung (optional, leer oder '-' lassen zum Überspringen) ---"
            if [ -n "$prev_sftp_host" ]; then
                read -rp "sftp Host [$prev_sftp_host]: " input_sftp_host
                sftp_host="${input_sftp_host:-$prev_sftp_host}"
                [ "$sftp_host" = "-" ] && sftp_host=""
            else
                read -rp "sftp Host (leer = kein SFTP): " sftp_host
                [ "$sftp_host" = "-" ] && sftp_host=""
            fi
            if [ -n "$sftp_host" ]; then
                read -rp "sftp Port [${prev_sftp_port:-22}]: " input_sftp_port
                sftp_port="${input_sftp_port:-${prev_sftp_port:-22}}"
                if [ -n "$prev_sftp_user" ]; then
                    read -rp "sftp User [$prev_sftp_user]: " input_sftp_user
                    sftp_user="${input_sftp_user:-$prev_sftp_user}"
                else
                    read -rp "sftp User: " sftp_user
                fi
                prompt_ssh_key_setup "sftp" "$prev_sftp_key" "$sftp_host" "$sftp_port" "$sftp_user"
                sftp_key="$SELECTED_SSH_KEY_PATH"
                if [ -z "$sftp_key" ]; then
                    if [ -n "$prev_sftp_password" ]; then
                        read -rsp "sftp Passwort (Enter = übernehmen, '-' = leer, Eingabe unsichtbar): " input_sftp_pass
                        echo
                        if [ "$input_sftp_pass" = "-" ]; then
                            sftp_password=""
                        else
                            sftp_password="${input_sftp_pass:-$prev_sftp_password}"
                        fi
                    else
                        read -rsp "sftp Passwort (optional, Eingabe unsichtbar): " sftp_password
                        echo
                    fi
                fi
                if [ -n "$prev_sftp_directory" ]; then
                    read -rp "sftp Zielverzeichnis (optional, z.B. 'backups/projekt', '-' = leer) [$prev_sftp_directory]: " input_sftp_dir
                    sftp_directory="${input_sftp_dir:-$prev_sftp_directory}"
                    [ "$sftp_directory" = "-" ] && sftp_directory=""
                else
                    read -rp "sftp Zielverzeichnis (optional, z.B. 'backups/projekt'): " sftp_directory
                fi
                read -rp "Pfad zum lokalen ssh-Binary [${prev_sftp_ssh_bin:-/usr/bin/ssh}]: " input_sftp_ssh_bin
                sftp_path_to_ssh_binary="${input_sftp_ssh_bin:-${prev_sftp_ssh_bin:-/usr/bin/ssh}}"
                read -rp "SFTP-Verbindung jetzt testen? (J/n) [J]: " test_sftp_now
                if [[ "${test_sftp_now:-J}" =~ ^[jJyY]$ ]]; then
                    test_sftp_connection "$sftp_host" "${sftp_port:-22}" "$sftp_user" "$sftp_key" "$sftp_password" "$sftp_directory" "$sftp_path_to_ssh_binary" || true
                fi
            fi

            echo
            echo "--- rsync-Übertragung (optional, leer oder '-' lassen zum Überspringen) ---"
            if [ -n "$prev_rsync_host" ]; then
                read -rp "rsync Host [$prev_rsync_host]: " input_rsync_host
                rsync_host="${input_rsync_host:-$prev_rsync_host}"
                [ "$rsync_host" = "-" ] && rsync_host=""
            else
                read -rp "rsync Host (leer = kein rsync): " rsync_host
                [ "$rsync_host" = "-" ] && rsync_host=""
            fi
            if [ -n "$rsync_host" ]; then
                read -rp "rsync Port [${prev_rsync_port:-22}]: " input_rsync_port
                rsync_port="${input_rsync_port:-${prev_rsync_port:-22}}"
                if [ -n "$prev_rsync_user" ]; then
                    read -rp "rsync User [$prev_rsync_user]: " input_rsync_user
                    rsync_user="${input_rsync_user:-$prev_rsync_user}"
                else
                    read -rp "rsync User: " rsync_user
                fi
                if [ -n "$prev_rsync_directory" ]; then
                    read -rp "rsync Zielverzeichnis (relativ zum Homeverzeichnis, z.B. 'backups/projekt') [$prev_rsync_directory]: " input_rsync_dir
                    rsync_directory="${input_rsync_dir:-$prev_rsync_directory}"
                else
                    read -rp "rsync Zielverzeichnis (relativ zum Homeverzeichnis, z.B. 'backups/projekt'): " rsync_directory
                fi
                local suggested_rsync_key="${sftp_key:-$prev_rsync_key}"
                prompt_ssh_key_setup "rsync" "$suggested_rsync_key" "$rsync_host" "$rsync_port" "$rsync_user"
                rsync_key="$SELECTED_SSH_KEY_PATH"
                if [ -z "$rsync_key" ]; then
                    if [ -n "$prev_rsync_password" ]; then
                        read -rsp "rsync Passwort (Enter = übernehmen, '-' = leer, Eingabe unsichtbar): " input_rsync_pass
                        echo
                        if [ "$input_rsync_pass" = "-" ]; then
                            rsync_password=""
                        else
                            rsync_password="${input_rsync_pass:-$prev_rsync_password}"
                        fi
                    else
                        read -rsp "rsync Passwort (optional, Eingabe unsichtbar): " rsync_password
                        echo
                    fi
                fi
                read -rp "rsync-Verbindung jetzt testen? (J/n) [J]: " test_rsync_now
                if [[ "${test_rsync_now:-J}" =~ ^[jJyY]$ ]]; then
                    test_rsync_connection "$rsync_host" "${rsync_port:-22}" "$rsync_user" "$rsync_key" "$rsync_password" "$rsync_directory" || true
                fi
            fi

            if [ -n "$sftp_host" ] || [ -n "$rsync_host" ]; then
                echo
                read -rp "Lokale Backup-Dateien nach erfolgreicher Übertragung löschen? (true/false) [$prev_delete_if_transmitted]: " input_del_transmitted
                delete_if_transmitted="${input_del_transmitted:-$prev_delete_if_transmitted}"
                if [ "$delete_if_transmitted" != "true" ] && [ "$delete_if_transmitted" != "false" ]; then
                    delete_if_transmitted="false"
                fi
                prev_remote_configured="true"
                prev_sftp_host="$sftp_host"
                prev_sftp_port="${sftp_port:-22}"
                prev_sftp_user="$sftp_user"
                prev_sftp_key="$sftp_key"
                prev_sftp_password="$sftp_password"
                prev_sftp_directory="$sftp_directory"
                prev_sftp_ssh_bin="${sftp_path_to_ssh_binary:-/usr/bin/ssh}"
                prev_rsync_host="$rsync_host"
                prev_rsync_port="${rsync_port:-22}"
                prev_rsync_user="$rsync_user"
                prev_rsync_directory="$rsync_directory"
                prev_rsync_key="$rsync_key"
                prev_rsync_password="$rsync_password"
                prev_delete_if_transmitted="$delete_if_transmitted"
            fi
        fi

        local target_env_file="$basename/.env.$project_name"
        if [ -e "$target_env_file" ]; then
            read -rp "Konfiguration '$target_env_file' existiert bereits. Überschreiben? (j/N): " overwrite_choice
            if [[ ! "$overwrite_choice" =~ ^[jJyY]$ ]]; then
                echo "-> Bestehende Konfiguration '$target_env_file' bleibt unverändert."
                continue
            fi
        fi
        if ! write_project_env_file "$target_env_file" "$project_name" "$basis_name" "$default_scope" "$source_files_dir" "$source_files_dir_ignore_literal" "$delete_if_transmitted" "$sftp_host" "$sftp_port" "$sftp_user" "$sftp_key" "$sftp_password" "$sftp_directory" "$sftp_path_to_ssh_binary" "$rsync_host" "$rsync_port" "$rsync_user" "$rsync_directory" "$rsync_key" "$rsync_password" "" "staffel" "30" "90" "365" "3" "yes" "$db_host" "$db_name" "$db_user" "$db_pass"; then
            continue
        fi

        echo "-> Projekt '$project_name' erfolgreich als $target_env_file gespeichert."
        created_count=$((created_count + 1))
    done

    echo
    echo "======================================"
    echo "$created_count Projekt-Konfiguration(en) erfolgreich angelegt."
    echo "======================================"
    return 0
}

################################
################################
################################
## Setup-Assistent - fragt Zugangsdaten für ein (neues) Projekt ab und legt .env.<projektname> an
#  parameter1: Projektname (wird für den Dateinamen der .env-Datei verwendet)
function run_setup_assistant() {
    local project_name="$1"
    local target_env_file="$basename/.env.$project_name"

    echo "======================================"
    echo "Setup-Assistent für Projekt '$project_name'"
    echo "Die Angaben werden anschließend in $target_env_file gespeichert."
    echo "Enter ohne Eingabe übernimmt den vorgeschlagenen Standard bzw. lässt das Feld leer."
    echo "======================================"
    echo

    read -rp "Projekt-Basisdateiname für Backups [$project_name]: " input_projekt_basis_dateiname
    local projekt_basis_dateiname=${input_projekt_basis_dateiname:-$project_name}

    echo
    read -rp "Website-Ordner des Projekts (relativ oder absolut, z.B. '../$project_name') [leer = überspringen]: " input_source_files_dir
    local source_files_dir=""
    local source_files_dir_ignore_patterns=()

    local db_hosts=()
    local db_names=()
    local db_users=()
    local db_passwords=()

    if [ -n "$input_source_files_dir" ]; then
        source_files_dir="$(resolve_dir_path "$input_source_files_dir")"
        if [ -d "$source_files_dir" ]; then
            # Suche nach wp-config.php im Ordner oder Unterordnern (bis 2. Ebene)
            local found_wp_config=""
            found_wp_config="$(find_wp_config_in_path "$source_files_dir")"

            if [ -n "$found_wp_config" ]; then
                echo
                echo "WordPress-Konfiguration (wp-config.php) in '$found_wp_config' erkannt!"
                parse_wp_config_file "$found_wp_config"
                echo "Ausgelesene Datenbank: Name='${WP_PARSED_DB_NAME:-keine}', Host='${WP_PARSED_DB_HOST:-localhost}', User='${WP_PARSED_DB_USER:-keiner}'"
                print_wp_config_parse_hint "$found_wp_config"

                if [ -n "$WP_PARSED_DB_NAME" ]; then
                    read -rp "Ausgelesene WordPress-Datenbankzugangsdaten übernehmen? (J/n) [J]: " use_wp_db
                    use_wp_db=${use_wp_db:-J}
                    if [[ "$use_wp_db" =~ ^[jJyY]$ ]]; then
                        read -rp "DB 1 Host [${WP_PARSED_DB_HOST:-localhost}]: " current_db_host
                        current_db_host=${current_db_host:-${WP_PARSED_DB_HOST:-localhost}}

                        read -rp "DB 1 Name [${WP_PARSED_DB_NAME}]: " current_db_name
                        current_db_name=${current_db_name:-${WP_PARSED_DB_NAME}}

                        read -rp "DB 1 User [${WP_PARSED_DB_USER}]: " current_db_user
                        current_db_user=${current_db_user:-${WP_PARSED_DB_USER}}

                        local current_db_password=""
                        if [ -n "$WP_PARSED_DB_PASSWORD" ]; then
                            read -rsp "DB 1 Passwort [Enter = aus wp-config.php übernehmen]: " input_wp_db_password
                            echo
                            current_db_password=${input_wp_db_password:-$WP_PARSED_DB_PASSWORD}
                        else
                            read -rsp "DB 1 Passwort: " current_db_password
                            echo
                        fi

                        db_names+=("$current_db_name")
                        db_hosts+=("$current_db_host")
                        db_users+=("$current_db_user")
                        db_passwords+=("$current_db_password")

                        read -rp "Standard-Ausschlussmuster für WordPress (Cache, Backups, Logs, .DS_Store) anwenden? (J/n) [J]: " wp_ignore_choice
                        wp_ignore_choice=${wp_ignore_choice:-J}
                        if [[ "$wp_ignore_choice" =~ ^[jJyY]$ ]]; then
                            local def_pat=""
                            while IFS= read -r def_pat; do
                                [ -n "$def_pat" ] && source_files_dir_ignore_patterns+=("$def_pat")
                            done <<< "$(get_default_wp_ignore_patterns)"
                        fi
                    fi
                fi
            fi
        fi
    fi

    # Wenn keine DBs vorhanden (oder manuell mehr hinzufügen)
    if [ "${#db_names[@]}" -eq 0 ]; then
        echo
        echo "--- Datenbanken (beliebig viele, Nur-Lesezugriff-Benutzer empfohlen) ---"
        echo "Datenbanknamen einfach leer lassen, um keine (weitere) Datenbank hinzuzufügen."
        local db_index=1
        while true; do
            echo
            read -rp "DB $db_index Name (leer = fertig): " current_db_name
            if [ "$current_db_name" == "" ]; then
                break
            fi
            read -rp "DB $db_index Host [localhost]: " current_db_host
            current_db_host=${current_db_host:-localhost}
            read -rp "DB $db_index User: " current_db_user
            read -rsp "DB $db_index Passwort: " current_db_password
            echo
            db_names+=("$current_db_name")
            db_hosts+=("$current_db_host")
            db_users+=("$current_db_user")
            db_passwords+=("$current_db_password")
            db_index=$((db_index + 1))
        done
    else
        read -rp "Weitere Datenbank hinzufügen? (j/N) [N]: " add_more_db
        if [[ "$add_more_db" =~ ^[jJyY]$ ]]; then
            local db_index=$((${#db_names[@]} + 1))
            while true; do
                echo
                read -rp "DB $db_index Name (leer = fertig): " current_db_name
                if [ "$current_db_name" == "" ]; then
                    break
                fi
                read -rp "DB $db_index Host [localhost]: " current_db_host
                current_db_host=${current_db_host:-localhost}
                read -rp "DB $db_index User: " current_db_user
                read -rsp "DB $db_index Passwort: " current_db_password
                echo
                db_names+=("$current_db_name")
                db_hosts+=("$current_db_host")
                db_users+=("$current_db_user")
                db_passwords+=("$current_db_password")
                db_index=$((db_index + 1))
            done
        fi
    fi

    if [ -z "$source_files_dir" ]; then
        echo
        read -rp "Website-Ordner, der gesichert werden soll (relativ oder absolut): " input_source_files_dir
        source_files_dir="$(resolve_dir_path "$input_source_files_dir")"
    fi

    if [ -n "$source_files_dir" ] && [ -d "$source_files_dir" ]; then
        read -rp "Größe dieses Ordners analysieren (Cluster, größte Ordner & Dateien)? Kann bei großen Ordnern etwas dauern (j/N): " show_folder_size
        if [[ "$show_folder_size" =~ ^[jJyY]$ ]]; then
            echo "Analysiere Ordnergröße und Speicher-Cluster ..."
            SOURCE_FILES_DIR_IGNORE=("${source_files_dir_ignore_patterns[@]}")
            analyze_directory_storage "$source_files_dir" "false"
        fi
    fi

    if [ "${#source_files_dir_ignore_patterns[@]}" -eq 0 ]; then
        echo
        echo "--- Auszuschließende Ordner/Dateien (optional) ---"
        echo "Jedes Muster einzeln eingeben (z.B. */cache/* oder */backups/*)."
        echo "OHNE Anführungszeichen eintippen - jede Zeile ist ein Muster."
        echo "Leer lassen und Enter drücken, um die Eingabe zu beenden."
        local ignore_index=1
        while true; do
            read -rp "Auszuschließendes Muster $ignore_index (leer = fertig): " current_ignore_pattern
            if [ -z "$current_ignore_pattern" ]; then
                break
            fi
            source_files_dir_ignore_patterns+=("$current_ignore_pattern")
            ignore_index=$((ignore_index + 1))
        done
    fi

    # Muster als sicher gequotetes Bash-Array-Literal aufbereiten
    local source_files_dir_ignore_literal=''
    local single_ignore_pattern
    for single_ignore_pattern in "${source_files_dir_ignore_patterns[@]}"; do
        local escaped_ignore_pattern=${single_ignore_pattern//\'/\'\\\'\'}
        source_files_dir_ignore_literal+=" '$escaped_ignore_pattern'"
    done
    source_files_dir_ignore_literal="${source_files_dir_ignore_literal# }"

    echo
    echo "--- sftp-Übertragung (optional, leer lassen zum Überspringen) ---"
    read -rp "sftp Host: " sftp_host
    local sftp_port=''
    local sftp_user=''
    local sftp_key=''
    local sftp_password=''
    local sftp_directory=''
    local sftp_path_to_ssh_binary='/usr/bin/ssh'
    if [ "$sftp_host" != "" ]; then
        read -rp "sftp Port [22]: " sftp_port
        sftp_port=${sftp_port:-22}
        read -rp "sftp User: " sftp_user
        prompt_ssh_key_setup "sftp" "$basename/.ssh/id_ed25519_backup" "$sftp_host" "$sftp_port" "$sftp_user"
        sftp_key="$SELECTED_SSH_KEY_PATH"
        if [ -z "$sftp_key" ]; then
            read -rsp "sftp Passwort (optional, Eingabe unsichtbar): " sftp_password
            echo
        fi
        read -rp "sftp Zielverzeichnis (optional, z.B. 'backups/projekt'): " sftp_directory
        read -rp "Pfad zum lokalen ssh-Binary [/usr/bin/ssh]: " input_sftp_ssh_bin
        sftp_path_to_ssh_binary=${input_sftp_ssh_bin:-/usr/bin/ssh}
        read -rp "SFTP-Verbindung jetzt testen? (J/n) [J]: " test_sftp_now
        if [[ "${test_sftp_now:-J}" =~ ^[jJyY]$ ]]; then
            test_sftp_connection "$sftp_host" "${sftp_port:-22}" "$sftp_user" "$sftp_key" "$sftp_password" "$sftp_directory" "$sftp_path_to_ssh_binary" || true
        fi
    fi

    echo
    echo "--- rsync-Übertragung (optional, leer lassen zum Überspringen) ---"
    read -rp "rsync Host: " rsync_host
    local rsync_port=''
    local rsync_user=''
    local rsync_directory=''
    local rsync_key=''
    local rsync_password=''
    if [ "$rsync_host" != "" ]; then
        read -rp "rsync Port [22]: " rsync_port
        rsync_port=${rsync_port:-22}
        read -rp "rsync User: " rsync_user
        read -rp "rsync Zielverzeichnis (relativ zum Homeverzeichnis, z.B. 'backups/projekt'): " rsync_directory
        local suggested_rsync_key="${sftp_key:-$basename/.ssh/id_ed25519_backup}"
        prompt_ssh_key_setup "rsync" "$suggested_rsync_key" "$rsync_host" "$rsync_port" "$rsync_user"
        rsync_key="$SELECTED_SSH_KEY_PATH"
        if [ -z "$rsync_key" ]; then
            read -rsp "rsync Passwort (optional, Eingabe unsichtbar): " rsync_password
            echo
        fi
        read -rp "rsync-Verbindung jetzt testen? (J/n) [J]: " test_rsync_now
        if [[ "${test_rsync_now:-J}" =~ ^[jJyY]$ ]]; then
            test_rsync_connection "$rsync_host" "${rsync_port:-22}" "$rsync_user" "$rsync_key" "$rsync_password" "$rsync_directory" || true
        fi
    fi

    echo
    echo "--- Healthchecks.io Alarmierung (optional, leer lassen zum Überspringen) ---"
    read -rp "Healthchecks Ping-URL (z.B. https://hc-ping.com/uuid): " input_healthcheck_url
    local healthcheck_url="${input_healthcheck_url:-}"
    if [ -n "$healthcheck_url" ]; then
        echo "Sende Test-Ping an Healthchecks ..."
        send_healthcheck_ping "$healthcheck_url" ""
    fi

    echo
    echo
    echo "--- Aufbewahrungsregeln (Retention / Großvater-Vater-Sohn) ---"
    read -rp "Aufbewahrungsmodus (staffel/tage/aus) [staffel]: " input_retention_mode
    local retention_mode="${input_retention_mode:-staffel}"
    case "$retention_mode" in
        staffel|tage|aus) ;;
        *)
            echo "Ungültiger Aufbewahrungsmodus '$retention_mode'; verwende 'staffel'."
            retention_mode="staffel"
            ;;
    esac
    local keep_daily_days=30
    local keep_weekly_days=90
    local keep_monthly_days=365
    local keep_min_sets=3
    local retention_remote="yes"

    if [ "$retention_mode" = "staffel" ]; then
        read -rp "Tägliche Backups behalten (Tage) [30]: " input_k_daily
        keep_daily_days="$(normalize_nonnegative_integer "${input_k_daily:-30}" 30)"
        read -rp "Wöchentliche Backups danach behalten (bis Tag) [90]: " input_k_weekly
        keep_weekly_days="$(normalize_nonnegative_integer "${input_k_weekly:-90}" 90)"
        read -rp "Monatliche Backups danach behalten (bis Tag, 0=unbegrenzt) [365]: " input_k_monthly
        keep_monthly_days="$(normalize_nonnegative_integer "${input_k_monthly:-365}" 365)"
        read -rp "Mindestanzahl geschützter Backup-Sätze [3]: " input_k_min
        keep_min_sets="$(normalize_nonnegative_integer "${input_k_min:-3}" 3)"
        read -rp "Aufbewahrungsregel auch auf dem Fernziel anwenden? (yes/no) [yes]: " input_ret_remote
        retention_remote="${input_ret_remote:-yes}"
    elif [ "$retention_mode" = "tage" ]; then
        read -rp "Backup-Lebenszeit in Tagen (0 = unendlich) [30]: " input_live_time
        keep_daily_days="$(normalize_nonnegative_integer "${input_live_time:-30}" 30)"
        read -rp "Aufbewahrungsregel auch auf dem Fernziel anwenden? (yes/no) [yes]: " input_ret_remote
        retention_remote="${input_ret_remote:-yes}"
    fi

    read -rp "Lokale Backup-Dateien nach erfolgreicher Übertragung löschen? (true/false) [false]: " delete_if_transmitted
    delete_if_transmitted=${delete_if_transmitted:-false}

    echo
    read -rp "Was soll standardmäßig gesichert werden - alles/db/dateien [alles]: " input_default_scope
    local default_scope
    default_scope="$(normalize_scope "${input_default_scope:-alles}")"
    if [ -z "$default_scope" ]; then
        default_scope="alles"
    fi

    local db_args=()
    for ((i=0; i<${#db_names[@]}; i++)); do
        db_args+=("${db_hosts[$i]}" "${db_names[$i]}" "${db_users[$i]}" "${db_passwords[$i]}")
    done

    if ! write_project_env_file "$target_env_file" "$project_name" "$projekt_basis_dateiname" "$default_scope" "$source_files_dir" "$source_files_dir_ignore_literal" "$delete_if_transmitted" "$sftp_host" "$sftp_port" "$sftp_user" "$sftp_key" "$sftp_password" "$sftp_directory" "$sftp_path_to_ssh_binary" "$rsync_host" "$rsync_port" "$rsync_user" "$rsync_directory" "$rsync_key" "$rsync_password" "$healthcheck_url" "$retention_mode" "$keep_daily_days" "$keep_weekly_days" "$keep_monthly_days" "$keep_min_sets" "$retention_remote" "${db_args[@]}"; then
        echo "FEHLER: Projekt-Konfiguration wurde nicht geschrieben." >&2
        return 1
    fi

    echo
    echo "======================================"
    echo ".env-Datei wurde unter $target_env_file angelegt (Zugriffsrechte auf 600 gesetzt)."
    echo "Zugangsdaten können dort jederzeit angepasst werden."
    echo "======================================"
    echo
}

################################
################################
################################
## Projekt-Konfigurationsdateien ermitteln

function refresh_env_files() {
    shopt -s nullglob
    discovered_env_files=("$basename"/.env.*)
    shopt -u nullglob

    env_files=()
    for candidate_env_file in ${discovered_env_files[@]+"${discovered_env_files[@]}"}; do
        # Nur echte Projektdateien: keine .env.example, keine Sicherungskopien (.bak) oder temporären Dateien
        if [ -f "$candidate_env_file" ] && is_project_env_file "$candidate_env_file"; then
            env_files+=("$candidate_env_file")
        fi
    done
}

refresh_env_files

# Hilfsfunktion: liest den Projektnamen aus einer .env-Datei-Pfadangabe ab
function project_name_from_env_file() {
    local file="$1"
    local file_basename
    file_basename="$(basename "$file")"
    echo "${file_basename#.env.}"
}

# Datenbank aus einem vorhandenen Backup wiederherstellen
#  parameter1: Pfad zur .env-Datei des Projekts
function run_restore_for_project() {
    local project_env_file="$1"
    local project_name
    project_name="$(project_name_from_env_file "$project_env_file")"

    reset_project_config_variables
    # shellcheck source=/dev/null
    source "$project_env_file"

    local projekt_basis_dateiname="${PROJEKT_BASIS_DATEINAME:-$project_name}"
    local backup_destiantion="$basename/$projekt_basis_dateiname/"

    # Datenbanken einlesen (gleiche Logik wie beim Backup)
    local db_hosts=()
    local db_names=()
    local db_users=()
    local db_passwords=()
    if [ -n "$DB_COUNT" ]; then
        local db_read_i
        for ((db_read_i=1; db_read_i<=DB_COUNT; db_read_i++)); do
            local host_var="DB_${db_read_i}_HOST"
            local name_var="DB_${db_read_i}_NAME"
            local user_var="DB_${db_read_i}_USER"
            local password_var="DB_${db_read_i}_PASSWORD"
            db_hosts+=("${!host_var}")
            db_names+=("${!name_var}")
            db_users+=("${!user_var}")
            db_passwords+=("${!password_var}")
        done
    fi

    if [ "${#db_names[@]}" -eq 0 ]; then
        echo "Für Projekt '$project_name' ist keine Datenbank konfiguriert." >&2
        return 1
    fi

    echo "======================================"
    echo "Datenbank-Wiederherstellung für Projekt '$project_name'"
    echo "======================================"

    local restore_db_index=0
    if [ "${#db_names[@]}" -gt 1 ]; then
        echo "Welche Datenbank soll wiederhergestellt werden?"
        local i
        for ((i=0; i<${#db_names[@]}; i++)); do
            echo "  $((i + 1))) ${db_names[$i]} (Host: ${db_hosts[$i]})"
        done
        read -rp "Datenbank auswählen (Nummer): " db_choice
        if ! is_valid_project_selection "$db_choice" "${#db_names[@]}"; then
            echo "Ungültige Auswahl." >&2
            return 1
        fi
        restore_db_index=$((10#$db_choice - 1))
    fi

    local restore_db_host="${db_hosts[$restore_db_index]}"
    local restore_db_name="${db_names[$restore_db_index]}"
    local restore_db_user="${db_users[$restore_db_index]}"
    local restore_db_password="${db_passwords[$restore_db_index]}"

    if [ -z "$restore_db_name" ]; then
        echo "Ungültige Auswahl." >&2
        return 1
    fi

    echo
    echo "Verfügbare Backup-Dateien für '$restore_db_name' in $backup_destiantion:"
    shopt -s nullglob
    local available_backups=("$backup_destiantion"*"_${restore_db_name}.sql" "$backup_destiantion"*"_${restore_db_name}.sql.zip")
    shopt -u nullglob

    local backup_file_to_restore=''
    if [ "${#available_backups[@]}" -gt 0 ]; then
        local avail_i
        for ((avail_i=0; avail_i<${#available_backups[@]}; avail_i++)); do
            echo "  $((avail_i + 1))) $(basename "${available_backups[$avail_i]}")"
        done
        echo "  m) manuell Pfad angeben"
        read -rp "Backup-Datei auswählen (Nummer oder 'm'): " backup_choice
        if [ "$backup_choice" == "m" ]; then
            read -rp "Pfad zur Backup-Datei (.sql oder .zip): " backup_file_to_restore
        elif is_valid_project_selection "$backup_choice" "${#available_backups[@]}"; then
            backup_file_to_restore="${available_backups[$((10#$backup_choice - 1))]}"
        else
            echo "Ungültige Auswahl." >&2
            return 1
        fi
    else
        echo "  (keine automatisch gefundenen Backups)"
        read -rp "Pfad zur Backup-Datei (.sql oder .zip): " backup_file_to_restore
    fi

    if [ ! -f "$backup_file_to_restore" ]; then
        echo "Datei '$backup_file_to_restore' nicht gefunden." >&2
        return 1
    fi

    local sql_file_to_import="$backup_file_to_restore"
    local temp_extract_dir=''
    if [[ "$backup_file_to_restore" == *.zip ]]; then
        if ! [ -x "$(command -v unzip)" ]; then
            echo "Error: unzip ist nicht installiert." >&2
            return 1
        fi
        # Mit fester Vorlage: Ohne Vorlage legt macOS den Ordner nicht immer unter TMPDIR an.
        temp_extract_dir="$(mktemp -d "${TMPDIR:-/tmp}/backup_restore.XXXXXX")" || { echo "Fehler: Temporärer Ordner konnte nicht angelegt werden." >&2; return 1; }
        # Der entpackte Dump enthält alle Daten unverschlüsselt: bei jedem Ende löschen, auch nach Strg+C
        register_temp_dir "$temp_extract_dir"
        if ! unzip -q "$backup_file_to_restore" -d "$temp_extract_dir"; then
            echo "Fehler: Das Archiv ließ sich nicht vollständig entpacken (defekt oder Platte voll). Es wird nichts eingespielt." >&2
            rm -rf "$temp_extract_dir"
            return 1
        fi
        sql_file_to_import="$(find "$temp_extract_dir" -name '*.sql' -type f | head -n 1)"
        if [ -z "$sql_file_to_import" ]; then
            echo "Keine .sql-Datei im Zip-Archiv gefunden." >&2
            rm -rf "$temp_extract_dir"
            return 1
        fi
    fi

    # Ein abgeschnittener Dump würde die Datenbank nur zur Hälfte überschreiben. mysqldump (und der PHP-Dumper bis 2.7.0)
    # schreiben am Ende „-- Dump completed“.
    if [ ! -s "$sql_file_to_import" ] || ! tail -n 5 "$sql_file_to_import" 2>/dev/null | grep -q -- '-- Dump completed'; then
        echo "Fehler: Der Dump ist leer oder unvollständig (am Ende fehlt '-- Dump completed'). Es wird nichts eingespielt." >&2
        [ -n "$temp_extract_dir" ] && rm -rf "$temp_extract_dir"
        return 1
    fi

    echo
    echo "ACHTUNG: Die Datenbank '$restore_db_name' auf Host '$restore_db_host' wird mit dem Inhalt von"
    echo "  $sql_file_to_import"
    echo "überschrieben. Bestehende Daten in dieser Datenbank können dabei verloren gehen!"
    read -rp "Fortfahren? (ja/NEIN): " restore_confirm
    if [ "$restore_confirm" != "ja" ]; then
        echo "Abgebrochen."
        [ -n "$temp_extract_dir" ] && rm -rf "$temp_extract_dir"
        return 1
    fi

    echo "Importiere $sql_file_to_import in Datenbank $restore_db_name ..."
    parse_db_host "$restore_db_host"
    local mysql_client_bin=""
    mysql_client_bin="$(command -v mysql 2>/dev/null || command -v mariadb 2>/dev/null || true)"
    if [ -z "$mysql_client_bin" ]; then
        echo "Fehler: Weder 'mysql' noch 'mariadb' (Kommandozeilen-Client) ist installiert - Wiederherstellung nicht möglich." >&2
        [ -n "$temp_extract_dir" ] && rm -rf "$temp_extract_dir"
        return 1
    fi
    # Neuere mariadb-dump-Versionen beginnen den Dump mit einer Sandbox-Zeile ("/*M!999999\- enable the sandbox mode */").
    # Sie verhindert, dass ein manipulierter Dump beim Einspielen Befehle auf diesem Rechner ausführt.
    # Clients, die sie nicht kennen (MySQL, ältere MariaDB), brechen daran mit "Unknown command '\-'" ab.
    # Zeichensatz wie beim Sichern (die Dumps werden mit utf8mb4 geschrieben), unabhängig von der Einstellung des Servers
    local import_opts=("--default-character-set=utf8mb4")
    local sandbox_zeile_entfernen="false"
    if "$mysql_client_bin" --no-defaults --sandbox --help >/dev/null 2>&1; then
        # Der Client kennt den Sandbox-Modus: immer einschalten, auch für Dumps ohne diese Zeile
        import_opts+=("--sandbox")
    else
        local erste_zeile=""
        IFS= read -r erste_zeile < "$sql_file_to_import" || true
        case "$erste_zeile" in
            '/*M!999999\- enable the sandbox mode */'*|'/*!999999\- enable the sandbox mode */'*)
                sandbox_zeile_entfernen="true"
                echo "Hinweis: Dieser Client kennt den Sandbox-Modus von MariaDB nicht. Die Sandbox-Zeile am Anfang des Dumps wird beim Einspielen übersprungen."
                ;;
        esac
        # Ersatzschutz: --binary-mode schaltet beim Einspielen aus einer Datei die Client-Befehle im Dump ab (außer DELIMITER)
        local client_hilfe=""
        client_hilfe="$("$mysql_client_bin" --no-defaults --help 2>/dev/null || true)"
        if [[ "$client_hilfe" == *"--binary-mode"* ]]; then
            import_opts+=("--binary-mode")
        fi
    fi

    local restore_result=0
    if [ "$sandbox_zeile_entfernen" = "true" ]; then
        tail -n +2 "$sql_file_to_import" | MYSQL_PWD="$restore_db_password" "$mysql_client_bin" "${import_opts[@]}" "${DB_CONN_ARGS[@]}" -u"$restore_db_user" "$restore_db_name"
        restore_result=$?
    else
        MYSQL_PWD="$restore_db_password" "$mysql_client_bin" "${import_opts[@]}" "${DB_CONN_ARGS[@]}" -u"$restore_db_user" "$restore_db_name" < "$sql_file_to_import"
        restore_result=$?
    fi

    [ -n "$temp_extract_dir" ] && rm -rf "$temp_extract_dir"

    if [ "$restore_result" -eq 0 ]; then
        echo "Datenbank '$restore_db_name' wurde erfolgreich wiederhergestellt."
    else
        echo "Fehler beim Wiederherstellen der Datenbank '$restore_db_name'." >&2
        echo "ACHTUNG: Der Import ist mittendrin abgebrochen. Die Datenbank kann jetzt teilweise überschrieben sein" >&2
        echo "  (Tabellen bis zur Fehlerstelle aus dem Backup, der Rest im alten Stand). Ursache im Text oben beheben und" >&2
        echo "  dasselbe Backup erneut einspielen; die Website bis dahin nicht benutzen lassen." >&2
    fi

    return $restore_result
}

# Zeigt eine Übersicht aller konfigurierten Projekte (Datenbanken, Website-Ordner, Standard-Umfang, letztes Backup)
function show_project_overview() {
    echo "======================================"
    echo "Projektübersicht"
    echo "======================================"
    local overview_env_file
    for overview_env_file in "${env_files[@]}"; do
        local overview_project_name
        overview_project_name="$(project_name_from_env_file "$overview_env_file")"

        reset_project_config_variables
        # shellcheck source=/dev/null
        source "$overview_env_file"

        local overview_db_count="${DB_COUNT:-0}"

        local overview_basis="${PROJEKT_BASIS_DATEINAME:-$overview_project_name}"
        local overview_backup_dir="$basename/$overview_basis/"
        local overview_last_backup='keine Backups vorhanden'
        if [ -d "$overview_backup_dir" ]; then
            local overview_latest_file
            overview_latest_file="$(ls -t "$overview_backup_dir" 2>/dev/null | grep -v '.htaccess' | head -n 1)"
            [ -n "$overview_latest_file" ] && overview_last_backup="$overview_backup_dir$overview_latest_file"
        fi

        echo
        echo "Projekt: $overview_project_name"
        echo "  Datenbanken: $overview_db_count"
        echo "  Website-Ordner: ${SOURCE_FILES_DIR:-(nicht konfiguriert)}"
        echo "  Standard-Umfang: ${DEFAULT_SCOPE:-alles}"
        echo "  Letztes Backup: $overview_last_backup"
    done
    echo
    echo "======================================"
    echo
}

# Streamt "<Dateigröße_in_Bytes>\t<Dateipfad>" für alle regulären Dateien unterhalb eines Ordners (portabel GNU/BSD)
function stream_directory_file_sizes() {
    local target_dir="${1%/}"
    [ -z "$target_dir" ] && target_dir="/"
    [ -d "$target_dir" ] || return 1

    local scan_root="${target_dir}/"
    [ "$target_dir" = "/" ] && scan_root="/"

    if find "$target_dir" -maxdepth 0 -printf '' >/dev/null 2>&1; then
        { find "$scan_root" -type f -printf '%s\t%p\n' 2>/dev/null || true; }
    elif stat -f '%z' "$target_dir" >/dev/null 2>&1 && printf '' | xargs -0 echo >/dev/null 2>&1; then
        { find "$scan_root" -type f -print0 2>/dev/null || true; } | { xargs -0 stat -f $'%z\t%N' 2>/dev/null || true; }
    elif stat -c '%s' "$target_dir" >/dev/null 2>&1 && printf '' | xargs -0 echo >/dev/null 2>&1; then
        { find "$scan_root" -type f -print0 2>/dev/null || true; } | { xargs -0 stat -c $'%s\t%n' 2>/dev/null || true; }
    else
        { find "$scan_root" -type f -exec ls -ln {} + 2>/dev/null || true; } | awk '
            NF >= 9 && $5 ~ /^[0-9]+$/ {
                sz = $5
                line = $0
                sub(/^[[:space:]]*/, "", line)
                for (i = 1; i <= 8; i++) {
                    sub(/^[^[:space:]]+[[:space:]]+/, "", line)
                }
                printf "%s\t%s\n", sz, line
            }
        '
    fi
}

# Analysiert einen Ordner in einem einzigen Durchlauf: Gesamtgröße, Ausschlüsse, Bereichs-Cluster,
# Dateityp-Cluster, geclusterter Verzeichnisbaum, Top-Ordner nach direktem Inhalt und Top-Einzeldateien.
# Parameter: $1 = Quellordner, $2 = "true" für JSON-Ausgabe via SIZE_STORAGE_JSON
function analyze_directory_storage() {
    local target_dir="${1%/}"
    local want_json="${2:-false}"
    SIZE_STORAGE_JSON=""

    [ -z "$target_dir" ] && target_dir="/"
    if [ ! -d "$target_dir" ]; then
        echo "  Ordner existiert nicht: '$target_dir'" >&2
        return 1
    fi

    # Belegung auf Datenträger per du -sk ermitteln (portabel auf BSD/macOS und GNU/Linux)
    local disk_kb="0"
    local disk_bytes="0"
    if command -v du >/dev/null 2>&1; then
        disk_kb="$(du -sk "$target_dir" 2>/dev/null | awk 'NR==1 && $1 ~ /^[0-9]+$/ {print $1}')"
        [ -z "$disk_kb" ] && disk_kb="0"
        disk_bytes=$((10#$disk_kb * 1024))
    fi

    # WordPress-Erkennung für gezielte Bereichs-Cluster (Backups, Caches, Uploads, Plugins, Themes, Core)
    local is_wp=0
    local wp_prefix=""
    if [ -d "$target_dir/wp-content" ] || [ -f "$target_dir/wp-config.php" ]; then
        is_wp=1
        wp_prefix=""
    else
        local wp_cfg_cand=""
        wp_cfg_cand="$(find_wp_config_in_path "$target_dir" 2>/dev/null || true)"
        if [ -n "$wp_cfg_cand" ]; then
            local wp_root_cand
            wp_root_cand="$(dirname "$wp_cfg_cand")"
            if [ -d "$wp_root_cand/wp-content" ]; then
                is_wp=1
                if [ "$wp_root_cand" != "$target_dir" ]; then
                    if [ "$target_dir" = "/" ]; then
                        wp_prefix="${wp_root_cand#/}/"
                    else
                        wp_prefix="${wp_root_cand#"${target_dir}"/}/"
                    fi
                fi
            fi
        fi
    fi

    # Ausschlussmuster (SOURCE_FILES_DIR_IGNORE + automatische Selbst-Ausschlüsse) sammeln
    build_self_exclude_patterns "$target_dir"
    local pat_tmp=""
    pat_tmp="$(mktemp 2>/dev/null || mktemp -t 'bkpsize_pat')" || return 1
    chmod 600 "$pat_tmp" 2>/dev/null || true
    register_temp_file "$pat_tmp"

    local p_item=""
    for p_item in ${SOURCE_FILES_DIR_IGNORE[@]+"${SOURCE_FILES_DIR_IGNORE[@]}"} ${SELF_EXCLUDE_PATTERNS[@]+"${SELF_EXCLUDE_PATTERNS[@]}"}; do
        [ -n "$p_item" ] && printf '%s\n' "$p_item" >> "$pat_tmp"
    done
    printf '__BKP_PAT_END__\n' >> "$pat_tmp"

    local tsv_tmp=""
    if [ "$want_json" = "true" ]; then
        tsv_tmp="$(mktemp 2>/dev/null || mktemp -t 'bkpsize_tsv')" || { rm -f "$pat_tmp"; return 1; }
        chmod 600 "$tsv_tmp" 2>/dev/null || true
        register_temp_file "$tsv_tmp"
    fi

    stream_directory_file_sizes "$target_dir" | awk \
        -v base_dir="$target_dir" \
        -v pat_file="$pat_tmp" \
        -v tsv_file="$tsv_tmp" \
        -v is_wp="$is_wp" \
        -v wp_prefix="$wp_prefix" \
        -v disk_bytes="$disk_bytes" \
        -v c_bold="$CLR_BOLD" \
        -v c_cyan="$CLR_CYAN" \
        -v c_yellow="$CLR_YELLOW" \
        -v c_gray="$CLR_GRAY" \
        -v c_reset="$CLR_RESET" '
    function glob_to_ere(pat,    out, i, n, ch) {
        out = "^"
        n = length(pat)
        for (i = 1; i <= n; i++) {
            ch = substr(pat, i, 1)
            if (ch == "*") {
                out = out ".*"
            } else if (ch == "?") {
                out = out "."
            } else if (index("\\.+()|[]{}^$", ch) > 0) {
                out = out "\\" ch
            } else {
                out = out ch
            }
        }
        return out "$"
    }
    function fmt_bytes(b) {
        if (b >= 1073741824) return sprintf("%.2f GB", b / 1073741824)
        if (b >= 1048576)    return sprintf("%.2f MB", b / 1048576)
        if (b >= 1024)       return sprintf("%.2f KB", b / 1024)
        return sprintf("%.0f B", b)
    }
    function pct_str(part, whole) {
        if (whole <= 0) return "  0.0 %"
        return sprintf("%5.1f %%", (part * 100.0) / whole)
    }
    function is_archive_ext(e) {
        return (e == "zip" || e == "tar" || e == "gz" || e == "tgz" || e == "bz2" || e == "xz" || e == "7z" || e == "rar" || e == "wpress" || e == "jpa" || e == "bak" || e == "sql" || e == "dump")
    }
    function is_video_audio_ext(e) {
        return (e == "mp4" || e == "mov" || e == "m4v" || e == "avi" || e == "mkv" || e == "webm" || e == "wmv" || e == "flv" || e == "ogv" || e == "3gp" || e == "mp3" || e == "wav" || e == "flac" || e == "ogg" || e == "aac" || e == "m4a" || e == "wma")
    }
    function is_image_ext(e) {
        return (e == "jpg" || e == "jpeg" || e == "png" || e == "webp" || e == "avif" || e == "gif" || e == "svg" || e == "tif" || e == "tiff" || e == "bmp" || e == "ico" || e == "psd" || e == "heic" || e == "heif" || e == "raw")
    }
    function is_doc_ext(e) {
        return (e == "pdf" || e == "doc" || e == "docx" || e == "xls" || e == "xlsx" || e == "ppt" || e == "pptx" || e == "odt" || e == "ods" || e == "odp" || e == "csv" || e == "rtf" || e == "txt" || e == "md")
    }
    function is_code_ext(e) {
        return (e == "php" || e == "phtml" || e == "js" || e == "mjs" || e == "jsx" || e == "ts" || e == "tsx" || e == "css" || e == "scss" || e == "less" || e == "map" || e == "html" || e == "htm" || e == "json" || e == "xml" || e == "yaml" || e == "yml" || e == "woff" || e == "woff2" || e == "ttf" || e == "otf" || e == "eot" || e == "po" || e == "mo" || e == "pot" || e == "sh")
    }
    function insert_top(sz_arr, name_arr, extra_arr, flag_arr, cur_n, max_n, sz, name, extra, flg,    i) {
        if (cur_n < max_n || sz > sz_arr[cur_n]) {
            if (cur_n < max_n) cur_n++
            i = cur_n
            while (i > 1 && sz > sz_arr[i - 1]) {
                sz_arr[i] = sz_arr[i - 1]
                name_arr[i] = name_arr[i - 1]
                extra_arr[i] = extra_arr[i - 1]
                flag_arr[i] = flag_arr[i - 1]
                i--
            }
            sz_arr[i] = sz
            name_arr[i] = name
            extra_arr[i] = extra
            flag_arr[i] = flg
        }
        return cur_n
    }
    function ignore_tag_dir(rec_files, rec_ig_files) {
        if (rec_files > 0 && rec_ig_files == rec_files) return " [ausgeschlossen]"
        if (rec_ig_files > 0) return " [teilw. ausgeschl.]"
        return ""
    }
    function print_tree(d, indent, depth, min_bytes,    k, i, j, tmp, c, c_list, c_sz, c_lbl, c_cnt, c_tag, c_dir, n_cand, n_show, shown_b, rest_b, rest_c, branch, next_ind) {
        if (tree_lines >= 45 || depth >= 4) return
        k = child_count[d] + 0
        n_cand = 0
        for (i = 1; i <= k; i++) {
            c = children[d, i]
            if (dir_rec_bytes[c] >= min_bytes) {
                n_cand++
                c_list[n_cand] = c
                c_sz[n_cand] = dir_rec_bytes[c]
                c_lbl[n_cand] = c
                c_cnt[n_cand] = dir_rec_files[c]
                c_tag[n_cand] = ignore_tag_dir(dir_rec_files[c], dir_rec_ig_files[c])
                c_dir[n_cand] = 1
            }
        }
        # Direkte Dateien in einem Ordner mit Unterordnern separat sichtbar machen (z. B. wp-content/debug.log)
        if (k > 0 && dir_direct_bytes[d] >= min_bytes) {
            n_cand++
            c_list[n_cand] = ""
            c_sz[n_cand] = dir_direct_bytes[d]
            c_lbl[n_cand] = "<direkte Dateien in " d ">"
            c_cnt[n_cand] = dir_direct_files[d]
            c_tag[n_cand] = ignore_tag_dir(dir_direct_files[d], dir_direct_ig_files[d])
            c_dir[n_cand] = 0
        }
        if (n_cand == 0) return

        for (i = 2; i <= n_cand; i++) {
            for (j = i; j > 1 && c_sz[j] > c_sz[j - 1]; j--) {
                tmp = c_sz[j];   c_sz[j] = c_sz[j - 1];     c_sz[j - 1] = tmp
                tmp = c_list[j]; c_list[j] = c_list[j - 1]; c_list[j - 1] = tmp
                tmp = c_lbl[j];  c_lbl[j] = c_lbl[j - 1];   c_lbl[j - 1] = tmp
                tmp = c_cnt[j];  c_cnt[j] = c_cnt[j - 1];   c_cnt[j - 1] = tmp
                tmp = c_tag[j];  c_tag[j] = c_tag[j - 1];   c_tag[j - 1] = tmp
                tmp = c_dir[j];  c_dir[j] = c_dir[j - 1];   c_dir[j - 1] = tmp
            }
        }

        n_show = (n_cand > 8 ? 8 : n_cand)
        shown_b = 0
        for (i = 1; i <= n_show; i++) shown_b += c_sz[i]
        rest_b = dir_rec_bytes[d] - shown_b
        rest_c = (k + (dir_direct_files[d] > 0 ? 1 : 0)) - n_show

        for (i = 1; i <= n_show; i++) {
            if (tree_lines >= 45) break
            if (i == n_show && (rest_b < min_bytes || rest_c <= 0)) {
                branch = "└── "
                next_ind = indent "    "
            } else {
                branch = "├── "
                next_ind = indent "│   "
            }
            printf "  %s%s%-10s (%s)  %s  [%.0f %s]%s\n", indent, branch, fmt_bytes(c_sz[i]), pct_str(c_sz[i], total_bytes), c_lbl[i], c_cnt[i], (c_cnt[i] == 1 ? "Datei" : "Dateien"), c_tag[i]
            tree_lines++
            if (c_dir[i] == 1 && depth + 1 < 4) {
                print_tree(c_list[i], next_ind, depth + 1, min_bytes)
            }
        }
        if (tree_lines < 45 && rest_b > 0 && rest_b >= min_bytes && rest_c > 0) {
            printf "  %s└── %-10s (%s)  ... (weitere kleinere Ordner / direkte Dateien)\n", indent, fmt_bytes(rest_b), pct_str(rest_b, total_bytes)
            tree_lines++
        }
    }
    BEGIN {
        base_prefix = (base_dir == "/" ? "/" : base_dir "/")
        wp_prefix_l = tolower(wp_prefix)
        total_bytes = 0
        total_files = 0
        ignored_bytes = 0
        ignored_files = 0
        n_ig = 0
        n_dirs = 0
        n_top_files = 0
        unignored_backup_b = 0
        unignored_cache_b = 0
        unignored_log_b = 0
        ignored_backup_b = 0
        ignored_cache_b = 0
        ignored_log_b = 0
    }
    FILENAME == pat_file {
        if ($0 != "" && $0 != "__BKP_PAT_END__") {
            n_ig++
            ig_ere[n_ig] = glob_to_ere($0)
        }
        next
    }
    {
        tab = index($0, "\t")
        if (tab <= 1) next
        sz_str = substr($0, 1, tab - 1)
        if (sz_str !~ /^[0-9]+$/) next
        sz = sz_str + 0
        fullpath = substr($0, tab + 1)
        if (fullpath == "") next

        if (base_dir == "/") {
            rel = fullpath
            gsub(/^\/+/, "", rel)
            clean_full = "/" rel
        } else {
            if (index(fullpath, base_prefix) == 1) {
                rel = substr(fullpath, length(base_prefix) + 1)
            } else if (fullpath == base_dir) {
                rel = "."
            } else {
                rel = fullpath
            }
            gsub(/^\/+/, "", rel)
            clean_full = base_dir "/" rel
        }
        if (rel == "") next

        total_bytes += sz
        total_files++

        is_ig = 0
        for (pi = 1; pi <= n_ig; pi++) {
            if (clean_full ~ ig_ere[pi] || rel ~ ig_ere[pi]) {
                is_ig = 1
                break
            }
        }
        if (is_ig) {
            ignored_bytes += sz
            ignored_files++
        }

        n_parts = split(rel, p_arr, "/")
        fname = p_arr[n_parts]
        if (n_parts > 1) {
            dpath = substr(rel, 1, length(rel) - length(fname) - 1)
            if (dpath == "") dpath = "."
        } else {
            dpath = "."
        }
        lfname = tolower(fname)
        lrel = tolower(rel)

        # Dateiendung & Dateityp-Cluster bestimmen
        ext = ""
        if (lfname == "error_log" || lfname == "php_error.log" || lfname == "debug.log") {
            ext = "log"
        } else if (match(lfname, /\.[^.]+$/)) {
            ext = substr(lfname, RSTART + 1)
        }

        if (ext == "log") {
            ftype = "Logs"
        } else if (is_archive_ext(ext)) {
            ftype = "Archive & Backups"
        } else if (is_video_audio_ext(ext)) {
            ftype = "Videos & Audio"
        } else if (is_image_ext(ext)) {
            ftype = "Bilder & Grafiken"
        } else if (is_doc_ext(ext)) {
            ftype = "Dokumente"
        } else if (is_code_ext(ext)) {
            ftype = "Code, Fonts & Web"
        } else {
            ftype = "Sonstiges"
            oext = (ext == "" ? "(ohne Endung)" : "." ext)
            other_ext_b[oext] += sz
            other_ext_c[oext]++
        }
        ft_bytes[ftype] += sz
        ft_files[ftype]++

        # Bereichs-Cluster (Herkunft) eindeutig zuordnen
        wrel = lrel
        orig_wrel = rel
        in_wp = 0
        if (is_wp == 1) {
            if (wp_prefix == "") {
                in_wp = 1
            } else if (index(lrel, wp_prefix_l) == 1) {
                in_wp = 1
                wrel = substr(lrel, length(wp_prefix_l) + 1)
                orig_wrel = substr(rel, length(wp_prefix) + 1)
            }
        }

        if (is_wp == 1) {
            in_core_or_ext = (index(wrel, "wp-admin/") == 1 || index(wrel, "wp-includes/") == 1 || index(wrel, "wp-content/plugins/") == 1 || index(wrel, "wp-content/themes/") == 1)
            if (in_wp == 1 && ( \
                index(wrel, "wp-content/ai1wm-backups/") == 1 || \
                index(wrel, "wp-content/updraft/") == 1 || \
                index(wrel, "wp-content/wpvividbackups/") == 1 || \
                index(wrel, "wp-content/backups-dup-lite/") == 1 || \
                index(wrel, "wp-content/backups-dup-pro/") == 1 || \
                index(wrel, "wp-content/backwpup") == 1 || \
                index(wrel, "wp-content/backups/") == 1 || \
                index(wrel, "wp-content/backupwordpress-") == 1 || \
                index(wrel, "wp-content/backuply/") == 1 || \
                index(wrel, "wp-content/boldgrid_backup/") == 1 || \
                index(wrel, "wp-content/uploads/backwpup") == 1 || \
                index(wrel, "wp-content/uploads/wp-staging/backups/") == 1 || \
                index(wrel, "wp-content/uploads/wp-clone/") == 1 || \
                index(wrel, "wp-content/uploads/backupbuddy_backups/") == 1 || \
                index(wrel, "wp-content/uploads/pb_backupbuddy/") == 1 || \
                index(wrel, "wp-content/uploads/snapshots/") == 1 || \
                index(wrel, "wp-content/uploads/wp-time-capsule/") == 1 || \
                index(wrel, "wp-content/uploads/backup-guard/") == 1 || \
                index(wrel, "wp-content/plugins/all-in-one-wp-migration/storage/") == 1 || \
                (!in_core_or_ext && (ext == "wpress" || ext == "jpa" || ext == "sql" || ext == "bak" || ext == "dump" || (is_archive_ext(ext) && (index(wrel, "wp-content/uploads/") != 1 || index(wrel, "backup") > 0 || index(wrel, "staging") > 0 || sz >= 10485760)))) \
            )) {
                cl = "Backups & Archive im Webroot"
            } else if (in_wp == 0 && (is_archive_ext(ext) || lrel ~ /(^|\/)[^\/]*backup[^\/]*\//)) {
                cl = "Backups & Archive im Webroot"
            } else if (in_wp == 1 && ( \
                index(wrel, "wp-content/cache/") == 1 || \
                index(wrel, "wp-content/litespeed/") == 1 || \
                index(wrel, "wp-content/et-cache/") == 1 || \
                index(wrel, "wp-content/w3tc") == 1 || \
                index(wrel, "wp-content/wflogs/") == 1 || \
                index(wrel, "wp-content/upgrade/") == 1 || \
                index(wrel, "wp-content/uploads/cache/") == 1 || \
                index(wrel, "wp-content/uploads/borlabs-cache/") == 1 || \
                index(wrel, "wp-content/uploads/bb-plugin/cache/") == 1 || \
                index(wrel, "wp-content/uploads/elementor/css/") == 1 || \
                index(wrel, "wp-content/uploads/elementor/tmp/") == 1 || \
                wrel ~ /(^|\/)(cache|tmp|temp|\.git|\.svn|node_modules)(\/|$)/ \
            )) {
                cl = "Caches & Temporäres"
            } else if (lrel ~ /(^|\/)(cache|tmp|temp|\.git|\.svn|node_modules)(\/|$)/) {
                cl = "Caches & Temporäres"
            } else if (ext == "log" || lfname == "error_log" || lfname == "php_error.log" || wrel ~ /^wp-content\/(uploads\/)?wc-logs\//) {
                cl = "Logs & Fehlerprotokolle"
            } else if (in_wp == 1 && index(wrel, "wp-content/uploads/") == 1) {
                cl = "Medien & Uploads"
                if (ftype == "Bilder & Grafiken" || ftype == "Videos & Audio" || ftype == "Dokumente") {
                    up_sub[ftype] += sz
                    up_sub_c[ftype]++
                } else {
                    up_sub["Sonstige Uploads"] += sz
                    up_sub_c["Sonstige Uploads"]++
                }
            } else if (in_wp == 1 && index(wrel, "wp-content/plugins/") == 1) {
                cl = "Plugins"
                rest_p = substr(orig_wrel, 20)
                sl_pos = index(rest_p, "/")
                pslug = (sl_pos > 1 ? substr(rest_p, 1, sl_pos - 1) : "(einzelne Dateien)")
                plugin_b[pslug] += sz
            } else if (in_wp == 1 && index(wrel, "wp-content/themes/") == 1) {
                cl = "Themes"
                rest_t = substr(orig_wrel, 19)
                sl_pos = index(rest_t, "/")
                tslug = (sl_pos > 1 ? substr(rest_t, 1, sl_pos - 1) : "(einzelne Dateien)")
                theme_b[tslug] += sz
            } else if (in_wp == 1 && ( \
                index(wrel, "wp-admin/") == 1 || \
                index(wrel, "wp-includes/") == 1 || \
                index(wrel, "wp-content/languages/") == 1 || \
                (index(orig_wrel, "/") == 0 && (lfname ~ /^wp-.*\.php$/ || lfname == "index.php" || lfname == "xmlrpc.php" || lfname == "license.txt" || lfname == "readme.html")) \
            )) {
                cl = "WordPress-Core"
            } else {
                cl = "Sonstiges / Eigene Ordner"
            }
        } else {
            if (is_archive_ext(ext) || lrel ~ /(^|\/)[^\/]*backup[^\/]*\//) {
                cl = "Backups & Archive"
            } else if (lrel ~ /(^|\/)(cache|tmp|temp|\.git|\.svn|node_modules|vendor)(\/|$)/) {
                cl = "Caches, VCS & Abhängigkeiten"
            } else if (ext == "log" || lfname == "error_log" || lfname == "php_error.log") {
                cl = "Logs & Fehlerprotokolle"
            } else if (ftype == "Bilder & Grafiken" || ftype == "Videos & Audio") {
                cl = "Medien (Bilder, Videos, Audio)"
            } else if (ftype == "Dokumente") {
                cl = "Dokumente"
            } else if (ftype == "Code, Fonts & Web") {
                cl = "Code, Fonts & Web"
            } else {
                cl = "Sonstiges"
            }
        }
        cl_bytes[cl] += sz
        cl_files[cl]++

        if (cl == "Backups & Archive im Webroot" || cl == "Backups & Archive") {
            if (is_ig) ignored_backup_b += sz; else unignored_backup_b += sz
        } else if (cl == "Caches & Temporäres" || cl == "Caches, VCS & Abhängigkeiten") {
            if (is_ig) ignored_cache_b += sz; else unignored_cache_b += sz
        } else if (cl == "Logs & Fehlerprotokolle") {
            if (is_ig) ignored_log_b += sz; else unignored_log_b += sz
        }

        # Ordner-Statistiken (direkt und rekursiv) aufbauen
        dir_direct_bytes[dpath] += sz
        dir_direct_files[dpath]++
        if (is_ig) dir_direct_ig_files[dpath]++

        cur = dpath
        while (1) {
            if (!(cur in dir_seen)) {
                dir_seen[cur] = 1
                n_dirs++
                dir_list[n_dirs] = cur
            }
            dir_rec_bytes[cur] += sz
            dir_rec_files[cur]++
            if (is_ig) dir_rec_ig_files[cur]++
            if (cur == ".") break
            if (match(cur, /\/[^\/]*$/)) {
                parent = substr(cur, 1, RSTART - 1)
                if (parent == "") parent = "."
            } else {
                parent = "."
            }
            if (!((parent SUBSEP cur) in child_seen)) {
                child_seen[parent, cur] = 1
                child_count[parent]++
                children[parent, child_count[parent]] = cur
            }
            cur = parent
        }

        # Top-15 größte Einzeldateien mitführen
        n_top_files = insert_top(top_f_sz, top_f_path, top_f_extra, top_f_ig, n_top_files, 15, sz, rel, "", is_ig)
    }
    END {
        eff_bytes = total_bytes - ignored_bytes
        eff_files = total_files - ignored_files

        printf "  %sGesamtgröße (Dateien):%s   %s (%.0f Dateien in %.0f Ordnern)\n", c_bold, c_reset, fmt_bytes(total_bytes), total_files, n_dirs
        if (disk_bytes > 0) {
            printf "  Belegung (du -sk):       %s\n", fmt_bytes(disk_bytes)
        }
        if (n_ig > 0 || ignored_files > 0) {
            printf "  Durch Ausschlüsse ign.:  %s (%s, %.0f Dateien)\n", fmt_bytes(ignored_bytes), pct_str(ignored_bytes, total_bytes), ignored_files
            printf "  %sEffektiv zu sichern:%s     %s (%s, %.0f Dateien)\n", c_bold, c_reset, fmt_bytes(eff_bytes), pct_str(eff_bytes, total_bytes), eff_files
        }

        if (total_files == 0) {
            print "  (Ordner ist leer oder enthält keine lesbaren regulären Dateien.)"
            if (tsv_file != "") {
                printf "SUMMARY\t0\t0\t0\t%.0f\t0\t0\t0\n", disk_bytes > tsv_file
                close(tsv_file)
            }
            exit 0
        }

        # 1. Bereichs-Cluster sortiert ausgeben
        n_cl = 0
        for (cl_k in cl_bytes) {
            n_cl++
            cl_s_sz[n_cl] = cl_bytes[cl_k]
            cl_s_nm[n_cl] = cl_k
            cl_s_cnt[n_cl] = cl_files[cl_k]
        }
        for (i = 2; i <= n_cl; i++) {
            for (j = i; j > 1 && cl_s_sz[j] > cl_s_sz[j - 1]; j--) {
                t = cl_s_sz[j];  cl_s_sz[j] = cl_s_sz[j - 1];   cl_s_sz[j - 1] = t
                t = cl_s_nm[j];  cl_s_nm[j] = cl_s_nm[j - 1];   cl_s_nm[j - 1] = t
                t = cl_s_cnt[j]; cl_s_cnt[j] = cl_s_cnt[j - 1]; cl_s_cnt[j - 1] = t
            }
        }

        print ""
        printf "  %s--- Cluster nach Bereich (Herkunft, Summe = 100 %%) ---%s\n", c_cyan, c_reset
        for (i = 1; i <= n_cl; i++) {
            avg_b = (cl_s_cnt[i] > 0 ? cl_s_sz[i] / cl_s_cnt[i] : 0)
            printf "  %-30s %10s (%s) | %8.0f Dateien | Ø %s\n", cl_s_nm[i], fmt_bytes(cl_s_sz[i]), pct_str(cl_s_sz[i], total_bytes), cl_s_cnt[i], fmt_bytes(avg_b)
            if (cl_s_nm[i] == "Medien & Uploads") {
                # Unteraufschlüsselung für Uploads
                n_us = 0
                for (uk in up_sub) {
                    n_us++
                    us_sz[n_us] = up_sub[uk]
                    us_nm[n_us] = uk
                    us_cn[n_us] = up_sub_c[uk]
                }
                for (ui = 2; ui <= n_us; ui++) {
                    for (uj = ui; uj > 1 && us_sz[uj] > us_sz[uj - 1]; uj--) {
                        t = us_sz[uj]; us_sz[uj] = us_sz[uj - 1]; us_sz[uj - 1] = t
                        t = us_nm[uj]; us_nm[uj] = us_nm[uj - 1]; us_nm[uj - 1] = t
                        t = us_cn[uj]; us_cn[uj] = us_cn[uj - 1]; us_cn[uj - 1] = t
                    }
                }
                for (ui = 1; ui <= n_us; ui++) {
                    printf "    davon %-22s %10s (%s) | %8.0f Dateien\n", us_nm[ui], fmt_bytes(us_sz[ui]), pct_str(us_sz[ui], total_bytes), us_cn[ui]
                }
            } else if (cl_s_nm[i] == "Plugins") {
                n_pl = 0
                for (pk in plugin_b) {
                    n_pl = insert_top(tp_sz, tp_nm, tp_ex, tp_fg, n_pl, 5, plugin_b[pk], pk, "", 0)
                }
                if (n_pl > 0) {
                    pl_line = ""
                    for (pi = 1; pi <= n_pl; pi++) {
                        pl_line = pl_line (pi > 1 ? ", " : "") tp_nm[pi] " (" fmt_bytes(tp_sz[pi]) ")"
                    }
                    printf "    Top-Plugins: %s\n", pl_line
                }
            } else if (cl_s_nm[i] == "Themes") {
                n_th = 0
                for (tk in theme_b) {
                    n_th = insert_top(tt_sz, tt_nm, tt_ex, tt_fg, n_th, 3, theme_b[tk], tk, "", 0)
                }
                if (n_th > 0) {
                    th_line = ""
                    for (ti = 1; ti <= n_th; ti++) {
                        th_line = th_line (ti > 1 ? ", " : "") tt_nm[ti] " (" fmt_bytes(tt_sz[ti]) ")"
                    }
                    printf "    Top-Themes:  %s\n", th_line
                }
            }
        }

        # 2. Dateityp-Cluster sortiert ausgeben
        n_ft = 0
        for (fk in ft_bytes) {
            n_ft++
            ft_s_sz[n_ft] = ft_bytes[fk]
            ft_s_nm[n_ft] = fk
            ft_s_cn[n_ft] = ft_files[fk]
        }
        for (i = 2; i <= n_ft; i++) {
            for (j = i; j > 1 && ft_s_sz[j] > ft_s_sz[j - 1]; j--) {
                t = ft_s_sz[j]; ft_s_sz[j] = ft_s_sz[j - 1]; ft_s_sz[j - 1] = t
                t = ft_s_nm[j]; ft_s_nm[j] = ft_s_nm[j - 1]; ft_s_nm[j - 1] = t
                t = ft_s_cn[j]; ft_s_cn[j] = ft_s_cn[j - 1]; ft_s_cn[j - 1] = t
            }
        }

        # Top-3 sonstige Endungen bestimmen
        n_oe = 0
        for (ok in other_ext_b) {
            n_oe = insert_top(toe_sz, toe_nm, toe_ex, toe_fg, n_oe, 3, other_ext_b[ok], ok, "", 0)
        }
        oe_note = ""
        if (n_oe > 0) {
            oe_note = " (u.a. "
            for (oi = 1; oi <= n_oe; oi++) {
                oe_note = oe_note (oi > 1 ? ", " : "") toe_nm[oi]
            }
            oe_note = oe_note ")"
        }

        print ""
        printf "  %s--- Cluster nach Dateityp (Summe = 100 %%) ---%s\n", c_cyan, c_reset
        for (i = 1; i <= n_ft; i++) {
            avg_b = (ft_s_cn[i] > 0 ? ft_s_sz[i] / ft_s_cn[i] : 0)
            note = (ft_s_nm[i] == "Sonstiges" ? oe_note : "")
            printf "  %-30s %10s (%s) | %8.0f Dateien | Ø %s%s\n", ft_s_nm[i], fmt_bytes(ft_s_sz[i]), pct_str(ft_s_sz[i], total_bytes), ft_s_cn[i], fmt_bytes(avg_b), note
        }

        # 3. Geclusterter Verzeichnisbaum (ab 1 % der Gesamtgröße, bis Tiefe 4)
        print ""
        printf "  %s--- Größte Ordner (geclustert, Verzeichnisbaum ab 1 %% Anteil) ---%s\n", c_cyan, c_reset
        printf "  %-10s (%s)  .  [%.0f %s]%s\n", fmt_bytes(total_bytes), pct_str(total_bytes, total_bytes), total_files, (total_files == 1 ? "Datei" : "Dateien"), ignore_tag_dir(total_files, ignored_files)
        tree_lines = 1
        min_tree_bytes = total_bytes * 0.01
        print_tree(".", "", 0, min_tree_bytes)

        # 4. Top-15 Ordner nach direktem Inhalt (ohne Doppelzählung)
        n_td = 0
        for (i = 1; i <= n_dirs; i++) {
            d = dir_list[i]
            db = dir_direct_bytes[d] + 0
            if (db > 0) {
                n_td = insert_top(td_sz, td_nm, td_cnt, td_tag, n_td, 15, db, d, dir_direct_files[d] + 0, ignore_tag_dir(dir_direct_files[d] + 0, dir_direct_ig_files[d] + 0))
            }
        }
        if (n_td > 0) {
            print ""
            printf "  %s--- Top %d Ordner nach direktem Inhalt (ohne Doppelzählung) ---%s\n", c_cyan, n_td, c_reset
            for (i = 1; i <= n_td; i++) {
                printf "  %2d. %10s (%s)  [%7.0f Dateien]%-21s %s\n", i, fmt_bytes(td_sz[i]), pct_str(td_sz[i], total_bytes), td_cnt[i], td_tag[i], td_nm[i]
            }
        }

        # 5. Top-15 größte Einzeldateien
        if (n_top_files > 0) {
            print ""
            printf "  %s--- Top %d größte Einzeldateien ---%s\n", c_cyan, n_top_files, c_reset
            for (i = 1; i <= n_top_files; i++) {
                ig_lbl = (top_f_ig[i] == 1 ? "[ausgeschlossen]" : "")
                printf "  %2d. %10s (%s)  %-17s %s\n", i, fmt_bytes(top_f_sz[i]), pct_str(top_f_sz[i], total_bytes), ig_lbl, top_f_path[i]
            }
        }

        # 6. Konkrete Hinweise zu nicht ausgeschlossenen Speicherfressern
        if (unignored_backup_b >= 10485760 || unignored_cache_b >= 20971520 || unignored_log_b >= 5242880) {
            print ""
            printf "  %sHinweis (Sparpotenzial für Datei-Backups):%s\n", c_yellow, c_reset
            if (unignored_backup_b >= 10485760) {
                printf "    - %s in Backup-/Archiv-Dateien im Webroot werden aktuell MITGESICHERT.\n", fmt_bytes(unignored_backup_b)
            }
            if (unignored_cache_b >= 20971520) {
                printf "    - %s in Cache-/Temporär-Ordnern werden aktuell MITGESICHERT.\n", fmt_bytes(unignored_cache_b)
            }
            if (unignored_log_b >= 5242880) {
                printf "    - %s in Log-Dateien werden aktuell MITGESICHERT.\n", fmt_bytes(unignored_log_b)
            }
            print "    -> Prüfen Sie SOURCE_FILES_DIR_IGNORE in der Projektdatei (.env.<projekt>)."
        }

        if (tsv_file != "") {
            printf "SUMMARY\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\t%.0f\n", total_bytes, total_files, n_dirs, disk_bytes, ignored_bytes, ignored_files, eff_bytes > tsv_file
            for (i = 1; i <= n_cl; i++) {
                printf "CLUSTER\t%s\t%.0f\t%.0f\n", cl_s_nm[i], cl_s_sz[i], cl_s_cnt[i] > tsv_file
            }
            for (i = 1; i <= n_ft; i++) {
                printf "FILETYPE\t%s\t%.0f\t%.0f\n", ft_s_nm[i], ft_s_sz[i], ft_s_cn[i] > tsv_file
            }
            for (i = 1; i <= n_td; i++) {
                printf "TOP_DIR\t%s\t%.0f\t%.0f\t%s\n", td_nm[i], td_sz[i], td_cnt[i], td_tag[i] > tsv_file
            }
            for (i = 1; i <= n_top_files; i++) {
                printf "TOP_FILE\t%s\t%.0f\t%d\n", top_f_path[i], top_f_sz[i], top_f_ig[i] > tsv_file
            }
            close(tsv_file)
        }
    }
    ' "$pat_tmp" -

    if [ "$want_json" = "true" ] && [ -f "$tsv_tmp" ]; then
        local j_tot_b=0 j_tot_f=0 j_tot_d=0 j_disk_b=0 j_ig_b=0 j_ig_f=0 j_eff_b=0
        local j_clusters="" j_ftypes="" j_top_dirs="" j_top_files=""
        local rec_type="" f1="" f2="" f3="" f4="" f5="" f6="" f7=""
        while IFS=$'\t' read -r rec_type f1 f2 f3 f4 f5 f6 f7; do
            case "$rec_type" in
                SUMMARY)
                    j_tot_b="${f1:-0}"; j_tot_f="${f2:-0}"; j_tot_d="${f3:-0}"
                    j_disk_b="${f4:-0}"; j_ig_b="${f5:-0}"; j_ig_f="${f6:-0}"; j_eff_b="${f7:-0}"
                    ;;
                CLUSTER)
                    [ -n "$j_clusters" ] && j_clusters+=", "
                    j_clusters+="{\"name\": \"$(json_escape "$f1")\", \"bytes\": ${f2:-0}, \"files\": ${f3:-0}}"
                    ;;
                FILETYPE)
                    [ -n "$j_ftypes" ] && j_ftypes+=", "
                    j_ftypes+="{\"name\": \"$(json_escape "$f1")\", \"bytes\": ${f2:-0}, \"files\": ${f3:-0}}"
                    ;;
                TOP_DIR)
                    [ -n "$j_top_dirs" ] && j_top_dirs+=", "
                    local dir_ig="false"
                    [ "$f4" = " [ausgeschlossen]" ] && dir_ig="true"
                    j_top_dirs+="{\"path\": \"$(json_escape "$f1")\", \"direct_bytes\": ${f2:-0}, \"direct_files\": ${f3:-0}, \"ignored\": $dir_ig}"
                    ;;
                TOP_FILE)
                    [ -n "$j_top_files" ] && j_top_files+=", "
                    local file_ig="false"
                    [ "${f3:-0}" = "1" ] && file_ig="true"
                    j_top_files+="{\"path\": \"$(json_escape "$f1")\", \"bytes\": ${f2:-0}, \"ignored\": $file_ig}"
                    ;;
            esac
        done < "$tsv_tmp"

        SIZE_STORAGE_JSON="{\"source_dir\": \"$(json_escape "$target_dir")\", \"total_bytes\": $j_tot_b, \"total_files\": $j_tot_f, \"total_dirs\": $j_tot_d, \"disk_usage_bytes\": $j_disk_b, \"ignored_bytes\": $j_ig_b, \"ignored_files\": $j_ig_f, \"effective_bytes\": $j_eff_b, \"clusters\": [$j_clusters], \"file_types\": [$j_ftypes], \"top_direct_dirs\": [$j_top_dirs], \"top_files\": [$j_top_files]}"
    fi

    rm -f "$pat_tmp" 2>/dev/null || true
    [ -n "$tsv_tmp" ] && rm -f "$tsv_tmp" 2>/dev/null || true
    return 0
}

# Zeigt die Größe des Website-Ordners (inkl. Clustering) sowie der bisherigen Backups eines Projekts an
# Optionaler Parameter $1: Pfad zu einer .env-Datei (ohne Parameter: interaktive Auswahl)
function show_project_data_size() {
    local explicit_env_file="${1:-}"
    local target_env_files=()

    if [ -n "$explicit_env_file" ]; then
        target_env_files=("$explicit_env_file")
    else
        if [ "${#env_files[@]}" -eq 0 ]; then
            echo "Keine Projekt-Konfiguration (.env.<projektname>) gefunden." >&2
            return 1
        elif [ "${#env_files[@]}" -eq 1 ]; then
            target_env_files=("${env_files[0]}")
        else
            echo "======================================"
            echo "Für welches Projekt soll die Datengröße angezeigt werden?"
            local size_index=1
            local existing_env_file
            for existing_env_file in "${env_files[@]}"; do
                echo "  $size_index) $(project_name_from_env_file "$existing_env_file")"
                size_index=$((size_index + 1))
            done
            echo "  a) alle Projekte"
            echo "======================================"
            read -rp "Projekt auswählen (Nummer oder 'a' für alle): " size_choice
            if [ "$size_choice" == "a" ]; then
                target_env_files=("${env_files[@]}")
            elif is_valid_project_selection "$size_choice" "${#env_files[@]}"; then
                target_env_files=("${env_files[$((10#$size_choice - 1))]}")
            else
                echo "Ungültige Auswahl." >&2
                return 1
            fi
        fi
    fi

    local size_env_file
    for size_env_file in "${target_env_files[@]}"; do
        if [ -z "$size_env_file" ] || [ ! -f "$size_env_file" ]; then
            echo "Projektdatei nicht gefunden." >&2
            continue
        fi

        local size_project_name
        size_project_name="$(project_name_from_env_file "$size_env_file")"

        reset_project_config_variables
        # shellcheck source=/dev/null
        source "$size_env_file"

        echo
        echo "========================================================================"
        echo "Datengröße & Speicher-Cluster für Projekt '$size_project_name'"
        echo "========================================================================"

        local storage_json="null"
        if [ -n "$SOURCE_FILES_DIR" ] && [ -d "$SOURCE_FILES_DIR" ]; then
            echo "Website-Ordner ($SOURCE_FILES_DIR):"
            analyze_directory_storage "$SOURCE_FILES_DIR" "$cli_json"
            [ -n "$SIZE_STORAGE_JSON" ] && storage_json="$SIZE_STORAGE_JSON"
        else
            echo "Website-Ordner ist nicht konfiguriert oder existiert nicht (${SOURCE_FILES_DIR:-keiner})."
        fi

        local size_basis="${PROJEKT_BASIS_DATEINAME:-$size_project_name}"
        local size_backup_dir="$basename/$size_basis/"
        local bkp_bytes=0
        local bkp_count=0
        local bkp_db_bytes=0
        local bkp_db_count=0
        local bkp_files_bytes=0
        local bkp_files_count=0
        local bkp_defect_count=0

        echo
        if [ -d "$size_backup_dir" ]; then
            local bf="" bfname="" bsz=0
            for bf in "$size_backup_dir"*; do
                [ -f "$bf" ] || continue
                bfname="$(basename "$bf")"
                [ "$bfname" = ".htaccess" ] && continue
                bsz="$(get_file_size_bytes "$bf")"
                if [[ "$bfname" == *.defekt ]]; then
                    bkp_defect_count=$((bkp_defect_count + 1))
                elif parse_backup_filename "$bfname" "$size_basis"; then
                    bkp_count=$((bkp_count + 1))
                    bkp_bytes=$((bkp_bytes + bsz))
                    if [ "$PARSED_BACKUP_TYPE" = "db" ]; then
                        bkp_db_count=$((bkp_db_count + 1))
                        bkp_db_bytes=$((bkp_db_bytes + bsz))
                    elif [ "$PARSED_BACKUP_TYPE" = "files" ]; then
                        bkp_files_count=$((bkp_files_count + 1))
                        bkp_files_bytes=$((bkp_files_bytes + bsz))
                    fi
                else
                    bkp_count=$((bkp_count + 1))
                    bkp_bytes=$((bkp_bytes + bsz))
                fi
            done
            local bkp_du_h=""
            bkp_du_h="$(du -sh "$size_backup_dir" 2>/dev/null | awk '{print $1}')"
            echo "Bisherige Backups ($size_backup_dir):"
            echo "  Gesamt: $(format_bytes_human "$bkp_bytes") ($bkp_count Dateien${bkp_du_h:+, Belegung: $bkp_du_h})"
            if [ "$bkp_db_count" -gt 0 ] || [ "$bkp_files_count" -gt 0 ]; then
                echo "    - Datenbank-Backups: $(format_bytes_human "$bkp_db_bytes") ($bkp_db_count Dateien)"
                echo "    - Datei-Archive:     $(format_bytes_human "$bkp_files_bytes") ($bkp_files_count Dateien)"
            fi
            [ "$bkp_defect_count" -gt 0 ] && echo "    - Defekt markiert:   $bkp_defect_count Datei(en) (.defekt)"
        else
            echo "Bisherige Backups ($size_backup_dir): keine lokalen Backups vorhanden."
        fi
        echo "========================================================================"
        echo

        if [ "$cli_json" = "true" ] && [ "${SIZE_COLLECT_JSON:-false}" = "true" ]; then
            SIZE_JSON_RESULTS+=("{\"project\": \"$(json_escape "$size_project_name")\", \"source\": $storage_json, \"backups\": {\"dir\": \"$(json_escape "$size_backup_dir")\", \"total_bytes\": $bkp_bytes, \"files\": $bkp_count, \"db_bytes\": $bkp_db_bytes, \"db_files\": $bkp_db_count, \"archive_bytes\": $bkp_files_bytes, \"archive_files\": $bkp_files_count, \"defect_files\": $bkp_defect_count}}")
        fi
    done
}

# Führt umfassende Pre-Backup & Sicherheitsprüfungen für ein Projekt durch
# Prüft WordPress Debug-Status, Debug-Logs, PHP-Logs, Upload-Sicherheit/Webshells und DB-Erreichbarkeit
# Höchstens so viele PHP-Dateien aus dem Upload-Ordner werden einzeln geprüft
UPLOADS_PHP_GRENZE=3000

# Stuft jede PHP-Datei im Upload-Ordner ein und schreibt die vollständige Liste in eine Datei.
# PHP-Dateien unter uploads sind nicht von sich aus Schadcode: Manche Plugins legen dort Cache- oder
# Regeldateien ab. Die Prüfung ist kein Malware-Scanner; sie macht Ungewöhnliches sichtbar und sortiert es.
#
# Stufen (eine Zeile je Datei: STUFE<Tab>Pfad relativ zum Upload-Ordner<Tab>Begründung):
#   AUFFAELLIG   Der Inhalt führt Eingaben aus oder entschlüsselt Code zur Laufzeit. Gilt für JEDE Datei,
#                auch für solche an einem "erwarteten" Ort, damit sich dort nichts verstecken kann.
#   ERWARTET     Von einem bekannten Plugin erzeugt, erkannt an Pfad UND Inhalt.
#   UNBEKANNT    Alles andere.
#   PLATZHALTER  Kleine index.php ("Silence is golden"); wird nur gezählt.
#   $1: Upload-Ordner   $2: Zieldatei für die Liste
# Ergebnis in: UPLOADS_PHP_AUFFAELLIG, UPLOADS_PHP_UNBEKANNT, UPLOADS_PHP_ERWARTET, UPLOADS_PHP_ERWARTET_TEXT,
#              UPLOADS_PHP_PLATZHALTER, UPLOADS_PHP_ABGESCHNITTEN
function uploads_php_pruefen() {
    local uploads_dir="${1%/}"
    local liste="$2"
    UPLOADS_PHP_AUFFAELLIG=0
    UPLOADS_PHP_UNBEKANNT=0
    UPLOADS_PHP_ERWARTET=0
    UPLOADS_PHP_ERWARTET_TEXT=""
    UPLOADS_PHP_PLATZHALTER=0
    UPLOADS_PHP_ABGESCHNITTEN="false"
    local erwartet_wpml=0 erwartet_aios=0

    : > "$liste" 2>/dev/null || liste="/dev/null"

    local gefunden=""
    gefunden="$(find "$uploads_dir" -type f \( -name "*.php" -o -name "*.phtml" -o -name "*.php5" -o -name "*.php7" -o -name "*.phps" -o -name "*.phar" -o -name "*.suspected" \) 2>/dev/null | LC_ALL=C sort)"
    [ -n "$gefunden" ] || return 0

    # Starke Anzeichen: Eingaben werden ausgeführt, oder Code wird zur Laufzeit entschlüsselt und ausgeführt
    local muster_eingabe='(eval|assert|system|exec|shell_exec|passthru|popen|proc_open|create_function)[[:space:]]*\([^;]*\$_(POST|GET|REQUEST|COOKIE|SERVER|FILES)'
    local muster_entschluesseln='(eval|assert|create_function)[[:space:]]*\([^;]*(base64_decode|gzinflate|gzuncompress|str_rot13|strrev)[[:space:]]*\('
    # Schwächere Aufrufe: In einer reinen Daten- oder Platzhalterdatei haben sie nichts verloren
    local muster_aufrufe='(eval|assert|base64_decode|gzinflate|system|exec|shell_exec|passthru|\$_POST|\$_GET|\$_REQUEST|\$_COOKIE|file_get_contents|curl_exec|include|require)'

    local anzahl=0 f rel name_klein groesse stufe grund
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        anzahl=$((anzahl + 1))
        if [ "$anzahl" -gt "$UPLOADS_PHP_GRENZE" ]; then
            UPLOADS_PHP_ABGESCHNITTEN="true"
            break
        fi
        rel="${f#"$uploads_dir"/}"
        name_klein="$(basename "$f" | tr '[:upper:]' '[:lower:]')"
        stufe="UNBEKANNT"
        grund="keinem bekannten Plugin zugeordnet"

        if LC_ALL=C grep -Eiq "$muster_eingabe" "$f" 2>/dev/null; then
            stufe="AUFFAELLIG"
            grund="führt Eingaben aus der Anfrage aus"
        elif LC_ALL=C grep -Eiq "$muster_entschluesseln" "$f" 2>/dev/null; then
            stufe="AUFFAELLIG"
            grund="entschlüsselt Code zur Laufzeit und führt ihn aus"
        elif [ "$name_klein" = "index.php" ]; then
            groesse=$(get_file_size_bytes "$f")
            if [ "$groesse" -le 350 ] && ! LC_ALL=C grep -Eiq "$muster_aufrufe" "$f" 2>/dev/null; then
                stufe="PLATZHALTER"
                grund="leere index.php"
            fi
        elif [[ "$rel" =~ ^cache/wpml/twig/[0-9a-f]{2}/[0-9a-f]{64}\.php$ ]] && LC_ALL=C grep -Eq 'class __TwigTemplate_[0-9a-f]{32,}' "$f" 2>/dev/null; then
            stufe="ERWARTET"
            grund="Vorlagen-Cache von WPML"
            erwartet_wpml=$((erwartet_wpml + 1))
        elif [ "$rel" = "aios/firewall-rules/settings.php" ] && ! LC_ALL=C grep -Eiq "$muster_aufrufe" "$f" 2>/dev/null; then
            stufe="ERWARTET"
            grund="Firewall-Regeln von All-In-One Security"
            erwartet_aios=$((erwartet_aios + 1))
        fi

        case "$stufe" in
            AUFFAELLIG) UPLOADS_PHP_AUFFAELLIG=$((UPLOADS_PHP_AUFFAELLIG + 1)) ;;
            UNBEKANNT) UPLOADS_PHP_UNBEKANNT=$((UPLOADS_PHP_UNBEKANNT + 1)) ;;
            ERWARTET) UPLOADS_PHP_ERWARTET=$((UPLOADS_PHP_ERWARTET + 1)) ;;
            PLATZHALTER) UPLOADS_PHP_PLATZHALTER=$((UPLOADS_PHP_PLATZHALTER + 1)) ;;
        esac
        printf '%s\t%s\t%s\n' "$stufe" "$rel" "$grund" >> "$liste"
    done <<< "$gefunden"

    local teile=()
    [ "$erwartet_wpml" -gt 0 ] && teile+=("WPML-Cache: $erwartet_wpml")
    [ "$erwartet_aios" -gt 0 ] && teile+=("All-In-One Security: $erwartet_aios")
    local IFS_ALT="$IFS"
    IFS=','
    UPLOADS_PHP_ERWARTET_TEXT="${teile[*]}"
    IFS="$IFS_ALT"
    UPLOADS_PHP_ERWARTET_TEXT="${UPLOADS_PHP_ERWARTET_TEXT//,/, }"
    return 0
}

# Gibt die Zeilen einer Stufe aus der Liste von uploads_php_pruefen aus (höchstens 25, der Rest steht in der Liste).
#   $1: Listen-Datei   $2: Stufe   $3: Log-Datei (optional)
function uploads_php_zeilen_ausgeben() {
    local liste="$1"
    local stufe="$2"
    local log_target="${3:-}"
    local zeile_stufe rel grund gezeigt=0 gesamt=0
    while IFS=$'\t' read -r zeile_stufe rel grund; do
        [ "$zeile_stufe" = "$stufe" ] || continue
        gesamt=$((gesamt + 1))
        [ "$gesamt" -le 25 ] || continue
        gezeigt=$((gezeigt + 1))
        printf '               - %s (%s)\n' "$rel" "$grund"
        if [ -n "$log_target" ] && [ -f "$log_target" ]; then
            printf '               - %s (%s)\n' "$rel" "$grund" >> "$log_target"
        fi
    done < "$liste"
    if [ "$gesamt" -gt "$gezeigt" ]; then
        printf '               ... und %d weitere, siehe %s\n' "$((gesamt - gezeigt))" "$liste"
        if [ -n "$log_target" ] && [ -f "$log_target" ]; then
            printf '               ... und %d weitere, siehe %s\n' "$((gesamt - gezeigt))" "$liste" >> "$log_target"
        fi
    fi
}

function run_pre_backup_checks() {
    local project_env_file="$1"
    local log_target="${2:-}"
    local p_name
    p_name="$(project_name_from_env_file "$project_env_file")"

    reset_project_config_variables
    # shellcheck source=/dev/null
    source "$project_env_file"

    local p_basis="${PROJEKT_BASIS_DATEINAME:-$p_name}"
    local p_src="$SOURCE_FILES_DIR"

    local check_ok_count=0
    local check_warn_count=0
    local check_alert_count=0

    echo
    echo "=================================================="
    echo "Pre-Backup & System-Status Check: '$p_name'"
    echo "=================================================="
    if [ -n "$log_target" ] && [ -f "$log_target" ]; then
        echo >> "$log_target"
        echo "==================================================" >> "$log_target"
        echo "Pre-Backup & System-Status Check: '$p_name'" >> "$log_target"
        echo "==================================================" >> "$log_target"
    fi

    # 1. Festplattenspeicher-Prüfung
    if command -v df >/dev/null 2>&1; then
        local available_kb
        available_kb=$(df -Pk "$basename" 2>/dev/null | awk 'NR==2 {print $4}')
        if [ -n "$available_kb" ] && [ "$available_kb" -eq "$available_kb" ] 2>/dev/null; then
            local avail_mb=$((available_kb / 1024))
            if [ "$avail_mb" -lt 500 ]; then
                log_check_item "ALERT" "Speicherplatz kritisch: nur noch ${avail_mb} MB frei auf Ziellaufwerk!" "$log_target" "Festplatte könnte während der Sicherung volllaufen."
                check_alert_count=$((check_alert_count + 1))
            elif [ "$avail_mb" -lt 2048 ]; then
                log_check_item "WARN" "Speicherplatz knapp: ${avail_mb} MB frei auf Ziellaufwerk." "$log_target" "Ausreichend für kleine Backups, bei großen Medienordnern überwachen."
                check_warn_count=$((check_warn_count + 1))
            else
                local avail_gb
                avail_gb=$(awk "BEGIN {printf \"%.1f\", $avail_mb/1024}")
                log_check_item "OK" "Festplattenspeicher ausreichend (${avail_gb} GB frei auf Ziellaufwerk)" "$log_target"
                check_ok_count=$((check_ok_count + 1))
            fi
        fi
    fi

    # 2. Website-Quellordner Prüfung
    if [ -n "$p_src" ]; then
        if [ ! -d "$p_src" ]; then
            log_check_item "ALERT" "Website-Quellordner nicht gefunden: '$p_src'" "$log_target" "Pfad in .env.$p_name existiert nicht."
            check_alert_count=$((check_alert_count + 1))
        elif [ ! -r "$p_src" ]; then
            log_check_item "ALERT" "Website-Quellordner nicht lesbar (fehlende Dateirechte): '$p_src'" "$log_target"
            check_alert_count=$((check_alert_count + 1))
        else
            log_check_item "OK" "Website-Quellordner existiert und ist lesbar: '$p_src'" "$log_target"
            check_ok_count=$((check_ok_count + 1))
        fi
    fi

    # 3. WordPress-Prüfung (falls WordPress vorhanden)
    local wp_config_candidate=""
    if [ -n "$p_src" ] && [ -d "$p_src" ]; then
        wp_config_candidate="$(find_wp_config_in_path "$p_src" 2>/dev/null || true)"
    fi

    if [ -n "$wp_config_candidate" ] && [ -f "$wp_config_candidate" ]; then
        parse_wp_config_file "$wp_config_candidate"
        local wp_root_dir
        wp_root_dir="$(dirname "$wp_config_candidate")"
        [ ! -d "$wp_root_dir/wp-content" ] && [ -d "$p_src/wp-content" ] && wp_root_dir="$p_src"

        # WordPress Version
        local wp_version_file="$wp_root_dir/wp-includes/version.php"
        local wp_ver=""
        if [ -f "$wp_version_file" ]; then
            wp_ver=$(sed -n "s/^[[:space:]]*\$wp_version[[:space:]]*=[[:space:]]*['\"]\([^'\"]*\)['\"].*/\1/p" "$wp_version_file" 2>/dev/null | head -n 1)
        fi
        log_check_item "INFO" "WordPress erkannt in '$wp_root_dir'${wp_ver:+ (Version: $wp_ver)}" "$log_target"

        # a) WP_DEBUG
        local is_debug="${WP_PARSED_DEBUG:-false}"
        if [ "$is_debug" == "true" ] || [ "$is_debug" == "1" ]; then
            log_check_item "WARN" "WP_DEBUG ist in '$wp_config_candidate' AKTIVIERT (nicht empfohlen für den Produktivbetrieb)" "$log_target" "Vor Updates und im laufenden Betrieb deaktivieren, um Log-Überlauf zu vermeiden."
            check_warn_count=$((check_warn_count + 1))
        else
            log_check_item "OK" "WP_DEBUG ist in '$wp_config_candidate' deaktiviert (Produktionsmodus aktiv)" "$log_target"
            check_ok_count=$((check_ok_count + 1))
        fi

        # b) WP_DEBUG_DISPLAY
        local is_display="${WP_PARSED_DEBUG_DISPLAY:-false}"
        if [ "$is_display" == "true" ] || [ "$is_display" == "1" ]; then
            log_check_item "ALERT" "WP_DEBUG_DISPLAY ist in '$wp_config_candidate' AKTIVIERT!" "$log_target" "PHP-Fehlermeldungen und interne Pfade werden öffentlich im Browser für Besucher angezeigt!"
            check_alert_count=$((check_alert_count + 1))
        else
            log_check_item "OK" "WP_DEBUG_DISPLAY ist in '$wp_config_candidate' deaktiviert (keine Fehlerausgabe an Besucher)" "$log_target"
            check_ok_count=$((check_ok_count + 1))
        fi

        # c) WP_DEBUG_LOG & debug.log Datei
        local is_debug_log="${WP_PARSED_DEBUG_LOG:-false}"
        local debug_log_path="$wp_root_dir/wp-content/debug.log"
        if [ "$is_debug_log" != "false" ] && [ "$is_debug_log" != "0" ] && [ -n "$is_debug_log" ] && [ "$is_debug_log" != "true" ] && [ "$is_debug_log" != "1" ]; then
            debug_log_path="$is_debug_log"
        fi

        if [ -f "$debug_log_path" ]; then
            local dlog_size
            dlog_size=$(du -h "$debug_log_path" 2>/dev/null | awk '{print $1}')
            local dlog_kb
            dlog_kb=$(du -k "$debug_log_path" 2>/dev/null | awk '{print $1}')
            dlog_kb=${dlog_kb:-0}

            if [ "$dlog_kb" -gt 10240 ]; then # > 10 MB
                log_check_item "ALERT" "Debug-Log '$debug_log_path' existiert und ist SEHR GROSS (${dlog_size:-${dlog_kb}KB})!" "$log_target" "Enthält viele akkumulierte PHP-Fehler; sollte vor/nach Updates geprüft und geleert werden."
                check_alert_count=$((check_alert_count + 1))
            else
                log_check_item "WARN" "Debug-Log '$debug_log_path' existiert (${dlog_size:-${dlog_kb}KB})" "$log_target" "Fehlerprotokolle vor Updates kurz sichten."
                check_warn_count=$((check_warn_count + 1))
            fi
        else
            log_check_item "OK" "Keine Debug-Log-Datei ('$debug_log_path') vorhanden (sauber)" "$log_target"
            check_ok_count=$((check_ok_count + 1))
        fi

        # d) PHP error_log Dateien
        local found_error_logs=()
        for elog in "$wp_root_dir/error_log" "$wp_root_dir/wp-admin/error_log" "$wp_root_dir/php_error.log"; do
            if [ -f "$elog" ] && [ -s "$elog" ]; then
                local el_size
                el_size=$(du -h "$elog" 2>/dev/null | awk '{print $1}')
                found_error_logs+=("'$elog' (${el_size})")
            fi
        done
        if [ "${#found_error_logs[@]}" -gt 0 ]; then
            log_check_item "WARN" "PHP error_log Datei(en) gefunden: ${found_error_logs[*]}" "$log_target" "Enthält Server- oder Script-Fehler."
            check_warn_count=$((check_warn_count + 1))
        else
            log_check_item "OK" "Keine PHP error_log Dateien in '$wp_root_dir' gefunden" "$log_target"
            check_ok_count=$((check_ok_count + 1))
        fi

        # e) Wartungsmodus (.maintenance)
        if [ -f "$wp_root_dir/.maintenance" ]; then
            log_check_item "WARN" "Wartungsmodus aktiv: '$wp_root_dir/.maintenance' ist vorhanden!" "$log_target" "Website zeigt aktuell 'Briefly unavailable for scheduled maintenance'."
            check_warn_count=$((check_warn_count + 1))
        else
            log_check_item "OK" "Kein aktiver Wartungsmodus ('$wp_root_dir/.maintenance' nicht vorhanden)" "$log_target"
            check_ok_count=$((check_ok_count + 1))
        fi

        # f) Rudimentärer Sicherheits- / Hack-Check
        # 1. PHP-Dateien im Upload-Ordner (siehe uploads_php_pruefen)
        local uploads_dir="$wp_root_dir/wp-content/uploads"
        if [ -d "$uploads_dir" ]; then
            local uploads_liste="$basename/status/${p_basis}.uploads-php.txt"
            ensure_webroot_protection "$basename/status" "deny_all" 2>/dev/null || mkdir -p "$basename/status" 2>/dev/null
            uploads_php_pruefen "$uploads_dir" "$uploads_liste"

            if [ "$UPLOADS_PHP_AUFFAELLIG" -gt 0 ]; then
                log_check_item "ALERT" "$UPLOADS_PHP_AUFFAELLIG PHP-Datei(en) im Upload-Ordner mit Anzeichen für Schadcode:" "$log_target" "Der Inhalt führt Eingaben aus oder entschlüsselt Code zur Laufzeit. Bitte ansehen. Vollständige Liste: $uploads_liste"
                uploads_php_zeilen_ausgeben "$uploads_liste" "AUFFAELLIG" "$log_target"
                check_alert_count=$((check_alert_count + 1))
            fi
            if [ "$UPLOADS_PHP_UNBEKANNT" -gt 0 ]; then
                log_check_item "WARN" "$UPLOADS_PHP_UNBEKANNT unbekannte PHP-Datei(en) im Upload-Ordner '$uploads_dir':" "$log_target" "Kein Anzeichen für Schadcode gefunden, aber auch keinem bekannten Plugin zugeordnet. Vollständige Liste: $uploads_liste"
                uploads_php_zeilen_ausgeben "$uploads_liste" "UNBEKANNT" "$log_target"
                check_warn_count=$((check_warn_count + 1))
            fi
            if [ "$UPLOADS_PHP_ERWARTET" -gt 0 ]; then
                log_check_item "INFO" "$UPLOADS_PHP_ERWARTET erwartete, von Plugins erzeugte PHP-Datei(en) im Upload-Ordner ($UPLOADS_PHP_ERWARTET_TEXT)" "$log_target"
            fi
            if [ "$UPLOADS_PHP_AUFFAELLIG" -eq 0 ] && [ "$UPLOADS_PHP_UNBEKANNT" -eq 0 ]; then
                if [ "$UPLOADS_PHP_PLATZHALTER" -gt 0 ]; then
                    log_check_item "OK" "Upload-Ordner ('$uploads_dir') ist frei von unbekannten PHP-Skripten ($UPLOADS_PHP_PLATZHALTER Standard-Platzhalter index.php ignoriert)" "$log_target"
                else
                    log_check_item "OK" "Upload-Ordner ('$uploads_dir') ist frei von unbekannten PHP-Skripten" "$log_target"
                fi
                check_ok_count=$((check_ok_count + 1))
            fi
            if [ "$UPLOADS_PHP_ABGESCHNITTEN" = "true" ]; then
                log_check_item "WARN" "Im Upload-Ordner liegen mehr als $UPLOADS_PHP_GRENZE PHP-Dateien; geprüft wurden nur die ersten $UPLOADS_PHP_GRENZE." "$log_target"
                check_warn_count=$((check_warn_count + 1))
            fi
        fi

        # 2. Obfuskierter Code in Kern-Dateien (wp-config.php / index.php)
        local susp_code_found=0
        for core_file in "$wp_config_candidate" "$wp_root_dir/index.php"; do
            if [ -f "$core_file" ]; then
                if grep -Eiq '(eval|assert)[[:space:]]*\([[:space:]]*(base64_decode|gzinflate|gzuncompress|str_rot13|\$_POST|\$_GET|\$_COOKIE|\$_REQUEST)' "$core_file" 2>/dev/null; then
                    log_check_item "ALERT" "Verdächtiges Verschleierungsmuster (eval/base64/assert) in '$core_file' gefunden!" "$log_target" "Hoher Verdacht auf Backdoor / Schadcode."
                    susp_code_found=1
                    check_alert_count=$((check_alert_count + 1))
                fi
            fi
        done
        if [ "$susp_code_found" -eq 0 ]; then
            log_check_item "OK" "Kern-Dateien ('$wp_config_candidate', '$wp_root_dir/index.php') zeigen keine auffälligen Verschleierungsmuster" "$log_target"
            check_ok_count=$((check_ok_count + 1))
        fi

        # 3. Versteckte PHP-Dateien im Webroot
        local hidden_php_files=()
        local hidden_find_out=""
        hidden_find_out=$(find "$wp_root_dir" -maxdepth 2 -type f -name ".*.php" 2>/dev/null | head -n 5)
        if [ -n "$hidden_find_out" ]; then
            while IFS= read -r hf; do
                [ -n "$hf" ] && hidden_php_files+=("'$hf'")
            done <<< "$hidden_find_out"
        else
            for hf in "$wp_root_dir"/.*.php "$wp_root_dir"/*/.*.php; do
                [ -f "$hf" ] || continue
                hidden_php_files+=("'$hf'")
                [ "${#hidden_php_files[@]}" -ge 5 ] && break
            done
        fi
        if [ "${#hidden_php_files[@]}" -gt 0 ]; then
            log_check_item "WARN" "Versteckte PHP-Dateien im Webroot gefunden: ${hidden_php_files[*]}" "$log_target" "Versteckte Skripte sollten auf Legitimität geprüft werden."
            check_warn_count=$((check_warn_count + 1))
        else
            log_check_item "OK" "Keine versteckten PHP-Dateien (.*.php) im Webroot '$wp_root_dir' gefunden" "$log_target"
            check_ok_count=$((check_ok_count + 1))
        fi
    fi

    # 4. Datenbank-Verbindungsprüfung
    local check_db_hosts=()
    local check_db_names=()
    local check_db_users=()
    local check_db_passwords=()
    if [ -n "$DB_COUNT" ]; then
        for ((chk_i=1; chk_i<=DB_COUNT; chk_i++)); do
            local h_var="DB_${chk_i}_HOST"
            local n_var="DB_${chk_i}_NAME"
            local u_var="DB_${chk_i}_USER"
            local p_var="DB_${chk_i}_PASSWORD"
            check_db_hosts+=("${!h_var:-}")
            check_db_names+=("${!n_var:-}")
            check_db_users+=("${!u_var:-}")
            check_db_passwords+=("${!p_var:-}")
        done
    elif [ -n "${DB_NAME:-}" ]; then
        check_db_hosts+=("${DB_HOST:-localhost}")
        check_db_names+=("${DB_NAME:-}")
        check_db_users+=("${DB_USER:-}")
        check_db_passwords+=("${DB_PASSWORD:-}")
    fi

    if [ "${#check_db_names[@]}" -gt 0 ]; then
        local chk_dump_bin=""
        chk_dump_bin="$(find_mysqldump_bin || true)"
        if [ -n "$chk_dump_bin" ]; then
            log_check_item "OK" "Datenbank-Dump-Werkzeug verfügbar: '$chk_dump_bin'" "$log_target"
            check_ok_count=$((check_ok_count + 1))
        else
            log_check_item "ALERT" "Weder 'mysqldump' noch 'mariadb-dump' gefunden!" "$log_target" "Datenbank-Backups schlagen fehl. Paket 'mariadb-client' bzw. 'mysql-client' installieren oder MYSQLDUMP_BIN in der Projektdatei setzen."
            check_alert_count=$((check_alert_count + 1))
        fi
        if [ "${MYSQLDUMP_BIN:-}" = "php-fallback" ]; then
            log_check_item "WARN" "MYSQLDUMP_BIN='php-fallback' steht noch in der Projektdatei. Den PHP-Dumper gibt es seit 3.0.0 nicht mehr; die Zeile wird ignoriert." "$log_target"
            check_warn_count=$((check_warn_count + 1))
        fi
    fi

    if [ "${#check_db_names[@]}" -gt 0 ] && { command -v mysql >/dev/null 2>&1 || php_mysql_available; }; then
        for ((chk_d=0; chk_d<${#check_db_names[@]}; chk_d++)); do
            local cur_h="${check_db_hosts[$chk_d]}"
            local cur_n="${check_db_names[$chk_d]}"
            local cur_u="${check_db_users[$chk_d]}"
            local cur_p="${check_db_passwords[$chk_d]}"

            parse_db_host "$cur_h"
            local cur_h_clean="$DB_CONN_HOST"
            local cur_port_num="${DB_CONN_PORT:-3306}"
            local cur_socket="$DB_CONN_SOCKET"

            local tbl_count=""
            local mysql_ping_status=1
            if command -v mysql >/dev/null 2>&1; then
                tbl_count=$(MYSQL_PWD="$cur_p" mysql "${DB_CONN_ARGS[@]}" -u"$cur_u" "$cur_n" --connect-timeout=3 -s -N -e "SELECT count(*) FROM information_schema.tables WHERE table_schema = '$cur_n';" 2>/dev/null)
                mysql_ping_status=$?
            elif php_mysql_available; then
                tbl_count=$(MYSQL_PWD="$cur_p" PHP_CHK_HOST="$cur_h_clean" PHP_CHK_PORT="$cur_port_num" PHP_CHK_SOCKET="$cur_socket" PHP_CHK_USER="$cur_u" PHP_CHK_DB="$cur_n" php_cli -r '
                    $h=getenv("PHP_CHK_HOST"); $p=(int)getenv("PHP_CHK_PORT"); $u=getenv("PHP_CHK_USER"); $pw=getenv("MYSQL_PWD"); $d=getenv("PHP_CHK_DB");
                    $sock=(string)getenv("PHP_CHK_SOCKET");
                    if (extension_loaded("mysqli")) {
                        mysqli_report(MYSQLI_REPORT_OFF);
                        $m = ($sock !== "") ? @new mysqli($h, $u, $pw, $d, $p, $sock) : @new mysqli($h, $u, $pw, $d, $p);
                        if ($m->connect_errno) exit(1);
                        $r = $m->query("SELECT count(*) FROM information_schema.tables WHERE table_schema = \"" . $m->real_escape_string($d) . "\"");
                        if ($r && ($row = $r->fetch_row())) { echo $row[0]; exit(0); }
                        exit(1);
                    }
                    try {
                        $dsn = ($sock !== "") ? "mysql:unix_socket=$sock;dbname=$d;charset=utf8mb4" : "mysql:host=$h;port=$p;dbname=$d;charset=utf8mb4";
                        $pdo = new PDO($dsn, $u, $pw, [PDO::ATTR_TIMEOUT => 3]);
                        $st = $pdo->prepare("SELECT count(*) FROM information_schema.tables WHERE table_schema = ?");
                        $st->execute([$d]);
                        echo $st->fetchColumn();
                        exit(0);
                    } catch (Throwable $e) { exit(1); }
                ' 2>/dev/null)
                mysql_ping_status=$?
            fi

            if [ "$mysql_ping_status" -eq 0 ] && [ -n "$tbl_count" ]; then
                log_check_item "OK" "Datenbank '$cur_n' auf '$cur_h' erreichbar ($tbl_count Tabellen vorhanden)" "$log_target"
                check_ok_count=$((check_ok_count + 1))
            else
                log_check_item "ALERT" "Datenbank-Verbindung zu '$cur_n' ($cur_h) FEHLGESCHLAGEN!" "$log_target" "Zugangsdaten in .env prüfen oder MySQL-Server nicht erreichbar."
                check_alert_count=$((check_alert_count + 1))
            fi
        done
    fi

    echo "--------------------------------------------------"
    if [ -n "$log_target" ] && [ -f "$log_target" ]; then
        echo "--------------------------------------------------" >> "$log_target"
    fi

    # Zusammenfassungs-Meldung
    if [ "$check_alert_count" -gt 0 ]; then
        printf "  %bFazit: %d kritische Warnung(en)%b, %d Hinweis(e), %d OK.\n" "${CLR_RED}${CLR_BOLD}" "$check_alert_count" "${CLR_RESET}" "$check_warn_count" "$check_ok_count"
        printf "  %b-> Bitte die rot markierten Punkte vor dem Update oder Backup prüfen!%b\n" "${CLR_RED}" "${CLR_RESET}"
        if [ -n "$log_target" ] && [ -f "$log_target" ]; then
            printf "  Fazit: %d kritische Warnung(en), %d Hinweis(e), %d OK.\n" "$check_alert_count" "$check_warn_count" "$check_ok_count" >> "$log_target"
        fi
    elif [ "$check_warn_count" -gt 0 ]; then
        printf "  %bFazit: %d Hinweis(e)/Warnung(en)%b, %d OK.\n" "${CLR_YELLOW}${CLR_BOLD}" "$check_warn_count" "${CLR_RESET}" "$check_ok_count"
        printf "  %b-> Alles bereit, aber gelbe Hinweise vor Updates beachten.%b\n" "${CLR_YELLOW}" "${CLR_RESET}"
        if [ -n "$log_target" ] && [ -f "$log_target" ]; then
            printf "  Fazit: %d Hinweis(e)/Warnung(en), %d OK.\n" "$check_warn_count" "$check_ok_count" >> "$log_target"
        fi
    else
        printf "  %bFazit: Alle %d Prüfungen bestanden! Alles im grünen Bereich.%b\n" "${CLR_GREEN}${CLR_BOLD}" "$check_ok_count" "${CLR_RESET}"
        if [ -n "$log_target" ] && [ -f "$log_target" ]; then
            printf "  Fazit: Alle %d Prüfungen bestanden! Alles im grünen Bereich.\n" "$check_ok_count" >> "$log_target"
        fi
    fi
    echo "=================================================="
    echo
    if [ -n "$log_target" ] && [ -f "$log_target" ]; then
        echo "==================================================" >> "$log_target"
        echo >> "$log_target"
    fi
}

# Fragt interaktiv ab, was gesichert werden soll (Standard/db/dateien/alles) und setzt cli_scope entsprechend.
# Wird vom Hauptmenü vor dem eigentlichen Backup aufgerufen, damit der Umfang bei jedem
# manuellen Lauf bewusst gewählt werden kann, statt stillschweigend den gespeicherten
# DEFAULT_SCOPE aus der .env-Datei zu verwenden.
function prompt_scope_choice() {
    echo
    echo "Was soll gesichert werden?"
    echo "  1) Standard (wie im Projekt konfiguriert)"
    echo "  2) Nur Datenbank(en)"
    echo "  3) Nur Dateien"
    echo "  4) Alles (Datenbank(en) + Dateien)"
    read -rp "Auswahl [1]: " scope_menu_choice
    case "$scope_menu_choice" in
        2)
            cli_scope="db"
            ;;
        3)
            cli_scope="dateien"
            ;;
        4)
            cli_scope="alles"
            ;;
        *)
            # leer = Standard: verwendet den gespeicherten DEFAULT_SCOPE bzw. fragt sonst nach
            cli_scope=""
            ;;
    esac
}

# Konvertiert eine bestehende Projektkonfiguration auf das Staffel-Prinzip (mit automatischer .bak Sicherung)
function convert_project_env_to_staffel() {
    local env_f="$1"
    [ -f "$env_f" ] || return 1

    # Hinweis: .bak-Dateien werden von refresh_env_files/is_project_env_file ausdrücklich NICHT als Projekt behandelt
    # Jeder Schritt wird geprüft. Scheitert einer, bleibt die Projektdatei, wie sie war.
    # Erst prüfen, dann sichern: Eine schon beschädigte Projektdatei soll die letzte brauchbare Kopie nicht überschreiben.
    if [ ! -r "$env_f" ] || ! bash -n "$env_f" 2>/dev/null; then
        echo "FEHLER: Die Projektdatei '$env_f' ist nicht lesbar oder enthält einen Syntaxfehler. Sie bleibt unverändert." >&2
        return 1
    fi
    local bak_f="${env_f}.bak"
    if ! cp -p "$env_f" "$bak_f"; then
        echo "FEHLER: Sicherungskopie '$bak_f' konnte nicht angelegt werden. Die Projektdatei bleibt unverändert." >&2
        return 1
    fi
    chmod 600 "$bak_f" 2>/dev/null || true

    local PROJEKT_BASIS_DATEINAME=""
    local RETENTION_MODE=""
    local BACKUP_LIVE_TIME=""
    local KEEP_DAILY_DAYS=""
    local KEEP_WEEKLY_DAYS=""
    local KEEP_MONTHLY_DAYS=""
    local KEEP_MIN_SETS=""
    local RETENTION_REMOTE=""

    reset_project_config_variables
    # shellcheck source=/dev/null
    source "$env_f"

    local current_k_daily="${KEEP_DAILY_DAYS:-30}"
    [ "$current_k_daily" -eq 0 ] 2>/dev/null && current_k_daily=30
    local current_k_weekly="${KEEP_WEEKLY_DAYS:-90}"
    local current_k_monthly="${KEEP_MONTHLY_DAYS:-365}"
    local current_k_min="${KEEP_MIN_SETS:-3}"
    local current_ret_remote="${RETENTION_REMOTE:-yes}"

    local tmp_f="${env_f}.tmp.$$"
    # grep endet mit 1, wenn keine Zeile übrig bleibt, und mit 2 bei einem echten Fehler (Datei nicht lesbar,
    # Platte voll). Nur der zweite Fall ist ein Abbruchgrund.
    local grep_rc=0
    ( umask 077; grep -vE "^(RETENTION_MODE|KEEP_DAILY_DAYS|KEEP_WEEKLY_DAYS|KEEP_MONTHLY_DAYS|KEEP_MIN_SETS|RETENTION_REMOTE)=" "$env_f" > "$tmp_f" ) || grep_rc=$?
    if [ "$grep_rc" -ge 2 ] || [ ! -f "$tmp_f" ]; then
        rm -f "$tmp_f" 2>/dev/null
        echo "FEHLER: Die Projektdatei '$env_f' konnte nicht umgeschrieben werden. Sie bleibt unverändert." >&2
        return 1
    fi

    if ! cat >> "$tmp_f" <<EOF

# Aufbewahrungsregeln (Retention / Großvater-Vater-Sohn)
RETENTION_MODE='staffel'
KEEP_DAILY_DAYS=$current_k_daily
KEEP_WEEKLY_DAYS=$current_k_weekly
KEEP_MONTHLY_DAYS=$current_k_monthly
KEEP_MIN_SETS=$current_k_min
RETENTION_REMOTE='$current_ret_remote'
EOF
    then
        rm -f "$tmp_f" 2>/dev/null
        echo "FEHLER: Die neue Projektdatei konnte nicht vollständig geschrieben werden. '$env_f' bleibt unverändert." >&2
        return 1
    fi
    # Die neue Datei muss gültig sein und alle übernommenen Zeilen plus den neuen Block enthalten.
    # Erst dann ersetzt sie die alte.
    local erwartet
    erwartet="$(grep -cvE "^(RETENTION_MODE|KEEP_DAILY_DAYS|KEEP_WEEKLY_DAYS|KEEP_MONTHLY_DAYS|KEEP_MIN_SETS|RETENTION_REMOTE)=" "$env_f" 2>/dev/null)"
    local vorhanden
    vorhanden="$(wc -l < "$tmp_f" 2>/dev/null | tr -d ' ')"
    if ! bash -n "$tmp_f" 2>/dev/null || ! [[ "$erwartet" =~ ^[0-9]+$ ]] || ! [[ "$vorhanden" =~ ^[0-9]+$ ]] || [ "$vorhanden" -lt $((erwartet + 7)) ]; then
        rm -f "$tmp_f" 2>/dev/null
        echo "FEHLER: Die neue Projektdatei ist unvollständig. '$env_f' bleibt unverändert." >&2
        return 1
    fi
    chmod 600 "$tmp_f" 2>/dev/null || true
    if ! mv "$tmp_f" "$env_f"; then
        rm -f "$tmp_f" 2>/dev/null
        echo "FEHLER: Die Projektdatei '$env_f' konnte nicht ersetzt werden. Sie bleibt unverändert." >&2
        return 1
    fi
    return 0
}

# Zeigt eine tabellarische Vorschau (Dry-Run) der lokalen und entfernten Backup-Sätze eines Projekts an
function show_retention_dry_run() {
    local p_env="$1"
    [ -f "$p_env" ] || return 1

    local p_name
    p_name="$(project_name_from_env_file "$p_env")"

    local PROJEKT_BASIS_DATEINAME=""
    local RETENTION_MODE=""
    local KEEP_DAILY_DAYS=""
    local KEEP_WEEKLY_DAYS=""
    local KEEP_MONTHLY_DAYS=""
    local KEEP_MIN_SETS=""
    local RETENTION_REMOTE="yes"
    local BACKUP_LIVE_TIME=""
    local SOURCE_FILES_DIR=""
    local DB_COUNT=""

    reset_project_config_variables
    # shellcheck source=/dev/null
    source "$p_env"

    local p_env_dir
    p_env_dir="$(cd "$(dirname "$p_env")" && pwd)"
    local p_basis="${PROJEKT_BASIS_DATEINAME:-$p_name}"
    local backup_dir="$p_env_dir/$p_basis/"

    resolve_retention_settings
    local ret_mode="$RET_MODE"
    local daily_days="$RET_DAILY"
    local weekly_days="$RET_WEEKLY"
    local monthly_days="$RET_MONTHLY"
    local min_sets="$RET_MIN"

    local expect_files="false"
    [ -n "$SOURCE_FILES_DIR" ] && expect_files="true"

    local exp_dbs=()
    if [ -n "$DB_COUNT" ] && [ "$DB_COUNT" -gt 0 ] 2>/dev/null; then
        local d_i
        for ((d_i=1; d_i<=DB_COUNT; d_i++)); do
            local d_var="DB_${d_i}_NAME"
            [ -n "${!d_var:-}" ] && exp_dbs+=("${!d_var}")
        done
    fi

    echo "========================================================================================================================"
    echo "Aufbewahrungs-Vorschau (Dry-Run) für Projekt '$p_name' (Basis: $p_basis | Modus: $ret_mode)"
    echo "Regeln: Täglich=$daily_days Tage | Wöchentlich=$weekly_days Tage | Monatlich=$monthly_days Tage | Mindestbestand=$min_sets Sätze"
    echo "========================================================================================================================"

    printf "%-8s | %-19s | %-18s | %-7s | %-10s | %-14s | %-12s | %s\n" "Ort" "Zeitstempel" "Umfang" "Dateien" "Größe" "Status" "Entscheidung" "Grund"
    echo "---------+---------------------+--------------------+---------+------------+----------------+--------------+----------------"

    local local_found=0
    local local_kept=0
    local local_del=0
    local local_freed=0

    # 1. Lokale Sätze
    if [ -d "$backup_dir" ]; then
        RAW_FILES=()
        RAW_SIZES=()
        local f
        for f in "$backup_dir"*; do
            [ -f "$f" ] || continue
            local fname
            fname="$(basename "$f")"
            if parse_backup_filename "$fname" "$p_basis"; then
                RAW_FILES+=("$fname")
                RAW_SIZES+=("$(get_file_size_bytes "$f")")
            fi
        done

        if [ "${#RAW_FILES[@]}" -gt 0 ]; then
            local_found=1
            group_backup_sets "$p_basis" "$expect_files" "${exp_dbs[@]}"
            evaluate_retention_sets "$ret_mode" "$daily_days" "$weekly_days" "$monthly_days" "$min_sets"

            local s_idx
            for ((s_idx=0; s_idx<${#SET_TIMESTAMPS[@]}; s_idx++)); do
                local ts="${SET_TIMESTAMPS[$s_idx]}"
                local dec="${SET_DECISIONS[$s_idx]}"
                local rsn="${SET_REASONS[$s_idx]}"
                local s_bytes="${SET_BYTES[$s_idx]}"
                local s_fcount="${SET_FILES_COUNT[$s_idx]}"
                local s_desc="${SET_SCOPE_DESC[$s_idx]}"
                local s_comp="${SET_IS_COMPLETE[$s_idx]}"
                local comp_str="vollständig"
                [ "$s_comp" != "1" ] && comp_str="unvollständig"

                local color="${CLR_GREEN}"
                [ "$dec" = "LOESCHEN" ] && color="${CLR_YELLOW}"

                printf "%-8s | %-19s | %-18s | %-7s | %-10s | %-14s | %b%-12s%b | %s\n" \
                    "lokal" "$ts" "${s_desc:0:18}" "$s_fcount" "$(format_bytes_human "$s_bytes")" "$comp_str" \
                    "$color" "$dec" "$CLR_RESET" "$rsn"

                if [ "$dec" = "BEHALTEN" ]; then
                    local_kept=$((local_kept + 1))
                else
                    local_del=$((local_del + 1))
                    local_freed=$((local_freed + s_bytes))
                fi
            done
        fi
    fi

    if [ "$local_found" -eq 0 ]; then
        printf "%-8s | %-19s | %-18s | %-7s | %-10s | %-14s | %-12s | %s\n" "lokal" "-" "keine Backups" "0" "0 B" "-" "-" "-"
    fi

    # 2. Remote Sätze (wenn konfiguriert)
    local remote_found=0
    local remote_kept=0
    local remote_del=0
    local remote_freed=0

    if [ "$RETENTION_REMOTE" != "no" ] && [ "$RETENTION_REMOTE" != "false" ]; then
        apply_retention_remote "$p_env" "true" "/dev/null" "false"
        remote_kept="$RETENTION_REMOTE_KEPT"
        remote_del="$RETENTION_REMOTE_DELETED"
        remote_freed="$RETENTION_REMOTE_FREED_BYTES"

        if [ -n "$RETENTION_REMOTE_ERROR" ]; then
            printf "%-8s | %-19s | %-18s | %-7s | %-10s | %-14s | %b%-12s%b | %s\n" "remote" "FEHLER" "$RETENTION_REMOTE_ERROR" "-" "-" "-" "${CLR_RED}" "FEHLER" "$CLR_RESET" "-"
        elif [ "${#SET_TIMESTAMPS[@]}" -gt 0 ]; then
            remote_found=1
            local s_idx
            for ((s_idx=0; s_idx<${#SET_TIMESTAMPS[@]}; s_idx++)); do
                local ts="${SET_TIMESTAMPS[$s_idx]}"
                local dec="${SET_DECISIONS[$s_idx]}"
                local rsn="${SET_REASONS[$s_idx]}"
                local s_bytes="${SET_BYTES[$s_idx]}"
                local s_fcount="${SET_FILES_COUNT[$s_idx]}"
                local s_desc="${SET_SCOPE_DESC[$s_idx]}"
                local s_comp="${SET_IS_COMPLETE[$s_idx]}"
                local comp_str="vollständig"
                [ "$s_comp" != "1" ] && comp_str="unvollständig"

                local color="${CLR_GREEN}"
                [ "$dec" = "LOESCHEN" ] && color="${CLR_YELLOW}"

                printf "%-8s | %-19s | %-18s | %-7s | %-10s | %-14s | %b%-12s%b | %s\n" \
                    "remote" "$ts" "${s_desc:0:18}" "$s_fcount" "$(format_bytes_human "$s_bytes")" "$comp_str" \
                    "$color" "$dec" "$CLR_RESET" "$rsn"
            done
        fi
    fi

    echo "------------------------------------------------------------------------------------------------------------------------"
    echo "Zusammenfassung lokal:  $local_kept Sätze behalten, $local_del Sätze zu löschen ($(format_bytes_human "$local_freed") freizugeben)"
    if [ "$RETENTION_REMOTE" != "no" ] && [ "$RETENTION_REMOTE" != "false" ] && [ -z "$RETENTION_REMOTE_ERROR" ] && [ "$remote_found" -eq 1 ]; then
        echo "Zusammenfassung remote: $remote_kept Sätze behalten, $remote_del Sätze zu löschen ($(format_bytes_human "$remote_freed") freizugeben)"
    elif [ -n "$RETENTION_REMOTE_ERROR" ]; then
        echo "Zusammenfassung remote: Nicht verfügbar ($RETENTION_REMOTE_ERROR)"
    fi
    echo "========================================================================================================================"
    echo
}

# Menüfunktion zur Prüfung und Umstellung der Aufbewahrungsregeln
function manage_project_retention() {
    refresh_env_files
    if [ "${#env_files[@]}" -eq 0 ]; then
        echo "Keine Projekte vorhanden." >&2
        return 0
    fi

    echo "======================================"
    echo "Aufbewahrung prüfen / einstellen (Staffel/GVS)"
    echo "======================================"
    local sel_env=""
    if [ "${#env_files[@]}" -eq 1 ]; then
        sel_env="${env_files[0]}"
    else
        echo "Für welches Projekt soll die Aufbewahrung geprüft/eingestellt werden?"
        local r_idx=1
        local ef
        for ef in "${env_files[@]}"; do
            echo "  $r_idx) $(project_name_from_env_file "$ef")"
            r_idx=$((r_idx + 1))
        done
        echo "  a) alle Projekte"
        echo "  0) Zurück"
        echo "======================================"
        read -rp "Auswahl: " r_choice
        if [ "$r_choice" = "0" ]; then
            return 0
        elif [ "$r_choice" = "a" ]; then
            for ef in "${env_files[@]}"; do
                show_retention_dry_run "$ef"
            done
            echo
            read -rp "Möchten Sie alle Projekte auf das Großvater-Vater-Sohn-Prinzip ('staffel') umstellen? (j/N): " conv_all
            if [[ "$conv_all" =~ ^[jJyY]$ ]]; then
                for ef in "${env_files[@]}"; do
                    convert_project_env_to_staffel "$ef"
                    echo "-> $(project_name_from_env_file "$ef"): erfolgreich auf 'staffel' umgestellt (Backup: ${ef}.bak)"
                done
            fi
            return 0
        elif [ -n "$r_choice" ] && [ "$r_choice" -ge 1 ] 2>/dev/null && [ "$r_choice" -le "${#env_files[@]}" ] 2>/dev/null; then
            sel_env="${env_files[$((r_choice - 1))]}"
        else
            echo "Ungültige Auswahl." >&2
            return 0
        fi
    fi

    if [ -n "$sel_env" ]; then
        show_retention_dry_run "$sel_env"
        local p_name
        p_name="$(project_name_from_env_file "$sel_env")"
        read -rp "Möchten Sie das Projekt '$p_name' auf das Großvater-Vater-Sohn-Prinzip ('staffel') umstellen? (j/N): " conv_one
        if [[ "$conv_one" =~ ^[jJyY]$ ]]; then
            convert_project_env_to_staffel "$sel_env"
            echo "-> Projekt '$p_name' erfolgreich auf 'staffel' umgestellt (Sicherungskopie in ${sel_env}.bak erstellt)."
        fi
    fi
}

# Interaktives Hauptmenü, das beim Aufruf ohne Parameter angezeigt wird
# Setzt bei Bedarf cli_project/cli_scope/restore_mode und kehrt zurück, damit der übrige
# Skript-Ablauf unverändert weiterläuft, oder führt reine Info-Aktionen direkt aus.
function run_main_menu() {
    while true; do
        echo
        echo "======================================"
        echo "BackupScript - Hauptmenü"
        echo "======================================"
        echo "  1) Ein Projekt sichern"
        echo "  2) Alle Projekte sichern"
        echo "  3) Neues Projekt einrichten"
        echo "  4) WordPress-Installationen suchen & einrichten"
        echo "  5) Pre-Check & Sicherheitsstatus prüfen"
        echo "  6) Datenbank wiederherstellen"
        echo "  7) Projekt-Datengröße anzeigen"
        echo "  8) Projektübersicht anzeigen"
        echo "  9) Aufbewahrung prüfen / einstellen (Staffel/GVS)"
        echo " 10) SSH-Key generieren / anzeigen / per SFTP hinterlegen"
        echo " 11) SFTP- & rsync-Verbindung testen"
        echo " 12) Skript aktualisieren (Self-Update, installiert: $SCRIPT_VERSION)"
        echo "  0) Beenden"
        echo "======================================"
        read -rp "Auswahl: " menu_choice

        case "$menu_choice" in
            1)
                prompt_scope_choice
                return 0
                ;;
            2)
                cli_project='alle'
                prompt_scope_choice
                return 0
                ;;
            3)
                read -rp "Name für das neue Projekt (wird für Dateinamen verwendet, z.B. 'kundeA'): " menu_new_project_name
                menu_new_project_name=${menu_new_project_name// /_}
                if [ -z "$menu_new_project_name" ]; then
                    echo "Kein Projektname angegeben." >&2
                    continue
                fi
                cli_project="$menu_new_project_name"
                return 0
                ;;
            4)
                scan_and_setup_wordpress_sites
                refresh_env_files
                ;;
            5)
                if [ "${#env_files[@]}" -eq 1 ]; then
                    run_pre_backup_checks "${env_files[0]}"
                else
                    echo "======================================"
                    echo "Für welches Projekt sollen die Pre-Checks durchgeführt werden?"
                    local chk_idx=1
                    local existing_env_file
                    for existing_env_file in "${env_files[@]}"; do
                        echo "  $chk_idx) $(project_name_from_env_file "$existing_env_file")"
                        chk_idx=$((chk_idx + 1))
                    done
                    echo "  a) alle Projekte"
                    echo "======================================"
                    read -rp "Projekt auswählen (Nummer oder 'a'): " chk_choice
                    if [ "$chk_choice" == "a" ]; then
                        for existing_env_file in "${env_files[@]}"; do
                            run_pre_backup_checks "$existing_env_file"
                        done
                    elif [ -n "$chk_choice" ] && [ "$chk_choice" -ge 1 ] 2>/dev/null && [ "$chk_choice" -le "${#env_files[@]}" ] 2>/dev/null; then
                        run_pre_backup_checks "${env_files[$((chk_choice - 1))]}"
                    else
                        echo "Ungültige Auswahl." >&2
                    fi
                fi
                ;;
            6)
                restore_mode='true'
                return 0
                ;;
            7)
                show_project_data_size
                ;;
            8)
                show_project_overview
                ;;
            9)
                manage_project_retention
                ;;
            10)
                local menu_ssh_key="$basename/.ssh/id_ed25519_backup"
                if [ -f "$menu_ssh_key" ]; then
                    show_ssh_public_key "$menu_ssh_key" || true
                    echo "Aktion wählen:"
                    echo "  1) Öffentlichen SSH-Key per SFTP (mit Passwort) auf Zielserver hinterlegen"
                    echo "  2) Neuen SSH-Key generieren (überschreibt vorhandenen)"
                    echo "  0) Zurück zum Hauptmenü"
                    read -rp "Auswahl [0]: " key_action_choice
                    case "${key_action_choice:-0}" in
                        1)
                            upload_ssh_key_via_sftp "$menu_ssh_key" || true
                            ;;
                        2)
                            generate_backup_ssh_key "$menu_ssh_key"
                            ;;
                    esac
                else
                    generate_backup_ssh_key "$menu_ssh_key"
                fi
                ;;
            11)
                refresh_env_files
                if [ "${#env_files[@]}" -eq 0 ]; then
                    echo "Keine Projekt-Konfiguration (.env.<projekt>) vorhanden. Bitte zuerst ein Projekt einrichten."
                elif [ "${#env_files[@]}" -eq 1 ]; then
                    test_remote_connections_for_env "${env_files[0]}" || true
                else
                    echo "======================================"
                    echo "Für welches Projekt sollen SFTP-/rsync-Verbindungen getestet werden?"
                    local rem_idx=1
                    local existing_env_file
                    for existing_env_file in "${env_files[@]}"; do
                        echo "  $rem_idx) $(project_name_from_env_file "$existing_env_file")"
                        rem_idx=$((rem_idx + 1))
                    done
                    echo "  a) alle Projekte"
                    echo "======================================"
                    read -rp "Projekt auswählen (Nummer oder 'a'): " rem_choice
                    if [ "$rem_choice" == "a" ]; then
                        for existing_env_file in "${env_files[@]}"; do
                            test_remote_connections_for_env "$existing_env_file" || true
                        done
                    elif [ -n "$rem_choice" ] && [ "$rem_choice" -ge 1 ] 2>/dev/null && [ "$rem_choice" -le "${#env_files[@]}" ] 2>/dev/null; then
                        test_remote_connections_for_env "${env_files[$((rem_choice - 1))]}" || true
                    else
                        echo "Ungültige Auswahl." >&2
                    fi
                fi
                ;;
            12)
                SELF_UPDATE_PERFORMED="false"
                run_self_update "false" || true
                if [ "$SELF_UPDATE_PERFORMED" = "true" ]; then
                    echo "Bitte das Skript neu starten, damit die neue Version verwendet wird."
                    exit 0
                fi
                ;;
            0)
                echo "Beendet."
                exit 0
                ;;
            *)
                echo "Ungültige Auswahl." >&2
                ;;
        esac
    done
}

# Führt eine umfassende Selbstprüfung eines erzeugten Backups durch
#  parameter1: Pfad zur Backup-Datei
#  parameter2: Typ ("db" oder "files")
#  parameter3: DB-Name (nur bei Typ "db")
#  parameter4: WordPress Tabellen-Präfix (falls vorhanden, z.B. "wp_")
#  parameter5: Pfad zu einem vorherigen Backup (für Größenvergleich)
#  parameter6: Log-Zieldatei
function verify_backup() {
    local target_file="$1"
    local file_type="$2"
    local db_name="${3:-}"
    local wp_prefix="${4:-}"
    local prev_file="${5:-}"
    local log_target="${6:-/dev/null}"

    if [ ! -f "$target_file" ] || [ ! -s "$target_file" ]; then
        echo "FEHLER: Backup-Datei '$target_file' existiert nicht oder ist leer!" | tee -a "$log_target" >&2
        return 2
    fi

    # 1. ZIP-Integrität prüfen
    if [[ "$target_file" == *.zip ]]; then
        if ! unzip -tq "$target_file" >> "$log_target" 2>&1; then
            echo "FEHLER: ZIP-Integritätsprüfung für '$target_file' fehlgeschlagen (unzip -tq)!" | tee -a "$log_target" >&2
            return 2
        fi
    fi

    # 2. Spezifische DB-Dump-Prüfungen
    if [ "$file_type" == "db" ]; then
        local dump_head=""
        local dump_tail=""
        if [[ "$target_file" == *.zip ]]; then
            dump_head=$(unzip -p "$target_file" 2>/dev/null | head -n 40)
            dump_tail=$(unzip -p "$target_file" 2>/dev/null | tail -n 40)
        else
            dump_head=$(head -n 40 "$target_file" 2>/dev/null)
            dump_tail=$(tail -n 40 "$target_file" 2>/dev/null)
        fi

        # mysqldump Kopfzeile prüfen
        # Hinweis: bewusst Here-Strings statt 'echo ... | grep -q' (sonst SIGPIPE/141 unter 'set -o pipefail',
        # sobald in den ersten Zeilen eine sehr lange INSERT-Zeile steht)
        if ! grep -qE -- "(-- MySQL dump|-- MariaDB dump|mysqldump|-- Host:)" <<< "$dump_head"; then
            echo "FEHLER: Datenbankdump '$target_file' enthält keine gültige mysqldump-Kopfzeile!" | tee -a "$log_target" >&2
            return 2
        fi

        # Abschlusszeile prüfen
        if ! grep -q -- "-- Dump completed" <<< "$dump_tail"; then
            echo "FEHLER: Datenbankdump '$target_file' ist unvollständig (kein '-- Dump completed' am Ende)!" | tee -a "$log_target" >&2
            return 2
        fi

        # Falls WordPress erkannt: Prüfen auf <prefix>options und <prefix>posts
        if [ -n "$wp_prefix" ]; then
            local has_options=""
            local has_posts=""
            if [[ "$target_file" == *.zip ]]; then
                has_options=$(unzip -p "$target_file" 2>/dev/null | grep -E "(CREATE TABLE|INSERT INTO)[[:space:]]+\`?${wp_prefix}options\`?" | head -n 1)
                has_posts=$(unzip -p "$target_file" 2>/dev/null | grep -E "(CREATE TABLE|INSERT INTO)[[:space:]]+\`?${wp_prefix}posts\`?" | head -n 1)
            else
                has_options=$(grep -E "(CREATE TABLE|INSERT INTO)[[:space:]]+\`?${wp_prefix}options\`?" "$target_file" 2>/dev/null | head -n 1)
                has_posts=$(grep -E "(CREATE TABLE|INSERT INTO)[[:space:]]+\`?${wp_prefix}posts\`?" "$target_file" 2>/dev/null | head -n 1)
            fi

            if [ -z "$has_options" ] || [ -z "$has_posts" ]; then
                echo "FEHLER: WordPress-Tabellen '${wp_prefix}options' oder '${wp_prefix}posts' im Dump '$target_file' nicht gefunden!" | tee -a "$log_target" >&2
                return 2
            fi
        fi
    fi

    # 3. Größenvergleich mit vorherigem Backup desselben Projekts
    if [ -n "$prev_file" ] && [ -f "$prev_file" ]; then
        local curr_size
        local prev_size
        curr_size=$(get_file_size_bytes "$target_file")
        prev_size=$(get_file_size_bytes "$prev_file")

        if [ "$prev_size" -gt 0 ]; then
            local diff_bytes=$(( curr_size > prev_size ? curr_size - prev_size : prev_size - curr_size ))
            local diff_pct=$(( diff_bytes * 100 / prev_size ))
            if [ "$diff_pct" -gt 30 ]; then
                echo "Warnung: Dateigröße von $(basename "$target_file") ($curr_size Bytes) weicht um $diff_pct% vom vorherigen Backup $(basename "$prev_file") ($prev_size Bytes) ab (> 30%)." | tee -a "$log_target" >&2
                return 1
            fi
        fi
    fi

    return 0
}

# Prüft, ob PHP CLI mit MySQL-Unterstützung (mysqli oder pdo_mysql) verfügbar ist
function php_mysql_available() {
    find_php_cli || return 1
    php_cli -r 'exit((extension_loaded("mysqli") || extension_loaded("pdo_mysql")) ? 0 : 1);' >/dev/null 2>&1
}

# Sucht nach einem verfügbaren mysqldump- oder mariadb-dump-Binary (inkl. gängiger Sonderpfade)
function find_mysqldump_bin() {
    # „php-fallback“ (alter PHP-Dumper, bis 2.7.0) gilt als nicht gesetzt: Dann wird mysqldump gesucht.
    local configured="${MYSQLDUMP_BIN:-}"
    [ "$configured" = "php-fallback" ] && configured=""
    if [ -n "$configured" ] && [ -x "$configured" ]; then
        echo "$configured"
        return 0
    fi

    local cand
    for cand in mysqldump mariadb-dump; do
        if command -v "$cand" >/dev/null 2>&1; then
            command -v "$cand"
            return 0
        fi
    done

    local path_cand
    for path_cand in \
        "$basename/bin/mysqldump" \
        "$basename/bin/mariadb-dump" \
        "/usr/bin/mysqldump" \
        "/usr/bin/mariadb-dump" \
        "/usr/local/bin/mysqldump" \
        "/usr/local/bin/mariadb-dump" \
        "/usr/local/mysql/bin/mysqldump" \
        "/usr/local/mariadb/bin/mariadb-dump" \
        "/opt/homebrew/opt/mysql-client/bin/mysqldump" \
        "/opt/homebrew/opt/mariadb-client/bin/mariadb-dump" \
        "/opt/homebrew/bin/mysqldump" \
        "/opt/homebrew/bin/mariadb-dump" \
        /opt/plesk/mysql/*/bin/mysqldump; do
        if [ -x "$path_cand" ]; then
            echo "$path_cand"
            return 0
        fi
    done

    return 1
}

# Ersetzt in einem SQL-Dump feste Besitzer (DEFINER=benutzer@host) durch DEFINER=CURRENT_USER, damit sich der Dump
# auch auf einem Server einspielen lässt, auf dem es den ursprünglichen Datenbankbenutzer nicht gibt.
# Angefasst werden nur Strukturzeilen (CREATE ... bzw. versionierte Kommentare /*!50013 DEFINER=... */). Datenzeilen
# bleiben unverändert, damit Inhalte, die zufällig 'DEFINER=...@...' enthalten, nicht verfälscht werden
# (neuere mariadb-dump-Versionen schreiben jede Datenzeile in eine eigene Zeile, die mit '(' beginnt).
# Erkannte Schreibweisen für Benutzer und Host, beliebig gemischt: `name`, 'name', "name" und ohne Anführungszeichen.
# Andere Schreibweisen bleiben unverändert; ihre Anzahl steht danach in DEFINER_UNBEKANNT.
# Bei einem Fehler (z. B. Platte voll) bleibt die Datei unangetastet.
#   $1: sql_file
# Rückgabe: 0 = bereinigt, 1 = fehlgeschlagen (Datei unverändert)
function sql_dump_definer_bereinigen() {
    local sql_file="$1"
    local temp_sql="$sql_file.tmp.$$"
    local teile=('`[^`]*`' "'[^']*'" '"[^"]*"' '[A-Za-z0-9_.%:-]\{1,\}')
    local sed_args=()
    local benutzer host muster
    for benutzer in "${teile[@]}"; do
        for host in "${teile[@]}"; do
            muster='DEFINER[ ]*=[ ]*'"$benutzer"'[ ]*@[ ]*'"$host"
            sed_args+=(-e '/^\/\*![0-9]/s/'"$muster"'/DEFINER=CURRENT_USER/g' -e '/^CREATE /s/'"$muster"'/DEFINER=CURRENT_USER/g')
        done
    done
    DEFINER_UNBEKANNT=0

    # LC_ALL=C verhindert Abbrüche bei Binärdaten (BSD sed)
    if ! LC_ALL=C sed "${sed_args[@]}" "$sql_file" > "$temp_sql" 2>/dev/null || [ ! -s "$temp_sql" ]; then
        rm -f "$temp_sql"
        return 1
    fi
    if ! mv "$temp_sql" "$sql_file"; then
        rm -f "$temp_sql"
        return 1
    fi

    # Strukturzeilen, in denen nach der Bereinigung noch ein fester Besitzer steht
    local rest
    rest="$(LC_ALL=C sed -n -e '/^\/\*![0-9]/b pruefen' -e '/^CREATE /b pruefen' -e 'd' -e ':pruefen' -e 's/DEFINER=CURRENT_USER//g' -e '/DEFINER[ ]*=/p' "$sql_file" 2>/dev/null | wc -l | tr -d ' ')"
    DEFINER_UNBEKANNT="${rest:-0}"
    return 0
}

## Funktionen
# backup db
#  parameter1: db_host
#  parameter2: db_name
#  parameter3: db_user
#  parameter4: db_password
function backup_db() {
    local return_value=0
    local db_host=$1
    local db_name=$2
    local db_user=$3
    local db_password=$4
    local run_ts="${5:-${backup_run_timestamp:-$(date +%Y-%m-%d_%H-%M-%S)}}"
    local env_file_ref="${6:-}"
    local db_dateiname="$backup_destiantion$projekt_basis_dateiname"'_'"$run_ts"'_'"$db_name"
    local sql_file="$db_dateiname$db_dateiendung"

    created_db_dump_file=""
    DB_EVENTS_FEHLEN="false"

    # Datenbanken sichern
    if [ "$db_name" != "" ]
    then
        echo "Sichern der Datenbank '$db_name' in Datei $sql_file ..." | tee -a "$log_file_name"

        parse_db_host "$db_host"
        local db_host_clean="$DB_CONN_HOST"
        local db_port_num="${DB_CONN_PORT:-3306}"
        local db_socket="$DB_CONN_SOCKET"
        local db_conn_args=("${DB_CONN_ARGS[@]}")

        local dump_bin=""
        dump_bin="$(find_mysqldump_bin || true)"
        local dump_status=127

        if [ -n "$dump_bin" ]; then
            local mysqldump_opts=(
                "--single-transaction"
                "--quick"
                "--routines"
                "--triggers"
                "--skip-lock-tables"
                "--max_allowed_packet=512M"
                "--default-character-set=utf8mb4"
            )
            # Events gehören zum Backup. Fehlt dem Datenbankbenutzer das Recht EVENT, bricht der Dump damit ab;
            # dann wird er unten ohne Events wiederholt.
            local mysqldump_events=("--events")

            # Optionale Flags prüfen (MySQL 8 / Cloud DB Kompatibilität)
            local mysqldump_help
            mysqldump_help="$("$dump_bin" --help 2>&1 || true)"
            if [[ "$mysqldump_help" == *"--column-statistics"* ]]; then
                mysqldump_opts+=("--column-statistics=0")
            fi
            if [[ "$mysqldump_help" == *"--set-gtid-purged"* ]]; then
                mysqldump_opts+=("--set-gtid-purged=OFF")
            fi

            local dump_err_file="$sql_file.err.$$"
            MYSQL_PWD="$db_password" "$dump_bin" \
                "${mysqldump_opts[@]}" \
                "${mysqldump_events[@]}" \
                "${db_conn_args[@]}" \
                -u"$db_user" \
                "$db_name" > "$sql_file" 2> "$dump_err_file"
            dump_status=$?
            local dump_err_text=""
            dump_err_text="$(cat "$dump_err_file" 2>/dev/null)"
            if [ "$dump_status" -ne 0 ] && [[ "$dump_err_text" == *[Ss]how\ [Ee]vents* ]]; then
                echo "  Hinweis: Events sind mit diesem Datenbankbenutzer nicht lesbar (Recht EVENT fehlt). Die Datenbank wird ohne Events gesichert." | tee -a "$log_file_name"
                DB_EVENTS_FEHLEN="true"
                MYSQL_PWD="$db_password" "$dump_bin" \
                    "${mysqldump_opts[@]}" \
                    "${db_conn_args[@]}" \
                    -u"$db_user" \
                    "$db_name" > "$sql_file" 2> "$dump_err_file"
                dump_status=$?
            fi
            cat "$dump_err_file" >> "$log_file_name" 2>/dev/null
            rm -f "$dump_err_file"
        fi

        # Diagnose & interaktive/automatische Behebung bei Exit-Code 127 (mysqldump nicht gefunden)
        if [ "$dump_status" -eq 127 ] || [ -z "$dump_bin" ]; then
            echo | tee -a "$log_file_name" >&2
            printf "%bFEHLER: mysqldump / mariadb-dump wurde auf diesem System nicht gefunden (Exit-Code: 127)!%b\n" "${CLR_RED}${CLR_BOLD}" "${CLR_RESET}" >&2
            echo "FEHLER: mysqldump / mariadb-dump wurde auf diesem System nicht gefunden (Exit-Code: 127)!" >> "$log_file_name"
            echo "  Ursache: Auf diesem Server ist kein MySQL/MariaDB-Client im Suchpfad installiert." | tee -a "$log_file_name" >&2

            if [ -t 0 ] && [ "$cli_json" != "true" ] && [ "$cli_quiet" != "true" ]; then
                echo
                echo "Möchten Sie das Problem direkt beheben?"
                echo "  3) Eigenen Pfad zu mysqldump/mariadb-dump eingeben"
                echo "  0) Abbrechen (Hinweis: Paket 'mariadb-client' oder 'mysql-client' installieren)"
                read -rp "Auswahl [0]: " mysql_fix_choice
                mysql_fix_choice="${mysql_fix_choice:-0}"

                case "$mysql_fix_choice" in
                    3)
                        read -rp "Vollständiger Pfad zu mysqldump/mariadb-dump: " custom_dump_bin
                        if [ -n "$custom_dump_bin" ] && [ -x "$custom_dump_bin" ]; then
                            MYSQLDUMP_BIN="$custom_dump_bin"
                            if [ -n "$env_file_ref" ] && [ -f "$env_file_ref" ]; then
                                read -rp "Pfad dauerhaft in '$env_file_ref' speichern? (J/n): " save_custom_bin
                                if [ -z "$save_custom_bin" ] || [[ "$save_custom_bin" =~ ^[JjYy]$ ]]; then
                                    set_env_config_key "$env_file_ref" "MYSQLDUMP_BIN" "$custom_dump_bin"
                                fi
                            fi
                            local c_opts=("--single-transaction" "--quick" "--routines" "--triggers" "--skip-lock-tables" "--max_allowed_packet=512M" "--default-character-set=utf8mb4")
                            local c_help
                            c_help="$("$custom_dump_bin" --help 2>&1 || true)"
                            [[ "$c_help" == *"--column-statistics"* ]] && c_opts+=("--column-statistics=0")
                            [[ "$c_help" == *"--set-gtid-purged"* ]] && c_opts+=("--set-gtid-purged=OFF")
                            # Wie oben: erst mit Events, ohne das Recht EVENT ein zweites Mal ohne.
                            local c_err_file="$sql_file.err.$$"
                            MYSQL_PWD="$db_password" "$custom_dump_bin" "${c_opts[@]}" --events "${db_conn_args[@]}" -u"$db_user" "$db_name" > "$sql_file" 2> "$c_err_file"
                            dump_status=$?
                            if [ "$dump_status" -ne 0 ] && [[ "$(cat "$c_err_file" 2>/dev/null)" == *[Ss]how\ [Ee]vents* ]]; then
                                echo "  Hinweis: Events sind mit diesem Datenbankbenutzer nicht lesbar (Recht EVENT fehlt). Die Datenbank wird ohne Events gesichert." | tee -a "$log_file_name"
                                DB_EVENTS_FEHLEN="true"
                                MYSQL_PWD="$db_password" "$custom_dump_bin" "${c_opts[@]}" "${db_conn_args[@]}" -u"$db_user" "$db_name" > "$sql_file" 2> "$c_err_file"
                                dump_status=$?
                            fi
                            cat "$c_err_file" >> "$log_file_name" 2>/dev/null
                            rm -f "$c_err_file"
                        else
                            echo "  [FEHLER] '$custom_dump_bin' existiert nicht oder ist nicht ausführbar." | tee -a "$log_file_name" >&2
                        fi
                        ;;
                esac
            else
                echo "  Ohne mysqldump/mariadb-dump gibt es kein Datenbank-Backup. Paket 'mariadb-client' oder 'mysql-client'" | tee -a "$log_file_name" >&2
                echo "  installieren oder den Pfad als MYSQLDUMP_BIN in der Projektdatei eintragen." | tee -a "$log_file_name" >&2
            fi
            if [ "${MYSQLDUMP_BIN:-}" = "php-fallback" ]; then
                echo "  Hinweis: MYSQLDUMP_BIN='php-fallback' in der Projektdatei: Den PHP-Dumper gibt es seit 3.0.0 nicht mehr." | tee -a "$log_file_name" >&2
            fi
        fi

        if [ "$dump_status" -ne 0 ] || [ ! -s "$sql_file" ]; then
            echo "FEHLER: mysqldump für '$db_name' auf '$db_host' fehlgeschlagen (Exit-Code: $dump_status)!" | tee -a "$log_file_name" >&2
            rm -f "$sql_file"
            return 2
        fi

        echo "Datenbankdump erfolgreich erstellt: $sql_file" | tee -a "$log_file_name"
        echo


        echo "Nachbearbeiten der Sicherung von $sql_file ..." | tee -a "$log_file_name"
        if sql_dump_definer_bereinigen "$sql_file"; then
            if [ "${DEFINER_UNBEKANNT:-0}" -gt 0 ]; then
                echo "  Hinweis: $DEFINER_UNBEKANNT Besitzer-Angabe(n) (DEFINER) in unbekannter Schreibweise bleiben unverändert." | tee -a "$log_file_name"
            fi
            echo "erledigt." | tee -a "$log_file_name"
        else
            echo "Warnung: Die Nachbearbeitung des Dumps ist fehlgeschlagen (Speicherplatz?). Der Dump bleibt unverändert und vollständig." | tee -a "$log_file_name" >&2
            echo "  Beim Einspielen auf einem anderen Server können feste Besitzer (DEFINER) von Views, Triggern oder Routinen stören." | tee -a "$log_file_name" >&2
            return_value=1
        fi
        echo | tee -a "$log_file_name"

        created_db_dump_file="$sql_file"

        # zip
        if ! [ -x "$(command -v zip)" ]; then
            echo 'Warnung: zip ist nicht installiert.' | tee -a "$log_file_name" >&2
            echo "SQL-Datei $sql_file bleibt unkomprimiert erhalten." | tee -a "$log_file_name"
            return_value=1
        else
            local zip_file="$db_dateiname$db_dateiendung$dateiendung_zip"
            echo "ZIP-Datei von Sicherung erstellen $zip_file ..." | tee -a "$log_file_name"
            zip -q "$zip_file" "$sql_file" 2>> "$log_file_name"
            local zip_status=$?

            if [ "$zip_status" -eq 0 ] && [ -s "$zip_file" ]; then
                # sql-datei löschen
                echo "Unkomprimierte Datei löschen $sql_file ..." | tee -a "$log_file_name"
                rm -f "$sql_file"
                created_db_dump_file="$zip_file"
            else
                echo "Warnung: ZIP-Erstellung fehlgeschlagen (Status: $zip_status). $sql_file bleibt erhalten." | tee -a "$log_file_name" >&2
                return_value=1
            fi
            echo | tee -a "$log_file_name"
        fi
    fi

    return ${return_value}
}

# Kennzeichnet eine Backup-Datei mit fehlgeschlagener Selbstprüfung durch die Endung ".defekt".
# So zählt sie bei der Aufbewahrung nie als gültiger Satz, wird nicht übertragen und nach 7 Tagen entfernt.
# Rückgabe via globale Variable MARKED_DEFECT_FILE (neuer Pfad)
function mark_backup_file_defect() {
    local file_path="$1"
    local log_target="${2:-/dev/null}"
    MARKED_DEFECT_FILE=""
    [ -f "$file_path" ] || return 1
    if mv -f "$file_path" "${file_path}.defekt" 2>/dev/null; then
        MARKED_DEFECT_FILE="${file_path}.defekt"
        echo "  -> Datei als defekt markiert: $(basename "$MARKED_DEFECT_FILE") (zählt nicht als Backup, wird nach 7 Tagen entfernt)" | tee -a "$log_target" >&2
        return 0
    fi
    return 1
}

# Ermittelt zip-Ausschlussmuster für die eigenen Arbeitsordner des Skripts, falls der Skriptordner
# innerhalb des zu sichernden Website-Ordners liegt. Rückgabe via globales Array SELF_EXCLUDE_PATTERNS
# (leer, wenn der Skriptordner außerhalb liegt).
function build_self_exclude_patterns() {
    local source_dir="$1"
    SELF_EXCLUDE_PATTERNS=()
    [ -d "$source_dir" ] || return 0

    local source_real
    local base_real
    source_real="$(cd "$source_dir" 2>/dev/null && pwd -P)" || return 0
    base_real="$(cd "$basename" 2>/dev/null && pwd -P)" || return 0
    [ -n "$source_real" ] && [ -n "$base_real" ] || return 0

    local rel=""
    if [ "$base_real" = "$source_real" ]; then
        rel=""
    elif [[ "$base_real" == "${source_real%/}/"* ]]; then
        rel="${base_real#"${source_real%/}"}"      # z. B. "/backup" oder "/tools/backup"
    else
        return 0
    fi

    # Verankerung am letzten Pfadbestandteil des Website-Ordners, damit keine gleichnamigen
    # Ordner an anderer Stelle der Website getroffen werden
    # (sowohl der angegebene als auch der aufgelöste Ordnername, falls der Pfad über einen Symlink führt)
    local anchors=("*$(basename "$source_real")${rel}")
    local given_name
    given_name="$(basename "${source_dir%/}")"
    if [ -n "$given_name" ] && [ "$given_name" != "$(basename "$source_real")" ] && [ "$given_name" != "." ] && [ "$given_name" != ".." ]; then
        anchors+=("*${given_name}${rel}")
    fi

    local anchor
    for anchor in "${anchors[@]}"; do
        # Backup-Ordner aller Projekte (jeweils <skriptordner>/<basisname>/<basisname>_*)
        local env_f
        for env_f in "$basename"/.env.*; do
            [ -f "$env_f" ] || continue
            is_project_env_file "$env_f" || continue
            local other_basis=""
            other_basis="$(sed -n "s/^PROJEKT_BASIS_DATEINAME=['\"]\{0,1\}\([^'\"]*\)['\"]\{0,1\}[[:space:]]*$/\1/p" "$env_f" 2>/dev/null | tail -n 1)"
            [ -z "$other_basis" ] && other_basis="$(project_name_from_env_file "$env_f")"
            SELF_EXCLUDE_PATTERNS+=("${anchor}/${other_basis}/${other_basis}_*")
            # Die Projektdatei selbst enthält Zugangsdaten und gehört nicht ins Archiv der Website
            SELF_EXCLUDE_PATTERNS+=("${anchor}/$(basename "$env_f")")
        done
        # ... und ihre Kopien (.bak aus der Umstellung auf Staffel, .tmp.* aus abgebrochenen Schreibvorgängen)
        local kopie_f
        for kopie_f in "$basename"/.env.*.bak "$basename"/.env.*.tmp.*; do
            [ -f "$kopie_f" ] || continue
            SELF_EXCLUDE_PATTERNS+=("${anchor}/$(basename "$kopie_f")")
        done
        # Ebenso die Update-Konfigurationen und die Screenshot-Konfiguration (Zugangsdaten, Tokens)
        local cfg_f
        for cfg_f in "$basename"/.update.* "$basename"/.gotenberg*; do
            [ -f "$cfg_f" ] || continue
            SELF_EXCLUDE_PATTERNS+=("${anchor}/$(basename "$cfg_f")")
        done
        SELF_EXCLUDE_PATTERNS+=("${anchor}/log/*" "${anchor}/status/*" "${anchor}/update-runs/*" "${anchor}/.ssh/*" "${anchor}/.vorversion/*")
    done
}

# Führt den kompletten Backup-Ablauf für ein Projekt (eine .env-Datei) aus
#  parameter1: Pfad zur .env-Datei des Projekts
function run_backup_for_project() {
    local project_env_file="$1"
    local project_name
    project_name="$(project_name_from_env_file "$project_env_file")"

    local backup_run_timestamp="${BACKUP_RUN_TIMESTAMP:-$(date +%Y-%m-%d_%H-%M-%S)}"

    local project_started_time
    project_started_time="$(date +"%Y-%m-%d %H:%M:%S")"
    local project_started_s
    project_started_s="$(date +%s)"

    local project_status="ok"
    local project_exitcode=0
    local project_warnings=()
    local project_errors=()
    # Hinweise ändern Status und Exit-Code nicht, stehen aber in der Statusdatei (z. B. Events ohne Recht EVENT).
    local project_hints=()

    local created_files_paths=()
    local created_files_types=()
    local created_files_dbnames=()
    local created_files_bytes=()
    local created_files_verified=()

    local transmitted_method=""
    local transmitted_ok="false"
    local uebertragung_gescheitert="false"
    local local_deleted="false"

    # Alte Werte aus einem zuvor gesicherten Projekt entfernen, damit nichts
    # (insbesondere die Ausschluss-Muster) fälschlich übernommen wird, wenn die
    # aktuelle .env-Datei die Variable nicht selbst setzt.
    reset_project_config_variables

    # .env laden. Eine nicht lesbare oder fehlerhafte Datei darf nicht zu einem Lauf mit halber Konfiguration führen.
    if [ ! -r "$project_env_file" ] || ! bash -n "$project_env_file" 2>/dev/null; then
        echo "FEHLER: Die Projektdatei '$project_env_file' ist nicht lesbar oder enthält einen Syntaxfehler. Dieses Projekt wird nicht gesichert." >&2
        [ "${overall_exitcode:-0}" -lt 2 ] && overall_exitcode=2
        return 2
    fi
    local env_source_rc=0
    # shellcheck source=/dev/null
    source "$project_env_file" || env_source_rc=$?

    for retention_var in KEEP_DAILY_DAYS KEEP_WEEKLY_DAYS KEEP_MONTHLY_DAYS KEEP_MIN_SETS; do
        retention_value="${!retention_var:-}"
        if [ -n "$retention_value" ] && ! [[ "$retention_value" =~ ^[0-9]+$ ]]; then
            echo "FEHLER: Aufbewahrungswert '$retention_var=$retention_value' in '$project_env_file' ist ungültig. Bitte die Konfiguration prüfen; fehlerhafte bestehende .env-Dateien werden nicht automatisch repariert." >&2
            overall_exitcode=2
            return 2
        fi
    done

    # Zuordnung auf die im Skript verwendeten Variablennamen
    projekt_basis_dateiname="${PROJEKT_BASIS_DATEINAME:-$project_name}"

    # Parallele Läufe desselben Projekts verhindern (z. B. Cronjob überlappt mit manuellem Start)
    if ! acquire_project_lock "$projekt_basis_dateiname"; then
        echo "FEHLER: Für Projekt '$project_name' läuft bereits ein Backup (PID: ${PROJECT_LOCK_HOLDER_PID:-unbekannt}, Sperre: $basename/.${projekt_basis_dateiname}.backup.lock). Dieser Lauf wird übersprungen." >&2
        [ "${overall_exitcode:-0}" -lt 2 ] && overall_exitcode=2
        return 2
    fi
    # Läuft gerade eine Selbst-Aktualisierung, kurz warten (sie dauert Sekunden). Die Projektsperre steht schon, eine
    # danach startende Aktualisierung sieht sie und bricht ab. Läuft sie nach zwei Minuten noch, wird übersprungen.
    if self_update_lock_active; then
        echo "Hinweis: Die Skripte werden gerade aktualisiert. Warte bis zu ${BACKUP_SELF_UPDATE_WAIT_S:-120} Sekunden ..." >&2
        local su_wait=0
        while self_update_lock_active && [ "$su_wait" -lt "${BACKUP_SELF_UPDATE_WAIT_S:-120}" ]; do
            sleep 2
            su_wait=$((su_wait + 2))
        done
        if self_update_lock_active; then
            echo "FEHLER: Die Aktualisierung der Skripte läuft noch. Backup für Projekt '$project_name' übersprungen." >&2
            release_project_lock "$projekt_basis_dateiname"
            [ "${overall_exitcode:-0}" -lt 2 ] && overall_exitcode=2
            return 2
        fi
    fi

    # Umfang für diesen Lauf bestimmen: CLI-Parameter > gespeicherter Standard > interaktive Abfrage > alles
    local run_scope="$cli_scope"
    if [ -z "$run_scope" ] && [ -n "$DEFAULT_SCOPE" ]; then
        run_scope="$(normalize_scope "$DEFAULT_SCOPE")"
    fi
    if [ -z "$run_scope" ]; then
        if [ -t 0 ]; then
            read -rp "[$project_name] Was soll gesichert werden - alles/db/dateien [alles]: " input_run_scope
            run_scope="$(normalize_scope "${input_run_scope:-alles}")"
        else
            run_scope="alles"
        fi
    fi
    if [ -z "$run_scope" ]; then
        run_scope="alles"
    fi

    # Datenbanken einlesen (beliebig viele über DB_COUNT / DB_<n>_*)
    db_hosts=()
    db_names=()
    db_users=()
    db_passwords=()
    if [ -n "$DB_COUNT" ]; then
        for ((db_read_i=1; db_read_i<=DB_COUNT; db_read_i++)); do
            host_var="DB_${db_read_i}_HOST"
            name_var="DB_${db_read_i}_NAME"
            user_var="DB_${db_read_i}_USER"
            password_var="DB_${db_read_i}_PASSWORD"
            db_hosts+=("${!host_var:-}")
            db_names+=("${!name_var:-}")
            db_users+=("${!user_var:-}")
            db_passwords+=("${!password_var:-}")
        done
    fi

    source_files_dir="${SOURCE_FILES_DIR:-}"

    # Auszuschließende Muster laden
    source_files_dir_ignore=()
    if declare -p SOURCE_FILES_DIR_IGNORE 2>/dev/null | grep -q '^declare -a'; then
        source_files_dir_ignore=("${SOURCE_FILES_DIR_IGNORE[@]}")
    elif [ -n "${SOURCE_FILES_DIR_IGNORE:-}" ]; then
        local raw_ignore="$SOURCE_FILES_DIR_IGNORE"
        raw_ignore="${raw_ignore#(}"
        raw_ignore="${raw_ignore%)}"
        read -ra source_files_dir_ignore <<< "$raw_ignore"
        local ignore_fix_i
        for ((ignore_fix_i=0; ignore_fix_i<${#source_files_dir_ignore[@]}; ignore_fix_i++)); do
            local ignore_pattern="${source_files_dir_ignore[$ignore_fix_i]}"
            ignore_pattern="${ignore_pattern#\'}"; ignore_pattern="${ignore_pattern%\'}"
            ignore_pattern="${ignore_pattern#\"}"; ignore_pattern="${ignore_pattern%\"}"
            source_files_dir_ignore[$ignore_fix_i]="$ignore_pattern"
        done
    fi

    sftp_host="${SFTP_HOST:-}"
    sftp_port="${SFTP_PORT:-22}"
    sftp_key="${SFTP_KEY:-}"
    sftp_password="${SFTP_PASSWORD:-}"
    sftp_user="${SFTP_USER:-}"
    sftp_directory="${SFTP_DIRECTORY:-}"
    sftp_batchfile="$projekt_basis_dateiname"'_sftp_upload_batchfile'
    sftp_path_to_ssh_binary="${SFTP_PATH_TO_SSH_BINARY:-$(command -v ssh)}"

    rsync_host="${RSYNC_HOST:-}"
    rsync_port="${RSYNC_PORT:-22}"
    rsync_user="${RSYNC_USER:-}"
    rsync_directory="${RSYNC_DIRECTORY:-}"
    rsync_key="${RSYNC_KEY:-}"
    rsync_password="${RSYNC_PASSWORD:-}"

    delete_if_transmitted="${DELETE_IF_TRANSMITTED:-false}"

    status_email_address="${STATUS_EMAIL_ADDRESS:-}"
    alert_email_address="${ALERT_EMAIL_ADDRESS:-}"
    healthcheck_url="${HEALTHCHECK_URL:-}"

    # Backup Zielordner & Logs sicher anlegen (Webroot-Schutz für Apache 2.4/2.2)
    backup_destiantion="$basename/$projekt_basis_dateiname/"
    ensure_webroot_protection "$backup_destiantion" "deny_all"
    ensure_webroot_protection "$basename/log" "deny_all"
    ensure_webroot_protection "$basename/status" "deny_all"

    # Dateien
    dateien_dateiname="$backup_destiantion$projekt_basis_dateiname"'_'"${backup_run_timestamp}"'_'files
    log_file_name="$basename/log/$projekt_basis_dateiname"'_'"${backup_run_timestamp}"'.log'
    touch "$log_file_name"
    chmod 600 "$log_file_name" 2>/dev/null || true

    # Healthchecks.io Start-Ping senden
    if [ -n "$healthcheck_url" ]; then
        send_healthcheck_ping "$healthcheck_url" "start" "$log_file_name"
    fi

    # Dateiendungen
    dateiendung_zip='.zip'
    db_dateiendung='.sql'

    # Kontrollvariablen
    transmitted=''

    ################################
    # Let the show begin...

    echo "======================================" | tee -a "$log_file_name"
    echo "Backup Projekt: $project_name ($projekt_basis_dateiname) | Umfang: $run_scope" | tee -a "$log_file_name"
    echo "$(date)" | tee -a "$log_file_name"
    echo "Script is located"
    echo "$basename"
    echo "======================================" | tee -a "$log_file_name"
    echo "backup files will be saved here $backup_destiantion" | tee -a "$log_file_name"
    echo "======================================" | tee -a "$log_file_name"
    echo | tee -a "$log_file_name"
    echo

    # Pre-Backup Prüfungen & Sicherheits-Check ausführen
    run_pre_backup_checks "$project_env_file" "$log_file_name"

    # WordPress-Tabellenpräfix ermitteln (falls WordPress-Ordner vorhanden)
    local wp_table_prefix=""
    local wp_parsed_db_name=""
    if [ -n "$source_files_dir" ] && [ -d "$source_files_dir" ]; then
        local found_wp_config=""
        found_wp_config="$(find_wp_config_in_path "$source_files_dir")"
        if [ -n "$found_wp_config" ] && [ -f "$found_wp_config" ]; then
            if parse_wp_config_file "$found_wp_config"; then
                wp_table_prefix="${WP_PARSED_PREFIX:-wp_}"
                wp_parsed_db_name="$WP_PARSED_DB_NAME"
            fi
        fi
    fi

    # Endete das Laden der Projektdatei mit einem Fehler (z. B. ein gescheiterter Befehl in der letzten Zeile),
    # kann die Konfiguration unvollständig sein. Das Backup läuft, aber der Lauf gilt nicht als fehlerfrei.
    if [ "$env_source_rc" -ne 0 ]; then
        echo "Warnung: Das Laden der Projektdatei '$project_env_file' endete mit Rückgabewert $env_source_rc. Bitte die Datei prüfen." | tee -a "$log_file_name" >&2
        project_warnings+=("Projektdatei endete beim Laden mit Rückgabewert $env_source_rc")
        [ "$project_exitcode" -lt 1 ] && project_exitcode=1
        [ "$project_status" == "ok" ] && project_status="warnung"
    fi

    # Gibt es für den gewählten Umfang gar nichts zu sichern, ist das kein Erfolg: Ein Lauf, der nichts sichert,
    # darf nicht mit "ok" enden.
    local hat_db_quelle="false"
    local hat_datei_quelle="false"
    local quelle_i
    for ((quelle_i=0; quelle_i<${#db_names[@]}; quelle_i++)); do
        [ -n "${db_names[$quelle_i]}" ] && hat_db_quelle="true"
    done
    [ -n "$source_files_dir" ] && hat_datei_quelle="true"
    local nichts_grund=""
    case "$run_scope" in
        db)      [ "$hat_db_quelle" = "true" ] || nichts_grund="Umfang 'db', aber in der Projektdatei ist keine Datenbank konfiguriert" ;;
        dateien) [ "$hat_datei_quelle" = "true" ] || nichts_grund="Umfang 'dateien', aber in der Projektdatei ist kein Website-Ordner (SOURCE_FILES_DIR) konfiguriert" ;;
        *)       { [ "$hat_db_quelle" = "true" ] || [ "$hat_datei_quelle" = "true" ]; } || nichts_grund="In der Projektdatei ist weder eine Datenbank noch ein Website-Ordner konfiguriert" ;;
    esac
    if [ -n "$nichts_grund" ]; then
        echo "FEHLER: Nichts zu sichern. $nichts_grund." | tee -a "$log_file_name" >&2
        project_errors+=("Nichts zu sichern: $nichts_grund")
        project_status="fehler"
        project_exitcode=2
    fi

    # Datenbanken sichern (beliebig viele), nur wenn Umfang alles oder db
    print_backup_step "Schritt 2: Datenbank-Sicherung" "$log_file_name"
    if [ "$run_scope" == "alles" ] || [ "$run_scope" == "db" ]; then
        if [ "${#db_names[@]}" -gt 0 ]; then
            for ((db_backup_i=0; db_backup_i<${#db_names[@]}; db_backup_i++))
            do
                local current_db_name="${db_names[$db_backup_i]}"
                backup_db "${db_hosts[$db_backup_i]}" "$current_db_name" "${db_users[$db_backup_i]}" "${db_passwords[$db_backup_i]}" "$backup_run_timestamp" "$project_env_file"
                local db_backup_status=$?
                if [ "${DB_EVENTS_FEHLEN:-false}" = "true" ]; then
                    project_hints+=("Events der Datenbank '$current_db_name' nicht gesichert (Recht EVENT fehlt)")
                fi

                if [ "$db_backup_status" -eq 2 ] || [ -z "$created_db_dump_file" ] || [ ! -f "$created_db_dump_file" ]; then
                    echo "FEHLER: Datenbank '$current_db_name' konnte nicht gesichert werden!" | tee -a "$log_file_name" >&2
                    project_errors+=("Datenbankdump für '$current_db_name' fehlgeschlagen")
                    project_status="fehler"
                    project_exitcode=2
                else
                    if [ "$db_backup_status" -eq 1 ]; then
                        project_warnings+=("Datenbankdump für '$current_db_name' unkomprimiert (zip fehlgeschlagen oder nicht installiert)")
                        [ "$project_exitcode" -lt 1 ] && project_exitcode=1
                        [ "$project_status" == "ok" ] && project_status="warnung"
                    fi

                    # Vorheriges Backup für Größenvergleich ermitteln
                    local prev_db_file=""
                    prev_db_file=$(ls -t "$backup_destiantion"${projekt_basis_dateiname}_*_"${current_db_name}".sql.zip 2>/dev/null | grep -v "$created_db_dump_file" | head -n 1)
                    [ -z "$prev_db_file" ] && prev_db_file=$(ls -t "$backup_destiantion"${projekt_basis_dateiname}_*_"${current_db_name}".sql 2>/dev/null | grep -v "$created_db_dump_file" | head -n 1)

                    # Selbstprüfung des DB-Backups durchführen (bei mehreren DBs nur die passende WP-DB auf WP-Tabellen prüfen)
                    local verify_prefix=""
                    if [ -n "$wp_table_prefix" ]; then
                        if [ "${#db_names[@]}" -eq 1 ] || { [ -n "$wp_parsed_db_name" ] && [ "$current_db_name" == "$wp_parsed_db_name" ]; }; then
                            verify_prefix="$wp_table_prefix"
                        fi
                    fi
                    verify_backup "$created_db_dump_file" "db" "$current_db_name" "$verify_prefix" "$prev_db_file" "$log_file_name"
                    local v_db_status=$?
                    local file_bytes
                    file_bytes="$(get_file_size_bytes "$created_db_dump_file")"

                    created_files_paths+=("$created_db_dump_file")
                    created_files_types+=("db")
                    created_files_dbnames+=("$current_db_name")
                    created_files_bytes+=("$file_bytes")

                    if [ "$v_db_status" -eq 0 ]; then
                        created_files_verified+=("true")
                        echo "Selbstprüfung für '$created_db_dump_file': ERFOLGREICH" | tee -a "$log_file_name"
                    elif [ "$v_db_status" -eq 1 ]; then
                        created_files_verified+=("true")
                        echo "Selbstprüfung für '$created_db_dump_file': MIT WARNUNG BESTANDEN" | tee -a "$log_file_name"
                        project_warnings+=("Größenabweichung zu vorherigem Backup bei '$current_db_name' > 30%")
                        [ "$project_exitcode" -lt 1 ] && project_exitcode=1
                        [ "$project_status" == "ok" ] && project_status="warnung"
                    else
                        created_files_verified+=("false")
                        echo "Selbstprüfung für '$created_db_dump_file': FEHLGESCHLAGEN" | tee -a "$log_file_name" >&2
                        project_errors+=("Selbstprüfung für Datenbankdump '$current_db_name' fehlgeschlagen")
                        project_status="fehler"
                        project_exitcode=2
                        # Defekte Datei kennzeichnen, damit sie später nie als gültiger Satz zählt oder übertragen wird
                        if mark_backup_file_defect "$created_db_dump_file" "$log_file_name"; then
                            created_files_paths[$(( ${#created_files_paths[@]} - 1 ))]="$MARKED_DEFECT_FILE"
                        fi
                    fi
                fi
                echo | tee -a "$log_file_name"
            done
        else
            echo "Keine Datenbanken konfiguriert - Datenbank-Sicherung wird übersprungen." | tee -a "$log_file_name"
        fi
    else
        echo "Umfang '$run_scope' - Datenbank-Sicherung wird übersprungen." | tee -a "$log_file_name"
    fi

    # Dateien zippen, nur wenn Umfang alles oder dateien
    print_backup_step "Schritt 3: Datei-Sicherung (ZIP)" "$log_file_name"
    if [ "$run_scope" == "alles" ] || [ "$run_scope" == "dateien" ]; then
        if [ "$source_files_dir" != "" ]
        then
            if [ ! -d "$source_files_dir" ]; then
                echo "Warnung: Website-Verzeichnis '$source_files_dir' existiert nicht oder ist kein Verzeichnis." | tee -a "$log_file_name" >&2
                project_errors+=("Website-Verzeichnis '$source_files_dir' existiert nicht")
                project_status="fehler"
                project_exitcode=2
            elif ! [ -x "$(command -v zip)" ]; then
                echo 'Fehler: zip ist nicht installiert.' | tee -a "$log_file_name" >&2
                echo 'Website-Dateien konnten nicht gesichert werden.' | tee -a "$log_file_name"
                project_errors+=("zip ist nicht installiert, Datei-Sicherung nicht möglich")
                project_status="fehler"
                project_exitcode=2
            else
                local zip_target="$dateien_dateiname$dateiendung_zip"
                # Liegt unter diesem Namen schon eine Datei, stammt sie nicht aus diesem Lauf und wird nie angefasst.
                local zip_vorher_da="false"
                [ -e "$zip_target" ] && zip_vorher_da="true"
                echo "ZIP-Datei von Dateien im Website-Verzeichnis ($source_files_dir) erstellen: $zip_target ..." | tee -a "$log_file_name"
                local zip_files_status=0

                # Liegt der Skriptordner (und damit die Backup-Ordner) innerhalb des zu sichernden Website-Ordners,
                # würden frühere Backups in jedes neue ZIP mit eingepackt. Diese Ordner daher automatisch ausschließen.
                build_self_exclude_patterns "$source_files_dir"
                if [ "${#SELF_EXCLUDE_PATTERNS[@]}" -gt 0 ]; then
                    echo " Hinweis: Skriptordner liegt im Website-Ordner - Backup-, Log- und Statusordner des Skripts werden automatisch ausgeschlossen." | tee -a "$log_file_name"
                    if [ "${#source_files_dir_ignore[@]}" -gt 0 ] && [ "${source_files_dir_ignore[0]}" != "" ]; then
                        source_files_dir_ignore+=("${SELF_EXCLUDE_PATTERNS[@]}")
                    else
                        source_files_dir_ignore=("${SELF_EXCLUDE_PATTERNS[@]}")
                    fi
                fi

                if [ "${#source_files_dir_ignore[@]}" -gt "0" ] && [ "${source_files_dir_ignore[0]}" != "" ]
                then
                    echo " ausgeschlossene(r) Ordner: ${source_files_dir_ignore[*]}" | tee -a "$log_file_name"
                    zip -rq -y "$zip_target" "$source_files_dir" -x "${source_files_dir_ignore[@]}" 2>> "$log_file_name"
                    zip_files_status=$?
                else
                    zip -rq -y "$zip_target" "$source_files_dir" 2>> "$log_file_name"
                    zip_files_status=$?
                fi

                if [ "$zip_files_status" -eq 0 ]; then
                    echo "erledigt: $zip_target" | tee -a "$log_file_name"

                    # Vorheriges Backup für Größenvergleich ermitteln
                    local prev_files_file=""
                    prev_files_file=$(ls -t "$backup_destiantion"${projekt_basis_dateiname}_*_files.zip 2>/dev/null | grep -v "$zip_target" | head -n 1)

                    # Selbstprüfung des Datei-ZIPs durchführen
                    verify_backup "$zip_target" "files" "" "" "$prev_files_file" "$log_file_name"
                    local v_files_status=$?
                    local files_bytes
                    files_bytes="$(get_file_size_bytes "$zip_target")"

                    created_files_paths+=("$zip_target")
                    created_files_types+=("files")
                    created_files_dbnames+=("")
                    created_files_bytes+=("$files_bytes")

                    if [ "$v_files_status" -eq 0 ]; then
                        created_files_verified+=("true")
                        echo "Selbstprüfung für '$zip_target': ERFOLGREICH" | tee -a "$log_file_name"
                    elif [ "$v_files_status" -eq 1 ]; then
                        created_files_verified+=("true")
                        echo "Selbstprüfung für '$zip_target': MIT WARNUNG BESTANDEN" | tee -a "$log_file_name"
                        project_warnings+=("Größenabweichung zu vorherigem Datei-Backup > 30%")
                        [ "$project_exitcode" -lt 1 ] && project_exitcode=1
                        [ "$project_status" == "ok" ] && project_status="warnung"
                    else
                        created_files_verified+=("false")
                        echo "Selbstprüfung für '$zip_target': FEHLGESCHLAGEN" | tee -a "$log_file_name" >&2
                        project_errors+=("Selbstprüfung für Datei-ZIP fehlgeschlagen")
                        project_status="fehler"
                        project_exitcode=2
                        if mark_backup_file_defect "$zip_target" "$log_file_name"; then
                            created_files_paths[$(( ${#created_files_paths[@]} - 1 ))]="$MARKED_DEFECT_FILE"
                        fi
                    fi
                else
                    # 12 = zip hatte nichts zu tun (Ordner leer oder alles ausgeschlossen), 18 = Dateien nicht lesbar.
                    # In keinem Fall liegt ein vollständiges Archiv vor.
                    local zip_grund="Exit-Code: $zip_files_status"
                    [ "$zip_files_status" -eq 12 ] && zip_grund="keine Dateien zum Sichern gefunden, Exit-Code: 12"
                    [ "$zip_files_status" -eq 18 ] && zip_grund="einzelne Dateien waren nicht lesbar, Exit-Code: 18"
                    echo "Fehler: zip beendete mit Exit-Code $zip_files_status ($zip_grund)" | tee -a "$log_file_name" >&2
                    project_errors+=("ZIP-Erstellung für Website-Dateien fehlgeschlagen ($zip_grund)")
                    project_status="fehler"
                    project_exitcode=2
                    # Ein halbes Archiv darf nicht wie ein Backup aussehen: weder für die Aufbewahrung noch für die Übertragung.
                    if [ -f "$zip_target" ] && [ "$zip_vorher_da" != "true" ]; then
                        local zip_rest="$zip_target"
                        if mark_backup_file_defect "$zip_target" "$log_file_name"; then
                            zip_rest="$MARKED_DEFECT_FILE"
                        elif rm -f "$zip_target" 2>/dev/null && [ ! -e "$zip_target" ]; then
                            # Ließ sich das halbe Archiv nicht umbenennen, wird es entfernt: Unter seinem normalen
                            # Namen würde es später als Backup zählen.
                            echo "  -> Unvollständiges Archiv entfernt: $(basename "$zip_target")" | tee -a "$log_file_name" >&2
                            zip_rest=""
                        else
                            echo "FEHLER: Das unvollständige Archiv '$zip_target' ließ sich weder umbenennen noch entfernen. Bitte von Hand löschen, es ist kein Backup." | tee -a "$log_file_name" >&2
                            project_errors+=("Unvollständiges Archiv liegt weiter unter normalem Namen: $(basename "$zip_target")")
                        fi
                        if [ -n "$zip_rest" ]; then
                            created_files_paths+=("$zip_rest")
                            created_files_types+=("files")
                            created_files_dbnames+=("")
                            created_files_bytes+=("$(get_file_size_bytes "$zip_rest")")
                            created_files_verified+=("false")
                        fi
                    fi
                fi
                echo | tee -a "$log_file_name"
            fi
        fi
    else
        echo "Umfang '$run_scope' - Datei-Sicherung wird übersprungen." | tee -a "$log_file_name"
        echo | tee -a "$log_file_name"
    fi

    # Dateien per rsync synchronisieren / per sftp übertragen
    if [ "$rsync_host" != "" ] || [ "$sftp_host" != "" ]; then
        print_backup_step "Schritt 4: Externe Übertragung" "$log_file_name"
    fi
    if [ "$rsync_host" != "" ]
    then
        transmitted_method="rsync"
        echo "Dateien zu entferntem Server synchronisieren (rsync, Port $rsync_port)..." | tee -a "$log_file_name"
        echo " lokaler Ordner: $backup_destiantion" | tee -a "$log_file_name"
        echo " entfernter Ordner: $rsync_directory" | tee -a "$log_file_name"
        build_rsync_ssh_cmd "$rsync_host" "$rsync_port" "$rsync_key" "$rsync_password"
        local rsync_ssh_cmd="$RSYNC_SSH_CMD"
        if [ -n "$rsync_password" ]; then
            run_with_ssh_password "$rsync_password" rsync -rltDvzr -e "$rsync_ssh_cmd" --exclude='.htaccess' --exclude='*.defekt' --exclude='*.tmp.*' --progress "$backup_destiantion" "$rsync_user@$rsync_host:$rsync_directory" 2>&1 | tee -a "$log_file_name"
        else
            rsync -rltDvzr -e "$rsync_ssh_cmd" --exclude='.htaccess' --exclude='*.defekt' --exclude='*.tmp.*' --progress "$backup_destiantion" "$rsync_user@$rsync_host:$rsync_directory" 2>&1 | tee -a "$log_file_name"
        fi
        local rsync_status="${PIPESTATUS[0]}"

        # Wurden die Daten übertragen?
        if [ "$rsync_status" -eq 0 ]
        then
          transmitted='true'
          transmitted_ok='true'
          echo "rsync-Synchronisation erfolgreich abgeschlossen." | tee -a "$log_file_name"
        else
          transmitted=''
          transmitted_ok='false'
          uebertragung_gescheitert='true'
          echo "Fehler bei der rsync-Synchronisation (Status: $rsync_status)" | tee -a "$log_file_name" >&2
          project_warnings+=("rsync-Übertragung fehlgeschlagen (Status: $rsync_status)")
          [ "$project_exitcode" -lt 1 ] && project_exitcode=1
          [ "$project_status" == "ok" ] && project_status="warnung"
        fi
    fi
    echo | tee -a "$log_file_name"

    # Dateien per sftp kopieren sftp
    if [ "$sftp_host" != "" ]
    then
        transmitted_method="sftp"
        echo "Dateien auf entfernten Server kopieren (sftp, Port $sftp_port)..." | tee -a "$log_file_name"
        # batchfile für sftp erstellen
        local sftp_batchfile="$basename/.${projekt_basis_dateiname}_sftp_upload_batchfile_$$"
        touch "$sftp_batchfile"
        chmod 600 "$sftp_batchfile" 2>/dev/null || true
        register_temp_file "$sftp_batchfile"

        # Vorhandene Dateien auf dem Zielserver ermitteln, damit nicht bei jedem Lauf der komplette
        # Backup-Bestand erneut hochgeladen wird. Schlägt die Abfrage fehl, wird wie bisher alles übertragen.
        local remote_list_ok="false"
        if sftp_list_remote_files "$sftp_host" "$sftp_port" "$sftp_user" "$sftp_key" "$sftp_password" "$sftp_directory" "$sftp_path_to_ssh_binary"; then
            remote_list_ok="true"
        else
            echo " Hinweis: Dateiliste des Zielservers nicht abrufbar - es werden alle lokalen Backup-Dateien übertragen." | tee -a "$log_file_name"
        fi
        local sftp_put_count=0
        local sftp_skip_count=0

        if [ "$sftp_directory" != "" ]
        then
            echo "cd \"$sftp_directory\"" > "$sftp_batchfile"
        else
            : > "$sftp_batchfile"
        fi

        local file_path
        local filename
        for file_path in "$backup_destiantion"*; do
            [ -f "$file_path" ] || continue
            filename="$(basename "$file_path")"
            # Nur gültige Backup-Dateien dieses Projekts übertragen (keine .htaccess, keine *.defekt, keine Fremddateien)
            parse_backup_filename "$filename" "$projekt_basis_dateiname" || continue

            if [ "$remote_list_ok" = "true" ]; then
                local local_size
                local_size="$(get_file_size_bytes "$file_path")"
                local already_there="false"
                local rl_i
                for ((rl_i=0; rl_i<${#SFTP_LIST_NAMES[@]}; rl_i++)); do
                    if [ "${SFTP_LIST_NAMES[$rl_i]}" = "$filename" ] && [ "${SFTP_LIST_SIZES[$rl_i]}" = "$local_size" ]; then
                        already_there="true"
                        break
                    fi
                done
                if [ "$already_there" = "true" ]; then
                    sftp_skip_count=$((sftp_skip_count + 1))
                    continue
                fi
            fi
            echo "put \"$file_path\"" >> "$sftp_batchfile"
            sftp_put_count=$((sftp_put_count + 1))
        done
        echo "exit" >> "$sftp_batchfile"
        echo " zu übertragen: $sftp_put_count Datei(en), bereits vollständig auf dem Zielserver: $sftp_skip_count" | tee -a "$log_file_name"

        # hier ist der eigentliche upload auf den backup-server
        local sftp_status=0
        if [ "$sftp_put_count" -gt 0 ]; then
            build_ssh_common_opts "$sftp_host" "$sftp_port" "$sftp_key" "$sftp_password" "$sftp_path_to_ssh_binary"
            local sftp_upload_opts=("${SSH_COMMON_OPTS[@]}")
            if [ -n "$sftp_password" ]; then
                run_with_ssh_password "$sftp_password" sftp ${sftp_path_to_ssh_binary:+-S "$sftp_path_to_ssh_binary"} "${sftp_upload_opts[@]}" -b "$sftp_batchfile" "$sftp_user@$sftp_host" 2>&1 | tee -a "$log_file_name"
            else
                sftp ${sftp_path_to_ssh_binary:+-S "$sftp_path_to_ssh_binary"} "${sftp_upload_opts[@]}" -b "$sftp_batchfile" "$sftp_user@$sftp_host" 2>&1 | tee -a "$log_file_name"
            fi
            sftp_status="${PIPESTATUS[0]}"
        fi

        # Wurden die Daten übertragen?
        if [ "$sftp_status" -eq 0 ]
        then
          transmitted='true'
          transmitted_ok='true'
          echo "sftp-Übertragung erfolgreich abgeschlossen." | tee -a "$log_file_name"
        else
          transmitted=''
          transmitted_ok='false'
          uebertragung_gescheitert='true'
          echo "Fehler bei der sftp-Übertragung (Status: $sftp_status)" | tee -a "$log_file_name" >&2
          project_warnings+=("sftp-Übertragung fehlgeschlagen (Status: $sftp_status)")
          [ "$project_exitcode" -lt 1 ] && project_exitcode=1
          [ "$project_status" == "ok" ] && project_status="warnung"
        fi

        # Dokumentation in logfile
        echo "sftp batchfile content:" >> "$log_file_name"
        echo "-----" >> "$log_file_name"
        cat "$sftp_batchfile" >> "$log_file_name" 2>/dev/null || true
        echo "-----" >> "$log_file_name"

        # batch file löschen
        rm -f "$sftp_batchfile"
        echo | tee -a "$log_file_name"
    fi

    # Sind zwei Ziele eingerichtet (rsync und sftp), gilt die Übertragung nur als gelungen, wenn beide gelungen
    # sind. Sonst würde ein gelungenes sftp ein gescheitertes rsync überdecken, und die lokalen Backups
    # würden gelöscht, obwohl ein Ziel sie nicht hat.
    if [ "$uebertragung_gescheitert" = "true" ]; then
        transmitted=''
        transmitted_ok='false'
    fi

    # Dateien löschen, wenn erfolgreich übermittelt wurde (Prüfung lief vorher)
    if [ "$delete_if_transmitted" == "true" ] && [ "$transmitted" == "true" ] && [ "$transmitted_ok" == "true" ] && [ "$project_exitcode" -lt 2 ]
    then
        print_backup_step "Schritt 5: Lokale Bereinigung nach Übertragung" "$log_file_name"
        echo "Dateien in $backup_destiantion werden nach erfolgreicher Übertragung gelöscht ..." | tee -a "$log_file_name"
        if [ -n "$backup_destiantion" ] && [ -d "$backup_destiantion" ]; then
            # Nur die übertragenen Backup-Dateien dieses Projekts löschen - .htaccess, als defekt markierte
            # Dateien und Fremddateien bleiben unangetastet.
            local del_path
            for del_path in "$backup_destiantion"*; do
                [ -f "$del_path" ] || continue
                if parse_backup_filename "$(basename "$del_path")" "$projekt_basis_dateiname"; then
                    rm -f "$del_path" && echo "$del_path" | tee -a "$log_file_name"
                fi
            done
            local_deleted="true"
        fi
        echo "erledigt." | tee -a "$log_file_name"
        echo | tee -a "$log_file_name"
        echo
    fi

    # Aufbewahrungsregeln (Retention / Großvater-Vater-Sohn) ausführen
    print_backup_step "Schritt 6: Aufbewahrungsregeln (Retention)" "$log_file_name"
    resolve_retention_settings
    local ret_mode="$RET_MODE"

    if [ "$ret_mode" != "staffel" ]; then
        echo "Hinweis: Aufbewahrungsmodus steht auf '$ret_mode'. Die Großvater-Vater-Sohn-Staffelung (RETENTION_MODE='staffel') ist verfügbar." | tee -a "$log_file_name"
        echo | tee -a "$log_file_name"
    fi

    local ret_lokal_behalten=0
    local ret_lokal_geloescht=0
    local ret_lokal_frei_bytes=0
    local ret_remote_behalten=0
    local ret_remote_geloescht=0
    local ret_remote_frei_bytes=0
    local ret_remote_fehler_json="null"

    if [ "$project_exitcode" -ge 2 ] || [ "$project_status" == "fehler" ]; then
        echo "Sicherheitshinweis: Backup-Lauf fehlerhaft (Exit-Code: $project_exitcode) - Aufbewahrungsbereinigung (Retention) wird aus Sicherheitsgründen übersprungen." | tee -a "$log_file_name"
        echo | tee -a "$log_file_name"
    else
        # 1. Lokale Bereinigung (nur wenn DELETE_IF_TRANSMITTED nicht aktiv war)
        if [ "$local_deleted" == "true" ]; then
            # Auch ohne lokale Sätze: defekt markierte Dateien und alte Logs aufräumen
            cleanup_defect_backup_files "$backup_destiantion" "$projekt_basis_dateiname" "$log_file_name"
            cleanup_old_project_logs "$projekt_basis_dateiname" "$( [ "$RET_DAILY" -lt 30 ] && echo 30 || echo "$RET_DAILY" )"
        fi
        if [ "$local_deleted" != "true" ]; then
            echo "Aufbewahrungsbereinigung (Retention: Modus '$ret_mode') für lokale Backups ausführen ..." | tee -a "$log_file_name"
            apply_retention_local "$project_env_file" "false" "$log_file_name" "true"
            ret_lokal_behalten="$RETENTION_LOCAL_KEPT"
            ret_lokal_geloescht="$RETENTION_LOCAL_DELETED"
            ret_lokal_frei_bytes="$RETENTION_LOCAL_FREED_BYTES"
            echo "Lokale Retention abgeschlossen: $ret_lokal_behalten behalten, $ret_lokal_geloescht gelöscht ($(format_bytes_human "$ret_lokal_frei_bytes") freigegeben)." | tee -a "$log_file_name"
            echo | tee -a "$log_file_name"
        fi

        # 2. Remote Bereinigung (falls konfiguriert und RETENTION_REMOTE != 'no')
        if { [ -n "$sftp_host" ] || [ -n "$rsync_host" ]; } && [ "$transmitted_ok" != "true" ]; then
            # Ist das neue Backup nicht angekommen, wird auf dem Zielserver nichts gelöscht: Sonst verschwänden dort
            # alte Sätze, ohne dass ein neuer dazugekommen ist.
            echo "Sicherheitshinweis: Übertragung in diesem Lauf nicht gelungen - Aufbewahrungsbereinigung auf dem Zielserver wird übersprungen." | tee -a "$log_file_name"
            echo | tee -a "$log_file_name"
        elif [ -n "$sftp_host" ] || [ -n "$rsync_host" ]; then
            echo "Aufbewahrungsbereinigung (Retention: Modus '$ret_mode') für entfernte Backups ausführen ..." | tee -a "$log_file_name"
            if ! apply_retention_remote "$project_env_file" "false" "$log_file_name" "true"; then
                project_warnings+=("Remote-Aufbewahrungsbereinigung fehlgeschlagen: $RETENTION_REMOTE_ERROR")
                [ "$project_exitcode" -lt 1 ] && project_exitcode=1
                [ "$project_status" == "ok" ] && project_status="warnung"
                [ -n "$RETENTION_REMOTE_ERROR" ] && ret_remote_fehler_json="\"$(json_escape "$RETENTION_REMOTE_ERROR")\""
            fi
            ret_remote_behalten="$RETENTION_REMOTE_KEPT"
            ret_remote_geloescht="$RETENTION_REMOTE_DELETED"
            ret_remote_frei_bytes="$RETENTION_REMOTE_FREED_BYTES"
            echo "Remote Retention abgeschlossen: $ret_remote_behalten behalten, $ret_remote_geloescht gelöscht ($(format_bytes_human "$ret_remote_frei_bytes") freigegeben)." | tee -a "$log_file_name"
            echo | tee -a "$log_file_name"
        fi
    fi

    local project_ended_time
    project_ended_time="$(date +"%Y-%m-%d %H:%M:%S")"
    local project_ended_s
    project_ended_s="$(date +%s)"
    local project_duration_s=$((project_ended_s - project_started_s))

    # Maschinenlesbaren Status schreiben (<scriptordner>/status/<PROJEKT_BASIS_DATEINAME>.last.json)
    local status_dir="$basename/status"
    ensure_webroot_protection "$status_dir" "deny_all"
    local status_file="$status_dir/${projekt_basis_dateiname}.last.json"

    local project_valid_bytes=0
    local project_valid_files=0
    local project_defect_files=0
    local project_summary_lines=()

    local dateien_json="["
    local df_first=1
    local df_i
    for ((df_i=0; df_i<${#created_files_paths[@]}; df_i++)); do
        if [ "$df_first" -eq 1 ]; then
            df_first=0
        else
            dateien_json+=", "
        fi
        local f_path="${created_files_paths[$df_i]}"
        local f_typ="${created_files_types[$df_i]}"
        local f_dbname="${created_files_dbnames[$df_i]}"
        local f_bytes="${created_files_bytes[$df_i]}"
        local f_geprueft="${created_files_verified[$df_i]}"
        [[ "$f_bytes" =~ ^[0-9]+$ ]] || f_bytes=0
        local f_human
        f_human="$(format_bytes_human "$f_bytes")"
        local f_name
        f_name="$(basename "$f_path")"
        local f_typ_label="$f_typ"
        if [ "$f_typ" == "db" ] && [ -n "$f_dbname" ]; then
            f_typ_label="Datenbank: $f_dbname"
        elif [ "$f_typ" == "files" ]; then
            f_typ_label="Dateien"
        fi
        local f_status_note=""
        if [ "$f_geprueft" != "true" ]; then
            f_status_note=", DEFEKT"
            project_defect_files=$((project_defect_files + 1))
        else
            project_valid_bytes=$((project_valid_bytes + f_bytes))
            project_valid_files=$((project_valid_files + 1))
            if [ "$local_deleted" == "true" ]; then
                f_status_note=", übertragen & lokal gelöscht"
            fi
        fi
        local summary_item="${f_name}: ${f_human} (${f_typ_label}${f_status_note})"
        project_summary_lines+=("$summary_item")
        all_backup_summary_projects+=("$project_name")
        all_backup_summary_items+=("$summary_item")

        local db_name_val="null"
        [ -n "$f_dbname" ] && db_name_val="\"$(json_escape "$f_dbname")\""

        dateien_json+="{\"pfad\": \"$(json_escape "$f_path")\", \"typ\": \"$f_typ\", \"db_name\": $db_name_val, \"bytes\": $f_bytes, \"groesse_lesbar\": \"$(json_escape "$f_human")\", \"geprueft\": $f_geprueft}"
    done
    dateien_json+="]"

    total_backup_valid_bytes=$(( ${total_backup_valid_bytes:-0} + project_valid_bytes ))
    total_backup_valid_files=$(( ${total_backup_valid_files:-0} + project_valid_files ))
    total_backup_defect_files=$(( ${total_backup_defect_files:-0} + project_defect_files ))

    local project_valid_human
    project_valid_human="$(format_bytes_human "$project_valid_bytes")"

    local warnungen_json
    warnungen_json="$(json_string_array ${project_warnings[@]+"${project_warnings[@]}"})"
    local hinweise_json
    hinweise_json="$(json_string_array ${project_hints[@]+"${project_hints[@]}"})"
    local fehler_json
    fehler_json="$(json_string_array ${project_errors[@]+"${project_errors[@]}"})"

    local uebertragen_methode_val="null"
    [ -n "$transmitted_method" ] && uebertragen_methode_val="\"$transmitted_method\""
    local uebertragen_ok_val="false"
    [ "$transmitted_ok" == "true" ] && uebertragen_ok_val="true"

    local lokal_geloescht_val="false"
    [ "$local_deleted" == "true" ] && lokal_geloescht_val="true"

    local current_project_json
    current_project_json=$(cat <<EOF
{
  "projekt": "$(json_escape "$project_name")",
  "gestartet": "$project_started_time",
  "beendet": "$project_ended_time",
  "dauer_s": $project_duration_s,
  "scope": "$run_scope",
  "status": "$project_status",
  "exitcode": $project_exitcode,
  "dateien": $dateien_json,
  "gesamt_bytes": $project_valid_bytes,
  "gesamt_groesse_lesbar": "$(json_escape "$project_valid_human")",
  "uebertragen": {
    "methode": $uebertragen_methode_val,
    "ok": $uebertragen_ok_val
  },
  "retention": {
    "modus": "$ret_mode",
    "lokal": {
      "behalten": $ret_lokal_behalten,
      "geloescht": $ret_lokal_geloescht,
      "frei_bytes": $ret_lokal_frei_bytes
    },
    "remote": {
      "behalten": $ret_remote_behalten,
      "geloescht": $ret_remote_geloescht,
      "frei_bytes": $ret_remote_frei_bytes,
      "fehler": $ret_remote_fehler_json
    }
  },
  "lokal_geloescht": $lokal_geloescht_val,
  "warnungen": $warnungen_json,
  "hinweise": $hinweise_json,
  "fehler": $fehler_json,
  "logdatei": "$(json_escape "$log_file_name")"
}
EOF
)
    # Erst vollständig in eine Nachbardatei schreiben, dann umbenennen: Wer die Statusdatei liest, sieht nie eine
    # halbe, und ein Abbruch mittendrin lässt die vorige stehen.
    local status_tmp="${status_file}.tmp.$$"
    if ( umask 077; printf '%s\n' "$current_project_json" > "$status_tmp" ) 2>/dev/null && mv -f "$status_tmp" "$status_file" 2>/dev/null; then
        chmod 600 "$status_file" 2>/dev/null || true
    else
        rm -f "$status_tmp" 2>/dev/null
        echo "Warnung: Statusdatei '$status_file' konnte nicht geschrieben werden. Dort steht weiter der Stand des vorigen Laufs." | tee -a "$log_file_name" >&2
        [ "$project_exitcode" -lt 1 ] && project_exitcode=1
    fi

    all_project_json_results+=("$current_project_json")

    local cur_overall="${overall_exitcode:-0}"
    if [ "$project_exitcode" -gt "$cur_overall" ]; then
        overall_exitcode="$project_exitcode"
    fi

    # Healthchecks.io Status-Ping (/<exitcode>) senden
    if [ -n "$healthcheck_url" ]; then
        send_healthcheck_ping "$healthcheck_url" "$project_exitcode" "$log_file_name"
    fi

    # Zusammenfassung für dieses Projekt ins Log schreiben
    {
        echo "--------------------------------------------------"
        echo "Zusammenfassung für Projekt '$project_name':"
        echo "  Dauer: $project_duration_s Sekunden"
        if [ "${#project_summary_lines[@]}" -gt 0 ]; then
            if [ "$project_defect_files" -gt 0 ]; then
                echo "  Backup-Dateien: $project_valid_human ($project_valid_files gültige Datei(en), $project_defect_files defekt)"
            else
                echo "  Backup-Dateien: $project_valid_human ($project_valid_files Datei(en))"
            fi
            local p_sum_item
            for p_sum_item in "${project_summary_lines[@]}"; do
                echo "    - $p_sum_item"
            done
        else
            echo "  Backup-Dateien: keine (0 B)"
        fi
        echo "--------------------------------------------------"
    } >> "$log_file_name"

    echo | tee -a "$log_file_name"
    release_project_lock "$projekt_basis_dateiname"
    return "$project_exitcode"
}
################################
################################
################################
## Selbst-Aktualisierung (Self-Update) aus dem öffentlichen GitHub-Repository
#
# Grundsätze:
#   - Es werden ausschließlich getaggte Versionen (vX.Y.Z) installiert, niemals der aktuelle Entwicklungsstand.
#   - Eine Aktualisierung passiert nie automatisch, sondern nur auf ausdrücklichen Aufruf (--self-update / Hauptmenü).
#   - Jede heruntergeladene Datei wird vor dem Austausch geprüft (Shebang, bash -n, Versionsnummer passt zum Tag).
#   - Die bisherige Version bleibt im Ordner .vorversion/ erhalten (--self-update-rollback).
#   - Der Austausch erfolgt atomar per mv im selben Verzeichnis.

# Quelle der Aktualisierung (per Umgebungsvariable überschreibbar, z. B. für einen Fork oder für Tests)
SELF_UPDATE_REPO="${BACKUP_UPDATE_REPO:-livelongandprosper/gw_backup_script_bash}"
SELF_UPDATE_API_URL="${BACKUP_UPDATE_API_URL:-https://api.github.com/repos/$SELF_UPDATE_REPO/tags?per_page=100}"
SELF_UPDATE_RAW_BASE="${BACKUP_UPDATE_RAW_BASE:-https://raw.githubusercontent.com/$SELF_UPDATE_REPO}"
# Dateien, die gemeinsam aktualisiert werden (die erste ist dieses Skript selbst)
SELF_UPDATE_FILES=("backup_full_db_files_zip.sh" "update_wp.sh")
SELF_UPDATE_BACKUP_DIRNAME=".vorversion"

# Lädt eine URL in eine Datei (curl bevorzugt, wget als Ersatz). Parameter: url zieldatei [timeout_s]
# Nur https:// (auch bei Weiterleitungen) oder eine lokale Datei (file://, für Tests und eigene Spiegel).
# Rückgabewert 3: Adresse nicht erlaubt.
function http_fetch_to_file() {
    local url="$1"
    local out_file="$2"
    local timeout_s="${3:-30}"
    case "$url" in
        https://*|file://*) ;;
        *) echo "  [FEHLER] Adresse nicht erlaubt (nur https://): $url" >&2; return 3 ;;
    esac
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --proto '=https,file' --proto-redir '=https' --connect-timeout "$timeout_s" --max-time "$timeout_s" -o "$out_file" "$url" 2>/dev/null
        return $?
    elif command -v wget >/dev/null 2>&1; then
        [[ "$url" == https://* ]] || return 3
        wget -q --https-only -O "$out_file" --timeout="$timeout_s" --tries=1 "$url" 2>/dev/null
        return $?
    fi
    return 127
}

# Prüft, ob eine Zeichenkette eine Versionsangabe X.Y.Z ist (ein führendes "v" ist erlaubt)
function is_release_version() {
    [[ "$1" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# Vergleicht zwei Versionen X.Y.Z. Rückgabewert 0, wenn $1 neuer ist als $2
function version_is_newer() {
    local a="${1#v}"
    local b="${2#v}"
    local a1 a2 a3 b1 b2 b3
    IFS='.' read -r a1 a2 a3 <<< "$a"
    IFS='.' read -r b1 b2 b3 <<< "$b"
    a1=$((10#${a1:-0})); a2=$((10#${a2:-0})); a3=$((10#${a3:-0}))
    b1=$((10#${b1:-0})); b2=$((10#${b2:-0})); b3=$((10#${b3:-0}))
    if [ "$a1" -ne "$b1" ]; then [ "$a1" -gt "$b1" ]; return $?; fi
    if [ "$a2" -ne "$b2" ]; then [ "$a2" -gt "$b2" ]; return $?; fi
    [ "$a3" -gt "$b3" ]
}

# Ermittelt das neueste Versions-Tag des Repositories.
# Rückgabe via globale Variable SELF_UPDATE_LATEST_TAG (z. B. "v2.4.0"); Rückgabewert:
#   0 = Tag gefunden, 1 = Abruf fehlgeschlagen, 2 = keine Versions-Tags vorhanden
function fetch_latest_release_tag() {
    local timeout_s="${1:-15}"
    SELF_UPDATE_LATEST_TAG=""

    local tags_file
    tags_file="$(mktemp 2>/dev/null || mktemp -t 'selfupd')" || return 1
    register_temp_file "$tags_file"
    if ! http_fetch_to_file "$SELF_UPDATE_API_URL" "$tags_file" "$timeout_s" || [ ! -s "$tags_file" ]; then
        rm -f "$tags_file"
        return 1
    fi

    local best=""
    local tag_name
    while IFS= read -r tag_name; do
        is_release_version "$tag_name" || continue
        if [ -z "$best" ] || version_is_newer "$tag_name" "$best"; then
            best="$tag_name"
        fi
    done <<< "$(tr ',{}' '\n\n\n' < "$tags_file" | sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
    rm -f "$tags_file"

    [ -n "$best" ] || return 2
    SELF_UPDATE_LATEST_TAG="$best"
    return 0
}

# Liest die Versionsnummer (SCRIPT_VERSION='X.Y.Z') aus einer Skriptdatei
function read_script_version_from_file() {
    sed -n "s/^SCRIPT_VERSION='\([0-9][0-9.]*\)'.*/\1/p" "$1" 2>/dev/null | head -n 1
}

# Kurzer, stiller Hinweis auf eine neuere Version (nur bei manuellem Aufruf im Terminal).
# Netzwerkfehler werden ignoriert; es wird nichts verändert.
function show_update_hint_if_available() {
    [ "${BACKUP_NO_UPDATE_CHECK:-}" = "1" ] && return 0
    [ -d "$basename/.git" ] && return 0
    fetch_latest_release_tag 4 || return 0
    if version_is_newer "$SELF_UPDATE_LATEST_TAG" "$SCRIPT_VERSION"; then
        echo
        printf "%bHinweis: Version %s ist verfügbar (installiert: %s).%b\n" "${CLR_YELLOW}${CLR_BOLD}" "${SELF_UPDATE_LATEST_TAG#v}" "$SCRIPT_VERSION" "${CLR_RESET}"
        echo "         Aktualisieren über Hauptmenüpunkt 12 oder: $0 --self-update"
    fi
    return 0
}

# Gibt aus einer CHANGELOG.md die Abschnitte aller Versionen aus, die neuer als $2 sind (höchstens $3 Zeilen)
function print_changelog_excerpt() {
    local changelog_file="$1"
    local current_version="$2"
    local max_lines="${3:-40}"
    [ -s "$changelog_file" ] || return 0

    local printing=0
    local printed=0
    local line
    while IFS= read -r line; do
        if [[ "$line" =~ ^##[[:space:]]+\[([0-9]+\.[0-9]+\.[0-9]+)\] ]]; then
            if version_is_newer "${BASH_REMATCH[1]}" "$current_version"; then
                printing=1
            else
                break
            fi
        fi
        if [ "$printing" -eq 1 ]; then
            if [ "$printed" -ge "$max_lines" ]; then
                echo "  [...] (vollständig in CHANGELOG.md)"
                break
            fi
            # Sehr lange Zeilen für die Terminalausgabe kürzen
            if [ "${#line}" -gt 160 ]; then
                echo "  ${line:0:157}..."
            else
                echo "  $line"
            fi
            printed=$((printed + 1))
        fi
    done < "$changelog_file"
}

# Prüft, ob gerade ein Backup-Lauf in diesem Skriptordner aktiv ist (Sperre eines lebenden Prozesses)
function any_backup_lock_active() {
    local lock_dir
    for lock_dir in "$basename"/.*.backup.lock; do
        [ -d "$lock_dir" ] || continue
        local lock_pid=""
        lock_pid="$(cat "$lock_dir/pid.lock" 2>/dev/null || true)"
        if [[ "$lock_pid" =~ ^[0-9]+$ ]] && [ "$lock_pid" != "$$" ] && kill -0 "$lock_pid" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

# Prüft eine heruntergeladene Skriptdatei. Parameter: datei dateiname erwartete_version (leer = nicht prüfen)
function validate_downloaded_script() {
    local file="$1"
    local name="$2"
    local expected_version="${3:-}"

    if [ ! -s "$file" ]; then
        echo "  [FEHLER] $name: Download ist leer." >&2
        return 1
    fi
    local first_line=""
    IFS= read -r first_line < "$file" || true
    if [[ "$first_line" != '#!/bin/bash'* ]] && [[ "$first_line" != '#!/usr/bin/env bash'* ]]; then
        echo "  [FEHLER] $name: Datei ist kein Bash-Skript (unerwarteter Inhalt, z. B. eine Fehlerseite)." >&2
        return 1
    fi
    if ! bash -n "$file" 2>/dev/null; then
        echo "  [FEHLER] $name: Syntaxprüfung (bash -n) fehlgeschlagen." >&2
        return 1
    fi
    if [ -n "$expected_version" ]; then
        local found_version=""
        found_version="$(read_script_version_from_file "$file")"
        if [ "$found_version" != "$expected_version" ]; then
            echo "  [FEHLER] $name: Versionsnummer in der Datei ('${found_version:-keine}') passt nicht zum Tag ('$expected_version')." >&2
            return 1
        fi
    fi
    # Hier wird nichts von der neuen Datei ausgeführt: Der Probelauf folgt erst nach der Zustimmung
    # (probe_downloaded_script), damit ein manipulierter Download bei „Nein“ nie läuft.
    return 0
}

# Probelauf der neuen Version (--help). Läuft erst, wenn der Austausch bestätigt ist. Parameter: datei dateiname
function probe_downloaded_script() {
    if ! BACKUP_NO_UPDATE_CHECK=1 bash "$1" --help >/dev/null 2>&1 < /dev/null; then
        echo "  [FEHLER] $2: Probelauf (--help) der neuen Version fehlgeschlagen." >&2
        return 1
    fi
    return 0
}

# Aktualisiert die Skripte auf die neueste getaggte Version.
# Parameter: $1 = "true", wenn die Rückfrage übersprungen werden soll (--yes)
# Rückgabewert: 0 = aktualisiert oder bereits aktuell, 1 = vom Benutzer abgebrochen, 2 = Fehler (nichts verändert)
function run_self_update() {
    local assume_yes="${1:-false}"

    echo "======================================"
    echo "Selbst-Aktualisierung (Self-Update)"
    echo "======================================"
    echo "Installierte Version: $SCRIPT_VERSION"
    echo "Quelle:               $SELF_UPDATE_REPO (nur getaggte Versionen)"

    if [ -d "$basename/.git" ]; then
        echo "Dieser Ordner ist ein Git-Arbeitsverzeichnis ($basename/.git). Hier wird nicht per Self-Update" >&2
        echo "aktualisiert, damit keine lokalen Änderungen überschrieben werden. Bitte 'git pull' verwenden." >&2
        return 2
    fi
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        echo "FEHLER: Weder 'curl' noch 'wget' ist verfügbar - Self-Update nicht möglich." >&2
        return 2
    fi
    if [ ! -w "$basename" ] || [ ! -w "$basename/${SELF_UPDATE_FILES[0]}" ]; then
        echo "FEHLER: Skriptordner oder Skriptdatei ist nicht beschreibbar ($basename)." >&2
        return 2
    fi
    # Erst die eigene Sperre, dann nach laufenden Backups sehen: Ein Backup, das danach startet, sieht die Sperre
    # und wartet (umgekehrt sieht die Aktualisierung dessen Projektsperre).
    if ! acquire_self_update_lock; then
        echo "FEHLER: In diesem Ordner läuft bereits eine Aktualisierung." >&2
        return 2
    fi
    if any_backup_lock_active; then
        echo "FEHLER: In diesem Ordner läuft gerade ein Backup. Bitte nach dessen Ende erneut versuchen." >&2
        return 2
    fi

    local tag_rc=0
    fetch_latest_release_tag 20 || tag_rc=$?
    if [ "$tag_rc" -eq 1 ]; then
        echo "FEHLER: Versionsliste konnte nicht abgerufen werden ($SELF_UPDATE_API_URL)." >&2
        return 2
    elif [ "$tag_rc" -ne 0 ]; then
        echo "FEHLER: Im Repository wurden keine Versions-Tags (vX.Y.Z) gefunden." >&2
        return 2
    fi

    local new_tag="$SELF_UPDATE_LATEST_TAG"
    local new_version="${new_tag#v}"
    echo "Neueste Version:      $new_version"
    echo

    if ! version_is_newer "$new_version" "$SCRIPT_VERSION"; then
        echo "Das Skript ist aktuell - keine Aktualisierung nötig."
        return 0
    fi

    # Download in einen temporären Ordner im Skriptverzeichnis (gleiches Dateisystem -> atomarer Austausch per mv)
    local tmp_dir="$basename/.self_update_tmp.$$"
    rm -rf "$tmp_dir" 2>/dev/null
    if ! mkdir "$tmp_dir" 2>/dev/null; then
        echo "FEHLER: Temporärer Ordner '$tmp_dir' konnte nicht angelegt werden." >&2
        return 2
    fi
    chmod 700 "$tmp_dir" 2>/dev/null || true
    # Bei Abbruch (Strg+C, Fehler) räumt cleanup_on_exit den Ordner weg
    register_temp_dir "$tmp_dir"

    local update_names=()
    local f_name
    local f_index=0
    for f_name in "${SELF_UPDATE_FILES[@]}"; do
        # Begleitskripte nur aktualisieren, wenn sie hier installiert sind; dieses Skript selbst immer
        if [ "$f_index" -gt 0 ] && [ ! -f "$basename/$f_name" ]; then
            f_index=$((f_index + 1))
            continue
        fi
        echo "Lade $f_name ($new_tag) ..."
        if ! http_fetch_to_file "$SELF_UPDATE_RAW_BASE/$new_tag/$f_name" "$tmp_dir/$f_name" 60; then
            echo "FEHLER: Download von '$f_name' fehlgeschlagen. Es wurde nichts verändert." >&2
            rm -rf "$tmp_dir"
            return 2
        fi
        local expect_ver=""
        [ "$f_index" -eq 0 ] && expect_ver="$new_version"
        if ! validate_downloaded_script "$tmp_dir/$f_name" "$f_name" "$expect_ver"; then
            echo "FEHLER: Prüfung der neuen Version fehlgeschlagen. Es wurde nichts verändert." >&2
            rm -rf "$tmp_dir"
            return 2
        fi
        update_names+=("$f_name")
        f_index=$((f_index + 1))
    done

    # Änderungsübersicht anzeigen (best effort)
    if http_fetch_to_file "$SELF_UPDATE_RAW_BASE/$new_tag/CHANGELOG.md" "$tmp_dir/CHANGELOG.md" 30 && [ -s "$tmp_dir/CHANGELOG.md" ]; then
        echo
        echo "Änderungen seit Version $SCRIPT_VERSION:"
        echo "--------------------------------------------------"
        print_changelog_excerpt "$tmp_dir/CHANGELOG.md" "$SCRIPT_VERSION" 40
        echo "--------------------------------------------------"
    fi

    echo
    echo "Folgende Dateien werden ersetzt: ${update_names[*]}"
    echo "Die bisherige Version wird in '$basename/$SELF_UPDATE_BACKUP_DIRNAME/' aufbewahrt"
    echo "(zurück mit: $0 --self-update-rollback). Projekt-Konfigurationen (.env.*) bleiben unberührt."
    if [ "$assume_yes" != "true" ]; then
        if [ ! -t 0 ]; then
            echo "Abbruch: Keine Rückfrage möglich (kein Terminal). Für unbeaufsichtigte Aktualisierung --yes angeben." >&2
            rm -rf "$tmp_dir"
            return 1
        fi
        local update_confirm=""
        read -rp "Jetzt von $SCRIPT_VERSION auf $new_version aktualisieren? (j/N): " update_confirm
        if [[ ! "$update_confirm" =~ ^[jJyY]$ ]]; then
            echo "Abgebrochen - es wurde nichts verändert."
            rm -rf "$tmp_dir"
            return 1
        fi
    fi

    # Probelauf erst jetzt, nach der Zustimmung (nur dieses Skript; Begleitskripte prüft bash -n)
    if ! probe_downloaded_script "$tmp_dir/${update_names[0]}" "${update_names[0]}"; then
        echo "FEHLER: Prüfung der neuen Version fehlgeschlagen. Es wurde nichts verändert." >&2
        rm -rf "$tmp_dir"
        return 2
    fi

    # Bisherige Version sichern
    local keep_dir="$basename/$SELF_UPDATE_BACKUP_DIRNAME"
    ensure_webroot_protection "$keep_dir" "deny_all"
    for f_name in "${update_names[@]}"; do
        if [ -f "$basename/$f_name" ]; then
            if ! cp -p "$basename/$f_name" "$keep_dir/$f_name"; then
                echo "FEHLER: Bisherige Version von '$f_name' konnte nicht gesichert werden. Es wurde nichts verändert." >&2
                rm -rf "$tmp_dir"
                return 2
            fi
        fi
    done
    printf '%s\n' "$SCRIPT_VERSION" > "$keep_dir/VERSION"

    # Austausch (dieses Skript zuletzt, damit bei einem Fehler davor die alte Version aktiv bleibt)
    local idx
    local replaced=()
    for ((idx=${#update_names[@]}-1; idx>=0; idx--)); do
        f_name="${update_names[$idx]}"
        chmod 700 "$tmp_dir/$f_name" 2>/dev/null || true
        if [ -n "${BACKUP_TEST_FAIL_MV:-}" ] && [ "$f_name" = "$BACKUP_TEST_FAIL_MV" ]; then
            false
        else
            mv -f "$tmp_dir/$f_name" "$basename/$f_name"
        fi || {
            echo "FEHLER: '$f_name' konnte nicht ersetzt werden." >&2
            # Bereits ersetzte Dateien zurückholen, damit nicht zwei Versionen nebeneinander liegen
            local back_ok="true"
            local r_name
            for r_name in ${replaced[@]+"${replaced[@]}"}; do
                local back_tmp="$basename/.${r_name}.zurueck.$$"
                if [ -f "$keep_dir/$r_name" ] && cp -p "$keep_dir/$r_name" "$back_tmp" && mv -f "$back_tmp" "$basename/$r_name"; then
                    chmod 700 "$basename/$r_name" 2>/dev/null || true
                else
                    rm -f "$back_tmp" 2>/dev/null
                    back_ok="false"
                fi
            done
            if [ "$back_ok" = "true" ]; then
                echo "Die bisherige Version $SCRIPT_VERSION ist wieder vollständig aktiv." >&2
            else
                echo "ACHTUNG: Zurückholen fehlgeschlagen, die Dateien haben verschiedene Stände. Wiederherstellen mit: $0 --self-update-rollback" >&2
            fi
            rm -rf "$tmp_dir"
            return 2
        }
        replaced+=("$f_name")
    done
    if [ -s "$tmp_dir/CHANGELOG.md" ] && [ -f "$basename/CHANGELOG.md" ]; then
        mv -f "$tmp_dir/CHANGELOG.md" "$basename/CHANGELOG.md" 2>/dev/null || true
    fi
    rm -rf "$tmp_dir"

    echo
    echo "Aktualisierung auf Version $new_version abgeschlossen."
    SELF_UPDATE_PERFORMED="true"
    return 0
}

# Stellt die vor der letzten Aktualisierung gesicherte Version wieder her
# Rückgabewert: 0 = wiederhergestellt, 2 = Fehler
function run_self_update_rollback() {
    local keep_dir="$basename/$SELF_UPDATE_BACKUP_DIRNAME"
    echo "======================================"
    echo "Self-Update zurücknehmen (Rollback)"
    echo "======================================"
    if [ ! -f "$keep_dir/${SELF_UPDATE_FILES[0]}" ]; then
        echo "FEHLER: Keine gesicherte Vorversion gefunden ($keep_dir)." >&2
        return 2
    fi
    if ! acquire_self_update_lock; then
        echo "FEHLER: In diesem Ordner läuft gerade eine Aktualisierung." >&2
        return 2
    fi
    if any_backup_lock_active; then
        echo "FEHLER: In diesem Ordner läuft gerade ein Backup. Bitte nach dessen Ende erneut versuchen." >&2
        return 2
    fi
    local old_version=""
    old_version="$(cat "$keep_dir/VERSION" 2>/dev/null || true)"
    echo "Installierte Version: $SCRIPT_VERSION"
    echo "Gesicherte Version:   ${old_version:-unbekannt}"

    local f_name
    for f_name in "${SELF_UPDATE_FILES[@]}"; do
        [ -f "$keep_dir/$f_name" ] || continue
        if ! bash -n "$keep_dir/$f_name" 2>/dev/null; then
            echo "FEHLER: Gesicherte Datei '$f_name' ist defekt - Rollback abgebrochen, nichts verändert." >&2
            return 2
        fi
    done

    local idx
    for ((idx=${#SELF_UPDATE_FILES[@]}-1; idx>=0; idx--)); do
        f_name="${SELF_UPDATE_FILES[$idx]}"
        [ -f "$keep_dir/$f_name" ] || continue
        local tmp_copy="$basename/.${f_name}.rollback.$$"
        if ! cp -p "$keep_dir/$f_name" "$tmp_copy" || ! mv -f "$tmp_copy" "$basename/$f_name"; then
            rm -f "$tmp_copy" 2>/dev/null
            echo "FEHLER: '$f_name' konnte nicht wiederhergestellt werden." >&2
            return 2
        fi
        chmod 700 "$basename/$f_name" 2>/dev/null || true
    done
    echo "Vorversion ${old_version:+$old_version }wiederhergestellt."
    SELF_UPDATE_PERFORMED="true"
    return 0
}

# Wenn das Skript nur zur Einbindung von Funktionen (z.B. in Testsuites) gesourct wird, hier stoppen
if [ "$cli_source_only" == "true" ]; then
    return 0 2>/dev/null || exit 0
fi

# Ab hier räumt das Skript bei jedem Ende auf (temporäre Dateien und Ordner, eigene Sperren), auch nach Strg+C.
# Früher standen diese Zeilen erst vor dem Backup-Lauf; Wiederherstellen und Aktualisieren liefen ohne sie.
trap cleanup_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Self-Update / Rollback / Versionsprüfung (--self-update, --self-update-rollback, --check-update)
if [ "$self_update_mode" == "true" ] || [ "$self_update_rollback_mode" == "true" ] || [ "$check_update_mode" == "true" ]; then
    SELF_UPDATE_PERFORMED="false"
    if [ "$self_update_rollback_mode" == "true" ]; then
        run_self_update_rollback
        exit $?
    elif [ "$self_update_mode" == "true" ]; then
        run_self_update "$cli_assume_yes"
        exit $?
    else
        echo "Installierte Version: $SCRIPT_VERSION"
        check_rc=0
        fetch_latest_release_tag 20 || check_rc=$?
        if [ "$check_rc" -eq 1 ]; then
            echo "Versionsliste konnte nicht abgerufen werden ($SELF_UPDATE_API_URL)." >&2
            exit 2
        elif [ "$check_rc" -ne 0 ]; then
            echo "Im Repository $SELF_UPDATE_REPO wurden keine Versions-Tags (vX.Y.Z) gefunden." >&2
            exit 2
        fi
        echo "Neueste Version:      ${SELF_UPDATE_LATEST_TAG#v}"
        if version_is_newer "$SELF_UPDATE_LATEST_TAG" "$SCRIPT_VERSION"; then
            echo "Eine neuere Version ist verfügbar. Aktualisieren mit: $0 --self-update"
            exit 1
        fi
        echo "Das Skript ist aktuell."
        exit 0
    fi
fi

# Bei manuellem Aufruf im Terminal kurz auf eine neuere Version hinweisen (kein Cron, kein --json/--quiet).
# Es wird nur hingewiesen, nie selbstständig aktualisiert.
if [ -t 0 ] && [ -t 1 ] && [ "$cli_json" != "true" ] && [ "$cli_quiet" != "true" ]; then
    show_update_hint_if_available
fi

# Direkter Aufruf via --retention-dry-run CLI-Parameter
if [ "$retention_dry_run" == "true" ]; then
    refresh_env_files
    if [ "${#env_files[@]}" -eq 0 ]; then
        echo "Keine Projekt-Konfiguration (.env.<projektname>) gefunden." >&2
        exit 1
    fi
    if [ "$cli_project" == "alle" ]; then
        for env_f in "${env_files[@]}"; do
            show_retention_dry_run "$env_f"
        done
    elif [ -n "$cli_project" ]; then
        match_env_file="$basename/.env.$cli_project"
        if [ -f "$match_env_file" ]; then
            show_retention_dry_run "$match_env_file"
        else
            echo "Kein Projekt '$cli_project' gefunden." >&2
            exit 1
        fi
    elif [ "${#env_files[@]}" -eq 1 ]; then
        show_retention_dry_run "${env_files[0]}"
    else
        for env_f in "${env_files[@]}"; do
            show_retention_dry_run "$env_f"
        done
    fi
    exit 0
fi

# Direkter Aufruf via --size CLI-Parameter
if [ "$cli_size_mode" == "true" ]; then
    refresh_env_files
    if [ "${#env_files[@]}" -eq 0 ]; then
        echo "Keine Projekt-Konfiguration (.env.<projektname>) gefunden." >&2
        exit 1
    fi
    SIZE_COLLECT_JSON="true"
    SIZE_JSON_RESULTS=()
    if [ "$cli_project" == "alle" ]; then
        for size_env_f in "${env_files[@]}"; do
            show_project_data_size "$size_env_f"
        done
    elif [ -n "$cli_project" ]; then
        match_env_file="$basename/.env.$cli_project"
        if [ "$cli_project" == "default" ] && [ ! -f "$match_env_file" ] && [ -f "$basename/.env" ]; then
            match_env_file="$basename/.env"
        fi
        if [ -f "$match_env_file" ]; then
            show_project_data_size "$match_env_file"
        else
            echo "Kein Projekt '$cli_project' gefunden." >&2
            exit 1
        fi
    elif [ "${#env_files[@]}" -eq 1 ]; then
        show_project_data_size "${env_files[0]}"
    elif [ ! -t 0 ] || [ "$cli_json" == "true" ]; then
        for size_env_f in "${env_files[@]}"; do
            show_project_data_size "$size_env_f"
        done
    else
        show_project_data_size
    fi

    if [ "$cli_json" == "true" ]; then
        if [ "${#SIZE_JSON_RESULTS[@]}" -eq 1 ] && [ "$cli_project" != "alle" ]; then
            echo "${SIZE_JSON_RESULTS[0]}" >&3
        else
            out_json=$'[\n'
            out_first=1
            for res_item in "${SIZE_JSON_RESULTS[@]}"; do
                if [ "$out_first" -eq 1 ]; then
                    out_first=0
                else
                    out_json+=$',\n'
                fi
                out_json+="  $res_item"
            done
            out_json+=$'\n]'
            printf '%s\n' "$out_json" >&3
        fi
    fi
    exit 0
fi

# Direkter Aufruf via --scan-wp CLI-Parameter
if [ "$cli_scan_wp" == "true" ]; then
    scan_and_setup_wordpress_sites "$cli_scan_wp_path"
    exit $?
fi

# Kein Projekt vorhanden -> Setup-Assistent für ein neues Projekt starten
if [ "${#env_files[@]}" -eq 0 ]; then
    if [ -n "$cli_project" ] && [ "$cli_project" != "alle" ]; then
        if [ ! -t 0 ]; then
            echo "Kein Projekt '$cli_project' gefunden; im nicht-interaktiven Modus wird kein Setup-Assistent gestartet." >&2
            exit 2
        fi
        echo "======================================"
        echo "Projekt '$cli_project' existiert noch nicht - Setup-Assistent wird gestartet ..."
        echo "======================================"
        echo
        run_setup_assistant "$cli_project"
        refresh_env_files
    else
        echo "======================================"
        echo "Willkommen beim Backup-Skript!"
        echo "Keine Projekt-Konfiguration (.env.<projektname>) gefunden."
        echo "======================================"
        echo "Wie möchten Sie beginnen?"
        echo "  1) Nach vorhandenen WordPress-Installationen suchen & automatisch einrichten (empfohlen)"
        echo "  2) Manuell ein neues Projekt einrichten"
        echo
        read -rp "Auswahl [1]: " initial_setup_choice
        initial_setup_choice=${initial_setup_choice:-1}

        if [ "$initial_setup_choice" == "1" ]; then
            scan_and_setup_wordpress_sites
            refresh_env_files
            if [ "${#env_files[@]}" -eq 0 ]; then
                echo "Es wurde kein Projekt angelegt. Starte manuellen Setup-Assistenten ..."
                read -rp "Name für das neue Projekt (wird für Dateinamen verwendet, z.B. 'kundeA'): " new_project_name
                new_project_name=${new_project_name// /_}
                new_project_name=${new_project_name:-projekt1}
                run_setup_assistant "$new_project_name"
                refresh_env_files
            fi
        else
            read -rp "Name für das neue Projekt (wird für Dateinamen verwendet, z.B. 'kundeA'): " new_project_name
            new_project_name=${new_project_name// /_}
            new_project_name=${new_project_name:-projekt1}
            run_setup_assistant "$new_project_name"
            refresh_env_files
        fi
    fi
fi

# Interaktives Hauptmenü anzeigen, wenn das Skript ohne Parameter aufgerufen wird
# (z.B. manueller Aufruf im Terminal). Bei Aufrufen mit Parametern (z.B. per Cron)
# wird das Menü übersprungen und wie bisher direkt mit den Parametern gearbeitet.
if [ $# -eq 0 ] && [ -t 0 ]; then
    run_main_menu
fi

# Restore-Modus (--restore): statt eines Backups wird eine Datenbank wiederhergestellt
if [ "$restore_mode" == "true" ]; then
    if [ "$cli_project" == "alle" ]; then
        echo "Restore kann nur für ein einzelnes Projekt durchgeführt werden. Bitte --project=<name> verwenden." >&2
        exit 1
    fi

    restore_target_env_file=''
    if [ -n "$cli_project" ]; then
        match_env_file="$basename/.env.$cli_project"
        if [ -f "$match_env_file" ]; then
            restore_target_env_file="$match_env_file"
        else
            echo "Kein Projekt '$cli_project' gefunden." >&2
            exit 1
        fi
    elif [ "${#env_files[@]}" -eq 1 ]; then
        restore_target_env_file="${env_files[0]}"
    else
        echo "======================================"
        echo "Für welches Projekt soll eine Datenbank wiederhergestellt werden?"
        project_index=1
        for existing_env_file in "${env_files[@]}"; do
            echo "  $project_index) $(project_name_from_env_file "$existing_env_file")"
            project_index=$((project_index + 1))
        done
        echo "======================================"
        read -rp "Projekt auswählen (Nummer): " project_choice
        if ! is_valid_project_selection "$project_choice" "${#env_files[@]}"; then
            echo "Ungültige Auswahl." >&2
            exit 1
        fi
        selected_index=$((10#$project_choice - 1))
        restore_target_env_file="${env_files[$selected_index]}"
    fi

    run_restore_for_project "$restore_target_env_file"
    exit $?
fi

# Check-Modus (--check / --pre-check): Pre-Checks & Sicherheitsstatus für Projekt(e) ausführen
if [ "$check_mode" == "true" ]; then
    if [ "$cli_project" == "alle" ]; then
        for chk_env in "${env_files[@]}"; do
            run_pre_backup_checks "$chk_env"
        done
    else
        chk_target_env=''
        if [ -n "$cli_project" ]; then
            match_env_file="$basename/.env.$cli_project"
            if [ -f "$match_env_file" ]; then
                chk_target_env="$match_env_file"
            else
                echo "Kein Projekt '$cli_project' gefunden." >&2
                exit 1
            fi
        elif [ "${#env_files[@]}" -eq 1 ]; then
            chk_target_env="${env_files[0]}"
        else
            echo "======================================"
            echo "Für welches Projekt sollen Pre-Checks durchgeführt werden?"
            project_index=1
            for existing_env_file in "${env_files[@]}"; do
                echo "  $project_index) $(project_name_from_env_file "$existing_env_file")"
                project_index=$((project_index + 1))
            done
            echo "  a) alle Projekte"
            echo "======================================"
            read -rp "Projekt auswählen (Nummer oder 'a' für alle): " chk_choice
            if [ "$chk_choice" == "a" ]; then
                for existing_env_file in "${env_files[@]}"; do
                    run_pre_backup_checks "$existing_env_file"
                done
                exit 0
            else
                if ! is_valid_project_selection "$chk_choice" "${#env_files[@]}"; then
                    echo "Ungültige Auswahl." >&2
                    exit 1
                fi
                selected_index=$((10#$chk_choice - 1))
                chk_target_env="${env_files[$selected_index]}"
            fi
        fi

        [ -n "$chk_target_env" ] && run_pre_backup_checks "$chk_target_env"
    fi
    exit 0
fi

# Remote-Verbindungstest (--test-remote): SFTP und rsync für Projekt(e) testen
if [ "$test_remote_mode" == "true" ]; then
    test_remote_exit=0
    if [ "$cli_project" == "alle" ]; then
        for rem_env in "${env_files[@]}"; do
            if ! test_remote_connections_for_env "$rem_env"; then
                test_remote_exit=1
            fi
        done
    else
        rem_target_env=''
        if [ -n "$cli_project" ]; then
            match_env_file="$basename/.env.$cli_project"
            if [ -f "$match_env_file" ]; then
                rem_target_env="$match_env_file"
            else
                echo "Kein Projekt '$cli_project' gefunden." >&2
                exit 1
            fi
        elif [ "${#env_files[@]}" -eq 1 ]; then
            rem_target_env="${env_files[0]}"
        else
            echo "======================================"
            echo "Für welches Projekt sollen SFTP-/rsync-Verbindungen getestet werden?"
            project_index=1
            for existing_env_file in "${env_files[@]}"; do
                echo "  $project_index) $(project_name_from_env_file "$existing_env_file")"
                project_index=$((project_index + 1))
            done
            echo "  a) alle Projekte"
            echo "======================================"
            read -rp "Projekt auswählen (Nummer oder 'a' für alle): " rem_choice
            if [ "$rem_choice" == "a" ]; then
                for existing_env_file in "${env_files[@]}"; do
                    if ! test_remote_connections_for_env "$existing_env_file"; then
                        test_remote_exit=1
                    fi
                done
                exit "$test_remote_exit"
            else
                if ! is_valid_project_selection "$rem_choice" "${#env_files[@]}"; then
                    echo "Ungültige Auswahl." >&2
                    exit 1
                fi
                selected_index=$((10#$rem_choice - 1))
                rem_target_env="${env_files[$selected_index]}"
            fi
        fi

        if [ -n "$rem_target_env" ]; then
            if ! test_remote_connections_for_env "$rem_target_env"; then
                test_remote_exit=1
            fi
        fi
    fi
    exit "$test_remote_exit"
fi

# Projekt(e) auswählen, die in diesem Lauf verarbeitet werden sollen
selected_env_files=()
if [ "$cli_project" == "alle" ]; then
    selected_env_files=("${env_files[@]}")
elif [ -n "$cli_project" ]; then
    match_env_file="$basename/.env.$cli_project"
    if [ -f "$match_env_file" ]; then
        selected_env_files=("$match_env_file")
    else
        if [ ! -t 0 ]; then
            echo "Kein Projekt '$cli_project' gefunden; im nicht-interaktiven Modus wird kein Setup-Assistent gestartet." >&2
            exit 2
        fi
        echo "Kein Projekt '$cli_project' gefunden - Setup-Assistent dafür wird gestartet ..."
        run_setup_assistant "$cli_project"
        selected_env_files=("$match_env_file")
    fi
elif [ "${#env_files[@]}" -eq 1 ]; then
    selected_env_files=("${env_files[@]}")
else
    echo "======================================"
    echo "Mehrere Projekte gefunden:"
    project_index=1
    for existing_env_file in "${env_files[@]}"; do
        echo "  $project_index) $(project_name_from_env_file "$existing_env_file")"
        project_index=$((project_index + 1))
    done
    echo "  a) alle Projekte"
    echo "======================================"
    read -rp "Projekt auswählen (Nummer oder 'a' für alle): " project_choice
    if [ "$project_choice" == "a" ]; then
        selected_env_files=("${env_files[@]}")
    else
        if ! is_valid_project_selection "$project_choice" "${#env_files[@]}"; then
            echo "Ungültige Auswahl." >&2
            exit 1
        fi
        selected_index=$((10#$project_choice - 1))
        selected_env_files=("${env_files[$selected_index]}")
    fi
fi

################################
################################
################################
## Ausgewählte Projekte nacheinander sichern

overall_exitcode=0
all_project_json_results=()
all_backup_summary_projects=()
all_backup_summary_items=()
total_backup_valid_bytes=0
total_backup_valid_files=0
total_backup_defect_files=0

# Temporäre Dateien und Projekt-Sperren auch bei Abbruch (Strg+C, kill, Fehler) aufräumen
trap cleanup_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for selected_env_file in "${selected_env_files[@]}"; do
    run_backup_for_project "$selected_env_file"
done

## Vergangene Zeit & Größe der erzeugten Backup-Dateien
after=$(date +%s)
total_duration_s=$((after - before))
total_backup_valid_human="$(format_bytes_human "$total_backup_valid_bytes")"

echo "=================================================="
echo "Dauer des gesamten Backup-Vorgangs: $total_duration_s Sekunden"
if [ "${#all_backup_summary_items[@]}" -gt 0 ]; then
    if [ "$total_backup_defect_files" -gt 0 ]; then
        echo "Größe der Backup-Dateien: $total_backup_valid_human ($total_backup_valid_files gültige Datei(en), $total_backup_defect_files defekt)"
    else
        echo "Größe der Backup-Dateien: $total_backup_valid_human ($total_backup_valid_files Datei(en))"
    fi
    multi_project_summary="false"
    [ "${#selected_env_files[@]}" -gt 1 ] && multi_project_summary="true"
    for ((sum_i=0; sum_i<${#all_backup_summary_items[@]}; sum_i++)); do
        if [ "$multi_project_summary" = "true" ]; then
            echo "  - [${all_backup_summary_projects[$sum_i]}] ${all_backup_summary_items[$sum_i]}"
        else
            echo "  - ${all_backup_summary_items[$sum_i]}"
        fi
    done
else
    echo "Größe der Backup-Dateien: 0 B (keine Backup-Dateien erzeugt)"
fi
echo "=================================================="
echo

# Falls --json angegeben wurde, geben wir das finale JSON auf stdout aus
if [ "$cli_json" == "true" ]; then
    if [ "${#all_project_json_results[@]}" -eq 1 ] && [ "$cli_project" != "alle" ]; then
        echo "${all_project_json_results[0]}" >&3
    else
        out_json=$'[\n'
        out_first=1
        for res_item in "${all_project_json_results[@]}"; do
            if [ "$out_first" -eq 1 ]; then
                out_first=0
            else
                out_json+=$',\n'
            fi
            out_json+="  $res_item"
        done
        out_json+=$'\n]'
        printf '%s\n' "$out_json" >&3
    fi
fi

# Bei --quiet eine einzeilige Zusammenfassung auf der ursprünglichen Standardausgabe ausgeben
if [ "$cli_quiet" == "true" ] && [ "$cli_json" != "true" ]; then
    quiet_size_info="$total_backup_valid_human ($total_backup_valid_files Datei(en))"
    [ "$total_backup_defect_files" -gt 0 ] && quiet_size_info="$total_backup_valid_human ($total_backup_valid_files gültig, $total_backup_defect_files defekt)"
    echo "Backup beendet: ${#selected_env_files[@]} Projekt(e), Exit-Code $overall_exitcode (0=OK, 1=Warnung, 2=Fehler), Dauer $total_duration_s s, Backup-Größe $quiet_size_info" >&4
fi

exit "$overall_exitcode"
