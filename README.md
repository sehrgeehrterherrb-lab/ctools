# ctools

Modulare, schlanke Windows-Tool-Sammlung (PowerShell 5.1 + WPF) für Grafik-, Video-, Etsy- und Druck-Workflows.

## Leitlinien
- **Windows PowerShell 5.1 nativ** – keine zusätzlichen Runtimes (kein Python/.NET SDK nötig).
- **KISS / schlank halten** – Konfiguration bewusst kompakt im Skriptkopf statt überladener Frameworks.
- **Modular erweiterbar** – neue Tools kommen als Unterordner in `tools/` und benötigen keinen GUI-Code (siehe [PLUGIN_API.md](PLUGIN_API.md)).
- **print24-Anforderungen hervorheben** – bei allen Druck-, Export- und Grafik-Tools die passenden **print24-Vorgaben** (siehe [docs/DRUCKEREI_PRINT24.md](docs/DRUCKEREI_PRINT24.md)) deutlich in UI/Presets kennzeichnen (z. B. mit `★ print24`).
- **Git & Rollbacks** – Änderungen nach Abschluss in `VERSION` hochzählen, committen und nach `origin/main` pushen.

## Struktur
- `ctools.ps1` – WPF-Host-GUI mit dynamischem Ribbon, Explorer-Ordner-Erkennung, Versionsanzeige (`VERSION` + Commit) und Git-Updater.
- `Install-SendTo.ps1` – Richtet einmalig `Senden an → Hier ctools öffnen` und die Startmenü-Verknüpfung `ctools` (mit `ctools.ico` zum Anheften an die Taskleiste) ein. Zeigt direkt auf `ctools.ps1` (kein Neu-Installieren nach Updates).
- `PLUGIN_API.md` – Vollständiger Vertrag für eigenständige Tool-Module.
- `docs/DRUCKEREI_PRINT24.md` – Technische Druckanforderungen und Formate der Druckerei (print24: Klappkarten A6, Geschenkanhänger rechteckig/rund, CMYK/ICC, 300 dpi, 2 mm Beschnitt).
- `tools/01_datengrab/` – Projektordner per NTFS-Junction + SHA-256-Verifizierung auf die große Platte auslagern/zurückholen, Speicherplatz-Statistik & Große-Dateien-Finder.
- `tools/02_pdf2cmyk/` – Lokale RGB→CMYK-Konvertierung per Ghostscript (`gswin64c.exe`), ICC-Profilauswahl (`Profiles/*.icc`), Komprimierung/DPI-Presets und wählbarem Zielordner.
- `tools/03_sammeldruck/` – ★ print24 Sammel-PDF-Generator (z. B. exakt 1000 Seiten) per `qpdf` mit frei wählbarer Anzahl pro Motiv, Gleichverteilung und automatischer Gegenprüfung (Seitenzahl, Format-Konsistenz, 1-GB-Grenze).
- `tools/04_xcf_analyse/` – **[EIGENES UNTERPROJEKT]** XCF-Inspektor & verlustfreier `.xcf.gz`-Kompressor.

## Regel für ausgelagerte Unterprojekte (Ownership & Konfliktschutz)
- **Jedes Modul hat genau EIN Zuhause:** Module, die oben mit **`[EIGENES UNTERPROJEKT]`** markiert sind (aktuell: `tools/04_xcf_analyse/`), werden ausschließlich in ihrem eigenen Antigravity-Projekt/Workspace gepflegt.
- **Warnpflicht im Hauptprojekt:** Wenn der Benutzer hier im Hauptprojekt Änderungen an einem als `[EIGENES UNTERPROJEKT]` markierten Modul anfragt, **vor jeder Bearbeitung ausdrücklich warnen** und nachfragen, ob die Änderung wirklich hier oder besser im eigenen Unterprojekt erfolgen soll.
- **Abgleich über Git (kein Extra-Protokoll):** Alle Unterprojekte liegen im selben Git-Repo (`origin/main`). Bei Bedarf zeigt `git log -n 5 --oneline <ordner>` sofort den aktuellen Stand.

## Benutzerkonten (derselbe PC)
In `tools/01_datengrab/run.ps1` sind Produktiv- und Testpfade über `$env:USERNAME` getrennt:
- **`carme` (Produktiv):** `C:\Users\carme\Desktop\Bildbearbeitung` → `E:\video2`
- **`sehrg` (Test):** `C:\Test\ctools_quelle` → `E:\ctools_test_archiv`

## Neues Modul als eigenes Unterprojekt anlegen
1. Neuen Ordner anlegen, z. B. `tools/05_mein_tool/`.
2. `docs/MODULE_README_TEMPLATE.md` als `README.md` in den neuen Modulordner kopieren und kurz ausfüllen.
3. Das neue Modul hier in der `README.md` als **`[EIGENES UNTERPROJEKT]`** eintragen.
4. Den Modulordner als eigenen Antigravity-Workspace öffnen (*„Lies README.md …“*) – Git `commit`/`push` funktioniert von dort direkt.
