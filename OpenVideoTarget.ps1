

param(
    [Parameter(Mandatory = $true)]
    [string]$JunctionPath
)

try {
    $JunctionPath = $JunctionPath.TrimEnd('\')

    if ((Split-Path $JunctionPath -Leaf) -ne '@scans_xcf_videos') {
        throw "Bitte direkt auf den Ordner @scans_xcf_videos klicken."
    }

    $Item = Get-Item -LiteralPath $JunctionPath -Force

    if (-not $Item.Attributes.HasFlag([System.IO.FileAttributes]::ReparsePoint)) {
        throw "Der ausgewählte Ordner ist keine Junction."
    }

    $TargetPath = $Item.Target

    if (-not $TargetPath) {
        throw "Das tatsächliche Ziel der Junction konnte nicht ermittelt werden."
    }

    if (-not (Test-Path -LiteralPath $TargetPath -PathType Container)) {
        throw "Der Zielordner existiert nicht:`n$TargetPath"
    }

    Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$TargetPath`""
}
catch {
    Add-Type -AssemblyName System.Windows.Forms
    [System.Windows.Forms.MessageBox]::Show(
        $_.Exception.Message,
        'Echten Videoordner öffnen',
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Warning
    ) | Out-Null
}
