# ctools-Modul: 04_xcf_analyse (Eigenes Unterprojekt)

Du arbeitest **isoliert** am ctools-Modul `04_xcf_analyse` (XCF-Inspektor & verlustfreier `.xcf.gz`-Kompressor).

## Grenzen & Leitlinien
- **Nur diesen Ordner bearbeiten:** Die Host-GUI (`../../ctools.ps1`) und andere Module liegen außerhalb deines Zuständigkeitsbereichs und werden hier **nicht** verändert.
- **Technik:** Windows PowerShell 5.1 nativ (keine externen Runtimes, kein GIMP-CLI-Zwang), KISS-Prinzip.
- **★ print24-Regeln (immer deutlich hervorheben):**
  - Für GIMP-Master-Vorlagen **16-Bit Ganzzahl (Integer)** empfehlen (32-Bit als Warnung markieren).
  - Erst im letzten Export-Schritt für die Druckerei (**★ print24**) auf **8-Bit** + CMYK (`ISO Coated v2`) + mind. **300 dpi** + **2 mm Beschnitt** herunterrechnen.
  - Druckformate (inkl. 2 mm Beschnitt bei 300 dpi): Klappkarte A6 offen `214×152 mm` (`2528×1795 px`), Geschenkanhänger rechteckig `89×59 mm` (`1051×697 px`), rund `46×46 mm` (`543×543 px`).
- **Datensicherheit:** Originale `.xcf` niemals ohne vorherige **SHA-256-Gegenprüfung** (Entpack-Stream == Original-Hash) löschen; bestehende Zieldateien nicht überschreiben.
- **Git:** `git add .` / `git commit` / `git push` funktionieren direkt aus diesem Ordner heraus (Repo liegt im Hauptordner `ctools`). Vor größeren Änderungen ggf. kurz `git log -n 5 --oneline .` prüfen.

## Aktuelle Dateien
- `tool.json` – Deklarative Ribbon-Definition für die Host-GUI.
- `run.ps1` – XCF-Binärparser (`.xcf` & `.xcf.gz`: Maße, Farbtiefe, Kompression, Ebenenanzahl, ausgeblendete & übergroße Ebenen), Diagnose-Bewertung (`_details`) und `.xcf` ↔ `.xcf.gz` mit SHA-256.

## Plugin-API Kurzreferenz (Host ↔ Modul)
- **Aufruf durch Host:** `powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File run.ps1 -ContextFile <temp.json>`
- **Input (`ContextFile` UTF-8 JSON):** `action`, `workingDir`, `toolDir`, `params` (Werte aus `tool.json`), `selectedItems` (`[{key, checked, row}]`), `allItems`.
- **Output (`stdout`, UTF-8 JSON-Lines via `ConvertTo-Json -Depth 10 -Compress`):**
  - `{"type":"stats","items":[{"label","value","sub","tone":"normal|ok|warn|danger"}]}`
  - `{"type":"table","selectable":true,"keyField":"Path","columns":[{"field","header","width","editable","sortField","type"}],"rows":[{"...","_checked":true,"_rowTone":"junction|ok|warn","_details":{"title","items":[{"label","value","tone","explain"}],"actions":[{"label","type":"openFile"|"action":"...","style":"primary|accent","confirm":"..."}]}}]}`
  - `{"type":"progress","percent":0..100|"(-1)","text":"..."}`
  - `{"type":"log","level":"info|ok|warn|error","text":"..."}`
  - `{"type":"message","level":"info|warn|error","title":"...","text":"..."}`
  - `{"type":"refresh"}`
- **`tool.json` Controls:** `button` (`style`: `default|primary|accent|danger`, `requiresSelection`, `confirm`), `number`, `text`, `folder` (`default:"{workingDir}"`), `select` (`options` oder `optionsFrom`), `checkbox`.

## Eigenständig testen (ohne GUI)
```powershell
@{ action='ScanXcf'; workingDir='C:\Test\ctools_quelle'; toolDir=(Get-Location).Path; params=@{ includeSubfolders=$true; deleteOriginal=$false }; selectedItems=@() } | ConvertTo-Json | Set-Content .\test_ctx.json -Encoding UTF8
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\run.ps1 -ContextFile .\test_ctx.json
Remove-Item .\test_ctx.json -Force
```
