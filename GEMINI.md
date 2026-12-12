# ctools – Projekt-Leitlinien für KI-Agenten

Dieses Repository enthält die modulare Windows PowerShell 5.1 + WPF Desktop-Suite **`ctools`** (Host-GUI `ctools.ps1` + Module unter `tools/`).

## Pflicht-Referenzen (vor Änderungen lesen)
1. **[DATENSTRUKTUR_UND_VERZEICHNISLOGIK.md](./DATENSTRUKTUR_UND_VERZEICHNISLOGIK.md)** – Verbindliche Referenz für alle Pfade unter `C:\Users\carme\Desktop\Bildbearbeitung\`, die zentrale SQLite-Datenbank `C:\meine Projekte\shop-assistent\app\shop_bestand.db` (WAL-Modus, `cli_export.mjs`), `motif_id`, Thumbnail-Cache (`app\thumbs\`) sowie Tippfehler-Toleranzen (`cymk dateien`, `Geschenanhänger`).
2. **[PLUGIN_API.md](./PLUGIN_API.md)** – Schnittstelle zwischen Host (`ctools.ps1`) und Modulen (`tool.json`, `-ContextFile`, JSON-Events, `.ctools.json`-Auftragsformat).
3. **[README.md](./README.md)** – Übersicht aller Module und Ownership-Regeln.
4. **[docs/DRUCKEREI_PRINT24.md](./docs/DRUCKEREI_PRINT24.md)** – Verbindliche **★ print24**-Druckvorgaben.

## Verbindliche Regeln
- **Ownership-Regel (`[EIGENES UNTERPROJEKT]`):** Module, die in `README.md` als `[EIGENES UNTERPROJEKT]` markiert sind (aktuell: `tools/04_xcf_analyse/`), werden **niemals** aus dem Hauptprojekt heraus bearbeitet, ohne den Benutzer vorher ausdrücklich zu warnen und eine Bestätigung einzuholen.
- **Absolutes Schreibverbot auf Grafik-Originale:** Niemals `.xcf`, `.psd`, bestehende CMYK-`.pdf` oder Originalbilder in `1 Karten_Dateien\` oder `cmyk\fertig\` überschreiben oder löschen.
- **Technik & Stil:** Natives Windows PowerShell 5.1 + WPF, KISS-Prinzip. Kein `.GetNewClosure()` in WPF-Handlern (immer `.Tag` nutzen), kein `@($genericList)` in PS 5.1 (`.ToArray()` nutzen), `TabControl.SelectionChanged` immer gegen Bubbling absichern (`$e.OriginalSource`), Syntax vor jedem Commit per `Parser::ParseFile` prüfen.
- **Versionierung:** Nach verifizierten Änderungen `VERSION` erhöhen, sauber committen und nach `origin/main` pushen.
