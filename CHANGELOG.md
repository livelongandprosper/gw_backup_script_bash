# Changelog

Alle relevanten Änderungen an diesem Projekt werden in dieser Datei dokumentiert.

Das Format basiert auf [Keep a Changelog](https://keepachangelog.com/de/1.0.0/)
und das Projekt folgt den Grundsätzen des [Semantic Versioning](https://semver.org/lang/de/).

---

## [3.1.2] - 2026-12-13

### Hinzugefügt
- **Menschenlesbare Größe der Backup-Dateien am Backup-Ende (`backup_full_db_files_zip.sh`):**
  - Am Ende des gesamten Backup-Vorgangs werden direkt zusammen mit der Gesamtdauer auch die menschenlesbare Gesamtgröße sowie alle erzeugten Backup-Dateien mit Typ und Einzelgröße (bei mehreren Projekten inklusive Projektname) angezeigt; defekte Dateien (`DEFEKT`) und nach Übertragung lokal gelöschte Dateien (`übertragen & lokal gelöscht`) werden entsprechend gekennzeichnet, defekte Dateien nicht zur gültigen Gesamtgröße gezählt.
  - Die Projekt-Logdatei (`log/<projekt>_*.log`) enthält am Ende jedes Projekts ebenfalls eine Zusammenfassung mit Projektdauer und menschenlesbaren Dateigrößen.
  - Die einzeilige `--quiet`-Zusammenfassung ergänzt hinter der Dauer die Gesamtgröße und Dateianzahl (`Backup-Größe ...`).
  - `status/<PROJEKT>.last.json` und `--json` enthalten zusätzlich `groesse_lesbar` je Datei sowie `gesamt_bytes` und `gesamt_groesse_lesbar` je Projekt.

### Tests
- `test_backup_suite.sh`: Neuer Test `t_abschluss_groesse_und_dauer` für Einzelprojekt, `--project=alle`, Logfile, `--quiet`, Status-JSON sowie den Umgang mit defekten Backup-Dateien.

---

## [3.1.1] - 2026-12-13

### Geändert
- **WordPress-Suche berücksichtigt zusätzlich `../../html/` (`backup_full_db_files_zip.sh` & `update_wp.sh`):**
  - `--scan-wp`, die interaktive WordPress-Erkennung sowie der Einrichtungsassistent in `update_wp.sh` (bei fehlenden `.env.<projekt>`-Dateien) durchsuchen standardmäßig neben `..` auch `../../html/`, sofern dieser Ordner existiert und sich kanonisch von `..` unterscheidet.
  - Suchordner lassen sich nun kommagetrennt angeben (z. B. `.., ../../html`); gefundene Verzeichnisse und `wp-config.php`-Treffer werden über kanonische Pfade dedupliziert, sodass keine doppelten Einträge entstehen.
  - `find_wp_config_in_path()` prüft zusätzlich `<basis>/html/wp-config.php` direkt vor `public_html/`; `suggest_project_name_from_wp()` in `update_wp.sh` fällt bei Ordnernamen wie `html`, `httpdocs` oder `www` auf den übergeordneten Ordnernamen zurück.

### Tests
- `test_backup_suite.sh`: Neuer Test `t_wp_scan_inkl_html` für die gemeinsame WordPress-Suche in `..` und `../../html/`, die Deduplizierung identischer/überlappender Pfade, den Fall ohne `../../html/`, `--scan-wp` Ende-zu-Ende, `find_wp_config_in_path()` mit `html/` sowie `update_wp.sh`.

---

## [3.1.0] - 2026-12-11

### Hinzugefügt
- **Geclusterte Größenanalyse (`--size` / Menüpunkt 7 `Projekt-Datengröße anzeigen`):**
  Statt nur `du -sh` anzuzeigen, analysiert `backup_full_db_files_zip.sh` den Website-Ordner in einem einzigen portablen Durchlauf (`find -printf` / `stat` / `ls -ln` + `awk`) und zeigt:
  - Gesamtgröße (Dateien und `du -sk`-Belegung), durch `SOURCE_FILES_DIR_IGNORE` ausgeschlossenen Anteil und effektiv zu sichernde Datenmenge.
  - **Bereichs-Cluster (Herkunft, Summe = 100 %):** Bei WordPress automatische Gruppierung nach *Backups & Archive im Webroot*, *Caches & Temporäres*, *Logs & Fehlerprotokolle*, *Medien & Uploads* (mit Unteraufschlüsselung nach Videos/Audio, Bilder, Dokumente), *Plugins* (inkl. Top 5), *Themes* (inkl. Top 3), *WordPress-Core* und *Sonstiges*; für sonstige Websites allgemeine Bereichs-Cluster.
  - **Dateityp-Cluster (Summe = 100 %):** Gruppierung nach *Archive & Backups*, *Videos & Audio*, *Bilder & Grafiken*, *Dokumente*, *Logs*, *Code, Fonts & Web* und *Sonstiges* (inkl. Top-Endungen, Dateianzahl und Durchschnittsgröße).
  - **Größte Ordner (geclustert, ohne Doppelzählung):** Kompakter Verzeichnisbaum ab 1 % Anteil (bis Tiefe 4 inkl. Anzeige direkter Dateien in Mischordnern) sowie die Top 15 Ordner nach *direkt* enthaltenem Datenvolumen.
  - **Top 15 größte Einzeldateien** inklusive Kennzeichnung bereits ausgeschlossener Dateien sowie konkrete Hinweise auf großes Sparpotenzial bei noch nicht ausgeschlossenen Backup-Archiven, Caches oder Logs im Webroot.
  - Aufschlüsselung der bisherigen Backups nach Datenbank-Backups, Datei-Archiven und `.defekt`-Dateien.
- **Neuer CLI-Parameter `--size` (Alias `--disk-usage`)** mit Unterstützung für `--project=<name>|alle` und `--json`.

### Geändert
- Im interaktiven Menüpunkt `7) Projekt-Datengröße anzeigen` lassen sich bei mehreren Projekten nun auch `alle` Projekte auswählen.
- Im Setup-Assistenten wird vor dem Abfragen der Ausschlussmuster auf Wunsch direkt die geclusterte Speicheranalyse statt eines einfachen `du -sh` angezeigt.

### Tests
- `test_retention_suite.sh`: Zwei neue Tests (23 und 24) für `--size` und `--size --json` (WordPress-Cluster, Ausschlüsse, Leerzeichen im Dateinamen, direkter Dateianteil im Baum, leerer Ordner und Nicht-WordPress-Projekt).

---

## [3.0.0] - 2026-12-07

### Entfernt
- **Der PHP-Dumper ist entfernt** (Entscheidung Gregor, 07.12.2026). Er sprang bisher ein, wenn auf dem Server weder
  `mysqldump` noch `mariadb-dump` zu finden war, im Cronjob sogar ohne Rückfrage. Seine Dumps hatten bekannte
  Schwächen (generierte Spalten, Geometrie- und Binärspalten, Views ohne Zeichensatz; Paket 3 der Prüfung), und er
  lief auf Gregors Servern nicht. Jetzt gilt: Ohne `mysqldump`/`mariadb-dump` scheitert die Datenbank-Sicherung mit
  Exit-Code 2 und der Meldung „Ohne mysqldump/mariadb-dump gibt es kein Datenbank-Backup“. Im interaktiven Betrieb
  lässt sich weiter ein eigener Pfad angeben. Paket 3 entfällt damit.
- Steht in einer Projektdatei noch `MYSQLDUMP_BIN='php-fallback'`, wird die Zeile ignoriert und `mysqldump` gesucht.
  `--check` weist mit einer Warnung darauf hin.
- Alte Dumps des PHP-Dumpers lassen sich weiter mit `--restore` einspielen.
- Die Verbindungsprüfung in `--check` nutzt PHP weiterhin, wenn kein `mysql`-Client da ist (nur lesend).

### Achtung beim Aktualisieren
- Server ohne `mysqldump`/`mariadb-dump`, die bisher still über den PHP-Dumper gesichert haben, bekommen ab dieser
  Version kein Datenbank-Backup mehr, sondern jeden Lauf einen Fehler (ROT). Vor dem Tag prüfen: In den Protokollen
  steht dann „Verwende integrierten PHP-Datenbank-Dumper“ oder „Weiche automatisch auf integrierten
  PHP-Datenbank-Dumper aus“.

### Tests
- Entfernt: Roundtrips mit PHP-Dumper (mysqli, PDO), nicht lesbare Routine, volle Platte, PHP-Teil des Events-Tests,
  Socket mit PHP-Dumper.
- Neu: Ohne mysqldump endet der Lauf mit 2, ohne Dump-Datei, Status „fehler“, auch wenn das Datei-Backup daneben
  gelingt; ein altes Backup wird dabei nicht gelöscht; mit alter Einstellung `php-fallback` erscheint der Hinweis.
  Alte Einstellung `php-fallback` mit vorhandenem mysqldump: Roundtrip über mysqldump, Hinweis in `--check`.
  (Geschärft nach dem Gegenlesen durch ChatGPT.)
- Nicht getestet: die echte Suche nach mysqldump auf einem Server ohne mysqldump (der Test ersetzt die Suche) und
  der interaktive Weg mit eigenem Pfad.

---

## [2.7.1] - 2026-12-07

Zwei Fehlschläge der Testsuite auf macOS (Gregors Lauf vom 07.12.2026).

### Behoben
- **`--restore` legt den entpackten Dump immer unter `TMPDIR` an** (`mktemp -d` mit fester Vorlage). Ohne Vorlage
  landete er auf macOS nicht im erwarteten Ordner; der neue Abbruch-Test fand ihn deshalb nicht.

### Tests
- „rsync scheitert, SFTP gelingt“: Das rsync-Ziel liegt jetzt unterhalb einer Datei. Ein bloß fehlender Ordner
  ließ rsync auf macOS nicht scheitern (openrsync legt fehlende Elternordner an), der Test prüfte dort also nichts.
- Auf macOS selbst habe ich beide Änderungen nicht laufen lassen können; bitte dort noch einmal
  `./test_backup_suite.sh`.

---

## [2.7.0] - 2026-12-07

Zweites Paket aus der Prüfung durch ein drittes Modell (Funde 7, 8, 9, 23): Selbst-Aktualisierung und Wiederherstellen.

### Behoben
- **Selbst-Aktualisierung startete die neue Version vor der Rückfrage** (Probelauf `--help`). Ein manipulierter
  Download wäre also auch bei „Nein“ gelaufen. Der Probelauf folgt jetzt erst nach der Zustimmung (oder `--yes`).
- **Nur noch https.** Versionsliste und Dateien werden nur über `https://` abgerufen, auch bei Weiterleitungen
  (curl `--proto`, wget `--https-only`); `file://` bleibt für Tests und eigene Spiegel erlaubt. Eine
  `http://`-Adresse (z. B. über `BACKUP_UPDATE_RAW_BASE`) wird abgelehnt.
- **Halber Austausch.** Scheiterte das Ersetzen einer Datei mittendrin, blieben `backup_full_db_files_zip.sh` und
  `update_wp.sh` auf verschiedenen Ständen. Jetzt werden die schon ersetzten Dateien sofort aus `.vorversion/`
  zurückgeholt.
- **Eigene Sperre der Aktualisierung** (`.self_update.lock`). Bisher konnte zwischen der Prüfung „läuft ein
  Backup?“ und dem Austausch ein Backup starten. Ein Backup, das während einer Aktualisierung startet, wartet bis zu
  120 Sekunden und wird danach mit Fehler übersprungen. Zwei Aktualisierungen gleichzeitig gehen nicht mehr.
  `--self-update-rollback` nimmt dieselbe Sperre.
- **Aufräumen bei Abbruch.** Die Aufräum-Routine (temporäre Dateien, Sperren) lief bisher nur beim Backup-Lauf.
  Jetzt gilt sie ab dem Start auch für Wiederherstellen und Aktualisieren, auch nach Strg+C: Der temporäre
  Update-Ordner und der entpackte Dump beim Wiederherstellen werden gelöscht.
- **`--restore` prüft das Entpacken.** Ein defektes Archiv (oder volle Platte) führte bisher trotzdem zum Import
  dessen, was entpackt war. Jetzt bricht es vor dem Import ab, ebenso bei einem Dump ohne `-- Dump completed` am
  Ende.
- **`--restore` importiert mit `utf8mb4`**, wie gesichert wird, statt mit dem Standard des Servers.
- **Abbruch während des Imports** wird jetzt deutlich gemeldet: Die Datenbank kann teilweise überschrieben sein.

### Nicht umgesetzt
- Keine Signaturprüfung der Downloads. Vertraut wird GitHub (https) und dem Tag. Eine Signatur bräuchte einen
  eigenen Schlüssel und eine Schlüsselverwaltung; das wäre eine eigene Entscheidung.

### Tests
- Neu: Probelauf erst nach Zustimmung (Markierungsdatei), http abgelehnt, zweite Aktualisierung und Backup während
  der Aktualisierung, verwaiste Sperre, halber Austausch (über die Testvariable `BACKUP_TEST_FAIL_MV`); Restore aus
  abgeschnittenem Archiv, Dump ohne Schluss, Abbruch per TERM an der Rückfrage (temporärer Ordner danach leer);
  Zeichensatz beim Import. Drei der neuen Tests schlagen mit 2.6.1 fehl.
- Nicht getestet: Abbruch per Strg+C mitten in der Aktualisierung; wget statt curl; macOS.

---

## [2.6.1] - 2026-12-07

Entscheidung zu Fund 1 (Events ohne das Recht EVENT): bleibt ein Hinweis, wird aber sichtbar.

### Geändert
- **Neues Feld `hinweise` in der Statusdatei** (`status/<PROJEKT>.last.json`). Fehlt dem Datenbankbenutzer das Recht
  EVENT, steht dort „Events der Datenbank '…' nicht gesichert (Recht EVENT fehlt)“. Status und Exit-Code bleiben
  unverändert: Viele Hoster vergeben das Recht nicht, als Warnung stünde jeder Lauf dort dauerhaft auf Gelb und
  echte Warnungen gingen unter. Gilt für mysqldump und den PHP-Dumper (neue Exit-Codes 4 = nur Events fehlen,
  5 = Events und andere Objekte fehlen; beide werden im Skript ausgewertet und kommen nicht nach außen).

### Behoben
- **Eigener Pfad zu mysqldump (interaktiver Ersatzweg) sicherte nie Events.** Er lief ohne `--events`. Jetzt wie
  der Hauptweg: erst mit Events, ohne das Recht EVENT ein zweites Mal ohne, mit Hinweis.

### Tests
- „Ohne Recht EVENT“ prüft jetzt zusätzlich für mysqldump und PHP-Dumper: Status `ok`, keine Warnung, Hinweis in
  der Statusdatei. Ein normaler Lauf hat ein leeres Feld `hinweise`.
- Nicht automatisch getestet: der interaktive Ersatzweg (braucht ein Terminal und eine Eingabe).

---

## [2.6.0] - 2026-12-06

Erstes Paket aus der Prüfung durch ein drittes Modell (Dezember 2026): Stellen, an denen ein Lauf Erfolg meldete,
obwohl nichts oder nur ein Teil gesichert war, und Stellen, an denen Backups verloren gehen konnten.

### Behoben
- **PHP-Dumper prüft jeden Schreibvorgang.** Bisher wurde kein einziger Schreibvorgang geprüft. War die Platte voll
  oder das Kontingent erreicht, lief der Dump weiter und endete mit Exit-Code 0. Jetzt bricht er beim ersten
  gescheiterten Schreiben mit Fehler ab; auch das abschließende Schreiben auf die Platte wird geprüft.
- **zip-Fehler sind kein Backup.** Exit-Code 12 („nichts zu tun“) galt als Erfolg. Bei anderen Fehlern (zum Beispiel
  18: Dateien nicht lesbar) blieb das halbe Archiv unter seinem normalen Namen liegen und zählte für Aufbewahrung
  und Übertragung als Backup. Jetzt ist beides ein Fehler, und ein halbes Archiv wird als `.defekt` markiert; lässt
  es sich nicht umbenennen, wird es entfernt. Eine Datei, die schon vor dem Lauf unter diesem Namen lag, wird nie
  angefasst.
- **Leere Dateien sind kein Backup.** Eine Backup-Datei mit 0 Bytes zählte als gültiger Satz und konnte den letzten
  brauchbaren Satz aus dem Mindestbestand verdrängen. Eine leere Datei wird jetzt behandelt, als gäbe es sie nicht:
  Was im selben Satz brauchbar ist, behält seinen Schutz; bleibt nichts Brauchbares, gilt der Satz als
  unvollständig. Ist die Größe einer Datei auf dem Zielserver nicht lesbar, gilt sie als unbekannt, nicht als leer.
- **Nichts zu sichern ist ein Fehler.** Ein Lauf, für dessen Umfang in der Projektdatei keine Quelle steht (Umfang
  `db` ohne Datenbank, `dateien` ohne Website-Ordner, `alles` ohne beides), endete mit Exit-Code 0 und Status „ok“.
  Jetzt Exit-Code 2 und Status „fehler“.
- **Fehlerhafte Projektdatei:** Eine nicht lesbare `.env`-Datei oder eine mit Syntaxfehler führt nicht mehr zu einem
  Lauf mit halber Konfiguration, sondern zu Exit-Code 2. Endet das Laden mit einem Fehler (gescheiterter Befehl in
  der Datei), läuft das Backup, der Lauf endet aber mit einer Warnung.
- **Zwei Übertragungsziele (rsync und SFTP):** Scheiterte rsync und gelang danach SFTP, galt die Übertragung als
  gelungen, und mit `DELETE_IF_TRANSMITTED` wurden die lokalen Backups gelöscht. Jetzt gilt die Übertragung nur als
  gelungen, wenn beide Ziele sie haben.
- **Keine Bereinigung auf dem Zielserver nach gescheiterter Übertragung.** Bisher lief sie trotzdem und löschte dort
  alte Sätze, ohne dass ein neuer dazugekommen war.
- **Statusdatei** wird erst vollständig in eine Nachbardatei geschrieben und dann umbenannt. Wer sie liest, sieht nie
  eine halbe. Lässt sie sich nicht schreiben, endet der Lauf mindestens mit einer Warnung.
- **Umstellung auf Staffel** (`convert_project_env_to_staffel`) prüft jeden Schritt. Scheitert einer, bleibt die
  Projektdatei, wie sie war; bisher konnte sie leer überschrieben werden. Die Sicherungskopie (`.bak`) wird erst
  nach der Prüfung angelegt, damit eine beschädigte Datei die letzte brauchbare Kopie nicht überschreibt.
- **Zugangsdaten nicht im Archiv:** Liegt der Skriptordner im Website-Ordner, werden jetzt auch die Projektdateien
  (`.env.<projekt>`) samt ihrer Kopien (`.bak`, `.tmp.*`), die Update-Konfigurationen (`.update.*`) und
  `.gotenberg` vom Datei-Archiv ausgeschlossen.
- Test mit festem Datum (26.11.2026) in `test_retention_suite.sh`, der ab dem 16.12.2026 fehlgeschlagen wäre.

### Geändert
- **`KEEP_MIN_SETS` zählt je Sicherungsart.** Bisher zählten Nur-Datenbank- und Nur-Datei-Sätze gemeinsam: Bei
  täglichen Datenbank- und selteneren Datei-Sicherungen blieb vom Mindestbestand für Dateien nur ein Archiv. Jetzt
  bleiben die jüngsten N Sätze mit Datenbank und die jüngsten N Sätze mit Datei-Archiv. Es wird dadurch eher mehr
  behalten als bisher, nie weniger.

### Hinzugefügt
- `test_backup_suite.sh`: sechs Tests (jetzt 54). `test_retention_suite.sh`: drei Tests (jetzt 22). Fünf der sechs
  neuen Backup-Tests schlagen mit Version 2.5.1 fehl.

### Bekannt und offen
- Aus dem Gegenlesen dieser Version: `zip` endet auch dann mit 0, wenn eine Datei während des Packens verschwindet
  (auf einer laufenden Website normal); das wird nicht als Fehler gewertet. Eine Datei unbekannter Größe auf dem
  Zielserver zählt wie bisher als vorhanden. Bricht ein Lauf vor dem Laden der Projektdatei ab, wird keine neue
  Statusdatei geschrieben; dort steht dann der vorige Lauf. Ein PHP-Dump, dem einzelne Routinen fehlen, endet
  weiter als Warnung und trägt die Schlusszeile.
- Der PDO-Zweig des PHP-Dumpers liest gepuffert und ohne gemeinsamen Schnappschuss über alle Tabellen.
- Fehlende Events ohne EVENT-Recht sind weiter ein Hinweis, keine Warnung (Entscheidung offen).
- Die übrigen Funde der Prüfung (Wiederherstellen und Aktualisieren, Dumper, Prüfungen, Kleinkram) folgen in
  eigenen Versionen.

---

## [2.5.1] - 2026-12-05

### Geändert
- **Prüfung auf PHP-Dateien im Upload-Ordner neu aufgebaut.** Bisher galt jede PHP-Datei unter `wp-content/uploads` als „verdächtig“, betrachtet wurden nur die ersten 30 Treffer bis zur fünften Ordnerebene, genannt wurden drei Beispiele („und N weitere“), und in die Dateien wurde nicht hineingesehen. Auf gesunden Seiten schlug das dauernd an, etwa durch den Vorlagen-Cache von WPML. Jetzt wird jede PHP-Datei eingestuft:
  - **Auffällig (ACHTUNG):** Der Inhalt führt Eingaben aus der Anfrage aus oder entschlüsselt Code zur Laufzeit und führt ihn aus. Das gilt für jede Datei, auch an einem „erwarteten“ Ort.
  - **Unbekannt (WARNUNG):** Keinem bekannten Plugin zugeordnet, ohne solche Anzeichen. Jede Datei wird einzeln genannt (bis 25, der Rest steht in der Liste).
  - **Erwartet (INFO):** Von einem bekannten Plugin erzeugt, erkannt an Pfad und Inhalt: Vorlagen-Cache von WPML, Firewall-Regeln von All-In-One Security. Wird nur als Zahl gemeldet.
  - Leere `index.php`-Platzhalter werden wie bisher nur gezählt.
- Die vollständige Liste steht nach jedem Lauf in `status/<projekt>.uploads-php.txt` (Stufe, Pfad relativ zum Upload-Ordner, Begründung). Die Begrenzung auf 30 Treffer und fünf Ebenen entfällt; ab 3000 PHP-Dateien wird gewarnt, dass nur die ersten 3000 geprüft wurden.
- Unbekannte PHP-Dateien ohne Anzeichen für Schadcode zählen im Fazit der Vorprüfung als Hinweis, nicht mehr als kritische Warnung. Auf den Exit-Code des Backups hat die Prüfung wie bisher keinen Einfluss.

### Hinzugefügt
- `test_backup_suite.sh`: Test für die Einstufung (jetzt 48 Tests), darunter Schadcode, der sich im Cache-Ordner hinter der Erwartet-Liste verstecken will.

### Bekannt
- Die Prüfung ist kein Malware-Scanner. Sie erkennt nur einfache, bekannte Muster; verschleierter Schadcode ohne diese Muster erscheint als „unbekannt“.
- Die Kennung des WPML-Caches (`class __TwigTemplate_…`) ist an nachgestellten Dateien getestet, nicht an einer echten WPML-Installation. Passt sie dort nicht, erscheinen die Dateien als „unbekannt“ statt „erwartet“.

---

## [2.5.0] - 2026-12-05

### Behoben
- **PHP-Datenbank-Dumper sicherte keine Trigger, Prozeduren, Funktionen und Events:** Auf Servern ohne `mysqldump`/`mariadb-dump` fehlten diese Objekte im Backup, ohne dass es gemeldet wurde. Der PHP-Dumper sichert sie jetzt mit, samt den Sitzungseinstellungen (`sql_mode`, Zeichensatz, Sortierung, bei Events die Zeitzone), unter denen sie angelegt wurden. Trigger stehen nach den Daten, damit sie beim Wiederherstellen nicht auslösen.
- **Events fehlten auch im Backup mit `mysqldump`/`mariadb-dump`:** Der Aufruf enthielt `--routines` und `--triggers`, aber nicht `--events`. Events werden jetzt mitgesichert. Fehlt dem Datenbankbenutzer das Recht `EVENT`, wird die Datenbank mit einem Hinweis ohne Events gesichert, statt abzubrechen.
- **Views, die auf anderen Views aufbauen (PHP-Dumper):** Die Wiederherstellung scheiterte, wenn die abhängige View im Alphabet vor ihrer Grundlage stand. Der Dump legt jetzt zuerst Platzhalter für alle Views an und ersetzt sie danach durch die echten Views.
- **Wiederherstellung von Dumps neuerer `mariadb-dump`-Versionen mit MySQL- oder älteren MariaDB-Clients:** Diese Dumps beginnen mit einer Sandbox-Zeile (`/*M!999999\- enable the sandbox mode */`), an der solche Clients mit „Unknown command '\-'“ abbrechen. `--restore` erkennt das und überspringt genau diese Zeile; als Ersatzschutz wird `--binary-mode` gesetzt, wenn der Client es kennt. Clients, die den Sandbox-Modus kennen, importieren jetzt immer mit `--sandbox`. Der Dump selbst bleibt unverändert.
- **DEFINER-Bereinigung:** Besitzer mit Leerzeichen im Namen (`` `mein benutzer`@`localhost` ``) wurden nicht ersetzt. Erkannt werden jetzt Backticks, einfache und doppelte Anführungszeichen und Namen ohne Anführungszeichen, auch gemischt und mit Leerraum um `=` und `@`. Unbekannte Schreibweisen bleiben unverändert und werden gezählt und gemeldet. Das frühere allgemeine Muster entfällt.
- **Gescheiterte Nachbearbeitung wurde als „erledigt.“ gemeldet:** Scheitert die DEFINER-Bereinigung (z. B. bei vollem Speicher), bleibt der Dump unverändert und vollständig, der Lauf endet aber als Warnung (Exit-Code `1`) mit klarer Meldung.

### Geändert
- Kann der PHP-Dumper eine Routine, eine View, einen Trigger oder ein Event nicht lesen (fehlende Rechte), endet der Lauf als Warnung (Exit-Code `1`). Tabellen und Daten sind gesichert, das fehlende Objekt wird im Protokoll benannt.

### Hinzugefügt
- `test_backup_suite.sh`: 5 weitere Tests (jetzt 47). Die Testdatenbank enthält zusätzlich zwei Trigger, eine Prozedur, eine Funktion, ein Event, eine View auf eine View und eine View mit fremdem Besitzer; alle Roundtrip-Tests vergleichen diese Objekte nach der Wiederherstellung mit dem Original.

### Bekannt
- Nicht geprüft mit einem echten MySQL-Client und nicht mit MySQL 8 als Server: Die Tests liefen mit MariaDB 10.11 (Server und Client). Der Client ohne Sandbox-Modus ist im Test nachgestellt.
- Namen von Besitzern, die selbst einen Backtick enthalten, erkennt die DEFINER-Bereinigung nicht.
- Hat ein Datenbankbenutzer nicht einmal das Recht, eine Routine zu sehen, taucht sie in keiner Liste auf und fehlt im Backup ohne Warnung. Das gilt für beide Dump-Verfahren.

---

## [2.4.1] - 2026-12-03

### Behoben
- **`wp-config.php` wurde gefunden, aber nicht ausgelesen (z. B. Strato):** Ist `php` auf der Shell die CGI-/FastCGI-Variante, kennt es `php -r` nicht und gibt stattdessen eine Fehlermeldung aus. Diese Ausgabe galt bisher als gültige Antwort – das Ergebnis war „Erfolg“ mit leeren Zugangsdaten, und der `sed`-Ersatzweg wurde übersprungen.
  - Neue Erkennung eines nutzbaren PHP-CLI (`find_php_cli()`, `php_binary_is_cli()`): geprüft wird, ob `php -r` wirklich funktioniert. Nach `php`/`php-cli` im Suchpfad werden übliche Sonderpfade der Hoster durchsucht (u. a. `/opt/RZphp*/bin/php-cli` bei Strato, Plesk, CloudLinux, cPanel, Homebrew, MAMP), bei mehreren Versionen die höchste. Mit `BACKUP_PHP_BIN=/pfad/zu/php` lässt sich das Binary vorgeben, `BACKUP_PHP_BIN=none` schaltet PHP ab.
  - Alle PHP-Aufrufe des Skripts laufen über `php_cli()` – damit funktionieren auf solchen Servern auch der PHP-Datenbank-Dumper und die PHP-gestützte Datenbankprüfung.
  - Die Antwort des PHP-Parsers wird nur noch akzeptiert, wenn sie mit einer Kennung (`WPCFG_OK`) beginnt. Findet PHP keinen `DB_NAME`, wird zusätzlich der `sed`-Weg versucht.
  - Konnten keine Zugangsdaten gelesen werden, nennen die Assistenten jetzt den Grund (Werte per `getenv`/`$_ENV` gesetzt, Datei bindet eine andere Konfiguration ein, zusammengesetzter Ausdruck).
- Gemischte Zeilenenden (CRLF/LF) in der `wp-config.php` waren und sind unproblematisch; dafür gibt es jetzt einen Test.

### Hinzugefügt
- `test_backup_suite.sh`: 5 weitere Tests (jetzt 42) für das Auslesen der `wp-config.php` und die PHP-CLI-Erkennung, darunter der Fall „`php` ist die CGI-Variante“.

### Bekannt
- `update_wp.sh` ruft `php` weiterhin direkt auf und ist auf Servern mit CGI-`php` im Suchpfad noch nicht angepasst.

---

## [2.4.0] - 2026-12-03

### Hinzugefügt
- **Selbst-Aktualisierung aus dem GitHub-Repository (`backup_full_db_files_zip.sh`):**
  - `--self-update [--yes]` (auch Hauptmenüpunkt `12`) aktualisiert `backup_full_db_files_zip.sh` und – sofern installiert – `update_wp.sh` auf die neueste **getaggte** Version (`vX.Y.Z`). Der Entwicklungsstand (`main`) wird nie installiert.
  - Es gibt keine automatische Aktualisierung und keine Abfrage im Cronjob. Nur bei manuellem Aufruf im Terminal erscheint ein kurzer Hinweis, wenn eine neuere Version verfügbar ist (abschaltbar mit `BACKUP_NO_UPDATE_CHECK=1`).
  - Vor dem Austausch wird jede Datei geprüft: Bash-Shebang, `bash -n`, Versionsnummer in der Datei (`SCRIPT_VERSION`) passt zum Tag, Probelauf `--help`. Schlägt eine Prüfung oder ein Download fehl, wird nichts verändert.
  - Die Änderungen seit der installierten Version werden aus der `CHANGELOG.md` angezeigt; danach folgt eine Rückfrage. Ohne Terminal und ohne `--yes` wird abgebrochen.
  - Die bisherige Version bleibt in `.vorversion/` erhalten; `--self-update-rollback` stellt sie wieder her. Der Austausch erfolgt atomar per `mv`. Projekt-Konfigurationen (`.env.*`, `.update.*`) werden nicht angefasst.
  - Kein Self-Update in einem Git-Arbeitsverzeichnis (dort `git pull` verwenden) und nicht, solange ein Backup läuft.
  - `--check-update` prüft nur (Exit-Code `0` = aktuell, `1` = neuere Version verfügbar, `2` = Abfrage fehlgeschlagen), `--version` zeigt die Versionsnummer.
  - Benötigt nur `curl` oder `wget`, kein `git` und keine Zugangsdaten auf dem Server. Quelle per `BACKUP_UPDATE_REPO` überschreibbar.
- `SCRIPT_VERSION` als maßgebliche Versionsangabe im Skript.
- `test_backup_suite.sh`: 6 weitere Tests für die Selbst-Aktualisierung (jetzt 37), mit einem lokalen Ordner als Test-Quelle.

### Behoben
- **Testsuite unter macOS (Bash 3.2):** `t_php_code_intakt` und `t_ssh_hostkey_modus` schlugen fehl, weil die Suite das Skript unter `set -u` einband und Bash 3.2 dabei an einem leeren Array abbrach. Die Suite setzt vor dem Einbinden `set +u`; `refresh_env_files()` ist zusätzlich gegen leere Arrays abgesichert. Das Skript selbst war nicht betroffen.

---

## [2.3.1] - 2026-12-03

Fehlerbereinigung nach einer vollständigen Code-Durchsicht von `backup_full_db_files_zip.sh`.
Alle Punkte sind durch neue Tests abgedeckt (`test_backup_suite.sh`, erweiterte `test_retention_suite.sh`).

### Behoben
- **PHP-Datenbank-Dumper schrieb unbrauchbare Dumps (kritisch):** Im mysqli-Zweig von `backup_db_via_php()` beendete ein einzelnes Hochkomma im PHP-Code den einfach gequoteten Bash-String. Bei PHP kam dadurch verstümmelter Code an, und jeder Wert im Dump wurde durch ein Textfragment ersetzt. `bash -n` und `verify_backup` bemerkten das nicht. Betroffen waren alle Läufe mit `MYSQLDUMP_BIN='php-fallback'` sowie Cronjob-Läufe auf Servern ohne `mysqldump`/`mariadb-dump`. **Mit dem PHP-Dumper erstellte Datenbank-Backups älterer Versionen sind nicht wiederherstellbar und sollten neu erstellt werden.** Hochkommas im eingebetteten PHP-Code werden jetzt als `\x27` geschrieben.
- **PHP-Dumper – Binärdaten und BIT-Spalten:** Werte, die kein gültiges UTF-8 sind (BLOB/VARBINARY), werden als Hex-Literal (`0x...`) geschrieben, BIT-Spalten als Zahl. Beides ging zuvor beim Wiedereinspielen kaputt (mysqli und PDO).
- **`.env.<projekt>.bak` wurde als Projekt gesichert:** Die bei der Staffel-Umstellung angelegte Sicherungskopie lief bei `--project=alle` als eigenes Projekt mit – inklusive zweitem Backup in denselben Ordner und Anwendung der alten Aufbewahrungsregeln. Sicherungskopien und temporäre Dateien (`.bak`, `.orig`, `.save`, `.old`, `.tmp.<pid>`, Editor-Reste) werden jetzt über `is_project_env_file()` ausgeschlossen.
- **Nur-DB-Sätze galten als „unvollständig“:** Sobald `SOURCE_FILES_DIR` gesetzt war, wurde jeder Satz ohne Datei-Archiv (Lauf mit `--scope=db`) als unvollständig eingestuft und nach 7 Tagen gelöscht – unabhängig von `KEEP_DAILY_DAYS`. Lief ein Projekt dauerhaft nur mit `db`, wurde umgekehrt nie etwas gelöscht. Siehe „Geändert“.
- **Löschung bei nicht lesbarem Datum:** Konnte `date` den Zeitstempel eines Satzes weder mit `-j` (BSD) noch mit `-d` (GNU) verarbeiten (z. B. SunOS), wurde das Alter ab 1970 gerechnet und alles bis auf `KEEP_MIN_SETS` gelöscht. Alter, ISO-Kalenderwoche und Monat werden jetzt rein in Bash berechnet (`days_from_civil()`, `parse_timestamp_date_info()`); Sätze mit nicht lesbarem Datum werden nie gelöscht (Grund `datum_unlesbar`).
- **Fehlalarm in `verify_backup` (SIGPIPE):** `echo "$dump_head" | grep -q` führte unter `set -o pipefail` zu „keine gültige mysqldump-Kopfzeile“, sobald in den ersten 40 Zeilen eine sehr lange INSERT-Zeile stand (z. B. erste Tabelle mit wenigen Spalten und großen Inhalten). Die Prüfungen verwenden jetzt Here-Strings.
- **`DEFINER`-Bereinigung veränderte Inhalte:** Das `sed` lief über den gesamten Dump und ersetzte auch Texte in den Daten, die zufällig `DEFINER=...@...` enthielten. Es werden nur noch Strukturzeilen (`CREATE ...`, `/*!50013 DEFINER=... */`) bearbeitet.
- **SFTP übertrug bei jedem Lauf den kompletten Backup-Ordner:** Vor dem Upload wird die Dateiliste des Zielservers abgefragt; übertragen werden nur fehlende oder unvollständig übertragene Dateien (Vergleich von Name und Größe). Ist die Liste nicht abrufbar, wird wie bisher alles übertragen.
- **Backups im Backup:** Liegt der Skriptordner innerhalb von `SOURCE_FILES_DIR`, wurden frühere Backups in jedes neue Datei-ZIP mit eingepackt. Die Backup-Ordner aller Projekte sowie `log/`, `status/`, `update-runs/` und `.ssh/` des Skripts werden in diesem Fall automatisch ausgeschlossen (`build_self_exclude_patterns()`).
- **Defekte Dateien zählten später als gültiger Satz:** Schlägt die Selbstprüfung fehl, erhält die Datei die Endung `.defekt`. Sie zählt nicht als Satz, wird nicht übertragen und nach 7 Tagen entfernt.
- **`BACKUP_LIVE_TIME` wurde nicht mehr ausgewertet:** Der in 2.3.0 dokumentierte Rückfall auf `tage` für Altprojekte ohne `RETENTION_MODE` war nicht umgesetzt; diese Projekte räumten nie auf. Umgesetzt in `resolve_retention_settings()`; unbekannte Modi gelten sicherheitshalber als `aus`.
- **Parallele Läufe / hängende Übertragungen:** Je Projekt gibt es eine Sperre (`.<basisname>.backup.lock`, mit PID; verwaiste Sperren werden übernommen, bei Abbruch per `trap` entfernt). Ein zweiter Lauf desselben Projekts endet mit Exit-Code `2`. SSH-Verbindungen (SFTP und rsync) verwenden `ServerAliveInterval=30` / `ServerAliveCountMax=4`.
- **`StrictHostKeyChecking=accept-new` auf altem OpenSSH (< 7.6):** Die Option wird nur noch verwendet, wenn der SSH-Client sie kennt. Andernfalls wird dasselbe Verhalten nachgebildet (unbekannter Host-Key einmalig per `ssh-keyscan` eintragen, danach `yes`).
- **`DB_HOST` mit Socket:** Angaben wie `localhost:/pfad/mysql.sock` wurden als Port übergeben. `parse_db_host()` unterscheidet jetzt Host, Port und Socket – für `mysqldump`, den PHP-Dumper, die Pre-Checks und `--restore`.
- **`--restore`:** Eine leere oder ungültige Eingabe bei der Auswahl führte zu Index −1 und damit zur letzten Datenbank bzw. zum letzten Backup. Ungültige Eingaben brechen jetzt ab. `host:port` und Sockets werden unterstützt; als Client wird `mysql` oder `mariadb` verwendet.
- **Aufbewahrungs-Vorschau:** Ohne Remote-Ziel (oder bei leerem Zielverzeichnis) wurden die lokalen Sätze ein zweites Mal als „remote“ angezeigt.
- **Remote-Aufbewahrung bei SFTP + rsync:** Sind beide Ziele konfiguriert, werden jetzt beide bereinigt (zuvor nur das SFTP-Ziel).
- **`DELETE_IF_TRANSMITTED`** löscht nur noch die Backup-Dateien des Projekts; fremde Dateien im Backup-Ordner bleiben erhalten.
- **Log-Bereinigung** richtet sich nach dem Zeitstempel im Dateinamen und trifft keine Logs von Projekten mit ähnlichem Namensanfang (`kunde` / `kunde_alt`) mehr; sie läuft jetzt auch bei `DELETE_IF_TRANSMITTED='true'`.
- **`upload_ssh_key_via_sftp()`:** Die vorhandene `authorized_keys` wird vor dem Überschreiben auf dem Zielserver als `authorized_keys.vor_backup_key` aufbewahrt.
- **`--quiet`** gibt jetzt tatsächlich eine einzeilige Zusammenfassung aus.
- Aufbewahrung arbeitet auch bei Dateinamen mit Leerzeichen korrekt (kein Wort-Splitting mehr); deutlich schneller bei vielen Sätzen.
- Versionsangabe im Skriptkopf korrigiert.

### Geändert
- **Definition „vollständiger Satz“:** Ein Satz ist vollständig, wenn er einem gültigen Sicherungsumfang entspricht – `alles` (alle Datenbanken + Dateien), `db` (alle Datenbanken) oder `dateien` (nur Datei-Archiv). Unvollständig ist ein Satz nur noch, wenn Dumps vorhanden sind, aber eine erwartete Datenbank fehlt.
- **Staffel getrennt nach Sicherungsart:** In der Wochen- und Monatsstaffel wird je Kalenderwoche bzw. -monat der jüngste Satz mit Datenbank(en) **und** der jüngste Satz mit Datei-Archiv behalten. Ein täglicher Nur-DB-Satz verdrängt damit nicht das einzige Datei-Archiv des Zeitraums. Zusätzlich bleibt der jeweils jüngste Satz jeder Sicherungsart unabhängig vom Alter erhalten.

### Hinzugefügt
- **`test_backup_suite.sh`:** 31 Tests mit echter Testdatenbank (Standard `root`/`root` auf `localhost`, per `TEST_DB_HOST`/`TEST_DB_USER`/`TEST_DB_PASSWORD` einstellbar) und privatem Test-`sshd`. Kern sind Roundtrip-Tests: sichern, Datenbank leeren, über `--restore` wieder einspielen, Prüfsummen vergleichen – für `mysqldump`/`mariadb-dump`, PHP mysqli, PHP PDO und den automatischen PHP-Fallback. Dazu Selbstprüfung, Projekt-Erkennung, Sperren, Datei-Sicherung, SFTP-/rsync-Übertragung, Remote-Aufbewahrung und ein Komplettlauf.
- **`test_retention_suite.sh`:** von 8 auf 19 Tests erweitert (Nur-DB-Sätze, getrennte Staffel, eingeschränktes `date`, ISO-Kalenderwochen, `BACKUP_LIVE_TIME`, `.bak`, `.defekt`, Vorschau ohne Remote-Ziel, Log-Bereinigung, Leerzeichen im Namen). Test 3 an die neue Definition von „unvollständig“ angepasst.
- Umgebungsvariable `PHP_DUMP_DRIVER` (`mysqli`/`pdo`) zum Erzwingen eines Treibers im PHP-Dumper (für Tests).

---

## [2.3.0] - 2026-11-26

### Hinzugefügt
- **Intelligente Aufbewahrungsrichtlinie (Großvater-Vater-Sohn / Staffel-Prinzip):**
  - Neuer Aufbewahrungsmodus `RETENTION_MODE='staffel'` in `.env.<projekt>` für abgestufte Vorhaltezeiten:
    - `KEEP_DAILY_DAYS=30`: Tägliche Backups der letzten N Tage vollständig aufbewahren.
    - `KEEP_WEEKLY_DAYS=90`: Danach bis N Tage genau das jüngste Backup je ISO-Kalenderwoche (`YYYY-Www`) behalten.
    - `KEEP_MONTHLY_DAYS=365`: Danach bis N Tage genau das jüngste Backup je Kalendermonat (`YYYY-MM`) behalten (`0` = unbegrenzt).
    - `KEEP_MIN_SETS=3`: Schutzgarantie für mindestens N jüngste erfolgreiche Sätze unabhängig vom Alter.
    - `RETENTION_REMOTE='yes'`: Anwendung der Regeln auf das Remote-Ziel (SFTP / Rsync via SFTP-Batch).
- **Atomare Satzbildung & Auswertung:**
  - Einheitlicher Laufzeitstempel `BACKUP_RUN_TIMESTAMP` für alle Datenbank-Dumps und Datei-Archive eines Projektlaufs.
  - Zeitstempel-Parser `parse_backup_filename` und Satzgruppierung `group_backup_sets` direkt aus Dateinamen (unabhängig von Dateisystem-`mtime`).
  - Bereinigung unvollständiger Sätze älter als 7 Tage, wenn neuere vollständige Sätze existieren.
- **Sicherheitsbarrieren:**
  - Striktes Löschverbot lokal und remote bei fehlerhaftem Backup (`exitcode == 2`) oder fehlgeschlagener Verifikation (`verify_backup`).
  - Schutz fremder Dateien (`.htaccess`, Skripte, andere Projekte) und Begrenzung auf das projekteigene Verzeichnis.
  - Robuste SFTP-Fehlertoleranz: Remote-Löschfehler erzeugen Warnungen (Exitcode maximal 1) und gefährden niemals das erfolgreiche Backup.
- **Vorschau-Modus (Dry-Run) & Hauptmenü:**
  - CLI-Option `--retention-dry-run [--project=<name>|alle]` zur übersichtlichen tabellarischen Vorschau aller behaltenen/gelöschten Sätze und des freigegebenen Speichers ohne Dateisystemänderungen.
  - Neuer Hauptmenüpunkt "Aufbewahrung prüfen / einstellen (Staffel/GVS)" mit interaktiver Vorschau und Konvertierungsfunktion bestehender Projekte nach `staffel` inkl. automatischer Sicherung als `.env.<projekt>.bak`.
- **Status-JSON Erweiterung:**
  - `status/<PROJEKT>.last.json` um den Schlüssel `retention` mit Modus, Behalte-/Löschzählern und Byte-Angaben für lokal und remote erweitert.
- **Abwärtskompatibilität:**
  - Bestehende Projekte ohne `RETENTION_MODE` fallen automatisch auf `tage` (wenn `BACKUP_LIVE_TIME > 0`) oder `aus` zurück; kein stilles Umstellen.
  - Setup-Assistent schlägt für neue Projekte standardmäßig `staffel` mit empfohlenen Werten vor.
- **Testsuite:**
  - Synthetische Testsuite `test_retention_suite.sh` mit 8 Testfällen (400-Tage-Staffelung, Mindestbestand, unvollständige Sätze, Dateischutz, Abwärtskompatibilität, Konvertierung, Sicherheitsbarriere, SFTP-Fehlertoleranz).
- **Entwicklungsstandards (`AGENTS.md`):**
  - Verbindliche Projektstandards zu Sprache, Changelog-/Doku-Pflicht, Multi-Projekt-Architektur, Bash-/Portabilitätsregeln, Sicherheits- & Ampel-Konventionen sowie Testanforderungen in `AGENTS.md` festgehalten.
- **Abweichende Ports & Passwort-Authentifizierung ohne `sshpass` (`backup_full_db_files_zip.sh`):**
  - `RSYNC_PORT` (Standard `22`, z. B. auch `23`) in `.env.<projekt>`, `.env.example`, Setup-Assistent, WordPress-Auto-Import, `rsync`-Upload (`ssh -p`) und Remote-Retention (`apply_retention_remote()`) ergänzt.
  - Passwort-Authentifizierung für SFTP (`SFTP_PASSWORD`) und `rsync` (`RSYNC_PASSWORD`) nativ über OpenSSH `SSH_ASKPASS` (`run_with_ssh_password()`, ohne `sshpass` und ohne Passwörter in CLI-Argumenten) für Upload, Remote-Retention sowie beide Setup-Assistenten umgesetzt.
- **Integrierter SSH-Key-Assistent (`backup_full_db_files_zip.sh`):**
  - Im Setup-Assistenten (`run_setup_assistant()`), im WordPress-Auto-Import (`scan_and_setup_wordpress_sites()`) sowie über Hauptmenüpunkt `10` (`SSH-Key generieren / anzeigen / per SFTP hinterlegen`) kann direkt ein passwortloser OpenSSH-Key (`ed25519`, Fallback `rsa-4096`) im geschützten Unterordner `.ssh/id_ed25519_backup` des Backup-Skript-Verzeichnisses (`chmod 700`/`600` + `.htaccess`-Sperre) erzeugt werden.
  - Nach der Erstellung (oder auf Wunsch bei vorhandenem Key) wird der öffentliche Schlüssel (`.pub`) direkt im Terminal samt fertigen Copy-Paste-Befehlen (Eintrag in `~/.ssh/authorized_keys` mit eingebettetem Public Key sowie `ssh-copy-id`) angezeigt.
  - Über die neue Funktion `upload_ssh_key_via_sftp()` kann der öffentliche Schlüssel direkt aus dem Setup oder Hauptmenüpunkt `10` per SFTP (mit interaktiver Passwortabfrage, ohne `sshpass`) als OpenSSH-Key in `.ssh/authorized_keys` hinterlegt werden – inklusive Duplikatsprüfung ohne Überschreiben bestehender Keys sowie anschließendem Login-Test.
  - `.htaccess`-Schutzregel im Skript-Wurzelverzeichnis um `*.key`, `*.pub` und `id_*` erweitert.
- **SFTP- & rsync-Verbindungstest (`backup_full_db_files_zip.sh`):**
  - Neue Testfunktionen `test_sftp_connection()`, `test_rsync_connection()` (`rsync --list-only`) und `test_remote_connections_for_env()` prüfen Login, SSH-Key/Passwort (`SSH_ASKPASS`), Port und Erreichbarkeit des konfigurierten Zielverzeichnisses nicht-destruktiv.
  - Direkt nach der Einrichtung von SFTP bzw. rsync in beiden Assistenten (`run_setup_assistant()`, `scan_and_setup_wordpress_sites()`) auf Wunsch ausführbar sowie über Hauptmenüpunkt `11) SFTP- & rsync-Verbindung testen` und `--test-remote [--project=<name>|alle]` jederzeit aufrufbar.
- **Datenbank-Dump-Erkennung, PHP-Fallback & interaktive Exit-127-Behebung (`backup_full_db_files_zip.sh`):**
  - `find_mysqldump_bin()` erkennt automatisch `mysqldump`, `mariadb-dump` sowie gängige Sonderpfade (inkl. `MYSQLDUMP_BIN` in `.env.<projekt>`).
  - Fehlt ein natives Dump-Werkzeug auf dem Server (Exit-Code `127`, z. B. auf Shared-Hosting-Containern), bietet das Skript interaktiv die Aktivierung und Speicherung des integrierten PHP-MySQL-Dumpers (`backup_db_via_php()` über `mysqli` / `PDO_MySQL`) bzw. die Angabe eines eigenen Binary-Pfads an und nutzt den PHP-Dumper im Cronjob-Modus automatisch als Fallback.
  - `run_pre_backup_checks()` prüft zusätzlich die Verfügbarkeit des Dump-Werkzeugs und nutzt bei fehlendem `mysql`-Client ebenfalls PHP für die DB-Erreichbarkeitsprüfung.
- **Klar strukturierte Schritt-Überschriften im Backup-Lauf (`backup_full_db_files_zip.sh`):**
  - `print_backup_step()` hebt die einzelnen Backup-Phasen (`Schritt 2: Datenbank-Sicherung`, `Schritt 3: Datei-Sicherung (ZIP)`, `Schritt 4: Externe Übertragung`, `Schritt 5: Lokale Bereinigung nach Übertragung`, `Schritt 6: Aufbewahrungsregeln (Retention)`) visuell mit Abständen und Trennern auf Konsole und im Log hervor.
- **Automatische Cache-Plugin-Leerung nach Updates (`update_wp.sh`):**
  - Neue Funktion `flush_wordpress_caches()` leert nach Updates (vor dem Post-Check) sowie im generierten `rollback.sh` neben dem WordPress-Objekt-Cache (`wp cache flush`) automatisch vorhandene Page-Caches via WP-CLI (`wp cli has-command`): WP Rocket (`wp rocket clean --confirm`) und WP Fastest Cache (`wp fastest-cache clear all and minified`, mit Fallback auf `clear all`).
- **Frische Update-Ermittlung vor & nach Updates (`update_wp.sh`):**
  - Neue Funktion `refresh_wordpress_update_transients()` löscht vor dem Dry-Run, vor der Update-Ausführung sowie nach dem Cache-Flush die zwischengespeicherten WordPress-Update-Transients (`update_core`, `update_plugins`, `update_themes`) und stößt `wp_version_check()`, `wp_update_plugins()` und `wp_update_themes()` frisch an (mit `--skip-plugins --skip-themes`-Fallback bei Plugin-Fehlern), damit keine veralteten 12-Stunden-Caches genutzt werden und das Backend unmittelbar den aktuellen Stand anzeigt.
- **Roadmap-Erweiterung für ApiFlash (`ROADMAP.md`):**
  - Neue Etappe 3b ergänzt: Ablösung des selbst gehosteten Gotenberg-9-Screenshot-Dienstes durch die Cloud-API [ApiFlash](https://apiflash.com/) (`https://api.apiflash.com/v1/urltoimage`) inkl. zentraler `.apiflash`-Konfiguration, sicherer `curl -K -`-Übergabe, `fresh=true`, `no_cookie_banners=true`, Quota-Auswertung und Abnahmekriterien.

### Entfernt
- **`.junie`-Verzeichnis aus dem Repository entfernt (`.gitignore`):**
  - Alle getrackten `.junie/plans/*`-Dateien per `git rm` aus dem Repository entfernt und `/.junie/` in `.gitignore` aufgenommen.
- **`sshpass`-Abhängigkeit entfernt (`backup_full_db_files_zip.sh`, `README.md`):**
  - Sämtliche `sshpass`-Abhängigkeiten und -Aufrufe aus Skript und Dokumentation entfernt; Passwort-Authentifizierung nutzt stattdessen natives OpenSSH `SSH_ASKPASS`.
- **Hetzner-spezifische Sonderbehandlung entfernt (`backup_full_db_files_zip.sh`, `.env.example`, `README.md`):**
  - RFC4716-Key-Export (`ssh-keygen -e -f`), den speziellen `install-ssh-key`-Copy-Paste-Befehl sowie Hetzner-/Storage-Box-spezifische Setup- und Doku-Hinweise entfernt, da Standard-OpenSSH-Keys (z. B. über Port `23`) direkt funktionieren.
- **Veraltetes Hilfsskript `backup_sync_proxy_[projectname].sh`:**
  - Entfernung des nicht mehr benötigten Proxy-Sync-Skripts, da Remote-Übertragung und Bereinigung direkt und nativ über SFTP/Rsync im Hauptskript abgebildet werden.
- **Abwärtskompatibilitäten restlos entfernt (`backup_full_db_files_zip.sh`, `update_wp.sh`, `.env.example`, `test_retention_suite.sh`, `README.md`):**
  - Unterstützung für einzelne Legacy-`.env`-Dateien ohne Projektnamen (`"default"`-Projekt) aus beiden Skripten entfernt; es werden ausschließlich `.env.<projektname>`-Dateien verarbeitet.
  - Altes Datenbank-Format (`DB_*`/`DB2_*`) entfernt; Datenbanken werden ausschließlich über `DB_COUNT` und `DB_<n>_*` konfiguriert.
  - Veraltete Variable `BACKUP_LIVE_TIME` samt Fallback-Logik auf `RETENTION_MODE` / `KEEP_DAILY_DAYS` aus Skripten, `.env.example` und Retention-Tests entfernt (fehlt `RETENTION_MODE`, gilt sicher `'aus'`).
  - Hinweise auf veraltete Update-Optionen (`SCREENSHOT_METHOD`, `SCREENSHOT_PAGES_COUNT`) aus `update_wp.sh` entfernt.

### Behoben
- Korrigierte Argumentverschiebung beim WordPress-Scan, die Backup-Konfigurationswerte und Datenbankzugänge in falsche Variablen schrieb; ungültige oder verschobene Werte werden nun erkannt.
- Backup- und Update-Konfigurationen escapen Shell-Sonderzeichen sicher; Projektwerte werden vor dem Laden zurückgesetzt und bestehende Scan-Konfigurationen nur nach Rückfrage überschrieben.
- Fehlerbehandlung für Projektauswahl, JSON-Ausgabe, Retention-Eingaben, Plugin-Ausschlüsse, Update-Rückgabecodes und fehlende Backup-Konfiguration verbessert.
- **HTML-Sicherung & normalisierter Vorher-/Nachher-Vergleich in `update_wp.sh`:**
  - Speichert bei jedem Lauf die ausgelieferten HTML-Antworten aller `CHECK_PATHS` unter `update-runs/<projekt>/<datum>/html/vorher_<slug>.html` und `nachher_<slug>.html` (inkl. `.htaccess`-Schutz).
  - `compare_html_files()` filtert Kommentare, `<script>`-, `<style>`- sowie `<noscript>`-Blöcke heraus und vergleicht normalisierten sichtbaren Text, `<title>` und `<h1>`: ROT bei > 50 % Textverlust oder fehlendem `<title>`/`<h1>`, GELB bei inhaltlichen Abweichungen (inkl. Unified-Diff `html/diff_<slug>.diff`), GRÜN bei unverändertem Inhalt.
  - Ergebnisse werden zusätzlich im JSON-Output unter `html_vergleiche` erfasst.
- **Setup-Assistent in `update_wp.sh` korrigiert & erweitert:**
  - Automatischen Vorschlag für `SKIP_PLUGINS` entfernt (`--skip-plugins` + `grep -E '(none|custom|disabled)'` schlug fälschlich alle aktuellen WordPress.org-Plugins zum Ausschluss vor); `SKIP_PLUGINS` bleibt bei der Einrichtung nun standardmäßig leer.
  - Automatische Ermittlung von `MUST_CONTAIN` aus dem tatsächlichen HTML der Startseite (`detect_must_contain_from_url()` / `detect_must_contain_from_html()`), sodass nur real im Quelltext enthaltene Texte vorgeschlagen werden.
  - Automatische Ermittlung von `CHECK_PATHS` und `SCREENSHOT_PATHS` aus der Sitemap (`detect_check_paths_from_sitemap()` über `robots.txt`, `/wp-sitemap.xml`, `/sitemap_index.xml`, `/sitemap.xml` inkl. Sitemap-Index, POSIX-kompatibles `sed` ohne `-E`), mit Fallback auf `/` (nur Startseite).
  - `MUST_CONTAIN`- und Fatal-Error-Prüfung im HTML-Body (`update_wp.sh`) von Pipes auf Bash-Substring-Vergleich bzw. Here-String umgestellt, damit `set -o pipefail` bei großen HTML-Seiten keinen SIGPIPE-Fehlalarm (`MUST_CONTAIN` nicht gefunden) auslöst; zudem Ausgabeabstände zwischen Projekten im Setup und Update-Lauf geglättet.
  - Standard-Wartezeit für Gotenberg-Screenshots (`SCREENSHOT_WAIT` / `waitDelay`) von `2s` auf `5s` erhöht, damit Webfonts, Lazy-Loading-Bilder und Animationen vor der Aufnahme vollständig geladen sind.
- **Erweiterte Suchtiefe für WordPress-Installationen (`backup_full_db_files_zip.sh` & `update_wp.sh`):**
  - `find_wp_config_in_path()` durchsucht nach den Standard-Unterordnern nun zusätzlich per `find -maxdepth 3` beliebige Unterordner bis zur zweiten Ebene (`<basis>/<ebene1>/<ebene2>/wp-config.php`), bevor auf den übergeordneten Ordner zurückgefallen wird.
  - Der Setup-Assistent in `backup_full_db_files_zip.sh` nutzt dafür nun ebenfalls `find_wp_config_in_path()`; in `update_wp.sh` durchsucht `run_setup_wizard()` bei fehlenden `.env.<projekt>`-Dateien optional ganze Verzeichnisbäume (`-maxdepth 4`) und löst verschachtelte `WP_PATH`-Angaben automatisch auf.
- **Externe Übertragung im WordPress-Auto-Import (`backup_full_db_files_zip.sh`):**
  - `scan_and_setup_wordpress_sites()` (`--scan-wp` / automatische Ersteinrichtung) fragt nun pro Installation optional ab, ob Backups extern per SFTP und/oder rsync übertragen und nach erfolgreicher Übertragung lokal gelöscht werden sollen (`DELETE_IF_TRANSMITTED`). Bei mehreren Installationen werden eingegebene Remote-Daten automatisch als Standardvorschlag für nachfolgende Projekte übernommen.
- **SFTP-Passwort-Authentifizierung im Batch-Modus (`backup_full_db_files_zip.sh`):**
  - Bei allen SFTP-Batch-Aufrufen (`-b`) mit `SFTP_PASSWORD` (Upload, Verbindungstest und Remote-Retention) wird nun explizit `-o BatchMode=no` übergeben, da `sftp -b` intern `-obatchmode yes` setzt und OpenSSH `8.4+` sonst `SSH_ASKPASS` blockiert (`Permission denied (publickey,password)`).
- **WordPress-Ordnersuche, `wp-config.php`-Parsing & DB-Präfix-Prüfung (`backup_full_db_files_zip.sh`, `update_wp.sh`):**
  - `find_wp_config_in_path()` und die Auto-Scans folgen nun Symlinks (`find -L`), durchsuchen bis zur 3. Unterebene (`-maxdepth 4`), prüfen zusätzlich `httpdocs/` und `www/`, schließen `wp-content/` sowie `backup*/` aus und bevorzugen den kürzesten Pfad; `run_pre_backup_checks()` nutzt nun ebenfalls `find_wp_config_in_path()`.
  - `parse_wp_config_file()` und `extract_wp_constant_sed()` prüfen Leserechte (`-r`), entfernen CRLF (`\r`), unterstützen Leerzeichen vor `define (...)`, Single-/Double-Quotes mit Sonderzeichen sowie einfache String-Variablen, ignorieren Funktionsaufrufe wie `getenv()` statt Funktionsnamen einzulesen (mit optionaler Env-Auflösung), nutzen sicheres `rawurlencode`-Encoding statt roher Tabs und verwenden ausschließlich POSIX-kompatibles `sed` ohne `-E`.
  - `$table_prefix` wird nun auch im `sed`-Fallback von `backup_full_db_files_zip.sh` ausgelesen; bei Multi-DB-Projekten wird die WordPress-Tabellenprüfung in `verify_backup()` nur noch auf die zugehörige WordPress-Datenbank angewendet.
- **Strato- / SunOS-Kompatibilität ohne `/dev/fd` und GNU-`find`-Erweiterungen (`backup_full_db_files_zip.sh`, `update_wp.sh`):**
  - Alle Process-Substitution-Schleifen (`< <(...)`, die auf Strato/SunOS zu `/dev/fd/63: No such file or directory` führten) wurden in beiden Skripten durch Here-Strings (`<<<`) ersetzt.
  - Die neue reine Bash-Suchfunktion `scan_wp_configs_portable()` ersetzt `find -L ... -maxdepth ... -print0` bei der WordPress-Ordnersuche und im Auto-Scan, sodass `wp-config.php` auch auf Systemen ohne GNU/BSD-`find`-Optionen (z. B. Strato/SunOS) zuverlässig gefunden wird; zudem besitzen die Upload- und Hidden-PHP-Prüfungen in `run_pre_backup_checks()` nun Fallbacks für `find` ohne `-maxdepth`.
- **Erweiterte Standard-Ausschlüsse für WordPress-Backup-Plugins (`backup_full_db_files_zip.sh`):**
  - Standard-Ausschlussmuster in `get_default_wp_ignore_patterns()` zentralisiert und für BackWPup (`*/wp-content/uploads/backwpup*/*`, `*/wp-content/backwpup*/*` für v3/v4/v5) sowie weitere gängige Backup-Plugins (Duplicator Lite/Pro, WPvivid, WP STAGING, All-in-One WP Migration Storage, Backuply, Solid Backups/BackupBuddy `pb_backupbuddy`, BoldGrid Total Upkeep, WP Time Capsule, Backup Guard, BackUpWordPress) erweitert.

---

## [2.2.0] - 2026-11-25

### Hinzugefügt
- **Healthchecks.io Alarmierung im Backup-Skript (`backup_full_db_files_zip.sh` v2.2.0):**
  - Parameter `HEALTHCHECK_URL` in `.env.<projekt>` zur zentralen Überwachung von Backup-Läufen.
  - Automatischer Start-Ping (`<url>/start`) bei Laufbeginn und Status-Ping (`<url>/<exitcode>`, z. B. `/0`, `/1`, `/2`) am Ende.
  - Timeout auf 10s begrenzt; Verbindungs- oder Netzwerkfehler beeinträchtigen das Backup nicht.
  - Setup-Assistent fragt die URL optional ab und sendet direkt einen Test-Ping.
- **Gotenberg 9 Screenshot-Dienst in `update_wp.sh` (v1.1.0):**
  - Umstellung auf den zentralen Gotenberg 9 Dienst (`https://gotenberg.gregor-wendland.com`) mit Basic-Auth über sichere stdin-Konfiguration (`curl -K -` / kein Passwort in CLI-Prozessliste).
  - Zentrale Konfigurationsdatei `.gotenberg` (chmod 600, Webroot-Schutz `.htaccess`).
  - Unterstützung für Multi-Viewports (`SCREENSHOT_WIDTHS="1440 390"`), Wartezeiten (`SCREENSHOT_WAIT="2s"`), Cookie-Consent (`SCREENSHOT_COOKIES`) und benutzerdefinierte Ignore-Bereiche (`SCREENSHOT_IGNORE_RECTS`).
  - Geschärfte Schwellenwerte: $< 1.0\,\%$ GRÜN, $1.0 - 5.0\,\%$ GELB, $> 5.0\,\%$ ROT.
  - Fehlertoleranz: Ist Gotenberg offline oder liefert ein ungültiges Bild, bricht das Update nicht ab, sondern stuft die Optik-Prüfung kontrolliert auf GELB ("Screenshot-Dienst nicht erreichbar") ein.
  - Neuer CLI-Parameter `--test-screenshot[=<URL>]` zum schnellen Testen der Gotenberg-Verbindung.
  - Menüpunkt 5 zum Verbindungstest im interaktiven Hauptmenü.
- **Erweiterter Webroot-Schutz:**
  - `.htaccess` sperrt jetzt standardmäßig `.env*`, `.update*`, `.gotenberg*`, `.git*`, `*.log`, `*.sh`, `*.json` und `*.lock`.

### Entfernt
- **Alte Screenshot-Methoden (mshots & lokale Headless-Browser):**
  - Vollständige Entfernung von Automattic `mshots` (da mshots veraltete Cache-Bilder liefern konnte, was zu falschem GRÜN führte, und Kunden-URLs an externe Drittanbieter übermittelte).
  - Vollständige Entfernung lokaler Headless-Browser-Aufrufe (da Chromium/shot-scraper auf Shared-Hosting-Servern nicht verlässlich verfügbar sind).
  - Veraltete Konfigurationsoptionen (`SCREENSHOT_METHOD`, `SCREENSHOT_PAGES_COUNT`) werden beim Einlesen bestehender `.update.<projekt>`-Dateien ignoriert und mit einem einmaligen Hinweis im Log dokumentiert.

---

## [2.1.0] - 2026-11-25

### Hinzugefügt
- **Neues WordPress-Update-Skript (`update_wp.sh`):**
  - Automatisierte und sichere Aktualisierung von WordPress Core, Datenbank-Schema, Plugins, Themes und Sprachdateien.
  - **Selbstinstallation & WP-CLI:** Automatische Erkennung oder Download von WP-CLI nach `./bin/wp-cli.phar` mit SHA-512 Hash-Prüfung und `--update-wpcli`.
  - **Vorprüfungen (Pre-Check):** Verifikation von `wp core is-installed`, Abwesenheit von `.maintenance`, HTTP-Status 200 und Vorhandensein von `MUST_CONTAIN` auf der Startseite. Bricht bei Vorschäden sofort sicher ab (ROT).
  - **Backup-Sicherheitsnetz:** Automatischer Aufruf von `backup_full_db_files_zip.sh` vor jedem Update. Fortsetzung nur bei erfolgreichem, verifiziertem Backup.
  - **Visuelle Regressionsprüfung (Screenshot-Vergleich):**
    - Vorher- und Nachher-Screenshots der Startseite, der konfigurierten `CHECK_PATHS` und zufälliger Seiten aus XML-Sitemaps (`/wp-sitemap.xml`, `/sitemap_index.xml`).
    - Automatischer Bildvergleich mit ImageMagick (`compare`), PHP-GD oder Dateigrößen-Heuristik inkl. Generierung von visuellen Differenzbildern in `update-runs/<projekt>/<datum>/screenshots/`.
    - Ampel-Kriterien: $< 5\,\%$ = GRÜN, $5 - 20\,\%$ = GELB, $> 20\,\%$ / Fehler = ROT.
    - Vollständig konfigurierbar und überspringbar (`ENABLE_SCREENSHOTS="no"` oder `--no-screenshots`).
    - Tool-Erkennung beim Setup mit Hinweisen zur Installation von ImageMagick / `php-gd`.
  - **Umfassender Post-Check:** Prüfung von `wp core verify-checksums`, Versions-Diffs, Log-Analyse auf Fatal Errors, HTTP-Status 200 und Antwortzeitvergleich.
  - **Ampel-System & Exit-Codes:** 0 = GRÜN (Erfolg), 1 = GELB (Warnungen/Verlangsamung), 2 = ROT (Fehler/Abbruch).
  - **Automatisches Rollback-Skript:** Generierung von `update-runs/<projekt>/<datum>/rollback.sh` mit gezielten Downgrade-Befehlen und Restore-Anleitung.
  - **Interaktives Menü & CLI-Parameter:** `--project=`, `--dry-run`, `--no-backup`, `--no-screenshots`, `--only=`, `--setup`, `--update-wpcli`, `--json`, `--help`.
- **Selbstprüfung für Backups (`verify_backup` in `backup_full_db_files_zip.sh`):**
  - Jede erzeugte ZIP-Datei wird vor der Übertragung oder Löschung mit `unzip -tq` getestet.
  - Datenbank-Dumps werden auf mysqldump-Header, `-- Dump completed`-Abschluss und (bei WordPress) auf die Tabellen `<prefix>options` und `<prefix>posts` validiert.
  - Automatischer Größenvergleich mit vorherigen Backups desselben Projekts (> 30 % Abweichung erzeugt eine Warnung).
- **Maschinenlesbarer Status & JSON-Export:**
  - Speicherung von `status/<PROJEKT_BASIS_DATEINAME>.last.json` nach jedem Backup-Lauf.
  - Neuer Parameter `--json` zur reinen JSON-Ausgabe auf `stdout` (Logs und Banner auf `stderr`).
- **Ehrliche Exit-Codes im Backup-Skript:**
  - `0` = Alles in Ordnung.
  - `1` = Warnungen (z.B. Remote-Transfer fehlgeschlagen, Backups lokal intakt; Größenabweichung > 30 %).
  - `2` = Fehler (Dump oder Datei-ZIP fehlt/defekt; mysqldump/zip fehlgeschlagen).
  - Bei `--project=alle` gilt der schlechteste Status aller Projekte.
- **Autarke Skripte (100% self-contained):**
  - Beide Skripte (`backup_full_db_files_zip.sh` und `update_wp.sh`) sind vollständig eigenständig und unabhängig voneinander ohne externe Bibliotheksdatei (`lib_common.sh`) lauffähig.
  - Das Update-Skript interagiert direkt mit dem Backup-Skript (erstellt vor Updates ein Backup und führt das Update nur bei erfolgreichem Backup aus).
- **Verfeinerte Malware-Erkennung im Upload-Ordner:**
  - Standardmäßige, harmlose WordPress-Platzhalter (`index.php` mit "Silence is golden" bzw. ohne ausführbaren Schadcode und <= 350 Bytes) im Upload-Verzeichnis lösen keinen Fehlalarm mehr aus.
- **Neuer Parameter `--quiet` / `-q`:**
  - Unterdrückt normale Informationsausgaben und gibt nur Fehler und die Zusammenfassung aus.

---

## [2.0.0] - 2026-11-18

### Hinzugefügt
- **Pre-Backup & System-/Sicherheitsprüfungen (`--check` / Menüpunkt 5):**
  - Automatischer Vorab-Check vor jedem Backup sowie manuell über das Hauptmenü oder CLI-Parameter `--check` / `--pre-check`.
  - Vollständige und transparente Pfadangaben: Bei allen Diagnosen, Warnungen, erkannten Log-Dateien, Webshells und Konfigurationsdateien wird stets der vollständige absolute Pfad angegeben.
  - Farbcodierte visuelle Auswertung (`[✓ OK]` grün, `[⚠ WARNUNG]` gelb, `[✖ ACHTUNG]` rot, `[ℹ INFO]` cyan) mit Zusammenfassungsfazit im Terminal und sauberer Klartext-Dokumentation im Logfile.
  - **WordPress-Diagnose:** Erkennung und Warnung bei aktivem `WP_DEBUG` und gefährlichem `WP_DEBUG_DISPLAY` (Frontend-Fehlerausgabe an Besucher).
  - **Log-Überwachung:** Aufspüren von `wp-content/debug.log` mit Größenwarnung (> 10 MB) sowie Standard-PHP-`error_log`-Dateien.
  - **Wartungsmodus:** Erkennung aktiver `.maintenance`-Dateien vor Updates.
  - **Rudimentäre Sicherheits- & Malware-Heuristik:**
    - Auffinden von verdächtigen PHP-Skripten im Upload-Verzeichnis (`wp-content/uploads/`) zur frühzeitigen Erkennung von Webshells/Backdoors.
    - Prüfung von `wp-config.php` und `index.php` auf verschleierte Code-Muster (`eval(base64_decode...)`).
    - Erkennung versteckter PHP-Dateien (`.*.php`) im Webroot.
  - **Datenbank-Live-Check:** Verbindungstest vor Dump-Beginn mit Ermittlung der Tabellenanzahl.
- **Automatische WordPress-Erkennung & Auto-Import (`--scan-wp` / Menüpunkt 4):**
  - Selbstständiger Suchlauf nach WordPress-Installationen in relativen (z. B. `..`) oder absoluten Verzeichnissen.
  - Sicheres und portables Auslesen von Datenbank-Zugangsdaten (`DB_NAME`, `DB_USER`, `DB_PASSWORD`, `DB_HOST`) aus `wp-config.php` via PHP-Token-Parser (inkl. Regex-Fallback).
  - Intelligente Erkennung und Vorschläge für Projektnamen anhand von `WP_HOME`, `WP_SITEURL`, Blog-Optionen oder Verzeichnisnamen.
  - Vorkonfigurierte WordPress-Ausschlussregeln (Cache-Ordner, Upload-Caches, Updraft-/Ai1wm-Backups, `.git`).
  - Integration in das Hauptmenü, automatische Nachfrage beim ersten Start ohne `.env`-Dateien sowie als CLI-Parameter `--scan-wp[=<ordner>]`.
- **Webroot- und Zugriffsschutz (.htaccess):**
  - Automatische Generierung moderner Apache 2.4 (`Require all denied`) und Apache 2.2 (`Deny from all`) Schutzregeln für alle Backup- und Log-Verzeichnisse.
  - Gezielter Zugriffsschutz für sensible Dateien (`.env.*`, `*.log`, `*.sh`, `.git*`) im Basisordner des Skripts, um sicheren Betrieb innerhalb des Webroots zu ermöglichen.
  - Dokumentation empfohlener Nginx-Schutzregeln im `README.md`.
- **Festplattenspeicher-Prüfung:**
  - Automatische Vorabprüfung des verfügbaren Speicherplatzes vor Backup-Läufen mit Warnmeldung bei drohender Speicherknappheit (< 500 MB).

### Geändert
- **Berechtigungen & Umask gehärtet:**
  - Standard-Umask `077` und restriktive Zugriffsrechte (`chmod 700` für Verzeichnisse, `chmod 600` für Konfigurationsdateien, temporäre SFTP-Batchdateien und Logs) sichergestellt.
  - Bereinigung der Konfigurationsdateien: Redundante Abwärtskompatibilitäts-Variablen (`DB_HOST`, `DB_NAME`, `DB_USER`, `DB_PASSWORD`) werden in neu erstellten `.env`-Dateien nicht mehr geschrieben; es wird ausschließlich die klare Multi-Datenbank-Struktur (`DB_COUNT`, `DB_1_*`, etc.) genutzt.
- **Zuverlässigkeit bei Datenbank-Dumps & Archivierung:**
  - Explizite Exit-Code- und Nicht-Leer-Prüfung bei `mysqldump` und `zip`; fehlerhafte oder unvollständige Dump-Dateien brechen den Vorgang sofort sauber ab und werden bereinigt.
  - Standardmäßiger Export mit `--routines`, `--triggers`, `--quick`, `--max_allowed_packet=512M` und `--default-character-set=utf8mb4` für maximale Datenintegrität und zuverlässigen Export großer Tabellen/BLOBs.
  - Automatische Unterstützung moderner MySQL- und Cloud-DB-Optionen (`--column-statistics=0` und `--set-gtid-purged=OFF`, sofern unterstützt) und saubere Port-Trennung (`-P`).
  - Plattformunabhängige und verlässliche `DEFINER`-Bereinigung (`DEFINER=CURRENT_USER`) zur Erleichterung von Server-Restores.
  - Symbolische Links werden beim Zippen von Website-Dateien (`zip -y`) als Symlinks erhalten, um doppeltes Einpacken und Endlosschleifen zu verhindern.
- **Erweiterte Standard-Ausschlussregeln:**
  - Vorkonfigurierte Ausschlussmuster umfassen nun neben Caches auch Wordfence-Logs (`wflogs`), `debug.log`, `error_log`, diverse Backup-Plugin-Verzeichnisse (Updraft, Ai1wm, BackupBuddy, Snapshots, WP Clone), `.DS_Store`, `Thumbs.db` und `node_modules`.
- **Dateihandling & Bereinigung:**
  - Ersetzung des fehleranfälligen `ls`-Parsings bei SFTP-Übertragungen durch direktes Shell-Globbing.
  - Vollständige Portabilität bei `sed`-Operationen (POSIX-konform ohne proprietäre `-E`-Flags) zur fehlerfreien Ausführung auf allen GNU- und BSD/macOS-Systemen.
  - Absicherung aller Löschvorgänge (`delete_if_transmitted`, `backup_live_time`) über `find -maxdepth 1` mit Pfadvalidierung und Beibehaltung von `.htaccess`-Schutzdateien.
  - Garantierter Schreib- und Löschschutz für das Website-Quellverzeichnis (`SOURCE_FILES_DIR` wird ausschließlich lesend verarbeitet).
- **Versions- & Urheberrechtsangaben:**
  - Kopfkommentare in `backup_full_db_files_zip.sh` und `backup_sync_proxy_[projectname].sh` auf Version `2.0.0` und Copyright `2017-2026` aktualisiert.

---

## [1.5.0]

### Geändert
- **Array-Format für Ausschlussmuster:**
  - Umstellung der Variable `SOURCE_FILES_DIR_IGNORE` auf native Bash-Arrays zur präzisen und fehlerfreien Übergabe von Ausschlussmustern an `zip -x`.

---

## [1.4.0]

### Hinzugefügt
- **Interaktives Hauptmenü:**
  - Menügesteuerte Benutzerführung beim Start ohne CLI-Parameter im interaktiven Terminal.
  - Direkte Auswahlmöglichkeiten für Einzel-Backups, Multi-Projekt-Sicherungen, Neuanlage, Restore, Datengrößenanzeige und Übersicht.

---

## [1.3.0]

### Hinzugefügt
- **Datenbank-Wiederherstellung (`--restore`):**
  - Interaktiver Assistent zur Wiederherstellung von MySQL-Datenbanken aus unkomprimierten oder gezippten SQL-Backups inklusive automatischer Entpackung und Sicherheitsabfrage.
- **Größenermittlung:**
  - Optionale Anzeige des belegten Speicherplatzes des Quellordners (`du -sh`) im Einrichtungsassistenten.

---

## [1.2.0]

### Hinzugefügt
- **Multi-Projekt-Unterstützung:**
  - Verwaltung mehrerer unabhängiger Websites/Projekte über dedizierte `.env.<projektname>`-Dateien im selben Skriptordner.
  - Abwärtskompatibilität für bestehende `.env`-Dateien als Projekt `default`.
- **Interaktiver Setup-Assistent:**
  - Geführte Abfrage und automatische Erstellung von Projektkonfigurationen.
- **CLI-Steuerung:**
  - Unterstützung für `--project=<name>|alle` und `--scope=alles|db|dateien` für die nahtlose Einbindung in Cronjobs.

---

## [1.1.0]

### Hinzugefügt
- **Multi-Datenbank-Fähigkeit:**
  - Unterstützung für die Sicherung beliebig mehrerer Datenbanken pro Projekt via `DB_COUNT` und `DB_n_*`.
- **Sicherheitsoptimierung:**
  - Automatische Erstellung von `.htaccess`-Zugriffssperren in Backup-Ordnern und Auslagerung sensibler Zugangsdaten in `.env`.

---

## [1.0.0]

### Hinzugefügt
- **Initiales Release:**
  - Sicherung von Website-Dateien als ZIP-Archiv mit Ordnerausschlüssen.
  - Erstellung komprimierter MySQL-Datenbank-Dumps via `mysqldump`.
  - Optionaler Remote-Transfer via SFTP oder Rsync.
  - Automatische Bereinigung übertragener Backups und Verwaltung der Backup-Lebenszeit.
  - Detailliertes Logging aller Backup-Aktivitäten.
