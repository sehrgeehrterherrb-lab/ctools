# Datenstruktur & Verzeichnislogik (Shop-Assistent & ctools-Referenz)

Dieses Dokument beschreibt verbindlich die **SQLite-Datenbankstruktur (`app/shop_bestand.db`)** sowie die **Verzeichnis- und Pfadlogik** des gesamten Etsy- & Produktionssystems. Es ist ausdrücklich so geschrieben, dass auch externe Programme wie **`ctools`** (PowerShell) oder KI-Agenten darauf zugreifen können, um intelligente Vorschläge (z. B. Zielordner, passende CMYK-PDFs, Motiv-Gruppierungen, Video-/Mockup-Pfade) abzuleiten.

---

## 1. Zentrale Datenbank (`app/shop_bestand.db`)

- **Pfad:** `C:\meine Projekte\shop-assistent\app\shop_bestand.db`
- **Engine:** SQLite 3 im **WAL-Modus** (`PRAGMA journal_mode = WAL;`) → paralleles **lesendes** Zugreifen durch `ctools` während laufender Web-App ist sicher.
- **Schneller JSON-Export für PowerShell / `ctools`:**  
  `node "C:\meine Projekte\shop-assistent\app\cli_export.mjs"` liefert alle Artikel inkl. berechneter Felder (`zu_bestellen`, `pdf_vorhanden`, `pdf_name`, `motif_id`, `motif_name`) als JSON auf `stdout`.

### Übersicht aller 11 Tabellen

#### 1.1 `artikel` (Haupttabelle – Single Source of Truth, 45 Spalten)
| Spaltengruppe | Spalten | Bedeutung / Format |
| :--- | :--- | :--- |
| **Identität & Kategorie** | `id` (PK), `excel_zeile`, `titel_intern`, `kategorie`, `sku`, `status` | `kategorie` ∈ `{'Grußkarte', 'Geschenkanhänger', 'Lesezeichen', 'Kunstdruck'}` · `status` ∈ `{'aktiv', 'archiviert'}` |
| **Bestand & Nachdruck** | `ist_bestand`, `soll_bestand`, `bestellmenge` | `zu_bestellen = soll_bestand - ist_bestand` (berechnet). `bestellmenge` = aktuelle Druck-Wunschmenge für `ctools` (`03_sammeldruck`) |
| **Druckdaten (print24)** | `pdf_pfad`, `pdf_seiten`, `thumb_file` | Absoluter Pfad zur fertigen CMYK-PDF, Seitenzahl (via `qpdf`), Dateiname des JPG-Thumbnails in `app/thumbs/` (MD5 aus `pdf_pfad.toLowerCase()`) |
| **Projekt- & Medien-Verknüpfung** | `projekt_ordner`, `mockup_ordner` | **`projekt_ordner` ist der wichtigste Stammordner** unter `1 Karten_Dateien\<Motiv>\`. Daraus werden `Mockups\<Kategorie>` und `Videos\` automatisch abgeleitet! `mockup_ordner` ist nur noch Fallback/Überschreibung |
| **Etsy-Synchronisation** | `etsy_listing_id`, `etsy_state`, `etsy_synced_at` | `etsy_state` ∈ `{'active', 'inactive', 'sold_out', 'draft', 'lokal'}` · Direktlink: `https://www.etsy.com/listing/<etsy_listing_id>` |
| **Listing-Texte & Preis** | `titel_etsy`, `beschreibung`, `preis`, `waehrung`, `tags`, `materialien` | `tags` kommagetrennt (Etsy-Limit: max. 13 Tags, je max. 20 Zeichen), `titel_etsy` max. 140 Zeichen |
| **Etsy-Bilder & Varianten** | `bild1`..`bild10`, `var_typ1..3`, `var_name1..3`, `var_wert1..3` | `bild1`..`bild10` enthalten die offiziellen Etsy-CDN-Bild-URLs (`bild1` = Titelbild) |
| **Metadaten** | `notizen`, `created_at`, `updated_at` | Lokale Zeitstempel (`YYYY-MM-DD HH:MM:SS`) |

#### Virtuelle / berechnete Felder pro Artikel (`enrichRow` in `db.mjs`)
Diese Felder stehen über API & `cli_export.mjs` automatisch bereit (und lassen sich in `ctools` identisch nachbilden):
- **`motif_id`** *(8-stelliger Hex-Hash)*: `SHA-256(path.resolve(projekt_ordner).toLowerCase()).slice(0, 8)`  
  → Alle Artikel (z. B. Grußkarte, Lesezeichen, Geschenkanhänger) mit demselben `projekt_ordner` erhalten **exakt dieselbe `motif_id`**, unabhängig von Titel-Umbenennungen!
- **`motif_name`**: Bereinigter Ordnername von `projekt_ordner` (führende Nummerierung wie `25_Zwerg_mit_Laterne` entfernt, `_` → Leerzeichen → `"Zwerg mit Laterne"`), überschreibbar über `muse_motif_overrides`.
- **`zu_bestellen`**: `soll_bestand - ist_bestand`
- **`pdf_vorhanden`**: Boolean (`fs.existsSync(pdf_pfad)`)
- **`pdf_name`**: `path.basename(pdf_pfad)`

#### 1.2 Weitere Tabellen in `shop_bestand.db`
| Tabelle | Zweck | Wichtige Spalten |
| :--- | :--- | :--- |
| `bestand_journal` | Lückenloses Protokoll aller Bestandsänderungen | `artikel_id`, `alt_bestand`, `neu_bestand`, `delta`, `quelle` (`manuell`, `etsy_api_sync`, `ctools_lieferung`, `rollback`), `referenz`, `erstellt_am` |
| `prompts` | Editierbare KI-Prompts & GPSR-Textbausteine | `key` (PK), `typ` (`kategorie` \| `extra`), `label`, `prompt`, `baustein` |
| `ai_usage_log` | Lokale Gemini-API-Kostenkontrolle | `erstellt_am`, `model`, `prompt_tokens`, `output_tokens`, `cost_eur` |
| `saved_views` | Gespeicherte Tabellen-Ansichten (Spalten, Filter, Sortierung) | `id`, `name`, `config_json`, `is_default` |
| `video_classification` | Manuelle Video-Einstufungen für Muse | `rel_path` (PK, z. B. `videos/24baer/clip.mp4`), `video_type` (`fertig` \| `roh`) |
| `muse_motif_overrides` | Manuelle Korrekturen für Muse-Extrapolationen pro Motiv | `motif_id` (PK), `motif_name`, `original_available` (`0`/`1`), `season_json` |
| `ccanva_templates` | Gespeicherte Mockup-Vorlagen für cCanva | `id`, `name`, `kategorie`, `bg_file`, `config_json` (`frames`, `fgMask`, `fgMaskBlur`, `fgMaskShadow`, `punchHoles`) |
| `ccanva_settings` | Benutzerdefinierte Pfade für cCanva | `id` (=1), `bg_dir`, `out_dir` |
| `rechnungen` | Kleinunternehmer-Rechnungen (§ 19 UStG) | `rechnungsnummer` (`RE-JJJJ-NNNN`), `etsy_receipt_id`, `kunde_*`, `positionen_json`, `gesamtbetrag`, `status`, `pdf_pfad` |
| `rechnung_settings` | Absender-Stammdaten & aktive HTML-Rechnungsvorlage | `shop_name`, `inhaber_name`, `steuernummer`, `prefix`, `active_template` |

---

## 2. Verzeichnis- & Pfadlogik des Gesamtsystems

### 2.1 Geschützte Original- & Arbeitsordner (NUR LESEND!)
Wurzel: `C:\Users\carme\Desktop\Bildbearbeitung\`

```text
C:\Users\carme\Desktop\Bildbearbeitung\
├── 1 Karten_Dateien\                     ← PROJEKT-STAMMORDNER (Mutter-XCF + Mockups + Videos)
│   └── <Projektordner>\                  ← Gespeichert in artikel.projekt_ordner (Basis für motif_id!)
│       ├── *.xcf / *.png                 ← Original-Motive (unantastbar!)
│       ├── Mockups\                      ← Produkt-Mockups nach Kategorie-Unterordner:
│       │   ├── Karten\                   ← Grußkarten (auch: Grusskarten, Grußkarte, Grusskarte)
│       │   ├── Geschenkanhänger\         ← Geschenkanhänger (auch Schreibvariante: Geschenanhänger!)
│       │   ├── Lesezeichen\              ← Lesezeichen
│       │   └── Kunstdrucke\              ← Kunstdrucke (auch: Kunstdruck, Print)
│       └── Videos\                       ← Mal- & Zeitraffer-Videos (teils als Windows-Junction nach E:\video2\!)
│
├── 0 print 24 Vorlagen\                  ← DRUCKDATEN FÜR PRINT24 (CMYK-PDFs & Sammel-PDFs)
│   ├── Grußkarten\
│   │   ├── cmyk\fertig\                  ← Fertige CMYK-Einzel-PDFs (Grußkarte)
│   │   └── Bestellungen\                 ← Zielordner für erzeugte Sammel-PDFs & .ctools.json
│   ├── Geschenkanhänger\
│   │   ├── cymk dateien\                 ← Fertige CMYK-Einzel-PDFs (Achtung: historischer Ordnername "cymk"!)
│   │   └── Geschenkanhänger Bestellungen\
│   ├── Lesezeichen 52x148\
│   │   ├── cymk dateien\                 ← Fertige CMYK-Einzel-PDFs (historisch "cymk"!)
│   │   └── Lesezeichen Bestellungen\
│   └── Kunstdrucke\                      ← Zielordner für Kunstdruck-Bestellungen
│
└── canva png\                            ← Roh-PNG-Motive für cCanva (nach Kategorie unterteilt)
```

> **Wichtige Besonderheiten für Pfad-Resolver (auch in `ctools`):**
> 1. **Tippfehler-Toleranz bei historischen Ordnernamen:**
>    - `cymk dateien` (statt `cmyk`) bei Geschenkanhängern & Lesezeichen!
>    - `Geschenanhänger` (ohne `k`) kommt neben `Geschenkanhänger` in `Mockups\` vor!
> 2. **Windows-Junctions / Symlinks:**
>    - Viele `Videos\`-Ordner unter `1 Karten_Dateien\` sind Windows-Junctions (`mklink /J`) auf `E:\video2\...`. Beim Durchsuchen immer Symlinks/Junctions wie normale Verzeichnisse behandeln (`isDirectory() || isSymbolicLink()`).
> 3. **Absolutes Schreibverbot auf Grafik-Originale:**
>    - Niemals `.xcf`, `.psd`, bestehende CMYK-`.pdf` oder Originalbilder in `1 Karten_Dateien\` oder `cmyk\fertig\` überschreiben oder löschen. Neue Exports landen **nur** in Zielordnern (`Bestellungen\`, `Mockups\<Kategorie>\` mit eindeutigem Dateinamen, `app\ccanva\export\`).

### 2.2 Shop-Assistent App & Schnittstellen-Ordner
Wurzel: `C:\meine Projekte\shop-assistent\`

```text
C:\meine Projekte\shop-assistent\
├── app\
│   ├── shop_bestand.db                   ← SQLite Haupt-Datenbank
│   ├── config.local.json                 ← Lokale Secrets & Einstellungen (privat)
│   ├── backups\                          ← Auto-Backups (.db + .xlsx, Rotation 20)
│   ├── thumbs\                           ← Ghostscript JPG-Vorschauen (<md5(pdf_pfad.toLowerCase())>.jpg)
│   ├── logs\error.log                    ← Server- & Client-Fehlerlog
│   ├── bestellungen_inbox\               ← ÜBERGABE: ctools legt hier *.order.json ab
│   ├── bestellungen_archiv\              ← Verbuchte *.order.json (mit Rollback-Fähigkeit)
│   ├── rechnungen\<JJJJ>\                ← Erzeugte Kunden-Rechnungs-PDFs
│   └── ccanva\
│       ├── hintergruende\<Kategorie>\    ← Mockup-Hintergrundfotos
│       └── export\                       ← Fallback-Exportordner für cCanva
└── docs\
    ├── DATENSTRUKTUR_UND_VERZEICHNISLOGIK.md   ← Dieses Dokument
    ├── CTOOLS_BESTELLUNG_SPEC.md               ← Übergabe-Vertrag ctools <-> Shop-Assistent
    └── LESSONS_LEARNED.md                      ← Technische Stolperfallen & Best Practices
```

### 2.3 Google Drive / Social Media (Muse-Katalog)
Wurzel: `D:\Meine Ablage\Shop_Muse_Katalog\` *(wird inkrementell durch `app/muse_sync.mjs` gepflegt)*

```text
D:\Meine Ablage\Shop_Muse_Katalog\
├── README_MUSE.md                        ← Skill-Anleitung für KI-Agenten (Muse)
├── etsy_shop_bestand_kompakt.json        ← Leichtgewichtiger KI-Index (nur aktive Artikel auf Lager)
├── etsy_shop_bestand_voll.json           ← Vollständiger Datensatz inkl. Vollbeschreibung & Preis
├── .sync_state.json                      ← Inkrementeller Diff-Cache (Dateisignaturen)
├── artikel\<Kat>_<EtsyID>_<Kurzname>\    ← Max. 4 kompakte Mockup-JPGs (mockup_01.jpg = Etsy-Titelbild)
└── videos\<ProjektSlug>\                 ← Deduplizierte Projekt-Videos (jedes Video exakt 1×!)
```

---

## 3. Nutzung dieser Struktur in `ctools` (Empfehlungen für intelligente Vorschläge)

Wenn `ctools` (z. B. `01_datengrab`, `02_pdf2cmyk`, `03_sammeldruck`, `04_xcf_analyse`) künftig intelligenter vorschlagen soll, kann es direkt auf `shop_bestand.db` (über `cli_export.mjs` oder lesendes SQLite) zugreifen:

1. **Automatischer Zielordner bei `02_pdf2cmyk` (PDF → CMYK):**
   - Aus der Kategorie (`Grußkarte` / `Geschenkanhänger` / `Lesezeichen`) direkt den exakten Zielordner vorschlagen (inkl. `cmyk\fertig` vs. `cymk dateien`).
   - Über Abgleich des Dateinamens gegen `artikel.titel_intern` / `artikel.motif_name` direkt prüfen, ob schon ein Datensatz in `shop_bestand.db` existiert – und ob `pdf_pfad` noch fehlt!
2. **Motiv-Gruppierung via `motif_id` & `projekt_ordner`:**
   - Über `projekt_ordner` / `motif_id` weiß `ctools` sofort, welche Grußkarte, welches Lesezeichen und welcher Geschenkanhänger zur selben Mutter-XCF gehören (z. B. in `04_xcf_analyse` oder `01_datengrab` für Video-Junctions!).
3. **Thumbnail-Wiederverwendung (`app/thumbs/`):**
   - Thumbnails zu jeder CMYK-PDF liegen bereits fertig gerendert unter `app\thumbs\<md5(pdf_pfad.toLowerCase()).slice(0,14)>.jpg` – `ctools` muss Ghostscript dafür nicht doppelt anwerfen.
4. **Sichere Bestell-Übergabe (`03_sammeldruck` ↔ Wareneingang):**
   - `.ctools.json` enthält pro Position bereits `articleId` und `titelIntern`. Nach erfolgreichem Sammel-PDF-Build schreibt `03_sammeldruck` die `.order.json` in `app\bestellungen_inbox\` (Spezifikation siehe [CTOOLS_BESTELLUNG_SPEC.md](./CTOOLS_BESTELLUNG_SPEC.md)).
