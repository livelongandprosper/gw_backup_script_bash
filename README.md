# Backup & WordPress Update Scripts #

Free to use. Feedback is welcome: Gregor Wendland, hello@gregor-wendland.com, https://gregor-wendland.com/anfrage-an-webentwickler/

Eine Übersicht aller Versionsänderungen und Neuerungen befindet sich im [CHANGELOG.md](CHANGELOG.md).

---

## Einrichtung bei einem neuen Kunden in 3 Schritten ##

Die Einrichtung auf einem neuen Shared-Hosting-Account oder Server erfolgt in drei einfachen Schritten ohne Root-Rechte:

1. **Repo-Ordner hochladen**
   Den Skript-Ordner per SSH, Git oder SFTP auf den Server in das gewünschte Verzeichnis legen (z.B. `~/scripts/` oder neben die Website-Verzeichnisse):
   ```bash
   cd ~/scripts
   chmod +x backup_full_db_files_zip.sh update_wp.sh
   ```

2. **WordPress-Installationen automatisch scannen & Backups einrichten**
   ```bash
   ./backup_full_db_files_zip.sh --scan-wp
   ```
   *Durchsucht den übergeordneten Ordner (`..`) sowie – falls vorhanden – `../../html/` nach WordPress-Installationen, liest Datenbank-Zugangsdaten aus `wp-config.php` aus, schlägt Projektnamen vor und legt `.env.<projekt>` (chmod 600) an.*

3. **Update-Verwaltung, Gotenberg & WP-CLI initialisieren**
   ```bash
   ./update_wp.sh --setup
   ```
   *Prüft PHP-CLI und Tools, richtet die zentrale Gotenberg-9-Verbindung (`.gotenberg`) ein, lädt bei Bedarf WP-CLI automatisch nach `./bin/` herunter (inkl. SHA-512 Prüfung) und erzeugt `.update.<projekt>` mit automatisch ermitteltem Startseiten-Text (`MUST_CONTAIN`), Prüf-/Screenshot-Pfaden aus der XML-Sitemap und Rollback-Vorgaben.*

Fertig! Danach können Backups und Updates jederzeit interaktiv per Menü oder automatisiert per CLI/SSH aufgerufen werden:
```bash
# Backup ausführen:
./backup_full_db_files_zip.sh --project=kundeA

# Gotenberg-Verbindung testen:
./update_wp.sh --test-screenshot

# WordPress-Updates sicher ausführen (mit Backup, Vor-/Nachprüfung, Gotenberg-Screenshots und Rollback-Skript):
./update_wp.sh --project=kundeA
```

---

## backup_full_db_files_zip.sh ##
- Dateien werden gezipt, Datenbankdump mit mysqldump erstellt und gezipt
    - beim Packen der Dateien ist es möglich Ordner auszuschließen
- es können beliebig viele Datenbanken gesichert werden (nicht auf eine feste Anzahl begrenzt)
- **ein Skript für beliebig viele Projekte**: jedes Projekt (z.B. jede Website) bekommt seine
  eigene Konfigurationsdatei, es muss keine eigene Skript-Kopie pro Projekt angelegt werden
- **automatische WordPress-Erkennung & Konfigurations-Import**:
  - durchsucht Verzeichnisse (standardmäßig `..` sowie – falls vorhanden – `../../html/`, alternativ beliebige bzw. mehrere kommagetrennte Ordner und Unterordner) automatisch nach WordPress-Installationen
  - liest Datenbankzugangsdaten (DB_NAME, DB_USER, DB_PASSWORD, DB_HOST) direkt aus der `wp-config.php` aus
  - nutzt dafür ein echtes PHP-CLI, das automatisch gesucht wird (auch unter Hoster-Pfaden wie `/opt/RZphp83/bin/php-cli` bei Strato, wo `php` selbst die CGI-Variante ist); ohne PHP-CLI greift ein `sed`-Ersatzweg. Vorgabe per `BACKUP_PHP_BIN=/pfad/zu/php`, Abschalten per `BACKUP_PHP_BIN=none`
  - schlägt Projektnamen / Basisdateinamen anhand von Domain (`WP_HOME`/`WP_SITEURL`) oder Ordnernamen vor
  - richtet auf Wunsch automatisch empfohlene WordPress-Ausschlussregeln (Cache, Backups, .git) ein
- **Selbstprüfung direkt nach dem Backup (`verify_backup`)**:
  - jede erzeugte ZIP-Datei wird mit `unzip -tq` auf Integrität getestet
  - Datenbankdumps werden auf mysqldump-Kopfzeile, `-- Dump completed`-Abschluss und WordPress-Tabellen (`<prefix>options`, `<prefix>posts`) geprüft
  - Dateigröße wird mit dem vorherigen Backup verglichen (> 30 % Abweichung erzeugt eine Warnung)
  - die Prüfung läuft VOR einem optionalen Löschen nach Übertragung (`DELETE_IF_TRANSMITTED`)
  - schlägt die Prüfung fehl, erhält die Datei die Endung `.defekt`: sie zählt nicht als Backup, wird nicht übertragen und nach 7 Tagen entfernt
- **Aufbewahrung (Retention) nach Sicherungsart**:
  - ein Satz ist vollständig, wenn er einem Sicherungsumfang entspricht: `alles`, `db` (alle Datenbanken) oder `dateien`; unvollständig ist er nur, wenn eine erwartete Datenbank fehlt
  - in der Wochen- und Monatsstaffel bleibt je Zeitraum der jüngste Satz mit Datenbank(en) **und** der jüngste Satz mit Datei-Archiv erhalten (wichtig bei täglich `--scope=db` und wöchentlich `alles`)
  - Sätze mit nicht lesbarem Datum werden nie gelöscht; die Altersberechnung benötigt kein GNU-/BSD-spezifisches `date`
  - Altprojekte ohne `RETENTION_MODE`: `BACKUP_LIVE_TIME > 0` wirkt wie `RETENTION_MODE='tage'`, sonst `aus`
- **Schutz vor parallelen Läufen**: je Projekt eine Sperre (`.<basisname>.backup.lock`); ein zweiter Lauf desselben Projekts endet mit Exit-Code `2`, verwaiste Sperren werden automatisch übernommen
- **Healthchecks.io Alarmierung**:
  - optionaler Ping bei Start (`<url>/start`) und bei Beendigung (`<url>/<exitcode>`) an `HEALTHCHECK_URL`
  - pro Kunde/Projekt ein eigener Check in Healthchecks.io (Ausführungszeitraum passend zum Cronjob, z.B. täglich mit 1 Tag Gnadenfrist)
  - Fehler beim Ping beeinträchtigen das Backup nicht
- **Ehrliche Exit-Codes**:
  - `0` = Alles in Ordnung
  - `1` = Warnungen (z.B. Übertragung fehlgeschlagen, aber lokale Backups intakt; Größenabweichung > 30 %)
  - `2` = Fehler (Dump oder Datei-ZIP fehlt/defekt; mysqldump/zip fehlgeschlagen; für den gewählten Umfang ist in der Projektdatei nichts zu sichern; Projektdatei nicht lesbar)
  - Bei zwei Übertragungszielen (rsync und SFTP) gilt die Übertragung nur als gelungen, wenn beide gelungen sind. Nach einer gescheiterten Übertragung wird auf dem Zielserver nichts gelöscht.
  - Der Mindestbestand (`KEEP_MIN_SETS`) gilt getrennt für Sätze mit Datenbank und Sätze mit Datei-Archiv. Dateien mit 0 Bytes zählen nicht als Backup.
- **Maschinenlesbarer Status & CLI-JSON**:
  - nach jedem Lauf wird `status/<PROJEKT>.last.json` geschrieben (inkl. Dateipfaden, Byte- und menschenlesbaren Größen `groesse_lesbar`, `gesamt_bytes` und `gesamt_groesse_lesbar`)
  - `hinweise` listet, was fehlt, aber Status und Exit-Code nicht ändert: Fehlt dem Datenbankbenutzer das Recht EVENT, wird ohne Events gesichert und das hier vermerkt (viele Hoster vergeben das Recht nicht; als Warnung stünde jeder Lauf dort dauerhaft auf Gelb)
  - `--json` gibt den Status als reines JSON auf `stdout` aus (restliche Ausgaben auf `stderr`)
- **Optionaler Quiet-Modus**: `--quiet` / `-q` gibt nur Fehler und eine einzeilige Zusammenfassung (inkl. Dauer und Backup-Größe) aus
- Am Ende jedes Backup-Laufs werden neben der Gesamtdauer auch die menschenlesbare Gesamtgröße und die Größen der einzelnen erzeugten Backup-Dateien angezeigt (und im Projekt-Log festgehalten)
- pro Lauf frei wählbar: alle Projekte oder nur ein bestimmtes, und alles/nur Datenbank(en)/nur Dateien
- Backup-Dateien werden in ein Projekt-Verzeichnis gespeichert
- Speichern der Backup-Dateien via sftp oder rsync möglich
    - per sftp werden nur Dateien übertragen, die auf dem Zielserver fehlen oder dort unvollständig sind (Vergleich von Name und Größe)
    - sind sftp und rsync konfiguriert, gilt die Aufbewahrung auf beiden Zielen
- liegt der Skriptordner innerhalb des gesicherten Website-Ordners, werden die Backup-, Log- und Statusordner des Skripts automatisch vom Datei-ZIP ausgeschlossen
- `DB_<n>_HOST` versteht `host`, `host:port` und `host:/pfad/zum/mysql.sock`
- Jeder backup-Vorgang wird in einer Log-Datei dokumentiert
- eine gesicherte Datenbank kann interaktiv wieder eingespielt werden (`--restore`)
- beim Einrichten eines Projekts kann optional die Größe des zu sichernden Datenordners angezeigt werden
- beim Aufruf ohne Parameter im Terminal erscheint ein interaktives Hauptmenü mit allen Aktionen
- **Selbst-Aktualisierung** auf die neueste getaggte Version mit `--self-update` (siehe unten)

---

## update_wp.sh ##

Skript zur sicheren Durchführung von WordPress Core-, Plugin-, Theme- und Sprachdateien-Updates:

- **Selbstinstallation & WP-CLI**:
  - prüft PHP-CLI und Systemtools
  - nutzt `wp` aus dem `PATH` oder lädt automatisch `./bin/wp-cli.phar` herunter (inkl. SHA-512 Hash-Prüfung)
  - `--update-wpcli` aktualisiert WP-CLI bei Bedarf
- **Zentraler Gotenberg 9 Screenshot-Dienst (`.gotenberg`)**:
  - Visuelle Vorher-/Nachher-Prüfung über eigenen Gotenberg 9 Chromium-Dienst (`https://gotenberg.gregor-wendland.com`)
  - Basic-Auth ohne Passwortübertragung in CLI/Prozessliste (`curl -K -`)
  - Multi-Viewport (Desktop `1440px`, Mobile `390px`), `waitDelay` (Standard: `5s`), Cookies und Ignore-Bereiche (`SCREENSHOT_IGNORE_RECTS`)
  - Ampel-Schwellenwerte: $< 1.0\,\%$ GRÜN, $1.0 - 5.0\,\%$ GELB, $> 5.0\,\%$ ROT
  - Fällt Gotenberg aus, bricht das Update nicht ab, sondern meldet kontrolliert GELB
- **Setup-Assistent (`--setup`)**:
  - Ermittelt `SITE_URL` automatisch per WP-CLI (`wp option get siteurl`)
  - Ermittelt `MUST_CONTAIN` direkt aus dem ausgelieferten Startseiten-HTML (bevorzugt `blogname` falls exakt im Quelltext vorhanden, sonst `<h1>`, `<title>`-Segment, `og:site_name` oder sichtbaren Body-Text), damit die `grep -F`-Prüfung zuverlässig greift
  - Liest `CHECK_PATHS` und `SCREENSHOT_PATHS` automatisch aus der Website-Sitemap (`robots.txt`, `/wp-sitemap.xml`, `/sitemap_index.xml`, `/sitemap.xml` inkl. Sitemap-Index mit Bevorzugung von `page`-Sitemaps; Fallback: `/`)
  - Lässt `SKIP_PLUGINS` standardmäßig leer (`keine`), damit keine regulären Plugins versehentlich von Sicherheitsupdates ausgeschlossen werden (`SKIP_PLUGINS` ist nur für bewusste manuelle Ausnahmen gedacht)
- **Sicherer Ablauf pro Projekt (`--project=<name>|alle`)**:
  1. Lock-Datei pro Projekt verhindert parallele Ausführung
  2. **Vorprüfung**: `wp core is-installed`, kein Wartungsmodus, HTTP-Status 200 auf allen Prüfseiten und Vorkommen von `MUST_CONTAIN` auf der Startseite. Bei Vorfehlern sofortiger Abbruch (ROT = "schon vorher defekt")
  3. **Backup-Pflicht**: Führt vor dem Update `./backup_full_db_files_zip.sh --project=<name> --scope=alles --json` aus. Fortsetzung nur bei Exitcode 0 oder 1 (mit verifizierten Dateien). Bei `--no-backup` wird ein vorhandenes Backup verlangt, das jünger als `BACKUP_MAX_AGE_MIN` (Standard: 60 Min) und Status "ok" ist
  4. **Stand vorher sichern**: Core-Version, Plugin-/Theme-Listen (`--format=json`), Zeilenzahlen der Logs, HTTP-Antwortzeiten sowie HTML-Kopien aller `CHECK_PATHS` (`html/vorher_<slug>.html`) werden in `update-runs/<projekt>/<datum>/` archiviert
  5. **Vorher-Screenshots**: Erstellt Desktop- und Mobile-Screenshots aller `SCREENSHOT_PATHS` über Gotenberg 9
  6. **Updates**: Vorab frische Ermittlung verfügbarer Updates (Löschen und Neuabruf der Update-Transients `update_core`, `update_plugins`, `update_themes` – auch im `--dry-run`), anschließend Core, Core-DB, Plugins (unter Ausschluss von `SKIP_PLUGINS`), Themes, Sprachen, Cache-Leerung (`wp cache flush` sowie automatisch `wp rocket clean --confirm` für WP Rocket und `wp fastest-cache clear all and minified` für WP Fastest Cache) und abschließender Transient-Refresh für einen aktuellen Backend-Stand. Ein Einzelfehler stoppt Folgeschritte nicht
  7. **Nachprüfung (Post-Check)**:
     - `wp core verify-checksums`
     - Plugin- und Theme-Versionsdiff
     - Log-Analyse auf neue Zeilen und Fatal Errors
     - HTTP-Status 200, `MUST_CONTAIN` und Fehlertext-Erkennung auf allen Prüfseiten
     - **Normalisierter HTML-Vorher-/Nachher-Vergleich**: Sichert `html/nachher_<slug>.html` für alle `CHECK_PATHS`, entfernt Kommentare sowie `<script>`/`<style>`/`<noscript>`-Blöcke und prüft sichtbaren Text, `<title>` und `<h1>` (ROT bei > 50 % Textverlust oder verschwundenem `<title>`/`<h1>`, GELB bei abweichendem Inhalt inkl. Diff in `html/diff_<slug>.diff`)
     - Antwortzeit-Vergleich (> 2× Verlangsamung erzeugt Warnung)
     - **Nachher-Screenshots & Differenzanalyse**:
       - Maskiert optionale Ignore-Rechtecke und berechnet die Abweichung (ImageMagick `compare` / PHP-GD)
       - Differenzbilder werden in `update-runs/<projekt>/<datum>/screenshots/` gespeichert
  8. **Ampel-Status & Exit-Codes**:
     - **GRÜN (0)**: Alle Updates und Prüfungen bestanden, visuelle Abweichung $< 1.0\,\%$
     - **GELB (1)**: Einzelne Updates übersprungen/fehlgeschlagen, neue Notices/Warnungen im Log, visuelle Abweichung 1.0–5.0 %, Gotenberg nicht erreichbar oder Antwortzeit > 2× verlangsamt
     - **ROT (2)**: Backup nicht OK, HTTP ≠ 200, Fatal Error, Checksummen falsch, visuelle Abweichung $> 5.0\,\%$ oder `core update-db` fehlgeschlagen
  9. **Automatisches Rollback-Skript**:
     - erzeugt `update-runs/<projekt>/<datum>/rollback.sh` mit exakten Downgrade-Befehlen für alle geänderten Plugins/Themes/Core sowie Hinweisen zum Restore via `backup_full_db_files_zip.sh --restore`
- **Parameter & Menü**:
  - Ohne Parameter: Interaktives Hauptmenü (Projekt aktualisieren, alle, Dry-Run, Setup, Gotenberg-Verbindungstest, letzte Läufe, Rollback-Befehle)
  - CLI: `--project=`, `--dry-run`, `--no-backup`, `--no-screenshots`, `--only=core|plugins|themes|languages`, `--setup`, `--update-wpcli`, `--test-screenshot`, `--json`, `--help`
  - Automatische Bereinigung von Update-Runs älter als 90 Tage

### Empfohlene Software für visuelle Prüfungen ###
Für die visuelle Regressionsprüfung wird eines der folgenden Werkzeuge empfohlen:
- **ImageMagick CLI** (`compare` oder `magick compare`): Ideal für pixelgenaue RMSE-Metriken und Differenzbilder.
  *(Installation z. B. via `apt-get install imagemagick` oder `brew install imagemagick`)*
- **PHP mit GD-Erweiterung** (`php-gd`): Portabler Fallback ohne CLI-Binaries.
  *(Installation z. B. via `apt-get install php-gd`)*
- *Hinweis:* Ist keines dieser Werkzeuge vorhanden, warnt das Skript beim Setup und nutzt eine Dateigrößen-Heuristik, oder die Prüfung kann in `.update.<projekt>` (`ENABLE_SCREENSHOTS="no"`) bzw. per CLI (`--no-screenshots`) übersprungen werden.

### Einrichtung / Zugangsdaten ###
Das Skript kann für beliebig viele Projekte im selben Ordner verwendet werden. Jedes
Projekt bekommt eine eigene Konfigurationsdatei nach dem Muster `.env.<projektname>`
(z.B. `.env.kundeA`, `.env.kundeB`). Existiert für ein Projekt noch keine solche Datei,
startet automatisch ein interaktiver Setup-Assistent, der nach den nötigen Zugangsdaten
fragt (Datenbank(en), Zielordner, optional sftp/rsync, Standard-Umfang) und daraus die
`.env.<projektname>`-Datei anlegt (Zugriffsrechte 600). Bei jedem weiteren Aufruf wird
diese Datei einfach eingelesen, es muss nichts mehr manuell im Skript eingetragen werden.

Beim Datenbank-Setup wird so lange nach weiteren Datenbanken gefragt, bis der
Datenbankname leer gelassen wird – es können also beliebig viele Datenbanken pro
Projekt konfiguriert werden (in der `.env.<projektname>`-Datei als `DB_COUNT` und `DB_1_*`, `DB_2_*`, ... gespeichert).

Eine `.env.example` liegt als Referenz bei, welche Werte konfiguriert werden können.
`.env.<projektname>`-Dateien enthalten Zugangsdaten und sind über
`.gitignore` von der Versionsverwaltung ausgeschlossen – sie sollten niemals
eingecheckt werden.

### Interaktives Hauptmenü ###
Wird das Skript in einem Terminal ohne jegliche Parameter aufgerufen, erscheint
ein Hauptmenü, über das sich alle Funktionen bequem auswählen lassen – ohne
dass man sich die einzelnen CLI-Parameter merken muss:

```
======================================
BackupScript - Hauptmenü
======================================
  1) Ein Projekt sichern
  2) Alle Projekte sichern
  3) Neues Projekt einrichten
  4) WordPress-Installationen suchen & einrichten
  5) Pre-Check & Sicherheitsstatus prüfen
  6) Datenbank wiederherstellen
  7) Projekt-Datengröße anzeigen
  8) Projektübersicht anzeigen
  9) Aufbewahrung prüfen / einstellen (Staffel/GVS)
 10) SSH-Key generieren / anzeigen / per SFTP hinterlegen
 11) SFTP- & rsync-Verbindung testen
  0) Beenden
======================================
```

- **Ein Projekt sichern**: sichert ein einzelnes Projekt (Auswahl, falls mehrere vorhanden
  sind); führt vorab einen automatischen Pre-Check durch und fragt, was gesichert werden soll (Standard/nur Datenbank(en)/nur Dateien/alles).
- **Alle Projekte sichern**: sichert nacheinander alle konfigurierten Projekte; führt für jedes Projekt Pre-Checks durch und fragt vorher nach dem gewünschten Umfang.
- **Neues Projekt einrichten**: startet den Setup-Assistenten für ein neues Projekt (erkennt
  einen angegebenen WordPress-Ordner automatisch und übernimmt dessen Zugangsdaten).
- **WordPress-Installationen suchen & einrichten**: scannt ein übergeordnetes oder
  angegebenes Verzeichnis nach allen vorhandenen `wp-config.php`-Dateien, extrahiert
  die Datenbank-Zugangsdaten, schlägt Projektnamen/Domains vor und legt die `.env`-Dateien
  im Batch oder einzeln an.
- **Pre-Check & Sicherheitsstatus prüfen**: führt gezielte Diagnose- und Sicherheitsprüfungen (WordPress Debug-Status, Debug-Logs, Upload-Sicherheit/Webshells, DB-Erreichbarkeit) mit farblicher Hervorhebung durch, ohne ein Backup zu starten.
- **Datenbank wiederherstellen**: entspricht `--restore` (siehe unten).
- **Projekt-Datengröße anzeigen**: analysiert die Größe des Website-Ordners (inkl.
  Bereichs- und Dateityp-Clustern, Verzeichnisbaum, größten Ordnern ohne Doppelzählung und
  größten Einzeldateien unter Berücksichtigung von `SOURCE_FILES_DIR_IGNORE`) sowie der bisherigen
  Backups eines oder aller Projekte (entspricht `--size`).
- **Projektübersicht anzeigen**: listet alle konfigurierten Projekte mit Anzahl der
  Datenbanken, Website-Ordner, Standard-Umfang und dem letzten Backup auf.
- **Aufbewahrung prüfen / einstellen (Staffel/GVS)**: zeigt die geplante Aufbewahrungsstaffel und erlaubt das Umstellen bestehender Projekte auf `staffel`.
- **SSH-Key generieren / anzeigen / per SFTP hinterlegen**: erzeugt einen passwortlosen OpenSSH-Key unter `.ssh/`, zeigt Copy-Paste-Befehle an und kann ihn per SFTP auf dem Zielserver hinterlegen.
- **SFTP- & rsync-Verbindung testen**: prüft konfigurierte SFTP- und rsync-Zugangsdaten (inkl. Port, Key/Passwort und Zielverzeichnis) nicht-destruktiv für ein oder alle Projekte (entspricht `--test-remote`).

Das Menü wird nur angezeigt, wenn das Skript interaktiv (in einem Terminal) und
komplett ohne Parameter aufgerufen wird. Sobald ein Parameter übergeben wird
(z.B. `--project=`, `--scope=`, `--restore` oder `--scan-wp`), wird das Menü übersprungen und
direkt wie angegeben verfahren – dadurch bleiben bestehende Cronjobs unverändert
lauffähig.

### Automatische WordPress-Erkennung (`--scan-wp`) ###
Das Skript kann selbstständig WordPress-Installationen suchen und vollständig einrichten:

```
./backup_full_db_files_zip.sh --scan-wp              # sucht in .. sowie in ../../html/ (falls vorhanden)
./backup_full_db_files_zip.sh --scan-wp=/var/www     # sucht in einem spezifischen Ordner (mehrere kommagetrennt möglich)
```

- **Pfad-Erkennung:** Unterstützt relative Pfadangaben (z.B. `..`, `../../html`, `.`, `../sites`), mehrere kommagetrennte Suchordner sowie absolute Pfade.
- **Automatisches Auslesen:** `DB_NAME`, `DB_USER`, `DB_PASSWORD`, `DB_HOST` und Tabellen-Präfixe werden direkt und sicher aus `wp-config.php` ausgelesen.
- **Intelligente Vorschläge:** Aus `WP_HOME`, `WP_SITEURL` oder dem Ordnernamen wird automatisch ein passender Projektname vorgeschlagen.
- **Ausschlussmuster:** Typische WordPress-Cache- und Backup-Verzeichnisse (z.B. `*/wp-content/cache/*`, `*/wp-content/uploads/backwpup*/*`, `*/wp-content/updraft/*`, `*/wp-content/backups-dup-lite/*`, `*/wp-content/backups-dup-pro/*`, `*/wp-content/wpvividbackups/*`, `*/wp-content/ai1wm-backups/*`, etc.) werden auf Wunsch direkt als Ausschluss hinterlegt.
- **Externe Übertragung (SFTP/rsync) & SSH-Key-Assistent:** Auf Wunsch können pro Installation direkt SFTP- und/oder rsync-Zugangsdaten (inkl. abweichender Ports über `SFTP_PORT`/`RSYNC_PORT`, SSH-Key oder Passwort-Authentifizierung via `SFTP_PASSWORD`/`RSYNC_PASSWORD` ohne `sshpass`) sowie `DELETE_IF_TRANSMITTED` konfiguriert und direkt im Anschluss getestet werden; bei mehreren Installationen werden die zuletzt eingegebenen Werte als Standardvorschlag übernommen.
  - *SSH-Key direkt bei der Einrichtung generieren & per SFTP hinterlegen:* Im Setup-Assistenten, im WordPress-Auto-Import sowie über Hauptmenüpunkt `10` kann direkt ein passwortloser OpenSSH-Key (`ed25519`, Fallback `rsa-4096`) im geschützten Unterordner `.ssh/id_ed25519_backup` des Backup-Skript-Verzeichnisses (`chmod 700`/`600` + `.htaccess`-Sperre) erzeugt werden. Der öffentliche Schlüssel (`.pub`) wird anschließend direkt samt fertigen Copy-Paste-Befehlen (für `~/.ssh/authorized_keys` auf dem Zielserver und `ssh-copy-id`) angezeigt und kann auf Wunsch **direkt per SFTP mit Passwortabfrage** auf den Zielserver hochgeladen werden (trägt den OpenSSH-Key in `.ssh/authorized_keys` ein, ohne bestehende Keys zu überschreiben, und verifiziert anschließend den passwortlosen Login).
  - *Passwort-Authentifizierung ohne `sshpass`:* Alternativ zum SSH-Key können `SFTP_PASSWORD` bzw. `RSYNC_PASSWORD` hinterlegt werden (über OpenSSH `SSH_ASKPASS` ohne Drittanbieter-Tool `sshpass` und ohne sichtbare Passwörter in der Prozessliste).
- **Manuelle Ergänzung:** Sollten Zugangsdaten fehlen oder abweichen, können alle Werte während des Assistenten bestätigt, angepasst oder manuell eingegeben werden.

### Projekt- und Umfang-Auswahl beim Backup ###
Für nicht-interaktive Aufrufe (z.B. per Cronjob) stehen zwei Parameter zur
Verfügung, die auch weiterhin ohne Menü direkt funktionieren:

```
./backup_full_db_files_zip.sh                          # interaktiv: zeigt das Hauptmenü
./backup_full_db_files_zip.sh --scan-wp                # WordPress-Installationen scannen & importieren
./backup_full_db_files_zip.sh --project=kundeA          # nur Projekt "kundeA"
./backup_full_db_files_zip.sh --project=alle            # alle Projekte
./backup_full_db_files_zip.sh --project=alle --scope=db # bei allen Projekten nur die Datenbank(en)
./backup_full_db_files_zip.sh --scope=dateien           # nur Dateien (Projekt ggf. interaktiv wählen)
```

Dateien wie `.env.<name>.bak`, `.env.<name>.orig` oder `.env.<name>.tmp.<pid>` sind keine Projekte
und werden bei `--project=alle` nicht gesichert.

Wird `--project=<name>` mit einem noch unbekannten Namen angegeben, startet
automatisch der Setup-Assistent für dieses neue Projekt. Fehlt der `--scope`-Parameter
und ist im Projekt kein `DEFAULT_SCOPE` hinterlegt, wird interaktiv danach gefragt
(alles / nur Datenbank(en) / nur Dateien).

### Datenbank wiederherstellen (`--restore`) ###
Um eine gesicherte Datenbank wieder einzuspielen, steht der Parameter `--restore`
zur Verfügung:

```
./backup_full_db_files_zip.sh --restore                    # Projekt ggf. interaktiv wählen
./backup_full_db_files_zip.sh --restore --project=kundeA    # Restore für Projekt "kundeA"
```

Das Skript fragt (falls das Projekt mehr als eine Datenbank hat) nach der
gewünschten Datenbank, schlägt automatisch gefundene Backup-Dateien im
Projekt-Verzeichnis zur Auswahl vor (`.sql` und `.sql.zip`, alternativ ist auch
die manuelle Angabe eines Pfads möglich) und entpackt gezippte Backups bei
Bedarf automatisch. Vor dem eigentlichen Import mit `mysql` (bzw. `mariadb`) muss der Vorgang
noch einmal ausdrücklich mit `ja` bestätigt werden, da die Zieldatenbank dabei
überschrieben wird. Eine leere oder ungültige Auswahl bricht den Vorgang ab. `--restore` funktioniert immer nur für ein einzelnes
Projekt (kein `--project=alle`).

Dumps neuerer `mariadb-dump`-Versionen beginnen mit einer Sandbox-Zeile, die verhindert, dass ein manipulierter Dump
beim Einspielen Befehle auf dem eigenen Rechner ausführt. Kennt der Client den Sandbox-Modus, importiert `--restore`
immer mit `--sandbox`. Kennt er ihn nicht (MySQL, ältere MariaDB), wird genau diese Zeile übersprungen und, soweit
vorhanden, `--binary-mode` als Ersatzschutz gesetzt. Der Dump selbst bleibt unverändert.

Eingespielt wird nur ein vollständiger Dump: Scheitert das Entpacken oder fehlt am Ende `-- Dump completed`, bricht
`--restore` vor dem Import ab. Importiert wird mit `utf8mb4`. Ein entpacktes Archiv liegt nur während des Imports im
temporären Ordner und wird bei jedem Ende gelöscht, auch nach Strg+C. Bricht der Import selbst mittendrin ab, kann
die Datenbank teilweise überschrieben sein; dann dasselbe Backup nach Behebung der Ursache erneut einspielen.

### Größe des Datenordners & Speicher-Cluster anzeigen (`--size` / Menüpunkt 7) ###
Über Hauptmenüpunkt `7` oder direkt per CLI (`--size`) lässt sich für ein einzelnes Projekt oder alle Projekte analysieren, woher große Datenmengen stammen:

```
./backup_full_db_files_zip.sh --size                    # interaktive Projektauswahl (bzw. alle)
./backup_full_db_files_zip.sh --size --project=kundeA   # Analyse gezielt für "kundeA"
./backup_full_db_files_zip.sh --size --project=alle --json  # Ausgabe als strukturiertes JSON
```

Die Auswertung erfolgt in einem einzigen portablen Durchlauf und zeigt:
- **Gesamtgröße & Backup-Anteil**: Dateigröße gesamt, Datenträgerbelegung (`du -sk`), durch `SOURCE_FILES_DIR_IGNORE` ausgeschlossener Anteil sowie die effektiv zu sichernde Größe.
- **Cluster nach Bereich (Herkunft, Summe = 100 %)**: Bei WordPress automatisch gruppiert nach *Backups & Archive im Webroot*, *Caches & Temporäres*, *Logs & Fehlerprotokolle*, *Medien & Uploads* (inkl. Unterteilung in Bilder, Videos/Audio, Dokumente), *Plugins* (inkl. Top 5), *Themes* (inkl. Top 3), *WordPress-Core* und *Sonstiges* (für Nicht-WordPress-Ordner entsprechend allgemeine Bereichs-Cluster).
- **Cluster nach Dateityp (Summe = 100 %)**: Gruppierung nach *Archive & Backups*, *Videos & Audio*, *Bilder & Grafiken*, *Dokumente*, *Logs*, *Code, Fonts & Web* sowie *Sonstiges* inklusive Dateianzahl und durchschnittlicher Dateigröße.
- **Größte Ordner (geclustert)**: Kompakter Verzeichnisbaum ab 1 % Anteil (bis Tiefe 4) plus die Top 15 Ordner nach *direkt* enthaltenem Volumen (ohne Eltern-Doppelzählung).
- **Top 15 größte Einzeldateien** sowie Hinweise auf große, noch nicht durch `SOURCE_FILES_DIR_IGNORE` ausgeschlossene Backup-Archive, Caches oder Logs im Webroot.
- **Bisherige Backups**: Gesamtgröße sowie Aufteilung in Datenbank-Backups und Datei-Archive.

Auch beim Einrichten eines Projekts (Setup-Assistent) kann diese Analyse optional direkt vor der Eingabe der Ausschlussmuster aufgerufen werden.

### Pre-Backup & Sicherheitsprüfung (`--check` / Menüpunkt 5) ###
Vor Backups (besonders vor CMS-/Plugin-Updates) führt das Skript automatische Pre-Checks durch. Diese können auch jederzeit separat aufgerufen werden:

```
./backup_full_db_files_zip.sh --check                  # Pre-Check für alle bzw. ausgewählte Projekte
./backup_full_db_files_zip.sh --check --project=kundeA  # Pre-Check gezielt für "kundeA"
./backup_full_db_files_zip.sh --test-remote --project=kundeA  # SFTP-/rsync-Verbindung testen
```

**Was wird geprüft? (mit übersichtlicher Farbcodierung `[✓ OK]`, `[⚠ WARNUNG]`, `[✖ ACHTUNG]`):**
- **Festplattenspeicher:** Verfügbarer Speicherplatz auf dem Zielmedium (Warnung bei < 2 GB, Alarm bei < 500 MB).
- **WordPress Debug-Modus:**
  - Status von `WP_DEBUG` (Warnung, falls im Produktivbetrieb noch aktiv).
  - Status von `WP_DEBUG_DISPLAY` (kritische Warnung, falls Fehler im Browser für Besucher sichtbar ausgegeben werden).
  - Prüfung auf vorhandene `wp-content/debug.log` inklusive Größenermittlung und Warnung bei übermäßigem Datenvolumen (> 10 MB).
- **PHP Error-Logs:** Auffinden von `error_log`-Dateien in Haupt- und Admin-Verzeichnissen.
- **Wartungsmodus:** Erkennung von aktiven `.maintenance`-Dateien.
- **Sicherheits- & Malware-Heuristik (Hacks):**
  - **Uploads-Ordner:** Jede PHP-Datei in `wp-content/uploads/` wird eingestuft: *auffällig* (führt Eingaben aus oder entschlüsselt Code zur Laufzeit), *unbekannt* (keinem bekannten Plugin zugeordnet) oder *erwartet* (von einem bekannten Plugin erzeugt, erkannt an Pfad und Inhalt, z. B. Vorlagen-Cache von WPML). Die vollständige Liste steht in `status/<projekt>.uploads-php.txt`. Kein Malware-Scanner: Die Prüfung macht Ungewöhnliches sichtbar.
  - **Kern-Dateien:** Prüfung von `wp-config.php` und `index.php` auf verdächtige Code-Verschleierungsmuster (`eval(base64_decode...)`).
  - **Versteckte Skripte:** Suche nach versteckten PHP-Dateien (`.*.php`).
- **Datenbank-Erreichbarkeit:** Live-Verbindungstest und Ermittlung der vorhandenen Tabellenanzahl vor Beginn des Dumps.

### Sicherheit & Robustheit (Einsatz innerhalb & außerhalb des Webroots) ###

Das Skript ist so konzipiert, dass es sowohl **außerhalb des Webroots** (empfohlene Best Practice) als auch **innerhalb des Webroots** sicher und stabil betrieben werden kann:

1. **Webroot-Schutz (.htaccess für Apache 2.4 & 2.2):**
   - Das Skript erzeugt in allen Backup-Verzeichnissen sowie im `log/`-Ordner automatisch moderne Schutzregeln (`Require all denied` für Apache 2.4 mit Fallback auf `Deny from all` für Apache 2.2).
   - Im Hauptverzeichnis des Skripts werden sensible Konfigurationsdateien (`.env.*`), Logs (`*.log`), Shellskripte (`*.sh`) und Git-Dateien (`.git*`) vor direktem Webaufruf geschützt, ohne normale Webdateien (z. B. falls das Skript im Webroot liegt) zu blockieren.
2. **Nginx-Konfiguration (falls im Webroot unter Nginx betrieben):**
   - Da Nginx keine `.htaccess`-Dateien liest, empfiehlt sich in der Server-Konfiguration:
     ```nginx
     location ~ /\.(env|git|htaccess) { deny all; return 404; }
     location ~ /(log|.*_files)/.*\.(sql|zip|log)$ { deny all; return 404; }
     ```
3. **Dateirechte & Umask (`umask 077`):**
   - Alle neu angelegten Verzeichnisse, Backups, temporären Dateien und Logs werden mit restriktiven Rechten (nur für den ausführenden Benutzer les-/schreibbar) erzeugt. `.env.*`-Dateien werden standardmäßig auf `chmod 600` gesetzt.
4. **Fehlerbehandlung & Verlässlichkeit bei Datenbank-Dumps:**
   - Automatische Erkennung von `mysqldump`, `mariadb-dump` sowie gängigen Sonderpfaden (optional über `MYSQLDUMP_BIN` in `.env.<projekt>` konfigurierbar).
   - Fehlt `mysqldump`/`mariadb-dump` auf dem Server, scheitert die Datenbank-Sicherung mit Exit-Code `2` (ROT) und einer klaren Meldung. Einen Ersatz gibt es nicht (der PHP-Dumper wurde mit 3.0.0 entfernt). Im interaktiven Betrieb lässt sich ein eigener Pfad angeben. Auf solchen Servern die Datenbank anders sichern, z. B. über ein Backup-Plugin im WordPress-Backend.
   - Exit-Codes von `mysqldump`/`mariadb-dump` und `zip` werden explizit geprüft. Sollte ein Dump fehlschlagen, wird der Vorgang abgebrochen und keine unvollständige oder leere Backup-Datei erstellt.
   - Standardmäßig werden Tabellenstrukturen, Daten, Routines (`--routines`), Triggers (`--triggers`), Events (`--events`; ohne das Recht `EVENT` wird mit einem Hinweis ohne Events gesichert), `--quick`, `--max_allowed_packet=512M` und `--default-character-set=utf8mb4` verwendet.
   - Kompatibilität mit MySQL 8.0 und Managed Cloud DBs wird automatisch sichergestellt (`--column-statistics=0` und `--set-gtid-purged=OFF`, sofern vom Client unterstützt).
   - `DEFINER`-Deklarationen werden automatisch und portabel bereinigt (`CURRENT_USER`), um Restores auf anderen Servern zu vereinfachen. Bearbeitet werden nur Strukturzeilen, Inhalte in den Daten bleiben unverändert.
5. **Robustes Dateihandling & Bereinigung:**
   - Archivierung via `zip -y` (symbolische Links werden als Symlinks erhalten und führen nicht zu Endlosschleifen oder doppeltem Packen).
   - Umfassende Standard-Ausschlüsse für WordPress (Caches, BackWPup-, UpdraftPlus-, Duplicator-, WPvivid-, WP-STAGING-, Ai1wm-, BackupBuddy-/Solid-Backups-, Backuply-, BoldGrid-, WP-Time-Capsule-, Backup-Guard- und BackUpWordPress-Archive, Debug-/Error-Logs, Wordfence-Logs, `.DS_Store`, `node_modules`).
   - Dateilisten für sftp werden sicher per Shell-Globbing verarbeitet (kein fehleranfälliges `ls`-Parsing bei Leer- oder Sonderzeichen).
   - Bereinigungen nach erfolgreicher Übertragung (`DELETE_IF_TRANSMITTED`) sowie die Aufbewahrungsbereinigung (`RETENTION_MODE` / `staffel` / `tage`) erfolgen gezielt unter Ausschluss der Schutzdateien (`.htaccess`).

### Skript aktualisieren (`--self-update`) ###

```
./backup_full_db_files_zip.sh --check-update          # nur prüfen (0 = aktuell, 1 = neuere Version, 2 = Fehler)
./backup_full_db_files_zip.sh --self-update           # prüfen, Änderungen anzeigen, nachfragen, aktualisieren
./backup_full_db_files_zip.sh --self-update --yes     # ohne Rückfrage
./backup_full_db_files_zip.sh --self-update-rollback  # vorherige Version wiederherstellen
./backup_full_db_files_zip.sh --version
```

- Installiert werden ausschließlich **getaggte** Versionen (`vX.Y.Z`) aus dem öffentlichen GitHub-Repository, nie der Stand von `main`.
- Aktualisiert wird nur auf ausdrücklichen Aufruf. Im Cronjob wird weder geprüft noch aktualisiert; bei manuellem Aufruf im Terminal erscheint lediglich ein Hinweis auf eine neuere Version.
- `backup_full_db_files_zip.sh` und (falls vorhanden) `update_wp.sh` werden gemeinsam ersetzt. Konfigurationen (`.env.*`, `.update.*`, `.gotenberg`) bleiben unberührt.
- Jede Datei wird vor dem Austausch geprüft (`bash -n`, Versionsnummer passt zum Tag). Erst nach der Zustimmung (oder `--yes`) wird die neue Version einmal zur Probe gestartet (`--help`); bei „Nein“ läuft nichts von ihr. Die bisherige Version liegt danach in `.vorversion/`.
- Abgerufen wird nur über `https://` (auch bei Weiterleitungen). Eine Signaturprüfung gibt es nicht: Vertraut wird GitHub und dem Tag.
- Scheitert der Austausch mittendrin, werden schon ersetzte Dateien sofort zurückgeholt; beide Skripte haben immer denselben Stand.
- In einem Git-Arbeitsverzeichnis und während eines laufenden Backups wird nicht aktualisiert. Die Aktualisierung hat eine eigene Sperre (`.self_update.lock`): Ein Backup, das währenddessen startet, wartet bis zu 120 Sekunden und wird danach übersprungen (Exit-Code 2).

**Eine Version veröffentlichen** (erst dann sehen die Server sie):

```
# 1. SCRIPT_VERSION im Skript und CHANGELOG.md auf die neue Version setzen
# 2. Beide Testsuiten müssen grün sein
./test_retention_suite.sh && ./test_backup_suite.sh
# 3. Committen, taggen (Tag = "v" + SCRIPT_VERSION) und beides pushen
git commit -am "Version 2.4.0"
git tag -a v2.4.0 -m "Version 2.4.0"
git push GitHub main v2.4.0
```

Ein Tag ist das Versprechen „getestet“. Ein einmal veröffentlichtes Tag wird nicht verschoben – bei einem Fehler
kommt eine neue Version. Ältere Installationen ohne `--self-update` (vor 2.4.0) müssen einmalig von Hand
aktualisiert werden.

### Tests ###

```
./test_retention_suite.sh     # Aufbewahrung & Größenanalyse (24 Tests, benötigt weder Datenbank noch Netzwerk)
./test_backup_suite.sh        # Backup, Restore, Selbstprüfung, Sperren, SFTP/rsync, Self-Update, wp-config (54 Tests)
```

`test_backup_suite.sh` legt eine eigene Testdatenbank `backuptest_<pid>` an, sichert sie mit jedem
Dump-Verfahren, spielt sie über `--restore` wieder ein und vergleicht Prüfsummen. Die Datenbank wird
am Ende gelöscht. Zugangsdaten (Standard: `root`/`root` auf `localhost`):

```
TEST_DB_HOST=127.0.0.1:8889 TEST_DB_USER=root TEST_DB_PASSWORD=root ./test_backup_suite.sh
./test_backup_suite.sh roundtrip      # nur Tests, deren Name "roundtrip" enthält
```

Für die Übertragungstests startet die Suite einen privaten `sshd` auf `127.0.0.1` (ohne root-Rechte).
Fehlt eine Voraussetzung (Datenbank, `php`, `sshd`, `rsync`), werden die betroffenen Tests
übersprungen und am Ende einzeln aufgelistet.
