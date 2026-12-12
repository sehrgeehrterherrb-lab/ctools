# ctools-Modul: 04_xcf_analyse (Eigenes Unterprojekt)

Du arbeitest **isoliert** am ctools-Modul `04_xcf_analyse` (XCF-Schnellinspektor, GIMP-3-Console-Reparatur & Multi-Format-Export).

## Grenzen & Leitlinien
- **Nur diesen Ordner bearbeiten:** Die Host-GUI (`../../ctools.ps1`) und andere Module liegen außerhalb deines Zuständigkeitsbereichs und werden hier **nicht** verändert.
- **Verbindliche Daten- & Pfad-Referenz:** Siehe [../../DATENSTRUKTUR_UND_VERZEICHNISLOGIK.md](../../DATENSTRUKTUR_UND_VERZEICHNISLOGIK.md) (SQLite `shop_bestand.db` im WAL-Modus, `projekt_ordner`, `motif_id`, reale CMYK-Zielordner inkl. historischer Schreibweise `cymk dateien` sowie Mockup-Varianten inkl. `Geschenanhänger`, Windows-Junctions unter `Videos\`, absolutes Schreibverbot auf Grafik-Originale).
- **Kein Auto-Scan beim Öffnen:** `tool.json` besitzt bewusst **kein** `onActivateAction` – die Liste lädt erst per Klick auf `XCF Suche` (blitzschneller Meta-Daten-/Ebenen-Header-Scan in ~1–2 s). Über `XCF Analyse` werden gezielt ausgewählte Dateien tiefengeprüft (inkl. 100 % leerer Ebenen), wobei die komplette Tabelle erhalten bleibt und die Spalte `Status` zwischen `Meta Daten`, `Scan` (.xcf) und `Deepscan` (.xcf.gz) unterscheidet.
- **Technik & goldene XCF-Regel:**
  - **Auslesen (Schnellanalyse):** Windows PowerShell 5.1 + eingebetteter C#-Stream-Parser (`xcf_reader.cs`) – liest Header, Farbprofil, DPI, Kompression sowie alle Ebenen (inkl. Gruppen, Textebenen, Übergrößen und 100 %-Transparenz-Prüfung) in wenigen Millisekunden pro Datei ohne GIMP-Start. Für `.xcf.gz` gibt es im Detailfenster den Button `Ebenen tiefenanalysieren (.xcf.gz)` mit lokalem JSON-Cache (`%LOCALAPPDATA%\ctools\xcf_gz_cache.json`, automatische Invalidierung bei Größen-/Zeitstempeländerung).
  - **Schreiben & Exportieren:** **Ausschließlich über `gimp-console-3.x.exe`** (`gimp_engine.py`, Python-Fu 3) – niemals mit Drittanbieter-Tools (wie ImageMagick) in XCF-Dateien schreiben!
  - **Container-Komprimierung (`.xcf` ↔ `.xcf.gz`):** 100 % verlustfreier Gzip-Stream mit verbindlicher **SHA-256-Gegenprüfung** vor optionalem Löschen des Originals.
- **Produktiv-Root:** `C:\Users\carme\Desktop\Bildbearbeitung`
- **★ print24-Regeln (immer deutlich hervorheben):**
  - Für GIMP-Master-Vorlagen **16-Bit Ganzzahl (Integer)** empfehlen (> 16-Bit als Warnung markieren).
  - Erst im letzten Export-Schritt für die Druckerei (**★ print24**) auf **8-Bit** + CMYK (`ISO Coated v2`) + mind. **300 dpi** + **2 mm Beschnitt** herunterrechnen.
  - Druckformate (inkl. 2 mm Beschnitt bei 300 dpi): Klappkarte A6 offen `214×152 mm` (`2528×1795 px`), Postkarte/A6 geschlossen `109×152 mm` (`1287×1795 px`), Lesezeichen `56×152 mm` (`661×1795 px`), Geschenkanhänger rechteckig `89×59 mm` (`1051×697 px`), rund `46×46 mm` (`543×543 px`).
- **Datensicherheit:** Änderungen über `gimp-console` schreiben immer zuerst in eine temporäre Datei und prüfen die XCF-Signatur vor dem atomaren Ersetzen. Für verlustbehaftete Eingriffe (**Farbtiefe/Profil** und **Ebenen zuschneiden**) steht direkt in der jeweiligen Ribbon-Gruppe die Option `Original sichern` (`.bak`) bereit; rein reversible Aktionen (**DPI** via 0,5-ms-Header-Patch, **leere Ebenen löschen** sowie SHA-256-geprüftes `.xcf` ↔ `.xcf.gz`) legen keine überflüssigen `.bak`-Kopien an. Exporte überschreiben keine bestehenden Dateien ungefragt.
- **Shop-Projekt-Abgleich & Infofenster:** Beim Scan liest `run.ps1` lesend die Projektzuordnungen aus `C:\meine Projekte\shop-assistent\app\shop_bestand.db` (über `db.mjs` / Node, WAL-safe). Liegt eine XCF in einem bekannten `projekt_ordner`, zeigt das Infofenster Motivname, `#motif_id`, alle verknüpften Shop-Artikel (inkl. CMYK-PDF-Status und Bestand) sowie eine Vorschau der automatischen Export-Zielordner. Gehört eine XCF zu keinem Projekt, erscheint ein kurzer Hinweis (`Kein Projekt zugeordnet`) und alle Standard-Logiken bleiben unverändert.
- **Export-Verhalten (Intelligente Zielordner & Beschnitt-Abzug):** Im Ribbon unter `Multi-Export` ist **`★ Shop-Kombi: print24 PDF + cCanva-PNG`** der Standard, und `Ziel:` (`Auto (Projekt-Ordner)` vs. `Neben der XCF`) steuert die Ablage:
  - **Projekt-XCF im Modus `Auto`:** Zielordner werden anhand erkannter Kategorie (★ print24 Pixelmaße → Dateiname → Projekt-Artikel) und `target_role` automatisch gewählt:
    - **★ print24 CMYK-PDF / TIFF (`print24`):** `0 print 24 Vorlagen\Grußkarten\cmyk\fertig\`, `Geschenkanhänger\cymk dateien\`, `Lesezeichen 52x148\cymk dateien\` bzw. `Kunstdrucke\`.
    - **cCanva-Motiv-PNG (`ccanva_motif`):** `0 print 24 Vorlagen\Grußkarten\canva png (Karte ganz fertig)\`, `Geschenkanhänger\canva png ganz fertig\`, `Lesezeichen 52x148\canva png ganz fertig\` bzw. `Kunstdrucke\`. Dabei werden auf der temporären Export-Kopie automatisch **2 mm Beschnitt** abgezogen und bei offenen DIN-A6-Klappkarten (`214×152 mm`) automatisch nur die **Vorderseite** (`105×148 mm`, ohne Beschnitt am Falz) zugeschnitten – die Original-XCF bleibt 100 % unberührt!
    - **Fine-Art (`fineart`):** `0 print 24 Vorlagen\Kunstdrucke\`.
    - **Freisteller / allgemeine sRGB-Exporte:** landen direkt **neben der XCF** (`<projekt_ordner>\Mockups\<Kategorie>\` wird niemals mit Roh-Exporten verunreinigt, sondern bleibt exklusiv für fertige cCanva-Mockups reserviert).
    - Bestehende Dateien werden **niemals** überschrieben (`unique_output_path`).
  - **Nicht-Projekt-XCF oder Modus `Neben der XCF`:** Exporte landen klassisch direkt **neben der XCF** (Dateiname + Profil-Suffix, z. B. `Motiv_print24_cmyk.pdf`, `Motiv_ccanva.png`).
  - Für **★ print24 CMYK-PDF** exportiert GIMP zuerst ein flaches 300-dpi-PDF (Schriften in Pfade) und **Ghostscript (`gswin64c.exe`)** wandelt es direkt mit `ISOcoated_v2_eci.icc` verlustfrei (FlateEncode) in 4/4-CMYK um – sofort bereit für `03_sammeldruck`. Danach erscheint eine Meldung mit Zielordner(n) und Dateiliste (inkl. Größe); mit `☑ Ordner öffnen` öffnet sich der/die Zielordner. Im Detailfenster öffnet `Im Explorer zeigen` den Ordner mit markierter XCF.
- **Git:** `git add .` / `git commit` / `git push` funktionieren direkt aus diesem Ordner heraus (Repo liegt im Hauptordner `ctools`).

## Dateien im Modul
- `tool.json` – Deklarative Ribbon-Definition (Suche, Batch-Pflege via GIMP Console, Multi-Export-Profile).
- `run.ps1` – PowerShell-5.1-Einstiegspunkt, Bewertungs-/Diagnoselogik (`_details`), Einzeldatei-Aktionen & `.xcf` ↔ `.xcf.gz` (SHA-256).
- `xcf_reader.cs` – Schneller, typsicherer C#-Binärparser (`CToolsXcf.XcfReader`) inkl. Parallel-Batch-Scan, ICC-Profilnamen, DPI, Ebenen-Übergrößen und Tile-Alpha-Prüfung für komplett leere Ebenen.
- `gimp_engine.py` – Modulare GIMP-3-Headless-Engine (Python-Fu) für Ebenen-Zuschnitt auf Bildgröße, Löschen leerer Ebenen/Gruppen, Farbtiefe + ICC-Profil, DPI-Änderung, Skalierung (`NoHalo`/`LoHalo`/…) und Multi-Export.
- `scale_dialog.ps1` – Interaktives WPF-Dialogfenster (aus dem rechten Detailfenster via `Skalieren & Druckmaß…`) mit cm/mm/px-Rechner, Druck-Presets, Seitenverhältnis-Sperre, Algorithmus-Wahl und Live-Qualitäts-Ampel.
- `export_profiles.json` – Erweiterbare Export-Profile (einmal XCF öffnen → mehrere Formate/Auflösungen/Farbprofile wie ★ print24 CMYK-TIFF, PDF, JPG, PNG, WebP in einem Rutsch exportieren).

## Eigenständig testen (ohne GUI)
```powershell
@{ action='ScanXcf'; workingDir='C:\Users\carme\Desktop\Bildbearbeitung\0 print 24 Vorlagen'; toolDir=(Get-Location).Path; params=@{ includeSubfolders=$true; deleteOriginal=$false }; selectedItems=@() } | ConvertTo-Json | Set-Content .\test_ctx.json -Encoding UTF8
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\run.ps1 -ContextFile .\test_ctx.json
Remove-Item .\test_ctx.json -Force
```
