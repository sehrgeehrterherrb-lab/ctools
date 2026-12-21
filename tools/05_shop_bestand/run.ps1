#requires -Version 5.1
<#
ctools Modul: Shop-Bestand
Integrierte Server-Steuerung (portiert aus shop-assistent\app\shop_control.ps1)
inkl. carme-Account-Kontext, HTTP-Shutdown, Scheduled-Task-Start, Live-Status & SQLite-Bestandsübersicht.
#>

param(
    [Parameter(Mandatory = $true)]
    [string]$ContextFile
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$TargetUser = 'carme'
$TaskName   = 'ShopAssistentServer'
$Port       = 3456
$BaseUrl    = "http://127.0.0.1:$Port"
$AppDir     = 'C:\meine Projekte\shop-assistent\app'
$ServerJs   = Join-Path $AppDir 'server.mjs'
$SetupPs1   = Join-Path $AppDir 'setup_carme_task.ps1'
$TrayVbs    = Join-Path $AppDir 'Shop-Control.vbs'
$CliJs      = Join-Path $AppDir 'cli_export.mjs'
$CurrentUsr = $env:USERNAME
$IsTarget   = ($CurrentUsr -ieq $TargetUser)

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

function Find-NodeExe {
    $cmd = Get-Command 'node.exe' -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { return $cmd.Source }
    foreach ($p in @(
        'C:\Program Files\nodejs\node.exe',
        'C:\Program Files (x86)\nodejs\node.exe'
    )) {
        if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
    }
    return 'node.exe'
}

function Get-ServerStatus {
    # 1) Bevorzugt /api/server/status (liefert ok, pid, user)
    try {
        $req = [System.Net.HttpWebRequest]::Create("$BaseUrl/api/server/status")
        $req.Method = 'GET'
        $req.Timeout = 800
        $req.ReadWriteTimeout = 800
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
        $json = $sr.ReadToEnd()
        $sr.Close()
        $resp.Close()
        $obj = $json | ConvertFrom-Json
        if ($obj -and $obj.ok) {
            return [pscustomobject]@{
                Running = $true
                Pid     = $obj.pid
                User    = [string]$obj.user
                Legacy  = $false
            }
        }
    } catch [System.Net.WebException] {
        # 2) Fallback: HTTP-Antwort (z. B. 404 bei älterer Server-Instanz) -> Server läuft bereits
        if ($null -ne $_.Exception.Response) {
            try { $_.Exception.Response.Close() } catch {}
            return [pscustomobject]@{
                Running = $true
                Pid     = $null
                User    = 'ältere Instanz – bitte ReStart'
                Legacy  = $true
            }
        }
    } catch {}
    return [pscustomobject]@{
        Running = $false
        Pid     = $null
        User    = ''
        Legacy  = $false
    }
}

function Test-ScheduledTaskExists {
    try {
        $out = (& schtasks.exe /Query /TN $TaskName 2>&1) | Out-String
        if ($LASTEXITCODE -eq 0) { return $true }
        # Wenn die Aufgabe einem anderen Account (carme/Admin) gehört, meldet schtasks 'Zugriff verweigert' -> sie existiert!
        if ($out -match 'Zugriff verweigert|Access is denied') { return $true }
        return $false
    } catch {
        return $false
    }
}

function Stop-ShopServer {
    # 1) Höflicher Shutdown über lokalen HTTP-Endpunkt (klappt aus JEDEM Windows-Account!)
    try {
        $req = [System.Net.HttpWebRequest]::Create("$BaseUrl/api/server/shutdown")
        $req.Method = 'POST'
        $req.ContentLength = 0
        $req.Timeout = 1500
        $resp = $req.GetResponse()
        $resp.Close()
    } catch {}

    for ($i = 0; $i -lt 16; $i++) {
        Start-Sleep -Milliseconds 200
        if (-not (Get-ServerStatus).Running) { return $true }
    }

    # 2) Fallback: Falls noch ein älterer Server ohne /api/server/shutdown läuft
    try {
        $procs = Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine -like '*shop-assistent*server.mjs*' }
        foreach ($p in $procs) {
            Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
        }
        Start-Sleep -Milliseconds 500
    } catch {}

    return (-not (Get-ServerStatus).Running)
}

function Start-ShopServer {
    if ($IsTarget) {
        if (-not (Test-Path -LiteralPath $ServerJs -PathType Leaf)) {
            throw "Server-Skript nicht gefunden: $ServerJs"
        }
        $nodeExe = Find-NodeExe
        Start-Process -FilePath $nodeExe -ArgumentList "`"$ServerJs`"" -WorkingDirectory $AppDir -WindowStyle Hidden
    } else {
        if (-not (Test-ScheduledTaskExists)) {
            throw "Die Windows-Aufgabe '$TaskName' für den Account '$TargetUser' ist noch nicht eingerichtet.`n`nBitte klicke im Ribbon auf 'Windows-Aufgabe einrichten' (einmalig mit Admin-Bestätigung / Windows Hello PIN)."
        }
        $null = & schtasks.exe /Run /TN $TaskName 2>&1
        if ($LASTEXITCODE -ne 0) {
            try {
                $p = Start-Process -FilePath 'schtasks.exe' -ArgumentList "/Run /TN `"$TaskName`"" -Verb RunAs -WindowStyle Hidden -Wait -PassThru
                if ($p.ExitCode -ne 0) { return $false }
            } catch {
                return $false
            }
        }
    }

    # Warten bis der Server auf 127.0.0.1:3456 bereit ist (max. 6 Sekunden)
    for ($i = 0; $i -lt 24; $i++) {
        Start-Sleep -Milliseconds 250
        if ((Get-ServerStatus).Running) { return $true }
    }
    return $false
}

function Show-ShopStatus {
    param([string]$StatusNote = '')
    Send-Progress -1 'Prüfe Shop-Server & lade Bestandszahlen…'

    $st = Get-ServerStatus
    $taskOk = Test-ScheduledTaskExists

    if ($st.Running) {
        $uInfo = if ($st.User) { "als $($st.User)" } else { 'aktiv' }
        $pInfo = if ($st.Pid) { " · PID $($st.Pid)" } else { '' }
        $srvVal  = "Läuft ($uInfo)"
        $srvSub  = "$BaseUrl$pInfo"
        $srvTone = if ($st.Legacy) { 'warn' } else { 'ok' }
    } else {
        $srvVal  = 'Gestoppt'
        $srvSub  = if ($IsTarget) { "Direktmodus ($CurrentUsr)" } elseif ($taskOk) { "Start via Task '$TaskName' ($TargetUser)" } else { "Task '$TaskName' noch nicht eingerichtet!" }
        $srvTone = 'warn'
    }

    $items = @()
    if (Test-Path -LiteralPath $CliJs -PathType Leaf) {
        try {
            $nodeExe = Find-NodeExe
            $raw = (& $nodeExe $CliJs) -join "`n"
            $parsed = $raw | ConvertFrom-Json
            if ($null -ne $parsed) {
                $items = if ($parsed -is [System.Array]) { $parsed } else { @($parsed) }
            }
        } catch {
            Send-Log "Bestandsdaten konnten nicht aus cli_export.mjs gelesen werden: $($_.Exception.Message)" 'warn'
        }
    }

    $totalArt = $items.Count
    $withPdf  = @($items | Where-Object { $_.PdfVorhanden }).Count
    $needArr  = @($items | Where-Object { [int]$_.ZuBestellen -gt 0 })
    $needArt  = $needArr.Count
    $needStk  = ($needArr | Measure-Object -Property ZuBestellen -Sum).Sum
    if ($null -eq $needStk) { $needStk = 0 }

    $stats = @(
        @{ label = 'Shop-Server';    value = $srvVal;      sub = $srvSub;                tone = $srvTone }
        @{ label = 'Aktive Artikel'; value = "$totalArt";  sub = 'in shop_bestand.db';   tone = 'normal' }
        @{ label = 'CMYK-PDFs';      value = "$withPdf";   sub = 'verknüpft';            tone = 'ok' }
        @{ label = 'Nachbestellen';  value = "$needArt";   sub = "$([int]$needStk) Stück gesamt"; tone = $(if ($needArt -gt 0) { 'warn' } else { 'ok' }) }
    )
    if (-not $IsTarget -and -not $taskOk) {
        $stats += @{
            label = 'Windows-Aufgabe'
            value = 'Fehlt'
            sub   = "Bitte 'Windows-Aufgabe einrichten' klicken"
            tone  = 'danger'
        }
    }

    Send-Event @{ type = 'stats'; items = $stats }

    $rows = New-Object 'System.Collections.Generic.List[object]'
    foreach ($g in ($items | Group-Object Kategorie | Sort-Object Name)) {
        $nArr = @($g.Group | Where-Object { [int]$_.ZuBestellen -gt 0 })
        $nSum = ($nArr | Measure-Object -Property ZuBestellen -Sum).Sum
        if ($null -eq $nSum) { $nSum = 0 }
        $pCnt = @($g.Group | Where-Object { $_.PdfVorhanden }).Count
        $rows.Add(@{
            Kategorie   = [string]$g.Name
            Artikel     = [string]$g.Count
            ArtikelNum  = [int]$g.Count
            MitPdf      = [string]$pCnt
            MitPdfNum   = [int]$pCnt
            Nachbest    = [string]$nArr.Count
            NachbestNum = [int]$nArr.Count
            Stueck      = [string]([int]$nSum)
            StueckNum   = [int]$nSum
            _rowTone    = if ($nArr.Count -gt 0) { 'warn' } else { 'ok' }
        })
    }

    Send-Event @{
        type       = 'table'
        selectable = $false
        filterable = $true
        keyField   = 'Kategorie'
        columns    = @(
            @{ field = 'Kategorie'; header = 'Kategorie';                width = 200 }
            @{ field = 'Artikel';   header = 'Artikel';                  width = 90;  sortField = 'ArtikelNum' }
            @{ field = 'MitPdf';    header = 'Mit CMYK-PDF';             width = 120; sortField = 'MitPdfNum' }
            @{ field = 'Nachbest';  header = 'Nachzubestellen (Motive)'; width = 175; sortField = 'NachbestNum' }
            @{ field = 'Stueck';    header = 'Nachbestellmenge (Stk.)';  width = 175; sortField = 'StueckNum' }
        )
        rows       = $rows.ToArray()
    }

    $note = if ($StatusNote) { $StatusNote } else { "Shop-Server: $srvVal | $totalArt Artikel geladen." }
    Send-Progress 100 $note
}

try {
    $ctx = [System.IO.File]::ReadAllText($ContextFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $action = [string]$ctx.action

    switch ($action) {
        'OpenApp' {
            $st = Get-ServerStatus
            if (-not $st.Running) {
                Send-Progress -1 "Server gestoppt – starte Shop-Server im Kontext '$TargetUser'…"
                Send-Log "Shop-Server läuft nicht – starte im Account-Kontext '$TargetUser'…" 'info'
                $ok = Start-ShopServer
                if (-not $ok) {
                    throw "Shop-Server konnte nicht gestartet werden (Port $Port antwortet nicht)."
                }
                Send-Log 'Shop-Server erfolgreich gestartet.' 'ok'
            }
            Start-Process $BaseUrl
            Send-Log "Shop-Verwaltung im Browser geöffnet ($BaseUrl)." 'ok'
            Show-ShopStatus -StatusNote 'Shop-Verwaltung im Browser geöffnet.'
        }

        'RestartServer' {
            Send-Progress -1 'Starte Shop-Server neu…'
            $st = Get-ServerStatus
            if ($st.Running) {
                Send-Log 'Beende laufende Shop-Server-Instanz…' 'info'
                $stopped = Stop-ShopServer
                if (-not $stopped) {
                    throw 'Alter Server konnte nicht beendet werden (evtl. erst 1× im Task-Manager beenden).'
                }
                Send-Log 'Alter Server sauber beendet.' 'ok'
            }
            Send-Progress -1 "Starte Shop-Server im Kontext '$TargetUser'…"
            $ok = Start-ShopServer
            if (-not $ok) {
                throw "Shop-Server konnte nicht gestartet werden (Port $Port antwortet nicht)."
            }
            Send-Log "Shop-Server erfolgreich neu gestartet ($BaseUrl)." 'ok'
            Show-ShopStatus -StatusNote 'Shop-Server erfolgreich neu gestartet.'
        }

        'StopServer' {
            Send-Progress -1 'Beende Shop-Server…'
            $st = Get-ServerStatus
            if (-not $st.Running) {
                Send-Log 'Shop-Server war bereits gestoppt.' 'info'
                Show-ShopStatus -StatusNote 'Shop-Server war bereits gestoppt.'
            } else {
                $stopped = Stop-ShopServer
                if ($stopped) {
                    Send-Log 'Shop-Server wurde sauber beendet.' 'ok'
                    Show-ShopStatus -StatusNote 'Shop-Server wurde sauber beendet.'
                } else {
                    Send-Log 'Shop-Server reagiert noch (ggf. 1× per Task-Manager beenden).' 'warn'
                    Show-ShopStatus -StatusNote 'Warnung: Server reagiert noch.'
                }
            }
        }

        'OpenTray' {
            if (-not (Test-Path -LiteralPath $TrayVbs -PathType Leaf)) {
                throw "Shop-Control Starter nicht gefunden: $TrayVbs"
            }
            Start-Process -FilePath 'wscript.exe' -ArgumentList "`"$TrayVbs`"" -WorkingDirectory $AppDir
            Send-Log 'Shop-Control (Tray) gestartet bzw. nach vorne geholt.' 'ok'
            Show-ShopStatus -StatusNote 'Shop-Control (Tray) geöffnet.'
        }

        'SetupTask' {
            if (-not (Test-Path -LiteralPath $SetupPs1 -PathType Leaf)) {
                throw "Setup-Skript nicht gefunden: $SetupPs1"
            }
            Send-Progress -1 "Richte Windows-Aufgabe '$TaskName' für '$TargetUser' ein…"
            Start-Process -FilePath 'powershell.exe' `
                -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$SetupPs1`"" `
                -Verb RunAs -Wait
            if (Test-ScheduledTaskExists) {
                Send-Log "Windows-Aufgabe '$TaskName' für '$TargetUser' erfolgreich eingerichtet." 'ok'
                Show-ShopStatus -StatusNote "Windows-Aufgabe '$TaskName' eingerichtet."
            } else {
                Send-Log 'Setup abgebrochen oder Aufgabe nicht gefunden.' 'warn'
                Show-ShopStatus -StatusNote 'Setup abgebrochen.'
            }
        }

        default {
            Show-ShopStatus
        }
    }
} catch {
    Send-Log $_.Exception.Message 'error'
    Send-Event @{ type = 'message'; level = 'error'; title = 'Shop-Bestand – Fehler'; text = $_.Exception.Message }
    exit 1
}
