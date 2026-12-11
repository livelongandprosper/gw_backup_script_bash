#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAIN_SCRIPT="$SCRIPT_DIR/backup_full_db_files_zip.sh"

echo "======================================"
echo "Starte Testsuite für Retention (GVS / Staffel)"
echo "======================================"

TEST_TMP="$(mktemp -d /tmp/backup_retention_test.XXXXXX)"
trap 'rm -rf "$TEST_TMP"' EXIT

# Hilfsfunktion zum Erstellen synthetischer Backup-Sätze
# Legt Dateien mit etwas Inhalt an. Eine Datei mit 0 Bytes zählt nicht als Backup (siehe Test 20).
inhalt() {
    local f
    for f in "$@"; do
        printf 'x' > "$f"
    done
}

create_synthetic_set() {
    local dir="$1"
    local basis="$2"
    local ts="$3"
    local has_db="$4"
    local has_files="$5"

    mkdir -p "$dir"
    if [ "$has_db" = "1" ]; then
        inhalt "$dir/${basis}_${ts}_maindb.sql.zip"
    fi
    if [ "$has_files" = "1" ]; then
        inhalt "$dir/${basis}_${ts}_files.zip"
    fi
}

# -------------------------------------------------------------
# Test 1: Großvater-Vater-Sohn 400-Tage-Staffelung
# -------------------------------------------------------------
echo -n "[Test 1] 400-Tage GVS-Staffelung ... "
T1_DIR="$TEST_TMP/t1_project"
mkdir -p "$T1_DIR/proj1" "$T1_DIR/log" "$T1_DIR/status"
cp "$MAIN_SCRIPT" "$T1_DIR/backup_full_db_files_zip.sh"

cat << 'EOF' > "$T1_DIR/.env.proj1"
PROJECT_NAME='proj1'
PROJEKT_BASIS_DATEINAME='proj1'
DEFAULT_SCOPE='alles'
DB_COUNT='1'
DB_1_NAME='maindb'
SOURCE_FILES_DIR='/tmp'
RETENTION_MODE='staffel'
KEEP_DAILY_DAYS=30
KEEP_WEEKLY_DAYS=90
KEEP_MONTHLY_DAYS=365
KEEP_MIN_SETS=3
RETENTION_REMOTE='no'
DELETE_IF_TRANSMITTED='false'
EOF

now_epoch=$(date +%s)
for ((d=0; d<=400; d++)); do
    day_epoch=$((now_epoch - d * 86400))
    ts="$(date -r "$day_epoch" "+%Y-%m-%d_03-00-00" 2>/dev/null || date -d "@$day_epoch" "+%Y-%m-%d_03-00-00" 2>/dev/null)"
    create_synthetic_set "$T1_DIR/proj1" "proj1" "$ts" 1 1
done

# Dry-run aufrufen
dry_out="$("$T1_DIR/backup_full_db_files_zip.sh" --retention-dry-run --project=proj1)"
echo "$dry_out" | grep -q "Zusammenfassung lokal:" || { echo "FAILED: dry-run summary missing"; exit 1; }

# Echte Bereinigung via Subshell / Helper
(
    cd "$T1_DIR"
    source "$T1_DIR/backup_full_db_files_zip.sh" --source-only
    apply_retention_local "$T1_DIR/.env.proj1" "false" "/dev/null" "true"
)

# Prüfen: Mindestens die letzten 30 Tage müssen noch da sein
for ((d=0; d<=30; d++)); do
    day_epoch=$((now_epoch - d * 86400))
    ts="$(date -r "$day_epoch" "+%Y-%m-%d_03-00-00" 2>/dev/null || date -d "@$day_epoch" "+%Y-%m-%d_03-00-00" 2>/dev/null)"
    [ -f "$T1_DIR/proj1/proj1_${ts}_maindb.sql.zip" ] || { echo "FAILED: Day $d ($ts) was deleted!"; exit 1; }
done

# Älter als 365 Tage muss gelöscht sein
day_old_epoch=$((now_epoch - 380 * 86400))
ts_old="$(date -r "$day_old_epoch" "+%Y-%m-%d_03-00-00" 2>/dev/null || date -d "@$day_old_epoch" "+%Y-%m-%d_03-00-00" 2>/dev/null)"
[ ! -f "$T1_DIR/proj1/proj1_${ts_old}_maindb.sql.zip" ] || { echo "FAILED: Day 380 ($ts_old) was NOT deleted!"; exit 1; }

echo "OK"

# -------------------------------------------------------------
# Test 2: Mindestbestandsschutz (KEEP_MIN_SETS)
# -------------------------------------------------------------
echo -n "[Test 2] Mindestbestandsschutz (KEEP_MIN_SETS=3) bei alten Backups ... "
T2_DIR="$TEST_TMP/t2_project"
mkdir -p "$T2_DIR/proj2" "$T2_DIR/log" "$T2_DIR/status"
cp "$MAIN_SCRIPT" "$T2_DIR/backup_full_db_files_zip.sh"

cat << 'EOF' > "$T2_DIR/.env.proj2"
PROJECT_NAME='proj2'
PROJEKT_BASIS_DATEINAME='proj2'
DEFAULT_SCOPE='alles'
DB_COUNT='1'
DB_1_NAME='maindb'
SOURCE_FILES_DIR='/tmp'
RETENTION_MODE='staffel'
KEEP_DAILY_DAYS=30
KEEP_WEEKLY_DAYS=90
KEEP_MONTHLY_DAYS=365
KEEP_MIN_SETS=3
RETENTION_REMOTE='no'
EOF

# Erstelle nur 2 Sätze mit Alter 500 und 510 Tage
ts1="2024-01-01_03-00-00"
ts2="2024-01-10_03-00-00"
create_synthetic_set "$T2_DIR/proj2" "proj2" "$ts1" 1 1
create_synthetic_set "$T2_DIR/proj2" "proj2" "$ts2" 1 1

(
    cd "$T2_DIR"
    source "$T2_DIR/backup_full_db_files_zip.sh" --source-only
    apply_retention_local "$T2_DIR/.env.proj2" "false" "/dev/null" "true"
)

[ -f "$T2_DIR/proj2/proj2_${ts1}_maindb.sql.zip" ] || { echo "FAILED: Minimum set 1 was deleted!"; exit 1; }
[ -f "$T2_DIR/proj2/proj2_${ts2}_maindb.sql.zip" ] || { echo "FAILED: Minimum set 2 was deleted!"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 3: Behandlung unvollständiger Sätze (< 7d vs > 7d)
# -------------------------------------------------------------
echo -n "[Test 3] Behandlung unvollständiger Sätze ... "
T3_DIR="$TEST_TMP/t3_project"
mkdir -p "$T3_DIR/proj3" "$T3_DIR/log" "$T3_DIR/status"
cp "$MAIN_SCRIPT" "$T3_DIR/backup_full_db_files_zip.sh"

# Unvollständig ist ein Satz, wenn Dumps vorhanden sind, aber eine erwartete Datenbank fehlt
# (ein reiner DB-Satz aus --scope=db oder ein reiner Datei-Satz aus --scope=dateien ist vollständig, siehe Test 9).
cat << 'EOF' > "$T3_DIR/.env.proj3"
PROJECT_NAME='proj3'
PROJEKT_BASIS_DATEINAME='proj3'
DEFAULT_SCOPE='alles'
DB_COUNT='2'
DB_1_NAME='maindb'
DB_2_NAME='zweitdb'
SOURCE_FILES_DIR='/tmp'
RETENTION_MODE='staffel'
KEEP_DAILY_DAYS=30
KEEP_WEEKLY_DAYS=90
KEEP_MONTHLY_DAYS=365
KEEP_MIN_SETS=1
RETENTION_REMOTE='no'
EOF

# 1. Neuer vollständiger Satz heute (beide Datenbanken + Dateien)
ts_today="$(date "+%Y-%m-%d_03-00-00")"
create_synthetic_set "$T3_DIR/proj3" "proj3" "$ts_today" 1 1
inhalt "$T3_DIR/proj3/proj3_${ts_today}_zweitdb.sql.zip"

# 2. Unvollständiger Satz vor 2 Tagen (zweite Datenbank fehlt) -> muss behalten werden
ts_recent="$(date -r $((now_epoch - 2 * 86400)) "+%Y-%m-%d_03-00-00" 2>/dev/null || date -d "@$((now_epoch - 2 * 86400))" "+%Y-%m-%d_03-00-00" 2>/dev/null)"
create_synthetic_set "$T3_DIR/proj3" "proj3" "$ts_recent" 1 0

# 3. Unvollständiger Satz vor 20 Tagen (zweite Datenbank fehlt) -> muss gelöscht werden (unvollstaendig_alt)
ts_incomp_old="$(date -r $((now_epoch - 20 * 86400)) "+%Y-%m-%d_03-00-00" 2>/dev/null || date -d "@$((now_epoch - 20 * 86400))" "+%Y-%m-%d_03-00-00" 2>/dev/null)"
create_synthetic_set "$T3_DIR/proj3" "proj3" "$ts_incomp_old" 1 0

(
    cd "$T3_DIR"
    source "$T3_DIR/backup_full_db_files_zip.sh" --source-only
    apply_retention_local "$T3_DIR/.env.proj3" "false" "/dev/null" "true"
)

[ -f "$T3_DIR/proj3/proj3_${ts_today}_maindb.sql.zip" ] || { echo "FAILED: Complete set deleted!"; exit 1; }
[ -f "$T3_DIR/proj3/proj3_${ts_recent}_maindb.sql.zip" ] || { echo "FAILED: Recent incomplete set deleted!"; exit 1; }
[ ! -f "$T3_DIR/proj3/proj3_${ts_incomp_old}_maindb.sql.zip" ] || { echo "FAILED: Old incomplete set was NOT deleted!"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 4: Schutz fremder Dateien
# -------------------------------------------------------------
echo -n "[Test 4] Schutz fremder Dateien und Verzeichnisse ... "
touch "$T3_DIR/proj3/.htaccess"
touch "$T3_DIR/proj3/custom.sh"
touch "$T3_DIR/proj3/andere_datei.txt"
inhalt "$T3_DIR/proj3/fremdprojekt_2020-01-01_03-00-00_files.zip"

(
    cd "$T3_DIR"
    source "$T3_DIR/backup_full_db_files_zip.sh" --source-only
    apply_retention_local "$T3_DIR/.env.proj3" "false" "/dev/null" "true"
)

[ -f "$T3_DIR/proj3/.htaccess" ] || { echo "FAILED: .htaccess was deleted!"; exit 1; }
[ -f "$T3_DIR/proj3/custom.sh" ] || { echo "FAILED: custom.sh was deleted!"; exit 1; }
[ -f "$T3_DIR/proj3/andere_datei.txt" ] || { echo "FAILED: andere_datei.txt was deleted!"; exit 1; }
[ -f "$T3_DIR/proj3/fremdprojekt_2020-01-01_03-00-00_files.zip" ] || { echo "FAILED: foreign project backup was deleted!"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 5: Retention-Modi 'aus' und 'tage'
# -------------------------------------------------------------
echo -n "[Test 5] Retention-Modi 'aus' und 'tage' ... "
T5_DIR="$TEST_TMP/t5_project"
mkdir -p "$T5_DIR/proj5a" "$T5_DIR/log" "$T5_DIR/status"

# Fall A: RETENTION_MODE='aus'
cat << 'EOF' > "$T5_DIR/.env.proj5a"
PROJECT_NAME='proj5a'
PROJEKT_BASIS_DATEINAME='proj5a'
DEFAULT_SCOPE='alles'
DB_COUNT='1'
DB_1_NAME='maindb'
SOURCE_FILES_DIR='/tmp'
RETENTION_MODE='aus'
EOF

ts_old1="2020-01-01_03-00-00"
create_synthetic_set "$T5_DIR/proj5a" "proj5a" "$ts_old1" 1 1

(
    cd "$T5_DIR"
    source "$MAIN_SCRIPT" --source-only
    apply_retention_local "$T5_DIR/.env.proj5a" "false" "/dev/null" "true"
)

[ -f "$T5_DIR/proj5a/proj5a_${ts_old1}_maindb.sql.zip" ] || { echo "FAILED: Modus 'aus' deleted old backup!"; exit 1; }

# Fall B: RETENTION_MODE='tage' mit KEEP_DAILY_DAYS=14
cat << 'EOF' > "$T5_DIR/.env.proj5b"
PROJECT_NAME='proj5b'
PROJEKT_BASIS_DATEINAME='proj5b'
DEFAULT_SCOPE='alles'
DB_COUNT='1'
DB_1_NAME='maindb'
SOURCE_FILES_DIR='/tmp'
RETENTION_MODE='tage'
KEEP_DAILY_DAYS=14
KEEP_MIN_SETS=1
EOF

mkdir -p "$T5_DIR/proj5b"
# Kein festes Datum: Der „neue“ Satz ist immer von gestern, sonst fällt er irgendwann selbst aus der Frist.
ts_new="$(date -r $((now_epoch - 86400)) "+%Y-%m-%d_03-00-00" 2>/dev/null || date -d "@$((now_epoch - 86400))" "+%Y-%m-%d_03-00-00" 2>/dev/null)"
ts_old_20d="$(date -r $((now_epoch - 20 * 86400)) "+%Y-%m-%d_03-00-00" 2>/dev/null || date -d "@$((now_epoch - 20 * 86400))" "+%Y-%m-%d_03-00-00" 2>/dev/null)"
create_synthetic_set "$T5_DIR/proj5b" "proj5b" "$ts_new" 1 1
create_synthetic_set "$T5_DIR/proj5b" "proj5b" "$ts_old_20d" 1 1

(
    cd "$T5_DIR"
    source "$MAIN_SCRIPT" --source-only
    apply_retention_local "$T5_DIR/.env.proj5b" "false" "/dev/null" "true"
)

[ -f "$T5_DIR/proj5b/proj5b_${ts_new}_maindb.sql.zip" ] || { echo "FAILED: New set in tage mode deleted!"; exit 1; }
[ ! -f "$T5_DIR/proj5b/proj5b_${ts_old_20d}_maindb.sql.zip" ] || { echo "FAILED: 20-day old set in 14-day tage mode was NOT deleted!"; exit 1; }

echo "OK"

# -------------------------------------------------------------
# Test 6: Konvertierung nach 'staffel' mit .bak Sicherung
# -------------------------------------------------------------
echo -n "[Test 6] Konvertierung nach 'staffel' mit .bak Sicherung ... "
T6_DIR="$TEST_TMP/t6_project"
mkdir -p "$T6_DIR"

cat << 'EOF' > "$T6_DIR/.env.tage_zu_staffel"
PROJECT_NAME='tage_zu_staffel'
PROJEKT_BASIS_DATEINAME='tage_zu_staffel'
DEFAULT_SCOPE='alles'
RETENTION_MODE='tage'
KEEP_DAILY_DAYS=14
EOF

(
    cd "$T6_DIR"
    source "$MAIN_SCRIPT" --source-only
    convert_project_env_to_staffel "$T6_DIR/.env.tage_zu_staffel"
)

[ -f "$T6_DIR/.env.tage_zu_staffel.bak" ] || { echo "FAILED: .bak file not created!"; exit 1; }
grep -q "RETENTION_MODE='tage'" "$T6_DIR/.env.tage_zu_staffel.bak" || { echo "FAILED: .bak content incorrect!"; exit 1; }
grep -q "RETENTION_MODE='staffel'" "$T6_DIR/.env.tage_zu_staffel" || { echo "FAILED: RETENTION_MODE not added to converted file!"; exit 1; }
grep -q "KEEP_DAILY_DAYS=14" "$T6_DIR/.env.tage_zu_staffel" || { echo "FAILED: KEEP_DAILY_DAYS not preserved!"; exit 1; }

echo "OK"

# -------------------------------------------------------------
# Test 7: Sicherheitsbarriere bei fehlerhaftem Backup-Lauf
# -------------------------------------------------------------
echo -n "[Test 7] Sicherheitsbarriere bei Backup-Fehlschlag ... "
T7_DIR="$TEST_TMP/t7_project"
mkdir -p "$T7_DIR/proj7" "$T7_DIR/log" "$T7_DIR/status" "$T7_DIR/source"
cp "$MAIN_SCRIPT" "$T7_DIR/backup_full_db_files_zip.sh"
echo "test data" > "$T7_DIR/source/test.txt"

cat << EOF > "$T7_DIR/.env.proj7"
PROJECT_NAME='proj7'
PROJEKT_BASIS_DATEINAME='proj7'
DEFAULT_SCOPE='alles'
DB_COUNT='1'
DB_1_NAME='maindb'
DB_1_HOST='nonexistent_db_host_for_test'
SOURCE_FILES_DIR='$T7_DIR/source'
RETENTION_MODE='staffel'
KEEP_DAILY_DAYS=30
KEEP_MIN_SETS=1
RETENTION_REMOTE='no'
EOF

# Alten Backup-Satz erstellen (Alter 50 Tage -> müsste bei erfolgreichem Lauf gelöscht werden)
ts_old50="$(date -r $((now_epoch - 50 * 86400)) "+%Y-%m-%d_03-00-00" 2>/dev/null || date -d "@$((now_epoch - 50 * 86400))" "+%Y-%m-%d_03-00-00" 2>/dev/null)"
create_synthetic_set "$T7_DIR/proj7" "proj7" "$ts_old50" 1 1

# Ausführen des Backup-Laufs mit fehlerhaftem DB-Host (sollte scheitern mit Exitcode 2)
set +e
(
    cd "$T7_DIR"
    source "$T7_DIR/backup_full_db_files_zip.sh" --source-only
    run_backup_for_project "$T7_DIR/.env.proj7"
) >/dev/null 2>&1
run_rc=$?
set -e

[ "$run_rc" -eq 2 ] || { echo "FAILED: Backup run should have failed with exitcode 2, got $run_rc"; exit 1; }
# Alter Satz MUSS weiterhin existieren, da Retention bei Fehler übersprungen werden muss
[ -f "$T7_DIR/proj7/proj7_${ts_old50}_maindb.sql.zip" ] || { echo "FAILED: Old set was deleted despite backup failure!"; exit 1; }

echo "OK"

# -------------------------------------------------------------
# Test 8: Remote-Fehlertoleranz bei unerreichbarem SFTP-Ziel
# -------------------------------------------------------------
echo -n "[Test 8] Remote-Fehlertoleranz bei SFTP-Fehlern ... "
T8_DIR="$TEST_TMP/t8_project"
mkdir -p "$T8_DIR/proj8" "$T8_DIR/log" "$T8_DIR/status"

cat << 'EOF' > "$T8_DIR/.env.proj8"
PROJECT_NAME='proj8'
PROJEKT_BASIS_DATEINAME='proj8'
DEFAULT_SCOPE='alles'
RETENTION_MODE='staffel'
RETENTION_REMOTE='yes'
SFTP_HOST='127.0.0.1'
SFTP_PORT='65534'
SFTP_USER='dummy'
SFTP_KEY='/nonexistent_key'
EOF

(
    cd "$T8_DIR"
    source "$MAIN_SCRIPT" --source-only
    set +e
    apply_retention_remote "$T8_DIR/.env.proj8" "false" "/dev/null" "true"
    rem_rc=$?
    set -e
    [ "$rem_rc" -ne 0 ] || { echo "FAILED: Remote retention should return non-zero on SFTP connection error"; exit 1; }
    [ -n "$RETENTION_REMOTE_ERROR" ] || { echo "FAILED: RETENTION_REMOTE_ERROR should be populated"; exit 1; }
)

echo "OK"

# Hilfsfunktion: Zeitstempel "vor N Tagen, 03:00 Uhr" (GNU und BSD date)
ts_days_ago() {
    local e=$((now_epoch - $1 * 86400))
    date -r "$e" "+%Y-%m-%d_03-00-00" 2>/dev/null || date -d "@$e" "+%Y-%m-%d_03-00-00" 2>/dev/null
}

# Hilfsfunktion: Aufbewahrung für ein Projekt wirklich ausführen
apply_local() {
    (
        cd "$1"
        source "$MAIN_SCRIPT" --source-only
        apply_retention_local "$1/.env.$2" "false" "/dev/null" "true"
    ) >/dev/null
}

# Hilfsfunktion: Vorschau (Dry-Run) für ein Projekt in einem Testverzeichnis ausgeben
dry_run() {
    cp "$MAIN_SCRIPT" "$1/backup_full_db_files_zip.sh"
    bash "$1/backup_full_db_files_zip.sh" --retention-dry-run --project="$2"
}

# Hilfsfunktion: Staffel-Konfiguration schreiben; weitere Zeilen überschreiben die Standardwerte
staffel_env() {
    local dir="$1" proj="$2"
    shift 2
    mkdir -p "$dir/$proj" "$dir/log" "$dir/status"
    {
        echo "PROJECT_NAME='$proj'"
        echo "PROJEKT_BASIS_DATEINAME='$proj'"
        echo "DEFAULT_SCOPE='alles'"
        echo "DB_COUNT='1'"
        echo "DB_1_NAME='maindb'"
        echo "SOURCE_FILES_DIR='/tmp'"
        echo "RETENTION_MODE='staffel'"
        echo "KEEP_DAILY_DAYS=30"
        echo "KEEP_WEEKLY_DAYS=90"
        echo "KEEP_MONTHLY_DAYS=365"
        echo "KEEP_MIN_SETS=3"
        echo "RETENTION_REMOTE='no'"
        local extra
        for extra in "$@"; do echo "$extra"; done
    } > "$dir/.env.$proj"
}

# -------------------------------------------------------------
# Test 9: Täglich nur Datenbank (--scope=db), wöchentlich alles
# -------------------------------------------------------------
echo -n "[Test 9] Tägliche Nur-DB-Sätze + wöchentliche Voll-Sätze ... "
T9_DIR="$TEST_TMP/t9_project"
staffel_env "$T9_DIR" "proj9"
for ((d=0; d<=200; d++)); do
    if [ $((d % 7)) -eq 0 ]; then
        create_synthetic_set "$T9_DIR/proj9" "proj9" "$(ts_days_ago "$d")" 1 1
    else
        create_synthetic_set "$T9_DIR/proj9" "proj9" "$(ts_days_ago "$d")" 1 0
    fi
done

dry9="$(dry_run "$T9_DIR" "proj9")"
if grep -q "unvollst" <<< "$dry9"; then echo "FAILED: Nur-DB-Sätze werden als unvollständig eingestuft!"; exit 1; fi

apply_local "$T9_DIR" "proj9"

# a) Alle täglichen DB-Sätze der letzten 30 Tage bleiben erhalten (früher: nach 7 Tagen gelöscht)
for ((d=0; d<=30; d++)); do
    [ -f "$T9_DIR/proj9/proj9_$(ts_days_ago "$d")_maindb.sql.zip" ] || { echo "FAILED: Täglicher DB-Satz von vor $d Tagen wurde gelöscht!"; exit 1; }
done
# b) Die wöchentlichen Datei-Archive der letzten 90 Tage bleiben erhalten (ein DB-Satz darf sie nicht verdrängen)
for ((d=0; d<=84; d+=7)); do
    [ -f "$T9_DIR/proj9/proj9_$(ts_days_ago "$d")_files.zip" ] || { echo "FAILED: Wöchentliches Datei-Archiv von vor $d Tagen wurde gelöscht!"; exit 1; }
done
# c) Zwischen Tag 31 und 90 wurde ausgedünnt (nicht mehr jeder Tag vorhanden)
cnt_weekly_range=0
for ((d=31; d<=90; d++)); do
    if [ -f "$T9_DIR/proj9/proj9_$(ts_days_ago "$d")_maindb.sql.zip" ]; then cnt_weekly_range=$((cnt_weekly_range + 1)); fi
done
[ "$cnt_weekly_range" -lt 30 ] || { echo "FAILED: Im Wochenbereich wurde nicht ausgedünnt ($cnt_weekly_range von 60 Tagen vorhanden)!"; exit 1; }
[ "$cnt_weekly_range" -ge 8 ] || { echo "FAILED: Im Wochenbereich blieben zu wenige DB-Sätze ($cnt_weekly_range)!"; exit 1; }
# d) Im Monatsbereich (91-200 Tage) bleibt je Kalendermonat mindestens ein Datei-Archiv und ein DB-Dump
for ((d=98; d<=196; d+=7)); do
    ts_m="$(ts_days_ago "$d")"
    month_m="${ts_m:0:7}"
    ls "$T9_DIR/proj9/proj9_${month_m}-"*_files.zip >/dev/null 2>&1 || { echo "FAILED: Für Monat $month_m gibt es kein Datei-Archiv mehr!"; exit 1; }
    ls "$T9_DIR/proj9/proj9_${month_m}-"*_maindb.sql.zip >/dev/null 2>&1 || { echo "FAILED: Für Monat $month_m gibt es keinen DB-Dump mehr!"; exit 1; }
done
cnt_monthly_range=0
for ((d=91; d<=200; d++)); do
    if [ -f "$T9_DIR/proj9/proj9_$(ts_days_ago "$d")_maindb.sql.zip" ]; then cnt_monthly_range=$((cnt_monthly_range + 1)); fi
done
[ "$cnt_monthly_range" -le 10 ] || { echo "FAILED: Im Monatsbereich wurde nicht ausgedünnt ($cnt_monthly_range Sätze)!"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 10: Dauerhaft nur Datenbank - alte Sätze werden trotzdem bereinigt
# -------------------------------------------------------------
echo -n "[Test 10] Projekt nur mit DB-Sätzen wird bereinigt (kein endloses Wachstum) ... "
T10_DIR="$TEST_TMP/t10_project"
staffel_env "$T10_DIR" "proj10"
for ((d=0; d<=450; d++)); do
    create_synthetic_set "$T10_DIR/proj10" "proj10" "$(ts_days_ago "$d")" 1 0
done
apply_local "$T10_DIR" "proj10"
cnt10="$(ls "$T10_DIR/proj10/" | grep -c '_maindb\.sql\.zip$' || true)"
[ "$cnt10" -lt 60 ] || { echo "FAILED: Es blieben $cnt10 von 451 Nur-DB-Sätzen erhalten - keine Bereinigung!"; exit 1; }
[ "$cnt10" -ge 40 ] || { echo "FAILED: Es blieben nur $cnt10 Nur-DB-Sätze erhalten - zu viel gelöscht!"; exit 1; }
[ ! -f "$T10_DIR/proj10/proj10_$(ts_days_ago 440)_maindb.sql.zip" ] || { echo "FAILED: 440 Tage alter Satz wurde nicht gelöscht!"; exit 1; }
[ -f "$T10_DIR/proj10/proj10_$(ts_days_ago 0)_maindb.sql.zip" ] || { echo "FAILED: Heutiger Satz wurde gelöscht!"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 11: Der jüngste Satz jeder Sicherungsart bleibt immer erhalten
# -------------------------------------------------------------
echo -n "[Test 11] Jüngstes Datei-Archiv bleibt trotz vieler neuerer DB-Sätze erhalten ... "
T11_DIR="$TEST_TMP/t11_project"
staffel_env "$T11_DIR" "proj11"
for ((d=0; d<=40; d++)); do
    create_synthetic_set "$T11_DIR/proj11" "proj11" "$(ts_days_ago "$d")" 1 0
done
ts_only_full="$(ts_days_ago 500)"
create_synthetic_set "$T11_DIR/proj11" "proj11" "$ts_only_full" 1 1
create_synthetic_set "$T11_DIR/proj11" "proj11" "$(ts_days_ago 520)" 1 1
create_synthetic_set "$T11_DIR/proj11" "proj11" "$(ts_days_ago 540)" 1 1
create_synthetic_set "$T11_DIR/proj11" "proj11" "$(ts_days_ago 560)" 1 1
apply_local "$T11_DIR" "proj11"
[ -f "$T11_DIR/proj11/proj11_${ts_only_full}_files.zip" ] || { echo "FAILED: Das jüngste Datei-Archiv wurde gelöscht!"; exit 1; }
# Mindestbestand (KEEP_MIN_SETS=3) gilt je Sicherungsart: Die drei jüngsten Datei-Archive bleiben, das vierte geht.
[ -f "$T11_DIR/proj11/proj11_$(ts_days_ago 520)_files.zip" ] && [ -f "$T11_DIR/proj11/proj11_$(ts_days_ago 540)_files.zip" ] || { echo "FAILED: Datei-Archive innerhalb des Mindestbestands wurden gelöscht!"; exit 1; }
[ ! -f "$T11_DIR/proj11/proj11_$(ts_days_ago 560)_files.zip" ] || { echo "FAILED: Überzähliges Datei-Archiv (560 Tage) wurde nicht gelöscht!"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 12: Nicht lesbares Datum / fehlende date-Funktionen führen nie zum Löschen
# -------------------------------------------------------------
echo -n "[Test 12] Unlesbares Datum und eingeschränktes 'date' (z. B. SunOS) ... "
T12_DIR="$TEST_TMP/t12_project"
staffel_env "$T12_DIR" "proj12"
for ((d=0; d<=9; d++)); do
    create_synthetic_set "$T12_DIR/proj12" "proj12" "$(ts_days_ago "$d")" 1 1
done
# Dateiname mit formal passendem, aber unmöglichem Zeitstempel
create_synthetic_set "$T12_DIR/proj12" "proj12" "2020-13-45_99-99-99" 1 1
create_synthetic_set "$T12_DIR/proj12" "proj12" "$(ts_days_ago 400)" 1 1

# 'date'-Attrappe: kennt weder -d (GNU) noch -j/-r (BSD), sondern nur reine Formatausgaben
mkdir -p "$T12_DIR/fakebin"
real_date="$(command -v date)"
{
    echo '#!/bin/bash'
    echo 'for a in "$@"; do case "$a" in -d|-j|-r|-f|--date*) echo "date: illegal option" >&2; exit 1 ;; esac; done'
    echo "exec \"$real_date\" \"\$@\""
} > "$T12_DIR/fakebin/date"
chmod +x "$T12_DIR/fakebin/date"
(
    cd "$T12_DIR"
    PATH="$T12_DIR/fakebin:$PATH"
    source "$MAIN_SCRIPT" --source-only
    apply_retention_local "$T12_DIR/.env.proj12" "false" "/dev/null" "true"
) >/dev/null
for ((d=0; d<=9; d++)); do
    [ -f "$T12_DIR/proj12/proj12_$(ts_days_ago "$d")_files.zip" ] || { echo "FAILED: Frischer Satz (vor $d Tagen) wurde mit eingeschränktem 'date' gelöscht!"; exit 1; }
done
[ -f "$T12_DIR/proj12/proj12_2020-13-45_99-99-99_files.zip" ] || { echo "FAILED: Satz mit unlesbarem Datum wurde gelöscht!"; exit 1; }
[ ! -f "$T12_DIR/proj12/proj12_$(ts_days_ago 400)_files.zip" ] || { echo "FAILED: 400 Tage alter Satz wurde mit eingeschränktem 'date' nicht gelöscht!"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 13: Kalenderberechnung (ISO-Woche, Monat, Alter) ohne externes date
# -------------------------------------------------------------
echo -n "[Test 13] ISO-Kalenderwochen und Altersberechnung ... "
(
    source "$MAIN_SCRIPT" --source-only >/dev/null
    check_week() {
        parse_timestamp_date_info "$1" || true
        [ "$PARSED_TS_VALID" = "1" ] || { echo "FAILED: $1 gilt als ungültig"; exit 1; }
        [ "$PARSED_TS_ISO_WEEK" = "$2" ] || { echo "FAILED: $1 -> $PARSED_TS_ISO_WEEK, erwartet $2"; exit 1; }
        [ "$PARSED_TS_MONTH" = "${1:0:7}" ] || { echo "FAILED: Monat von $1 falsch ($PARSED_TS_MONTH)"; exit 1; }
    }
    check_week "2021-01-03_12-00-00" "2020-W53"
    check_week "2021-01-04_00-00-00" "2021-W01"
    check_week "2024-12-30_08-15-00" "2025-W01"
    check_week "2026-01-01_00-00-00" "2026-W01"
    check_week "2027-01-01_23-59-59" "2026-W53"
    check_week "2024-02-29_03-00-00" "2024-W09"
    check_week "2026-12-03_20-00-00" "2026-W49"
    check_week "2023-01-01_03-00-00" "2022-W52"
    for bad in "2026-13-01_00-00-00" "2026-00-10_00-00-00" "2026-01-32_00-00-00" "2026-01-01_24-00-00" "kein-datum" ""; do
        parse_timestamp_date_info "$bad" || true
        [ "$PARSED_TS_VALID" = "0" ] || { echo "FAILED: '$bad' gilt als gültiger Zeitstempel"; exit 1; }
    done
    # Altersberechnung mit fester Bezugszeit (10 Tage und 1 Stunde zurück)
    ref_epoch="$(date +%s)"
    past_epoch=$((ref_epoch - 10 * 86400 - 3600))
    past_ts="$(date -r "$past_epoch" "+%Y-%m-%d_%H-%M-%S" 2>/dev/null || date -d "@$past_epoch" "+%Y-%m-%d_%H-%M-%S")"
    parse_timestamp_date_info "$past_ts" "$ref_epoch" || true
    [ "$PARSED_TS_AGE_DAYS" = "10" ] || { echo "FAILED: Alter $PARSED_TS_AGE_DAYS statt 10 Tage"; exit 1; }
) || exit 1
echo "OK"

# -------------------------------------------------------------
# Test 14: Abwärtskompatibilität BACKUP_LIVE_TIME (ohne RETENTION_MODE)
# -------------------------------------------------------------
echo -n "[Test 14] Altprojekte mit BACKUP_LIVE_TIME ... "
T14_DIR="$TEST_TMP/t14_project"
mkdir -p "$T14_DIR/alt14" "$T14_DIR/alt0" "$T14_DIR/log"
{
    echo "PROJEKT_BASIS_DATEINAME='alt14'"
    echo "DB_COUNT='1'"
    echo "DB_1_NAME='maindb'"
    echo "SOURCE_FILES_DIR='/tmp'"
    echo "BACKUP_LIVE_TIME='14'"
    echo "KEEP_MIN_SETS=1"
} > "$T14_DIR/.env.alt14"
{
    echo "PROJEKT_BASIS_DATEINAME='alt0'"
    echo "DB_COUNT='1'"
    echo "DB_1_NAME='maindb'"
    echo "SOURCE_FILES_DIR='/tmp'"
    echo "BACKUP_LIVE_TIME='0'"
} > "$T14_DIR/.env.alt0"
for p in alt14 alt0; do
    create_synthetic_set "$T14_DIR/$p" "$p" "$(ts_days_ago 1)" 1 1
    create_synthetic_set "$T14_DIR/$p" "$p" "$(ts_days_ago 20)" 1 1
    create_synthetic_set "$T14_DIR/$p" "$p" "$(ts_days_ago 900)" 1 1
done
apply_local "$T14_DIR" "alt14"
apply_local "$T14_DIR" "alt0"
[ -f "$T14_DIR/alt14/alt14_$(ts_days_ago 1)_files.zip" ] || { echo "FAILED: BACKUP_LIVE_TIME=14 hat den neuen Satz gelöscht!"; exit 1; }
[ ! -f "$T14_DIR/alt14/alt14_$(ts_days_ago 20)_files.zip" ] || { echo "FAILED: BACKUP_LIVE_TIME=14 hat den 20 Tage alten Satz nicht gelöscht!"; exit 1; }
[ ! -f "$T14_DIR/alt14/alt14_$(ts_days_ago 900)_files.zip" ] || { echo "FAILED: BACKUP_LIVE_TIME=14 hat den 900 Tage alten Satz nicht gelöscht!"; exit 1; }
[ -f "$T14_DIR/alt0/alt0_$(ts_days_ago 900)_files.zip" ] || { echo "FAILED: BACKUP_LIVE_TIME=0 (unbegrenzt) hat gelöscht!"; exit 1; }
(
    cd "$T14_DIR"
    source "$MAIN_SCRIPT" --source-only >/dev/null
    RETENTION_MODE=''; BACKUP_LIVE_TIME='14'; KEEP_DAILY_DAYS=''
    resolve_retention_settings
    { [ "$RET_MODE" = "tage" ] && [ "$RET_DAILY" = "14" ]; } || { echo "FAILED: BACKUP_LIVE_TIME=14 -> Modus '$RET_MODE', Tage '$RET_DAILY'"; exit 1; }
    RETENTION_MODE='unsinn'
    resolve_retention_settings
    [ "$RET_MODE" = "aus" ] || { echo "FAILED: Unbekannter Modus muss als 'aus' behandelt werden (ist '$RET_MODE')"; exit 1; }
) || exit 1
echo "OK"

# -------------------------------------------------------------
# Test 15: .bak-Sicherung der Konvertierung ist kein Projekt
# -------------------------------------------------------------
echo -n "[Test 15] .env.<projekt>.bak wird nicht als Projekt behandelt ... "
found15="$(
    cd "$T6_DIR"
    cp "$MAIN_SCRIPT" "$T6_DIR/backup_full_db_files_zip.sh"
    source "$T6_DIR/backup_full_db_files_zip.sh" --source-only >/dev/null
    refresh_env_files
    for f in "${env_files[@]}"; do project_name_from_env_file "$f"; done | tr '\n' ' '
)"
[ "$found15" = "tage_zu_staffel " ] || { echo "FAILED: Erkannte Projekte: '$found15' (erwartet nur 'tage_zu_staffel')"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 16: Als defekt markierte Dateien zählen nicht und werden nach 7 Tagen entfernt
# -------------------------------------------------------------
echo -n "[Test 16] Behandlung von .defekt-Dateien ... "
T16_DIR="$TEST_TMP/t16_project"
staffel_env "$T16_DIR" "proj16" "KEEP_MIN_SETS=1"
create_synthetic_set "$T16_DIR/proj16" "proj16" "$(ts_days_ago 0)" 1 1
inhalt "$T16_DIR/proj16/proj16_$(ts_days_ago 2)_files.zip.defekt"
inhalt "$T16_DIR/proj16/proj16_$(ts_days_ago 10)_files.zip.defekt"
inhalt "$T16_DIR/proj16/proj16_$(ts_days_ago 10)_maindb.sql.zip.defekt"
inhalt "$T16_DIR/proj16/fremd_$(ts_days_ago 10)_files.zip.defekt"
dry16="$(dry_run "$T16_DIR" "proj16")"
[ "$(grep -c '^lokal ' <<< "$dry16" || true)" = "1" ] || { echo "FAILED: .defekt-Dateien zählen in der Vorschau als Satz!"; exit 1; }
[ -f "$T16_DIR/proj16/proj16_$(ts_days_ago 10)_files.zip.defekt" ] || { echo "FAILED: Dry-Run hat eine .defekt-Datei gelöscht!"; exit 1; }
apply_local "$T16_DIR" "proj16"
[ -f "$T16_DIR/proj16/proj16_$(ts_days_ago 2)_files.zip.defekt" ] || { echo "FAILED: 2 Tage alte .defekt-Datei wurde gelöscht!"; exit 1; }
[ ! -f "$T16_DIR/proj16/proj16_$(ts_days_ago 10)_files.zip.defekt" ] || { echo "FAILED: 10 Tage alte .defekt-Datei wurde nicht entfernt!"; exit 1; }
[ ! -f "$T16_DIR/proj16/proj16_$(ts_days_ago 10)_maindb.sql.zip.defekt" ] || { echo "FAILED: 10 Tage alter defekter Dump wurde nicht entfernt!"; exit 1; }
[ -f "$T16_DIR/proj16/fremd_$(ts_days_ago 10)_files.zip.defekt" ] || { echo "FAILED: .defekt-Datei eines anderen Projekts wurde gelöscht!"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 17: Vorschau ohne Remote-Ziel zeigt keine "remote"-Zeilen
# -------------------------------------------------------------
echo -n "[Test 17] Dry-Run ohne Remote-Ziel ... "
T17_DIR="$TEST_TMP/t17_project"
staffel_env "$T17_DIR" "proj17" "RETENTION_REMOTE='yes'"
for ((d=0; d<=5; d++)); do
    create_synthetic_set "$T17_DIR/proj17" "proj17" "$(ts_days_ago "$d")" 1 1
done
dry17="$(dry_run "$T17_DIR" "proj17")"
[ "$(grep -c '^lokal ' <<< "$dry17" || true)" = "6" ] || { echo "FAILED: Vorschau zeigt nicht 6 lokale Sätze!"; exit 1; }
if grep -q '^remote ' <<< "$dry17"; then echo "FAILED: Vorschau zeigt lokale Sätze als 'remote', obwohl kein Remote-Ziel konfiguriert ist!"; exit 1; fi
if grep -q 'Zusammenfassung remote' <<< "$dry17"; then echo "FAILED: Remote-Zusammenfassung ohne Remote-Ziel!"; exit 1; fi
[ -f "$T17_DIR/proj17/proj17_$(ts_days_ago 5)_files.zip" ] || { echo "FAILED: Dry-Run hat Dateien gelöscht!"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 18: Log-Bereinigung trifft nur die Logs des eigenen Projekts
# -------------------------------------------------------------
echo -n "[Test 18] Log-Bereinigung mit ähnlichen Projektnamen ... "
T18_DIR="$TEST_TMP/t18_project"
staffel_env "$T18_DIR" "kunde"
create_synthetic_set "$T18_DIR/kunde" "kunde" "$(ts_days_ago 0)" 1 1
touch "$T18_DIR/log/kunde_$(ts_days_ago 100).log"
touch "$T18_DIR/log/kunde_$(ts_days_ago 5).log"
touch "$T18_DIR/log/kunde_alt_$(ts_days_ago 100).log"
touch "$T18_DIR/log/kunde_notizen.log"
(
    cd "$T18_DIR"
    cp "$MAIN_SCRIPT" "$T18_DIR/backup_full_db_files_zip.sh"
    source "$T18_DIR/backup_full_db_files_zip.sh" --source-only
    apply_retention_local "$T18_DIR/.env.kunde" "false" "/dev/null" "true"
) >/dev/null
[ ! -f "$T18_DIR/log/kunde_$(ts_days_ago 100).log" ] || { echo "FAILED: 100 Tage altes Log wurde nicht gelöscht!"; exit 1; }
[ -f "$T18_DIR/log/kunde_$(ts_days_ago 5).log" ] || { echo "FAILED: 5 Tage altes Log wurde gelöscht!"; exit 1; }
[ -f "$T18_DIR/log/kunde_alt_$(ts_days_ago 100).log" ] || { echo "FAILED: Log des Projekts 'kunde_alt' wurde gelöscht!"; exit 1; }
[ -f "$T18_DIR/log/kunde_notizen.log" ] || { echo "FAILED: Fremde Log-Datei wurde gelöscht!"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 19: Dateinamen mit Leerzeichen (Datenbankname) werden korrekt gruppiert und gelöscht
# -------------------------------------------------------------
echo -n "[Test 19] Datenbankname mit Leerzeichen ... "
T19_DIR="$TEST_TMP/t19_project"
staffel_env "$T19_DIR" "proj19" "DB_1_NAME='meine db'" "RETENTION_MODE='tage'" "KEEP_DAILY_DAYS=14" "KEEP_MIN_SETS=1"
inhalt "$T19_DIR/proj19/proj19_$(ts_days_ago 1)_meine db.sql.zip" "$T19_DIR/proj19/proj19_$(ts_days_ago 1)_files.zip"
inhalt "$T19_DIR/proj19/proj19_$(ts_days_ago 30)_meine db.sql.zip" "$T19_DIR/proj19/proj19_$(ts_days_ago 30)_files.zip"
apply_local "$T19_DIR" "proj19"
[ -f "$T19_DIR/proj19/proj19_$(ts_days_ago 1)_meine db.sql.zip" ] || { echo "FAILED: Neuer Dump mit Leerzeichen im Namen wurde gelöscht!"; exit 1; }
[ ! -f "$T19_DIR/proj19/proj19_$(ts_days_ago 30)_meine db.sql.zip" ] || { echo "FAILED: Alter Dump mit Leerzeichen im Namen wurde nicht gelöscht!"; exit 1; }
[ ! -f "$T19_DIR/proj19/proj19_$(ts_days_ago 30)_files.zip" ] || { echo "FAILED: Altes Datei-Archiv wurde nicht gelöscht!"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 20: Leere Dateien sind kein Backup
# -------------------------------------------------------------
echo -n "[Test 20] Leere Backup-Datei zählt nicht als Satz ... "
T20_DIR="$TEST_TMP/t20_project"
mkdir -p "$T20_DIR/proj20" "$T20_DIR/log" "$T20_DIR/status"
staffel_env "$T20_DIR" "proj20" "RETENTION_MODE='tage'" "KEEP_DAILY_DAYS=14" "KEEP_MIN_SETS=1"
# Der jüngste "Satz" besteht aus leeren Dateien (z. B. Platte war voll), der ältere ist in Ordnung
: > "$T20_DIR/proj20/proj20_$(ts_days_ago 1)_maindb.sql.zip"
: > "$T20_DIR/proj20/proj20_$(ts_days_ago 1)_files.zip"
inhalt "$T20_DIR/proj20/proj20_$(ts_days_ago 20)_maindb.sql.zip" "$T20_DIR/proj20/proj20_$(ts_days_ago 20)_files.zip"
apply_local "$T20_DIR" "proj20"
[ -f "$T20_DIR/proj20/proj20_$(ts_days_ago 20)_maindb.sql.zip" ] || { echo "FAILED: Der letzte brauchbare Dump wurde gelöscht, übrig ist nur eine leere Datei!"; exit 1; }
[ -f "$T20_DIR/proj20/proj20_$(ts_days_ago 20)_files.zip" ] || { echo "FAILED: Das letzte brauchbare Datei-Archiv wurde gelöscht!"; exit 1; }
(
    cd "$T20_DIR"
    source "$MAIN_SCRIPT" --source-only
    RAW_FILES=("proj20_2026-01-02_03-00-00_maindb.sql.zip" "proj20_2026-01-02_03-00-00_files.zip" "proj20_2026-01-01_03-00-00_maindb.sql.zip" "proj20_2026-01-01_03-00-00_files.zip")
    RAW_SIZES=("0" "500" "?" "?")
    group_backup_sets "proj20" "true" "maindb"
    # Leerer Dump neben brauchbarem Datei-Archiv: Der Satz zählt als Datei-Satz, das Archiv behält seinen Schutz
    [ "${SET_IS_COMPLETE[0]}" = "1" ] && [ "${SET_HAS_FILES[0]}" = "1" ] && [ "${SET_HAS_DBS[0]}" = "0" ] || { echo "FAILED: Satz mit leerem Dump und gutem Datei-Archiv falsch eingestuft: ${SET_IS_COMPLETE[0]}/${SET_HAS_DBS[0]}/${SET_HAS_FILES[0]}"; exit 1; }
    [[ "${SET_SCOPE_DESC[0]}" == *"leere Datei"* ]] || { echo "FAILED: Hinweis auf die leere Datei fehlt: ${SET_SCOPE_DESC[0]}"; exit 1; }
    [ "${SET_IS_COMPLETE[1]}" = "1" ] || { echo "FAILED: Satz mit unbekannter Größe (Zielserver) gilt als unvollständig!"; exit 1; }
    RAW_FILES=("proj20_2026-01-03_03-00-00_maindb.sql.zip" "proj20_2026-01-03_03-00-00_files.zip")
    RAW_SIZES=("0" "0")
    group_backup_sets "proj20" "true" "maindb"
    [ "${SET_IS_COMPLETE[0]}" = "0" ] || { echo "FAILED: Satz aus lauter leeren Dateien gilt als vollständig!"; exit 1; }
) || exit 1
# Leerer Dump neben gutem Datei-Archiv, beides alt: Das Datei-Archiv ist das einzige und bleibt
T20B_DIR="$TEST_TMP/t20b_project"
mkdir -p "$T20B_DIR/proj20b" "$T20B_DIR/log" "$T20B_DIR/status"
staffel_env "$T20B_DIR" "proj20b" "RETENTION_MODE='tage'" "KEEP_DAILY_DAYS=14" "KEEP_MIN_SETS=1"
: > "$T20B_DIR/proj20b/proj20b_$(ts_days_ago 30)_maindb.sql.zip"
inhalt "$T20B_DIR/proj20b/proj20b_$(ts_days_ago 30)_files.zip"
inhalt "$T20B_DIR/proj20b/proj20b_$(ts_days_ago 1)_maindb.sql.zip"
apply_local "$T20B_DIR" "proj20b"
[ -f "$T20B_DIR/proj20b/proj20b_$(ts_days_ago 30)_files.zip" ] || { echo "FAILED: Das einzige Datei-Archiv wurde gelöscht, weil neben ihm ein leerer Dump lag!"; exit 1; }
[ -f "$T20B_DIR/proj20b/proj20b_$(ts_days_ago 1)_maindb.sql.zip" ] || { echo "FAILED: Der neue Dump wurde gelöscht!"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 21: Mindestbestand je Sicherungsart
# -------------------------------------------------------------
echo -n "[Test 21] Mindestbestand getrennt für Datenbank und Dateien ... "
T21_DIR="$TEST_TMP/t21_project"
mkdir -p "$T21_DIR/proj21" "$T21_DIR/log" "$T21_DIR/status"
staffel_env "$T21_DIR" "proj21" "RETENTION_MODE='tage'" "KEEP_DAILY_DAYS=14" "KEEP_MIN_SETS=2"
# Alle Sätze sind älter als die Frist. Drei Nur-Datenbank-Sätze, zwei Nur-Datei-Sätze.
for t in 20 21 22; do inhalt "$T21_DIR/proj21/proj21_$(ts_days_ago $t)_maindb.sql.zip"; done
for t in 30 40; do inhalt "$T21_DIR/proj21/proj21_$(ts_days_ago $t)_files.zip"; done
apply_local "$T21_DIR" "proj21"
[ -f "$T21_DIR/proj21/proj21_$(ts_days_ago 20)_maindb.sql.zip" ] && [ -f "$T21_DIR/proj21/proj21_$(ts_days_ago 21)_maindb.sql.zip" ] || { echo "FAILED: Die zwei jüngsten Dumps sind nicht mehr da!"; exit 1; }
[ ! -f "$T21_DIR/proj21/proj21_$(ts_days_ago 22)_maindb.sql.zip" ] || { echo "FAILED: Der dritte Dump wurde nicht gelöscht!"; exit 1; }
[ -f "$T21_DIR/proj21/proj21_$(ts_days_ago 30)_files.zip" ] && [ -f "$T21_DIR/proj21/proj21_$(ts_days_ago 40)_files.zip" ] || { echo "FAILED: Von zwei Datei-Archiven blieb nur eines, obwohl KEEP_MIN_SETS=2 gilt!"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 22: Umstellung auf Staffel lässt die Projektdatei bei einem Fehler unverändert
# -------------------------------------------------------------
echo -n "[Test 22] Umstellung auf Staffel: Fehler lässt .env unverändert ... "
T22_DIR="$TEST_TMP/t22_project"
mkdir -p "$T22_DIR"
printf "PROJECT_NAME='p22'\nPROJEKT_BASIS_DATEINAME='p22'\nRETENTION_MODE='tage'\nKEEP_DAILY_DAYS=14\nDB_1_NAME='ein \"wert\n" > "$T22_DIR/.env.kaputt"
vorher="$(cat "$T22_DIR/.env.kaputt")"
(
    cd "$T22_DIR"
    source "$MAIN_SCRIPT" --source-only
    convert_project_env_to_staffel "$T22_DIR/.env.kaputt" 2>/dev/null && { echo "FAILED: Umstellung einer fehlerhaften Projektdatei meldet Erfolg!"; exit 1; }
    exit 0
) || exit 1
[ "$vorher" = "$(cat "$T22_DIR/.env.kaputt")" ] || { echo "FAILED: Fehlerhafte Projektdatei wurde verändert!"; exit 1; }
ls "$T22_DIR"/.env.kaputt.tmp.* >/dev/null 2>&1 && { echo "FAILED: Temporäre Datei blieb liegen!"; exit 1; }
[ ! -e "$T22_DIR/.env.kaputt.bak" ] || { echo "FAILED: Von der fehlerhaften Projektdatei wurde eine Sicherungskopie angelegt (überschriebe die letzte brauchbare)!"; exit 1; }
printf "PROJECT_NAME='p22'\nPROJEKT_BASIS_DATEINAME='p22'\nRETENTION_MODE='tage'\nKEEP_DAILY_DAYS=14\nDB_COUNT='1'\nDB_1_NAME='maindb'\n" > "$T22_DIR/.env.gut"
(
    cd "$T22_DIR"
    source "$MAIN_SCRIPT" --source-only
    convert_project_env_to_staffel "$T22_DIR/.env.gut" || { echo "FAILED: Umstellung einer gültigen Projektdatei scheitert!"; exit 1; }
) || exit 1
grep -q "^RETENTION_MODE='staffel'$" "$T22_DIR/.env.gut" && grep -q "^DB_1_NAME='maindb'$" "$T22_DIR/.env.gut" && grep -q "^KEEP_DAILY_DAYS=14$" "$T22_DIR/.env.gut" || { echo "FAILED: Umgestellte Projektdatei ist unvollständig!"; cat "$T22_DIR/.env.gut"; exit 1; }
[ "$(grep -c '^RETENTION_MODE=' "$T22_DIR/.env.gut")" = "1" ] || { echo "FAILED: RETENTION_MODE steht doppelt in der Datei!"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 23: Größen- und Cluster-Analyse (--size / --size --json) für WordPress
# -------------------------------------------------------------
echo -n "[Test 23] Größen- und Cluster-Analyse für WordPress (--size / --json) ... "
T23_DIR="$TEST_TMP/t23_project"
mkdir -p "$T23_DIR/site/wp-content/uploads/2024/03" "$T23_DIR/site/wp-content/ai1wm-backups" "$T23_DIR/site/wp-content/cache" "$T23_DIR/site/wp-content/plugins/my-plugin" "$T23_DIR/site/wp-content/themes/my-theme" "$T23_DIR/site/wp-admin" "$T23_DIR/proj23" "$T23_DIR/log" "$T23_DIR/status"
cp "$MAIN_SCRIPT" "$T23_DIR/backup_full_db_files_zip.sh"
printf '<?php // wp-config' > "$T23_DIR/site/wp-config.php"
dd if=/dev/zero of="$T23_DIR/site/wp-content/ai1wm-backups/site.wpress" bs=1024 count=200 2>/dev/null
dd if=/dev/zero of="$T23_DIR/site/wp-content/uploads/2024/03/video clip.mp4" bs=1024 count=120 2>/dev/null
dd if=/dev/zero of="$T23_DIR/site/wp-content/debug.log" bs=1024 count=50 2>/dev/null
dd if=/dev/zero of="$T23_DIR/site/wp-content/cache/c.html" bs=1024 count=40 2>/dev/null
dd if=/dev/zero of="$T23_DIR/site/wp-content/plugins/my-plugin/p.php" bs=1024 count=30 2>/dev/null
dd if=/dev/zero of="$T23_DIR/site/wp-content/themes/my-theme/style.css" bs=1024 count=20 2>/dev/null
dd if=/dev/zero of="$T23_DIR/site/wp-admin/a.php" bs=1024 count=10 2>/dev/null
inhalt "$T23_DIR/proj23/proj23_$(ts_days_ago 0)_files.zip"
cat << EOF > "$T23_DIR/.env.proj23"
PROJECT_NAME='proj23'
PROJEKT_BASIS_DATEINAME='proj23'
SOURCE_FILES_DIR='$T23_DIR/site'
SOURCE_FILES_DIR_IGNORE=('*/wp-content/cache/*' '*/wp-content/ai1wm-backups/*')
EOF

size_out="$("$T23_DIR/backup_full_db_files_zip.sh" --size --project=proj23)"
grep -q "Cluster nach Bereich" <<< "$size_out" || { echo "FAILED: Bereichs-Cluster fehlt"; exit 1; }
grep -q "Backups & Archive im Webroot" <<< "$size_out" || { echo "FAILED: Backup-Cluster fehlt"; exit 1; }
grep -q "Cluster nach Dateityp" <<< "$size_out" || { echo "FAILED: Dateityp-Cluster fehlt"; exit 1; }
grep -q "Top-Plugins: my-plugin" <<< "$size_out" || { echo "FAILED: Top-Plugins fehlt"; exit 1; }
grep -q "wp-content/uploads/2024/03" <<< "$size_out" || { echo "FAILED: Direkter Upload-Unterordner fehlt"; exit 1; }
grep -q "<direkte Dateien in wp-content>" <<< "$size_out" || { echo "FAILED: Direkte Dateien im Baum fehlen"; exit 1; }
grep -q "wp-content/ai1wm-backups/site.wpress" <<< "$size_out" || { echo "FAILED: Größte Datei fehlt"; exit 1; }
grep -q "wp-content/uploads/2024/03/video clip.mp4" <<< "$size_out" || { echo "FAILED: Datei mit Leerzeichen fehlt"; exit 1; }

size_json="$("$T23_DIR/backup_full_db_files_zip.sh" --size --project=proj23 --json 2>/dev/null)"
grep -q '"project": "proj23"' <<< "$size_json" || { echo "FAILED: Projektname im JSON fehlt"; exit 1; }
grep -q '"total_files": 8' <<< "$size_json" || { echo "FAILED: Dateianzahl im JSON stimmt nicht: $size_json"; exit 1; }
grep -q '"ignored_files": 2' <<< "$size_json" || { echo "FAILED: Ignorierte Dateianzahl im JSON stimmt nicht: $size_json"; exit 1; }
grep -q '"path": "wp-content/ai1wm-backups/site.wpress"' <<< "$size_json" || { echo "FAILED: Top-Datei im JSON fehlt"; exit 1; }
echo "OK"

# -------------------------------------------------------------
# Test 24: Größenanalyse für leeren Ordner und Nicht-WordPress-Projekt
# -------------------------------------------------------------
echo -n "[Test 24] Größenanalyse für leeren Ordner und allgemeines Projekt ... "
T24_DIR="$TEST_TMP/t24_project"
mkdir -p "$T24_DIR/leer" "$T24_DIR/allg/assets/img" "$T24_DIR/allg/backups" "$T24_DIR/log" "$T24_DIR/status"
cp "$MAIN_SCRIPT" "$T24_DIR/backup_full_db_files_zip.sh"
dd if=/dev/zero of="$T24_DIR/allg/backups/dump.sql" bs=1024 count=60 2>/dev/null
dd if=/dev/zero of="$T24_DIR/allg/assets/img/banner.png" bs=1024 count=30 2>/dev/null
cat << EOF > "$T24_DIR/.env.leer"
PROJECT_NAME='leer'
PROJEKT_BASIS_DATEINAME='leer'
SOURCE_FILES_DIR='$T24_DIR/leer'
EOF
cat << EOF > "$T24_DIR/.env.allg"
PROJECT_NAME='allg'
PROJEKT_BASIS_DATEINAME='allg'
SOURCE_FILES_DIR='$T24_DIR/allg'
EOF

leer_out="$("$T24_DIR/backup_full_db_files_zip.sh" --size --project=leer)"
grep -q "0 B (0 Dateien" <<< "$leer_out" || { echo "FAILED: Leerer Ordner nicht sauber gemeldet"; exit 1; }

allg_out="$("$T24_DIR/backup_full_db_files_zip.sh" --size --project=allg)"
grep -q "Backups & Archive" <<< "$allg_out" || { echo "FAILED: Allgemeiner Backup-Cluster fehlt"; exit 1; }
grep -q "Medien (Bilder, Videos, Audio)" <<< "$allg_out" || { echo "FAILED: Allgemeiner Medien-Cluster fehlt"; exit 1; }
grep -q "allg/backups/dump.sql" <<< "$allg_out" || grep -q "backups/dump.sql" <<< "$allg_out" || { echo "FAILED: Größte Datei im allgemeinen Projekt fehlt"; exit 1; }
echo "OK"

echo "======================================"
echo "Alle Retention-Tests ERFOLGREICH BESTANDEN!"
echo "======================================"
