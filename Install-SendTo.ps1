#requires -Version 5.1
<#
Legt einmalig folgende Verknüpfungen mit eigenem ctools.ico an (via wscript.exe + ctools.vbs,
damit unter Windows 11 kein leeres PowerShell-/Terminal-Fenster im Hintergrund erscheint):
1. SendTo ("Hier ctools öffnen")
2. Startmenü ("ctools") – kann dort per Rechtsklick direkt an die Taskleiste angeheftet werden.
#>

$ErrorActionPreference = 'Stop'
$appRoot = $PSScriptRoot
$ctoolsScript = Join-Path $appRoot 'ctools.ps1'
$ctoolsVbs = Join-Path $appRoot 'ctools.vbs'

if (-not (Test-Path -LiteralPath $ctoolsScript)) {
    throw "ctools.ps1 wurde nicht gefunden: $ctoolsScript"
}

$icoPath = Join-Path $appRoot 'ctools.ico'
$iconLoc = if (Test-Path -LiteralPath $icoPath) { "$icoPath,0" } else { "$env:SystemRoot\System32\shell32.dll,21" }

if (Test-Path -LiteralPath $ctoolsVbs) {
    $targetExe = Join-Path $env:SystemRoot 'System32\wscript.exe'
    $argsStr = '"' + $ctoolsVbs + '"'
} else {
    $targetExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argsStr = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + $ctoolsScript + '"'
}

$shell = New-Object -ComObject WScript.Shell

# 1. SendTo
$sendTo = [Environment]::GetFolderPath('SendTo')
$sendToLink = Join-Path $sendTo 'Hier ctools öffnen.lnk'
$sc1 = $shell.CreateShortcut($sendToLink)
$sc1.TargetPath = $targetExe
$sc1.Arguments = $argsStr
$sc1.WorkingDirectory = $appRoot
$sc1.Description = 'ctools für den ausgewählten Ordner öffnen'
$sc1.IconLocation = $iconLoc
$sc1.Save()

# 2. Startmenü (zum einfachen Anpinnen an die Taskleiste)
$startMenu = [Environment]::GetFolderPath('Programs')
$startLink = Join-Path $startMenu 'ctools.lnk'
$sc2 = $shell.CreateShortcut($startLink)
$sc2.TargetPath = $targetExe
$sc2.Arguments = $argsStr
$sc2.WorkingDirectory = $appRoot
$sc2.Description = 'ctools (öffnet automatisch den aktiven Explorer-Ordner)'
$sc2.IconLocation = $iconLoc
$sc2.Save()

Add-Type -AssemblyName System.Windows.Forms
[System.Windows.Forms.MessageBox]::Show(
    "Verknüpfungen wurden ohne Hintergrund-Konsole eingerichtet:`n`n1) Senden an:`n$sendToLink`n`n2) Startmenü (für Taskleiste):`n$startLink`n`nHinweis: Falls 'ctools' bereits an der Taskleiste angeheftet war, bitte einmal lösen und neu aus dem Startmenü anheften.",
    'ctools – eingerichtet',
    [System.Windows.Forms.MessageBoxButtons]::OK,
    [System.Windows.Forms.MessageBoxIcon]::Information
) | Out-Null
