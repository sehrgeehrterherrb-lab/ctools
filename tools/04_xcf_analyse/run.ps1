#requires -Version 5.1
<#
ctools Modul: 04_xcf_analyse
- Schneller, typsicherer XCF-Binärinspektor (CToolsXcf.XcfReader in xcf_reader.cs):
  Prüft Farbtiefe, Farbprofil, DPI, Kompression (mit Größen-Schwellenwert),
  übergroße Ebenen, 100 % leere Ebenen/Gruppen, ausgeblendete Ebenen & ★ print24 Druckmaße.
- Alle schreibenden XCF-Änderungen & Exporte laufen ausschließlich über GIMP 3 Console (gimp_engine.py).
- Verlustfreie Container-Komprimierung (.xcf <-> .xcf.gz) mit verbindlicher SHA-256-Gegenprüfung.
#>

param(
    [Parameter(Mandatory = $true)]
    [string]$ContextFile
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

$script:FastJson = $null
try {
    Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop
    $script:FastJson = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $script:FastJson.MaxJsonLength = 67108864
} catch {}

function Send-Event {
    param([hashtable]$Payload)
    if ($null -ne $script:FastJson) {
        [Console]::Out.WriteLine($script:FastJson.Serialize($Payload))
    } else {
        [Console]::Out.WriteLine(($Payload | ConvertTo-Json -Depth 10 -Compress))
    }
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
    $abs = [Math]::Abs($Bytes)
    $sign = if ($Bytes -lt 0) { '-' } else { '' }
    if ($abs -ge 1GB) { return ('{0}{1:N2} GB' -f $sign, ($abs / 1GB)) }
    if ($abs -ge 1MB) { return ('{0}{1:N1} MB' -f $sign, ($abs / 1MB)) }
    if ($abs -ge 1KB) { return ('{0}{1:N0} KB' -f $sign, ($abs / 1KB)) }
    return "$sign$abs B"
}

function Ensure-XcfReaderLoaded {
    if (-not ('CToolsXcf.XcfReader' -as [type])) {
        $csPath = Join-Path $ScriptDir 'xcf_reader.cs'
        if (-not (Test-Path -LiteralPath $csPath)) {
            throw "Parser-Quelldatei fehlt: $csPath"
        }
        $csCode = [System.IO.File]::ReadAllText($csPath, [System.Text.Encoding]::UTF8)
        Add-Type -TypeDefinition $csCode -Language CSharp
    }
}

function Get-GzCachePath {
    if ($env:CTOOLS_XCF_CACHE -and $env:CTOOLS_XCF_CACHE.Trim() -ne '') {
        return $env:CTOOLS_XCF_CACHE.Trim()
    }
    if ($env:LOCALAPPDATA) {
        return (Join-Path (Join-Path $env:LOCALAPPDATA 'ctools') 'xcf_gz_cache.json')
    }
    return (Join-Path ([System.IO.Path]::GetTempPath()) 'ctools_xcf_gz_cache.json')
}

function Load-GzCache {
    $cache = @{}
    $cPath = Get-GzCachePath
    if (-not (Test-Path -LiteralPath $cPath -PathType Leaf)) { return $cache }
    try {
        $raw = [System.IO.File]::ReadAllText($cPath, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $cache }
        $obj = $raw | ConvertFrom-Json
        if ($null -ne $obj) {
            foreach ($prop in $obj.PSObject.Properties) {
                $cache[$prop.Name.ToLowerInvariant()] = $prop.Value
            }
        }
    } catch {}
    return $cache
}

function Save-GzCache {
    param([hashtable]$Cache)
    $cPath = Get-GzCachePath
    $dir = Split-Path -Parent $cPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $tmp = $cPath + '.tmp'
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($tmp, ($Cache | ConvertTo-Json -Depth 6), $utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $cPath -Force
}

function Apply-GzCacheToInfo {
    param([object]$Info, [hashtable]$Cache)
    if ($null -eq $Cache -or $Cache.Count -eq 0) { return $false }
    $key = $Info.Path.ToLowerInvariant()
    if (-not $Cache.ContainsKey($key)) { return $false }
    $entry = $Cache[$key]
    try {
        $fi = Get-Item -LiteralPath $Info.Path
        if ([long]$entry.FileSize -ne [long]$Info.FileSize -or [long]$entry.LastWriteUtcTicks -ne [long]$fi.LastWriteTimeUtc.Ticks) {
            return $false
        }
        $Info.LayersInspected    = $true
        $Info.EmptyLayersChecked = $true
        $Info.LayerCount         = [int]$entry.LayerCount
        $Info.GroupCount         = [int]$entry.GroupCount
        $Info.HiddenLayers       = [int]$entry.HiddenLayers
        $Info.OversizedLayers    = [int]$entry.OversizedLayers
        $Info.OutOfBoundsLayers  = [int]$entry.OutOfBoundsLayers
        $Info.MaxLayerW          = [int]$entry.MaxLayerW
        $Info.MaxLayerH          = [int]$entry.MaxLayerH
        $Info.EmptyLayers        = [int]$entry.EmptyLayers
        $Info.TextLayers         = [int]$entry.TextLayers
        $Info.OversizedNames.Clear()
        foreach ($n in @($entry.OversizedNames)) { if ($n) { [void]$Info.OversizedNames.Add([string]$n) } }
        $Info.EmptyNames.Clear()
        foreach ($n in @($entry.EmptyNames)) { if ($n) { [void]$Info.EmptyNames.Add([string]$n) } }
        return $true
    } catch {
        return $false
    }
}

function Invoke-FullScanXcfFile {
    param([string]$XcfPath, [hashtable]$Cache)
    Ensure-XcfReaderLoaded
    $fi = Get-Item -LiteralPath $XcfPath
    $fullInfo = [CToolsXcf.XcfReader]::Inspect($XcfPath, $true)
    if (-not $fullInfo.IsValid) {
        throw "Ungültige XCF-Datei: $($fullInfo.Error)"
    }
    $Cache[$XcfPath.ToLowerInvariant()] = @{
        Status            = 'Scan'
        FileSize          = [long]$fi.Length
        LastWriteUtcTicks = [long]$fi.LastWriteTimeUtc.Ticks
        LayerCount        = [int]$fullInfo.LayerCount
        GroupCount        = [int]$fullInfo.GroupCount
        HiddenLayers      = [int]$fullInfo.HiddenLayers
        OversizedLayers   = [int]$fullInfo.OversizedLayers
        OutOfBoundsLayers = [int]$fullInfo.OutOfBoundsLayers
        MaxLayerW         = [int]$fullInfo.MaxLayerW
        MaxLayerH         = [int]$fullInfo.MaxLayerH
        EmptyLayers       = [int]$fullInfo.EmptyLayers
        TextLayers        = [int]$fullInfo.TextLayers
        OversizedNames    = @($fullInfo.OversizedNames)
        EmptyNames        = @($fullInfo.EmptyNames)
    }
    return $fullInfo
}

function Invoke-DeepInspectGzFile {
    param([string]$GzPath, [hashtable]$Cache)
    Ensure-XcfReaderLoaded
    $fi = Get-Item -LiteralPath $GzPath
    $tmpXcf = Join-Path ([System.IO.Path]::GetTempPath()) ("ctools_deep_" + [Guid]::NewGuid().ToString('N') + '.xcf')
    $inFs = $null; $gz = $null; $outFs = $null
    try {
        $inFs = [System.IO.File]::Open($GzPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $gz = New-Object System.IO.Compression.GZipStream($inFs, [System.IO.Compression.CompressionMode]::Decompress)
        $outFs = [System.IO.File]::Open($tmpXcf, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $buf = New-Object byte[] (1024 * 1024)
        while (($r = $gz.Read($buf, 0, $buf.Length)) -gt 0) {
            $outFs.Write($buf, 0, $r)
        }
        $outFs.Flush()
        $outFs.Dispose(); $outFs = $null
        $gz.Dispose(); $gz = $null
        $inFs.Dispose(); $inFs = $null

        $deepInfo = [CToolsXcf.XcfReader]::Inspect($tmpXcf, $true)
        if (-not $deepInfo.IsValid) {
            throw "Ungültige XCF-Daten in .xcf.gz: $($deepInfo.Error)"
        }

        $Cache[$GzPath.ToLowerInvariant()] = @{
            Status            = 'Deepscan'
            FileSize          = [long]$fi.Length
            LastWriteUtcTicks = [long]$fi.LastWriteTimeUtc.Ticks
            LayerCount        = [int]$deepInfo.LayerCount
            GroupCount        = [int]$deepInfo.GroupCount
            HiddenLayers      = [int]$deepInfo.HiddenLayers
            OversizedLayers   = [int]$deepInfo.OversizedLayers
            OutOfBoundsLayers = [int]$deepInfo.OutOfBoundsLayers
            MaxLayerW         = [int]$deepInfo.MaxLayerW
            MaxLayerH         = [int]$deepInfo.MaxLayerH
            EmptyLayers       = [int]$deepInfo.EmptyLayers
            TextLayers        = [int]$deepInfo.TextLayers
            OversizedNames    = @($deepInfo.OversizedNames)
            EmptyNames        = @($deepInfo.EmptyNames)
        }
        return $deepInfo
    } finally {
        if ($null -ne $outFs) { try { $outFs.Dispose() } catch {} }
        if ($null -ne $gz)    { try { $gz.Dispose() } catch {} }
        if ($null -ne $inFs)  { try { $inFs.Dispose() } catch {} }
        if (Test-Path -LiteralPath $tmpXcf) { Remove-Item -LiteralPath $tmpXcf -Force -ErrorAction SilentlyContinue }
    }
}

function Find-GimpConsole {
    if ($env:GIMP3_CONSOLE -and (Test-Path -LiteralPath $env:GIMP3_CONSOLE -ErrorAction SilentlyContinue)) {
        return $env:GIMP3_CONSOLE
    }

    $candidates = New-Object 'System.Collections.Generic.List[string]'
    $primaryRoots = New-Object 'System.Collections.Generic.List[string]'
    if ($env:LOCALAPPDATA) { [void]$primaryRoots.Add((Join-Path $env:LOCALAPPDATA 'Programs')) }
    [void]$primaryRoots.Add('C:\Program Files')
    [void]$primaryRoots.Add('C:\Program Files (x86)')

    $collectFromRoots = {
        param($rootList)
        foreach ($r in $rootList) {
            try {
                if (-not (Test-Path -LiteralPath $r -ErrorAction SilentlyContinue)) { continue }
                Get-ChildItem -LiteralPath $r -Directory -Filter 'GIMP*' -ErrorAction SilentlyContinue | ForEach-Object {
                    $binDir = Join-Path $_.FullName 'bin'
                    if (Test-Path -LiteralPath $binDir -ErrorAction SilentlyContinue) {
                        Get-ChildItem -LiteralPath $binDir -File -Filter 'gimp-console*.exe' -ErrorAction SilentlyContinue | ForEach-Object {
                            if (-not $candidates.Contains($_.FullName)) {
                                [void]$candidates.Add($_.FullName)
                            }
                        }
                    }
                }
            } catch {}
        }
    }

    & $collectFromRoots $primaryRoots

    # Fallback: andere Benutzerprofile nur prüfen, wenn im eigenen Profil / Program Files nichts gefunden wurde
    if ($candidates.Count -eq 0 -and (Test-Path -LiteralPath 'C:\Users' -ErrorAction SilentlyContinue)) {
        $otherRoots = New-Object 'System.Collections.Generic.List[string]'
        Get-ChildItem -LiteralPath 'C:\Users' -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                $p = Join-Path $_.FullName 'AppData\Local\Programs'
                if ((Test-Path -LiteralPath $p -ErrorAction SilentlyContinue) -and (-not $primaryRoots.Contains($p))) {
                    [void]$otherRoots.Add($p)
                }
            } catch {}
        }
        & $collectFromRoots $otherRoots
    }

    $cmd = Get-Command 'gimp-console-3*.exe', 'gimp-console.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and $cmd.Source -and (-not $candidates.Contains($cmd.Source))) {
        [void]$candidates.Add($cmd.Source)
    }

    # Prefer gimp-console-3.x.exe highest version
    $best = $candidates |
        Sort-Object {
            if ($_.EndsWith('gimp-console-3.exe', [System.StringComparison]::OrdinalIgnoreCase)) { 2 }
            elseif ($_ -match 'gimp-console-3\.\d+\.exe$') { 3 }
            else { 1 }
        } -Descending |
        Select-Object -First 1

    if (-not $best) {
        throw "GIMP 3 Console (gimp-console-3.exe) wurde auf diesem System nicht gefunden. Bitte GIMP 3 installieren oder Umgebungsvariable GIMP3_CONSOLE setzen."
    }
    return $best
}

function Find-GhostscriptExe {
    if ($env:GS_EXE -and (Test-Path -LiteralPath $env:GS_EXE -PathType Leaf)) {
        return $env:GS_EXE
    }
    $gsRoot = Join-Path $env:ProgramFiles 'gs'
    if (Test-Path -LiteralPath $gsRoot) {
        $found = Get-ChildItem -LiteralPath $gsRoot -Filter 'gswin64c.exe' -File -Recurse -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending |
            Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    $cmd = Get-Command 'gswin64c.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and $cmd.Source) { return $cmd.Source }
    return ''
}

function Get-Print24FormatInfo {
    param([int]$WidthPx, [int]$HeightPx, [double]$DpiX, [bool]$HasResolution)
    if ($WidthPx -le 0 -or $HeightPx -le 0) {
        return [pscustomobject]@{ Text = ''; MatchName = ''; CategoryHint = '' }
    }
    $wMm300 = [Math]::Round($WidthPx * 25.4 / 300.0, 1)
    $hMm300 = [Math]::Round($HeightPx * 25.4 / 300.0, 1)
    $longSide  = [Math]::Max($wMm300, $hMm300)
    $shortSide = [Math]::Min($wMm300, $hMm300)

    $matchName = ''
    $catHint = ''
    if ([Math]::Abs($longSide - 214) -le 2.5 -and [Math]::Abs($shortSide - 152) -le 2.5) {
        $matchName = '★ print24 Klappkarte A6 offen (inkl. 2 mm Beschnitt)'
        $catHint = 'Grußkarte'
    } elseif ([Math]::Abs($longSide - 152) -le 2.5 -and [Math]::Abs($shortSide - 109) -le 2.5) {
        $matchName = '★ print24 Postkarte / Klappkarte A6 geschlossen (inkl. 2 mm Beschnitt)'
        $catHint = 'Grußkarte'
    } elseif ([Math]::Abs($longSide - 152) -le 2.5 -and [Math]::Abs($shortSide - 56) -le 2.5) {
        $matchName = '★ print24 Lesezeichen 52×148 mm (inkl. 2 mm Beschnitt)'
        $catHint = 'Lesezeichen'
    } elseif ([Math]::Abs($longSide - 89) -le 2.0 -and [Math]::Abs($shortSide - 59) -le 2.0) {
        $matchName = '★ print24 Geschenkanhänger 85×55 mm (inkl. 2 mm Beschnitt)'
        $catHint = 'Geschenkanhänger'
    } elseif ([Math]::Abs($longSide - 46) -le 2.0 -and [Math]::Abs($shortSide - 46) -le 2.0) {
        $matchName = '★ print24 Geschenkanhänger Ø 42 mm (inkl. 2 mm Beschnitt)'
        $catHint = 'Geschenkanhänger'
    }

    $dpiInfo = if ($HasResolution) { "$([Math]::Round($DpiX, 0)) dpi gespeichert" } else { 'Standard 72 dpi (kein DPI-Tag)' }
    $txt = "${wMm300} × ${hMm300} mm bei 300 dpi ($dpiInfo)"
    if ($matchName) {
        $txt += " — passt exakt zu $matchName!"
    }
    return [pscustomobject]@{ Text = $txt; MatchName = $matchName; CategoryHint = $catHint }
}

function Load-ShopProjectIndex {
    $empty = @{
        Available     = $false
        ProjectsByDir = @{}
        SortedDirs    = [string[]]@()
        ArticleCount  = 0
    }

    $shopAppDir = 'C:\meine Projekte\shop-assistent\app'
    $dbPath     = Join-Path $shopAppDir 'shop_bestand.db'
    $dbMjsPath  = Join-Path $shopAppDir 'db.mjs'
    if (-not (Test-Path -LiteralPath $dbPath -PathType Leaf) -or -not (Test-Path -LiteralPath $dbMjsPath -PathType Leaf)) {
        return $empty
    }

    $nodeCmd = Get-Command 'node' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $nodeCmd -or -not $nodeCmd.Source) {
        return $empty
    }

    try {
        $dbUri = ([System.Uri]$dbMjsPath).AbsoluteUri
        $jsCode = "import { listArticles } from '$dbUri'; const rows = listArticles().map(a => ({ id: a.id, status: a.status || 'aktiv', kategorie: a.kategorie || '', titel_intern: a.titel_intern || '', projekt_ordner: a.projekt_ordner || '', motif_id: a.motif_id || '', motif_name: a.motif_name || '', pdf_pfad: a.pdf_pfad || '', pdf_vorhanden: !!a.pdf_vorhanden, ist: a.ist_bestand, soll: a.soll_bestand, etsy_state: a.etsy_state || '' })); process.stdout.write(JSON.stringify(rows));"

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $nodeCmd.Source
        $psi.Arguments = "--input-type=module -e `"$jsCode`""
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
        $psi.CreateNoWindow = $true

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit(8000)) {
            try { $proc.Kill() } catch {}
            return $empty
        }
        $rawJson = $stdoutTask.GetAwaiter().GetResult()
        $null = $stderrTask.GetAwaiter().GetResult()
        if ($proc.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($rawJson)) {
            return $empty
        }

        $items = $rawJson | ConvertFrom-Json
        $byDir = @{}
        $artCount = 0
        foreach ($it in @($items)) {
            $artCount++
            $pDir = [string]$it.projekt_ordner
            if ([string]::IsNullOrWhiteSpace($pDir)) { continue }
            $norm = $pDir.Trim().Replace('/', '\').TrimEnd('\').ToLowerInvariant()
            if (-not $norm) { continue }
            if (-not $byDir.ContainsKey($norm)) {
                $byDir[$norm] = New-Object 'System.Collections.Generic.List[object]'
            }
            [void]$byDir[$norm].Add($it)
        }

        $sortedKeys = @($byDir.Keys | Sort-Object { $_.Length } -Descending)
        return @{
            Available     = $true
            ProjectsByDir = $byDir
            SortedDirs    = [string[]]$sortedKeys
            ArticleCount  = $artCount
        }
    } catch {
        return $empty
    }
}

function Resolve-XcfProjectMatch {
    param(
        [string]$XcfPath,
        [hashtable]$ShopIndex,
        [string]$Print24CategoryHint = ''
    )

    if (-not $ShopIndex -or (-not $ShopIndex.Available) -or $ShopIndex.SortedDirs.Count -eq 0 -or [string]::IsNullOrWhiteSpace($XcfPath)) {
        return [pscustomobject]@{
            Matched          = $false
            MotifId          = ''
            MotifName        = ''
            ProjectDir       = ''
            Articles         = @()
            DetectedCategory = $Print24CategoryHint
        }
    }

    $xcfDir = (Split-Path -Parent $XcfPath).Trim().Replace('/', '\').TrimEnd('\')
    $xcfDirNorm = $xcfDir.ToLowerInvariant()

    $matchedKey = ''
    foreach ($projKey in $ShopIndex.SortedDirs) {
        if ($xcfDirNorm -eq $projKey -or $xcfDirNorm.StartsWith($projKey + '\')) {
            $matchedKey = $projKey
            break
        }
    }

    if (-not $matchedKey) {
        return [pscustomobject]@{
            Matched          = $false
            MotifId          = ''
            MotifName        = ''
            ProjectDir       = ''
            Articles         = @()
            DetectedCategory = $Print24CategoryHint
        }
    }

    $articles = $ShopIndex.ProjectsByDir[$matchedKey].ToArray()
    $first = $articles[0]
    $projDir = ([string]$first.projekt_ordner).Trim().Replace('/', '\').TrimEnd('\')
    $motifId = [string]$first.motif_id
    $motifName = [string]$first.motif_name
    if (-not $motifName) { $motifName = Split-Path -Leaf $projDir }

    # Kategorie-Erkennung für diese konkrete XCF:
    # 1. ★ print24 Pixelmaße, 2. Dateiname/Unterordner, 3. Artikel-Kategorie(n) des Projekts
    $detectedCat = $Print24CategoryHint
    if (-not $detectedCat) {
        $relName = $XcfPath.Substring($projDir.Length).ToLowerInvariant()
        if ($relName -match 'lesezeichen') {
            $detectedCat = 'Lesezeichen'
        } elseif ($relName -match 'geschenkanh|geschenanh|anhänger|anhaenger') {
            $detectedCat = 'Geschenkanhänger'
        } elseif ($relName -match 'kunstdruck|fineart|poster') {
            $detectedCat = 'Kunstdruck'
        } elseif ($relName -match 'klappkarte|grußkarte|grusskarte|postkarte|karte') {
            $detectedCat = 'Grußkarte'
        }
    }
    if (-not $detectedCat) {
        $uniqueCats = @($articles | ForEach-Object { [string]$_.kategorie } | Where-Object { $_ } | Select-Object -Unique)
        if ($uniqueCats.Count -eq 1) {
            $detectedCat = $uniqueCats[0]
        } elseif ($uniqueCats -contains 'Grußkarte') {
            $detectedCat = 'Grußkarte'
        } elseif ($uniqueCats.Count -gt 0) {
            $detectedCat = $uniqueCats[0]
        }
    }

    return [pscustomobject]@{
        Matched          = $true
        MotifId          = $motifId
        MotifName        = $motifName
        ProjectDir       = $projDir
        Articles         = $articles
        DetectedCategory = $detectedCat
    }
}

function Get-BildbearbeitungRoot {
    param([string]$ProjectDir)
    if ($ProjectDir -match '^(.*?)\\1 Karten_Dateien(?:\\|$)') {
        return $Matches[1]
    }
    return 'C:\Users\carme\Desktop\Bildbearbeitung'
}

function Resolve-MockupCategoryDir {
    param([string]$ProjectDir, [string]$Category)
    $mockupsRoot = Join-Path $ProjectDir 'Mockups'
    $candidates = switch ($Category) {
        'Grußkarte'        { @('Karten', 'Grusskarten', 'Grußkarte', 'Grusskarte') }
        'Geschenkanhänger' { @('Geschenkanhänger', 'Geschenanhänger') }
        'Lesezeichen'      { @('Lesezeichen') }
        'Kunstdruck'       { @('Kunstdrucke', 'Kunstdruck', 'Print') }
        default            { @() }
    }
    if ($candidates.Count -eq 0) { return $mockupsRoot }

    foreach ($cand in $candidates) {
        $full = Join-Path $mockupsRoot $cand
        if (Test-Path -LiteralPath $full -PathType Container) {
            return $full
        }
    }
    return (Join-Path $mockupsRoot $candidates[0])
}

function Resolve-SmartExportDirectory {
    param(
        [object]$ProjectMatch,
        [object]$Target,
        [string]$ProfileId
    )
    if (-not $ProjectMatch -or (-not $ProjectMatch.Matched)) {
        return ''
    }

    $bildRoot  = Get-BildbearbeitungRoot -ProjectDir $ProjectMatch.ProjectDir
    $cat       = [string]$ProjectMatch.DetectedCategory
    $colorMode = if ($Target -and $Target.PSObject.Properties['color_mode'] -and $Target.color_mode) { ([string]$Target.color_mode).ToLowerInvariant() } else { 'srgb' }
    $wantCmyk  = $colorMode.StartsWith('cmyk')

    if ($wantCmyk) {
        $p24Root = Join-Path $bildRoot '0 print 24 Vorlagen'
        switch ($cat) {
            'Grußkarte'        { return (Join-Path $p24Root 'Grußkarten\cmyk\fertig') }
            'Geschenkanhänger' { return (Join-Path $p24Root 'Geschenkanhänger\cymk dateien') }
            'Lesezeichen'      { return (Join-Path $p24Root 'Lesezeichen 52x148\cymk dateien') }
            'Kunstdruck'       { return (Join-Path $p24Root 'Kunstdrucke') }
            default            { return '' }
        }
    }

    if ($ProfileId -eq 'fineart_print') {
        $kdDir = Join-Path $bildRoot '0 print 24 Vorlagen\Kunstdrucke'
        if (Test-Path -LiteralPath (Split-Path -Parent $kdDir) -PathType Container) {
            return $kdDir
        }
        return ''
    }

    if ($ProfileId -eq 'freisteller_png') {
        $canvaDir = Join-Path $bildRoot 'canva png'
        if (Test-Path -LiteralPath $canvaDir -PathType Container) {
            return $canvaDir
        }
        return ''
    }

    # Web / Social / Kontroll-JPG / Mockup-Exporte -> <projekt_ordner>\Mockups\<Kategorie>
    return (Resolve-MockupCategoryDir -ProjectDir $ProjectMatch.ProjectDir -Category $cat)
}

function Build-AnalyzedRow {
    param([object]$Info, [bool]$FromCache = $false, [hashtable]$ShopIndex = $null)

    $detailItems = New-Object 'System.Collections.Generic.List[object]'
    $badges = New-Object 'System.Collections.Generic.List[string]'
    $rowTone = ''

    if (-not $Info.IsValid) {
        [void]$badges.Add('❗ Defekt/Unlesbar')
        $detailItems.Add(@{
            label   = 'Lesefehler'
            value   = $Info.Error
            tone    = 'danger'
            explain = 'Die XCF-Signatur oder der Header konnte nicht gelesen werden. Bitte Datei in GIMP prüfen.'
        })
        return [pscustomobject]@{
            Row        = @{
                Path       = $Info.Path
                Name       = $Info.Name
                Bytes      = [long]$Info.FileSize
                SizeText   = Format-Bytes $Info.FileSize
                DimText    = '–'
                Precision  = '–'
                DpiText    = '–'
                LayersText = '–'
                LayerNum   = -1
                CompText   = '–'
                Status     = 'Meta Daten'
                Rating     = '❗ Unlesbar'
                _rowTone   = 'warn'
                _checked   = $false
                _details   = @{ title = $Info.Name; items = $detailItems.ToArray(); actions = @() }
            }
            Is32Bit    = $false
            IsOversized = $false
            IsEmpty    = $false
            IsPoorComp = $false
            HasWarning = $true
        }
    }

    $isHighDepth = ($Info.BitDepth -gt 16)
    $is16Bit     = ($Info.BitDepth -eq 16)
    $isPoorComp  = $false

    # 1. Farbtiefe & Farbprofil
    $profSuffix = if ($Info.ColorProfile) { " · $($Info.ColorProfile)" } else { '' }
    if ($isHighDepth) {
        [void]$badges.Add("❗ $($Info.PrecisionText)")
        $rowTone = 'warn'
        $detailItems.Add(@{
            label   = 'Farbtiefe & Profil'
            value   = "$($Info.PrecisionText)$profSuffix"
            tone    = 'danger'
            explain = "$($Info.PrecisionText) bläht die Datei massiv auf und entsteht oft unbemerkt beim Import. Empfehlung für GIMP-Master-Vorlagen: 16-Bit Ganzzahl (Integer). Erst beim finalen Druck-Export (★ print24) auf 8-Bit + CMYK (ISO Coated v2) reduzieren. Lösung: Datei anhaken und oben unter 'Farbtiefe & Profil' umstellen."
        })
    } elseif ($is16Bit) {
        $explain16 = if ($Info.IsFloat) {
            "16-Bit Fließkomma ist für Master-Vorlagen gut nutzbar (16-Bit Ganzzahl ist für Druckgrafik noch etwas schlanker). Für ★ print24 erst beim Export auf 8-Bit + CMYK umrechnen."
        } else {
            "Optimal für GIMP-Master-Vorlagen! 16-Bit Ganzzahl verhindert Tonwertabrisse in Verläufen. Für ★ print24 erst im Export-Schritt auf 8-Bit + CMYK (ISO Coated v2) wechseln."
        }
        $detailItems.Add(@{
            label   = 'Farbtiefe & Profil'
            value   = "$($Info.PrecisionText)$profSuffix"
            tone    = 'ok'
            explain = $explain16
        })
    } else {
        $detailItems.Add(@{
            label   = 'Farbtiefe & Profil'
            value   = "$($Info.PrecisionText)$profSuffix"
            tone    = 'normal'
            explain = "8-Bit ist schön kompakt und passt direkt für Web/Social Media sowie fertige Layouts. Tipp: Neue, malerische Master-Vorlagen mit feinen Verläufen am besten in 16-Bit Ganzzahl anlegen und erst beim Export auf 8-Bit reduzieren."
        })
    }

    # 2. Zu große Ebenen (> 150 % Leinwandfläche)
    if ($Info.OversizedLayers -gt 0) {
        [void]$badges.Add("⚠ $($Info.OversizedLayers) übergroß")
        if (-not $rowTone) { $rowTone = 'junction' }
        $sampleOver = ($Info.OversizedNames | Select-Object -First 6) -join ', '
        if ($Info.OversizedNames.Count -gt 6) { $sampleOver += ', …' }
        $detailItems.Add(@{
            label   = 'Zu große Ebenen'
            value   = "$($Info.OversizedLayers) Ebene(n) deutlich > Leinwand (${sampleOver})"
            tone    = 'warn'
            explain = "Die Leinwand misst $($Info.Width)×$($Info.Height) px, aber einzelne Ebenen reichen bis $($Info.MaxLayerW)×$($Info.MaxLayerH) px! Unsichtbarer Überstand kostet RAM und Speicherplatz. Lösung: Oben unter 'Ebenen → Zuschneiden' (Textebenen & Gruppen bleiben geschützt)."
        })
    }

    # 3. Absolut leere Ebenen (100 % transparent oder leere Gruppen)
    if ($Info.EmptyLayers -gt 0) {
        [void]$badges.Add("⚠ $($Info.EmptyLayers) leer")
        if (-not $rowTone) { $rowTone = 'junction' }
        $sampleEmpty = ($Info.EmptyNames | Select-Object -First 8) -join ', '
        if ($Info.EmptyNames.Count -gt 8) { $sampleEmpty += ', …' }
        $detailItems.Add(@{
            label   = 'Absolut leere Ebenen'
            value   = "$($Info.EmptyLayers) komplett leer: $sampleEmpty"
            tone    = 'warn'
            explain = "Diese Ebenen enthalten keinen sichtbaren Pixel (100 % Alpha = 0) bzw. sind leere Gruppen. Tipp: Kurz die Namen prüfen (z. B. Hilfsebenen wie 'bleed') – sonst oben unter 'Ebenen → Leere löschen' entfernen."
        })
    }

    # Ebenen-Übersicht & ausgeblendete Ebenen
    if ($Info.LayersInspected) {
        $grpInfo = if ($Info.GroupCount -gt 0) { ", $($Info.GroupCount) Gruppe(n)" } else { '' }
        $txtInfo = if ($Info.TextLayers -gt 0) { ", $($Info.TextLayers) Text" } else { '' }
        $cacheTag = if ($FromCache) { ' (aus Cache)' } else { '' }
        if ($Info.HiddenLayers -ge 2) {
            [void]$badges.Add("⚠ $($Info.HiddenLayers) ausgeblendet")
            $detailItems.Add(@{
                label   = 'Ausgeblendete Ebenen'
                value   = "$($Info.HiddenLayers) von $($Info.LayerCount) unsichtbar$grpInfo$txtInfo$cacheTag"
                tone    = 'warn'
                explain = "Es schlummern $($Info.HiddenLayers) unsichtbare Ebenen in der Datei. Wenn das verworfene Entwürfe sind, spart das Aufräumen in GIMP ordentlich Dateigröße."
            })
        } else {
            $extraCropHint = if ($Info.OversizedLayers -eq 0 -and $Info.OutOfBoundsLayers -gt 0) {
                " ($($Info.OutOfBoundsLayers) Ebene(n) ragen leicht über den Rand und können bei Bedarf zugeschnitten werden.)"
            } else { '' }
            $emptyNote = if (-not $Info.EmptyLayersChecked) {
                " Hinweis: Leere Ebenen wurden in der Schnellsuche noch nicht geprüft – per 'XCF Analyse' nachholen."
            } else { '' }
            $detailItems.Add(@{
                label   = 'Ebenen-Struktur'
                value   = "$($Info.LayerCount) Ebene(n)$grpInfo$txtInfo$cacheTag"
                tone    = 'ok'
                explain = "Saubere Ebenenstruktur$(if ($Info.HiddenLayers -eq 1) { ' (1 Ebene ausgeblendet)' } else { '' }).$extraCropHint$emptyNote"
            })
        }
    } elseif ($Info.IsGz) {
        $detailItems.Add(@{
            label   = 'Ebenen-Analyse (.xcf.gz)'
            value   = 'Im Schnellscan übersprungen'
            tone    = 'normal'
            explain = "Im Schnellscan werden Ebenen noch nicht geprüft. Klicke unten auf 'Tiefenanalyse' (Ergebnis wird dauerhaft gecacht, bis die Datei geändert wird)."
        })
    }

    # 4. Kompression mit einstellbarem Größen-Schwellenwert (⚙ Einstellungen → GIMP Werkstatt, Standard: 150 MB)
    $warnMb = [int][Math]::Max(1, $script:CompressionRecommendMB)
    $dangerMb = $warnMb * 2
    $warnBytes = [long]$warnMb * 1MB
    $dangerBytes = [long]$dangerMb * 1MB
    if ($Info.IsGz -or $Info.CompressionCode -eq 2) {
        $detailItems.Add(@{
            label   = 'Kompression'
            value   = $Info.CompressionText
            tone    = 'ok'
            explain = if ($Info.IsGz) {
                'Optimal verlustfrei als .xcf.gz gepackt – GIMP 3 öffnet und speichert diese Datei direkt.'
            } else {
                'Optimal mit GIMP-interner zlib-Kompression gespeichert – kompakt und trotzdem blitzschnell scanbar!'
            }
        })
    } elseif ($Info.CompressionCode -eq 0) {
        $isPoorComp = $true
        [void]$badges.Add('❗ Unkomprimiert')
        $rowTone = 'warn'
        $detailItems.Add(@{
            label   = 'Kompression'
            value   = 'Keine (unkomprimiert!)'
            tone    = 'danger'
            explain = 'Diese XCF ist komplett unkomprimiert gespeichert! Lösung: Verlustfrei nach .xcf.gz komprimieren oder in GIMP unter Datei → Speichern als → "Bessere, aber langsamere Kompression (zlib)" aktivieren.'
        })
    } elseif ($Info.FileSize -ge $dangerBytes) {
        $isPoorComp = $true
        [void]$badges.Add("❗ RLE ≥${dangerMb} MB")
        $rowTone = 'warn'
        $detailItems.Add(@{
            label   = 'Kompression'
            value   = "Nur Standard-RLE bei $(Format-Bytes $Info.FileSize)"
            tone    = 'danger'
            explain = "Bei großen Dateien ab ${dangerMb} MB ist Standard-RLE ungenügend! Lösung: Oben unter 'Kompression → .xcf.gz' packen (spart meist 25–45 %, 100 % verlustfrei mit SHA-256) oder in GIMP beim Speichern zlib aktivieren."
        })
    } elseif ($Info.FileSize -ge $warnBytes) {
        $isPoorComp = $true
        [void]$badges.Add("⚠ RLE ≥${warnMb} MB")
        if (-not $rowTone) { $rowTone = 'junction' }
        $detailItems.Add(@{
            label   = 'Kompression'
            value   = "Standard-RLE ($(Format-Bytes $Info.FileSize))"
            tone    = 'warn'
            explain = "Ab ${warnMb} MB (änderbar unter ⚙ Einstellungen) lohnt sich eine stärkere Kompression spürbar. Oben unter 'Kompression → .xcf.gz' sparst du typischerweise rund ein Drittel Speicherplatz ohne Qualitätsverlust."
        })
    } else {
        $detailItems.Add(@{
            label   = 'Kompression'
            value   = "Standard-RLE ($(Format-Bytes $Info.FileSize))"
            tone    = 'ok'
            explain = "Unter ${warnMb} MB (änderbar unter ⚙ Einstellungen) ist GIMPs schnelles Standard-RLE völlig ausreichend – kein extra Packen nötig."
        })
    }

    # 5. DPI & ★ print24 Druckmaß-Check
    $p24 = Get-Print24FormatInfo -WidthPx $Info.Width -HeightPx $Info.Height -DpiX $Info.DpiX -HasResolution $Info.HasResolution
    $dpiLow = ($Info.HasResolution -and $Info.DpiX -lt 299.5 -and $p24.MatchName -ne '')
    if ($dpiLow) {
        [void]$badges.Add("⚠ $([Math]::Round($Info.DpiX, 0)) dpi")
        if (-not $rowTone) { $rowTone = 'junction' }
    }
    if ($p24.Text) {
        $dpiExplain = $p24.Text
        if ($dpiLow) {
            $dpiExplain += " Achtung: Die Pixelzahl passt zu ★ print24, aber DPI steht auf $([Math]::Round($Info.DpiX, 0)) – oben unter 'DPI → DPI setzen' in < 1 ms korrigieren!"
        } else {
            $dpiExplain += " Für ★ print24 Export: 8-Bit, CMYK (ISO Coated v2), ≥ 300 dpi, 2 mm Beschnitt."
        }
        $detailItems.Add(@{
            label   = 'DPI & ★ print24 Maß'
            value   = "$($Info.Width)×$($Info.Height) px · $([Math]::Round($Info.DpiX, 0)) dpi"
            tone    = $(if ($dpiLow) { 'warn' } elseif ($p24.MatchName) { 'ok' } else { 'normal' })
            explain = $dpiExplain
        })
    }

    # 6. Shop-Projekt & automatische Export-Zielordner (DATENSTRUKTUR_UND_VERZEICHNISLOGIK.md)
    if ($ShopIndex -and $ShopIndex.Available) {
        $proj = Resolve-XcfProjectMatch -XcfPath $Info.Path -ShopIndex $ShopIndex -Print24CategoryHint $p24.CategoryHint
        if ($proj.Matched) {
            $artLines = New-Object 'System.Collections.Generic.List[string]'
            $sortedArts = @($proj.Articles | Sort-Object kategorie, titel_intern)
            $missingPdfCount = @($sortedArts | Where-Object { -not $_.pdf_vorhanden }).Count
            foreach ($art in ($sortedArts | Select-Object -First 6)) {
                $pdfTag = if ($art.pdf_vorhanden) { '✓ CMYK-PDF' } else { '✗ PDF fehlt' }
                $stockTag = if ($null -ne $art.ist -and $null -ne $art.soll) { ", Bestand $($art.ist)/$($art.soll)" } else { '' }
                [void]$artLines.Add("• $($art.kategorie): $($art.titel_intern) [$pdfTag$stockTag]")
            }
            if ($sortedArts.Count -gt 6) {
                [void]$artLines.Add("… und $($sortedArts.Count - 6) weitere Artikel")
            }

            $cmykPreview = Resolve-SmartExportDirectory -ProjectMatch $proj -Target ([pscustomobject]@{ color_mode = 'cmyk_isocoated_v2'; format = 'pdf' }) -ProfileId 'print24_cmyk_pdf'
            $mockPreview = Resolve-SmartExportDirectory -ProjectMatch $proj -Target ([pscustomobject]@{ color_mode = 'srgb'; format = 'jpg' }) -ProfileId 'social_multi'
            $catLabel = if ($proj.DetectedCategory) { $proj.DetectedCategory } else { 'nicht eindeutig' }

            $projExplain = "Ordner: $($proj.ProjectDir) | Erkannte Kategorie: $catLabel`n" + ($artLines -join "`n")
            $autoParts = New-Object 'System.Collections.Generic.List[string]'
            if ($cmykPreview) { [void]$autoParts.Add("★ print24 CMYK → $cmykPreview") }
            if ($mockPreview) { [void]$autoParts.Add("Social/Mockup → $mockPreview") }
            if ($autoParts.Count -gt 0) {
                $projExplain += "`nAuto-Export: " + ($autoParts -join ' | ')
            }

            $detailItems.Add(@{
                label   = 'Shop-Projekt'
                value   = "$($proj.MotifName) (#$($proj.MotifId)) · $($sortedArts.Count) Artikel"
                tone    = $(if ($missingPdfCount -gt 0) { 'warn' } else { 'ok' })
                explain = $projExplain
            })
        } else {
            $detailItems.Add(@{
                label   = 'Shop-Projekt'
                value   = 'Kein Projekt zugeordnet'
                tone    = 'normal'
                explain = 'Diese XCF gehört zu keinem bekannten Projektordner in shop_bestand.db – alle Standard-Logiken & Export direkt neben die XCF bleiben wie gewohnt.'
            })
        }
    }

    $rating = if ($badges.Count -gt 0) {
        $badges -join ' · '
    } elseif ($Info.IsGz -or $Info.CompressionCode -eq 2) {
        '✓ Optimal (komprimiert)'
    } else {
        '✓ OK'
    }

    # --- Kompakte Einzeldatei-Aktionen (immer 4 Buttons für symmetrisches 2×2-Raster rechts) ---
    $actions = New-Object 'System.Collections.Generic.List[object]'
    $actions.Add(@{ label = 'In GIMP öffnen';     type   = 'openFile' })
    $actions.Add(@{ label = 'Im Explorer zeigen'; action = 'OpenExportFolder' })
    $actions.Add(@{ label = 'Skalieren';          action = 'ScaleXcfDialog'; style = 'accent' })
    $actions.Add(@{
        label  = 'Tiefenanalyse'
        action = $(if ($Info.IsGz) { 'DeepInspectGz' } else { 'AnalyzeSelected' })
        style  = 'primary'
    })

    $layersCol = if ($Info.LayersInspected) {
        $parts = @("$($Info.LayerCount)")
        if ($Info.EmptyLayers -gt 0) { $parts += "$($Info.EmptyLayers) leer" }
        elseif ($Info.HiddenLayers -gt 0) { $parts += "$($Info.HiddenLayers) aus" }
        if ($parts.Count -gt 1) { "$($parts[0]) ($($parts[1]))" } else { $parts[0] }
    } else { '–' }

    $statusText = if ($Info.IsGz) {
        if ($Info.LayersInspected) { 'Deepscan' } else { 'Meta Daten' }
    } else {
        if ($Info.EmptyLayersChecked) { 'Scan' } else { 'Meta Daten' }
    }

    return [pscustomobject]@{
        Row         = @{
            Path       = $Info.Path
            Name       = $Info.Name
            Bytes      = [long]$Info.FileSize
            SizeText   = Format-Bytes $Info.FileSize
            DimText    = "$($Info.Width)×$($Info.Height)"
            Precision  = $Info.PrecisionText
            DpiText    = "$([Math]::Round($Info.DpiX, 0))"
            LayersText = $layersCol
            LayerNum   = [int]$Info.LayerCount
            CompText   = $Info.CompressionText
            Status     = $statusText
            Rating     = $rating
            _rowTone   = $rowTone
            _checked   = $false
            _details   = @{
                title   = $Info.Name
                items   = $detailItems.ToArray()
                actions = $actions.ToArray()
            }
        }
        Is32Bit     = $isHighDepth
        IsOversized = ($Info.OversizedLayers -gt 0)
        IsEmpty     = ($Info.EmptyLayers -gt 0)
        IsPoorComp  = $isPoorComp
        HasWarning  = ($badges.Count -gt 0)
    }
}

function Invoke-ScanXcf {
    param([string]$WorkingDir, [bool]$IncludeSubfolders)

    if (-not $WorkingDir -or -not (Test-Path -LiteralPath $WorkingDir -PathType Container)) {
        throw "Arbeitsverzeichnis existiert nicht: $WorkingDir"
    }

    Ensure-XcfReaderLoaded
    Send-Progress -1 "Suche XCF-Dateien in $WorkingDir…"

    $searchOpt = if ($IncludeSubfolders) { [System.IO.SearchOption]::AllDirectories } else { [System.IO.SearchOption]::TopDirectoryOnly }
    $filePaths = New-Object 'System.Collections.Generic.List[string]'
    try {
        foreach ($f in [System.IO.Directory]::EnumerateFiles($WorkingDir, '*', $searchOpt)) {
            if ($f.EndsWith('.xcf', [System.StringComparison]::OrdinalIgnoreCase) -or
                $f.EndsWith('.xcf.gz', [System.StringComparison]::OrdinalIgnoreCase)) {
                [void]$filePaths.Add($f)
            }
        }
    } catch {
        # Fallback if a protected subfolder denies access during EnumerateFiles
        $gci = if ($IncludeSubfolders) {
            Get-ChildItem -LiteralPath $WorkingDir -File -Recurse -ErrorAction SilentlyContinue
        } else {
            Get-ChildItem -LiteralPath $WorkingDir -File -ErrorAction SilentlyContinue
        }
        foreach ($item in $gci) {
            if ($item.Name -match '\.xcf(\.gz)?$') {
                [void]$filePaths.Add($item.FullName)
            }
        }
    }

    $totalFiles = $filePaths.Count
    $rawInfos = New-Object 'System.Collections.Generic.List[object]'
    $chunkSize = 80
    for ($offset = 0; $offset -lt $totalFiles; $offset += $chunkSize) {
        $take = [Math]::Min($chunkSize, $totalFiles - $offset)
        $pct = [int][Math]::Round(($offset * 100.0) / [Math]::Max(1, $totalFiles))
        Send-Progress $pct "Lese Meta Daten ($offset/$totalFiles)…"
        $slice = New-Object string[] $take
        for ($k = 0; $k -lt $take; $k++) { $slice[$k] = $filePaths[$offset + $k] }
        $batchRes = [CToolsXcf.XcfReader]::InspectBatch($slice, 8, $false)
        foreach ($r in $batchRes) { [void]$rawInfos.Add($r) }
    }

    [long]$totalBytes = 0
    [int]$count32 = 0
    [int]$countOver = 0
    [int]$countEmpty = 0
    [int]$countComp = 0
    [int]$countWarn = 0

    $gzCache = Load-GzCache
    $shopIndex = Load-ShopProjectIndex
    $built = New-Object 'System.Collections.Generic.List[object]'
    foreach ($inf in ($rawInfos | Sort-Object FileSize -Descending)) {
        $totalBytes += $inf.FileSize
        $cacheHit = $false
        if ($inf.IsValid -and ((-not $inf.LayersInspected) -or (-not $inf.EmptyLayersChecked))) {
            $cacheHit = Apply-GzCacheToInfo -Info $inf -Cache $gzCache
        }
        $b = Build-AnalyzedRow -Info $inf -FromCache $cacheHit -ShopIndex $shopIndex
        [void]$built.Add($b.Row)
        if ($b.Is32Bit)     { $count32++ }
        if ($b.IsOversized) { $countOver++ }
        if ($b.IsEmpty)     { $countEmpty++ }
        if ($b.IsPoorComp)  { $countComp++ }
        if ($b.HasWarning)  { $countWarn++ }
    }

    $stats = @(
        @{
            label = 'XCF-Bestand'
            value = "$totalFiles ($(Format-Bytes $totalBytes))"
            sub   = $(if ($IncludeSubfolders) { 'Inkl. Unterordner' } else { 'Nur Hauptordner' })
            tone  = 'normal'
        }
        @{
            label = 'Farbtiefe > 16-Bit'
            value = "$count32 Datei(en)"
            sub   = 'Empfehlung Master: 16-Bit int'
            tone  = $(if ($count32 -gt 0) { 'danger' } else { 'ok' })
        }
        @{
            label = 'Ebenen-Probleme'
            value = "$countOver übergroß · $countEmpty leer"
            sub   = 'Leere Ebenen per XCF Analyse prüfen'
            tone  = $(if (($countOver + $countEmpty) -gt 0) { 'warn' } else { 'ok' })
        }
        @{
            label = 'Kompression nötig'
            value = "$countComp Datei(en)"
            sub   = "Unkomprimiert oder RLE ≥ $($script:CompressionRecommendMB) MB"
            tone  = $(if ($countComp -gt 0) { 'warn' } else { 'ok' })
        }
    )

    Send-Event @{ type = 'stats'; items = $stats }
    Send-Event @{
        type       = 'table'
        selectable = $true
        filterable = $true
        keyField   = 'Path'
        columns    = @(
            @{ field = 'Name';       header = 'XCF-Datei';   width = 225 }
            @{ field = 'SizeText';   header = 'Größe';       width = 80;  sortField = 'Bytes' }
            @{ field = 'DimText';    header = 'Maße (px)';   width = 92 }
            @{ field = 'Precision';  header = 'Farbtiefe';   width = 88 }
            @{ field = 'DpiText';    header = 'DPI';         width = 48 }
            @{ field = 'LayersText'; header = 'Ebenen';      width = 85;  sortField = 'LayerNum' }
            @{ field = 'CompText';   header = 'Kompr.';      width = 80 }
            @{ field = 'Status';     header = 'Status';      width = 82 }
            @{ field = 'Rating';     header = 'Diagnose';    width = 0 }
        )
        rows       = $built.ToArray()
    }
    Send-Log "XCF-Suche fertig: $totalFiles Datei(en) ($(Format-Bytes $totalBytes)) | $count32× >16-Bit, $countOver× übergroße Ebenen, $countEmpty× leere Ebenen, $countComp× Kompressionsbedarf." 'ok'
    Send-Progress 100 "$totalFiles XCF-Datei(en) geladen – filtern & Auswahl per 'XCF Analyse' tiefenprüfen."
}

function Get-SelectedFilePaths {
    param([object]$Context)
    $list = New-Object 'System.Collections.Generic.List[string]'
    if ($Context.PSObject.Properties['selectedItems'] -and $null -ne $Context.selectedItems) {
        foreach ($it in @($Context.selectedItems)) {
            $p = ''
            if ($it -is [string]) {
                $p = $it
            } elseif ($it.PSObject.Properties['key'] -and $it.key) {
                $p = [string]$it.key
            } elseif ($it.PSObject.Properties['row'] -and $it.row -and $it.row.PSObject.Properties['Path']) {
                $p = [string]$it.row.Path
            }
            if ($p -and (Test-Path -LiteralPath $p -PathType Leaf) -and (-not $list.Contains($p))) {
                [void]$list.Add($p)
            }
        }
    }
    return $list.ToArray()
}

function Invoke-GimpEngine {
    param([hashtable]$JobPayload)

    $gimpExe = Find-GimpConsole
    $enginePy = Join-Path $ScriptDir 'gimp_engine.py'
    if (-not (Test-Path -LiteralPath $enginePy)) {
        throw "GIMP-Engine-Skript fehlt: $enginePy"
    }

    $guid = [Guid]::NewGuid().ToString('N')
    $jobFile = Join-Path ([System.IO.Path]::GetTempPath()) "ctools_xcf_job_$guid.json"
    $resFile = Join-Path ([System.IO.Path]::GetTempPath()) "ctools_xcf_res_$guid.json"
    $JobPayload['result_file'] = $resFile
    $JobPayload['tool_dir'] = $ScriptDir

    try {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($jobFile, ($JobPayload | ConvertTo-Json -Depth 12), $utf8NoBom)

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $gimpExe
        $psi.Arguments = '-i --quit --batch-interpreter=python-fu-eval -b "import os; exec(open(os.environ[''CTOOLS_GIMP_SCRIPT''], encoding=''utf-8'').read())"'
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
        $psi.CreateNoWindow = $true
        $psi.EnvironmentVariables['CTOOLS_GIMP_JOB'] = $jobFile
        $psi.EnvironmentVariables['CTOOLS_GIMP_SCRIPT'] = $enginePy

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()

        # Drain stderr asynchronously to prevent pipe deadlocks
        $stderrTask = $proc.StandardError.ReadToEndAsync()

        while (-not $proc.StandardOutput.EndOfStream) {
            $line = $proc.StandardOutput.ReadLine()
            if ($null -eq $line) { break }
            if ($line.StartsWith('CTOOLS_EVENT:')) {
                $jsonPart = $line.Substring(13)
                [Console]::Out.WriteLine($jsonPart)
                [Console]::Out.Flush()
            }
        }
        $proc.WaitForExit()
        $stderrText = $stderrTask.GetAwaiter().GetResult()

        if (-not (Test-Path -LiteralPath $resFile)) {
            $errHint = if ($stderrText) { "`n$stderrText" } else { '' }
            throw "GIMP Console hat kein Ergebnis zurückgeliefert (ExitCode $($proc.ExitCode)).$errHint"
        }

        $resObj = [System.IO.File]::ReadAllText($resFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if (-not $resObj.success) {
            throw "GIMP-Verarbeitung fehlgeschlagen: $($resObj.error)"
        }
        return $resObj
    } finally {
        if (Test-Path -LiteralPath $jobFile) { Remove-Item -LiteralPath $jobFile -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $resFile) { Remove-Item -LiteralPath $resFile -Force -ErrorAction SilentlyContinue }
    }
}

function Get-ExportProfileById {
    param([string]$ProfileId)
    $profFile = Join-Path $ScriptDir 'export_profiles.json'
    if (-not (Test-Path -LiteralPath $profFile)) {
        throw "Export-Profildatei fehlt: $profFile"
    }
    $cfg = [System.IO.File]::ReadAllText($profFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    foreach ($p in @($cfg.profiles)) {
        if ([string]$p.id -eq $ProfileId) { return $p }
    }
    throw "Unbekanntes Export-Profil: '$ProfileId'"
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

    # Gegenprüfung der entpackten XCF-Signatur vor optionalem Löschen
    Ensure-XcfReaderLoaded
    $chk = [CToolsXcf.XcfReader]::Inspect($targetPath)
    if (-not $chk.IsValid) {
        Remove-Item -LiteralPath $targetPath -Force -ErrorAction SilentlyContinue
        throw "Entpackte Datei hat keinen gültigen XCF-Header – Vorgang abgebrochen, .xcf.gz bleibt erhalten!"
    }

    if ($DeleteOriginal) { Remove-Item -LiteralPath $SourcePath -Force }
    Send-Log "$Prefix Entpackt: $(Split-Path $targetPath -Leaf) ($(Format-Bytes (Get-Item -LiteralPath $targetPath).Length))" 'ok'
}

function Invoke-ModifyXcfBatch {
    param(
        [string[]]$Paths,
        [hashtable]$Options,
        [string]$Title,
        [string]$WorkingDir,
        [bool]$IncludeSubfolders
    )
    if ($Paths.Count -eq 0) { throw 'Keine XCF-Datei(en) ausgewählt.' }
    Send-Progress -1 "Starte GIMP 3 Console für $($Paths.Count) Datei(en)…"
    $Options['mode'] = 'modify_xcf'
    $Options['files'] = $Paths

    $res = Invoke-GimpEngine -JobPayload $Options
    Invoke-ScanXcf -WorkingDir $WorkingDir -IncludeSubfolders $IncludeSubfolders

    $savedTxt = if ($res.saved_bytes -ne 0) { "`nSpeicher-Differenz: $(Format-Bytes ([long]$res.saved_bytes)) gespart" } else { '' }
    Send-Event @{
        type  = 'message'
        level = $(if ($res.err_count -gt 0) { 'warn' } else { 'info' })
        title = $Title
        text  = "GIMP-Console-Verarbeitung abgeschlossen.`nGeändert: $($res.ok_count)`nBereits optimal (übersprungen): $($res.skip_count)`nFehler: $($res.err_count)$savedTxt"
    }
}

function Get-CommonDirectory {
    param([string[]]$FilePaths)
    $dirs = @($FilePaths | Where-Object { $_ } | ForEach-Object { Split-Path -Parent $_ } | Select-Object -Unique)
    if ($dirs.Count -eq 0) { return '' }
    if ($dirs.Count -eq 1) { return $dirs[0] }

    $parts = $dirs[0].TrimEnd('\') -split '\\'
    $commonLen = $parts.Length
    for ($i = 1; $i -lt $dirs.Count; $i++) {
        $other = $dirs[$i].TrimEnd('\') -split '\\'
        $max = [Math]::Min($commonLen, $other.Length)
        $m = 0
        while ($m -lt $max -and [string]::Equals($parts[$m], $other[$m], [System.StringComparison]::OrdinalIgnoreCase)) {
            $m++
        }
        $commonLen = $m
        if ($commonLen -eq 0) { break }
    }
    if ($commonLen -le 0) { return $dirs[0] }
    $cand = ($parts[0..($commonLen - 1)] -join '\')
    if ($cand -match '^[A-Za-z]:$') { $cand += '\' }
    if (Test-Path -LiteralPath $cand -PathType Container) { return $cand }
    return $dirs[0]
}

function Invoke-ExportWithProfile {
    param(
        [string[]]$Paths,
        [string]$ProfileId,
        [string]$CustomOutDir,
        [bool]$OpenFolder = $true,
        [string]$TargetMode = 'auto'
    )
    if ($Paths.Count -eq 0) { throw 'Keine XCF-Datei(en) für den Export ausgewählt.' }
    $prof = Get-ExportProfileById -ProfileId $ProfileId

    Send-Log "Starte Multi-Export '$($prof.label)' für $($Paths.Count) Datei(en)…" 'info'
    Send-Progress -1 "Starte GIMP 3 Console Export ($($prof.label))…"

    $cleanOut = ''
    if ($CustomOutDir -and $CustomOutDir.Trim() -ne '' -and $CustomOutDir.Trim() -ne '{workingDir}') {
        $cleanOut = $CustomOutDir.Trim()
    }

    $fileTargetDirs = @{}
    if (-not $cleanOut -and $TargetMode -eq 'auto') {
        $shopIndex = Load-ShopProjectIndex
        if ($shopIndex.Available) {
            Ensure-XcfReaderLoaded
            $targetsArr = @($prof.targets)
            foreach ($fp in $Paths) {
                $catHint = ''
                try {
                    $metaInf = [CToolsXcf.XcfReader]::Inspect($fp, $false)
                    if ($metaInf.IsValid) {
                        $p24Inf = Get-Print24FormatInfo -WidthPx $metaInf.Width -HeightPx $metaInf.Height -DpiX $metaInf.DpiX -HasResolution $metaInf.HasResolution
                        $catHint = $p24Inf.CategoryHint
                    }
                } catch {}

                $proj = Resolve-XcfProjectMatch -XcfPath $fp -ShopIndex $shopIndex -Print24CategoryHint $catHint
                if ($proj.Matched) {
                    $dirList = New-Object 'System.Collections.Generic.List[string]'
                    foreach ($tgt in $targetsArr) {
                        $smartDir = Resolve-SmartExportDirectory -ProjectMatch $proj -Target $tgt -ProfileId $ProfileId
                        [void]$dirList.Add($smartDir)
                    }
                    $resolvedArr = $dirList.ToArray()
                    $fileTargetDirs[$fp] = $resolvedArr
                    $nonEmpty = @($resolvedArr | Where-Object { $_ } | Select-Object -Unique)
                    if ($nonEmpty.Count -gt 0) {
                        Send-Log "Auto-Zielordner für $(Split-Path $fp -Leaf) ($($proj.MotifName) / $($proj.DetectedCategory)): $($nonEmpty -join ' | ')" 'info'
                    }
                }
            }
        }
    }

    $res = Invoke-GimpEngine -JobPayload @{
        mode              = 'export_profile'
        files             = $Paths
        profile           = $prof
        custom_output_dir = $cleanOut
        file_target_dirs  = $fileTargetDirs
        overwrite_exports = $false
        gs_exe            = (Find-GhostscriptExe)
    }

    [string[]]$exportedList = @()
    if ($res.PSObject.Properties['exported_paths'] -and $null -ne $res.exported_paths) {
        $exportedList = @($res.exported_paths | ForEach-Object { [string]$_ } | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) })
    }

    $uniqueDirs = @($exportedList | ForEach-Object { Split-Path -Parent $_ } | Where-Object { $_ } | Select-Object -Unique)
    $commonDir = Get-CommonDirectory -FilePaths $exportedList
    $fileLines = New-Object 'System.Collections.Generic.List[string]'
    $shown = 0
    foreach ($ep in $exportedList) {
        $shown++
        if ($shown -le 10) {
            $sz = Format-Bytes ((Get-Item -LiteralPath $ep).Length)
            if ($uniqueDirs.Count -gt 1) {
                $parentLeaf = Split-Path -Leaf (Split-Path -Parent $ep)
                [void]$fileLines.Add("• $(Split-Path $ep -Leaf) ($sz) → $parentLeaf\")
            } else {
                [void]$fileLines.Add("• $(Split-Path $ep -Leaf) ($sz)")
            }
        }
    }
    if ($exportedList.Count -gt 10) {
        [void]$fileLines.Add("… und $($exportedList.Count - 10) weitere Datei(en)")
    }

    if ($OpenFolder -and $exportedList.Count -gt 0) {
        try {
            if ($exportedList.Count -eq 1) {
                Start-Process -FilePath 'explorer.exe' -ArgumentList "/select,`"$($exportedList[0])`""
            } elseif ($uniqueDirs.Count -le 2) {
                foreach ($ud in $uniqueDirs) {
                    if (Test-Path -LiteralPath $ud -PathType Container) {
                        Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$ud`""
                    }
                }
            } elseif ($commonDir -and (Test-Path -LiteralPath $commonDir -PathType Container)) {
                Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$commonDir`""
            }
        } catch {}
    }

    $dirLine = if ($uniqueDirs.Count -gt 1) {
        "`nZielordner:`n" + (($uniqueDirs | ForEach-Object { "  → $_" }) -join "`n")
    } elseif ($commonDir) {
        "`nZielordner: $commonDir"
    } else { '' }
    $listBlock = if ($fileLines.Count -gt 0) { "`n`nErzeugte Dateien:`n" + ($fileLines -join "`n") } else { '' }
    $errLine = if ([int]$res.err_count -gt 0) { "`nFehler: $($res.err_count)" } else { '' }

    Send-Progress 100 "Export abgeschlossen ($($res.exported_total) Zieldatei(en) erzeugt)."
    Send-Event @{
        type  = 'message'
        level = $(if ($res.err_count -gt 0) { 'warn' } else { 'info' })
        title = 'XCF Multi-Export'
        text  = "Profil: $($prof.label)`nVerarbeitete XCFs: $($res.ok_count)$errLine$dirLine$listBlock"
    }
}

function Invoke-FastSetDpiBatch {
    param(
        [string[]]$Paths,
        [double]$Dpi,
        [string]$Title,
        [string]$WorkingDir,
        [bool]$IncludeSubfolders
    )
    if ($Paths.Count -eq 0) { throw 'Keine XCF-Datei(en) ausgewählt.' }
    Ensure-XcfReaderLoaded

    $ok = 0; $skip = 0; $err = 0
    $fallback = New-Object 'System.Collections.Generic.List[string]'
    $idx = 0
    foreach ($fp in $Paths) {
        $idx++
        $leaf = Split-Path $fp -Leaf
        $pct = [int][Math]::Round((($idx - 1) * 100.0) / $Paths.Count)
        Send-Progress $pct "Setze DPI ($idx/$($Paths.Count)): $leaf"
        try {
            $rc = [CToolsXcf.XcfReader]::PatchDpiInPlace($fp, [float]$Dpi, [float]$Dpi)
            if ($rc -eq 0) {
                $ok++
                Send-Log "[$idx/$($Paths.Count)] DPI → $([Math]::Round($Dpi, 0)) (Header-Patch): $leaf" 'ok'
            } elseif ($rc -eq 1) {
                $skip++
                Send-Log "[$idx/$($Paths.Count)] Übersprungen (bereits $([Math]::Round($Dpi, 0)) dpi): $leaf" 'info'
            } else {
                [void]$fallback.Add($fp)
            }
        } catch {
            $err++
            Send-Log "[$idx/$($Paths.Count)] Fehler bei DPI-Patch ($leaf): $($_.Exception.Message)" 'warn'
        }
    }

    if ($fallback.Count -gt 0) {
        Send-Log "Starte GIMP-Fallback für $($fallback.Count) Datei(en) (.xcf.gz oder ohne DPI-Tag)…" 'info'
        $res = Invoke-GimpEngine -JobPayload @{
            mode        = 'modify_xcf'
            files       = $fallback.ToArray()
            dpi         = $Dpi
            keep_backup = $false
        }
        $ok   += [int]$res.ok_count
        $skip += [int]$res.skip_count
        $err  += [int]$res.err_count
    }

    Invoke-ScanXcf -WorkingDir $WorkingDir -IncludeSubfolders $IncludeSubfolders
    Send-Event @{
        type  = 'message'
        level = $(if ($err -gt 0) { 'warn' } else { 'info' })
        title = $Title
        text  = "Druckauflösung auf $([Math]::Round($Dpi, 0)) dpi gesetzt.`nGeändert: $ok`nBereits passend: $skip`nFehler: $err"
    }
}

try {
    $ctx = [System.IO.File]::ReadAllText($ContextFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $action = [string]$ctx.action
    $workingDir = [string]$ctx.workingDir

    $script:CompressionRecommendMB = 150
    if ($ctx.PSObject.Properties['settings'] -and $null -ne $ctx.settings -and
        $ctx.settings.PSObject.Properties['compressionRecommendMB'] -and $null -ne $ctx.settings.compressionRecommendMB) {
        $cfgMb = [int][Math]::Round([double]$ctx.settings.compressionRecommendMB, 0)
        if ($cfgMb -ge 1) { $script:CompressionRecommendMB = $cfgMb }
    }

    $p = $ctx.params
    $includeSub      = ($p -and $p.PSObject.Properties['includeSubfolders'] -and $p.includeSubfolders -eq $true)
    $backupPrecision = ($p -and $p.PSObject.Properties['backupPrecision'] -and $p.backupPrecision -eq $true)
    $backupCrop      = ($p -and $p.PSObject.Properties['backupCrop'] -and $p.backupCrop -eq $true)
    $targetPrec      = if ($p -and $p.PSObject.Properties['targetPrecision'] -and $p.targetPrecision) { [string]$p.targetPrecision } else { 'u16_non_linear' }
    $targetProf      = if ($p -and $p.PSObject.Properties['targetProfile'] -and $p.targetProfile) { [string]$p.targetProfile } else { 'keep' }
    $targetDpi       = if ($p -and $p.PSObject.Properties['targetDpi'] -and $p.targetDpi) { [double]$p.targetDpi } else { 300.0 }
    $exportProf      = if ($p -and $p.PSObject.Properties['exportProfile'] -and $p.exportProfile) { [string]$p.exportProfile } else { 'print24_cmyk_pdf' }
    $exportTargetMode = if ($p -and $p.PSObject.Properties['exportTargetMode'] -and $p.exportTargetMode) { [string]$p.exportTargetMode } else { 'auto' }
    $exportDir       = if ($p -and $p.PSObject.Properties['exportDir'] -and $p.exportDir) { [string]$p.exportDir } else { '' }
    $openExpDir      = if ($p -and $p.PSObject.Properties['openExportFolder']) { ($p.openExportFolder -eq $true) } else { $true }

    switch ($action) {
        'ScanXcf' {
            Invoke-ScanXcf -WorkingDir $workingDir -IncludeSubfolders $includeSub
        }

        'AnalyzeSelected' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            if ($paths.Count -eq 0) { throw 'Keine XCF-Datei(en) für die Analyse ausgewählt.' }

            $cache = Load-GzCache
            $okScan = 0; $okDeep = 0; $err = 0; $idx = 0
            foreach ($fp in $paths) {
                $idx++
                $leaf = Split-Path $fp -Leaf
                $pct = [int][Math]::Round((($idx - 1) * 100.0) / $paths.Count)
                $isGzFile = $fp.EndsWith('.xcf.gz', [System.StringComparison]::OrdinalIgnoreCase)
                $modeTag = if ($isGzFile) { 'Deepscan' } else { 'Scan' }
                Send-Progress $pct "XCF Analyse [$modeTag] ($idx/$($paths.Count)): $leaf…"
                try {
                    $sw = [System.Diagnostics.Stopwatch]::StartNew()
                    $di = if ($isGzFile) {
                        Invoke-DeepInspectGzFile -GzPath $fp -Cache $cache
                    } else {
                        Invoke-FullScanXcfFile -XcfPath $fp -Cache $cache
                    }
                    $sw.Stop()
                    if ($isGzFile) { $okDeep++ } else { $okScan++ }
                    Send-Log "[$idx/$($paths.Count)] $modeTag OK: $leaf | $($di.LayerCount) Ebene(n), $($di.OversizedLayers) übergroß, $($di.EmptyLayers) leer, $($di.HiddenLayers) ausgeblendet ($([Math]::Round($sw.Elapsed.TotalSeconds, 1)) s)" 'ok'
                } catch {
                    $err++
                    Send-Log "[$idx/$($paths.Count)] Fehler bei $modeTag ($leaf): $($_.Exception.Message)" 'warn'
                }
            }
            Save-GzCache -Cache $cache
            Invoke-ScanXcf -WorkingDir $workingDir -IncludeSubfolders $includeSub
            if ($err -gt 0) {
                Send-Event @{
                    type  = 'message'
                    level = 'warn'
                    title = 'GIMP Werkstatt – XCF Analyse'
                    text  = "Analyse abgeschlossen (Tabelle aktualisiert).`nScan (.xcf): $okScan`nDeepscan (.xcf.gz): $okDeep`nFehler: $err"
                }
            }
        }

        'DeepInspectGz' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx | Where-Object { $_.EndsWith('.xcf.gz', [System.StringComparison]::OrdinalIgnoreCase) })
            if ($paths.Count -eq 0) { throw 'Keine .xcf.gz-Datei(en) für die Tiefenanalyse ausgewählt.' }

            $gzCache = Load-GzCache
            $ok = 0; $err = 0; $idx = 0
            foreach ($fp in $paths) {
                $idx++
                $leaf = Split-Path $fp -Leaf
                $pct = [int][Math]::Round((($idx - 1) * 100.0) / $paths.Count)
                Send-Progress $pct "Tiefenanalyse ($idx/$($paths.Count)): $leaf…"
                try {
                    $sw = [System.Diagnostics.Stopwatch]::StartNew()
                    $di = Invoke-DeepInspectGzFile -GzPath $fp -Cache $gzCache
                    $sw.Stop()
                    $ok++
                    Send-Log "[$idx/$($paths.Count)] Tiefenanalyse OK: $leaf | $($di.LayerCount) Ebene(n), $($di.OversizedLayers) übergroß, $($di.EmptyLayers) leer, $($di.HiddenLayers) ausgeblendet ($([Math]::Round($sw.Elapsed.TotalSeconds, 1)) s, gecacht)" 'ok'
                } catch {
                    $err++
                    Send-Log "[$idx/$($paths.Count)] Fehler bei Tiefenanalyse ($leaf): $($_.Exception.Message)" 'warn'
                }
            }
            Save-GzCache -Cache $gzCache
            Invoke-ScanXcf -WorkingDir $workingDir -IncludeSubfolders $includeSub
            if ($err -gt 0) {
                Send-Event @{
                    type  = 'message'
                    level = 'warn'
                    title = 'XCF-Tiefenanalyse (.xcf.gz)'
                    text  = "Tiefenanalyse abgeschlossen.`nErfolgreich (gecacht): $ok`nFehler: $err"
                }
            }
        }

        'BatchChangePrecision' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            if ($targetPrec -eq 'keep' -and $targetProf -eq 'keep') {
                throw "Bitte oben im Ribbon eine Ziel-Farbtiefe oder ein Farbprofil auswählen (aktuell steht beides auf 'Unverändert')."
            }
            Invoke-ModifyXcfBatch -Paths $paths -WorkingDir $workingDir -IncludeSubfolders $includeSub `
                -Title 'Farbtiefe & Farbprofil' `
                -Options @{
                    precision     = $targetPrec
                    color_profile = $targetProf
                    keep_backup   = $backupPrecision
                }
        }

        'QuickFix16Bit' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            Invoke-ModifyXcfBatch -Paths $paths -WorkingDir $workingDir -IncludeSubfolders $includeSub `
                -Title '16-Bit Ganzzahl (Master)' `
                -Options @{
                    precision     = 'u16_non_linear'
                    color_profile = 'keep'
                    keep_backup   = $backupPrecision
                }
        }

        'CropLayersBatch' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            Invoke-ModifyXcfBatch -Paths $paths -WorkingDir $workingDir -IncludeSubfolders $includeSub `
                -Title 'Ebenen auf Bildgröße zuschneiden' `
                -Options @{
                    crop_oversized = $true
                    keep_backup    = $backupCrop
                }
        }

        'DeleteEmptyLayersBatch' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            Invoke-ModifyXcfBatch -Paths $paths -WorkingDir $workingDir -IncludeSubfolders $includeSub `
                -Title 'Leere Ebenen löschen' `
                -Options @{
                    delete_empty = $true
                    keep_backup  = $false
                }
        }

        'SetDpiBatch' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            Invoke-FastSetDpiBatch -Paths $paths -Dpi $targetDpi -Title "Druckauflösung ($([Math]::Round($targetDpi, 0)) dpi)" `
                -WorkingDir $workingDir -IncludeSubfolders $includeSub
        }

        'Set300DpiBatch' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            Invoke-FastSetDpiBatch -Paths $paths -Dpi 300.0 -Title 'Druckauflösung (300 dpi)' `
                -WorkingDir $workingDir -IncludeSubfolders $includeSub
        }

        'ExportBatch' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            Invoke-ExportWithProfile -Paths $paths -ProfileId $exportProf -CustomOutDir $exportDir -OpenFolder $openExpDir -TargetMode $exportTargetMode
        }

        'ExportPrint24Pdf' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            Invoke-ExportWithProfile -Paths $paths -ProfileId 'print24_cmyk_pdf' -CustomOutDir $exportDir -OpenFolder $openExpDir -TargetMode $exportTargetMode
        }

        'ExportPrint24Cmyk' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            Invoke-ExportWithProfile -Paths $paths -ProfileId 'print24_cmyk_tiff' -CustomOutDir $exportDir -OpenFolder $openExpDir -TargetMode $exportTargetMode
        }

        'ExportSocialPack' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            Invoke-ExportWithProfile -Paths $paths -ProfileId 'social_multi' -CustomOutDir $exportDir -OpenFolder $openExpDir -TargetMode $exportTargetMode
        }

        'ExportKombiPack' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            Invoke-ExportWithProfile -Paths $paths -ProfileId 'kombi_print_social' -CustomOutDir $exportDir -OpenFolder $openExpDir -TargetMode $exportTargetMode
        }

        'OpenExportFolder' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            if ($paths.Count -eq 0) { throw 'Keine Datei ausgewählt.' }
            Start-Process -FilePath 'explorer.exe' -ArgumentList "/select,`"$($paths[0])`""
            Send-Log "Explorer geöffnet: $(Split-Path -Parent $paths[0])" 'info'
        }

        'ScaleXcfDialog' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            if ($paths.Count -eq 0) { throw 'Keine XCF-Datei ausgewählt.' }
            $srcPath = $paths[0]
            $dlgScript = Join-Path $ScriptDir 'scale_dialog.ps1'
            if (-not (Test-Path -LiteralPath $dlgScript)) { throw "Dialog-Skript fehlt: $dlgScript" }
            . $dlgScript

            $meta = Get-ScaleImageMeta -Path $srcPath
            $choice = Show-ScaleXcfDialog -FilePath $meta.Path -OrigWidth $meta.Width -OrigHeight $meta.Height -OrigDpi $meta.Dpi -PrecisionText $meta.PrecisionText
            if ($null -eq $choice) {
                Send-Log "Skalierung abgebrochen." 'info'
                break
            }

            $actualSrc = [string]$choice.SourcePath
            Send-Progress -1 "Skaliere $(Split-Path $actualSrc -Leaf) per GIMP 3 Console…"
            $res = Invoke-GimpEngine -JobPayload @{
                mode          = 'scale_xcf'
                file          = $actualSrc
                target_width  = [int]$choice.TargetWidth
                target_height = [int]$choice.TargetHeight
                target_dpi    = [double]$choice.TargetDpi
                interpolation = [string]$choice.Interpolation
                output_mode   = [string]$choice.OutputMode
                export_format = [string]$choice.ExportFormat
                copy_suffix   = [string]$choice.CopySuffix
                keep_backup   = $true
            }

            $outPath = [string]$res.output_path
            if ([string]$choice.OutputMode -ne 'export') {
                Invoke-ScanXcf -WorkingDir $workingDir -IncludeSubfolders $includeSub
            } else {
                Send-Progress 100 "Exportiert: $(Split-Path $outPath -Leaf)"
            }
            if ($choice.OpenInExplorer -and (Test-Path -LiteralPath $outPath -PathType Leaf)) {
                try { Start-Process -FilePath 'explorer.exe' -ArgumentList "/select,`"$outPath`"" } catch {}
            }
            $outName = Split-Path $outPath -Leaf
            $outSize = Format-Bytes ((Get-Item -LiteralPath $outPath).Length)
            Send-Event @{
                type  = 'message'
                level = 'info'
                title = 'GIMP Werkstatt – Skalierung'
                text  = "Skalierung erfolgreich abgeschlossen!`nDatei: $outName ($outSize)`nOrdner: $(Split-Path -Parent $outPath)`nMaße: $($res.orig_w)×$($res.orig_h) → $($res.target_w)×$($res.target_h) px @ $([Math]::Round($choice.TargetDpi, 0)) dpi`nAlgorithmus: $($choice.Interpolation)"
            }
        }

        'ScaleAnyFileDialog' {
            $dlgScript = Join-Path $ScriptDir 'scale_dialog.ps1'
            if (-not (Test-Path -LiteralPath $dlgScript)) { throw "Dialog-Skript fehlt: $dlgScript" }
            . $dlgScript

            $picked = Show-ScaleFilePicker -InitialDirectory $workingDir
            if (-not $picked) {
                Send-Log "Skalierung abgebrochen (keine Datei gewählt)." 'info'
                break
            }

            $meta = Get-ScaleImageMeta -Path $picked
            $choice = Show-ScaleXcfDialog -FilePath $meta.Path -OrigWidth $meta.Width -OrigHeight $meta.Height -OrigDpi $meta.Dpi -PrecisionText $meta.PrecisionText
            if ($null -eq $choice) {
                Send-Log "Skalierung abgebrochen." 'info'
                break
            }

            $actualSrc = [string]$choice.SourcePath
            Send-Progress -1 "Skaliere $(Split-Path $actualSrc -Leaf) per GIMP 3 Console…"
            $res = Invoke-GimpEngine -JobPayload @{
                mode          = 'scale_xcf'
                file          = $actualSrc
                target_width  = [int]$choice.TargetWidth
                target_height = [int]$choice.TargetHeight
                target_dpi    = [double]$choice.TargetDpi
                interpolation = [string]$choice.Interpolation
                output_mode   = [string]$choice.OutputMode
                export_format = [string]$choice.ExportFormat
                copy_suffix   = [string]$choice.CopySuffix
                keep_backup   = $true
            }

            $outPath = [string]$res.output_path
            Send-Progress 100 "Fertig: $(Split-Path $outPath -Leaf)"
            if ($choice.OpenInExplorer -and (Test-Path -LiteralPath $outPath -PathType Leaf)) {
                try { Start-Process -FilePath 'explorer.exe' -ArgumentList "/select,`"$outPath`"" } catch {}
            }
            $outName = Split-Path $outPath -Leaf
            $outSize = Format-Bytes ((Get-Item -LiteralPath $outPath).Length)
            Send-Event @{
                type  = 'message'
                level = 'info'
                title = 'GIMP Werkstatt – Skalierung'
                text  = "Skalierung erfolgreich abgeschlossen!`nDatei: $outName ($outSize)`nOrdner: $(Split-Path -Parent $outPath)`nMaße: $($res.orig_w)×$($res.orig_h) → $($res.target_w)×$($res.target_h) px @ $([Math]::Round($choice.TargetDpi, 0)) dpi`nAlgorithmus: $($choice.Interpolation)"
            }
        }

        'CompressBatch' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            if ($paths.Count -eq 0) { throw 'Keine .xcf-Dateien ausgewählt.' }
            $ok = 0; $err = 0; [long]$savedTotal = 0; $idx = 0
            foreach ($fp in $paths) {
                $idx++
                $pct = [int][Math]::Round((($idx - 1) * 100.0) / $paths.Count)
                Send-Progress $pct "Komprimiere ($idx/$($paths.Count)): $(Split-Path $fp -Leaf)"
                try {
                    $res = Convert-XcfToGz -SourcePath $fp -DeleteOriginal $true -Prefix "[$idx/$($paths.Count)]"
                    $savedTotal += $res.SavedBytes
                    $ok++
                } catch {
                    $err++
                    Send-Log "[$idx/$($paths.Count)] $($_.Exception.Message)" 'warn'
                }
            }
            Invoke-ScanXcf -WorkingDir $workingDir -IncludeSubfolders $includeSub
            Send-Event @{
                type  = 'message'
                level = $(if ($err -gt 0) { 'warn' } else { 'info' })
                title = 'GIMP Werkstatt – Komprimierung'
                text  = "Verlustfreie Komprimierung abgeschlossen (SHA-256 geprüft).`nErfolgreich: $ok`nÜbersprungen/Fehler: $err`nGespart: $(Format-Bytes $savedTotal)"
            }
        }

        'DecompressBatch' {
            [string[]]$paths = @(Get-SelectedFilePaths -Context $ctx)
            if ($paths.Count -eq 0) { throw 'Keine .xcf.gz-Dateien ausgewählt.' }
            $ok = 0; $err = 0; $idx = 0
            foreach ($fp in $paths) {
                $idx++
                $pct = [int][Math]::Round((($idx - 1) * 100.0) / $paths.Count)
                Send-Progress $pct "Entpacke ($idx/$($paths.Count)): $(Split-Path $fp -Leaf)"
                try {
                    Convert-GzToXcf -SourcePath $fp -DeleteOriginal $true -Prefix "[$idx/$($paths.Count)]"
                    $ok++
                } catch {
                    $err++
                    Send-Log "[$idx/$($paths.Count)] $($_.Exception.Message)" 'warn'
                }
            }
            Invoke-ScanXcf -WorkingDir $workingDir -IncludeSubfolders $includeSub
            Send-Event @{
                type  = 'message'
                level = $(if ($err -gt 0) { 'warn' } else { 'info' })
                title = 'GIMP Werkstatt – Entpacken'
                text  = "Entpacken abgeschlossen.`nErfolgreich: $ok`nÜbersprungen/Fehler: $err"
            }
        }

        default {
            throw "Unbekannte Aktion: $action"
        }
    }
} catch {
    Send-Log $_.Exception.Message 'error'
    Send-Event @{ type = 'message'; level = 'error'; title = 'GIMP Werkstatt – Fehler'; text = $_.Exception.Message }
    exit 1
}
