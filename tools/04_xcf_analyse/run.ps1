#requires -Version 5.1
<#
ctools Modul: XCF-Analyse & verlustfreie Gzip-Komprimierung
Liest XCF-Binärheader (inkl. Farbtiefe, Kompression, Ebenenanzahl, unsichtbare & übergroße Ebenen)
direkt ohne GIMP-Start aus, liefert verständliche Handlungsempfehlungen (inkl. ★ print24 Bezug)
und komprimiert/entpackt .xcf <-> .xcf.gz mit SHA-256-Verifizierung.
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
    [Console]::Out.WriteLine(($Payload | ConvertTo-Json -Depth 10 -Compress))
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
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Read-UInt32BE {
    param([byte[]]$b, [int]$off)
    return ([uint32]$b[$off] -shl 24) -bor ([uint32]$b[$off + 1] -shl 16) -bor ([uint32]$b[$off + 2] -shl 8) -bor [uint32]$b[$off + 3]
}

function Read-UInt64BE {
    param([byte[]]$b, [int]$off)
    [uint64]$hi = Read-UInt32BE $b $off
    [uint64]$lo = Read-UInt32BE $b ($off + 4)
    return ($hi -shl 32) -bor $lo
}

function Read-ExactBytes {
    param([System.IO.Stream]$Stream, [int]$Count)
    $buf = New-Object byte[] $Count
    $readTotal = 0
    while ($readTotal -lt $Count) {
        $n = $Stream.Read($buf, $readTotal, $Count - $readTotal)
        if ($n -le 0) { break }
        $readTotal += $n
    }
    return [pscustomobject]@{ Bytes = $buf; Count = $readTotal }
}

function Get-Print24FormatHint {
    param([int]$WidthPx, [int]$HeightPx)
    if ($WidthPx -le 0 -or $HeightPx -le 0) { return '' }
    $wMm = [Math]::Round($WidthPx * 25.4 / 300.0, 1)
    $hMm = [Math]::Round($HeightPx * 25.4 / 300.0, 1)
    $longSide  = [Math]::Max($wMm, $hMm)
    $shortSide = [Math]::Min($wMm, $hMm)

    $match = ''
    if ([Math]::Abs($longSide - 214) -le 2.5 -and [Math]::Abs($shortSide - 152) -le 2.5) {
        $match = ' (passt exakt zu ★ print24 Klappkarte A6 offen inkl. 2 mm Beschnitt)'
    } elseif ([Math]::Abs($longSide - 89) -le 2.0 -and [Math]::Abs($shortSide - 59) -le 2.0) {
        $match = ' (passt exakt zu ★ print24 Geschenkanhänger 85×55 mm inkl. 2 mm Beschnitt)'
    } elseif ([Math]::Abs($longSide - 46) -le 2.0 -and [Math]::Abs($shortSide - 46) -le 2.0) {
        $match = ' (passt exakt zu ★ print24 Geschenkanhänger Ø 42 mm inkl. 2 mm Beschnitt)'
    }
    return "$wMm × $hMm mm bei 300 dpi$match"
}

function Inspect-XcfFile {
    param([System.IO.FileInfo]$File)

    $isGz = $File.Name.EndsWith('.xcf.gz', [System.StringComparison]::OrdinalIgnoreCase)
    $w = 0; $h = 0; $verNum = 0
    $precCode = 150; $precText = '8-bit'; $is32Bit = $false; $is16Bit = $false
    $compCode = -1; $compText = if ($isGz) { 'Gzip (.xcf.gz)' } else { 'unbekannt' }
    $layerCount = -1; $hiddenLayers = 0; $oversizedLayers = 0; $maxLayerW = 0; $maxLayerH = 0

    try {
        $fs = [System.IO.File]::Open($File.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $stream = if ($isGz) { New-Object System.IO.Compression.GZipStream($fs, [System.IO.Compression.CompressionMode]::Decompress, $true) } else { $fs }
            try {
                # Header + Image-Properties einlesen (bis 64 KB reicht für nahezu alle XCF-Header)
                $res = Read-ExactBytes -Stream $stream -Count 65536
                $hdr = $res.Bytes; $n = $res.Count
                if ($n -ge 26) {
                    $magic = [System.Text.Encoding]::ASCII.GetString($hdr, 0, 13)
                    if ($magic.StartsWith('gimp xcf')) {
                        if ($magic -match 'v(\d{3})') { $verNum = [int]$Matches[1] }
                        $w = [int](Read-UInt32BE $hdr 14)
                        $h = [int](Read-UInt32BE $hdr 18)
                        $off = 26
                        if ($verNum -ge 4 -and $n -ge 30) {
                            $precCode = [int](Read-UInt32BE $hdr 26)
                            $off = 30
                            switch ($precCode) {
                                100 { $precText = '8-bit linear' }
                                150 { $precText = '8-bit gamma' }
                                200 { $precText = '16-bit int'; $is16Bit = $true }
                                250 { $precText = '16-bit int'; $is16Bit = $true }
                                300 { $precText = '32-bit int'; $is32Bit = $true }
                                350 { $precText = '32-bit int'; $is32Bit = $true }
                                500 { $precText = '16-bit float'; $is16Bit = $true }
                                550 { $precText = '16-bit float'; $is16Bit = $true }
                                600 { $precText = '32-bit float'; $is32Bit = $true }
                                650 { $precText = '32-bit float'; $is32Bit = $true }
                                700 { $precText = '64-bit float'; $is32Bit = $true }
                                750 { $precText = '64-bit float'; $is32Bit = $true }
                                default { $precText = "Code $precCode" }
                            }
                        } else {
                            $precText = '8-bit'
                        }

                        # Image-Properties bis PROP_END (0)
                        while (($off + 8) -le $n) {
                            $pType = [int](Read-UInt32BE $hdr $off)
                            $pLen  = [int](Read-UInt32BE $hdr ($off + 4))
                            $off += 8
                            if ($pType -eq 0) { break }
                            if ($pType -eq 17 -and $pLen -ge 1 -and $off -lt $n) {
                                $compCode = [int]$hdr[$off]
                                if (-not $isGz) {
                                    $compText = switch ($compCode) { 0 { 'Keine' }; 1 { 'RLE' }; 2 { 'zlib' }; default { "($compCode)" } }
                                }
                            }
                            if ($pLen -lt 0 -or ($off + $pLen) -gt $n) { break }
                            $off += $pLen
                        }

                        # Ebenen-Pointer auslesen (bei unkomprimiertem .xcf direkt per Seek -> < 1 ms!)
                        if (-not $isGz) {
                            $ptrSize = if ($verNum -ge 11) { 8 } else { 4 }
                            $layerOffsets = New-Object 'System.Collections.Generic.List[long]'
                            while (($off + $ptrSize) -le $n) {
                                $ptr = if ($ptrSize -eq 8) { [long](Read-UInt64BE $hdr $off) } else { [long](Read-UInt32BE $hdr $off) }
                                $off += $ptrSize
                                if ($ptr -eq 0) { break }
                                if ($ptr -gt 0 -and $ptr -lt $File.Length) { [void]$layerOffsets.Add($ptr) }
                                if ($layerOffsets.Count -ge 200) { break }
                            }
                            $layerCount = $layerOffsets.Count
                            $canvasArea = [double][Math]::Max(1, ([long]$w * [long]$h))
                            foreach ($lOff in $layerOffsets) {
                                try {
                                    [void]$fs.Seek($lOff, [System.IO.SeekOrigin]::Begin)
                                    $lRes = Read-ExactBytes -Stream $fs -Count 512
                                    if ($lRes.Count -ge 16) {
                                        $lb = $lRes.Bytes
                                        $lw = [int](Read-UInt32BE $lb 0)
                                        $lh = [int](Read-UInt32BE $lb 4)
                                        $nameLen = [int](Read-UInt32BE $lb 12)
                                        if ($lw -gt $maxLayerW) { $maxLayerW = $lw }
                                        if ($lh -gt $maxLayerH) { $maxLayerH = $lh }
                                        if (([double]$lw * [double]$lh) -gt ($canvasArea * 1.5)) {
                                            $oversizedLayers++
                                        }
                                        # Layer-Properties nach dem Namen prüfen (PROP_VISIBLE = 8)
                                        $lo = 16 + $nameLen
                                        while (($lo + 8) -le $lRes.Count) {
                                            $lt = [int](Read-UInt32BE $lb $lo)
                                            $ll = [int](Read-UInt32BE $lb ($lo + 4))
                                            $lo += 8
                                            if ($lt -eq 0) { break }
                                            if ($lt -eq 8 -and $ll -ge 4 -and ($lo + 4) -le $lRes.Count) {
                                                $vis = [int](Read-UInt32BE $lb $lo)
                                                if ($vis -eq 0) { $hiddenLayers++ }
                                            }
                                            if ($ll -lt 0 -or ($lo + $ll) -gt $lRes.Count) { break }
                                            $lo += $ll
                                        }
                                    }
                                } catch {}
                            }
                        }
                    }
                }
            } finally {
                if ($isGz -and $null -ne $stream) { $stream.Dispose() }
            }
        } finally {
            $fs.Dispose()
        }
    } catch {}

    # --- Bewertung & verständliche Handlungsempfehlungen ---
    $detailItems = New-Object 'System.Collections.Generic.List[object]'
    $badges = New-Object 'System.Collections.Generic.List[string]'
    $rowTone = ''

    # 1. Farbtiefe
    if ($is32Bit) {
        [void]$badges.Add('❗ 32-Bit')
        $rowTone = 'warn'
        $detailItems.Add(@{
            label   = 'Farbtiefe'
            value   = "$precText"
            tone    = 'danger'
            explain = "32-Bit ($precText) ist für Grafik- und Druckvorlagen deutlich überdimensioniert und deutet meist auf ein Versehen hin. Für Master-Vorlagen in GIMP ist 16-Bit Ganzzahl (Integer) die ideale Wahl: volle Farbpräzision ohne Tonwertabrisse bei deutlich kleinerer Datei. Erst im letzten Schritt beim Export für die Druckerei (★ print24) sollte auf 8-Bit heruntergerechnet werden. Tipp in GIMP: Bild → Genauigkeit → 16-Bit-Ganzzahl."
        })
    } elseif ($is16Bit) {
        $detailItems.Add(@{
            label   = 'Farbtiefe'
            value   = "$precText"
            tone    = 'ok'
            explain = "Optimal für Master-Vorlagen in GIMP! 16-Bit Ganzzahl bietet genug Reserven für sanfte Farbverläufe und Nachbearbeitungen bei überschaubarer Dateigröße. Erst im letzten Export-Schritt für die Druckerei (★ print24) auf 8-Bit herunterrechnen."
        })
    } else {
        $detailItems.Add(@{
            label   = 'Farbtiefe'
            value   = "$precText"
            tone    = 'normal'
            explain = "Kompakt und direkt passend für den finalen Druck (★ print24) sowie Web/Etsy. Für einfache oder bereits fertige Dateien völlig in Ordnung – bei neuen, aufwendigen Master-Vorlagen mit feinen Farbverläufen empfiehlt sich in GIMP jedoch 16-Bit Ganzzahl als Arbeitsformat (und erst beim finalen Export auf 8-Bit umstellen)."
        })
    }

    # 2. Übergroße / versteckte Ebenen
    $mp = ([double]$w * [double]$h) / 1000000.0
    $mbPerMp = if ($mp -gt 0.001) { ($File.Length / 1MB) / $mp } else { 0 }
    if ($oversizedLayers -gt 0) {
        [void]$badges.Add("⚠ $oversizedLayers übergroße Ebene(n)")
        if (-not $rowTone) { $rowTone = 'junction' }
        $detailItems.Add(@{
            label   = 'Übergroße Ebenen'
            value   = "$oversizedLayers Ebene(n) > Leinwand"
            tone    = 'warn'
            explain = "Die Leinwand ist nur ${w}×${h} px groß, aber mindestens eine Ebene ist bis zu ${maxLayerW}×${maxLayerH} px groß! In GIMP unter 'Bild → Auf Leinwandgröße zuschneiden' wird dieser unsichtbare Überstand entfernt und spart oft massiv Speicherplatz."
        })
    } elseif ($mbPerMp -gt 25 -and $File.Length -gt 2MB) {
        [void]$badges.Add('⚠ Sehr groß für Auflösung')
        if (-not $rowTone) { $rowTone = 'junction' }
        $detailItems.Add(@{
            label   = 'Größen-Verhältnis'
            value   = "$(Format-Bytes $File.Length) bei ${w}×${h} px"
            tone    = 'warn'
            explain = "Die Datei ist im Verhältnis zu ihren Bildmaßen (${w}×${h} px) auffällig groß. Häufige Ursachen sind sehr viele Ebenen, Ebenenmasken oder unbeschnittene Überstände."
        })
    }

    if ($hiddenLayers -ge 2) {
        [void]$badges.Add("⚠ $hiddenLayers ausgeblendet")
        $detailItems.Add(@{
            label   = 'Ausgeblendete Ebenen'
            value   = "$hiddenLayers von $layerCount unsichtbar"
            tone    = 'warn'
            explain = "Es sind $hiddenLayers ausgeblendete (unsichtbare) Ebenen gespeichert. Falls es sich um alte Entwürfe handelt, spart das Löschen in GIMP spürbar Platz."
        })
    } elseif ($layerCount -ge 0) {
        $detailItems.Add(@{
            label   = 'Ebenen'
            value   = "$layerCount Ebene(n)"
            tone    = 'ok'
            explain = if ($hiddenLayers -eq 1) { "1 Ebene ist ausgeblendet, sonst alles unauffällig." } else { "Keine auffälligen Ebenen-Übergrößen gefunden." }
        })
    }

    # 3. Kompression
    if ($isGz) {
        $detailItems.Add(@{
            label   = 'Kompression'
            value   = 'Gzip (.xcf.gz)'
            tone    = 'ok'
            explain = 'Bereits 100 % verlustfrei komprimiert. GIMP öffnet und speichert diese Datei nativ.'
        })
    } elseif ($compCode -eq 0) {
        [void]$badges.Add('❗ Unkomprimiert')
        $rowTone = 'warn'
        $detailItems.Add(@{
            label   = 'Kompression'
            value   = 'Keine (unkomprimiert)'
            tone    = 'danger'
            explain = 'Diese XCF-Datei ist komplett unkomprimiert! Eine verlustfreie Komprimierung nach .xcf.gz spart hier enorm viel Speicherplatz.'
        })
    } else {
        $detailItems.Add(@{
            label   = 'Kompression'
            value   = "Intern $compText (.xcf)"
            tone    = 'normal'
            explain = 'Standard-RLE-Kompression von GIMP. Mit dem Button unten lässt sich die Datei 100 % verlustfrei als .xcf.gz speichern (spart typischerweise 25–35 % Speicherplatz, GIMP öffnet sie direkt).'
        })
    }

    # 4. ★ print24 Druckmaß-Check
    $p24Hint = Get-Print24FormatHint -WidthPx $w -HeightPx $h
    if ($p24Hint) {
        $detailItems.Add(@{
            label   = '★ print24 Maß'
            value   = "${w}×${h} px"
            tone    = 'normal'
            explain = $p24Hint
        })
    }

    $rating = if ($badges.Count -gt 0) { $badges -join ' · ' } elseif ($isGz) { '✓ Komprimiert' } else { '✓ OK (komprimierbar)' }

    # Einzel-Aktionen direkt im rechten Infofenster
    $actions = New-Object 'System.Collections.Generic.List[object]'
    $actions.Add(@{ label = 'In GIMP öffnen'; type = 'openFile' })
    if ($isGz) {
        $actions.Add(@{ label = 'Entpacken (.xcf)'; action = 'DecompressBatch'; style = 'accent'; confirm = "Diese Datei wieder nach .xcf entpacken?`n$($File.Name)" })
    } else {
        $actions.Add(@{ label = 'Komprimieren (.xcf.gz)'; action = 'CompressBatch'; style = 'primary'; confirm = "Diese Datei 100 % verlustfrei als .xcf.gz komprimieren?`n$($File.Name)" })
    }

    return [pscustomobject]@{
        Path       = $File.FullName
        Name       = $File.Name
        Bytes      = [long]$File.Length
        SizeText   = Format-Bytes $File.Length
        DimText    = if ($w -gt 0) { "${w}×${h}" } else { '–' }
        Precision  = $precText
        CompText   = $compText
        LayersText = if ($layerCount -ge 0) { if ($hiddenLayers -gt 0) { "$layerCount ($hiddenLayers aus)" } else { "$layerCount" } } else { '–' }
        LayerNum   = $layerCount
        Rating     = $rating
        IsGz       = $isGz
        Is32Bit    = $is32Bit
        HasWarning = ($badges.Count -gt 0)
        RowTone    = $rowTone
        Details    = @{
            title   = $File.Name
            items   = $detailItems.ToArray()
            actions = $actions.ToArray()
        }
    }
}

function Convert-XcfToGz {
    param([string]$SourcePath, [bool]$DeleteOriginal, [string]$Prefix = '')
    if (-not $SourcePath.EndsWith('.xcf', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Übersprungen (keine .xcf-Datei): $SourcePath"
    }
    $targetPath = $SourcePath + '.gz'
    if (Test-Path -LiteralPath $targetPath) {
        throw "Zieldatei existiert bereits und wird nicht überschrieben: $targetPath"
    }

    $origLen = (Get-Item -LiteralPath $SourcePath).Length
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Send-Log "$Prefix Komprimiere $(Split-Path $SourcePath -Leaf) ($(Format-Bytes $origLen))…" 'info'

    $shaOrig = [System.Security.Cryptography.SHA256]::Create()
    $inFs = $null; $outFs = $null; $gz = $null
    try {
        $inFs = [System.IO.File]::OpenRead($SourcePath)
        $outFs = [System.IO.File]::Open($targetPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $gz = New-Object System.IO.Compression.GZipStream($outFs, [System.IO.Compression.CompressionLevel]::Optimal, $true)
        $buf = New-Object byte[] (1024 * 1024)
        while (($r = $inFs.Read($buf, 0, $buf.Length)) -gt 0) {
            [void]$shaOrig.TransformBlock($buf, 0, $r, $buf, 0)
            $gz.Write($buf, 0, $r)
        }
        [void]$shaOrig.TransformFinalBlock([byte[]]@(), 0, 0)
        $gz.Flush()
    } catch {
        if ($null -ne $gz) { try { $gz.Dispose() } catch {} }
        if ($null -ne $outFs) { try { $outFs.Dispose() } catch {} }
        if (Test-Path -LiteralPath $targetPath) { Remove-Item -LiteralPath $targetPath -Force -ErrorAction SilentlyContinue }
        throw
    } finally {
        if ($null -ne $gz) { $gz.Dispose() }
        if ($null -ne $outFs) { $outFs.Dispose() }
        if ($null -ne $inFs) { $inFs.Dispose() }
    }
    $origHash = [System.BitConverter]::ToString($shaOrig.Hash).Replace('-', '')
    $shaOrig.Dispose()

    # Verbindliche SHA-256-Gegenprüfung durch Dekomprimieren im Stream
    $shaCheck = [System.Security.Cryptography.SHA256]::Create()
    $vFs = $null; $vGz = $null
    try {
        $vFs = [System.IO.File]::OpenRead($targetPath)
        $vGz = New-Object System.IO.Compression.GZipStream($vFs, [System.IO.Compression.CompressionMode]::Decompress)
        $buf2 = New-Object byte[] (1024 * 1024)
        while (($r = $vGz.Read($buf2, 0, $buf2.Length)) -gt 0) {
            [void]$shaCheck.TransformBlock($buf2, 0, $r, $buf2, 0)
        }
        [void]$shaCheck.TransformFinalBlock([byte[]]@(), 0, 0)
    } finally {
        if ($null -ne $vGz) { $vGz.Dispose() }
        if ($null -ne $vFs) { $vFs.Dispose() }
    }
    $checkHash = [System.BitConverter]::ToString($shaCheck.Hash).Replace('-', '')
    $shaCheck.Dispose()

    if ($origHash -ne $checkHash) {
        Remove-Item -LiteralPath $targetPath -Force -ErrorAction SilentlyContinue
        throw "SHA-256-Prüfung fehlgeschlagen für '$SourcePath' – .xcf.gz wurde verworfen, Original unberührt!"
    }

    $newLen = (Get-Item -LiteralPath $targetPath).Length
    $savedPct = if ($origLen -gt 0) { [Math]::Round((1.0 - ($newLen / [double]$origLen)) * 100.0, 1) } else { 0 }
    $sw.Stop()

    if ($DeleteOriginal) {
        Remove-Item -LiteralPath $SourcePath -Force
    }
    Send-Log "$Prefix OK (SHA-256 ✓): $(Split-Path $targetPath -Leaf) | $(Format-Bytes $origLen) → $(Format-Bytes $newLen) (-$savedPct %) in $([Math]::Round($sw.Elapsed.TotalSeconds, 1)) s" 'ok'
    return [pscustomobject]@{ SavedBytes = ($origLen - $newLen) }
}

function Convert-GzToXcf {
    param([string]$SourcePath, [bool]$DeleteOriginal, [string]$Prefix = '')
    if (-not $SourcePath.EndsWith('.xcf.gz', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Übersprungen (keine .xcf.gz-Datei): $SourcePath"
    }
    $targetPath = $SourcePath.Substring(0, $SourcePath.Length - 3)
    if (Test-Path -LiteralPath $targetPath) {
        throw "Zieldatei existiert bereits und wird nicht überschrieben: $targetPath"
    }

    Send-Log "$Prefix Entpacke $(Split-Path $SourcePath -Leaf)…" 'info'
    $inFs = $null; $gz = $null; $outFs = $null
    try {
        $inFs = [System.IO.File]::OpenRead($SourcePath)
        $gz = New-Object System.IO.Compression.GZipStream($inFs, [System.IO.Compression.CompressionMode]::Decompress)
        $outFs = [System.IO.File]::Open($targetPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $gz.CopyTo($outFs)
        $outFs.Flush()
    } catch {
        if ($null -ne $outFs) { try { $outFs.Dispose() } catch {} }
        if (Test-Path -LiteralPath $targetPath) { Remove-Item -LiteralPath $targetPath -Force -ErrorAction SilentlyContinue }
        throw
    } finally {
        if ($null -ne $outFs) { $outFs.Dispose() }
        if ($null -ne $gz) { $gz.Dispose() }
        if ($null -ne $inFs) { $inFs.Dispose() }
    }

    if ($DeleteOriginal) { Remove-Item -LiteralPath $SourcePath -Force }
    Send-Log "$Prefix Entpackt: $(Split-Path $targetPath -Leaf) ($(Format-Bytes (Get-Item -LiteralPath $targetPath).Length))" 'ok'
}

try {
    $ctx = [System.IO.File]::ReadAllText($ContextFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $action = [string]$ctx.action
    $workingDir = [string]$ctx.workingDir
    $includeSub = ($ctx.params -and $ctx.params.PSObject.Properties['includeSubfolders'] -and $ctx.params.includeSubfolders -eq $true)
    $deleteOrig = ($ctx.params -and $ctx.params.PSObject.Properties['deleteOriginal'] -and $ctx.params.deleteOriginal -eq $true)

    switch ($action) {
        'ScanXcf' {
            Send-Progress -1 "Scanne XCF-Dateien in $workingDir…"
            $files = @(
                if ($includeSub) {
                    Get-ChildItem -LiteralPath $workingDir -File -Recurse -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -match '\.xcf(\.gz)?$' }
                } else {
                    Get-ChildItem -LiteralPath $workingDir -File -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -match '\.xcf(\.gz)?$' }
                }
            )

            $analyzed = New-Object 'System.Collections.Generic.List[object]'
            [long]$totalBytes = 0
            [int]$count32 = 0
            [int]$countWarn = 0
            [int]$countGz = 0

            $idx = 0
            foreach ($f in $files) {
                $idx++
                if ($idx % 10 -eq 0 -or $idx -eq $files.Count) {
                    $pct = [int][Math]::Round(($idx * 100.0) / [Math]::Max(1, $files.Count))
                    Send-Progress $pct "Analysiere XCF ($idx/$($files.Count)): $($f.Name)"
                }
                $info = Inspect-XcfFile -File $f
                $analyzed.Add($info)
                $totalBytes += $info.Bytes
                if ($info.Is32Bit) { $count32++ }
                if ($info.HasWarning) { $countWarn++ }
                if ($info.IsGz) { $countGz++ }
            }

            $rows = New-Object 'System.Collections.Generic.List[object]'
            foreach ($a in ($analyzed | Sort-Object Bytes -Descending)) {
                $rows.Add(@{
                    Path       = $a.Path
                    Name       = $a.Name
                    Bytes      = [long]$a.Bytes
                    SizeText   = $a.SizeText
                    DimText    = $a.DimText
                    Precision  = $a.Precision
                    LayersText = $a.LayersText
                    LayerNum   = $a.LayerNum
                    CompText   = $a.CompText
                    Rating     = $a.Rating
                    _rowTone   = $a.RowTone
                    _checked   = (-not $a.IsGz)
                    _details   = $a.Details
                })
            }

            $stats = @(
                @{
                    label = 'Gefundene XCF-Dateien'
                    value = "$($files.Count) ($(Format-Bytes $totalBytes))"
                    sub   = "$countGz bereits als .xcf.gz"
                    tone  = 'normal'
                }
                @{
                    label = 'Auffälligkeiten'
                    value = "$countWarn Datei(en)"
                    sub   = if ($count32 -gt 0) { "Davon $count32× 32-Bit! (Zeile anklicken für Details)" } else { 'Zeile anklicken für Diagnose & Tipps' }
                    tone  = if ($count32 -gt 0) { 'danger' } elseif ($countWarn -gt 0) { 'warn' } else { 'ok' }
                }
            )

            Send-Event @{ type = 'stats'; items = $stats }
            Send-Event @{
                type       = 'table'
                selectable = $true
                keyField   = 'Path'
                columns    = @(
                    @{ field = 'Name';       header = 'XCF-Datei';   width = 230 }
                    @{ field = 'SizeText';   header = 'Größe';       width = 85;  sortField = 'Bytes' }
                    @{ field = 'DimText';    header = 'Maße (px)';   width = 95 }
                    @{ field = 'Precision';  header = 'Farbtiefe';   width = 95 }
                    @{ field = 'LayersText'; header = 'Ebenen';      width = 80;  sortField = 'LayerNum' }
                    @{ field = 'CompText';   header = 'Kompr.';      width = 90 }
                    @{ field = 'Rating';     header = 'Beurteilung'; width = 0 }
                )
                rows       = $rows.ToArray()
            }
            Send-Log "XCF-Scan fertig: $($files.Count) Datei(en), gesamt $(Format-Bytes $totalBytes), $countWarn Auffälligkeit(en) ($count32× 32-Bit)." 'ok'
            Send-Progress 100 "$($files.Count) XCF-Datei(en) analysiert – Zeile anklicken für Diagnose rechts."
        }

        'CompressBatch' {
            $paths = @($ctx.selectedItems | ForEach-Object { [string]$_.key } | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -Unique)
            if ($paths.Count -eq 0) { throw 'Keine .xcf-Dateien ausgewählt.' }
            $ok = 0; $err = 0; [long]$savedTotal = 0; $idx = 0
            foreach ($p in $paths) {
                $idx++
                $pct = [int][Math]::Round((($idx - 1) * 100.0) / $paths.Count)
                Send-Progress $pct "Komprimiere ($idx/$($paths.Count)): $(Split-Path $p -Leaf)"
                try {
                    $res = Convert-XcfToGz -SourcePath $p -DeleteOriginal $deleteOrig -Prefix "[$idx/$($paths.Count)]"
                    $savedTotal += $res.SavedBytes
                    $ok++
                } catch {
                    $err++
                    Send-Log "[$idx/$($paths.Count)] $($_.Exception.Message)" 'warn'
                }
            }
            Send-Progress 100 "Komprimierung fertig ($ok OK, $err übersprungen/Fehler)."
            Send-Event @{ type = 'refresh' }
            Send-Event @{
                type  = 'message'
                level = $(if ($err -gt 0) { 'warn' } else { 'info' })
                title = 'XCF-Analyse – Komprimierung'
                text  = "Verlustfreie Komprimierung abgeschlossen (SHA-256 geprüft).`nErfolgreich: $ok`nÜbersprungen/Fehler: $err`nGespart: $(Format-Bytes $savedTotal)"
            }
        }

        'DecompressBatch' {
            $paths = @($ctx.selectedItems | ForEach-Object { [string]$_.key } | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -Unique)
            if ($paths.Count -eq 0) { throw 'Keine .xcf.gz-Dateien ausgewählt.' }
            $ok = 0; $err = 0; $idx = 0
            foreach ($p in $paths) {
                $idx++
                $pct = [int][Math]::Round((($idx - 1) * 100.0) / $paths.Count)
                Send-Progress $pct "Entpacke ($idx/$($paths.Count)): $(Split-Path $p -Leaf)"
                try {
                    Convert-GzToXcf -SourcePath $p -DeleteOriginal $deleteOrig -Prefix "[$idx/$($paths.Count)]"
                    $ok++
                } catch {
                    $err++
                    Send-Log "[$idx/$($paths.Count)] $($_.Exception.Message)" 'warn'
                }
            }
            Send-Progress 100 "Entpacken fertig ($ok OK, $err übersprungen/Fehler)."
            Send-Event @{ type = 'refresh' }
            Send-Event @{
                type  = 'message'
                level = $(if ($err -gt 0) { 'warn' } else { 'info' })
                title = 'XCF-Analyse – Entpacken'
                text  = "Entpacken abgeschlossen.`nErfolgreich: $ok`nÜbersprungen/Fehler: $err"
            }
        }

        default {
            throw "Unbekannte Aktion: $action"
        }
    }
} catch {
    Send-Log $_.Exception.Message 'error'
    Send-Event @{ type = 'message'; level = 'error'; title = 'XCF-Analyse – Fehler'; text = $_.Exception.Message }
    exit 1
}
