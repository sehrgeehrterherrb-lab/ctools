#requires -Version 5.1
<#
ctools Modul: Sammeldruck (★ print24 1000-Seiten-PDF)
Stellt eine beliebige Auswahl von PDF-Motiven mit individueller Wiederholungsanzahl
verlustfrei per qpdf zu einer druckfertigen Sammel-PDF zusammen und prüft anschließend
exakte Seitenzahl, 1-GB-Grenze und Format-Konsistenz.
#>

param(
    [Parameter(Mandatory = $true)]
    [string]$ContextFile
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$MaxPrint24Bytes = [long](1024L * 1024L * 1024L) # 1,0 GB Limit bei print24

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
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Get-QpdfPath {
    param([string]$ToolDir)
    $candidates = New-Object 'System.Collections.Generic.List[string]'

    $cmd = Get-Command 'qpdf.exe' -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { [void]$candidates.Add($cmd.Source) }

    foreach ($p in @(
        (Join-Path $ToolDir 'bin\qpdf.exe'),
        'C:\Scripts\qpdf\bin\qpdf.exe',
        (Join-Path $env:ProgramFiles 'PDF24\qpdf\bin\qpdf.exe')
    )) {
        if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) { [void]$candidates.Add($p) }
    }

    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
        if ($base -and (Test-Path -LiteralPath $base)) {
            $found = Get-ChildItem -LiteralPath $base -Directory -Filter 'qpdf*' -ErrorAction SilentlyContinue
            foreach ($d in $found) {
                $exe = Join-Path $d.FullName 'bin\qpdf.exe'
                if (Test-Path -LiteralPath $exe -PathType Leaf) { [void]$candidates.Add($exe) }
            }
        }
    }

    foreach ($c in ($candidates | Select-Object -Unique)) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    return $null
}

function Invoke-ProcessCapture {
    param([string]$FileName, [string]$Arguments)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FileName
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Stdout = $stdout.Trim(); Stderr = $stderr.Trim() }
}

function Get-PdfMetadata {
    param([string]$Qpdf, [string]$PdfPath)
    $fi = Get-Item -LiteralPath $PdfPath -ErrorAction Stop
    $pages = 1
    $formatText = 'unbekannt'

    if ($Qpdf) {
        # Seitenanzahl schnell bestimmen
        $resN = Invoke-ProcessCapture -FileName $Qpdf -Arguments ('--show-npages "' + $PdfPath + '"')
        $n = 0
        if ($resN.ExitCode -eq 0 -and [int]::TryParse($resN.Stdout, [ref]$n) -and $n -gt 0) {
            $pages = $n
        }

        # Seitenmaße (MediaBox) der 1. Seite in mm über qpdf --json-key=pages
        try {
            $resJ = Invoke-ProcessCapture -FileName $Qpdf -Arguments ('--json=2 --json-key=pages "' + $PdfPath + '"')
            if ($resJ.ExitCode -eq 0 -and $resJ.Stdout) {
                $j = $resJ.Stdout | ConvertFrom-Json
                if ($j.pages -and $j.pages.Count -gt 0) {
                    $pageObjKey = $j.pages[0].object
                    # MediaBox separat über qpdf --show-object auslesen (kompakt & sehr schnell)
                    $resObj = Invoke-ProcessCapture -FileName $Qpdf -Arguments ('--show-object=' + ($pageObjKey -replace ' R$', '') + ' "' + $PdfPath + '"')
                    if ($resObj.ExitCode -eq 0 -and $resObj.Stdout -match '/MediaBox\s*\[\s*([-\d\.]+)\s+([-\d\.]+)\s+([-\d\.]+)\s+([-\d\.]+)\s*\]') {
                        $x0 = [double]::Parse($Matches[1], [System.Globalization.CultureInfo]::InvariantCulture)
                        $y0 = [double]::Parse($Matches[2], [System.Globalization.CultureInfo]::InvariantCulture)
                        $x1 = [double]::Parse($Matches[3], [System.Globalization.CultureInfo]::InvariantCulture)
                        $y1 = [double]::Parse($Matches[4], [System.Globalization.CultureInfo]::InvariantCulture)
                        $wMm = [Math]::Round([Math]::Abs($x1 - $x0) * 25.4 / 72.0, 1)
                        $hMm = [Math]::Round([Math]::Abs($y1 - $y0) * 25.4 / 72.0, 1)
                        $formatText = "$wMm × $hMm mm"
                    }
                }
            }
        } catch {}
    }

    return [pscustomobject]@{
        Path       = $fi.FullName
        Name       = $fi.Name
        Pages      = $pages
        Bytes      = [long]$fi.Length
        SizeText   = Format-Bytes $fi.Length
        FormatText = $formatText
    }
}

function Parse-Copies {
    param($Value)
    $n = 0
    if ($null -ne $Value -and [int]::TryParse(([string]$Value).Trim(), [ref]$n) -and $n -ge 0) {
        return $n
    }
    return 0
}

function Render-State {
    param(
        $Entries = @(),
        [int]$TargetPages = 1000,
        [string]$Qpdf = '',
        [string]$StatusNote = '',
        $BacksideMeta = $null
    )
    if ($null -eq $Entries) { $Entries = @() }
    elseif ($Entries -is [System.Collections.Generic.List[object]]) { $Entries = $Entries.ToArray() }
    elseif (-not ($Entries -is [System.Array])) { $Entries = @($Entries) }

    [int]$backPages = if ($null -ne $BacksideMeta) { [Math]::Max(1, [int]$BacksideMeta.Pages) } else { 0 }
    [int]$selectedCount = 0
    [int]$plannedPages = 0
    [long]$estimatedBytes = if ($null -ne $BacksideMeta) { [long]$BacksideMeta.Bytes } else { 0 }
    $distinctFormats = New-Object 'System.Collections.Generic.HashSet[string]'
    if ($null -ne $BacksideMeta -and $BacksideMeta.FormatText -and $BacksideMeta.FormatText -ne 'unbekannt') {
        [void]$distinctFormats.Add([string]$BacksideMeta.FormatText)
    }
    $rows = New-Object 'System.Collections.Generic.List[object]'

    foreach ($e in $Entries) {
        $checked = [bool]$e.Checked
        $copies = Parse-Copies $e.Copies
        $pagesPerPdf = [Math]::Max(1, [int]$e.Pages)
        $totalPages = if ($checked) { $copies * ($pagesPerPdf + $backPages) } else { 0 }

        if ($checked) {
            $selectedCount++
            $plannedPages += $totalPages
            if ($copies -gt 0) {
                $estimatedBytes += [long]$e.Bytes
                if ($e.FormatText -and $e.FormatText -ne 'unbekannt') {
                    [void]$distinctFormats.Add([string]$e.FormatText)
                }
            }
        }

        $rowTone = ''
        if ($checked -and $copies -gt 0) { $rowTone = 'ok' }

        $artId = if ($e.PSObject.Properties['ArticleId'] -and $null -ne $e.ArticleId -and "$($e.ArticleId)" -ne '') { $e.ArticleId } else { $null }
        $tIntern = if ($e.PSObject.Properties['TitelIntern'] -and $null -ne $e.TitelIntern) { [string]$e.TitelIntern } else { '' }

        $rows.Add(@{
            Path        = [string]$e.Path
            Name        = [string]$e.Name
            Pages       = [string]$pagesPerPdf
            Copies      = [string]$copies
            TotalPages  = [string]$totalPages
            FormatText  = [string]$e.FormatText
            SizeText    = [string]$e.SizeText
            Bytes       = [long]$e.Bytes
            ArticleId   = $artId
            TitelIntern = $tIntern
            _rowTone    = $rowTone
            _checked    = $checked
        })
    }

    # Seiten-Status-Kachel
    $diff = $TargetPages - $plannedPages
    $pagesTone = if ($plannedPages -eq $TargetPages) { 'ok' } elseif ($plannedPages -gt $TargetPages) { 'danger' } elseif ($plannedPages -gt 0) { 'warn' } else { 'normal' }
    $pagesSub = if ($plannedPages -eq $TargetPages) {
        '★ print24 Ziel exakt erreicht!'
    } elseif ($diff -gt 0) {
        "Noch $diff Seiten fehlen bis $TargetPages"
    } else {
        "$([Math]::Abs($diff)) Seiten zu viel (Ziel: $TargetPages)"
    }

    # Geschätzte Größe (qpdf teilt Ressourcen, daher ≈ Summe der eindeutigen Motive + kleiner Overhead)
    $estWithOverhead = [long]($estimatedBytes + ($plannedPages * 4096L))
    $sizeTone = if ($estWithOverhead -ge $MaxPrint24Bytes) { 'danger' } elseif ($estWithOverhead -ge ($MaxPrint24Bytes * 0.8)) { 'warn' } else { 'ok' }

    # Format-Konsistenz
    $fmtValue = if ($distinctFormats.Count -eq 0) { '–' } elseif ($distinctFormats.Count -eq 1) { ($distinctFormats | Select-Object -First 1) } else { "$($distinctFormats.Count) versch. Formate!" }
    $fmtTone  = if ($distinctFormats.Count -le 1) { 'ok' } else { 'warn' }
    $fmtSub   = if ($distinctFormats.Count -le 1) { 'Alle Motive einheitlich' } else { 'Achtung: Gemischte Formate!' }

    $stats = @(
        @{
            label = '★ print24 Geplante Seiten'
            value = "$plannedPages / $TargetPages"
            sub   = $pagesSub
            tone  = $pagesTone
        }
        @{
            label = 'Geschätzte Dateigröße'
            value = Format-Bytes $estWithOverhead
            sub   = '★ print24 Limit: max. 1,0 GB'
            tone  = $sizeTone
        }
        @{
            label = 'Seitenformat (MediaBox)'
            value = $fmtValue
            sub   = $fmtSub
            tone  = $fmtTone
        }
    )
    if ($null -ne $BacksideMeta) {
        $stats += @{
            label = 'Rückseite (gerade Seiten)'
            value = $BacksideMeta.Name
            sub   = "Alternierend (+$backPages S./Stück · $($BacksideMeta.FormatText))"
            tone  = 'ok'
        }
    }
    $stats += @{
        label = 'qpdf Engine'
        value = if ($Qpdf) { 'Bereit' } else { 'Fehlt!' }
        sub   = if ($Qpdf) { 'Verlustfrei · CMYK/300 dpi bleibt' } else { 'Bitte qpdf installieren' }
        tone  = if ($Qpdf) { 'ok' } else { 'danger' }
    }

    Send-Event @{ type = 'stats'; items = $stats }
    Send-Event @{
        type       = 'table'
        selectable = $true
        keyField   = 'Path'
        columns    = @(
            @{ field = 'Name';       header = 'PDF-Motiv';     width = 240 }
            @{ field = 'Pages';      header = 'Seiten/PDF';    width = 80 }
            @{ field = 'Copies';     header = 'Anzahl ✎';      width = 85; editable = $true }
            @{ field = 'TotalPages'; header = 'Druckseiten';   width = 90 }
            @{ field = 'FormatText'; header = 'Format (mm)';   width = 115 }
            @{ field = 'SizeText';   header = 'Größe';         width = 80; sortField = 'Bytes' }
            @{ field = 'Path';       header = 'Pfad';          width = 0 }
        )
        rows       = $rows.ToArray()
    }
    $note = if ($StatusNote) { $StatusNote } else { "$($Entries.Count) Motiv(e) in Liste | $plannedPages / $TargetPages Druckseiten geplant." }
    Send-Progress 100 $note
}

function Convert-AllItemsToEntries {
    param($AllItems)
    $list = New-Object 'System.Collections.Generic.List[object]'
    foreach ($it in @($AllItems)) {
        if ($null -eq $it -or $null -eq $it.row) { continue }
        $r = $it.row
        $p = if ($r.PSObject.Properties['Path']) { [string]$r.Path } else { [string]$it.key }
        if (-not $p -or -not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
        $artId = $null
        if ($r.PSObject.Properties['ArticleId'] -and $null -ne $r.ArticleId -and "$($r.ArticleId)".Trim() -ne '') {
            $parsedId = 0
            if ([int]::TryParse("$($r.ArticleId)", [ref]$parsedId)) { $artId = $parsedId } else { $artId = $r.ArticleId }
        }
        $tIntern = if ($r.PSObject.Properties['TitelIntern'] -and $null -ne $r.TitelIntern) { [string]$r.TitelIntern } else { '' }
        $list.Add([pscustomobject]@{
            Path        = $p
            Name        = [string]$r.Name
            Pages       = [Math]::Max(1, [int]$r.Pages)
            Copies      = Parse-Copies $r.Copies
            FormatText  = [string]$r.FormatText
            SizeText    = [string]$r.SizeText
            Bytes       = if ($r.PSObject.Properties['Bytes']) { [long]$r.Bytes } else { (Get-Item -LiteralPath $p).Length }
            ArticleId   = $artId
            TitelIntern = $tIntern
            Checked     = [bool]$it.checked
        })
    }
    return ,$list.ToArray()
}

function Get-OrderCategorySlug {
    param([string]$OutputPath, [string]$WorkingDir)
    $combined = "$OutputPath|$WorkingDir"
    if ($combined -match 'Gru.?karten|Grusskarten') { return 'Grusskarten' }
    if ($combined -match 'Geschenkanh.?nger|Geschenkanhaenger') { return 'Geschenkanhaenger' }
    if ($combined -match 'Lesezeichen') { return 'Lesezeichen' }
    $leaf = ''
    if ($WorkingDir) { $leaf = [System.IO.Path]::GetFileName($WorkingDir.TrimEnd('\')) }
    if (-not $leaf -and $OutputPath) { $leaf = [System.IO.Path]::GetFileNameWithoutExtension($OutputPath) }
    $slug = $leaf -replace 'ä', 'ae' -replace 'ö', 'oe' -replace 'ü', 'ue' -replace 'ß', 'ss' -replace 'Ä', 'Ae' -replace 'Ö', 'Oe' -replace 'Ü', 'Ue'
    $slug = ($slug -replace '[^A-Za-z0-9_-]+', '_').Trim('_')
    if ([string]::IsNullOrWhiteSpace($slug)) { return 'Bestellung' }
    return $slug
}

function Write-OrderManifest {
    param(
        [string]$InboxDir,
        [string]$OutputPdf,
        [string]$WorkingDir,
        [int]$ActualPages,
        [object[]]$ActiveEntries
    )
    if ([string]::IsNullOrWhiteSpace($InboxDir)) {
        $InboxDir = 'C:\meine Projekte\shop-assistent\app\bestellungen_inbox'
    }
    if (-not [System.IO.Directory]::Exists($InboxDir)) {
        [void][System.IO.Directory]::CreateDirectory($InboxDir)
    }

    $slug = Get-OrderCategorySlug -OutputPath $OutputPdf -WorkingDir $WorkingDir
    $stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
    $fileName = "order_${slug}_${stamp}.order.json"
    $fullPath = Join-Path $InboxDir $fileName

    [int]$totalCopies = 0
    $manifestItems = New-Object 'System.Collections.Generic.List[object]'
    foreach ($e in @($ActiveEntries)) {
        if ([int]$e.Copies -le 0) { continue }
        $totalCopies += [int]$e.Copies
        $artId = if ($e.PSObject.Properties['ArticleId'] -and $null -ne $e.ArticleId -and "$($e.ArticleId)" -ne '') { $e.ArticleId } else { $null }
        $tIntern = if ($e.PSObject.Properties['TitelIntern'] -and $null -ne $e.TitelIntern) { [string]$e.TitelIntern } else { '' }
        $manifestItems.Add([ordered]@{
            articleId    = $artId
            titelIntern  = $tIntern
            path         = [string]$e.Path
            fileName     = [System.IO.Path]::GetFileName([string]$e.Path)
            copies       = [int]$e.Copies
            pagesPerCopy = [Math]::Max(1, [int]$e.Pages)
        })
    }

    $manifest = [ordered]@{
        schemaVersion = 1
        source        = 'ctools.sammeldruck'
        createdAt     = [DateTimeOffset]::Now.ToString('yyyy-MM-ddTHH:mm:sszzz')
        outputPdf     = [string]$OutputPdf
        workingDir    = [string]$WorkingDir
        totalCopies   = $totalCopies
        totalPages    = $ActualPages
        items         = $manifestItems.ToArray()
    }

    $jsonText = $manifest | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($fullPath, $jsonText, [System.Text.UTF8Encoding]::new($false))
    Send-Log "Bestellinfo für Shopverwaltung abgelegt: $fileName" 'ok'
    return $fullPath
}

try {
    $ctx = [System.IO.File]::ReadAllText($ContextFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $action = [string]$ctx.action
    $workingDir = [string]$ctx.workingDir
    $toolDir = [string]$ctx.toolDir
    $qpdf = Get-QpdfPath -ToolDir $toolDir

    $targetPages = 1000
    if ($ctx.params -and $ctx.params.PSObject.Properties['targetPages'] -and [int]$ctx.params.targetPages -gt 0) {
        $targetPages = [int]$ctx.params.targetPages
    }
    $includeSub = ($ctx.params -and $ctx.params.PSObject.Properties['includeSubfolders'] -and $ctx.params.includeSubfolders -eq $true)
    $backsidePath = if ($ctx.params -and $ctx.params.PSObject.Properties['backsidePdf']) { ([string]$ctx.params.backsidePdf).Trim() } else { '' }
    $backsideMeta = $null
    [int]$backsidePages = 0
    if (-not [string]::IsNullOrWhiteSpace($backsidePath)) {
        if (-not (Test-Path -LiteralPath $backsidePath -PathType Leaf)) {
            throw "Rückseiten-PDF wurde nicht gefunden:`n$backsidePath"
        }
        $backsideMeta = Get-PdfMetadata -Qpdf $qpdf -PdfPath $backsidePath
        $backsidePages = [Math]::Max(1, [int]$backsideMeta.Pages)
    }

    switch ($action) {
        'LoadFolder' {
            Send-Progress -1 'Lese PDF-Motive und Seitenzahlen…'
            $pdfs = @(
                if ($includeSub) {
                    Get-ChildItem -LiteralPath $workingDir -Filter '*.pdf' -File -Recurse -ErrorAction SilentlyContinue | Sort-Object FullName
                } else {
                    Get-ChildItem -LiteralPath $workingDir -Filter '*.pdf' -File -ErrorAction SilentlyContinue | Sort-Object Name
                }
            )
            $entries = New-Object 'System.Collections.Generic.List[object]'
            foreach ($f in $pdfs) {
                $meta = Get-PdfMetadata -Qpdf $qpdf -PdfPath $f.FullName
                $isCmyk = ($f.BaseName -match '_CMYK(_\d{8}_\d{6})?$')
                $entries.Add([pscustomobject]@{
                    Path       = $meta.Path
                    Name       = $meta.Name
                    Pages      = $meta.Pages
                    Copies     = 0
                    FormatText = $meta.FormatText
                    SizeText   = $meta.SizeText
                    Bytes      = $meta.Bytes
                    Checked    = $isCmyk
                })
            }
            # Falls keine _CMYK-Dateien dabei waren, alle normalen PDFs voranhaken
            if ($entries.Count -gt 0 -and @($entries | Where-Object { $_.Checked }).Count -eq 0) {
                foreach ($e in $entries) { $e.Checked = $true }
            }
            Render-State -Entries $entries.ToArray() -TargetPages $targetPages -Qpdf $qpdf -BacksideMeta $backsideMeta
        }

        'AddFiles' {
            Add-Type -AssemblyName System.Windows.Forms
            $dlg = New-Object System.Windows.Forms.OpenFileDialog
            $dlg.Title = 'PDF-Motive für Sammeldruck hinzufügen'
            $dlg.Filter = 'PDF-Dateien (*.pdf)|*.pdf'
            $dlg.Multiselect = $true
            if ([System.IO.Directory]::Exists($workingDir)) { $dlg.InitialDirectory = $workingDir }

            $entries = New-Object 'System.Collections.Generic.List[object]'
            foreach ($x in (Convert-AllItemsToEntries -AllItems $ctx.allItems)) { [void]$entries.Add($x) }
            $existing = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($e in $entries) { [void]$existing.Add($e.Path) }

            if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                Send-Progress -1 'Analysiere hinzugefügte PDFs…'
                $added = 0
                foreach ($fp in $dlg.FileNames) {
                    if ($existing.Contains($fp)) { continue }
                    $meta = Get-PdfMetadata -Qpdf $qpdf -PdfPath $fp
                    $entries.Add([pscustomobject]@{
                        Path       = $meta.Path
                        Name       = $meta.Name
                        Pages      = $meta.Pages
                        Copies     = 0
                        FormatText = $meta.FormatText
                        SizeText   = $meta.SizeText
                        Bytes      = $meta.Bytes
                        Checked    = $true
                    })
                    [void]$existing.Add($fp)
                    $added++
                }
                Send-Log "$added PDF-Motiv(e) hinzugefügt." 'ok'
            }
            Render-State -Entries $entries.ToArray() -TargetPages $targetPages -Qpdf $qpdf -BacksideMeta $backsideMeta
        }

        'LoadJob' {
            $jItems = @(if ($ctx.PSObject.Properties['jobItems'] -and $ctx.jobItems) { $ctx.jobItems })
            if ($jItems.Count -eq 0) {
                throw 'Die Auftragsdatei enthält keine Einträge unter "items".'
            }
            Send-Progress -1 "Lade Auftrag ($($jItems.Count) Motiv(e))…"
            $entries = New-Object 'System.Collections.Generic.List[object]'
            $missing = 0
            foreach ($ji in $jItems) {
                $fp = if ($ji.PSObject.Properties['path']) { [string]$ji.path } elseif ($ji.PSObject.Properties['Path']) { [string]$ji.Path } else { '' }
                if ([string]::IsNullOrWhiteSpace($fp) -or -not (Test-Path -LiteralPath $fp -PathType Leaf)) {
                    $missing++
                    Send-Log "Datei aus Auftrag nicht gefunden (übersprungen): $fp" 'warn'
                    continue
                }
                $copies = 0
                if ($ji.PSObject.Properties['copies']) { $copies = [Math]::Max(0, [int]$ji.copies) }
                elseif ($ji.PSObject.Properties['Copies']) { $copies = [Math]::Max(0, [int]$ji.Copies) }
                $chk = if ($ji.PSObject.Properties['checked']) { [bool]$ji.checked } else { ($copies -gt 0) }

                $artId = $null
                $rawArt = if ($ji.PSObject.Properties['articleId']) { $ji.articleId } elseif ($ji.PSObject.Properties['ArticleId']) { $ji.ArticleId } else { $null }
                if ($null -ne $rawArt -and "$rawArt".Trim() -ne '') {
                    $parsedId = 0
                    if ([int]::TryParse("$rawArt", [ref]$parsedId)) { $artId = $parsedId } else { $artId = $rawArt }
                }
                $tIntern = if ($ji.PSObject.Properties['titelIntern'] -and $null -ne $ji.titelIntern) { [string]$ji.titelIntern }
                           elseif ($ji.PSObject.Properties['TitelIntern'] -and $null -ne $ji.TitelIntern) { [string]$ji.TitelIntern }
                           else { '' }

                $meta = Get-PdfMetadata -Qpdf $qpdf -PdfPath $fp
                $entries.Add([pscustomobject]@{
                    Path        = $meta.Path
                    Name        = $meta.Name
                    Pages       = $meta.Pages
                    Copies      = $copies
                    FormatText  = $meta.FormatText
                    SizeText    = $meta.SizeText
                    Bytes       = $meta.Bytes
                    ArticleId   = $artId
                    TitelIntern = $tIntern
                    Checked     = $chk
                })
            }
            $note = "Auftrag geladen: $($entries.Count) Motiv(e)"
            if ($missing -gt 0) { $note += " ($missing nicht gefunden – siehe Log)" }
            Send-Log $note $(if ($missing -gt 0) { 'warn' } else { 'ok' })
            Render-State -Entries $entries.ToArray() -TargetPages $targetPages -Qpdf $qpdf -StatusNote $note -BacksideMeta $backsideMeta
        }

        'AddDroppedFiles' {
            $jItems = @(if ($ctx.PSObject.Properties['jobItems'] -and $ctx.jobItems) { $ctx.jobItems })
            $entries = New-Object 'System.Collections.Generic.List[object]'
            foreach ($x in (Convert-AllItemsToEntries -AllItems $ctx.allItems)) { [void]$entries.Add($x) }
            $existing = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($e in $entries) { [void]$existing.Add($e.Path) }

            Send-Progress -1 'Analysiere reingezogene PDFs…'
            $added = 0
            foreach ($ji in $jItems) {
                $fp = if ($ji.PSObject.Properties['path']) { [string]$ji.path } else { '' }
                if ([string]::IsNullOrWhiteSpace($fp) -or -not (Test-Path -LiteralPath $fp -PathType Leaf)) { continue }
                if ($existing.Contains($fp)) { continue }
                $meta = Get-PdfMetadata -Qpdf $qpdf -PdfPath $fp
                $entries.Add([pscustomobject]@{
                    Path       = $meta.Path
                    Name       = $meta.Name
                    Pages      = $meta.Pages
                    Copies     = 0
                    FormatText = $meta.FormatText
                    SizeText   = $meta.SizeText
                    Bytes      = $meta.Bytes
                    Checked    = $true
                })
                [void]$existing.Add($fp)
                $added++
            }
            Send-Log "$added PDF-Motiv(e) per Drag & Drop hinzugefügt." 'ok'
            Render-State -Entries $entries.ToArray() -TargetPages $targetPages -Qpdf $qpdf -StatusNote "$added PDF(s) hinzugefügt." -BacksideMeta $backsideMeta
        }

        'ClearList' {
            Render-State -Entries @() -TargetPages $targetPages -Qpdf $qpdf -StatusNote 'Liste geleert.' -BacksideMeta $backsideMeta
        }

        'CheckTotals' {
            $entries = Convert-AllItemsToEntries -AllItems $ctx.allItems
            Render-State -Entries $entries -TargetPages $targetPages -Qpdf $qpdf -BacksideMeta $backsideMeta
        }

        'DistributeEvenly' {
            $entries = Convert-AllItemsToEntries -AllItems $ctx.allItems
            $sel = @($entries | Where-Object { $_.Checked })
            if ($sel.Count -eq 0) { throw 'Bitte mindestens ein Motiv anhaken.' }

            # Zielseiten fair auf alle angehakten Motive verteilen (inkl. optionaler Rückseite pro Exemplar)
            $perSlotPages = [Math]::Floor($targetPages / $sel.Count)
            $assignedPages = 0
            foreach ($e in $sel) {
                $unitPages = $e.Pages + $backsidePages
                $copies = [int][Math]::Floor($perSlotPages / $unitPages)
                $e.Copies = $copies
                $assignedPages += ($copies * $unitPages)
            }
            # Restseiten auffüllen, solange noch ein Motiv hineinpasst
            $remaining = $targetPages - $assignedPages
            $progressMade = $true
            while ($remaining -gt 0 -and $progressMade) {
                $progressMade = $false
                foreach ($e in $sel) {
                    $unitPages = $e.Pages + $backsidePages
                    if ($remaining -ge $unitPages) {
                        $e.Copies++
                        $remaining -= $unitPages
                        $progressMade = $true
                    }
                }
            }

            if ($remaining -gt 0) {
                Send-Log "Gleichmäßig verteilt, aber $remaining Restseite(n) ließen sich mit den gewählten Seiten/PDF nicht exakt aufteilen." 'warn'
            } else {
                Send-Log "Zielseiten ($targetPages) exakt auf $($sel.Count) Motiv(e) verteilt." 'ok'
            }
            Render-State -Entries $entries -TargetPages $targetPages -Qpdf $qpdf -BacksideMeta $backsideMeta
        }

        'BuildPdf' {
            if (-not $qpdf) {
                throw 'qpdf.exe wurde nicht gefunden. Bitte qpdf installieren oder in den PATH aufnehmen.'
            }
            $entries = Convert-AllItemsToEntries -AllItems $ctx.allItems
            $active = @($entries | Where-Object { $_.Checked -and $_.Copies -gt 0 })
            if ($active.Count -eq 0) {
                throw "Keine Motive mit Anzahl > 0 ausgewählt.`n`nTipp: Trage in der Spalte 'Anzahl' eine Zahl ein oder klicke auf 'Gleichmäßig verteilen'."
            }

            $outputDir = if ($ctx.params -and $ctx.params.PSObject.Properties['outputDir']) { ([string]$ctx.params.outputDir).Trim() } else { '' }
            if ([string]::IsNullOrWhiteSpace($outputDir)) { $outputDir = $workingDir }
            if (-not [System.IO.Directory]::Exists($outputDir)) {
                [void][System.IO.Directory]::CreateDirectory($outputDir)
            }

            $outputName = if ($ctx.params -and $ctx.params.PSObject.Properties['outputName']) { ([string]$ctx.params.outputName).Trim() } else { 'print24_1000Seiten.pdf' }
            if ([string]::IsNullOrWhiteSpace($outputName)) { $outputName = 'print24_1000Seiten.pdf' }
            if (-not $outputName.EndsWith('.pdf', [System.StringComparison]::OrdinalIgnoreCase)) { $outputName += '.pdf' }

            $outputPath = Join-Path $outputDir $outputName
            if (Test-Path -LiteralPath $outputPath) {
                $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
                $base = [System.IO.Path]::GetFileNameWithoutExtension($outputName)
                $outputPath = Join-Path $outputDir ("$base`_$stamp.pdf")
            }

            [int]$plannedPages = 0
            $formatSet = New-Object 'System.Collections.Generic.HashSet[string]'
            if ($null -ne $backsideMeta -and $backsideMeta.FormatText -and $backsideMeta.FormatText -ne 'unbekannt') {
                [void]$formatSet.Add([string]$backsideMeta.FormatText)
            }
            foreach ($e in $active) {
                $plannedPages += ($e.Copies * ($e.Pages + $backsidePages))
                if ($e.FormatText -and $e.FormatText -ne 'unbekannt') { [void]$formatSet.Add($e.FormatText) }
            }

            Send-Progress 15 "Erstelle qpdf-Auftrag ($plannedPages Seiten aus $($active.Count) Motiv(en))…"
            if ($null -ne $backsideMeta) {
                Send-Log "Starte ★ print24 Sammel-PDF (alternierend mit Rückseite '$($backsideMeta.Name)'): $plannedPages geplante Seiten aus $($active.Count) Motiv(en) -> $outputPath" 'info'
            } else {
                Send-Log "Starte ★ print24 Sammel-PDF: $plannedPages geplante Seiten aus $($active.Count) Motiv(en) -> $outputPath" 'info'
            }

            # qpdf @argfile (UTF-8 ohne BOM) – umgeht das Windows-Kommandozeilenlimit
            $argFile = Join-Path ([System.IO.Path]::GetTempPath()) ('ctools_qpdf_' + [Guid]::NewGuid().ToString('N') + '.txt')
            try {
                $argLines = New-Object 'System.Collections.Generic.List[string]'
                [void]$argLines.Add('--empty')
                [void]$argLines.Add('--object-streams=generate')
                [void]$argLines.Add('--pages')
                if ($null -ne $backsideMeta) {
                    # Alternierend: ungerade Seiten = Motiv, gerade Seiten = Standard-Rückseite
                    foreach ($e in $active) {
                        for ($c = 0; $c -lt $e.Copies; $c++) {
                            [void]$argLines.Add($e.Path)
                            [void]$argLines.Add('1-z')
                            [void]$argLines.Add($backsideMeta.Path)
                            [void]$argLines.Add('1-z')
                        }
                    }
                } else {
                    foreach ($e in $active) {
                        [void]$argLines.Add($e.Path)
                        $rangeParts = @('1-z') * $e.Copies
                        [void]$argLines.Add(($rangeParts -join ','))
                    }
                }
                [void]$argLines.Add('--')
                [void]$argLines.Add($outputPath)

                [System.IO.File]::WriteAllLines($argFile, $argLines.ToArray(), [System.Text.UTF8Encoding]::new($false))

                Send-Progress 50 'qpdf fügt Seiten verlustfrei zusammen…'
                $res = Invoke-ProcessCapture -FileName $qpdf -Arguments ('"@' + $argFile + '"')
                # qpdf ExitCode 0 = OK, ExitCode 3 = OK mit Warnungen
                if (($res.ExitCode -ne 0 -and $res.ExitCode -ne 3) -or -not (Test-Path -LiteralPath $outputPath)) {
                    throw "qpdf fehlgeschlagen (ExitCode $($res.ExitCode)):`n$($res.Stderr)"
                }
                if ($res.ExitCode -eq 3 -and $res.Stderr) {
                    Send-Log "qpdf Hinweis: $($res.Stderr)" 'warn'
                }
            } finally {
                if (Test-Path -LiteralPath $argFile) { Remove-Item -LiteralPath $argFile -Force -ErrorAction SilentlyContinue }
            }

            # --- Verbindliche ★ print24 Gegenprüfung auf der fertigen Datei ---
            Send-Progress 85 'Führe ★ print24 Gegenprüfung aus (Seitenzahl & 1-GB-Grenze)…'
            $verifyRes = Invoke-ProcessCapture -FileName $qpdf -Arguments ('--show-npages "' + $outputPath + '"')
            $actualPages = 0
            [void][int]::TryParse($verifyRes.Stdout, [ref]$actualPages)
            $actualBytes = (Get-Item -LiteralPath $outputPath).Length

            $pagesOk  = ($actualPages -eq $targetPages)
            $sizeOk   = ($actualBytes -lt $MaxPrint24Bytes)
            $formatOk = ($formatSet.Count -le 1)

            $reportLines = @(
                "Ausgabedatei: $outputPath",
                "",
                "★ print24 Gegenprüfung:",
                "  • Seitenzahl: $actualPages / $targetPages " + $(if ($pagesOk) { '[OK ✓]' } else { '[ABWEICHUNG!]' }),
                "  • Dateigröße: $(Format-Bytes $actualBytes) / max. 1,00 GB " + $(if ($sizeOk) { '[OK ✓]' } else { '[ZU GROSS! Bitte im Reiter PDF2CMYK komprimieren]' }),
                "  • Seitenformate: " + $(if ($formatOk) { "Einheitlich ($($formatSet | Select-Object -First 1)) [OK ✓]" } else { "ACHTUNG: $($formatSet.Count) verschiedene Formate gemischt!" })
            )
            if ($null -ne $backsideMeta) {
                $reportLines += "  • Rückseite (gerade Seiten): $($backsideMeta.Name) [alternierend ✓]"
            }

            # Optional: Bestellinfo (.order.json) für Shopverwaltung ablegen
            $exportManifest = ($ctx.params -and $ctx.params.PSObject.Properties['exportOrderManifest'] -and $ctx.params.exportOrderManifest -eq $true)
            if ($exportManifest) {
                $inboxDir = if ($ctx.PSObject.Properties['settings'] -and $ctx.settings -and $ctx.settings.PSObject.Properties['shopInboxDir'] -and $ctx.settings.shopInboxDir) {
                    ([string]$ctx.settings.shopInboxDir).Trim()
                } else {
                    'C:\meine Projekte\shop-assistent\app\bestellungen_inbox'
                }
                try {
                    $writtenManifest = Write-OrderManifest -InboxDir $inboxDir -OutputPdf $outputPath -WorkingDir $workingDir -ActualPages $actualPages -ActiveEntries $active
                    $reportLines += "  • Bestellinfo (Shopverwaltung): $([System.IO.Path]::GetFileName($writtenManifest)) [OK ✓]"
                } catch {
                    Send-Log "Bestellinfo für Shopverwaltung konnte nicht geschrieben werden: $($_.Exception.Message)" 'warn'
                    $reportLines += "  • Bestellinfo (Shopverwaltung): FEHLER ($($_.Exception.Message))"
                }
            }

            $report = $reportLines -join "`r`n"

            $allOk = ($pagesOk -and $sizeOk -and $formatOk)
            Send-Log ("Gegenprüfung abgeschlossen: $actualPages Seiten, $(Format-Bytes $actualBytes) -> " + $(if ($allOk) { 'ALLES OK (print24-konform)' } else { 'WARNUNG: Bitte Prüfergebnis beachten!' })) $(if ($allOk) { 'ok' } else { 'warn' })

            Render-State -Entries $entries -TargetPages $targetPages -Qpdf $qpdf -StatusNote "Fertig: $actualPages Seiten ($(Format-Bytes $actualBytes))" -BacksideMeta $backsideMeta
            Send-Event @{
                type  = 'message'
                level = $(if ($allOk) { 'info' } else { 'warn' })
                title = 'Sammeldruck – ★ print24 Gegenprüfung'
                text  = $report
            }
        }

        default {
            throw "Unbekannte Aktion: $action"
        }
    }
} catch {
    Send-Log $_.Exception.Message 'error'
    Send-Event @{ type = 'message'; level = 'error'; title = 'Sammeldruck – Fehler'; text = $_.Exception.Message }
    exit 1
}
