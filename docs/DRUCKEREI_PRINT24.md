# Technische Druckanforderungen – print24

Zusammenfassung der offiziellen **print24-Datenblätter** als Referenz für Design, Export und zukünftige `ctools`-Module (z. B. PDF-Preflight, Format-/Beschnitt-Prüfung, CMYK-Konvertierung).

---

## 1. Allgemeine Druckdaten-Vorgaben (gelten für alle Produkte)

| Eigenschaft | Vorgabe print24 |
| :--- | :--- |
| **Dateiformat** | PDF (bevorzugt), JPEG oder TIFF |
| **Auflösung** | Mindestens **300 dpi** |
| **Farbmodus** | **4/4-farbig CMYK** – **keine Schmuck- bzw. Sonderfarben** |
| **Farbprofil (Bilderdruckpapier)** | **`ISO Coated v2 (Fogra 39 L)`** *(glänzend & matt; in `tools/02_pdf2cmyk/Profiles/` enthalten)* |
| **Farbprofil (Offset- / Recyclingpapier)** | **`PSO Uncoated ISO12647 (Fogra 47L)`** *(bei Bedarf in `Profiles/` ergänzen)* |
| **Beschnittzugabe** | **2 mm** ringsum – Hintergrundbilder und -farben bis in den Beschnittrand ziehen |
| **Sicherheitsabstand** | Mindestens **1,5 mm** vom Endformat-Rand für Schriften und wichtige Bildelemente |
| **Schriften** | Alle Schriften in **Pfade umwandeln** |
| **Verboten in Druckdaten** | **Keine** Hilfslinien, **keine** Schnittmarken, **kein** Endformatrahmen, **keine** Formular-Funktionen |

---

## 2. Produktspezifische Formate & Seitenaufbau

### A. Klappkarten (DIN A6 Hochformat, 4-seitig innen bedruckt)
- **Papier & Verarbeitung:** 170 g/m² Bilderdruck Glanz, 4/4-farbig CMYK, Schneiden, Falzen, ohne Bündelung
- **Endformat geschlossen:** `105 × 148 mm`
- **Endformat offen:** `210 × 148 mm`
- **Datenformat inkl. 2 mm Beschnitt:** **`214 × 152 mm`** (bei 300 dpi: `2528 × 1795 px`)
- **Seitenreihenfolge & Bogenlage:**
  - **Seite 1 (Außenseiten):** links = Seite 4 (Rückseite), rechts = Seite 1 (Titelseite)
  - **Seite 2 (Innenseiten):** links = Seite 2 (links innen), rechts = Seite 3 (rechts innen)
  - Druckbögen werden **umschlagen**, nicht umstülpt.

### B. Geschenkanhänger (Rechteckig, 2-seitig)
- **Papier & Verarbeitung:** 350 g/m² Bilderdruck Matt, 4/4-farbig CMYK, Schneiden, **mittig lochen** (oben mittig), ohne Bündelung
- **Endformat:** `55 × 85 mm` (Hochformat) bzw. `85 × 55 mm` (Querformat)
- **Datenformat inkl. 2 mm Beschnitt:**
  - Hochformat: **`59 × 89 mm`** (bei 300 dpi: `697 × 1051 px`)
  - Querformat: **`89 × 59 mm`** (bei 300 dpi: `1051 × 697 px`)
- **Seitenreihenfolge:** Seite 1 = Vorderseite, Seite 2 = Rückseite
- **Besonderheit:** Bereich für die **mittige Lochung** oben freihalten.

### C. Geschenkanhänger (Rund, 2-seitig)
- **Papier & Verarbeitung:** 250 g/m² Bilderdruck Matt, 4/4-farbig CMYK, A5 Bogen, **mittig lochen** (oben mittig), ohne Bündelung
- **Endformat:** **Ø 42 mm** (Rund)
- **Datenformat inkl. 2 mm Beschnitt:** **`46 × 46 mm`** (bei 300 dpi: `543 × 543 px`)
- **Seitenreihenfolge:** Seite 1 = Vorderseite, Seite 2 = Rückseite
- **Besonderheit:** Bereich für die **mittige Lochung** oben freihalten.

---

## 3. Hinweise für künftige `ctools`-Automatisierung (Preflight-Ideen)
Falls später ein **Druckdaten-Prüfmodul (Preflight)** ergänzt wird, lassen sich daraus direkt automatische Checks ableiten:
1. Prüfen der PDF-Seitengröße (`MediaBox`/`TrimBox`) gegen die oben genannten Zielformate inkl. 2 mm Beschnitt.
2. Prüfen auf CMYK-Farbraum (keine RGB-/Sonderfarben) und eingebettetes ICC-Profil.
3. Prüfen auf Bildauflösung ≥ 300 dpi, keine PDF-Formularfelder (`AcroForm`) und korrekte Seitenanzahl (2 Seiten).
