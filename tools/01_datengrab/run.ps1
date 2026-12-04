#requires -Version 5.1
<#
ctools Modul: Datengrab
Kompatibel zu bestehenden .junction.ini-Archiven (FormatVersion=1, SHA256, PathHashLength=16).
#>

param(
    [Parameter(Mandatory = $true)]
    [string]$ContextFile
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# --- Konfiguration (Produktivpfade für alle Benutzerkonten) ---
$SourceRoot = 'C:\Users\carme\Desktop\Bildbearbeitung'
$TargetRoot = 'E:\video2'
$MetadataFileName = '.junction.ini'

# --- Plugin-API Helfer ---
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
    if ($Bytes -ge 1TB) { return ('{0:N2} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Normalize-Path {
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path)
    if ($full.Length -gt 3) { $full = $full.TrimEnd([char]'\') }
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
    if ([string]::Equals($c, $p, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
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
    } finally {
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

function Read-Metadata {
    param([Parameter(Mandatory = $true)][string]$TargetPath)
    $metaPath = Get-MetadataPath $TargetPath
    if (-not [System.IO.File]::Exists($metaPath)) {
        throw "Im Archivordner fehlt die Verwaltungsdatei '$MetadataFileName'."
    }
    $result = @{}
    foreach ($line in [System.IO.File]::ReadAllLines($metaPath, [System.Text.Encoding]::UTF8)) {
        $sep = $line.IndexOf('=')
        if ($sep -gt 0) {
            $result[$line.Substring(0, $sep)] = $line.Substring($sep + 1)
        }
    }
    foreach ($req in @('FormatVersion', 'SourcePath', 'TargetPath', 'Status', 'HashAlgorithm', 'PathHashLength')) {
        if (-not $result.ContainsKey($req)) {
            throw "Die Verwaltungsdatei ist unvollständig (Eintrag '$req' fehlt)."
        }
    }
    if ($result['FormatVersion'] -ne '1' -or $result['HashAlgorithm'] -ne 'SHA256' -or $result['PathHashLength'] -ne '16') {
        throw 'Die Verwaltungsdatei hat ein unbekanntes Format.'
    }
    return $result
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
    $lines = New-Object 'System.Collections.Generic.List[string]'
    [void]$lines.Add('FormatVersion=1')
    [void]$lines.Add("SourcePath=$(Normalize-Path $SourcePath)")
    [void]$lines.Add("TargetPath=$(Normalize-Path $TargetPath)")
    [void]$lines.Add('HashAlgorithm=SHA256')
    [void]$lines.Add('PathHashLength=16')
    [void]$lines.Add("Status=$Status")
    [void]$lines.Add("CreatedUtc=$CreatedUtc")
    [void]$lines.Add("UpdatedUtc=$UpdatedUtc")

    if ([System.IO.File]::Exists($metaPath)) {
        $attrs = [System.IO.File]::GetAttributes($metaPath)
        $clean = $attrs -band (-bnot [System.IO.FileAttributes]::Hidden)
        if ($clean -ne $attrs) { [System.IO.File]::SetAttributes($metaPath, $clean) }
    }
    try {
        [System.IO.File]::WriteAllLines($metaPath, $lines.ToArray(), [System.Text.Encoding]::UTF8)
    } finally {
        if ([System.IO.File]::Exists($metaPath)) {
            try {
                $a = [System.IO.File]::GetAttributes($metaPath)
                [System.IO.File]::SetAttributes($metaPath, ($a -bor [System.IO.FileAttributes]::Hidden))
            } catch {}
        }
    }
}

# --- Native NTFS-Junction Unterstützung ---
function Initialize-NativeJunctionSupport {
    if ('Datengrab.Reparse' -as [type]) { return }
    Add-Type -Language CSharp -TypeDefinition @'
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
                    throw new IOException("Kein NTFS-Junction-Reparse-Point: " + path);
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
            Array.Copy(BitConverter.GetBytes((ushort)(8 + pathLength)), 0, input, 4, 2);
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
                if (!success) { try { Directory.Delete(linkPath, false); } catch {} }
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
}

# --- Dateibaum, Kopie & SHA-256 ---
function Get-DirectorySizeFast {
    param([string]$Root)
    [long]$total = 0
    [int]$count = 0
    $queue = New-Object 'System.Collections.Generic.Queue[string]'
    $queue.Enqueue($Root)
    while ($queue.Count -gt 0) {
        $curr = $queue.Dequeue()
        try {
            foreach ($item in [System.IO.DirectoryInfo]::new($curr).GetFileSystemInfos()) {
                if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                if (($item.Attributes -band [System.IO.FileAttributes]::Directory) -ne 0) {
                    $queue.Enqueue($item.FullName)
                } else {
                    $total += ([System.IO.FileInfo]$item).Length
                    $count++
                }
            }
        } catch {}
    }
    return [pscustomobject]@{ Bytes = $total; Files = $count }
}

function Get-TreeManifest {
    param([Parameter(Mandatory = $true)][string]$Root, [switch]$ExcludeRootMetadata)
    $rootFull = Normalize-Path $Root
    if (-not [System.IO.Directory]::Exists($rootFull)) { throw "Ordner nicht gefunden: $rootFull" }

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
                throw "Verschachtelter Reparse Point gefunden (Abbruch aus Sicherheitsgründen): $($item.FullName)"
            }
            $relative = $item.FullName.Substring($rootFull.Length).TrimStart([char]'\')
            if ($ExcludeRootMetadata -and $relative -and -not $relative.Contains('\') -and
                [string]::Equals($relative, $MetadataFileName, [System.StringComparison]::OrdinalIgnoreCase)) {
                continue
            }
            if (($attrs -band [System.IO.FileAttributes]::Directory) -ne 0) {
                $directories.Add([pscustomobject]@{
                    RelativePath = $relative; CreationTimeUtc = $item.CreationTimeUtc; LastWriteTimeUtc = $item.LastWriteTimeUtc; Attributes = $attrs
                })
                $queue.Enqueue($item.FullName)
            } else {
                $fi = [System.IO.FileInfo]$item
                $files.Add([pscustomobject]@{
                    RelativePath = $relative; Length = [long]$fi.Length; CreationTimeUtc = $fi.CreationTimeUtc; LastWriteTimeUtc = $fi.LastWriteTimeUtc; Attributes = $attrs
                })
                $totalBytes += [long]$fi.Length
            }
        }
    }
    return [pscustomobject]@{ Root = $rootFull; Files = $files.ToArray(); Directories = $directories.ToArray(); TotalBytes = $totalBytes; FileCount = $files.Count }
}

function Test-DriveFreeSpace {
    param([string]$TargetPath, [long]$RequiredBytes)
    $root = [System.IO.Path]::GetPathRoot((Normalize-Path $TargetPath))
    $drive = New-Object System.IO.DriveInfo($root)
    if (-not $drive.IsReady) { throw "Ziellaufwerk '$root' ist nicht bereit." }
    # 5 % Sicherheitsreserve (mind. 50 MB)
    [long]$needed = $RequiredBytes + [Math]::Max([long](50MB), [long]($RequiredBytes * 0.05))
    if ($drive.AvailableFreeSpace -lt $needed) {
        throw "Zu wenig freier Speicher auf '$root': Benötigt ca. $(Format-Bytes $needed), verfügbar $(Format-Bytes $drive.AvailableFreeSpace)."
    }
}

function Copy-TreeContents {
    param(
        [string]$FromRoot,
        [string]$ToRoot,
        $Manifest,
        [string]$Label = 'Kopiere',
        [string]$BatchPrefix = ''
    )
    if (-not [System.IO.Directory]::Exists($ToRoot)) { [void][System.IO.Directory]::CreateDirectory($ToRoot) }
    foreach ($d in ($Manifest.Directories | Sort-Object { $_.RelativePath.Length })) {
        $dest = Join-Path $ToRoot $d.RelativePath
        if (-not [System.IO.Directory]::Exists($dest)) { [void][System.IO.Directory]::CreateDirectory($dest) }
    }

    [long]$copied = 0
    [long]$total = [Math]::Max([long]1, [long]$Manifest.TotalBytes)
    $fileTotal = $Manifest.Files.Count
    $fileIdx = 0
    $buffer = New-Object byte[] (4 * 1024 * 1024) # 4 MB Puffer für höheren Durchsatz
    $emptyBytes = New-Object byte[] 0
    $sourceHashes = @{}
    $lastPct = -1
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    foreach ($file in $Manifest.Files) {
        $fileIdx++
        $src = Join-Path $FromRoot $file.RelativePath
        $dst = Join-Path $ToRoot $file.RelativePath
        $parent = [System.IO.Path]::GetDirectoryName($dst)
        if (-not [System.IO.Directory]::Exists($parent)) { [void][System.IO.Directory]::CreateDirectory($parent) }

        $pctStart = [int][Math]::Min(100, [Math]::Round(($copied * 100.0) / $total))
        Send-Progress $pctStart "$BatchPrefix$Label – Datei $fileIdx/$fileTotal`: $($file.RelativePath)"
        Send-Log "$BatchPrefix[$fileIdx/$fileTotal] Kopiere $($file.RelativePath) ($(Format-Bytes $file.Length))" 'info'

        $inStream = $null; $outStream = $null; $sha = $null
        try {
            $sha = [System.Security.Cryptography.SHA256]::Create()
            $inStream = [System.IO.File]::Open($src, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            $outStream = [System.IO.File]::Open($dst, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            while (($read = $inStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                [void]$sha.TransformBlock($buffer, 0, $read, $null, 0)
                $outStream.Write($buffer, 0, $read)
                $copied += [long]$read
                $pct = [int][Math]::Min(100, [Math]::Round(($copied * 100.0) / $total))
                if ($pct -ne $lastPct) {
                    $lastPct = $pct
                    Send-Progress $pct "$BatchPrefix$Label – Datei $fileIdx/$fileTotal`: $($file.RelativePath)"
                }
            }
            $outStream.Flush()
            [void]$sha.TransformFinalBlock($emptyBytes, 0, 0)
            $sourceHashes[$file.RelativePath] = @{
                Hash             = ([System.BitConverter]::ToString($sha.Hash) -replace '-', '')
                Length           = [long]$file.Length
                LastWriteTimeUtc = $file.LastWriteTimeUtc
            }
        } finally {
            if ($null -ne $sha) { $sha.Dispose() }
            if ($null -ne $outStream) { $outStream.Dispose() }
            if ($null -ne $inStream) { $inStream.Dispose() }
        }
        [System.IO.File]::SetCreationTimeUtc($dst, $file.CreationTimeUtc)
        [System.IO.File]::SetLastWriteTimeUtc($dst, $file.LastWriteTimeUtc)
        $mask = [System.IO.FileAttributes]::ReadOnly -bor [System.IO.FileAttributes]::Hidden -bor
                [System.IO.FileAttributes]::System -bor [System.IO.FileAttributes]::Archive -bor
                [System.IO.FileAttributes]::NotContentIndexed -bor [System.IO.FileAttributes]::Temporary
        $pres = $file.Attributes -band $mask
        if ($pres -eq 0) { $pres = [System.IO.FileAttributes]::Normal }
        [System.IO.File]::SetAttributes($dst, $pres)
    }

    foreach ($d in ($Manifest.Directories | Sort-Object { $_.RelativePath.Length } -Descending)) {
        $dd = Join-Path $ToRoot $d.RelativePath
        [System.IO.Directory]::SetCreationTimeUtc($dd, $d.CreationTimeUtc)
        [System.IO.Directory]::SetLastWriteTimeUtc($dd, $d.LastWriteTimeUtc)
    }
    $sw.Stop()
    $sec = [Math]::Max(0.1, $sw.Elapsed.TotalSeconds)
    $mbps = [Math]::Round(($copied / 1MB) / $sec, 1)
    Send-Log "$BatchPrefix Kopieren fertig: $fileTotal Dateien, $(Format-Bytes $copied) in $([Math]::Round($sec, 1)) s ($mbps MB/s)" 'ok'
    return $sourceHashes
}

function Assert-TreesEqual {
    param(
        [string]$LeftRoot,
        [string]$RightRoot,
        [string]$Label = 'Prüfe SHA-256',
        [switch]$ExcludeLeftRootMetadata,
        [string]$BatchPrefix = '',
        [hashtable]$ExpectedLeftHashes = $null
    )
    $left = Get-TreeManifest -Root $LeftRoot -ExcludeRootMetadata:$ExcludeLeftRootMetadata
    $right = Get-TreeManifest -Root $RightRoot -ExcludeRootMetadata
    if ($left.Files.Count -ne $right.Files.Count) { throw "Prüfung fehlgeschlagen: unterschiedliche Dateianzahl." }
    if ($left.Directories.Count -ne $right.Directories.Count) { throw "Prüfung fehlgeschlagen: unterschiedliche Ordnerstruktur." }

    $rightMap = @{}
    foreach ($f in $right.Files) { $rightMap[$f.RelativePath] = $f }
    foreach ($f in $left.Files) {
        if (-not $rightMap.ContainsKey($f.RelativePath)) { throw "Datei fehlt im Ziel: $($f.RelativePath)" }
        if ([long]$f.Length -ne [long]$rightMap[$f.RelativePath].Length) { throw "Dateigröße abweichend: $($f.RelativePath)" }
    }

    [long]$total = [Math]::Max([long]1, [long]$left.TotalBytes)
    [long]$checked = 0
    $fileTotal = $left.Files.Count
    $fileIdx = 0
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    foreach ($f in $left.Files) {
        $fileIdx++
        $pctStart = [int][Math]::Min(100, [Math]::Round(($checked * 100.0) / $total))
        Send-Progress $pctStart "$BatchPrefix$Label – Datei $fileIdx/$fileTotal`: $($f.RelativePath)"
        $h1 = $null
        if ($null -ne $ExpectedLeftHashes -and $ExpectedLeftHashes.ContainsKey($f.RelativePath)) {
            $cached = $ExpectedLeftHashes[$f.RelativePath]
            if ([long]$f.Length -eq [long]$cached.Length -and $f.LastWriteTimeUtc -eq $cached.LastWriteTimeUtc) {
                $h1 = $cached.Hash
            }
        }
        if (-not $h1) {
            $h1 = (Get-FileHash -LiteralPath (Join-Path $LeftRoot $f.RelativePath) -Algorithm SHA256).Hash
        }
        $h2 = (Get-FileHash -LiteralPath (Join-Path $RightRoot $f.RelativePath) -Algorithm SHA256).Hash
        if ($h1 -ne $h2) { throw "SHA-256-Prüfung fehlgeschlagen: $($f.RelativePath)" }
        $checked += [long]$f.Length
        $pct = [int][Math]::Min(100, [Math]::Round(($checked * 100.0) / $total))
        Send-Progress $pct "$BatchPrefix$Label – Datei $fileIdx/$fileTotal`: $($f.RelativePath)"
    }
    $sw.Stop()
    Send-Log "$BatchPrefix SHA-256 verifiziert: $fileTotal/$fileTotal Dateien OK in $([Math]::Round($sw.Elapsed.TotalSeconds, 1)) s" 'ok'
}

function Test-DirectoryRenameAvailability {
    param([string]$Path)
    $full = Normalize-Path $Path
    $parent = [System.IO.Path]::GetDirectoryName($full)
    $probe = Join-Path $parent ('.Datengrab-Pruefung-' + [Guid]::NewGuid().ToString('N'))
    $moved = $false
    try {
        [System.IO.Directory]::Move($full, $probe)
        $moved = $true
        [System.IO.Directory]::Move($probe, $full)
        $moved = $false
    } catch {
        $err = $_.Exception.Message
        if ($moved -and [System.IO.Directory]::Exists($probe) -and -not [System.IO.Directory]::Exists($full)) {
            try { [System.IO.Directory]::Move($probe, $full) } catch {
                throw "KRITISCH: Ordner konnte nach Vorabprüfung nicht zurückbenannt werden. Liegt unter: $probe"
            }
        }
        throw "Ordner '$full' ist gesperrt (z. B. offenes GIMP/Programm). Keine Daten verändert. ($err)"
    }
}

$script:RestrictToProject = $true

function Test-IsSafePath {
    param([string]$Path)
    $p = Normalize-Path $Path
    if ($p.Length -le 3) { return $false } # Kein Laufwerks-Root (z. B. C:\)
    $tRoot = Normalize-Path $TargetRoot
    if ((Test-PathEqual $p $tRoot) -or (Test-IsDescendantPath $p $tRoot)) { return $false }
    $blocked = @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData) | Where-Object { $_ }
    foreach ($b in $blocked) {
        $bn = Normalize-Path $b
        if ((Test-PathEqual $p $bn) -or (Test-IsDescendantPath $p $bn)) { return $false }
    }
    return $true
}

function Move-DirectoryToArchive {
    param([string]$Path, [string]$BatchPrefix = '')
    $source = Normalize-Path $Path
    $sourceRootFull = Normalize-Path $SourceRoot
    $targetRootFull = Normalize-Path $TargetRoot

    if (-not (Test-IsSafePath $source)) {
        throw "Systemordner, Laufwerks-Roots oder das Archivziel selbst dürfen nicht ausgelagert werden: $source"
    }
    if ($script:RestrictToProject -and -not (Test-IsDescendantPath $source $sourceRootFull)) {
        throw "Ordner liegt außerhalb von '$sourceRootFull':`n$source`n`nTipp: Entferne im Ribbon den Haken bei 'Nur Projektordner (Schutz)', um auch andere Ordner freizugeben."
    }
    if (-not [System.IO.Directory]::Exists($source)) { throw "Ordner existiert nicht: $source" }
    $info = Get-Item -LiteralPath $source -Force
    if (($info.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Ordner ist bereits eine Junction: $source"
    }

    Send-Log "$BatchPrefix Vorabprüfung (Sperrtest) für: $source" 'info'
    Test-DirectoryRenameAvailability -Path $source
    $manifest = Get-TreeManifest -Root $source
    Test-DriveFreeSpace -TargetPath $targetRootFull -RequiredBytes $manifest.TotalBytes

    $target = Get-TargetPathForSource $source
    if ([System.IO.Directory]::Exists($target) -or [System.IO.File]::Exists($target)) {
        throw "Archivziel existiert bereits und wird nicht überschrieben: $target"
    }

    Send-Log "$BatchPrefix Archiviere '$source' ($($manifest.FileCount) Dateien, $(Format-Bytes $manifest.TotalBytes)) -> $target" 'info'
    [void][System.IO.Directory]::CreateDirectory($targetRootFull)
    [void][System.IO.Directory]::CreateDirectory($target)

    $createdUtc = [DateTime]::UtcNow.ToString('o')
    $backup = Join-Path ([System.IO.Path]::GetDirectoryName($source)) ('.Datengrab-original-' + [Guid]::NewGuid().ToString('N'))
    $linkCreated = $false
    $active = $false

    try {
        Write-Metadata -TargetPath $target -SourcePath $source -Status 'Preparing' -CreatedUtc $createdUtc
        $copiedHashes = Copy-TreeContents -FromRoot $source -ToRoot $target -Manifest $manifest -Label 'Kopiere ins Archiv' -BatchPrefix $BatchPrefix
        Write-Metadata -TargetPath $target -SourcePath $source -Status 'Copied' -CreatedUtc $createdUtc

        # Original erst umbenennen (Sperre gegen Änderungen), dann 1x vollständig per SHA-256 verifizieren
        Send-Progress -1 "$BatchPrefix Bereite SHA-256-Prüfung & Junction vor…"
        [System.IO.Directory]::Move($source, $backup)
        try {
            Assert-TreesEqual -LeftRoot $backup -RightRoot $target -Label 'Prüfe SHA-256' -BatchPrefix $BatchPrefix -ExpectedLeftHashes $copiedHashes
            [Datengrab.Reparse]::CreateJunction($source, $target)
            $linkCreated = $true
            $actual = [Datengrab.Reparse]::GetMountPointTarget($source)
            if (-not (Test-PathEqual $actual $target)) { throw "Junction zeigt unerwartet auf '$actual'." }
            Write-Metadata -TargetPath $target -SourcePath $source -Status 'Active' -CreatedUtc $createdUtc
            $active = $true
        } catch {
            $inner = $_
            if ($linkCreated -and [System.IO.Directory]::Exists($source)) {
                try { [Datengrab.Reparse]::DeleteJunction($source) } catch {}
            }
            if ([System.IO.Directory]::Exists($backup) -and -not [System.IO.Directory]::Exists($source)) {
                try { [System.IO.Directory]::Move($backup, $source) } catch {}
            }
            try { Write-Metadata -TargetPath $target -SourcePath $source -Status 'Error' -CreatedUtc $createdUtc } catch {}
            throw $inner
        }

        if ($active -and [System.IO.Directory]::Exists($backup)) {
            Send-Log "$BatchPrefix Junction aktiv -> entferne lokales Original-Backup…" 'info'
            try { Remove-Item -LiteralPath $backup -Recurse -Force } catch {
                Send-Log "$BatchPrefix Junction aktiv, aber Backup konnte nicht gelöscht werden: $backup" 'warn'
            }
        }
        Send-Log "$BatchPrefix Erfolgreich ausgelagert: $source -> $target" 'ok'
    } catch {
        if (-not $active -and [System.IO.Directory]::Exists($target)) {
            $sourceSafe = $false
            try {
                if ([System.IO.Directory]::Exists($source) -and -not [System.IO.Directory]::Exists($backup)) {
                    $sAttr = [System.IO.File]::GetAttributes($source)
                    if (($sAttr -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                        $sourceSafe = $true
                    }
                }
            } catch {}

            if ($sourceSafe) {
                try {
                    Remove-Item -LiteralPath $target -Recurse -Force
                    Send-Log "$BatchPrefix Rollback: Verwaistes Zielarchiv auf großer Platte wieder entfernt (Original auf C: intakt): $target" 'warn'
                } catch {
                    try { Write-Metadata -TargetPath $target -SourcePath $source -Status 'Error' -CreatedUtc $createdUtc } catch {}
                }
            } else {
                try { Write-Metadata -TargetPath $target -SourcePath $source -Status 'Error' -CreatedUtc $createdUtc } catch {}
            }
        }
        throw
    }
}

function Restore-DirectoryFromArchive {
    param([string]$Path, [string]$BatchPrefix = '')
    $source = Normalize-Path $Path

    if ($script:RestrictToProject -and -not (Test-IsDescendantPath $source $SourceRoot)) {
        throw "Junction liegt außerhalb von '$SourceRoot':`n$source`n`nTipp: Entferne im Ribbon den Haken bei 'Nur Projektordner (Schutz)', um sie wiederherzustellen."
    }
    if (-not [System.IO.Directory]::Exists($source)) { throw "Junction existiert nicht: $source" }
    $srcAttr = [System.IO.File]::GetAttributes($source)
    if (($srcAttr -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
        throw "Ordner ist keine Junction (kann nicht wiederhergestellt werden): $source"
    }

    # Umbenennungssicher: tatsächliches Ziel direkt aus der NTFS-Junction lesen statt aus Pfad-Hash zu raten
    $actualRaw = [Datengrab.Reparse]::GetMountPointTarget($source)
    if ([string]::IsNullOrWhiteSpace($actualRaw)) { throw "Junction-Ziel konnte nicht gelesen werden: $source" }
    $target = Normalize-Path $actualRaw

    if (-not (Test-IsDescendantPath $target $TargetRoot)) {
        throw "Sicherheitsabbruch: Junction zeigt außerhalb des Datengrabs ('$TargetRoot'): $target"
    }
    if (-not [System.IO.Directory]::Exists($target)) { throw "Archivziel fehlt: $target" }
    $meta = Read-Metadata $target
    if (-not (Test-PathEqual $meta['TargetPath'] $target)) {
        throw "Metadaten TargetPath ('$($meta['TargetPath'])') passt nicht zum Archivordner '$target'."
    }
    if ($meta['Status'] -notin @('Active', 'Restoring')) {
        throw "Archivstatus ist '$($meta['Status'])' statt 'Active'."
    }
    if (-not (Test-PathEqual $meta['SourcePath'] $source)) {
        Send-Log "$BatchPrefix Hinweis: Ordner wurde verschoben/umbenannt (alt: '$($meta['SourcePath'])' -> neu: '$source') – stelle am aktuellen Ort wieder her." 'info'
    }

    $manifest = Get-TreeManifest -Root $target -ExcludeRootMetadata
    Test-DriveFreeSpace -TargetPath $SourceRoot -RequiredBytes $manifest.TotalBytes

    Send-Log "$BatchPrefix Stelle wieder her: $source ($($manifest.FileCount) Dateien, $(Format-Bytes $manifest.TotalBytes))" 'info'
    $staging = Join-Path ([System.IO.Path]::GetDirectoryName($source)) ('.Datengrab-restore-' + [Guid]::NewGuid().ToString('N'))
    $createdUtc = if ($meta.ContainsKey('CreatedUtc')) { $meta['CreatedUtc'] } else { '' }
    $restored = $false

    try {
        Write-Metadata -TargetPath $target -SourcePath $source -Status 'Restoring' -CreatedUtc $createdUtc
        [void][System.IO.Directory]::CreateDirectory($staging)
        $copiedHashes = Copy-TreeContents -FromRoot $target -ToRoot $staging -Manifest $manifest -Label 'Kopiere zurück' -BatchPrefix $BatchPrefix
        Assert-TreesEqual -LeftRoot $target -RightRoot $staging -Label 'Prüfe Rückkopie (SHA-256)' -ExcludeLeftRootMetadata -BatchPrefix $BatchPrefix -ExpectedLeftHashes $copiedHashes

        [Datengrab.Reparse]::DeleteJunction($source)
        try {
            [System.IO.Directory]::Move($staging, $source)
            $restored = $true
        } catch {
            $moveErr = $_
            if (-not [System.IO.Directory]::Exists($source)) {
                try { [Datengrab.Reparse]::CreateJunction($source, $target) } catch {}
                try { Write-Metadata -TargetPath $target -SourcePath $source -Status 'Active' -CreatedUtc $createdUtc } catch {}
            }
            throw $moveErr
        }

        Write-Metadata -TargetPath $target -SourcePath $source -Status 'Restored' -CreatedUtc $createdUtc
        Remove-Item -LiteralPath $target -Recurse -Force
        Send-Log "$BatchPrefix Wiederhergestellt auf schneller Platte: $source" 'ok'
    } catch {
        if (-not $restored -and [System.IO.Directory]::Exists($source)) {
            try {
                if (Test-PathEqual ([Datengrab.Reparse]::GetMountPointTarget($source)) $target) {
                    Write-Metadata -TargetPath $target -SourcePath $source -Status 'Active' -CreatedUtc $createdUtc
                }
            } catch {}
        }
        throw
    }
}

# --- Direkte Unterordner des aktuellen Verzeichnisses (Standard-Explorer-Ansicht) ---
function Show-Subfolders {
    param([string]$WorkingDir)
    $root = Normalize-Path $WorkingDir
    Send-Progress -1 "Lese Unterordner in $root…"

    $stats = New-Object 'System.Collections.Generic.List[object]'
    try {
        $srcDriveRoot = [System.IO.Path]::GetPathRoot((Normalize-Path $SourceRoot))
        $dSrc = New-Object System.IO.DriveInfo($srcDriveRoot)
        if ($dSrc.IsReady) {
            $pctFree = [Math]::Round(($dSrc.AvailableFreeSpace * 100.0) / $dSrc.TotalSize, 1)
            $tone = if ($pctFree -lt 15) { 'danger' } elseif ($pctFree -lt 25) { 'warn' } else { 'ok' }
            $stats.Add(@{ label = "Frei auf $srcDriveRoot"; value = Format-Bytes $dSrc.AvailableFreeSpace; sub = "$pctFree% frei"; tone = $tone })
        }
    } catch {}

    try {
        $tgtDriveRoot = [System.IO.Path]::GetPathRoot((Normalize-Path $TargetRoot))
        $dTgt = New-Object System.IO.DriveInfo($tgtDriveRoot)
        if ($dTgt.IsReady) {
            $pctFree = [Math]::Round(($dTgt.AvailableFreeSpace * 100.0) / $dTgt.TotalSize, 1)
            $tone = if ($pctFree -lt 10) { 'danger' } elseif ($pctFree -lt 20) { 'warn' } else { 'normal' }
            $stats.Add(@{ label = "Frei auf $tgtDriveRoot"; value = Format-Bytes $dTgt.AvailableFreeSpace; sub = "$pctFree% frei"; tone = $tone })
        } else {
            $stats.Add(@{ label = "Laufwerk $tgtDriveRoot"; value = 'Nicht bereit'; sub = $TargetRoot; tone = 'warn' })
        }
    } catch {}

    $entries = New-Object 'System.Collections.Generic.List[object]'
    [int]$localCount = 0
    [int]$junctionCount = 0
    [long]$localTotalBytes = 0

    $directFilesCount = 0
    if ([System.IO.Directory]::Exists($root)) {
        $directFilesCount = @(Get-ChildItem -LiteralPath $root -File -ErrorAction SilentlyContinue).Count
        $subDirs = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)
        foreach ($d in $subDirs) {
            $isJunction = (($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
            # Bei bereits ausgelagerten Junctions nicht die langsame HDD E:\ rekursiv durchrechnen -> blitzschnell!
            $sz = if ($isJunction) { [pscustomobject]@{ Bytes = [long]-1; Files = 0 } } else { Get-DirectorySizeFast -Root $d.FullName }
            $inSource = Test-IsDescendantPath $d.FullName $SourceRoot
            $isAllowed = (Test-IsSafePath $d.FullName) -and ((-not $script:RestrictToProject) -or $inSource)

            $rowTone = ''
            $statusText = if ($isJunction) {
                $junctionCount++
                $rowTone = 'junction'
                '🔗 Ausgelagert (Junction)'
            } elseif ($inSource) {
                $localCount++
                $localTotalBytes += $sz.Bytes
                'Lokal'
            } elseif ($isAllowed) {
                $localCount++
                $localTotalBytes += $sz.Bytes
                'Lokal (freigegeben)'
            } else {
                $localCount++
                $localTotalBytes += $sz.Bytes
                'Geschützt (außerhalb Projekt)'
            }

            $entries.Add([pscustomobject]@{
                Path      = $d.FullName
                Name      = $d.Name
                Status    = $statusText
                Bytes     = [long]$sz.Bytes
                SizeText  = if ($isJunction) { '→ Archiv (E:)' } else { Format-Bytes $sz.Bytes }
                FileCount = if ($isJunction) { '–' } else { [string]$sz.Files }
                FileNum   = [int]$sz.Files
                Modified  = $d.LastWriteTime.ToString('dd.MM.yyyy HH:mm')
                RowTone   = $rowTone
            })
        }
    }

    $stats.Add(@{
        label = 'Lokale Unterordner'
        value = Format-Bytes $localTotalBytes
        sub   = "$localCount lokal, $junctionCount ausgelagert ($directFilesCount Dateien direkt hier)"
        tone  = 'normal'
    })

    $curLeaf = [System.IO.Path]::GetFileName($root)
    if ([string]::IsNullOrWhiteSpace($curLeaf)) { $curLeaf = $root }
    $curIsJunction = ([System.IO.Directory]::Exists($root) -and (([System.IO.File]::GetAttributes($root) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0))
    $stats.Add(@{
        label = 'Aktueller Ordner'
        value = $curLeaf
        sub   = if ($curIsJunction) { '🔗 Ausgelagert (Junction)' } elseif (Test-IsDescendantPath $root $SourceRoot) { 'Lokal im Quellstamm' } elseif (Test-PathEqual $root $SourceRoot) { 'Quellstamm (lokal)' } else { 'Außerhalb Quellstamm' }
        tone  = if ($curIsJunction) { 'warn' } else { 'ok' }
    })

    $rows = New-Object 'System.Collections.Generic.List[object]'
    foreach ($e in ($entries | Sort-Object Bytes -Descending)) {
        $rows.Add(@{
            Path      = $e.Path
            Name      = $e.Name
            Status    = $e.Status
            Bytes     = [long]$e.Bytes
            SizeText  = $e.SizeText
            FileCount = $e.FileCount
            FileNum   = [int]$e.FileNum
            Modified  = $e.Modified
            _rowTone  = $e.RowTone
            _checked  = $false
        })
    }

    Send-Event @{ type = 'stats'; items = $stats.ToArray() }
    Send-Event @{
        type       = 'table'
        selectable = $true
        keyField   = 'Path'
        columns    = @(
            @{ field = 'Name';      header = 'Unterordner'; width = 230 }
            @{ field = 'Status';    header = 'Status';      width = 165 }
            @{ field = 'SizeText';  header = 'Größe';       width = 100; sortField = 'Bytes' }
            @{ field = 'FileCount'; header = 'Dateien';     width = 75;  sortField = 'FileNum' }
            @{ field = 'Modified';  header = 'Geändert';    width = 130 }
            @{ field = 'Path';      header = 'Pfad';        width = 0 }
        )
        rows       = $rows.ToArray()
    }
    Send-Progress 100 "$($rows.Count) Unterordner in '$curLeaf' geladen ($localCount lokal, $junctionCount ausgelagert)."
}

# --- Statistik & Übersicht (global oder rekursive Junction-Schaltzentrale) ---
function Get-ArchivePayloadInfo {
    param([string]$ArchiveDir)
    [int]$payloadFiles = 0
    [int]$subDirs = 0
    if ([System.IO.Directory]::Exists($ArchiveDir)) {
        try {
            $di = New-Object System.IO.DirectoryInfo($ArchiveDir)
            foreach ($sd in $di.EnumerateDirectories()) { $subDirs++ }
            foreach ($f in $di.EnumerateFiles()) {
                if (-not [string]::Equals($f.Name, $MetadataFileName, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $payloadFiles++
                }
            }
        } catch {
            # Im Zweifel konservativ > 0 annehmen, damit niemals blind gelöscht wird
            $payloadFiles = 1
        }
    }
    return @{ PayloadFiles = $payloadFiles; SubDirs = $subDirs }
}

function Test-JunctionMatchesArchive {
    param([string]$SourcePath, [string]$ArchivePath)
    if ([string]::IsNullOrWhiteSpace($SourcePath) -or [string]::IsNullOrWhiteSpace($ArchivePath)) {
        return @{ IsOk = $false; Label = '❗ Fehler'; Reason = 'Quell- oder Zielpfad leer.' }
    }
    if (-not [System.IO.Directory]::Exists($SourcePath)) {
        return @{ IsOk = $false; Label = '❗ Fehler'; Reason = "Originalpfad auf C: existiert nicht mehr (ggf. verschoben oder umbenannt)." }
    }
    try {
        $attr = [System.IO.File]::GetAttributes($SourcePath)
        if (($attr -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
            return @{ IsOk = $false; Label = '❗ Fehler'; Reason = 'Am Originalpfad liegt ein normaler Ordner (keine Junction).' }
        }
        Initialize-NativeJunctionSupport
        $jTgt = [Datengrab.Reparse]::GetMountPointTarget($SourcePath)
        if ($jTgt -and (Test-PathEqual $jTgt $ArchivePath)) {
            return @{ IsOk = $true; Label = '✓ OK'; Reason = 'Junction auf C: verweist exakt auf diesen Archivordner.' }
        }
        return @{ IsOk = $false; Label = '❗ Fehler'; Reason = "Junction zeigt auf ein anderes Ziel: $jTgt" }
    } catch {
        return @{ IsOk = $false; Label = '❗ Fehler'; Reason = "Junction konnte nicht geprüft werden: $($_.Exception.Message)" }
    }
}

function Build-ArchiveDetails {
    param(
        [string]$DisplayName,
        [string]$SourcePath,
        [string]$ArchivePath,
        [string]$Status,
        [string]$CreatedUtc = '',
        [bool]$TargetExists = $true,
        [bool]$HasMetadata = $true
    )
    $items = New-Object 'System.Collections.Generic.List[object]'
    $actions = New-Object 'System.Collections.Generic.List[object]'

    # Prüfen, was am Originalpfad liegt
    $srcExists = (-not [string]::IsNullOrWhiteSpace($SourcePath) -and [System.IO.Directory]::Exists($SourcePath))
    $srcIsJunction = $false
    $pointsToThisArchive = $false
    if ($srcExists) {
        try {
            $sAttr = [System.IO.File]::GetAttributes($SourcePath)
            $srcIsJunction = (($sAttr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
            if ($srcIsJunction -and $ArchivePath) {
                try {
                    Initialize-NativeJunctionSupport
                    $jTgt = [Datengrab.Reparse]::GetMountPointTarget($SourcePath)
                    if ($jTgt -and (Test-PathEqual $jTgt $ArchivePath)) { $pointsToThisArchive = $true }
                } catch {}
            }
        } catch {}
    }

    if ($Status -eq 'Active' -and $TargetExists -and $HasMetadata) {
        $items.Add(@{
            label   = 'Status'
            value   = 'Aktive Junction'
            tone    = 'ok'
            explain = 'Der Ordner ist sauber ins Datengrab ausgelagert und über eine NTFS-Junction transparent erreichbar.'
        })
        if ($ArchivePath) {
            $items.Add(@{ label = 'Archivziel'; value = $ArchivePath; tone = 'normal' })
        }
        if ($CreatedUtc) {
            $items.Add(@{ label = 'Ausgelagert am'; value = $CreatedUtc; tone = 'normal' })
        }
        if ($pointsToThisArchive) {
            $actions.Add(@{
                label   = 'Auf schnelle Platte zurückholen'
                action  = 'BatchRestore'
                style   = 'accent'
                confirm = "Diesen Ordner auf die schnelle Platte zurückholen?`n$SourcePath"
            })
        } elseif (-not $srcExists) {
            $items.Add(@{
                label   = 'Junction-Prüfung'
                value   = 'Originalpfad fehlt auf C:'
                tone    = 'danger'
                explain = 'Der in .junction.ini hinterlegte Originalpfad existiert auf C: nicht mehr (z. B. Projektordner umbenannt oder in einen anderen Unterordner verschoben). Bitte prüfen, bevor auf E: etwas gelöscht wird!'
            })
        } elseif ($srcExists -and -not $srcIsJunction) {
            $pInfo = Get-ArchivePayloadInfo -ArchiveDir $ArchivePath
            if ($pInfo.PayloadFiles -eq 0 -and $pInfo.SubDirs -eq 0) {
                $items.Add(@{
                    label   = 'Hinweis'
                    value   = 'Verwaiste leere .junction.ini'
                    tone    = 'warn'
                    explain = 'Am Originalpfad existiert bereits wieder ein normaler Ordner, und im Archiv liegt nur noch die .junction.ini (0 Nutzdaten). Ein Datenverlust beim Bereinigen ist ausgeschlossen.'
                })
                $actions.Add(@{
                    label   = 'Leeren Archiv-Rest bereinigen'
                    action  = 'CleanupErrorArchive'
                    style   = 'primary'
                    confirm = "Leeren Archiv-Rest (enthält nur .junction.ini, 0 Nutzdaten) auf der Archivplatte entfernen?`n$ArchivePath"
                })
            } else {
                $items.Add(@{
                    label   = 'Hinweis'
                    value   = 'Original ist keine Junction mehr'
                    tone    = 'warn'
                    explain = "Am Originalpfad liegt ein normaler Ordner, im Archiv liegen aber noch $($pInfo.PayloadFiles) Datei(en) / $($pInfo.SubDirs) Unterordner. Bitte manuell prüfen."
                })
            }
        }
    } elseif ($Status -in @('Error', 'Preparing', 'Copied')) {
        $pInfo = Get-ArchivePayloadInfo -ArchiveDir $ArchivePath
        $isEmptyIniOnly = ($pInfo.PayloadFiles -eq 0 -and $pInfo.SubDirs -eq 0 -and -not $pointsToThisArchive)

        if ($isEmptyIniOnly) {
            $items.Add(@{
                label   = 'Vermutliche Ursache'
                value   = "Abbruch vor dem Kopieren ($Status)"
                tone    = 'warn'
                explain = 'Der Auslagerungsversuch wurde abgebrochen, bevor Nutzdaten kopiert wurden (z. B. gesperrte Datei, unterbrochener Vorgang oder fehlende Berechtigung).'
            })
            $items.Add(@{
                label   = 'Datensicherheit'
                value   = 'Nur .junction.ini (0 Nutzdaten)'
                tone    = 'ok'
                explain = 'Im Archivordner befindet sich ausschließlich die Verwaltungsdatei .junction.ini. Ein Datenverlust beim Bereinigen ist ausgeschlossen.'
            })
            $actions.Add(@{
                label   = 'Leeren Fehler-Rest bereinigen'
                action  = 'CleanupErrorArchive'
                style   = 'primary'
                confirm = "Leeren Fehler-Ordner (enthält nur .junction.ini, 0 Nutzdaten) auf der Archivplatte endgültig entfernen?`n$ArchivePath"
            })
        } else {
            $items.Add(@{
                label   = 'Vermutliche Ursache'
                value   = "Abbruch nach Teilkopie ($Status)"
                tone    = 'danger'
                explain = "Der Auslagerungsversuch brach ab, nachdem bereits $($pInfo.PayloadFiles) Datei(en) / $($pInfo.SubDirs) Unterordner kopiert wurden (z. B. Datei im Original gesperrt oder Junction-Erstellung fehlgeschlagen)."
            })
            $items.Add(@{
                label   = 'Kein automatisches Löschen'
                value   = 'Enthält noch Nutzdaten'
                tone    = 'warn'
                explain = 'Um Datenverlust sicher auszuschließen, wird hier kein Bereinigen-Button angeboten. Bitte prüfe zuerst, ob alle Dateien am Originalpfad vollständig vorhanden sind.'
            })
        }
        $srcLabel = if (-not $srcExists) { 'Nicht gefunden' } elseif ($srcIsJunction) { 'Vorhanden (Junction)' } else { 'Vorhanden (normaler Ordner)' }
        $items.Add(@{ label = 'Originalpfad'; value = $srcLabel; tone = $(if ($srcExists) { 'ok' } else { 'danger' }) })
        if ($ArchivePath) { $items.Add(@{ label = 'Archivordner'; value = $ArchivePath; tone = 'normal' }) }
    } else {
        if (-not $TargetExists) {
            $items.Add(@{
                label   = 'Problem'
                value   = 'Junction-Ziel fehlt'
                tone    = 'danger'
                explain = "Die Junction zeigt auf '$ArchivePath', aber dieser Zielordner existiert nicht (z. B. Platte nicht angeschlossen oder Ziel verschoben/gelöscht)."
            })
        } elseif (-not $HasMetadata) {
            $items.Add(@{
                label   = 'Hinweis'
                value   = 'Fremde Junction (ohne .junction.ini)'
                tone    = 'warn'
                explain = "Diese Junction wurde nicht von ctools angelegt (oder .junction.ini fehlt im Ziel '$ArchivePath'). Sie kann nicht automatisch über Datengrab zurückgeholt werden."
            })
        }
        if ($ArchivePath) { $items.Add(@{ label = 'Zielpfad'; value = $ArchivePath; tone = 'normal' }) }
    }

    if (-not [string]::IsNullOrWhiteSpace($ArchivePath) -and [System.IO.Directory]::Exists($ArchivePath)) {
        $actions.Add(@{
            label = 'Auslagerungsort öffnen'
            type  = 'openFolder'
            path  = $ArchivePath
            style = 'default'
        })
    }

    return @{
        title   = if ($DisplayName) { $DisplayName } else { $SourcePath }
        items   = $items.ToArray()
        actions = $actions.ToArray()
    }
}

function Cleanup-EmptyErrorArchive {
    param([string]$ArchivePath)
    if ([string]::IsNullOrWhiteSpace($ArchivePath)) { throw 'Kein Archivpfad übergeben.' }
    $normArch = Normalize-Path $ArchivePath
    $normTargetRoot = Normalize-Path $TargetRoot
    if (-not (Test-IsDescendantPath $normArch $normTargetRoot)) {
        throw "Sicherheitsabbruch: Ordner liegt nicht innerhalb des Datengrabs ($normTargetRoot)."
    }
    if (-not [System.IO.Directory]::Exists($normArch)) {
        Send-Log "Archivordner existiert bereits nicht mehr: $normArch" 'info'
        return
    }
    $metaPath = Get-MetadataPath $normArch
    if (-not [System.IO.File]::Exists($metaPath)) {
        throw "Sicherheitsabbruch: Im Ordner fehlt '$MetadataFileName'."
    }
    $meta = Read-Metadata $normArch
    $st = [string]$meta['Status']
    $srcPath = [string]$meta['SourcePath']

    # Niemals löschen, wenn am Originalpfad eine aktive Junction genau auf diesen Ordner zeigt!
    if ($srcPath -and [System.IO.Directory]::Exists($srcPath)) {
        $sAttr = [System.IO.File]::GetAttributes($srcPath)
        if (($sAttr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            Initialize-NativeJunctionSupport
            $jTgt = [Datengrab.Reparse]::GetMountPointTarget($srcPath)
            if ($jTgt -and (Test-PathEqual $jTgt $normArch)) {
                throw "Sicherheitsabbruch: Eine aktive Junction am Originalpfad zeigt noch auf diesen Ordner!"
            }
        }
    }

    # Strengster Nutzdaten-Check: 0 Unterordner, 0 Dateien außer .junction.ini
    $pInfo = Get-ArchivePayloadInfo -ArchiveDir $normArch
    if ($pInfo.PayloadFiles -gt 0 -or $pInfo.SubDirs -gt 0) {
        throw "Sicherheitsabbruch: Ordner enthält noch $($pInfo.PayloadFiles) Datei(en) und $($pInfo.SubDirs) Unterordner. Datenverlust wird verhindert."
    }

    if ($st -notin @('Error', 'Preparing', 'Copied', 'Active')) {
        throw "Sicherheitsabbruch: Unerwarteter Archivstatus '$st'."
    }

    Remove-Item -LiteralPath $normArch -Recurse -Force
    Send-Log "Leeren Archiv-Rest bereinigt (nur .junction.ini, 0 Nutzdaten): $normArch" 'ok'
}

function Repair-JunctionMetadataInRoot {
    param([string]$RootDir = $SourceRoot)
    Initialize-NativeJunctionSupport
    $scanRoot = Normalize-Path $RootDir
    $targetRootNorm = Normalize-Path $TargetRoot
    if (-not [System.IO.Directory]::Exists($scanRoot)) {
        throw "Projektstamm nicht gefunden: $scanRoot"
    }

    Send-Progress -1 "Durchsuche '$scanRoot' rekursiv nach Junctions…"
    $queue = New-Object 'System.Collections.Generic.Queue[string]'
    $queue.Enqueue($scanRoot)

    [int]$scannedDirs = 0
    [int]$foundJunctions = 0
    [int]$updatedInis = 0
    [int]$alreadyOk = 0
    [int]$skippedForeign = 0

    while ($queue.Count -gt 0) {
        $cur = $queue.Dequeue()
        $scannedDirs++
        if (($scannedDirs % 50) -eq 0) {
            Send-Progress -1 "Abgleich läuft… ($scannedDirs Ordner geprüft, $foundJunctions Junctions, $updatedInis aktualisiert)"
        }
        $isJ = $false
        try {
            $attr = [System.IO.File]::GetAttributes($cur)
            $isJ = (($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
        } catch { continue }

        if ($isJ) {
            $foundJunctions++
            try {
                $jTgtRaw = [Datengrab.Reparse]::GetMountPointTarget($cur)
                if ([string]::IsNullOrWhiteSpace($jTgtRaw)) { $skippedForeign++; continue }
                $jTgt = Normalize-Path $jTgtRaw
                if (-not (Test-IsDescendantPath $jTgt $targetRootNorm)) { $skippedForeign++; continue }
                $metaPath = Get-MetadataPath $jTgt
                if (-not [System.IO.File]::Exists($metaPath)) { $skippedForeign++; continue }

                $meta = Read-Metadata $jTgt
                $oldSrc = [string]$meta['SourcePath']
                $oldTgt = [string]$meta['TargetPath']
                $st = if ($meta.ContainsKey('Status') -and $meta['Status']) { [string]$meta['Status'] } else { 'Active' }
                $createdUtc = if ($meta.ContainsKey('CreatedUtc')) { [string]$meta['CreatedUtc'] } else { '' }

                if (-not (Test-PathEqual $oldSrc $cur) -or -not (Test-PathEqual $oldTgt $jTgt)) {
                    Write-Metadata -TargetPath $jTgt -SourcePath $cur -Status $st -CreatedUtc $createdUtc
                    $updatedInis++
                    Send-Log "INI aktualisiert ($jTgt): '$oldSrc' -> '$cur'" 'ok'
                } else {
                    $alreadyOk++
                }
            } catch {
                Send-Log "Konnte Junction '$cur' nicht prüfen: $($_.Exception.Message)" 'warn'
            }
            continue
        }

        try {
            $di = New-Object System.IO.DirectoryInfo($cur)
            foreach ($sub in $di.EnumerateDirectories()) { $queue.Enqueue($sub.FullName) }
        } catch {}
    }

    Send-Progress 100 "INI-Abgleich fertig: $foundJunctions Junctions geprüft, $updatedInis aktualisiert, $alreadyOk bereits aktuell."
    return @{
        ScannedDirs    = $scannedDirs
        FoundJunctions = $foundJunctions
        UpdatedInis    = $updatedInis
        AlreadyOk      = $alreadyOk
        SkippedForeign = $skippedForeign
    }
}

function Show-Overview {
    param(
        [string]$WorkingDir,
        [switch]$RecursiveCurrent
    )
    if ($RecursiveCurrent) {
        Send-Progress -1 "Scanne Junctions rekursiv ab '$WorkingDir'…"
    } else {
        Send-Progress -1 'Lade Speicherplatz- und Datengrab-Statistik…'
    }

    $stats = New-Object 'System.Collections.Generic.List[object]'

    # 1. Laufwerk C:\ (Quelle)
    try {
        $srcDriveRoot = [System.IO.Path]::GetPathRoot((Normalize-Path $SourceRoot))
        $dSrc = New-Object System.IO.DriveInfo($srcDriveRoot)
        if ($dSrc.IsReady) {
            $pctFree = [Math]::Round(($dSrc.AvailableFreeSpace * 100.0) / $dSrc.TotalSize, 1)
            $tone = if ($pctFree -lt 15) { 'danger' } elseif ($pctFree -lt 25) { 'warn' } else { 'ok' }
            $stats.Add(@{
                label = "Frei auf $srcDriveRoot"
                value = Format-Bytes $dSrc.AvailableFreeSpace
                sub   = "$pctFree% von $(Format-Bytes $dSrc.TotalSize)"
                tone  = $tone
            })
        }
    } catch {}

    # 2. Ziellaufwerk (große Platte)
    try {
        $tgtDriveRoot = [System.IO.Path]::GetPathRoot((Normalize-Path $TargetRoot))
        $dTgt = New-Object System.IO.DriveInfo($tgtDriveRoot)
        if ($dTgt.IsReady) {
            $pctFree = [Math]::Round(($dTgt.AvailableFreeSpace * 100.0) / $dTgt.TotalSize, 1)
            $tone = if ($pctFree -lt 10) { 'danger' } elseif ($pctFree -lt 20) { 'warn' } else { 'normal' }
            $stats.Add(@{
                label = "Frei auf $tgtDriveRoot"
                value = Format-Bytes $dTgt.AvailableFreeSpace
                sub   = "$pctFree% von $(Format-Bytes $dTgt.TotalSize)"
                tone  = $tone
            })
        } else {
            $stats.Add(@{ label = "Laufwerk $tgtDriveRoot"; value = 'Nicht bereit'; sub = $TargetRoot; tone = 'warn' })
        }
    } catch {
        $stats.Add(@{ label = 'Große Platte'; value = 'Nicht verbunden'; sub = $TargetRoot; tone = 'warn' })
    }

    # 3. Archive / Junctions scannen
    $rows = New-Object 'System.Collections.Generic.List[object]'
    [long]$totalArchivedBytes = 0
    [int]$activeCount = 0
    [int]$scannedDirs = 0

    if ($RecursiveCurrent) {
        Initialize-NativeJunctionSupport
        $scanRoot = Normalize-Path $WorkingDir
        if ([System.IO.Directory]::Exists($scanRoot)) {
            $queue = New-Object 'System.Collections.Generic.Queue[string]'
            $queue.Enqueue($scanRoot)
            while ($queue.Count -gt 0) {
                $cur = $queue.Dequeue()
                $scannedDirs++
                if (($scannedDirs % 40) -eq 0) {
                    Send-Progress -1 "Scanne Unterordner… ($scannedDirs geprüft, $($rows.Count) Junctions gefunden)"
                }
                $isJ = $false
                try {
                    $attr = [System.IO.File]::GetAttributes($cur)
                    $isJ = (($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
                } catch { continue }

                if ($isJ) {
                    # Junction gefunden → nicht weiter absteigen, Ziel und Status ermitteln
                    $jTarget = ''
                    try { $jTarget = [Datengrab.Reparse]::GetMountPointTarget($cur) } catch {}
                    $tgtExists = (-not [string]::IsNullOrWhiteSpace($jTarget) -and [System.IO.Directory]::Exists($jTarget))
                    $hasMeta = ($tgtExists -and [System.IO.File]::Exists((Get-MetadataPath $jTarget)))
                    $statusRaw = 'Fremd'
                    $statusLabel = '⚠ Ohne .junction.ini'
                    $createdUtc = ''
                    $rowTone = 'warn'
                    [long]$bytes = 0
                    [int]$fileCnt = 0

                    if ($tgtExists) {
                        $sz = Get-DirectorySizeFast -Root $jTarget
                        $bytes = [long]$sz.Bytes
                        $fileCnt = [int]$sz.Files
                    }
                    if (-not $tgtExists) {
                        $statusRaw = 'MissingTarget'
                        $statusLabel = '❗ Ziel fehlt'
                        $rowTone = 'warn'
                    } elseif ($hasMeta) {
                        try {
                            $meta = Read-Metadata $jTarget
                            $statusRaw = [string]$meta['Status']
                            if ($meta.ContainsKey('CreatedUtc')) { $createdUtc = [string]$meta['CreatedUtc'] }
                            if ($statusRaw -eq 'Active') {
                                $statusLabel = '🔗 Active'
                                $rowTone = 'junction'
                                $activeCount++
                                $totalArchivedBytes += $bytes
                            } else {
                                $statusLabel = $statusRaw
                                $rowTone = if ($statusRaw -eq 'Error') { 'warn' } else { '' }
                            }
                        } catch {}
                    } else {
                        $totalArchivedBytes += $bytes
                    }

                    $name = [System.IO.Path]::GetFileName($cur)
                    $jCheck = Test-JunctionMatchesArchive -SourcePath $cur -ArchivePath $jTarget
                    if (-not $jCheck.IsOk) { $rowTone = 'warn' }
                    $details = Build-ArchiveDetails -DisplayName $name -SourcePath $cur -ArchivePath $jTarget -Status $statusRaw -CreatedUtc $createdUtc -TargetExists $tgtExists -HasMetadata $hasMeta
                    $rows.Add(@{
                        Path      = $cur
                        Name      = $name
                        Status    = $statusLabel
                        Junction  = $jCheck.Label
                        Bytes     = $bytes
                        SizeText  = if ($tgtExists) { Format-Bytes $bytes } else { '—' }
                        FileCount = if ($tgtExists) { [string]$fileCnt } else { '—' }
                        FileNum   = $fileCnt
                        Archive   = $jTarget
                        _rowTone  = $rowTone
                        _checked  = $false
                        _details  = $details
                    })
                    continue
                }

                # Normaler Ordner → direkte Unterordner einreihen
                try {
                    $di = New-Object System.IO.DirectoryInfo($cur)
                    foreach ($sub in $di.EnumerateDirectories()) {
                        $queue.Enqueue($sub.FullName)
                    }
                } catch {}
            }
        }
    } else {
        if ([System.IO.Directory]::Exists($TargetRoot)) {
            foreach ($dir in (Get-ChildItem -LiteralPath $TargetRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
                $metaPath = Get-MetadataPath $dir.FullName
                if (-not [System.IO.File]::Exists($metaPath)) { continue }
                try {
                    $meta = Read-Metadata $dir.FullName
                    $sz = Get-DirectorySizeFast -Root $dir.FullName
                    $status = [string]$meta['Status']
                    $srcPath = [string]$meta['SourcePath']
                    $name = [System.IO.Path]::GetFileName($srcPath)
                    $createdUtc = if ($meta.ContainsKey('CreatedUtc')) { [string]$meta['CreatedUtc'] } else { '' }
                    if ($status -eq 'Active') {
                        $activeCount++
                        $totalArchivedBytes += $sz.Bytes
                    }
                    $jCheck = Test-JunctionMatchesArchive -SourcePath $srcPath -ArchivePath $dir.FullName
                    $details = Build-ArchiveDetails -DisplayName $name -SourcePath $srcPath -ArchivePath $dir.FullName -Status $status -CreatedUtc $createdUtc -TargetExists $true -HasMetadata $true
                    $rowTone = if ($status -eq 'Active' -and $jCheck.IsOk) { 'junction' } elseif ($status -eq 'Error' -or -not $jCheck.IsOk) { 'warn' } else { '' }
                    $rows.Add(@{
                        Path      = $srcPath
                        Name      = $name
                        Status    = if ($status -eq 'Active') { '🔗 Active' } else { $status }
                        Junction  = $jCheck.Label
                        Bytes     = [long]$sz.Bytes
                        SizeText  = Format-Bytes $sz.Bytes
                        FileCount = [string]$sz.Files
                        FileNum   = [int]$sz.Files
                        Archive   = $dir.FullName
                        _rowTone  = $rowTone
                        _checked  = $false
                        _details  = $details
                    })
                } catch {}
            }
        }
    }

    $stats.Add(@{
        label = if ($RecursiveCurrent) { 'Junctions im Unterbaum' } else { 'Im Datengrab ausgelagert' }
        value = Format-Bytes $totalArchivedBytes
        sub   = if ($RecursiveCurrent) { "$($rows.Count) gefunden ($activeCount aktiv, $scannedDirs Ordner geprüft)" } else { "$activeCount aktive(r) Ordner" }
        tone  = 'normal'
    })

    # 4. Status des aktuellen Arbeitsverzeichnisses
    $curStatus = 'Außerhalb Quellstamm'
    $curTone = 'normal'
    if ([System.IO.Directory]::Exists($WorkingDir)) {
        $it = Get-Item -LiteralPath $WorkingDir -Force
        if (($it.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            $curStatus = 'Ausgelagert (Junction)'
            $curTone = 'ok'
        } elseif (Test-IsDescendantPath $WorkingDir $SourceRoot) {
            $curStatus = 'Lokal (kann ausgelagert werden)'
            $curTone = 'normal'
        }
    }
    $stats.Add(@{
        label = 'Aktueller Ordner'
        value = [System.IO.Path]::GetFileName((Normalize-Path $WorkingDir))
        sub   = $curStatus
        tone  = $curTone
    })

    $cols = @(
        @{ field = 'Name';      header = 'Projektordner'; width = 180 }
        @{ field = 'Status';    header = 'Status';        width = 95 }
        @{ field = 'Junction';  header = 'Junction';      width = 85 }
        @{ field = 'SizeText';  header = 'Größe';         width = 90;  sortField = 'Bytes' }
        @{ field = 'FileCount'; header = 'Dateien';       width = 70;  sortField = 'FileNum' }
        @{ field = 'Path';      header = 'Originalpfad';  width = 0 }
    )
    if ($RecursiveCurrent) {
        $cols += @{ field = 'Archive'; header = 'Archivziel'; width = 220 }
    }

    Send-Event @{ type = 'stats'; items = $stats.ToArray() }
    Send-Event @{
        type       = 'table'
        selectable = $true
        filterable = $true
        keyField   = 'Path'
        columns    = $cols
        rows       = $rows.ToArray()
    }
    if ($RecursiveCurrent) {
        Send-Progress 100 "Rekursiv geladen: $($rows.Count) Junction(s) in $scannedDirs Ordnern ($(Format-Bytes $totalArchivedBytes))."
    } else {
        Send-Progress 100 "Übersicht geladen ($activeCount aktive Archive, $(Format-Bytes $totalArchivedBytes) ausgelagert)."
    }
}

# --- Smarte Große-Dateien-Suche (mit Dateityp-Filter, Inhalts-Aufschlüsselung & Unterordner-Check) ---
function Test-MatchesFileTypeFilter {
    param([string]$Extension, [string]$Filter)
    $ext = if ($Extension) { $Extension.ToLowerInvariant() } else { '' }
    switch ($Filter) {
        'video'   { return ($ext -in @('.mp4', '.mov', '.mkv', '.avi', '.wmv', '.m4v', '.webm')) }
        'graphic' { return ($ext -in @('.xcf', '.psd', '.tif', '.tiff', '.png', '.bmp', '.svg', '.ai', '.eps', '.kra')) }
        'pdf'     { return ($ext -eq '.pdf') }
        default   { return $true }
    }
}

function Invoke-ScanLargeFiles {
    param([string]$WorkingDir, [double]$ThresholdMB, [string]$FileTypeFilter = 'all')
    if ($ThresholdMB -le 0) { $ThresholdMB = 100 }
    [long]$minBytes = [long]($ThresholdMB * 1MB)
    $root = Normalize-Path $WorkingDir

    Send-Progress -1 "Suche Dateien >= $ThresholdMB MB (Filter: $FileTypeFilter) in $root…"
    Send-Log "Starte Suche >= $ThresholdMB MB (Typ: $FileTypeFilter) in '$root' (bestehende Junctions werden übersprungen)." 'info'

    $folderMap = @{}
    $queue = New-Object 'System.Collections.Generic.Queue[string]'
    $queue.Enqueue($root)
    [int]$scannedFiles = 0
    [int]$matchedFiles = 0

    while ($queue.Count -gt 0) {
        $curr = $queue.Dequeue()
        try {
            $items = [System.IO.DirectoryInfo]::new($curr).GetFileSystemInfos()
            [int]$directSubDirs = 0
            [int]$directFiles = 0
            foreach ($item in $items) {
                if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                if (($item.Attributes -band [System.IO.FileAttributes]::Directory) -ne 0) {
                    $directSubDirs++
                    $queue.Enqueue($item.FullName)
                } else {
                    $directFiles++
                    $scannedFiles++
                    $fi = [System.IO.FileInfo]$item
                    if ($fi.Length -ge $minBytes -and (Test-MatchesFileTypeFilter -Extension $fi.Extension -Filter $FileTypeFilter)) {
                        $matchedFiles++
                        $dirPath = $fi.DirectoryName
                        if (-not $folderMap.ContainsKey($dirPath)) {
                            $folderMap[$dirPath] = [pscustomobject]@{
                                Path          = $dirPath
                                LargeCount    = 0
                                LargeBytes    = [long]0
                                DirectFiles   = 0
                                DirectSubDirs = 0
                                ExtStats      = @{}
                            }
                        }
                        $entry = $folderMap[$dirPath]
                        $entry.LargeCount++
                        $entry.LargeBytes += $fi.Length
                        $extKey = if ([string]::IsNullOrWhiteSpace($fi.Extension)) { '(ohne)' } else { $fi.Extension.ToLowerInvariant() }
                        if (-not $entry.ExtStats.ContainsKey($extKey)) {
                            $entry.ExtStats[$extKey] = [pscustomobject]@{ Count = 0; Bytes = [long]0 }
                        }
                        $entry.ExtStats[$extKey].Count++
                        $entry.ExtStats[$extKey].Bytes += $fi.Length
                    }
                }
            }
            if ($folderMap.ContainsKey($curr)) {
                $folderMap[$curr].DirectFiles = $directFiles
                $folderMap[$curr].DirectSubDirs = $directSubDirs
            }
        } catch {}
    }

    $rows = New-Object 'System.Collections.Generic.List[object]'
    $sorted = $folderMap.Values | Sort-Object LargeBytes -Descending
    foreach ($e in $sorted) {
        $fullSize = Get-DirectorySizeFast -Root $e.Path
        $canArchive = (Test-IsSafePath $e.Path) -and ((-not $script:RestrictToProject) -or (Test-IsDescendantPath $e.Path $SourceRoot))

        # Inhalts-Aufschlüsselung: z. B. "2× .mp4 (2,4 GB), 1× .xcf (180 MB)"
        $topExts = $e.ExtStats.GetEnumerator() | Sort-Object { $_.Value.Bytes } -Descending | Select-Object -First 3
        $summaryParts = foreach ($kv in $topExts) { "$($kv.Value.Count)× $($kv.Key) ($(Format-Bytes $kv.Value.Bytes))" }
        $contentSummary = $summaryParts -join ', '

        $subDirText = if ($e.DirectSubDirs -eq 0) { '0 (Endordner)' } else { "$($e.DirectSubDirs) Unterordner ⚠" }
        # Standardmäßig nur sichere Endordner (0 Unterordner) voranhaken!
        $autoCheck = ($canArchive -and $e.DirectSubDirs -eq 0)

        $rows.Add(@{
            Path           = $e.Path
            FolderName     = [System.IO.Path]::GetFileName($e.Path)
            ContentSummary = $contentSummary
            CountRatio     = "$($e.LargeCount) / $($fullSize.Files)"
            LargeCountNum  = [int]$e.LargeCount
            LargeSizeText  = Format-Bytes $e.LargeBytes
            LargeBytes     = [long]$e.LargeBytes
            TotalSize      = Format-Bytes $fullSize.Bytes
            TotalBytes     = [long]$fullSize.Bytes
            SubDirsText    = $subDirText
            SubDirsNum     = [int]$e.DirectSubDirs
            Eligible       = if ($canArchive) { 'Ja' } else { 'Geschützt' }
            _rowTone       = if ($e.DirectSubDirs -gt 0) { 'warn' } elseif ($canArchive) { 'ok' } else { '' }
            _checked       = $autoCheck
        })
    }

    Send-Event @{
        type       = 'table'
        selectable = $true
        keyField   = 'Path'
        columns    = @(
            @{ field = 'FolderName';     header = 'Ordner';              width = 165 }
            @{ field = 'ContentSummary'; header = 'Inhalt / Typen';      width = 230 }
            @{ field = 'LargeSizeText';  header = 'Treffer-Größe';       width = 100; sortField = 'LargeBytes' }
            @{ field = 'TotalSize';      header = 'Ordner gesamt';       width = 100; sortField = 'TotalBytes' }
            @{ field = 'CountRatio';     header = 'Groß / Ges.';         width = 85;  sortField = 'LargeCountNum' }
            @{ field = 'SubDirsText';    header = 'Unterordner';         width = 115; sortField = 'SubDirsNum' }
            @{ field = 'Path';           header = 'Pfad';                width = 0 }
        )
        rows       = $rows.ToArray()
    }
    Send-Log "Suche fertig: $matchedFiles große Datei(en) in $($rows.Count) Ordner(n) gefunden ($scannedFiles Dateien geprüft)." 'ok'
    Send-Progress 100 "$matchedFiles große Datei(en) in $($rows.Count) Ordner(n) gefunden."
}

# --- Hauptablauf ---
try {
    $ctx = [System.IO.File]::ReadAllText($ContextFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $action = [string]$ctx.action
    $workingDir = [string]$ctx.workingDir
    if ($ctx.params -and $ctx.params.PSObject.Properties['restrictToProject']) {
        $script:RestrictToProject = [bool]$ctx.params.restrictToProject
    } else {
        $script:RestrictToProject = $true
    }

    switch ($action) {
        'ListSubfolders' {
            Show-Subfolders -WorkingDir $workingDir
        }
        'Overview' {
            $rec = $false
            if ($ctx.params -and $ctx.params.PSObject.Properties['overviewRecursive']) {
                $rec = [bool]$ctx.params.overviewRecursive
            }
            Show-Overview -WorkingDir $workingDir -RecursiveCurrent:$rec
        }
        'RepairJunctionInis' {
            $res = Repair-JunctionMetadataInRoot -RootDir $SourceRoot
            $rec = $false
            if ($ctx.params -and $ctx.params.PSObject.Properties['overviewRecursive']) {
                $rec = [bool]$ctx.params.overviewRecursive
            }
            Show-Overview -WorkingDir $workingDir -RecursiveCurrent:$rec
            $msg = "INI-Abgleich im Projektstamm abgeschlossen.`n`nGeprüfte Ordner: $($res.ScannedDirs)`nGefundene Junctions: $($res.FoundJunctions)`nAktualisierte .junction.ini: $($res.UpdatedInis)`nBereits aktuell: $($res.AlreadyOk)"
            if ($res.SkippedForeign -gt 0) { $msg += "`nÜbersprungen (Fremdziel/ohne INI): $($res.SkippedForeign)" }
            Send-Event @{ type = 'message'; level = 'info'; title = 'Datengrab – INI-Abgleich'; text = $msg }
        }
        'CleanupErrorArchive' {
            $items = @($ctx.selectedItems)
            if ($items.Count -eq 0) { throw 'Kein Archiv-Eintrag zum Bereinigen ausgewählt.' }
            $cleaned = 0
            foreach ($it in $items) {
                $arch = ''
                if ($it.PSObject.Properties['row'] -and $it.row -and $it.row.PSObject.Properties['Archive']) {
                    $arch = [string]$it.row.Archive
                }
                Cleanup-EmptyErrorArchive -ArchivePath $arch
                $cleaned++
            }
            $rec = $false
            if ($ctx.params -and $ctx.params.PSObject.Properties['overviewRecursive']) {
                $rec = [bool]$ctx.params.overviewRecursive
            }
            Show-Overview -WorkingDir $workingDir -RecursiveCurrent:$rec
            Send-Event @{ type = 'message'; level = 'info'; title = 'Datengrab – Bereinigung'; text = "Bereinigung abgeschlossen ($cleaned leerer Fehler-Rest entfernt)." }
        }
        'ScanLargeFiles' {
            $mb = 100
            if ($ctx.params -and $ctx.params.PSObject.Properties['thresholdMB']) {
                $mb = [double]$ctx.params.thresholdMB
            }
            $typeFilter = if ($ctx.params -and $ctx.params.PSObject.Properties['fileTypeFilter'] -and $ctx.params.fileTypeFilter) { [string]$ctx.params.fileTypeFilter } else { 'all' }
            Invoke-ScanLargeFiles -WorkingDir $workingDir -ThresholdMB $mb -FileTypeFilter $typeFilter
        }
        'ArchiveCurrent' {
            Initialize-NativeJunctionSupport
            Move-DirectoryToArchive -Path $workingDir
            Send-Event @{ type = 'refresh' }
            Send-Event @{ type = 'message'; level = 'info'; title = 'Datengrab'; text = "Ordner erfolgreich ausgelagert:`n$workingDir" }
        }
        'RestoreCurrent' {
            Initialize-NativeJunctionSupport
            Restore-DirectoryFromArchive -Path $workingDir
            Send-Event @{ type = 'refresh' }
            Send-Event @{ type = 'message'; level = 'info'; title = 'Datengrab'; text = "Ordner erfolgreich auf die schnelle Platte zurückgeholt:`n$workingDir" }
        }
        'BatchArchive' {
            Initialize-NativeJunctionSupport
            $paths = @($ctx.selectedItems | ForEach-Object { [string]$_.key } | Where-Object { $_ } | Select-Object -Unique)
            # Verschachtelte Unterordner herausfiltern, falls deren Elternordner ebenfalls gewählt wurde
            $sorted = $paths | Sort-Object { (Normalize-Path $_).Length }
            $filtered = New-Object 'System.Collections.Generic.List[string]'
            foreach ($p in $sorted) {
                $covered = $false
                foreach ($kept in $filtered) {
                    if (Test-IsDescendantPath $p $kept) { $covered = $true; break }
                }
                if (-not $covered) { $filtered.Add($p) }
            }

            $ok = 0; $err = 0; $idx = 0; $totalFolders = $filtered.Count
            foreach ($p in $filtered) {
                $idx++
                $prefix = "[Ordner $idx/$totalFolders] "
                try {
                    Move-DirectoryToArchive -Path $p -BatchPrefix $prefix
                    $ok++
                } catch {
                    $err++
                    Send-Log "$prefix Fehler bei '$p': $($_.Exception.Message)" 'error'
                }
            }
            Send-Event @{ type = 'refresh' }
            Send-Event @{ type = 'message'; level = $(if ($err -gt 0) { 'warn' } else { 'info' }); title = 'Datengrab – Batch'; text = "Batch abgeschlossen.`nErfolgreich ausgelagert: $ok`nFehler: $err" }
        }
        'BatchRestore' {
            Initialize-NativeJunctionSupport
            $paths = @($ctx.selectedItems | ForEach-Object { [string]$_.key } | Where-Object { $_ } | Select-Object -Unique)
            $ok = 0; $err = 0; $idx = 0; $totalFolders = $paths.Count
            foreach ($p in $paths) {
                $idx++
                $prefix = "[Ordner $idx/$totalFolders] "
                try {
                    Restore-DirectoryFromArchive -Path $p -BatchPrefix $prefix
                    $ok++
                } catch {
                    $err++
                    Send-Log "$prefix Fehler bei '$p': $($_.Exception.Message)" 'error'
                }
            }
            Send-Event @{ type = 'refresh' }
            Send-Event @{ type = 'message'; level = $(if ($err -gt 0) { 'warn' } else { 'info' }); title = 'Datengrab – Batch'; text = "Wiederherstellung abgeschlossen.`nErfolgreich zurückgeholt: $ok`nFehler: $err" }
        }
        default {
            throw "Unbekannte Aktion: $action"
        }
    }
} catch {
    Send-Log $_.Exception.Message 'error'
    Send-Event @{ type = 'message'; level = 'error'; title = 'Datengrab – Fehler'; text = $_.Exception.Message }
    exit 1
}
