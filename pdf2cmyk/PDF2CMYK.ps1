#requires -Version 5.1
<#
PDF2CMYK - lokale PDF-Farbkonvertierung mit Ghostscript
Windows PowerShell 5.1

Erststart von einem beliebigen Speicherort:
- kopiert dieses Skript nach C:\Scripts\PDF2CMYK\PDF2CMYK.ps1
- erstellt bei Bedarf die Verknüpfung im persönlichen SendTo-Ordner
- startet anschließend das installierte Skript erneut

Betrieb:
Explorer > Rechtsklick auf PDF(s) > Senden an > PDF2CMYK
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$InputFiles
)

$ErrorActionPreference = 'Stop'
$InstallRoot = 'C:\Scripts\PDF2CMYK'
$ScriptPath = Join-Path $InstallRoot 'PDF2CMYK.ps1'
$ProfileFolder = Join-Path $InstallRoot 'Profiles'
$ShortcutName = 'PDF2CMYK.lnk'

function Show-Message {
    param([string]$Message, [string]$Title = 'PDF2CMYK')
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show(
            $Message, $Title,
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        ) | Out-Null
    } catch {
        Write-Host "$Title`n$Message"
    }
}

function Get-GhostscriptPath {
    $candidates = @()

    # Übliche Installationsorte, einschließlich zukünftiger Versionsordner.
    $gsRoot = Join-Path $env:ProgramFiles 'gs'
    if (Test-Path -LiteralPath $gsRoot) {
        $candidates += Get-ChildItem -LiteralPath $gsRoot -Filter 'gswin64c.exe' -File -Recurse -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending |
            Select-Object -ExpandProperty FullName
    }

    # Falls Ghostscript im PATH liegt.
    $cmd = Get-Command 'gswin64c.exe' -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += $cmd.Source }

    $candidates = @($candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique)
    if ($candidates.Count -gt 0) { return $candidates[0] }
    return $null
}

function Get-ProfileChoices {
    param([string]$Folder)

    if (-not (Test-Path -LiteralPath $Folder)) {
        throw "Der Profilordner fehlt:`n$Folder"
    }

    $files = @(Get-ChildItem -LiteralPath $Folder -Filter '*.icc' -File | Sort-Object Name)
    if ($files.Count -eq 0) {
        throw "Im Profilordner wurden keine ICC-Dateien gefunden:`n$Folder"
    }

    $choices = foreach ($file in $files) {
        # Die beiden vereinbarten Profile erhalten verständliche Bezeichnungen.
        switch -Regex ($file.Name) {
            '^ISOcoated_v2_300_eci\.icc$' {
                [pscustomobject]@{ Name = 'ISO Coated v2 300% (FOGRA39)'; Path = $file.FullName }
                break
            }
            '^ISOcoated_v2_eci\.icc$' {
                [pscustomobject]@{ Name = 'ISO Coated v2 (FOGRA39)'; Path = $file.FullName }
                break
            }
            default {
                [pscustomobject]@{ Name = [IO.Path]::GetFileNameWithoutExtension($file.Name); Path = $file.FullName }
            }
        }
    }
    return @($choices)
}

function Select-Profile {
    param([object[]]$Profiles)

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'PDF2CMYK – CMYK-Profil auswählen'
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.ClientSize = New-Object System.Drawing.Size(430, 155)
    $form.TopMost = $true

    $label = New-Object System.Windows.Forms.Label
    $label.Text = 'Gewünschtes CMYK-Ausgabeprofil:'
    $label.AutoSize = $true
    $label.Location = New-Object System.Drawing.Point(16, 18)
    $form.Controls.Add($label)

    $combo = New-Object System.Windows.Forms.ComboBox
    $combo.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    $combo.Location = New-Object System.Drawing.Point(19, 48)
    $combo.Size = New-Object System.Drawing.Size(390, 28)
    foreach ($profile in $Profiles) { [void]$combo.Items.Add($profile.Name) }
    $combo.SelectedIndex = 0
    $form.Controls.Add($combo)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'OK'
    $ok.Size = New-Object System.Drawing.Size(90, 30)
    $ok.Location = New-Object System.Drawing.Point(220, 103)
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $form.Controls.Add($ok)

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Abbrechen'
    $cancel.Size = New-Object System.Drawing.Size(90, 30)
    $cancel.Location = New-Object System.Drawing.Point(319, 103)
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $form.Controls.Add($cancel)

    $form.AcceptButton = $ok
    $form.CancelButton = $cancel

    $result = $form.ShowDialog()
    if ($result -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
    return $Profiles[$combo.SelectedIndex]
}

function Invoke-GhostscriptConversion {
    param(
        [string]$Ghostscript,
        [string]$Source,
        [string]$OutputICC
    )

    $directory = [IO.Path]::GetDirectoryName($Source)
    $baseName = [IO.Path]::GetFileNameWithoutExtension($Source)
    $output = Join-Path $directory ($baseName + '_CMYK.pdf')

    if (Test-Path -LiteralPath $output) {
        $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
        $output = Join-Path $directory ($baseName + '_CMYK_' + $stamp + '.pdf')
        if (Test-Path -LiteralPath $output) {
            throw "Die Zieldatei existiert bereits:`n$output"
        }
    }

    # Ghostscript erwartet bei PDF-Ausgabe pdfwrite. OutputICCProfile setzt das
    # Zielprofil; ColorConversionStrategy erzwingt die CMYK-Ausgabe. Eingebettete
    # Quellprofile werden bewusst nicht pauschal überschrieben.
   $readAllowList = $Source + ';' + $OutputICC


$gsArgs = @(
    '-dSAFER',
    ('--permit-file-read=' + $readAllowList),
    ('--permit-file-write=' + $output),
    '-dBATCH',
    '-dNOPAUSE',
    '-dNOPROMPT',
    '-sDEVICE=pdfwrite',
    '-dCompatibilityLevel=1.7',

    # Farbkonvertierung RGB -> CMYK
    '-sColorConversionStrategy=CMYK',
    ('-sOutputICCProfile=' + $OutputICC),
    '-dRenderIntent=1',
    '-dBlackPtComp=1',

    # Möglichst verlustfreie Bildkompression
    '-dAutoFilterColorImages=false',
    '-dColorImageFilter=/FlateEncode',
    '-dAutoFilterGrayImages=false',
    '-dGrayImageFilter=/FlateEncode',
    '-dPassThroughJPEGImages=true',

    ('-sOutputFile=' + $output),
    $Source
)


    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Ghostscript
    $psi.Arguments = ($gsArgs | ForEach-Object {
        '"' + ($_ -replace '"', '\"') + '"'
    }) -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardOutput = $true

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi
    [void]$process.Start()
    $stdout = $process.StandardOutput.ReadToEnd()
    $stderr = $process.StandardError.ReadToEnd()
    $process.WaitForExit()

    if ($process.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $output) -or (Get-Item -LiteralPath $output).Length -eq 0) {
        if (Test-Path -LiteralPath $output) { Remove-Item -LiteralPath $output -Force -ErrorAction SilentlyContinue }
        $details = ($stderr + "`r`n" + $stdout).Trim()
        if ($details.Length -gt 1800) { $details = $details.Substring($details.Length - 1800) }
        throw "Ghostscript konnte die Datei nicht konvertieren:`n$Source`n`n$details"
    }

    return $output
}

# --- Selbstinstallation und SendTo-Eintrag ---
try {
    if (-not (Test-Path -LiteralPath $InstallRoot)) {
        New-Item -ItemType Directory -Path $InstallRoot -Force | Out-Null
    }
    if (-not (Test-Path -LiteralPath $ProfileFolder)) {
        New-Item -ItemType Directory -Path $ProfileFolder -Force | Out-Null
    }

    $currentPath = $MyInvocation.MyCommand.Path
    if (-not $currentPath) {
        $currentPath = $PSCommandPath
    }

    $isInstalled = $false
    if ($currentPath) {
        try {
            $isInstalled = ([IO.Path]::GetFullPath($currentPath) -ieq [IO.Path]::GetFullPath($ScriptPath))
        } catch { $isInstalled = $false }
    }

    if (-not $isInstalled) {
        if (-not $currentPath -or -not (Test-Path -LiteralPath $currentPath)) {
            throw 'Der Skriptpfad konnte nicht ermittelt werden. Bitte die PS1-Datei direkt aus dem Explorer starten.'
        }

        Copy-Item -LiteralPath $currentPath -Destination $ScriptPath -Force

        # Die Profile werden nicht überschrieben oder automatisch verschoben.
        # Falls das Skript erstmals von außerhalb gestartet wird, wird der Zielordner
        # angelegt; die ICC-Dateien müssen dort bereits liegen bzw. anschließend
        # hineinkopiert werden.
        $sendTo = [Environment]::GetFolderPath('SendTo')
        $shortcutPath = Join-Path $sendTo $ShortcutName
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($shortcutPath)
        $shortcut.TargetPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
        $shortcut.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $ScriptPath + '"'
        $shortcut.WorkingDirectory = $InstallRoot
        $shortcut.Description = 'PDF-Dateien mit Ghostscript nach CMYK konvertieren'
        $shortcut.Save()

        Show-Message "PDF2CMYK wurde nach folgendem Pfad kopiert:`n$ScriptPath`n`nDie SendTo-Verknüpfung wurde erstellt:`n$shortcutPath`n`nBitte lege die beiden ICC-Dateien in den Unterordner Profiles und starte PDF2CMYK anschließend über „Senden an“." 'PDF2CMYK – eingerichtet'
        exit
    }

    # Verknüpfung bei jedem Start prüfen und bei Bedarf neu anlegen.
    $sendTo = [Environment]::GetFolderPath('SendTo')
    $shortcutPath = Join-Path $sendTo $ShortcutName
    if (-not (Test-Path -LiteralPath $shortcutPath)) {
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($shortcutPath)
        $shortcut.TargetPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
        $shortcut.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $ScriptPath + '"'
        $shortcut.WorkingDirectory = $InstallRoot
        $shortcut.Description = 'PDF-Dateien mit Ghostscript nach CMYK konvertieren'
        $shortcut.Save()
    }

    # Bei direktem Start ohne übergebene Dateien nur installieren/prüfen.
    $files = @()
    foreach ($item in $InputFiles) {
        if ($item) { $files += $item }
    }

    if ($files.Count -eq 0) {
        Show-Message "PDF2CMYK ist eingerichtet.`n`nBitte wähle PDF-Dateien im Explorer aus und verwende:`nSenden an > PDF2CMYK" 'PDF2CMYK'
        exit
    }

    # Pfade normalisieren, PDFs prüfen und Duplikate entfernen.
    $validFiles = @()
    foreach ($file in $files) {
        $resolved = Resolve-Path -LiteralPath $file -ErrorAction SilentlyContinue
        if ($resolved) {
            $path = $resolved.ProviderPath
            if ([IO.Path]::GetExtension($path) -ieq '.pdf' -and (Test-Path -LiteralPath $path -PathType Leaf)) {
                $validFiles += $path
            }
        }
    }
    $validFiles = @($validFiles | Select-Object -Unique)

    if ($validFiles.Count -eq 0) {
        Show-Message 'Es wurden keine gültigen PDF-Dateien übergeben.' 'PDF2CMYK'
        exit
    }

    $gs = Get-GhostscriptPath
    if (-not $gs) {
        throw 'Ghostscript (gswin64c.exe) wurde nicht gefunden. Bitte Ghostscript 64-Bit installieren.'
    }

    $profiles = @(Get-ProfileChoices -Folder $ProfileFolder)
    $selectedProfile = Select-Profile -Profiles $profiles
    if (-not $selectedProfile) { exit }

    $success = @()
    $failed = @()
    foreach ($file in $validFiles) {
        try {
            $result = Invoke-GhostscriptConversion -Ghostscript $gs -Source $file -OutputICC $selectedProfile.Path
            $success += $result
        } catch {
            $failed += ($file + "`r`n" + $_.Exception.Message)
        }
    }

    $message = ''
    if ($success.Count -gt 0) {
        $message += "Erfolgreich konvertiert: $($success.Count)`r`n"
        $message += (($success | ForEach-Object { [IO.Path]::GetFileName($_) }) -join "`r`n")
    }
    if ($failed.Count -gt 0) {
        if ($message) { $message += "`r`n`r`n" }
        $message += "Fehler: $($failed.Count)`r`n`r`n" + ($failed -join "`r`n`r`n")
    }
    Show-Message $message 'PDF2CMYK – Ergebnis'
}
catch {
    Show-Message $_.Exception.Message 'PDF2CMYK – Fehler'
    exit 1
}
