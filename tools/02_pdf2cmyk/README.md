# ctools-Modul: `02_pdf2cmyk` – Konzept: cCanva-Motiv-PNG-Export (ohne 2 mm Beschnitt)

Dieses Dokument beschreibt die geplante Erweiterung des Moduls `02_pdf2cmyk` um einen **cCanva-Motiv-PNG-Export** direkt aus fertigen RGB- oder CMYK-Druck-PDFs.

Verbindliche Pfad- & Datenreferenz: [../../DATENSTRUKTUR_UND_VERZEICHNISLOGIK.md](../../DATENSTRUKTUR_UND_VERZEICHNISLOGIK.md)

---

## 1. Warum genau hier in `02_pdf2cmyk` (und nicht in `04_xcf_analyse`)?

- **Master-XCFs** in `04_xcf_analyse` haben oft extrem hohe Auflösungen und bündeln mehrere Produkte über Ebenen (z. B. Ausschnitte für Lesezeichen/Geschenkanhänger). Ein pauschaler Beschnitt-Abzug aus der XCF ist daher fehleranfällig und langsam.
- **Fertige Einzel-PDFs** (RGB vor der Konvertierung oder fertige ★ print24 CMYK-PDFs) haben dagegen **immer exakt das finale Endformat inkl. 2 mm Beschnitt** und die richtige Zielauflösung.
- Mit **Ghostscript (`gswin64c.exe`)** – das `02_pdf2cmyk` ohnehin schon nutzt – lässt sich daraus in **< 1 Sekunde pro Datei** (ohne GIMP-Start!) ein gestochen scharfes, farbkorrektes sRGB-PNG für das **cCanva Mockup-Studio** erzeugen.

---

## 2. Funktionale Anforderungen

### 2.1 Eingabe & Bedienung im Ribbon (`tool.json`)
- **Option A (Kombi-Checkbox beim Konvertieren):** `☑ Auch cCanva-PNG erzeugen (2 mm Beschnitt abziehen)` – erzeugt bei der RGB→CMYK-Konvertierung im selben Rutsch auch das fertige cCanva-Motiv-PNG.
- **Option B (Eigenständiger Button):** `cCanva-PNG exportieren` – funktioniert für beliebige ausgewählte RGB- **oder** bereits fertige CMYK-PDFs.
- **Zielordner-Modus:** `Auto (cCanva-Ordner nach Kategorie)` vs. `Neben der PDF`.

### 2.2 Automatische Formaterkennung, Beschnitt-Abzug & Klappkarten-Vorderseite
Anhand der PDF-Seitenmaße (MediaBox / TrimBox in mm, z. B. via `qpdf` oder Ghostscript) bzw. der gerenderten Pixelmaße bei **300 dpi** (`bleed_px = round(2.0 / 25.4 * 300) = 24 px`):

1. **Offene DIN-A6-Klappkarte (`214 × 152 mm` ± 3 mm, bei 300 dpi `2528 × 1795 px`):**
   - Links liegt die Rückseite, rechts die Vorderseite; am Falz in der Mitte gibt es **keinen** Beschnitt.
   - Zuschnitt exakt auf die **rechte Hälfte** ohne 2 mm Beschnitt oben, rechts und unten:
     - `x = width / 2` (exakt am Falz)
     - `y = 24 px`
     - `w = (width - x) - 24 px` → **`1240 px` (`105 mm`)**
     - `h = height - 48 px` → **`1747 px` (`148 mm`)**
2. **Alle anderen Druckformate** (Lesezeichen `56 × 152 mm` → `52 × 148 mm`, Geschenkanhänger `59 × 89 mm` → `55 × 85 mm` bzw. `89 × 59 mm` → `85 × 55 mm`, Postkarte `109 × 152 mm` → `105 × 148 mm`):
   - Rundherum **2 mm (`24 px` bei 300 dpi)** abschneiden:
     - `x = 24 px`, `y = 24 px`, `w = width - 48 px`, `h = height - 48 px`
3. **Sicherheits-Check:** Nur zuschneiden, wenn `w > 100` und `h > 100`.
4. **Farbprofil & Format:** Ausgabe als **8-Bit sRGB-PNG** (`png16m` via Ghostscript mit `ISOcoated_v2_eci.icc` als CMYK-Input-Profil bei CMYK-PDFs, damit Farben nicht stumpf werden, danach Beschnitt-Crop via `.NET System.Drawing.Bitmap` in PowerShell 5.1).

---

## 3. Automatische Zielordner (cCanva-Quellordner)

Die Zielordner entsprechen exakt den realen Quellordnern aus `shop-assistent/app/ccanva.mjs` (`MOTIF_SOURCE_DIRS`):

| Erkannte Kategorie (Format / Quellpfad) | Zielordner für `cCanva-Motiv-PNG` |
| :--- | :--- |
| **Grußkarte** (`214×152` / `109×152 mm`) | `C:\Users\carme\Desktop\Bildbearbeitung\0 print 24 Vorlagen\Grußkarten\canva png (Karte ganz fertig)\` |
| **Geschenkanhänger** (`89×59` / `59×89 mm`) | `C:\Users\carme\Desktop\Bildbearbeitung\0 print 24 Vorlagen\Geschenkanhänger\canva png ganz fertig\` |
| **Lesezeichen** (`56×152 mm`) | `C:\Users\carme\Desktop\Bildbearbeitung\0 print 24 Vorlagen\Lesezeichen 52x148\canva png ganz fertig\` |
| **Kunstdruck** | `C:\Users\carme\Desktop\Bildbearbeitung\0 print 24 Vorlagen\Kunstdrucke\` |
| **Unbekannt / Modus „Neben der PDF“** | Direkt neben der Quell-PDF |

---

## 4. Sicherheitsregeln
- **Niemals** bestehende PDFs oder bestehende PNGs überschreiben (bei Namenskollision automatisch `_2`, `_3`, … anhängen).
- **Niemals** in `<projekt_ordner>\Mockups\<Kategorie>\` schreiben (dieser Ordner ist exklusiv für fertige cCanva-Mockups reserviert).
- Bei mehrseitigen PDFs standardmäßig **Seite 1** (Außenseite / Vorderseite) exportieren (`-dFirstPage=1 -dLastPage=1`).
