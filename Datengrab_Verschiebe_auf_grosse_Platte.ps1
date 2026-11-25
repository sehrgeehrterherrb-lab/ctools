#requires -Version 5.1
<#
Datengrab – verschiebt ausgewählte Projektordner in ein flaches Archiv und ersetzt
den ursprünglichen Ordner durch eine NTFS-Junction.

Installation:
  1. Diese Datei als Datengrab.ps1 speichern.
  2. Rechtsklick auf die Datei -> "Mit PowerShell ausführen".
  3. Danach im Explorer:
       - Senden an -> Verschiebe auf große Platte: Ordner auslagern.
       - Senden an -> Auf schnelle Platte verschieben: Junction wiederherstellen.

Fest konfigurierte Pfade:
  Quelle: C:\Users\sehrg\Desktop\projekte
  Archiv: E:\test

Sicherheitsprinzip:
  - Der Quellordner bleibt bestehen, bis die Kopie vollständig geprüft wurde.
  - Erst danach wird der Originalordner umbenannt und die Junction erzeugt.
  - Beim Wiederherstellen wird zunächst eine geprüfte Rückkopie erstellt.
  - Archivziele werden niemals überschrieben.
  - Verschachtelte Junctions/Symlinks werden abgelehnt.

Hinweise:
  - Dateien werden inhaltlich per SHA-256 geprüft.
  - Dateizeitstempel und einige Attribute werden übernommen.
  - NTFS-Berechtigungen (ACLs), alternative Datenströme (ADS), EFS-Verschlüsselung
    und spezielle Dateisystem-Metadaten werden nicht vollständig geklont.
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$SelectedPath,
    [ValidateSet('Auto', 'Archive', 'Restore')]
    [string]$Action = 'Auto'
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$SourceRoot = 'C:\Users\carme\Desktop\Bildbearbeitung'
$TargetRoot = 'E:\video2'
$AppName = 'Datengrab'
$InstallDirectory = Join-Path $env:LOCALAPPDATA 'Datengrab'
$InstalledScript = Join-Path $InstallDirectory 'Datengrab.ps1'
$MetadataFileName = '.junction.ini'

$script:ProgressForm = $null
$script:ProgressBar = $null
$script:ProgressLabel = $null
$script:MetadataHiddenWarning = $false

function Show-Message {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [string]$Title = 'Datengrab',
        [int]$Icon = 64
    )
    [void][System.Windows.Forms.MessageBox]::Show(
        $Message, $Title,
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]$Icon
    )
}

function Normalize-Path {
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path)
    if ($full.Length -gt 3) {
        $full = $full.TrimEnd([char]'\')
    }
    return $full
}

function Test-PathEqual {
    param([string]$A, [string]$B)
    return [string]::Equals((Normalize-Path $A), (Normalize-Path $B), [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-IsDescendantPath {
    param([string]$Child, [string]$Parent)
    $c = Normalize-Path $Child
    $p = (Normalize-Path $Parent).TrimEnd([char]'\')
    if ([string]::Equals($c, $p, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    return $c.StartsWith($p + '\', [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-PathKey {
    param([string]$Path)
    $canonical = (Normalize-Path $Path).ToLowerInvariant()
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($canonical)
        $hash = $sha.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($hash).Replace('-', '').Substring(0, 16))
    }
    finally {
        $sha.Dispose()
    }
}

function Get-TargetPathForSource {
    param([string]$Path)
    $leaf = [System.IO.Path]::GetFileName((Normalize-Path $Path))
    $key = Get-PathKey $Path
    return Join-Path (Normalize-Path $TargetRoot) ($leaf + '_' + $key)
}

function Get-MetadataPath {
    param([string]$TargetPath)
    return Join-Path $TargetPath $MetadataFileName
}

function Write-Metadata {
    param(
        [Parameter(Mandatory = $true)][string]$TargetPath,
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$Status,
        [string]$CreatedUtc = '',
        [string]$UpdatedUtc = ''
    )
    $metaPath = Get-MetadataPath $TargetPath
    if ([string]::IsNullOrWhiteSpace($CreatedUtc)) {
        $CreatedUtc = [DateTime]::UtcNow.ToString('o')
        if ([System.IO.File]::Exists($metaPath)) {
            try {
                $old = Read-Metadata $TargetPath
                if ($old.ContainsKey('CreatedUtc')) { $CreatedUtc = $old['CreatedUtc'] }
            } catch {}
        }
    }
    if ([string]::IsNullOrWhiteSpace($UpdatedUtc)) {
        $UpdatedUtc = [DateTime]::UtcNow.ToString('o')
    }

    # Jeden INI-Eintrag explizit als einzelner String hinzufügen. Dadurch können
    # Pfadwerte nicht durch den PowerShell-Komma-Operator in eigene Zeilen geraten.
    $normalizedSource = Normalize-Path $SourcePath
    $normalizedTarget = Normalize-Path $TargetPath
    $lines = New-Object 'System.Collections.Generic.List[string]'
    [void]$lines.Add('FormatVersion=1')
    [void]$lines.Add("SourcePath=$normalizedSource")
    [void]$lines.Add("TargetPath=$normalizedTarget")
    [void]$lines.Add('HashAlgorithm=SHA256')
    [void]$lines.Add('PathHashLength=16')
    [void]$lines.Add("Status=$Status")
    [void]$lines.Add("CreatedUtc=$CreatedUtc")
    [void]$lines.Add("UpdatedUtc=$UpdatedUtc")

    # Vor einer Aktualisierung das Hidden-Attribut entfernen: Unter Windows kann
    # WriteAllLines eine bereits versteckte Datei sonst nicht überschreiben.
    if ([System.IO.File]::Exists($metaPath)) {
        $attributesBeforeWrite = [System.IO.File]::GetAttributes($metaPath)
        $attributesForWrite = $attributesBeforeWrite -band (-bnot [System.IO.FileAttributes]::Hidden)
        if ($attributesForWrite -ne $attributesBeforeWrite) {
            [System.IO.File]::SetAttributes($metaPath, $attributesForWrite)
        }
    }

    try {
        [System.IO.File]::WriteAllLines($metaPath, $lines.ToArray(), [System.Text.Encoding]::UTF8)
    }
    finally {
        # Hidden erst nach dem Schreiben wieder setzen. Falls das Setzen des
        # Attributs fehlschlägt, soll das nicht den abgeschlossenen Schreibvorgang
        # rückwirkend als fehlgeschlagen behandeln.
        if ([System.IO.File]::Exists($metaPath)) {
            try {
                $attributesAfterWrite = [System.IO.File]::GetAttributes($metaPath)
                [System.IO.File]::SetAttributes(
                    $metaPath,
                    ($attributesAfterWrite -bor [System.IO.FileAttributes]::Hidden)
                )
            }
            catch {
                $script:MetadataHiddenWarning = $true
            }
        }
    }
}

function Read-Metadata {
    param([Parameter(Mandatory = $true)][string]$TargetPath)
    $metaPath = Get-MetadataPath $TargetPath
    if (-not [System.IO.File]::Exists($metaPath)) {
        throw "Im Archivordner fehlt die Verwaltungsdatei '$MetadataFileName'."
    }
    $result = @{}
    foreach ($line in [System.IO.File]::ReadAllLines($metaPath, [System.Text.Encoding]::UTF8)) {
        $separator = $line.IndexOf('=')
        if ($separator -gt 0) {
            $key = $line.Substring(0, $separator)
            $value = $line.Substring($separator + 1)
            $result[$key] = $value
        }
    }
    foreach ($required in @('FormatVersion', 'SourcePath', 'TargetPath', 'Status', 'HashAlgorithm', 'PathHashLength')) {
        if (-not $result.ContainsKey($required)) {
            throw "Die Verwaltungsdatei ist unvollständig (Eintrag '$required' fehlt)."
        }
    }
    if ($result['FormatVersion'] -ne '1' -or $result['HashAlgorithm'] -ne 'SHA256' -or $result['PathHashLength'] -ne '16') {
        throw 'Die Verwaltungsdatei hat ein unbekanntes Format.'
    }
    foreach ($requiredValue in @('SourcePath', 'TargetPath', 'Status', 'CreatedUtc', 'UpdatedUtc')) {
        if ([string]::IsNullOrWhiteSpace([string]$result[$requiredValue])) {
            throw "Die Verwaltungsdatei ist fehlerhaft: Der Wert '$requiredValue' ist leer. Die Daten wurden nicht verändert."
        }
    }
    return $result
}

function Initialize-ProgressForm {
    param([string]$Title)
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.StartPosition = 'CenterScreen'
    $form.Size = New-Object System.Drawing.Size(650, 150)
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.ControlBox = $false
    $form.TopMost = $true

    $label = New-Object System.Windows.Forms.Label
    $label.Location = New-Object System.Drawing.Point(16, 15)
    $label.Size = New-Object System.Drawing.Size(600, 36)
    $label.AutoEllipsis = $true
    $label.Text = 'Vorbereitung ...'

    $bar = New-Object System.Windows.Forms.ProgressBar
    $bar.Location = New-Object System.Drawing.Point(16, 62)
    $bar.Size = New-Object System.Drawing.Size(600, 24)
    $bar.Minimum = 0
    $bar.Maximum = 1000
    $bar.Value = 0
    $bar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous

    [void]$form.Controls.Add($label)
    [void]$form.Controls.Add($bar)
    $script:ProgressForm = $form
    $script:ProgressLabel = $label
    $script:ProgressBar = $bar
    [void]$form.Show()
    [System.Windows.Forms.Application]::DoEvents()
}

function Update-ProgressUI {
    param(
        [string]$Text,
        [long]$Done = 0,
        [long]$Total = 0
    )
    if ($null -eq $script:ProgressForm) { return }
    if (-not $script:ProgressForm.IsDisposed) {
        $script:ProgressLabel.Text = $Text
        if ($Total -le 0) {
            $value = 1000
        } else {
            $ratio = [Math]::Min(1.0, [Math]::Max(0.0, ([double]$Done / [double]$Total)))
            $value = [int][Math]::Round($ratio * 1000)
        }
        $value = [Math]::Max(0, [Math]::Min(1000, $value))
        $script:ProgressBar.Value = $value
        [System.Windows.Forms.Application]::DoEvents()
    }
}

function Close-ProgressForm {
    if ($null -ne $script:ProgressForm) {
        try { $script:ProgressForm.Close() } catch {}
        try { $script:ProgressForm.Dispose() } catch {}
        $script:ProgressForm = $null
        $script:ProgressLabel = $null
        $script:ProgressBar = $null
    }
}

function Get-TreeManifest {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [switch]$ExcludeRootMetadata
    )
    $rootFull = Normalize-Path $Root
    if (-not [System.IO.Directory]::Exists($rootFull)) {
        throw "Ordner nicht gefunden: $rootFull"
    }

    $files = New-Object 'System.Collections.Generic.List[object]'
    $directories = New-Object 'System.Collections.Generic.List[object]'
    $queue = New-Object 'System.Collections.Generic.Queue[string]'
    $queue.Enqueue($rootFull)
    [long]$totalBytes = 0

    while ($queue.Count -gt 0) {
        $current = $queue.Dequeue()
        foreach ($item in [System.IO.DirectoryInfo]::new($current).GetFileSystemInfos()) {
            $attrs = $item.Attributes
            if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Verschachtelter Reparse Point gefunden. Der Vorgang wird aus Sicherheitsgründen abgebrochen:`n$($item.FullName)"
            }

            $relative = $item.FullName.Substring($rootFull.Length).TrimStart([char]'\')
            if ($ExcludeRootMetadata -and $relative -and -not $relative.Contains('\') -and
                [string]::Equals($relative, $MetadataFileName, [System.StringComparison]::OrdinalIgnoreCase)) {
                continue
            }

            if (($attrs -band [System.IO.FileAttributes]::Directory) -ne 0) {
                $directories.Add([pscustomobject]@{
                    RelativePath = $relative
                    CreationTimeUtc = $item.CreationTimeUtc
                    LastWriteTimeUtc = $item.LastWriteTimeUtc
                    Attributes = $attrs
                })
                $queue.Enqueue($item.FullName)
            }
            else {
                $fileInfo = [System.IO.FileInfo]$item
                $files.Add([pscustomobject]@{
                    RelativePath = $relative
                    Length = [long]$fileInfo.Length
                    CreationTimeUtc = $fileInfo.CreationTimeUtc
                    LastWriteTimeUtc = $fileInfo.LastWriteTimeUtc
                    Attributes = $attrs
                })
                $totalBytes += [long]$fileInfo.Length
            }
        }
    }

    return [pscustomobject]@{
        Root = $rootFull
        Files = $files.ToArray()
        Directories = $directories.ToArray()
        TotalBytes = $totalBytes
        FileCount = $files.Count
    }
}

function Format-Bytes {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N2} KB' -f ($Bytes / 1KB)) }
    return "$Bytes Byte"
}

function Copy-TreeContents {
    param(
        [Parameter(Mandatory = $true)][string]$FromRoot,
        [Parameter(Mandatory = $true)][string]$ToRoot,
        [Parameter(Mandatory = $true)]$Manifest,
        [string]$OperationLabel = 'Dateien kopieren'
    )
    if (-not [System.IO.Directory]::Exists($ToRoot)) {
        [void][System.IO.Directory]::CreateDirectory($ToRoot)
    }

    foreach ($directory in ($Manifest.Directories | Sort-Object { $_.RelativePath.Length })) {
        $destination = Join-Path $ToRoot $directory.RelativePath
        if (-not [System.IO.Directory]::Exists($destination)) {
            [void][System.IO.Directory]::CreateDirectory($destination)
        }
    }

    [long]$copied = 0
    [long]$total = [long]$Manifest.TotalBytes
    $buffer = New-Object byte[] (1024 * 1024)

    foreach ($file in $Manifest.Files) {
        $sourceFile = Join-Path $FromRoot $file.RelativePath
        $destinationFile = Join-Path $ToRoot $file.RelativePath
        $parent = [System.IO.Path]::GetDirectoryName($destinationFile)
        if (-not [System.IO.Directory]::Exists($parent)) {
            [void][System.IO.Directory]::CreateDirectory($parent)
        }

        Update-ProgressUI -Text "$OperationLabel`n$($file.RelativePath)" -Done $copied -Total $total
        $inputStream = $null
        $outputStream = $null
        try {
            $inputStream = [System.IO.File]::Open($sourceFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            $outputStream = [System.IO.File]::Open($destinationFile, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            while (($read = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                $outputStream.Write($buffer, 0, $read)
                $copied += [long]$read
                Update-ProgressUI -Text "$OperationLabel`n$($file.RelativePath)" -Done $copied -Total $total
            }
            $outputStream.Flush()
        }
        finally {
            if ($null -ne $outputStream) { $outputStream.Dispose() }
            if ($null -ne $inputStream) { $inputStream.Dispose() }
        }

        [System.IO.File]::SetCreationTimeUtc($destinationFile, $file.CreationTimeUtc)
        [System.IO.File]::SetLastWriteTimeUtc($destinationFile, $file.LastWriteTimeUtc)
        $mask = [System.IO.FileAttributes]::ReadOnly -bor [System.IO.FileAttributes]::Hidden -bor
                [System.IO.FileAttributes]::System -bor [System.IO.FileAttributes]::Archive -bor
                [System.IO.FileAttributes]::NotContentIndexed -bor [System.IO.FileAttributes]::Temporary
        $preserved = $file.Attributes -band $mask
        if ($preserved -eq 0) { $preserved = [System.IO.FileAttributes]::Normal }
        [System.IO.File]::SetAttributes($destinationFile, $preserved)
    }

    foreach ($directory in ($Manifest.Directories | Sort-Object { $_.RelativePath.Length } -Descending)) {
        $destinationDirectory = Join-Path $ToRoot $directory.RelativePath
        [System.IO.Directory]::SetCreationTimeUtc($destinationDirectory, $directory.CreationTimeUtc)
        [System.IO.Directory]::SetLastWriteTimeUtc($destinationDirectory, $directory.LastWriteTimeUtc)
        $mask = [System.IO.FileAttributes]::ReadOnly -bor [System.IO.FileAttributes]::Hidden -bor [System.IO.FileAttributes]::System
        $preserved = $directory.Attributes -band $mask
        if ($preserved -ne 0) {
            [System.IO.File]::SetAttributes($destinationDirectory, ($preserved -bor [System.IO.FileAttributes]::Directory))
        }
    }
    Update-ProgressUI -Text "$OperationLabel abgeschlossen." -Done $total -Total $total
}

function Assert-TreesEqual {
    param(
        [Parameter(Mandatory = $true)][string]$LeftRoot,
        [Parameter(Mandatory = $true)][string]$RightRoot,
        [string]$OperationLabel = 'Dateien prüfen',
        [switch]$ExcludeLeftRootMetadata
    )
    $left = Get-TreeManifest -Root $LeftRoot -ExcludeRootMetadata:$ExcludeLeftRootMetadata
    $right = Get-TreeManifest -Root $RightRoot -ExcludeRootMetadata
    if ($left.Files.Count -ne $right.Files.Count) {
        throw "Prüfung fehlgeschlagen: unterschiedliche Dateianzahl in '$LeftRoot' und '$RightRoot'."
    }
    if ($left.Directories.Count -ne $right.Directories.Count) {
        throw "Prüfung fehlgeschlagen: unterschiedliche Ordnerstruktur in '$LeftRoot' und '$RightRoot'."
    }

    $leftFiles = @{}
    foreach ($f in $left.Files) { $leftFiles[$f.RelativePath] = $f }
    $rightFiles = @{}
    foreach ($f in $right.Files) { $rightFiles[$f.RelativePath] = $f }

    foreach ($relative in $leftFiles.Keys) {
        if (-not $rightFiles.ContainsKey($relative)) {
            throw "Prüfung fehlgeschlagen: Datei fehlt im Ziel: $relative"
        }
        if ([long]$leftFiles[$relative].Length -ne [long]$rightFiles[$relative].Length) {
            throw "Prüfung fehlgeschlagen: Dateigröße unterscheidet sich: $relative"
        }
    }

    $leftDirectories = @{}
    foreach ($d in $left.Directories) { $leftDirectories[$d.RelativePath] = $true }
    $rightDirectories = @{}
    foreach ($d in $right.Directories) { $rightDirectories[$d.RelativePath] = $true }
    foreach ($relative in $leftDirectories.Keys) {
        if (-not $rightDirectories.ContainsKey($relative)) {
            throw "Prüfung fehlgeschlagen: Ordner fehlt im Ziel: $relative"
        }
    }

    [long]$total = [long]$left.TotalBytes
    [long]$checked = 0
    foreach ($f in $left.Files) {
        $leftFile = Join-Path $LeftRoot $f.RelativePath
        $rightFile = Join-Path $RightRoot $f.RelativePath
        Update-ProgressUI -Text "$OperationLabel`n$($f.RelativePath)" -Done $checked -Total $total
        $hashLeft = (Get-FileHash -LiteralPath $leftFile -Algorithm SHA256).Hash
        $hashRight = (Get-FileHash -LiteralPath $rightFile -Algorithm SHA256).Hash
        if ($hashLeft -ne $hashRight) {
            throw "SHA-256-Prüfung fehlgeschlagen: $($f.RelativePath)"
        }
        $checked += [long]$f.Length
        Update-ProgressUI -Text "$OperationLabel`n$($f.RelativePath)" -Done $checked -Total $total
    }
    Update-ProgressUI -Text "$OperationLabel abgeschlossen." -Done $total -Total $total
}

function Initialize-NativeJunctionSupport {
    if ('Datengrab.Reparse' -as [type]) { return }
    $code = @'
using System;
using System.IO;
using System.Text;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace Datengrab {
    public static class Reparse {
        private const uint GENERIC_READ = 0x80000000;
        private const uint GENERIC_WRITE = 0x40000000;
        private const uint FILE_SHARE_READ = 0x00000001;
        private const uint FILE_SHARE_WRITE = 0x00000002;
        private const uint FILE_SHARE_DELETE = 0x00000004;
        private const uint OPEN_EXISTING = 3;
        private const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
        private const uint FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000;
        private const uint FSCTL_GET_REPARSE_POINT = 0x000900A8;
        private const uint FSCTL_SET_REPARSE_POINT = 0x000900A4;
        private const uint FSCTL_DELETE_REPARSE_POINT = 0x000900AC;
        private const uint IO_REPARSE_TAG_MOUNT_POINT = 0xA0000003;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFile(
            string lpFileName, uint dwDesiredAccess, uint dwShareMode,
            IntPtr lpSecurityAttributes, uint dwCreationDisposition,
            uint dwFlagsAndAttributes, IntPtr hTemplateFile);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CreateDirectory(string lpPathName, IntPtr lpSecurityAttributes);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool DeviceIoControl(
            SafeFileHandle hDevice, uint dwIoControlCode,
            byte[] lpInBuffer, int nInBufferSize,
            byte[] lpOutBuffer, int nOutBufferSize,
            out int lpBytesReturned, IntPtr lpOverlapped);

        private static SafeFileHandle OpenReparse(string path, uint access) {
            SafeFileHandle handle = CreateFile(
                path, access,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                IntPtr.Zero, OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                IntPtr.Zero);
            if (handle == null || handle.IsInvalid) {
                int err = Marshal.GetLastWin32Error();
                if (handle != null) handle.Dispose();
                throw new IOException("Konnte Reparse Point nicht öffnen: " + path, new System.ComponentModel.Win32Exception(err));
            }
            return handle;
        }

        public static string GetMountPointTarget(string path) {
            using (SafeFileHandle handle = OpenReparse(path, GENERIC_READ)) {
                byte[] buffer = new byte[16384];
                int returned;
                if (!DeviceIoControl(handle, FSCTL_GET_REPARSE_POINT, null, 0, buffer, buffer.Length, out returned, IntPtr.Zero)) {
                    throw new IOException("Junction-Ziel konnte nicht gelesen werden: " + path,
                        new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()));
                }
                uint tag = BitConverter.ToUInt32(buffer, 0);
                if (tag != IO_REPARSE_TAG_MOUNT_POINT) {
                    throw new IOException("Der ausgewählte Reparse Point ist keine NTFS-Junction: " + path);
                }
                ushort subOffset = BitConverter.ToUInt16(buffer, 8);
                ushort subLength = BitConverter.ToUInt16(buffer, 10);
                string target = Encoding.Unicode.GetString(buffer, 16 + subOffset, subLength);
                if (target.StartsWith(@"\??\UNC\", StringComparison.OrdinalIgnoreCase)) {
                    target = @"\\" + target.Substring(8);
                } else if (target.StartsWith(@"\??\", StringComparison.OrdinalIgnoreCase)) {
                    target = target.Substring(4);
                }
                return target;
            }
        }

        public static void CreateJunction(string linkPath, string targetPath) {
            if (!Directory.Exists(targetPath)) throw new IOException("Junction-Ziel existiert nicht: " + targetPath);
            if (Directory.Exists(linkPath) || File.Exists(linkPath)) throw new IOException("Der Junction-Pfad ist bereits belegt: " + linkPath);
            if (!CreateDirectory(linkPath, IntPtr.Zero)) {
                throw new IOException("Junction-Ordner konnte nicht angelegt werden: " + linkPath,
                    new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()));
            }

            string substitute = @"\??\" + targetPath;
            byte[] subBytes = Encoding.Unicode.GetBytes(substitute);
            byte[] printBytes = Encoding.Unicode.GetBytes(targetPath);
            int pathLength = subBytes.Length + 2 + printBytes.Length + 2;
            byte[] input = new byte[16 + pathLength];

            Array.Copy(BitConverter.GetBytes(IO_REPARSE_TAG_MOUNT_POINT), 0, input, 0, 4);
            ushort dataLength = (ushort)(8 + pathLength);
            Array.Copy(BitConverter.GetBytes(dataLength), 0, input, 4, 2);
            Array.Copy(BitConverter.GetBytes((ushort)0), 0, input, 6, 2);
            Array.Copy(BitConverter.GetBytes((ushort)0), 0, input, 8, 2);
            Array.Copy(BitConverter.GetBytes((ushort)subBytes.Length), 0, input, 10, 2);
            Array.Copy(BitConverter.GetBytes((ushort)(subBytes.Length + 2)), 0, input, 12, 2);
            Array.Copy(BitConverter.GetBytes((ushort)printBytes.Length), 0, input, 14, 2);
            Array.Copy(subBytes, 0, input, 16, subBytes.Length);
            Array.Copy(printBytes, 0, input, 16 + subBytes.Length + 2, printBytes.Length);

            bool success = false;
            try {
                using (SafeFileHandle handle = OpenReparse(linkPath, GENERIC_WRITE)) {
                    int returned;
                    if (!DeviceIoControl(handle, FSCTL_SET_REPARSE_POINT, input, input.Length, null, 0, out returned, IntPtr.Zero)) {
                        throw new IOException("Junction konnte nicht erstellt werden: " + linkPath,
                            new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()));
                    }
                    success = true;
                }
            } finally {
                if (!success) {
                    try { Directory.Delete(linkPath, false); } catch {}
                }
            }
        }

        public static void DeleteJunction(string linkPath) {
            using (SafeFileHandle handle = OpenReparse(linkPath, GENERIC_WRITE)) {
                byte[] input = new byte[8];
                Array.Copy(BitConverter.GetBytes(IO_REPARSE_TAG_MOUNT_POINT), 0, input, 0, 4);
                Array.Copy(BitConverter.GetBytes((ushort)0), 0, input, 4, 2);
                Array.Copy(BitConverter.GetBytes((ushort)0), 0, input, 6, 2);
                int returned;
                if (!DeviceIoControl(handle, FSCTL_DELETE_REPARSE_POINT, input, input.Length, null, 0, out returned, IntPtr.Zero)) {
                    throw new IOException("Junction konnte nicht entfernt werden: " + linkPath,
                        new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error()));
                }
            }
            Directory.Delete(linkPath, false);
        }
    }
}
'@
    Add-Type -TypeDefinition $code -Language CSharp
}

function Install-Datengrab {
    $sourceScript = $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($sourceScript) -or -not [System.IO.File]::Exists($sourceScript)) {
        Show-Message "Die Skriptdatei konnte nicht ermittelt werden.`nSpeichere diese Datei zuerst als Datengrab.ps1 und starte sie dann mit PowerShell." 'Datengrab installieren' ([System.Windows.Forms.MessageBoxIcon]::Error)
        return
    }

    [void][System.IO.Directory]::CreateDirectory($InstallDirectory)
    $sourceFull = Normalize-Path $sourceScript
    $installedFull = Normalize-Path $InstalledScript
    if (-not (Test-PathEqual $sourceFull $installedFull)) {
        Copy-Item -LiteralPath $sourceFull -Destination $installedFull -Force
    }

    $sendTo = [Environment]::GetFolderPath('SendTo')
    if ([string]::IsNullOrWhiteSpace($sendTo) -or -not [System.IO.Directory]::Exists($sendTo)) {
        throw 'Der Windows-Ordner "Senden an" wurde nicht gefunden.'
    }

    $shell = New-Object -ComObject WScript.Shell
    $powershellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $iconLocation = "$env:SystemRoot\System32\shell32.dll,3"

    # Eintrag zum Auslagern.
    $shortcutPath = Join-Path $sendTo 'Verschiebe auf große Platte.lnk'
    $shortcut = $shell.CreateShortcut($shortcutPath)
    $shortcut.TargetPath = $powershellExe
    $shortcut.Arguments = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + $installedFull + '" -Action Archive'
    $shortcut.WorkingDirectory = $InstallDirectory
    $shortcut.Description = 'Projektordner auf die große Platte verschieben'
    $shortcut.IconLocation = $iconLocation
    $shortcut.Save()

    # Den bisherigen Menüeintrag entfernen, damit kein veralteter Doppel-Eintrag bleibt.
    $oldShortcutPath = Join-Path $sendTo 'Datengrab.lnk'
    if ([System.IO.File]::Exists($oldShortcutPath)) {
        Remove-Item -LiteralPath $oldShortcutPath -Force
    }

    # Separater Eintrag zum Rückgängigmachen: erzwingt die Wiederherstellung.
    $restoreShortcutPath = Join-Path $sendTo 'Auf schnelle Platte verschieben.lnk'
    $restoreShortcut = $shell.CreateShortcut($restoreShortcutPath)
    $restoreShortcut.TargetPath = $powershellExe
    $restoreShortcut.Arguments = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + $installedFull + '" -Action Restore'
    $restoreShortcut.WorkingDirectory = $InstallDirectory
    $restoreShortcut.Description = 'Den ausgewählten Datengrab-Ordner auf die schnelle Platte zurückverschieben'
    $restoreShortcut.IconLocation = $iconLocation
    $restoreShortcut.Save()

    $installMessage = "Installation abgeschlossen.`n`nIm Explorer findest du jetzt im Menü Senden an zwei Einträge:`n- Verschiebe auf große Platte: Ordner auslagern`n- Auf schnelle Platte verschieben: Auslagerung rückgängig machen`n`nQuelle: $SourceRoot`nArchiv: $TargetRoot`n`nZum Entfernen: Lösche beide Verknüpfungen im Ordner Senden an und den Ordner $InstallDirectory."
    Show-Message $installMessage 'Datengrab installiert'
}

function Test-DirectoryRenameAvailability {
    param([Parameter(Mandatory = $true)][string]$Path)

    $fullPath = Normalize-Path $Path
    if (-not [System.IO.Directory]::Exists($fullPath)) {
        throw "Der Ordner für die Vorabprüfung existiert nicht mehr:`n$fullPath"
    }

    $parentPath = [System.IO.Path]::GetDirectoryName($fullPath)
    $probePath = Join-Path $parentPath ('.Datengrab-Pruefung-' + [Guid]::NewGuid().ToString('N'))
    $movedToProbe = $false

    try {
        # Genau die Operation testen, die später für das Umschalten auf die Junction benötigt wird.
        [System.IO.Directory]::Move($fullPath, $probePath)
        $movedToProbe = $true
        [System.IO.Directory]::Move($probePath, $fullPath)
        $movedToProbe = $false
    }
    catch {
        $originalError = $_.Exception.Message

        # Falls die erste Umbenennung gelang, die Rückbenennung aber nicht, den Originalpfad
        # sofort bestmöglich wiederherstellen. Den temporären Pfad niemals automatisch löschen.
        if ($movedToProbe -and [System.IO.Directory]::Exists($probePath) -and
            -not [System.IO.Directory]::Exists($fullPath)) {
            try {
                [System.IO.Directory]::Move($probePath, $fullPath)
                $movedToProbe = $false
            }
            catch {
                throw "KRITISCH: Datengrab konnte den Ordner nach der Vorabprüfung nicht an seinen ursprünglichen Pfad zurückbenennen.`n`nDer Ordner liegt derzeit hier:`n$probePath`n`nBitte verschiebe ihn nicht und lösche ihn nicht. Schließe blockierende Anwendungen und benenne ihn anschließend manuell zurück nach:`n$fullPath`n`nFehler bei der Rückbenennung: $($_.Exception.Message)"
            }
        }

        throw "Die Vorabprüfung ist fehlgeschlagen. Der Ordner lässt sich momentan nicht zuverlässig umbenennen; möglicherweise hält eine Anwendung (z. B. GIMP, ein Editor oder ein Terminal) Dateien oder Unterordner geöffnet.`n`nDatengrab hat noch keine Projektdateien kopiert oder verschoben. Der ursprüngliche Ordnername ist wiederhergestellt.`n`nOrdner:`n$fullPath`n`nWindows-Meldung: $originalError`n`nSchließe die betreffenden Anwendungen oder ermittle den blockierenden Prozess mit PowerToys File Locksmith und starte den Vorgang danach erneut."
    }
}

function Move-DirectoryToArchive {
    param([Parameter(Mandatory = $true)][string]$Path)

    $source = Normalize-Path $Path
    $sourceRoot = Normalize-Path $SourceRoot
    $targetRoot = Normalize-Path $TargetRoot

    if (-not (Test-IsDescendantPath $source $sourceRoot)) {
        throw "Erlaubt sind ausschließlich Ordner unterhalb von:`n$sourceRoot`n`nDer Quellstamm selbst kann nicht verschoben werden."
    }
    if (-not [System.IO.Directory]::Exists($source)) {
        throw "Der ausgewählte Ordner existiert nicht mehr:`n$source"
    }
    $sourceInfo = Get-Item -LiteralPath $source -Force
    if (($sourceInfo.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw 'Der ausgewählte Ordner ist bereits ein Reparse Point. Er wird als Wiederherstellungsfall behandelt.'
    }
    if ((Normalize-Path $sourceRoot) -eq $source) {
        throw 'Der Quellstamm selbst darf nicht verschoben werden.'
    }

    # Früh prüfen, ob der Quellordner so umbenannt werden kann, wie es später für
    # das Ersetzen durch die Junction erforderlich ist. So fällt eine Sperre vor dem Kopieren auf.
    Test-DirectoryRenameAvailability -Path $source

    $manifest = Get-TreeManifest -Root $source
    foreach ($f in $manifest.Files) {
        if (-not $f.RelativePath.Contains('\') -and [string]::Equals($f.RelativePath, $MetadataFileName, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Der Quellordner enthält bereits eine Datei namens '$MetadataFileName'. Benenne sie bitte um, da Datengrab diesen Namen für seine Verwaltungsdaten benötigt."
        }
    }

    $target = Get-TargetPathForSource $source
    if (-not (Test-IsDescendantPath $target $targetRoot)) {
        throw 'Interner Pfadfehler: Das berechnete Archivziel liegt außerhalb des Archivstamms.'
    }
    if ([System.IO.Directory]::Exists($target) -or [System.IO.File]::Exists($target)) {
        throw "Das Archivziel existiert bereits und wird nicht überschrieben:`n$target`n`nFalls es sich um einen unvollständigen früheren Versuch handelt, prüfe die Daten manuell, bevor du das Ziel entfernst."
    }

    $bytes = Format-Bytes $manifest.TotalBytes
    $question = "Diesen Ordner in Datengrab verschieben?`n`nQuelle:`n$source`n`nArchivziel:`n$target`n`nUmfang: $($manifest.FileCount) Dateien, $bytes`n`nDie Dateien werden kopiert und per SHA-256 geprüft. Erst danach wird der Quellordner durch eine Junction ersetzt."
    $answer = [System.Windows.Forms.MessageBox]::Show(
        $question, 'Datengrab – Ordner archivieren',
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }

    [void][System.IO.Directory]::CreateDirectory($targetRoot)
    [void][System.IO.Directory]::CreateDirectory($target)
    $metadataCreated = $false
    $backup = Join-Path ([System.IO.Path]::GetDirectoryName($source)) ('.Datengrab-original-' + [Guid]::NewGuid().ToString('N'))
    $linkCreated = $false
    $active = $false
    $createdUtc = [DateTime]::UtcNow.ToString('o')

    try {
        Write-Metadata -TargetPath $target -SourcePath $source -Status 'Preparing' -CreatedUtc $createdUtc
        $metadataCreated = $true
        Initialize-ProgressForm 'Datengrab – Ordner archivieren'

        Copy-TreeContents -FromRoot $source -ToRoot $target -Manifest $manifest -OperationLabel 'Dateien ins Archiv kopieren'
        Write-Metadata -TargetPath $target -SourcePath $source -Status 'Copied' -CreatedUtc $createdUtc
        Assert-TreesEqual -LeftRoot $source -RightRoot $target -OperationLabel 'Kopie per SHA-256 prüfen'

        Update-ProgressUI -Text 'Originalordner für die Junction vorbereiten ...' -Done 0 -Total 1
        [System.IO.Directory]::Move($source, $backup)

        try {
            Assert-TreesEqual -LeftRoot $backup -RightRoot $target -OperationLabel 'Letzte Prüfung vor dem Umschalten'
            [Datengrab.Reparse]::CreateJunction($source, $target)
            $linkCreated = $true
            $actualTarget = [Datengrab.Reparse]::GetMountPointTarget($source)
            if (-not (Test-PathEqual $actualTarget $target)) {
                throw "Die erstellte Junction zeigt unerwartet auf '$actualTarget' statt auf '$target'."
            }
            Write-Metadata -TargetPath $target -SourcePath $source -Status 'Active' -CreatedUtc $createdUtc
            $active = $true
        }
        catch {
            $innerError = $_
            if ($linkCreated -and [System.IO.Directory]::Exists($source)) {
                try {
                    $check = [Datengrab.Reparse]::GetMountPointTarget($source)
                    if (Test-PathEqual $check $target) {
                        [Datengrab.Reparse]::DeleteJunction($source)
                    }
                } catch {}
            }
            if ([System.IO.Directory]::Exists($backup) -and
                -not [System.IO.Directory]::Exists($source) -and
                -not [System.IO.File]::Exists($source)) {
                try { [System.IO.Directory]::Move($backup, $source) } catch {}
            }
            try { Write-Metadata -TargetPath $target -SourcePath $source -Status 'Error' -CreatedUtc $createdUtc } catch {}
            throw $innerError
        }

        if ($active) {
            $cleanupWarning = $null
            try {
                if ([System.IO.Directory]::Exists($backup)) {
                    Remove-Item -LiteralPath $backup -Recurse -Force
                }
            } catch {
                $cleanupWarning = "Die Junction ist aktiv, aber die redundante Originalkopie konnte nicht vollständig entfernt werden:`n$backup`n`nSie kann nach einer Kontrolle manuell gelöscht werden."
            }
            Close-ProgressForm
            if ($cleanupWarning) {
                Show-Message ("Der Ordner wurde archiviert und die Junction ist aktiv.`n`n$source -> $target`n`nWARNUNG:`n$cleanupWarning") 'Datengrab – abgeschlossen' ([System.Windows.Forms.MessageBoxIcon]::Warning)
            } else {
                $successMessage = "Archivierung abgeschlossen.`n`nDer Ordner ist weiterhin unter seinem ursprünglichen Pfad erreichbar:`n$source`n`nDie Daten liegen im Archiv unter:`n$target"
                if ($script:MetadataHiddenWarning) {
                    $successMessage += "`n`nHinweis: Die Datei .junction.ini konnte nicht als versteckt markiert werden und ist möglicherweise sichtbar. Die Archivierung selbst war davon nicht betroffen."
                }
                Show-Message $successMessage 'Datengrab – abgeschlossen'
            }
        }
    }
    catch {
        if ($metadataCreated -and [System.IO.Directory]::Exists($target) -and -not $active) {
            try { Write-Metadata -TargetPath $target -SourcePath $source -Status 'Error' } catch {}
        } elseif (-not $metadataCreated -and [System.IO.Directory]::Exists($target)) {
            try {
                if ([System.IO.Directory]::GetFileSystemEntries($target).Length -eq 0) {
                    [System.IO.Directory]::Delete($target, $false)
                }
            } catch {}
        }
        Close-ProgressForm
        throw
    }
}

function Restore-DirectoryFromArchive {
    param([Parameter(Mandatory = $true)][string]$Path)

    $source = Normalize-Path $Path
    $target = Get-TargetPathForSource $source
    $targetRoot = Normalize-Path $TargetRoot

    if (-not (Test-IsDescendantPath $source $SourceRoot)) {
        throw "Die ausgewählte Junction liegt nicht innerhalb des erlaubten Quellstamms:`n$SourceRoot"
    }
    if (-not [System.IO.Directory]::Exists($target)) {
        throw "Das berechnete Archivziel fehlt:`n$target"
    }
    $meta = Read-Metadata $target
    if (-not (Test-PathEqual $meta['SourcePath'] $source) -or -not (Test-PathEqual $meta['TargetPath'] $target)) {
        throw "Die Archiv-Metadaten passen nicht zum ausgewählten Ordner. Es wird nichts verändert.`n$target"
    }
    if ($meta['Status'] -notin @('Active', 'Restoring')) {
        throw "Der Archivstatus lautet '$($meta['Status'])' statt 'Active'. Aus Sicherheitsgründen wird nicht automatisch wiederhergestellt."
    }
    $actualTarget = [Datengrab.Reparse]::GetMountPointTarget($source)
    if (-not (Test-PathEqual $actualTarget $target)) {
        throw "Die ausgewählte Junction zeigt auf '$actualTarget', nicht auf das erwartete Archivziel '$target'."
    }

    $manifest = Get-TreeManifest -Root $target -ExcludeRootMetadata
    $bytes = Format-Bytes $manifest.TotalBytes
    $question = "Diesen Ordner aus Datengrab wiederherstellen?`n`nAktueller Inhalt im Archiv:`n$target`n`nWiederherstellungsziel:`n$source`n`nUmfang: $($manifest.FileCount) Dateien, $bytes`n`nDie aktuellen Archivdaten werden zurückkopiert und per SHA-256 geprüft. Erst danach wird die Junction entfernt. Das Archiv wird erst nach erfolgreicher Rückkopie gelöscht."
    $answer = [System.Windows.Forms.MessageBox]::Show(
        $question, 'Datengrab – wiederherstellen',
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }

    $parent = [System.IO.Path]::GetDirectoryName($source)
    $staging = Join-Path $parent ('.Datengrab-restore-' + [Guid]::NewGuid().ToString('N'))
    $linkRemoved = $false
    $restored = $false
    $createdUtc = ''
    if ($meta.ContainsKey('CreatedUtc')) { $createdUtc = $meta['CreatedUtc'] }

    try {
        Write-Metadata -TargetPath $target -SourcePath $source -Status 'Restoring' -CreatedUtc $createdUtc
        Initialize-ProgressForm 'Datengrab – Ordner wiederherstellen'
        [void][System.IO.Directory]::CreateDirectory($staging)
        Copy-TreeContents -FromRoot $target -ToRoot $staging -Manifest $manifest -OperationLabel 'Dateien zurückkopieren'
        Assert-TreesEqual -LeftRoot $target -RightRoot $staging -OperationLabel 'Rückkopie per SHA-256 prüfen' -ExcludeLeftRootMetadata

        # Vor dem Entfernen des Links prüfen, dass er noch auf genau dieses Archiv zeigt.
        $actualTarget = [Datengrab.Reparse]::GetMountPointTarget($source)
        if (-not (Test-PathEqual $actualTarget $target)) {
            throw 'Die Junction wurde während der Wiederherstellung verändert. Das Archiv bleibt erhalten.'
        }

        [Datengrab.Reparse]::DeleteJunction($source)
        $linkRemoved = $true
        try {
            [System.IO.Directory]::Move($staging, $source)
            $restored = $true
        }
        catch {
            $moveError = $_
            if (-not [System.IO.Directory]::Exists($source) -and -not [System.IO.File]::Exists($source)) {
                try { [Datengrab.Reparse]::CreateJunction($source, $target) } catch {
                    throw "Die Rückkopie liegt weiterhin sicher unter:`n$staging`n`nDie Junction konnte nicht automatisch wiederhergestellt werden. Das Archiv liegt weiterhin unter:`n$target`n`nOriginalfehler: $($moveError.Exception.Message)`nFehler beim Wiederherstellen der Junction: $($_.Exception.Message)"
                }
                try { Write-Metadata -TargetPath $target -SourcePath $source -Status 'Active' -CreatedUtc $createdUtc } catch {}
            }
            throw $moveError
        }

        # Das Verzeichnis ist nun physisch wiederhergestellt; erst jetzt darf das Archiv entfernt werden.
        Assert-TreesEqual -LeftRoot $source -RightRoot $target -OperationLabel 'Wiederhergestellten Ordner abschließend prüfen'
        Write-Metadata -TargetPath $target -SourcePath $source -Status 'Restored' -CreatedUtc $createdUtc

        try {
            Remove-Item -LiteralPath $target -Recurse -Force
        }
        catch {
            Close-ProgressForm
            Show-Message ("Der Ordner wurde erfolgreich wiederhergestellt:`n$source`n`nDas Archiv konnte nicht vollständig gelöscht werden und bleibt zur manuellen Kontrolle liegen:`n$target`n`nFehler: $($_.Exception.Message)") 'Datengrab – teilweise abgeschlossen' ([System.Windows.Forms.MessageBoxIcon]::Warning)
            return
        }

        Close-ProgressForm
        $restoreMessage = "Wiederherstellung abgeschlossen.`n`nDer Ordner ist wieder ein normaler Ordner:`n$source`n`nDie archivierte Kopie wurde nach erfolgreicher Prüfung entfernt."
        if ($script:MetadataHiddenWarning) {
            $restoreMessage += "`n`nHinweis: Die Datei .junction.ini konnte nicht als versteckt markiert werden."
        }
        Show-Message $restoreMessage 'Datengrab – abgeschlossen'
    }
    catch {
        # Wenn die Junction noch existiert, den Status nach einem fehlgeschlagenen Versuch zurücksetzen.
        if (-not $restored -and [System.IO.Directory]::Exists($source)) {
            try {
                $targetNow = [Datengrab.Reparse]::GetMountPointTarget($source)
                if (Test-PathEqual $targetNow $target) {
                    Write-Metadata -TargetPath $target -SourcePath $source -Status 'Active' -CreatedUtc $createdUtc
                }
            } catch {}
        }
        Close-ProgressForm
        throw
    }
    finally {
        # Nur eine noch leere/fehlgeschlagene Staging-Kopie darf hier nicht blind gelöscht werden.
        # Bei Fehlern bleibt sie zur Wiederherstellung erhalten.
    }
}

# Load WinForms before showing installation/dialogs and compile native junction operations.
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

try {
    if ([string]::IsNullOrWhiteSpace($SelectedPath)) {
        Install-Datengrab
        exit 0
    }

    Initialize-NativeJunctionSupport

    $sourceRootItem = Get-Item -LiteralPath $SourceRoot -Force -ErrorAction Stop
    if (-not $sourceRootItem.PSIsContainer) {
        throw "Der Quellstamm ist kein Ordner:`n$SourceRoot"
    }
    if (($sourceRootItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Der konfigurierte Quellstamm selbst ist eine Junction/ein Reparse Point. Datengrab bricht ab:`n$SourceRoot"
    }
    if (-not [System.IO.Directory]::Exists($TargetRoot)) {
        [void][System.IO.Directory]::CreateDirectory($TargetRoot)
    }
    $targetRootItem = Get-Item -LiteralPath $TargetRoot -Force -ErrorAction Stop
    if (($targetRootItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Der konfigurierte Archivstamm selbst ist eine Junction/ein Reparse Point. Datengrab bricht ab:`n$TargetRoot"
    }

    $selectedFull = Normalize-Path $SelectedPath
    if (-not (Test-IsDescendantPath $selectedFull $SourceRoot)) {
        throw "Bitte wähle einen Ordner unterhalb von:`n$SourceRoot`n`nDer Quellstamm selbst und Ordner außerhalb davon sind nicht erlaubt."
    }
    $selectedItem = Get-Item -LiteralPath $selectedFull -Force -ErrorAction Stop
    if (-not $selectedItem.PSIsContainer) {
        throw 'Datengrab kann nur Ordner verarbeiten, keine einzelnen Dateien.'
    }

    $isReparsePoint = (($selectedItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
    switch ($Action) {
        'Restore' {
            if (-not $isReparsePoint) {
                throw "Auf schnelle Platte verschieben kann nur eine von Datengrab angelegte Junction wiederherstellen.`n`nAusgewählt wurde ein normaler Ordner:`n$selectedFull"
            }
            Restore-DirectoryFromArchive -Path $selectedFull
        }
        'Archive' {
            if ($isReparsePoint) {
                throw "Für eine Junction ist der Eintrag Auf schnelle Platte verschieben vorgesehen."
            }
            Move-DirectoryToArchive -Path $selectedFull
        }
        default {
            if ($isReparsePoint) {
                Restore-DirectoryFromArchive -Path $selectedFull
            } else {
                Move-DirectoryToArchive -Path $selectedFull
            }
        }
    }
}
catch {
    Close-ProgressForm
    Show-Message ("Datengrab konnte den Vorgang nicht abschließen.`n`n$($_.Exception.Message)`n`nSicherheitsregel: Unvollständige Archive werden nicht automatisch überschrieben oder gelöscht. Prüfe im Zweifel Quelle und Ziel, bevor du etwas manuell entfernst.") 'Datengrab – Fehler' ([System.Windows.Forms.MessageBoxIcon]::Error)
    exit 1
}
