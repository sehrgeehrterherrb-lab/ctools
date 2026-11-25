#requires -Version 5.1
<#
Legt einmalig folgende Verknüpfungen mit eigenem ctools.ico an:
1. SendTo ("Hier ctools öffnen")
2. Startmenü ("ctools") – kann dort per Rechtsklick direkt an die Taskleiste angeheftet werden.
#>

$ErrorActionPreference = 'Stop'
$appRoot = $PSScriptRoot
$ctoolsScript = Join-Path $appRoot 'ctools.ps1'

if (-not (Test-Path -LiteralPath $ctoolsScript)) {
    throw "ctools.ps1 wurde nicht gefunden: $ctoolsScript"
}

$icoPath = Join-Path $appRoot 'ctools.ico'
$iconLoc = if (Test-Path -LiteralPath $icoPath) { "$icoPath,0" } else { "$env:SystemRoot\System32\shell32.dll,21" }
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$argsStr = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + $ctoolsScript + '"'

$shell = New-Object -ComObject WScript.Shell

# 1. SendTo
$sendTo = [Environment]::GetFolderPath('SendTo')
$sendToLink = Join-Path $sendTo 'Hier ctools öffnen.lnk'
$sc1 = $shell.CreateShortcut($sendToLink)
$sc1.TargetPath = $psExe
$sc1.Arguments = $argsStr
$sc1.WorkingDirectory = $appRoot
$sc1.Description = 'ctools für den ausgewählten Ordner öffnen'
$sc1.IconLocation = $iconLoc
$sc1.Save()

# 2. Startmenü (zum einfachen Anpinnen an die Taskleiste)
$startMenu = [Environment]::GetFolderPath('Programs')
$startLink = Join-Path $startMenu 'ctools.lnk'
$sc2 = $shell.CreateShortcut($startLink)
$sc2.TargetPath = $psExe
$sc2.Arguments = $argsStr
$sc2.WorkingDirectory = $appRoot
$sc2.Description = 'ctools (öffnet automatisch den aktiven Explorer-Ordner)'
$sc2.IconLocation = $iconLoc
$sc2.Save()

Add-Type -AssemblyName System.Windows.Forms
[System.Windows.Forms.MessageBox]::Show(
    "Verknüpfungen wurden eingerichtet:`n`n1) Senden an:`n$sendToLink`n`n2) Startmenü (für Taskleiste):`n$startLink`n`nTipp: Öffne das Startmenü, suche nach 'ctools' -> Rechtsklick -> 'An Taskleiste anheften'.",
    'ctools – eingerichtet',
    [System.Windows.Forms.MessageBoxButtons]::OK,
    [System.Windows.Forms.MessageBoxIcon]::Information
) | Out-Null
