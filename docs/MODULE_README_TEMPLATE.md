# ctools-Modul: <MODUL_ID> (Eigenes Unterprojekt)

Du arbeitest **isoliert** am ctools-Modul `<MODUL_ID>` (<Kurzbeschreibung>).

## Grenzen & Leitlinien
- **Nur diesen Ordner bearbeiten:** Die Host-GUI (`../../ctools.ps1`) und andere Module werden hier **nicht** verändert.
- **Verbindliche Daten- & Pfad-Referenz:** Siehe [../../DATENSTRUKTUR_UND_VERZEICHNISLOGIK.md](../../DATENSTRUKTUR_UND_VERZEICHNISLOGIK.md) (SQLite `shop_bestand.db` / `cli_export.mjs`, `motif_id`, `projekt_ordner`, reale CMYK-Ordner inkl. `cymk dateien`, Thumbnail-Cache `app\thumbs\`).
- **Technik:** Windows PowerShell 5.1 nativ (keine zusätzlichen Runtimes), KISS-Prinzip.
- **★ print24-Regeln (bei Druck-/Grafik-/Export-Bezug immer hervorheben):**
  - GIMP-Master: **16-Bit Ganzzahl**; finaler Druck-Export (**★ print24**): **8-Bit**, **4/4 CMYK** (`ISO Coated v2` Bilderdruck / `PSO Uncoated` Offset), **≥ 300 dpi**, **2 mm Beschnitt**, **1,5 mm Sicherheitsabstand**, Schriften in Pfade, keine Schnittmarken/Formulare, Sammel-PDF max. **1 GB**.
- **Datensicherheit:** Absolutes Schreibverbot auf Original-`.xcf` / bestehende CMYK-`.pdf`; destruktive Aktionen nur mit Bestätigung/Prüfung.
- **Git:** `git add .`, `git commit`, `git push` funktionieren direkt aus diesem Ordner heraus (gehört zum Haupt-Repo `ctools`). Vor Start kurz `git log -n 5 --oneline .` prüfen.

## Plugin-API Kurzreferenz (Host ↔ Modul)
- **Aufruf:** `powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File run.ps1 -ContextFile <temp.json>`
- **Input (`ContextFile` UTF-8 JSON):** `action`, `workingDir`, `toolDir`, `params`, `settings` (dauerhafte Werte aus dem `⚙`-Dialog, falls `settings` in `tool.json` definiert), `selectedItems` (`[{key, checked, row}]`), `allItems`, `jobItems` (bei `.ctools.json`-Aufträgen / Drag & Drop).
- **Output (`stdout`, UTF-8 JSON-Lines via `ConvertTo-Json -Depth 10 -Compress`):**
  - `{"type":"stats","items":[{"label","value","sub","tone":"normal|ok|warn|danger"}]}`
  - `{"type":"table","selectable":true,"filterable":true,"keyField":"Path","columns":[{"field","header","width","editable","sortField","type"}],"rows":[{"...","_checked":true,"_rowTone":"junction|ok|warn","_details":{"title","items":[{"label","value","tone","explain"}],"actions":[{"label","type":"openFile"|"openFolder"|"action":"...","path":"...","style":"primary|accent","confirm":"..."}]}}]}`
  - `{"type":"progress","percent":0..100|"(-1)","text":"..."}`
  - `{"type":"log","level":"info|ok|warn|error","text":"..."}`
  - `{"type":"message","level":"info|warn|error","title":"...","text":"..."}`
  - `{"type":"refresh"}`
- **`tool.json` Controls:** `button` (`style`: `default|primary|accent|danger`, `requiresSelection`, `confirm`), `number`, `text`, `folder` (`default:"{workingDir}"`), `file` (`filter`), `select` (`options` oder `optionsFrom`), `checkbox`.

## Eigenständig testen (ohne GUI)
```powershell
@{ action='<AKTION>'; workingDir='C:\Users\carme\Desktop\Bildbearbeitung'; toolDir=(Get-Location).Path; params=@{}; selectedItems=@() } | ConvertTo-Json | Set-Content .\test_ctx.json -Encoding UTF8
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\run.ps1 -ContextFile .\test_ctx.json
Remove-Item .\test_ctx.json -Force
```
