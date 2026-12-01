# ctools Plugin API (v1)

Diese Datei beschreibt den vollständigen Vertrag zwischen der **ctools Host-GUI** und einem eigenständigen **Tool-Modul**. Du kannst ein neues Modul in einem separaten Projekt (z. B. einem eigenen Antigravity-Projekt) entwickeln, im Terminal testen und den fertigen Ordner einfach nach `ctools/tools/<modulname>/` kopieren.

---

## 1. Ordnerstruktur eines Moduls

Lege pro Tool einen Unterordner in `tools/` an. Die Reihenfolge der Ribbon-Reiter folgt der alphabetischen Ordnerreihenfolge (z. B. `01_datengrab`, `02_pdf2cmyk`, `03_etsy`):

```text
tools/03_mein_tool/
├── tool.json      # Pflicht: beschreibt Reiter, Ribbon-Buttons & Parameter
└── run.ps1        # Pflicht: reine Fachlogik (PowerShell 5.1)
```

---

## 2. Manifest: `tool.json` (UTF-8)

```json
{
  "id": "mein_tool",
  "title": "Mein Tool",
  "description": "Kurzbeschreibung des Tools",
  "script": "run.ps1",
  "onActivateAction": "Overview",
  "ribbon": [
    {
      "group": "Aktionen",
      "controls": [
        {
          "type": "button",
          "id": "btnRun",
          "label": "Ausführen",
          "action": "Run",
          "style": "primary",
          "tooltip": "Startet die Verarbeitung",
          "requiresSelection": false,
          "confirm": "Wirklich starten?"
        }
      ]
    },
    {
      "group": "Optionen",
      "controls": [
        {
          "type": "number",
          "id": "thresholdMB",
          "label": "Ab (MB):",
          "default": 100,
          "min": 1,
          "max": 100000,
          "width": 75
        },
        {
          "type": "select",
          "id": "profile",
          "label": "Profil:",
          "optionsFrom": "files:Profiles/*.icc",
          "width": 230
        },
        {
          "type": "checkbox",
          "id": "recursive",
          "label": "Unterordner",
          "default": true
        }
      ]
    }
  ]
}
```

### Unterstützte `controls`
- **`button`**: `id`, `label`, `action`, optional `style` (`default` | `primary` | `accent` | `danger`), `tooltip`, `requiresSelection` (bool), `confirm` (Bestätigungstext).
- **`number`**: `id`, `label`, `default`, `min`, `max`, `width`.
- **`text`**: `id`, `label`, `default`, `width`.
- **`folder`**: `id`, `label`, `default` (`"{workingDir}"` für automatische Übernahme des aktuellen Arbeitsverzeichnisses), `width` – Textfeld mit Ordnerauswahl-Button (`…`).
- **`select`**: `id`, `label`, entweder `options` (`[{"value":"...","label":"..."}]`) oder `optionsFrom` (`"files:Unterordner/*.ext"`), optional `default`, `width`.
- **`checkbox`**: `id`, `label`, `default`.

`onActivateAction` (optional): Wird automatisch ausgeführt, wenn der Benutzer auf den Reiter wechselt oder das Arbeitsverzeichnis ändert.

`settings` (optional): Array von dauerhaften Modul-Einstellungen, die automatisch als eigener Reiter im Einstellungsdialog (`⚙`) erscheinen und bei jedem Aufruf im `ContextFile` unter `settings` übergeben werden:

```json
"settings": [
  { "id": "maxDepth", "type": "number", "label": "Max. Suchtiefe:", "default": 5, "hint": "Optionaler Hilfetext" },
  { "id": "autoBackup", "type": "checkbox", "label": "Automatisches Backup", "default": true }
]
```

---

## 3. Eingabe: Host -> Modul (`-ContextFile`)

Der Host startet das Skript asynchron im Hintergrund (die GUI bleibt jederzeit bedienbar):

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<toolDir>\run.ps1" -ContextFile "<temp.json>"
```

Aufbau der UTF-8-JSON-Datei:

```json
{
  "action": "Run",
  "workingDir": "C:\\Users\\carme\\Desktop\\Bildbearbeitung\\Projekt1",
  "toolDir": "C:\\Tools\\ctools\\tools\\03_mein_tool",
  "params": {
    "thresholdMB": 100,
    "profile": "ISOcoated_v2_300_eci.icc",
    "recursive": true
  },
  "selectedItems": [
    { "key": "C:\\...\\datei.pdf", "row": { "Path": "C:\\...\\datei.pdf", "Name": "datei.pdf" } }
  ]
}
```

---

## 4. Ausgabe: Modul -> Host (JSON-Lines auf `stdout`, UTF-8)

Das Modul gibt Events zeilenweise als kompaktes JSON (`ConvertTo-Json -Compress`) auf `stdout` aus. Setze zu Beginn des Skripts `[Console]::OutputEncoding = [System.Text.Encoding]::UTF8`.

| Event `type` | Felder | Wirkung in der GUI |
| :--- | :--- | :--- |
| `stats` | `items`: `[{"label","value","sub","tone"}]` (`tone`: `normal`\|`ok`\|`warn`\|`danger`) | Zeigt kompakte Statistik-Kacheln über der Tabelle an |
| `table` | `selectable` (bool), `filterable` (bool), `keyField` (string), `columns`: `[{"field","header","width","editable","sortField","type"}]`, `rows`: `[...]` (optional `_checked`: bool, `_rowTone`: `junction`\|`ok`\|`warn`, `_details`: `{"title","items":[{"label","value","tone","explain"}],"actions":[{"label","type"|"action","style"}]}`) | Füllt die zentrale Tabelle inkl. Checkboxen, Excel-Spaltenfiltern (`filterable: true`), editierbaren Zellen, numerischer Sortierung und Detail-Diagnosekarte rechts |
| `progress` | `percent` (0..100 oder -1 für unbestimmt), `text` (string) | Aktualisiert Fortschrittsbalken und Statuszeile |
| `log` | `level` (`info`\|`ok`\|`warn`\|`error`), `text` (string) | Schreibt eine Zeile ins Log-Fenster |
| `message` | `level` (`info`\|`warn`\|`error`), `title`, `text` | Zeigt eine Dialogmeldung |
| `refresh` | *(keine)* | Führt nach Abschluss automatisch `onActivateAction` erneut aus |

### Minimale Vorlage für `run.ps1`

```powershell
#requires -Version 5.1
param([Parameter(Mandatory = $true)][string]$ContextFile)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Send-Event {
    param([hashtable]$Payload)
    [Console]::Out.WriteLine(($Payload | ConvertTo-Json -Depth 8 -Compress))
    [Console]::Out.Flush()
}

$ctx = Get-Content -LiteralPath $ContextFile -Raw -Encoding UTF8 | ConvertFrom-Json
Send-Event @{ type = 'log'; level = 'info'; text = "Aktion $($ctx.action) in $($ctx.workingDir)" }
```

---

## 5. Eigenständig testen (ohne Host-GUI)

Erstelle eine kleine `test-context.json` und starte dein Modul direkt im Terminal:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\run.ps1 -ContextFile .\test-context.json
```
