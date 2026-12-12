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

function Resolve-CanvaCategoryAndCrop {
    param(
        [int]$WidthPx,
        [int]$HeightPx,
        [string]$SourcePath
    )
    $dpi = 300.0
    $bleedPx = [int][Math]::Round(2.0 / 25.4 * $dpi) # 24 px bei 300 dpi
    $wMm = $WidthPx * 25.4 / $dpi
    $hMm = $HeightPx * 25.4 / $dpi
    $tol = 3.0

    $category = ''
    $cropMode = 'all_sides'

    # 1. Offene DIN-A6-Klappkarte (214 x 152 mm ± 3 mm): rechte Hälfte ab Falz ohne 2 mm Beschnitt oben/rechts/unten
    if ([Math]::Abs($wMm - 214.0) -le $tol -and [Math]::Abs($hMm - 152.0) -le $tol) {
        $category = 'Grußkarte'
        $cropMode = 'klappkarte_right'
    } elseif (([Math]::Abs($wMm - 109.0) -le $tol -and [Math]::Abs($hMm - 152.0) -le $tol) -or
              ([Math]::Abs($wMm - 152.0) -le $tol -and [Math]::Abs($hMm - 109.0) -le $tol)) {
        $category = 'Grußkarte'
    } elseif (([Math]::Abs($wMm - 56.0) -le $tol -and [Math]::Abs($hMm - 152.0) -le $tol) -or
              ([Math]::Abs($wMm - 152.0) -le $tol -and [Math]::Abs($hMm - 56.0) -le $tol)) {
        $category = 'Lesezeichen'
    } elseif (([Math]::Abs($wMm - 59.0) -le $tol -and [Math]::Abs($hMm - 89.0) -le $tol) -or
              ([Math]::Abs($wMm - 89.0) -le $tol -and [Math]::Abs($hMm - 59.0) -le $tol) -or
              ([Math]::Abs($wMm - 46.0) -le $tol -and [Math]::Abs($hMm - 46.0) -le $tol)) {
        $category = 'Geschenkanhänger'
    }

    # Pfad-Fallback für Kategorie (z. B. Kunstdrucke oder Sonderformate)
    if (-not $category) {
        if ($SourcePath -match 'Gru.?karten|Grusskarten') { $category = 'Grußkarte' }
        elseif ($SourcePath -match 'Geschenkanh.?nger|Geschenanh.?nger') { $category = 'Geschenkanhänger' }
        elseif ($SourcePath -match 'Lesezeichen') { $category = 'Lesezeichen' }
        elseif ($SourcePath -match 'Kunstdruck') { $category = 'Kunstdruck' }
        else { $category = 'Unbekannt' }
    }

    if ($cropMode -eq 'klappkarte_right') {
        $x = [int][Math]::Floor($WidthPx / 2.0)
        $y = $bleedPx
        $w = ($WidthPx - $x) - $bleedPx
        $h = $HeightPx - (2 * $bleedPx)
    } else {
        $x = $bleedPx
        $y = $bleedPx
        $w = $WidthPx - (2 * $bleedPx)
        $h = $HeightPx - (2 * $bleedPx)
    }

    # Sicherheits-Check: nur zuschneiden, wenn w > 100 und h > 100
    $applyCrop = ($w -gt 100 -and $h -gt 100 -and $x -ge 0 -and $y -ge 0 -and ($x + $w) -le $WidthPx -and ($y + $h) -le $HeightPx)
    if (-not $applyCrop) {
        $x = 0; $y = 0; $w = $WidthPx; $h = $HeightPx
    }

    return [pscustomobject]@{
        Category  = $category
        CropMode  = if ($applyCrop) { $cropMode } else { 'none' }
        X         = $x
        Y         = $y
        W         = $w
        H         = $h
        WidthMm   = [Math]::Round($wMm, 1)
        HeightMm  = [Math]::Round($hMm, 1)
    }
}

function Resolve-CanvaTargetDir {
    param(
        [string]$Category,
        [string]$SourcePath,
        [string]$TargetMode = 'auto',
        [string]$OverrideOutputDir = ''
    )
    if (-not [string]::IsNullOrWhiteSpace($OverrideOutputDir)) {
        $dir = $OverrideOutputDir.Trim()
    } elseif ($TargetMode -eq 'alongside') {
        $dir = [System.IO.Path]::GetDirectoryName($SourcePath)
    } else {
        $dir = switch ($Category) {
            'Grußkarte'        { 'C:\Users\carme\Desktop\Bildbearbeitung\0 print 24 Vorlagen\Grußkarten\canva png (Karte ganz fertig)' }
            'Geschenkanhänger' { 'C:\Users\carme\Desktop\Bildbearbeitung\0 print 24 Vorlagen\Geschenkanhänger\canva png ganz fertig' }
            'Lesezeichen'      { 'C:\Users\carme\Desktop\Bildbearbeitung\0 print 24 Vorlagen\Lesezeichen 52x148\canva png ganz fertig' }
            'Kunstdruck'       { 'C:\Users\carme\Desktop\Bildbearbeitung\0 print 24 Vorlagen\Kunstdrucke' }
            default            { [System.IO.Path]::GetDirectoryName($SourcePath) }
        }
    }

    # Sicherheitsregel: Niemals in <projekt_ordner>\Mockups\<Kategorie>\ schreiben!
    if ($dir -match '(?i)\\Mockups(\\|$)') {
        throw "Sicherheitsabbruch: Zielordner liegt im geschützten Mockups-Bereich: $dir"
    }
    return $dir
}

function Get-UniquePngOutputPath {
    param([string]$Directory, [string]$SourcePath)
    $base = [System.IO.Path]::GetFileNameWithoutExtension($SourcePath)
    # Sauberer Motivname ohne trailing _CMYK / _CMYK_YYYYMMDD_HHMMSS
    $cleanBase = $base -replace '(?i)_CMYK(_\d{8}_\d{6})?$', ''
    if ([string]::IsNullOrWhiteSpace($cleanBase)) { $cleanBase = $base }

    $candidate = Join-Path $Directory ($cleanBase + '.png')
    if (-not (Test-Path -LiteralPath $candidate)) { return $candidate }

    $n = 2
    while ($true) {
        $candN = Join-Path $Directory ("${cleanBase}_${n}.png")
        if (-not (Test-Path -LiteralPath $candN)) { return $candN }
        $n++
    }
}

function Export-CanvaMotifPng {
    param(
        [string]$Ghostscript,
        [string]$Source,
        [string]$ToolDir,
        [string]$TargetMode = 'auto',
        [string]$OverrideOutputDir = ''
    )
    Add-Type -AssemblyName System.Drawing

    $cmykIcc = Join-Path (Join-Path $ToolDir 'Profiles') 'ISOcoated_v2_eci.icc'
    $hasIcc = (Test-Path -LiteralPath $cmykIcc -PathType Leaf)
    $tmpPng = Join-Path ([System.IO.Path]::GetTempPath()) ('ctools_ccanva_' + [Guid]::NewGuid().ToString('N') + '.png')

    try {
        $readAllow = if ($hasIcc) { $Source + ';' + $cmykIcc } else { $Source }
        $gsArgs = New-Object 'System.Collections.Generic.List[string]'
        foreach ($a in @(
            '-dSAFER',
            ('--permit-file-read=' + $readAllow),
            ('--permit-file-write=' + $tmpPng),
            '-dBATCH',
            '-dNOPAUSE',
            '-dNOPROMPT',
            '-sDEVICE=png16m',
            '-r300',
            '-dFirstPage=1',
            '-dLastPage=1',
            '-dTextAlphaBits=4',
            '-dGraphicsAlphaBits=4',
            '-dRenderIntent=1',
            '-dBlackPtComp=1'
        )) { [void]$gsArgs.Add($a) }
        if ($hasIcc) {
            [void]$gsArgs.Add('-sDefaultCMYKProfile=' + $cmykIcc)
        }
        [void]$gsArgs.Add('-sOutputFile=' + $tmpPng)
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

        if ($process.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $tmpPng) -or (Get-Item -LiteralPath $tmpPng).Length -eq 0) {
            $details = ($stderr + "`r`n" + $stdout).Trim()
            if ($details.Length -gt 1000) { $details = $details.Substring($details.Length - 1000) }
            throw "Ghostscript PNG-Render fehlgeschlagen bei '$Source': $details"
        }

        $srcBmp = $null
        $cropBmp = $null
        $gfx = $null
        try {
            $srcBmp = New-Object System.Drawing.Bitmap($tmpPng)
            $info = Resolve-CanvaCategoryAndCrop -WidthPx $srcBmp.Width -HeightPx $srcBmp.Height -SourcePath $Source
            $targetDir = Resolve-CanvaTargetDir -Category $info.Category -SourcePath $Source -TargetMode $TargetMode -OverrideOutputDir $OverrideOutputDir
            if (-not [System.IO.Directory]::Exists($targetDir)) {
                [void][System.IO.Directory]::CreateDirectory($targetDir)
            }
            $outPng = Get-UniquePngOutputPath -Directory $targetDir -SourcePath $Source

            $cropBmp = New-Object System.Drawing.Bitmap($info.W, $info.H, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
            $cropBmp.SetResolution(300, 300)
            $gfx = [System.Drawing.Graphics]::FromImage($cropBmp)
            $gfx.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
            $gfx.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
            $srcRect = New-Object System.Drawing.Rectangle($info.X, $info.Y, $info.W, $info.H)
            $dstRect = New-Object System.Drawing.Rectangle(0, 0, $info.W, $info.H)
            $gfx.DrawImage($srcBmp, $dstRect, $srcRect, [System.Drawing.GraphicsUnit]::Pixel)
            $cropBmp.Save($outPng, [System.Drawing.Imaging.ImageFormat]::Png)

            return [pscustomobject]@{
                OutputPath = $outPng
                Category   = $info.Category
                CropMode   = $info.CropMode
                WidthPx    = $info.W
                HeightPx   = $info.H
                SourceMm   = "$($info.WidthMm)x$($info.HeightMm) mm"
            }
        } finally {
            if ($null -ne $gfx) { $gfx.Dispose() }
            if ($null -ne $cropBmp) { $cropBmp.Dispose() }
            if ($null -ne $srcBmp) { $srcBmp.Dispose() }
        }
    } finally {
        if (Test-Path -LiteralPath $tmpPng) { Remove-Item -LiteralPath $tmpPng -Force -ErrorAction SilentlyContinue }
    }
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
            $alsoPng = ($ctx.params -and $ctx.params.PSObject.Properties['alsoExportCanvaPng'] -and $ctx.params.alsoExportCanvaPng -eq $true)
            $canvaMode = if ($ctx.params -and $ctx.params.PSObject.Properties['canvaTargetMode'] -and $ctx.params.canvaTargetMode) { [string]$ctx.params.canvaTargetMode } else { 'auto' }

            Send-Log "Starte CMYK-Konvertierung für $($files.Count) Datei(en) | Profil: '$profileName' | Komprimierung: $compression | Auflösung: $dpiLabel | Ziel: '$outputDir'$(if ($alsoPng) { " | + cCanva-PNG ($canvaMode)" })" 'info'
            $ok = 0; $err = 0; $pngOk = 0; $idx = 0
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

                    if ($alsoPng) {
                        try {
                            $pngRes = Export-CanvaMotifPng -Ghostscript $gs -Source $f -ToolDir $toolDir -TargetMode $canvaMode
                            $pngOk++
                            Send-Log "cCanva-PNG ($($pngRes.Category), $($pngRes.WidthPx)x$($pngRes.HeightPx) px): $($pngRes.OutputPath)" 'ok'
                        } catch {
                            $err++
                            Send-Log "cCanva-PNG Fehler bei '$(Split-Path $f -Leaf)': $($_.Exception.Message)" 'error'
                        }
                    }
                } catch {
                    $err++
                    Send-Log $_.Exception.Message 'error'
                }
            }
            Send-Progress 100 "Konvertierung abgeschlossen ($ok CMYK OK$(if ($alsoPng) { ", $pngOk cCanva-PNG OK" }), $err Fehler)."
            Send-Event @{ type = 'refresh' }
            $msgText = "Konvertierung abgeschlossen.`nCMYK erfolgreich: $ok"
            if ($alsoPng) { $msgText += "`ncCanva-PNGs erstellt: $pngOk" }
            $msgText += "`nFehler: $err"
            Send-Event @{
                type  = 'message'
                level = $(if ($err -gt 0) { 'warn' } else { 'info' })
                title = 'PDF2CMYK – Ergebnis'
                text  = $msgText
            }
        }
        'ExportCanvaPng' {
            $gs = Get-GhostscriptPath
            if (-not $gs) {
                throw 'Ghostscript (gswin64c.exe) wurde nicht gefunden. Bitte Ghostscript 64-Bit installieren.'
            }
            $files = @($ctx.selectedItems | ForEach-Object { [string]$_.key } | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -Unique)
            if ($files.Count -eq 0) {
                throw 'Keine PDF-Dateien ausgewählt.'
            }
            $canvaMode = if ($ctx.params -and $ctx.params.PSObject.Properties['canvaTargetMode'] -and $ctx.params.canvaTargetMode) { [string]$ctx.params.canvaTargetMode } else { 'auto' }
            $overrideDir = if ($ctx.params -and $ctx.params.PSObject.Properties['canvaOverrideDir']) { [string]$ctx.params.canvaOverrideDir } else { '' }

            Send-Log "Starte cCanva-Motiv-PNG-Export für $($files.Count) PDF(s) | Zielmodus: $canvaMode" 'info'
            $ok = 0; $err = 0; $idx = 0
            foreach ($f in $files) {
                $idx++
                $pct = [int][Math]::Round((($idx - 1) * 100.0) / $files.Count)
                Send-Progress $pct "Exportiere cCanva-PNG ($idx/$($files.Count)): $(Split-Path $f -Leaf)"
                try {
                    $pngRes = Export-CanvaMotifPng -Ghostscript $gs -Source $f -ToolDir $toolDir -TargetMode $canvaMode -OverrideOutputDir $overrideDir
                    $ok++
                    Send-Log "cCanva-PNG ($($pngRes.Category), $($pngRes.SourceMm) → $($pngRes.WidthPx)x$($pngRes.HeightPx) px): $($pngRes.OutputPath)" 'ok'
                } catch {
                    $err++
                    Send-Log $_.Exception.Message 'error'
                }
            }
            Send-Progress 100 "cCanva-PNG-Export abgeschlossen ($ok OK, $err Fehler)."
            Send-Event @{
                type  = 'message'
                level = $(if ($err -gt 0) { 'warn' } else { 'info' })
                title = 'cCanva Motiv-PNG – Ergebnis'
                text  = "cCanva-PNG-Export abgeschlossen.`nErfolgreich: $ok`nFehler: $err"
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
