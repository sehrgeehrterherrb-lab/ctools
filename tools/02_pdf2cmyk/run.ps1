#requires -Version 5.1
<#
ctools Modul: PDF2CMYK
Lokale RGB->CMYK PDF-Konvertierung mit Ghostscript (gswin64c.exe) und ICC-Profilen.
#>

param(
    [Parameter(Mandatory = $true)]
    [string]$ContextFile
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Send-Event {
    param([hashtable]$Payload)
    [Console]::Out.WriteLine(($Payload | ConvertTo-Json -Depth 8 -Compress))
    [Console]::Out.Flush()
}

function Send-Log {
    param([string]$Text, [string]$Level = 'info')
    Send-Event @{ type = 'log'; level = $Level; text = $Text }
}

function Send-Progress {
    param([int]$Percent, [string]$Text)
    Send-Event @{ type = 'progress'; percent = $Percent; text = $Text }
}

function Format-Bytes {
    param([long]$Bytes)
    if ($Bytes -ge 1MB) { return ('{0:N2} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Get-GhostscriptPath {
    $candidates = @()
    $gsRoot = Join-Path $env:ProgramFiles 'gs'
    if (Test-Path -LiteralPath $gsRoot) {
        $candidates += Get-ChildItem -LiteralPath $gsRoot -Filter 'gswin64c.exe' -File -Recurse -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending |
            Select-Object -ExpandProperty FullName
    }
    $cmd = Get-Command 'gswin64c.exe' -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += $cmd.Source }

    $candidates = @($candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique)
    if ($candidates.Count -gt 0) { return $candidates[0] }
    return $null
}

function Invoke-GhostscriptConversion {
    param(
        [string]$Ghostscript,
        [string]$Source,
        [string]$OutputICC,
        [string]$OutputDirectory = '',
        [string]$Compression = 'lossless',
        [string]$DpiMode = 'keep'
    )

    $directory = if (-not [string]::IsNullOrWhiteSpace($OutputDirectory)) {
        $OutputDirectory.Trim()
    } else {
        [System.IO.Path]::GetDirectoryName($Source)
    }
    if (-not [System.IO.Directory]::Exists($directory)) {
        [void][System.IO.Directory]::CreateDirectory($directory)
    }

    $baseName  = [System.IO.Path]::GetFileNameWithoutExtension($Source)
    $output    = Join-Path $directory ($baseName + '_CMYK.pdf')

    if (Test-Path -LiteralPath $output) {
        $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
        $output = Join-Path $directory ($baseName + '_CMYK_' + $stamp + '.pdf')
        if (Test-Path -LiteralPath $output) {
            throw "Die Zieldatei existiert bereits: $output"
        }
    }

    $readAllowList = $Source + ';' + $OutputICC
    $gsArgs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($a in @(
        '-dSAFER',
        ('--permit-file-read=' + $readAllowList),
        ('--permit-file-write=' + $output),
        '-dBATCH',
        '-dNOPAUSE',
        '-dNOPROMPT',
        '-sDEVICE=pdfwrite',
        '-dCompatibilityLevel=1.7',
        '-sColorConversionStrategy=CMYK',
        ('-sOutputICCProfile=' + $OutputICC),
        '-dRenderIntent=1',
        '-dBlackPtComp=1'
    )) { [void]$gsArgs.Add($a) }

    # Auflösung / Downsampling
    $downsampleActive = $false
    $targetDpi = 0
    if ($DpiMode -ne 'keep' -and [int]::TryParse($DpiMode, [ref]$targetDpi) -and $targetDpi -ge 36) {
        $downsampleActive = $true
        foreach ($a in @(
            '-dDownsampleColorImages=true',
            '-dColorImageDownsampleType=/Bicubic',
            ('-dColorImageResolution=' + $targetDpi),
            '-dColorImageDownsampleThreshold=1.0',
            '-dDownsampleGrayImages=true',
            '-dGrayImageDownsampleType=/Bicubic',
            ('-dGrayImageResolution=' + $targetDpi),
            '-dGrayImageDownsampleThreshold=1.0',
            '-dDownsampleMonoImages=true',
            '-dMonoImageDownsampleType=/Subsample',
            ('-dMonoImageResolution=' + ($targetDpi * 2)),
            '-dMonoImageDownsampleThreshold=1.0'
        )) { [void]$gsArgs.Add($a) }
    } else {
        foreach ($a in @(
            '-dDownsampleColorImages=false',
            '-dDownsampleGrayImages=false',
            '-dDownsampleMonoImages=false'
        )) { [void]$gsArgs.Add($a) }
    }

    # Komprimierungsprofil
    switch ($Compression) {
        'jpeg_high' {
            foreach ($a in @('-dAutoFilterColorImages=false', '-dColorImageFilter=/DCTEncode', '-dAutoFilterGrayImages=false', '-dGrayImageFilter=/DCTEncode', '-dJPEGQ=95', '-dPassThroughJPEGImages=false')) { [void]$gsArgs.Add($a) }
        }
        'jpeg_medium' {
            foreach ($a in @('-dAutoFilterColorImages=false', '-dColorImageFilter=/DCTEncode', '-dAutoFilterGrayImages=false', '-dGrayImageFilter=/DCTEncode', '-dJPEGQ=80', '-dPassThroughJPEGImages=false')) { [void]$gsArgs.Add($a) }
        }
        'jpeg_web' {
            foreach ($a in @('-dAutoFilterColorImages=false', '-dColorImageFilter=/DCTEncode', '-dAutoFilterGrayImages=false', '-dGrayImageFilter=/DCTEncode', '-dJPEGQ=65', '-dPassThroughJPEGImages=false')) { [void]$gsArgs.Add($a) }
        }
        default {
            # Verlustfrei (ZIP/Flate); JPEG-Passthrough nur, wenn kein DPI-Downsampling aktiv ist
            $passThrough = if ($downsampleActive) { 'false' } else { 'true' }
            foreach ($a in @('-dAutoFilterColorImages=false', '-dColorImageFilter=/FlateEncode', '-dAutoFilterGrayImages=false', '-dGrayImageFilter=/FlateEncode', ('-dPassThroughJPEGImages=' + $passThrough))) { [void]$gsArgs.Add($a) }
        }
    }

    [void]$gsArgs.Add('-sOutputFile=' + $output)
    [void]$gsArgs.Add($Source)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Ghostscript
    $psi.Arguments = ($gsArgs | ForEach-Object { '"' + ($_ -replace '"', '\"') + '"' }) -join ' '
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
        if ($details.Length -gt 1200) { $details = $details.Substring($details.Length - 1200) }
        throw "Ghostscript-Fehler bei '$Source': $details"
    }
    return $output
}

function Show-PdfList {
    param([string]$WorkingDir, [string]$ToolDir, [bool]$IncludeSubfolders)
    Send-Progress -1 'Suche PDF-Dateien…'
    $gs = Get-GhostscriptPath
    $profileDir = Join-Path $ToolDir 'Profiles'
    $iccCount = 0
    if (Test-Path -LiteralPath $profileDir) {
        $iccFiles = @(Get-ChildItem -LiteralPath $profileDir -Filter '*.icc' -File -ErrorAction SilentlyContinue)
        $iccCount = $iccFiles.Count
    }

    $pdfs = @(
        if ($IncludeSubfolders) {
            Get-ChildItem -LiteralPath $WorkingDir -Filter '*.pdf' -File -Recurse -ErrorAction SilentlyContinue | Sort-Object FullName
        } else {
            Get-ChildItem -LiteralPath $WorkingDir -Filter '*.pdf' -File -ErrorAction SilentlyContinue | Sort-Object Name
        }
    )

    $rows = New-Object 'System.Collections.Generic.List[object]'
    $readyCount = 0
    foreach ($f in $pdfs) {
        $isCmyk = ($f.BaseName -match '_CMYK(_\d{8}_\d{6})?$')
        if (-not $isCmyk) { $readyCount++ }
        $relDir = ''
        if ($f.DirectoryName.Length -gt $WorkingDir.Length) {
            $relDir = $f.DirectoryName.Substring($WorkingDir.Length).TrimStart('\')
        }
        $rows.Add(@{
            Path     = $f.FullName
            Name     = $f.Name
            Status   = if ($isCmyk) { 'Bereits _CMYK' } else { 'Bereit' }
            Bytes    = [long]$f.Length
            SizeText = Format-Bytes $f.Length
            Modified = $f.LastWriteTime.ToString('dd.MM.yyyy HH:mm')
            Subdir   = $relDir
            _checked = (-not $isCmyk)
        })
    }

    $stats = @(
        @{
            label = 'Gefundene PDFs'
            value = [string]$pdfs.Count
            sub   = "$readyCount noch nicht als _CMYK"
            tone  = 'normal'
        }
        @{
            label = 'Ghostscript 64-Bit'
            value = if ($gs) { 'Bereit' } else { 'Nicht gefunden' }
            sub   = if ($gs) { Split-Path $gs -Leaf } else { 'Bitte Ghostscript installieren' }
            tone  = if ($gs) { 'ok' } else { 'danger' }
        }
        @{
            label = 'ICC-Profile'
            value = "$iccCount verfügbar"
            sub   = 'Profiles/*.icc'
            tone  = if ($iccCount -gt 0) { 'ok' } else { 'warn' }
        }
        @{
            label = '★ print24 Vorgaben'
            value = 'CMYK · ≥300 dpi'
            sub   = 'ISO Coated v2 (Bilderdruck) · 2 mm Beschnitt · 1,5 mm Abstand · Schriften in Pfade · keine Schnittmarken'
            tone  = 'normal'
        }
    )

    Send-Event @{ type = 'stats'; items = $stats }
    Send-Event @{
        type       = 'table'
        selectable = $true
        keyField   = 'Path'
        columns    = @(
            @{ field = 'Name';     header = 'Dateiname';   width = 280 }
            @{ field = 'Status';   header = 'Status';      width = 115 }
            @{ field = 'SizeText'; header = 'Größe';       width = 95; sortField = 'Bytes' }
            @{ field = 'Modified'; header = 'Geändert';    width = 130 }
            @{ field = 'Subdir';   header = 'Unterordner'; width = 0 }
        )
        rows       = $rows.ToArray()
    }
    Send-Progress 100 "$($pdfs.Count) PDF-Datei(en) gefunden."
}

try {
    $ctx = [System.IO.File]::ReadAllText($ContextFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $action = [string]$ctx.action
    $workingDir = [string]$ctx.workingDir
    $toolDir = [string]$ctx.toolDir
    $includeSub = ($ctx.params -and $ctx.params.PSObject.Properties['includeSubfolders'] -and $ctx.params.includeSubfolders -eq $true)

    switch ($action) {
        'ListPdfs' {
            Show-PdfList -WorkingDir $workingDir -ToolDir $toolDir -IncludeSubfolders $includeSub
        }
        'Convert' {
            $gs = Get-GhostscriptPath
            if (-not $gs) {
                throw 'Ghostscript (gswin64c.exe) wurde nicht gefunden. Bitte Ghostscript 64-Bit installieren.'
            }
            $profileName = if ($ctx.params -and $ctx.params.PSObject.Properties['profile']) { [string]$ctx.params.profile } else { '' }
            $profilePath = Join-Path (Join-Path $toolDir 'Profiles') $profileName
            if (-not $profileName -or -not (Test-Path -LiteralPath $profilePath -PathType Leaf)) {
                throw "Das gewählte ICC-Profil wurde nicht gefunden: $profilePath"
            }

            $files = @($ctx.selectedItems | ForEach-Object { [string]$_.key } | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -Unique)
            if ($files.Count -eq 0) {
                throw 'Keine PDF-Dateien ausgewählt.'
            }

            $outputDir = if ($ctx.params -and $ctx.params.PSObject.Properties['outputDir']) { ([string]$ctx.params.outputDir).Trim() } else { '' }
            if ([string]::IsNullOrWhiteSpace($outputDir)) { $outputDir = $workingDir }
            if (-not [System.IO.Directory]::Exists($outputDir)) {
                [void][System.IO.Directory]::CreateDirectory($outputDir)
            }
            $compression = if ($ctx.params -and $ctx.params.PSObject.Properties['compression'] -and $ctx.params.compression) { [string]$ctx.params.compression } else { 'lossless' }
            $dpiMode = if ($ctx.params -and $ctx.params.PSObject.Properties['dpiMode'] -and $ctx.params.dpiMode) { [string]$ctx.params.dpiMode } else { 'keep' }
            $dpiLabel = if ($dpiMode -eq 'keep') { 'Original-DPI' } else { "$dpiMode dpi" }

            Send-Log "Starte CMYK-Konvertierung für $($files.Count) Datei(en) | Profil: '$profileName' | Komprimierung: $compression | Auflösung: $dpiLabel | Ziel: '$outputDir'" 'info'
            $ok = 0; $err = 0; $idx = 0
            foreach ($f in $files) {
                $idx++
                $pct = [int][Math]::Round((($idx - 1) * 100.0) / $files.Count)
                Send-Progress $pct "Konvertiere ($idx/$($files.Count)): $(Split-Path $f -Leaf)"
                try {
                    $srcSize = (Get-Item -LiteralPath $f).Length
                    $out = Invoke-GhostscriptConversion -Ghostscript $gs -Source $f -OutputICC $profilePath -OutputDirectory $outputDir -Compression $compression -DpiMode $dpiMode
                    $outSize = (Get-Item -LiteralPath $out).Length
                    $ok++
                    Send-Log "Erstellt: $(Split-Path $out -Leaf) ($(Format-Bytes $srcSize) → $(Format-Bytes $outSize))" 'ok'
                } catch {
                    $err++
                    Send-Log $_.Exception.Message 'error'
                }
            }
            Send-Progress 100 "Konvertierung abgeschlossen ($ok OK, $err Fehler)."
            Send-Event @{ type = 'refresh' }
            Send-Event @{
                type  = 'message'
                level = $(if ($err -gt 0) { 'warn' } else { 'info' })
                title = 'PDF2CMYK – Ergebnis'
                text  = "Konvertierung abgeschlossen.`nErfolgreich: $ok`nFehler: $err"
            }
        }
        default {
            throw "Unbekannte Aktion: $action"
        }
    }
} catch {
    Send-Log $_.Exception.Message 'error'
    Send-Event @{ type = 'message'; level = 'error'; title = 'PDF2CMYK – Fehler'; text = $_.Exception.Message }
    exit 1
}
