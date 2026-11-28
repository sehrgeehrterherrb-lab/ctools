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
- `tools/04_xcf_analyse/` – XCF-Inspektor & verlustfreier `.xcf.gz`-Kompressor (erkennt 32-Bit-Ausreißer, übergroße/ausgeblendete Ebenen, ★ print24 Druckmaße und erklärt Handlungsempfehlungen im rechten Infofenster).

## Benutzerkonten (derselbe PC)
In `tools/01_datengrab/run.ps1` sind Produktiv- und Testpfade über `$env:USERNAME` getrennt:
- **`carme` (Produktiv):** `C:\Users\carme\Desktop\Bildbearbeitung` → `E:\video2`
- **`sehrg` (Test):** `C:\Test\ctools_quelle` → `E:\ctools_test_archiv`

## Neues Modul entwickeln
1. Neuen Ordner anlegen, z. B. `tools/03_mein_tool/`.
2. In einem neuen Chat auf `PLUGIN_API.md` verweisen und `tool.json` + `run.ps1` erstellen.
3. Im Terminal mit `-ContextFile` testen, danach im Repo committen und pushen.
