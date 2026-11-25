#requires -Version 5.1
<#
Legt einmalig die SendTo-Verknüpfung "Hier ctools öffnen" an, die direkt auf
ctools.ps1 im aktuellen (Git-)Verzeichnis zeigt. Bei späteren Git-Updates muss
nichts neu installiert werden.
#>

$ErrorActionPreference = 'Stop'
$appRoot = $PSScriptRoot
$ctoolsScript = Join-Path $appRoot 'ctools.ps1'

if (-not (Test-Path -LiteralPath $ctoolsScript)) {
    throw "ctools.ps1 wurde nicht gefunden: $ctoolsScript"
}

$sendTo = [Environment]::GetFolderPath('SendTo')
$shortcutPath = Join-Path $sendTo 'Hier ctools öffnen.lnk'

$shell = New-Object -ComObject WScript.Shell
$sc = $shell.CreateShortcut($shortcutPath)
$sc.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$sc.Arguments = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + $ctoolsScript + '"'
$sc.WorkingDirectory = $appRoot
$sc.Description = 'ctools für den ausgewählten Ordner öffnen'
$sc.IconLocation = "$env:SystemRoot\System32\shell32.dll,21"
$sc.Save()

Add-Type -AssemblyName System.Windows.Forms
[System.Windows.Forms.MessageBox]::Show(
    "SendTo-Verknüpfung wurde eingerichtet:`n$shortcutPath`n`nVerwendung:`nRechtsklick auf einen Ordner -> Senden an -> Hier ctools öffnen",
    'ctools – eingerichtet',
    [System.Windows.Forms.MessageBoxButtons]::OK,
    [System.Windows.Forms.MessageBoxIcon]::Information
) | Out-Null
