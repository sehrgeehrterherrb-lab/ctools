#requires -Version 5.1
<#
ctools - Modulare WPF-Oberfläche mit Ribbon-Reitern, Plugin-API und Git-Updater.
Start:
  powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File ctools.ps1 [Ordnerpfad]
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$TargetPath = ''
)

$ErrorActionPreference = 'Stop'

# Sicherstellen, dass WPF im STA-Modus läuft (falls direkt ohne -STA gestartet)
if ([System.Threading.Thread]::CurrentThread.ApartmentState -ne [System.Threading.ApartmentState]::STA) {
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argsList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"")
    if (-not [string]::IsNullOrWhiteSpace($TargetPath)) {
        $argsList += "`"$TargetPath`""
    }
    Start-Process -FilePath $psExe -ArgumentList ($argsList -join ' ')
    exit 0
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Data

# Thread-sicherer Hintergrund-Prozess-Runner in C# (vermeidet PS5.1-Runspace-Probleme bei Async-Events)
if (-not ('Ctools.ProcessRunner' -as [type])) {
    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;

namespace Ctools {
    public sealed class ProcessRunner : IDisposable {
        private Process _proc;
        private readonly ConcurrentQueue<string> _stdout = new ConcurrentQueue<string>();
        private readonly ConcurrentQueue<string> _stderr = new ConcurrentQueue<string>();
        private volatile bool _exited = false;
        private int _exitCode = 0;

        public bool IsRunning { get { return _proc != null && !_exited; } }
        public int ExitCode { get { return _exitCode; } }

        public void Start(string fileName, string arguments, string workingDirectory) {
            var psi = new ProcessStartInfo {
                FileName = fileName,
                Arguments = arguments,
                WorkingDirectory = string.IsNullOrEmpty(workingDirectory) ? Environment.CurrentDirectory : workingDirectory,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8,
                StandardErrorEncoding = Encoding.UTF8
            };
            _proc = new Process { StartInfo = psi, EnableRaisingEvents = true };
            _proc.OutputDataReceived += (s, e) => { if (e.Data != null) _stdout.Enqueue(e.Data); };
            _proc.ErrorDataReceived += (s, e) => { if (e.Data != null) _stderr.Enqueue(e.Data); };
            _proc.Exited += (s, e) => {
                try { _exitCode = _proc.ExitCode; } catch { _exitCode = -1; }
                _exited = true;
            };
            _proc.Start();
            _proc.BeginOutputReadLine();
            _proc.BeginErrorReadLine();
        }

        public bool TryDequeueStdout(out string line) { return _stdout.TryDequeue(out line); }
        public bool TryDequeueStderr(out string line) { return _stderr.TryDequeue(out line); }

        public void Kill() {
            try {
                if (_proc != null && !_proc.HasExited) {
                    _proc.Kill();
                }
            } catch {}
            _exited = true;
        }

        public void Dispose() {
            try { if (_proc != null) _proc.Dispose(); } catch {}
            _proc = null;
        }
    }
}
'@
}

$script:AppRoot = $PSScriptRoot
$script:ToolsRoot = Join-Path $script:AppRoot 'tools'
$script:PowerShellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

# Aktiven/zuletzt benutzten Windows-Explorer-Ordner ermitteln (z. B. beim Start über Taskleiste/Hotkey)
function Get-ActiveExplorerPath {
    try {
        if (-not ('Ctools.WindowZOrder' -as [type])) {
            Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace Ctools {
    public static class WindowZOrder {
        [DllImport("user32.dll")] private static extern IntPtr GetTopWindow(IntPtr hWnd);
        [DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr hWnd, uint uCmd);
        private const uint GW_HWNDNEXT = 2;

        public static Dictionary<long, int> GetRanks() {
            var map = new Dictionary<long, int>();
            IntPtr h = GetTopWindow(IntPtr.Zero);
            int rank = 0;
            while (h != IntPtr.Zero && rank < 4096) {
                long key = h.ToInt64();
                if (!map.ContainsKey(key)) map[key] = rank;
                h = GetWindow(h, GW_HWNDNEXT);
                rank++;
            }
            return map;
        }
    }
}
'@
        }

        $shell = New-Object -ComObject Shell.Application
        $ranks = [Ctools.WindowZOrder]::GetRanks()
        $bestPath = $null
        $bestRank = [int]::MaxValue

        foreach ($w in @($shell.Windows())) {
            try {
                if ($null -eq $w -or $null -eq $w.Document -or $null -eq $w.Document.Folder) { continue }
                $p = [string]$w.Document.Folder.Self.Path
                if ([string]::IsNullOrWhiteSpace($p) -or -not [System.IO.Directory]::Exists($p)) { continue }
                $hwnd = [long]$w.HWND
                $rank = if ($ranks.ContainsKey($hwnd)) { $ranks[$hwnd] } else { [int]::MaxValue - 1 }
                if ($rank -lt $bestRank) {
                    $bestRank = $rank
                    $bestPath = $p
                }
            } catch {}
        }
        return $bestPath
    } catch {
        return $null
    }
}

# Arbeitsverzeichnis bestimmen (Parameter -> aktiver Explorer-Ordner -> Desktop)
function Resolve-InitialWorkingDir {
    param([string]$InputPath)
    if (-not [string]::IsNullOrWhiteSpace($InputPath)) {
        try {
            $full = [System.IO.Path]::GetFullPath($InputPath.Trim('"'))
            if ([System.IO.Directory]::Exists($full)) { return $full }
            if ([System.IO.File]::Exists($full)) { return [System.IO.Path]::GetDirectoryName($full) }
        } catch {}
    }
    $explorerDir = Get-ActiveExplorerPath
    if (-not [string]::IsNullOrWhiteSpace($explorerDir) -and [System.IO.Directory]::Exists($explorerDir)) {
        return $explorerDir
    }
    $desktop = [Environment]::GetFolderPath('Desktop')
    if ([System.IO.Directory]::Exists($desktop)) { return $desktop }
    return $script:AppRoot
}

function Invoke-GitSync {
    param([string]$Arguments)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'git'
    # safe.directory=* verhindert "dubious ownership" bei Nutzung unter einem zweiten Windows-Benutzerkonto
    $psi.Arguments = '-c safe.directory=* ' + $Arguments
    $psi.WorkingDirectory = $script:AppRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return [pscustomobject]@{
        ExitCode = $p.ExitCode
        Stdout   = $stdout.Trim()
        Stderr   = $stderr.Trim()
    }
}

function Get-AppVersionInfo {
    $verFile = Join-Path $script:AppRoot 'VERSION'
    $ver = '0.0.0'
    if ([System.IO.File]::Exists($verFile)) {
        $raw = ([System.IO.File]::ReadAllText($verFile, [System.Text.Encoding]::UTF8)).Trim()
        if (-not [string]::IsNullOrWhiteSpace($raw)) { $ver = $raw }
    }
    $commit = ''
    $isGit = [System.IO.Directory]::Exists((Join-Path $script:AppRoot '.git'))
    if ($isGit -and (Get-Command 'git' -ErrorAction SilentlyContinue)) {
        try {
            $res = Invoke-GitSync 'rev-parse --short HEAD'
            if ($res.ExitCode -eq 0 -and $res.Stdout) { $commit = $res.Stdout }
        } catch {}
    }
    return [pscustomobject]@{
        Version = $ver
        Commit  = $commit
        IsGit   = $isGit
        Display = if ($commit) { "v$ver ($commit)" } else { "v$ver" }
    }
}

function Install-SendToShortcut {
    $icoPath = Join-Path $script:AppRoot 'ctools.ico'
    $iconLoc = if ([System.IO.File]::Exists($icoPath)) { "$icoPath,0" } else { "$env:SystemRoot\System32\shell32.dll,21" }
    $wscriptExe = Join-Path $env:SystemRoot 'System32\wscript.exe'
    $vbsPath = Join-Path $script:AppRoot 'ctools.vbs'
    if ([System.IO.File]::Exists($vbsPath)) {
        $targetExe = $wscriptExe
        $argsStr = '"' + $vbsPath + '"'
    } else {
        $targetExe = $script:PowerShellExe
        $argsStr = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + (Join-Path $script:AppRoot 'ctools.ps1') + '"'
    }

    $shell = New-Object -ComObject WScript.Shell

    # 1. SendTo-Eintrag
    $sendTo = [Environment]::GetFolderPath('SendTo')
    $shortcutPath = Join-Path $sendTo 'Hier ctools öffnen.lnk'
    $sc = $shell.CreateShortcut($shortcutPath)
    $sc.TargetPath = $targetExe
    $sc.Arguments = $argsStr
    $sc.WorkingDirectory = $script:AppRoot
    $sc.Description = 'ctools für den ausgewählten Ordner öffnen'
    $sc.IconLocation = $iconLoc
    $sc.Save()

    # 2. Startmenü-Verknüpfung (für einfaches Anheften an die Windows-11-Taskleiste)
    $startMenu = [Environment]::GetFolderPath('Programs')
    $startShortcutPath = Join-Path $startMenu 'ctools.lnk'
    $sc2 = $shell.CreateShortcut($startShortcutPath)
    $sc2.TargetPath = $targetExe
    $sc2.Arguments = $argsStr
    $sc2.WorkingDirectory = $script:AppRoot
    $sc2.Description = 'ctools (öffnet automatisch den aktiven Explorer-Ordner)'
    $sc2.IconLocation = $iconLoc
    $sc2.Save()

    return "$shortcutPath`n$startShortcutPath"
}

function Load-ToolManifests {
    $list = New-Object 'System.Collections.Generic.List[object]'
    if (-not [System.IO.Directory]::Exists($script:ToolsRoot)) { return @() }
    $dirs = Get-ChildItem -LiteralPath $script:ToolsRoot -Directory | Sort-Object Name
    foreach ($dir in $dirs) {
        $manifestPath = Join-Path $dir.FullName 'tool.json'
        if (-not [System.IO.File]::Exists($manifestPath)) { continue }
        try {
            $json = [System.IO.File]::ReadAllText($manifestPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            $scriptName = if ($json.PSObject.Properties['script'] -and $json.script) { [string]$json.script } else { 'run.ps1' }
            $list.Add([pscustomobject]@{
                Id               = [string]$json.id
                Title            = [string]$json.title
                Description      = if ($json.PSObject.Properties['description']) { [string]$json.description } else { '' }
                ToolDir          = $dir.FullName
                ScriptPath       = Join-Path $dir.FullName $scriptName
                OnActivateAction = if ($json.PSObject.Properties['onActivateAction']) { [string]$json.onActivateAction } else { '' }
                Ribbon           = @($json.ribbon)
                Settings         = if ($json.PSObject.Properties['settings'] -and $json.settings) { @($json.settings) } else { @() }
            })
        } catch {
            # Fehlerhaftes Modul überspringen, später im Log anzeigen
        }
    }
    return $list.ToArray()
}

$script:StartupJobFile = ''
if (-not [string]::IsNullOrWhiteSpace($TargetPath) -and (Test-Path -LiteralPath $TargetPath -PathType Leaf) -and
    $TargetPath.EndsWith('.json', [System.StringComparison]::OrdinalIgnoreCase)) {
    $script:StartupJobFile = $TargetPath
}
$script:SuppressTabActivate = $true # Erst nach ContentRendered freigeben (verhindert automatischen Tab-0-Scan vor StartupJobFile!)
$script:VersionInfo = Get-AppVersionInfo
$script:WorkingDir = Resolve-InitialWorkingDir -InputPath $TargetPath
$script:Tools = @(Load-ToolManifests)
$script:ActiveTool = $null
$script:ToolControls = @{}   # toolId -> @{ paramId = UIElement }
$script:ToolButtons = @{}    # toolId -> List of @{ Button; Def }
$script:AutoSyncFolderBoxes = New-Object 'System.Collections.Generic.List[object]'
$script:CurrentTable = $null
$script:CurrentTableKeyField = ''
$script:CurrentTableSelectable = $false
$script:CurrentRowsRaw = @()
$script:Runner = $null
$script:RunnerContextFile = $null
$script:RunnerNeedsRefresh = $false
$script:UpdateRunner = $null

# --- XAML Definition ---
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="ctools" Height="760" Width="1240" MinHeight="560" MinWidth="920" AllowDrop="True"
        WindowStartupLocation="CenterScreen" Background="#F4F6F9" FontFamily="Segoe UI">
    <Window.Resources>
        <Style x:Key="RibbonBtnBase" TargetType="Button">
            <Setter Property="Padding" Value="12,6"/>
            <Setter Property="Margin" Value="3,2"/>
            <Setter Property="MinHeight" Value="30"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Background" Value="#FFFFFF"/>
            <Setter Property="BorderBrush" Value="#CBD5E1"/>
            <Setter Property="Foreground" Value="#1E293B"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="bd" Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="5" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="bd" Property="Opacity" Value="0.9"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="bd" Property="Opacity" Value="0.45"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="HeaderBtn" TargetType="Button" BasedOn="{StaticResource RibbonBtnBase}">
            <Setter Property="Padding" Value="10,4"/>
            <Setter Property="MinHeight" Value="26"/>
            <Setter Property="FontSize" Value="12"/>
        </Style>
    </Window.Resources>

    <Grid>
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition x:Name="LogRow" Height="130"/>
        </Grid.RowDefinitions>

        <!-- Zeile 0: Kopfzeile mit Arbeitsverzeichnis, Version, SendTo, Update -->
        <Border Grid.Row="0" Background="#1E293B" Padding="12,8">
            <DockPanel LastChildFill="True">
                <StackPanel DockPanel.Dock="Left" Orientation="Horizontal" VerticalAlignment="Center" Margin="0,0,14,0">
                    <Border x:Name="LogoBorder" Width="28" Height="28" CornerRadius="5" Margin="0,0,8,0" ClipToBounds="True" Visibility="Collapsed" VerticalAlignment="Center">
                        <Image x:Name="ImgLogo" Stretch="UniformToFill" RenderOptions.BitmapScalingMode="HighQuality"/>
                    </Border>
                    <TextBlock Text="ctools" Foreground="#FFFFFF" FontWeight="Bold" FontSize="16" VerticalAlignment="Center"/>
                    <Border Background="#334155" CornerRadius="4" Padding="6,2" Margin="8,0,0,0" VerticalAlignment="Center">
                        <TextBlock x:Name="TxtVersion" Text="v0.1.0" Foreground="#CBD5E1" FontSize="11"/>
                    </Border>
                </StackPanel>

                <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center" Margin="10,0,0,0">
                    <Button x:Name="BtnLoadJob" Content="Auftrag…" Style="{StaticResource HeaderBtn}"
                            Background="#0F766E" Foreground="#FFFFFF" BorderBrush="#115E59" ToolTip="Auftragsdatei (.ctools.json) laden – oder Datei/Ordner/PDF einfach ins Fenster ziehen"/>
                    <Button x:Name="BtnToggleTree" Content="Baum" Style="{StaticResource HeaderBtn}"
                            Background="#334155" Foreground="#F8FAFC" BorderBrush="#475569" ToolTip="Ordnerbaum links ein- oder ausblenden"/>
                    <Button x:Name="BtnToggleLog" Content="Konsole" Style="{StaticResource HeaderBtn}"
                            Background="#334155" Foreground="#F8FAFC" BorderBrush="#475569" ToolTip="Konsolen-Log unten ein- oder ausblenden"/>
                    <Button x:Name="BtnSendTo" Content="SendTo einrichten" Style="{StaticResource HeaderBtn}"
                            Background="#334155" Foreground="#F8FAFC" BorderBrush="#475569" ToolTip="Verknüpfung im Windows Senden-an-Menü anlegen"/>
                    <Button x:Name="BtnUpdate" Content="Update prüfen" Style="{StaticResource HeaderBtn}"
                            Background="#334155" Foreground="#F8FAFC" BorderBrush="#475569" ToolTip="Prüft Git auf neue Versionen"/>
                    <Button x:Name="BtnSettings" Width="32" Padding="0" Style="{StaticResource HeaderBtn}"
                            Background="#334155" Foreground="#F8FAFC" BorderBrush="#475569" ToolTip="Einstellungen (Allgemein &amp; Module)">
                        <TextBlock Text="&#xE713;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="15" VerticalAlignment="Center" HorizontalAlignment="Center"/>
                    </Button>
                </StackPanel>

                <Grid VerticalAlignment="Center">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="Auto"/>
                    </Grid.ColumnDefinitions>
                    <TextBlock Grid.Column="0" Text="Ordner:" Foreground="#94A3B8" VerticalAlignment="Center" Margin="0,0,6,0" FontSize="12"/>
                    <Border x:Name="FolderStateBorder" Grid.Column="1" CornerRadius="4" Padding="7,2" Margin="0,0,6,0" VerticalAlignment="Center" Background="#065F46">
                        <TextBlock x:Name="TxtFolderState" Text="LOKAL" Foreground="#ECFDF5" FontWeight="SemiBold" FontSize="11"/>
                    </Border>
                    <ComboBox x:Name="TxtWorkingDir" Grid.Column="2" IsEditable="True" VerticalContentAlignment="Center" Height="27"
                              FontSize="12.5" ToolTip="Pfad eintippen + Enter, oder Pfeil ▾ für zuletzt besuchte Ordner"/>
                    <Button x:Name="BtnBack" Grid.Column="3" Content="←" Width="30" IsEnabled="False" Style="{StaticResource HeaderBtn}"
                            Background="#334155" Foreground="#F8FAFC" BorderBrush="#475569" ToolTip="Zurück zur vorherigen Ansicht / Suchliste"/>
                    <Button x:Name="BtnUp" Grid.Column="4" Content="↑" Width="30" Style="{StaticResource HeaderBtn}"
                            Background="#334155" Foreground="#F8FAFC" BorderBrush="#475569" ToolTip="Eine Ordnerebene höher (cd ..)"/>
                    <Button x:Name="BtnBrowse" Grid.Column="5" Content="Durchsuchen…" Style="{StaticResource HeaderBtn}"
                            Background="#334155" Foreground="#F8FAFC" BorderBrush="#475569"/>
                    <Button x:Name="BtnOpenExplorer" Grid.Column="6" Content="Explorer" Style="{StaticResource HeaderBtn}"
                            Background="#334155" Foreground="#F8FAFC" BorderBrush="#475569"/>
                </Grid>
            </DockPanel>
        </Border>

        <!-- Zeile 1: Ribbon TabControl -->
        <Border Grid.Row="1" Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="0,0,0,1">
            <TabControl x:Name="RibbonTabs" BorderThickness="0" Background="#FFFFFF" Margin="6,4,6,0"/>
        </Border>

        <!-- Zeile 2: Tabellen-Auswahlleiste -->
        <DockPanel x:Name="SelectionBar" Grid.Row="2" Margin="12,8,12,2" Visibility="Collapsed">
            <StackPanel DockPanel.Dock="Left" Orientation="Horizontal" VerticalAlignment="Center">
                <Button x:Name="BtnSelectAll" Content="Alle auswählen" Style="{StaticResource HeaderBtn}" Margin="0,0,6,0"/>
                <Button x:Name="BtnSelectNone" Content="Auswahl aufheben" Style="{StaticResource HeaderBtn}" Margin="0,0,6,0"/>
                <Button x:Name="BtnClearFilters" Content="Filter löschen" Style="{StaticResource HeaderBtn}" Margin="0,0,10,0"
                        Background="#EFF6FF" Foreground="#1D4ED8" BorderBrush="#93C5FD" Visibility="Collapsed"
                        ToolTip="Alle aktiven Spaltenfilter zurücksetzen"/>
                <TextBlock x:Name="TxtSelectionCount" Text="0 ausgewählt" VerticalAlignment="Center" Foreground="#475569" FontSize="12"/>
            </StackPanel>
            <TextBlock x:Name="TxtToolHint" DockPanel.Dock="Right" VerticalAlignment="Center" Foreground="#64748B" FontSize="12"/>
        </DockPanel>

        <!-- Zeile 3: Ordnerbaum (links) + Zentrale Tabelle (Mitte) + Infobereich mit Kacheln (rechts, scrollbar & ziehbar) -->
        <Grid Grid.Row="3" Margin="12,4,12,6">
            <Grid.ColumnDefinitions>
                <ColumnDefinition x:Name="TreeCol" Width="245" MinWidth="150"/>
                <ColumnDefinition x:Name="SplitterCol" Width="6"/>
                <ColumnDefinition Width="*" MinWidth="260"/>
                <ColumnDefinition x:Name="StatsSplitterCol" Width="0"/>
                <ColumnDefinition x:Name="StatsCol" Width="0" MinWidth="0"/>
            </Grid.ColumnDefinitions>

            <!-- Linke Spalte: Ordnerbaum -->
            <Border x:Name="TreeSidebar" Grid.Column="0" Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="5" Padding="6">
                <DockPanel>
                    <DockPanel DockPanel.Dock="Top" Margin="2,0,0,6">
                        <TextBlock DockPanel.Dock="Left" Text="Ordnerbaum" FontSize="12" FontWeight="SemiBold" Foreground="#475569" VerticalAlignment="Center"/>
                        <Button x:Name="BtnRefreshTree" DockPanel.Dock="Right" Content="↻" Width="24" Height="22" Padding="0" Margin="0"
                                Style="{StaticResource HeaderBtn}" MinHeight="22" FontSize="12" ToolTip="Ordnerbaum aktualisieren"/>
                    </DockPanel>
                    <TreeView x:Name="FolderTree" BorderThickness="0" Background="Transparent" FontSize="12.5"
                              VirtualizingStackPanel.IsVirtualizing="True"
                              VirtualizingStackPanel.VirtualizationMode="Recycling"
                              ScrollViewer.HorizontalScrollBarVisibility="Auto" ScrollViewer.VerticalScrollBarVisibility="Auto"/>
                </DockPanel>
            </Border>

            <!-- Verschiebbare Trennlinie -->
            <GridSplitter x:Name="TreeSplitter" Grid.Column="1" Width="6" HorizontalAlignment="Stretch" VerticalAlignment="Stretch"
                          Background="Transparent" Cursor="SizeWE"/>

            <!-- Mittlere Spalte: Zentrale Tabelle -->
            <Border Grid.Column="2" Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="5">
                <DataGrid x:Name="MainGrid" AutoGenerateColumns="False" CanUserAddRows="False" CanUserDeleteRows="False"
                          IsReadOnly="False" HeadersVisibility="Column" GridLinesVisibility="Horizontal"
                          HorizontalGridLinesBrush="#E2E8F0" RowBackground="#FFFFFF" AlternatingRowBackground="#F8FAFC"
                          BorderThickness="0" Background="Transparent" SelectionMode="Extended"
                          FontSize="12.5" RowHeight="28" ColumnHeaderHeight="30"/>
            </Border>

            <!-- Verschiebbare Trennlinie vor dem rechten Infobereich -->
            <GridSplitter x:Name="StatsSplitter" Grid.Column="3" Width="6" HorizontalAlignment="Stretch" VerticalAlignment="Stretch"
                          Background="Transparent" Cursor="SizeWE" Visibility="Collapsed"/>

            <!-- Rechte Spalte: Komplett scrollbarer Infobereich (Diagnose, Ordner-Aktion, Vorschau & Kacheln) -->
            <Border x:Name="StatsSidebar" Grid.Column="4" Visibility="Collapsed"
                    Background="#F8FAFC" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="5" Padding="6">
                <ScrollViewer x:Name="StatsScrollViewer" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Padding="0,0,2,0">
                    <StackPanel Orientation="Vertical">
                        <Border x:Name="DetailCard" Visibility="Collapsed" Margin="0,0,0,10"
                                Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="6" Padding="10,8">
                            <StackPanel>
                                <TextBlock x:Name="TxtDetailTitle" Text="" FontSize="12.5" FontWeight="SemiBold" Foreground="#0F172A"
                                           TextTrimming="CharacterEllipsis" Margin="0,0,0,6"/>
                                <StackPanel x:Name="DetailItemsPanel" Orientation="Vertical"/>
                                <UniformGrid x:Name="DetailActionsPanel" Columns="2" Margin="0,6,0,0"/>
                            </StackPanel>
                        </Border>
                        <Border x:Name="SelectedFolderCard" Visibility="Collapsed" Margin="0,0,0,10"
                                Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="6" Padding="10,8">
                            <StackPanel>
                                <TextBlock Text="Ausgewählter Ordner" FontSize="11" Foreground="#64748B"/>
                                <TextBlock x:Name="TxtSelectedFolderName" Text="" FontSize="13" FontWeight="SemiBold" Foreground="#0F172A"
                                           TextTrimming="CharacterEllipsis" Margin="0,2,0,6"/>
                                <Button x:Name="BtnOpenSelectedFolder" Content="Im Explorer öffnen" Style="{StaticResource RibbonBtnBase}"
                                        Background="#EFF6FF" Foreground="#1D4ED8" BorderBrush="#93C5FD" Margin="0"/>
                            </StackPanel>
                        </Border>
                        <Border x:Name="PreviewCard" Visibility="Collapsed" Margin="0,0,0,10"
                                Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="6" Padding="8">
                            <StackPanel>
                                <DockPanel Margin="0,0,0,5">
                                    <TextBlock DockPanel.Dock="Left" Text="Vorschau" FontSize="11.5" FontWeight="SemiBold" Foreground="#475569" VerticalAlignment="Center"/>
                                    <Button x:Name="BtnOpenPreviewFile" DockPanel.Dock="Right" Content="Öffnen" Padding="6,1" MinHeight="20" Height="20"
                                            FontSize="10.5" Style="{StaticResource HeaderBtn}" Margin="0"/>
                                </DockPanel>
                                <Border x:Name="PreviewImageBox" Background="#CBD5E1" CornerRadius="4" Height="215" Padding="4" HorizontalAlignment="Stretch">
                                    <Grid>
                                        <Image x:Name="ImgPreview" Stretch="Uniform" RenderOptions.BitmapScalingMode="HighQuality"/>
                                        <TextBlock x:Name="TxtPreviewReason" Text="" Visibility="Collapsed" FontSize="11.5" Foreground="#334155"
                                                   TextWrapping="Wrap" TextAlignment="Center" VerticalAlignment="Center" HorizontalAlignment="Center" Margin="8"/>
                                    </Grid>
                                </Border>
                                <TextBlock x:Name="TxtPreviewCaption" Text="" FontSize="11" Foreground="#64748B" Margin="0,5,0,0"
                                           TextTrimming="CharacterEllipsis" HorizontalAlignment="Center"/>
                            </StackPanel>
                        </Border>
                        <TextBlock Text="Informationen" FontSize="12" FontWeight="SemiBold"
                                   Foreground="#475569" Margin="2,0,0,8"/>
                        <StackPanel x:Name="StatsPanel" Orientation="Vertical"/>
                    </StackPanel>
                </ScrollViewer>
            </Border>
        </Grid>

        <!-- Zeile 4: Fortschritt & Status -->
        <Border Grid.Row="4" Margin="12,0,12,6" Padding="8,6" Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="5">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="220"/>
                    <ColumnDefinition Width="46"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <Border x:Name="StatusFolderBorder" Grid.Column="0" CornerRadius="4" Padding="8,3" Margin="0,0,10,0"
                        Background="#DCFCE7" BorderBrush="#86EFAC" BorderThickness="1" VerticalAlignment="Center">
                    <TextBlock x:Name="TxtStatusFolder" Text="Lokaler Ordner (schnelle Platte)" Foreground="#166534" FontWeight="SemiBold" FontSize="11.5"/>
                </Border>
                <TextBlock x:Name="TxtStatus" Grid.Column="1" Text="Bereit." VerticalAlignment="Center" Foreground="#334155" FontSize="12.5" TextTrimming="CharacterEllipsis"/>
                <ProgressBar x:Name="MainProgress" Grid.Column="2" Height="16" Minimum="0" Maximum="100" Value="0" Margin="10,0,6,0" VerticalAlignment="Center"/>
                <TextBlock x:Name="TxtProgressPct" Grid.Column="3" Text="" VerticalAlignment="Center" HorizontalAlignment="Right" Foreground="#334155" FontWeight="SemiBold" FontSize="12" Margin="0,0,6,0"/>
                <Button x:Name="BtnCancel" Grid.Column="4" Content="Abbrechen" Style="{StaticResource HeaderBtn}"
                        Background="#FEE2E2" Foreground="#991B1B" BorderBrush="#FCA5A5" Visibility="Collapsed"/>
            </Grid>
        </Border>

        <!-- Zeile 5: Kompaktes Log -->
        <Border x:Name="LogBorder" Grid.Row="5" Margin="12,0,12,10" Background="#0F172A" CornerRadius="5" Padding="6">
            <TextBox x:Name="TxtLog" IsReadOnly="True" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"
                     Background="Transparent" Foreground="#E2E8F0" BorderThickness="0" FontFamily="Consolas" FontSize="11.5"
                     TextWrapping="NoWrap"/>
        </Border>

        <!-- Visuelles Drag & Drop Overlay (erscheint nur beim Darüberziehen) -->
        <Border x:Name="DragOverlay" Grid.RowSpan="6" Background="#CC0F172A" Visibility="Collapsed" IsHitTestVisible="False">
            <Border HorizontalAlignment="Center" VerticalAlignment="Center" Background="#FFFFFF" BorderBrush="#2563EB"
                    BorderThickness="2" CornerRadius="10" Padding="28,18">
                <StackPanel HorizontalAlignment="Center">
                    <TextBlock Text="Hier ablegen" FontSize="18" FontWeight="Bold" Foreground="#1D4ED8" HorizontalAlignment="Center"/>
                    <TextBlock Text="Auftragsdatei (.ctools.json), Ordner oder PDFs (im Sammel-PDF-Reiter)" FontSize="12.5"
                               Foreground="#475569" Margin="0,6,0,0" HorizontalAlignment="Center"/>
                </StackPanel>
            </Border>
        </Border>
    </Grid>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)

$txtVersion         = $window.FindName('TxtVersion')
$folderStateBorder  = $window.FindName('FolderStateBorder')
$txtFolderState     = $window.FindName('TxtFolderState')
$txtWorkingDir         = $window.FindName('TxtWorkingDir')
$btnBack               = $window.FindName('BtnBack')
$btnUp                 = $window.FindName('BtnUp')
$btnBrowse             = $window.FindName('BtnBrowse')
$btnOpenExplorer       = $window.FindName('BtnOpenExplorer')
$btnLoadJob            = $window.FindName('BtnLoadJob')
$dragOverlay           = $window.FindName('DragOverlay')
$btnToggleTree         = $window.FindName('BtnToggleTree')
$btnToggleLog          = $window.FindName('BtnToggleLog')
$btnSendTo             = $window.FindName('BtnSendTo')
$btnUpdate             = $window.FindName('BtnUpdate')
$btnSettings           = $window.FindName('BtnSettings')
$ribbonTabs            = $window.FindName('RibbonTabs')
$treeCol               = $window.FindName('TreeCol')
$splitterCol           = $window.FindName('SplitterCol')
$treeSidebar           = $window.FindName('TreeSidebar')
$treeSplitter          = $window.FindName('TreeSplitter')
$btnRefreshTree        = $window.FindName('BtnRefreshTree')
$folderTree            = $window.FindName('FolderTree')
$statsSplitterCol      = $window.FindName('StatsSplitterCol')
$statsCol              = $window.FindName('StatsCol')
$statsSplitter         = $window.FindName('StatsSplitter')
$statsSidebar          = $window.FindName('StatsSidebar')
$statsScrollViewer     = $window.FindName('StatsScrollViewer')
$detailCard            = $window.FindName('DetailCard')
$txtDetailTitle        = $window.FindName('TxtDetailTitle')
$detailItemsPanel      = $window.FindName('DetailItemsPanel')
$detailActionsPanel    = $window.FindName('DetailActionsPanel')
$selectedFolderCard    = $window.FindName('SelectedFolderCard')
$txtSelectedFolderName = $window.FindName('TxtSelectedFolderName')
$btnOpenSelectedFolder = $window.FindName('BtnOpenSelectedFolder')
$previewCard           = $window.FindName('PreviewCard')
$previewImageBox       = $window.FindName('PreviewImageBox')
$imgPreview            = $window.FindName('ImgPreview')
$txtPreviewReason      = $window.FindName('TxtPreviewReason')
$txtPreviewCaption     = $window.FindName('TxtPreviewCaption')
$btnOpenPreviewFile = $window.FindName('BtnOpenPreviewFile')
$statsPanel         = $window.FindName('StatsPanel')
$selectionBar          = $window.FindName('SelectionBar')
$btnSelectAll          = $window.FindName('BtnSelectAll')
$btnSelectNone         = $window.FindName('BtnSelectNone')
$btnClearFilters       = $window.FindName('BtnClearFilters')
$txtSelectionCount     = $window.FindName('TxtSelectionCount')
$txtToolHint        = $window.FindName('TxtToolHint')
$mainGrid           = $window.FindName('MainGrid')
$statusFolderBorder = $window.FindName('StatusFolderBorder')
$txtStatusFolder    = $window.FindName('TxtStatusFolder')
$txtStatus          = $window.FindName('TxtStatus')
$mainProgress       = $window.FindName('MainProgress')
$txtProgressPct     = $window.FindName('TxtProgressPct')
$btnCancel          = $window.FindName('BtnCancel')
$logRow             = $window.FindName('LogRow')
$logBorder          = $window.FindName('LogBorder')
$txtLog             = $window.FindName('TxtLog')

$window.Title = "ctools $($script:VersionInfo.Display)"
$icoFile = Join-Path $script:AppRoot 'ctools.ico'
if ([System.IO.File]::Exists($icoFile)) {
    try {
        $window.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create([Uri]::new($icoFile))
    } catch {}
}
$logoFile = Join-Path $script:AppRoot 'logo.png'
if ([System.IO.File]::Exists($logoFile)) {
    try {
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.UriSource = [Uri]::new($logoFile)
        $bmp.EndInit()
        $window.FindName('ImgLogo').Source = $bmp
        $window.FindName('LogoBorder').Visibility = 'Visible'
    } catch {}
}
$txtVersion.Text = $script:VersionInfo.Display
$txtWorkingDir.Text = $script:WorkingDir

# --- Dauerhaftes Datei-Logging (%LOCALAPPDATA%\ctools\logs\ctools-YYYY-MM-DD.log, 14 Tage Rotation) ---
$script:LogDir = Join-Path (Join-Path $env:LOCALAPPDATA 'ctools') 'logs'
$script:LogFilePath = Join-Path $script:LogDir ("ctools-$(Get-Date -Format 'yyyy-MM-dd').log")
try {
    if (-not [System.IO.Directory]::Exists($script:LogDir)) {
        [void][System.IO.Directory]::CreateDirectory($script:LogDir)
    }
    $cutoff = (Get-Date).AddDays(-14)
    foreach ($lf in (Get-ChildItem -LiteralPath $script:LogDir -Filter 'ctools-*.log' -File -ErrorAction SilentlyContinue)) {
        if ($lf.LastWriteTime -lt $cutoff) { Remove-Item -LiteralPath $lf.FullName -Force -ErrorAction SilentlyContinue }
    }
} catch {}

function Write-FileLog {
    param([string]$Text, [string]$Level = 'info')
    try {
        $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'
        $lvl = switch ($Level) {
            'ok'    { 'OK  ' }
            'warn'  { 'WARN' }
            'error' { 'ERR ' }
            default { 'INFO' }
        }
        $mod = if ($null -ne $script:ActiveTool -and $script:ActiveTool.PSObject.Properties['Id'] -and $script:ActiveTool.Id) { [string]$script:ActiveTool.Id } else { 'host' }
        $line = "$ts [$lvl] [$env:USERNAME/$mod] $Text`r`n"
        [System.IO.File]::AppendAllText($script:LogFilePath, $line, [System.Text.Encoding]::UTF8)
    } catch {}
}

# --- Hilfsfunktionen für UI ---
function Write-AppLog {
    param([string]$Text, [string]$Level = 'info')
    $stamp = Get-Date -Format 'HH:mm:ss'
    $prefix = switch ($Level) {
        'ok'    { '[OK]  ' }
        'warn'  { '[WARN]' }
        'error' { '[ERR] ' }
        default { '[INFO]' }
    }
    $txtLog.AppendText("$stamp $prefix $Text`r`n")
    $txtLog.ScrollToEnd()
    Write-FileLog -Text $Text -Level $Level
}

function Set-BusyState {
    param([bool]$Busy)
    $btnCancel.Visibility = if ($Busy) { 'Visible' } else { 'Collapsed' }
    $ribbonTabs.IsEnabled = (-not $Busy)
    $txtWorkingDir.IsEnabled = (-not $Busy)
    $btnBrowse.IsEnabled = (-not $Busy)
    if (-not $Busy) {
        $mainProgress.IsIndeterminate = $false
        if ($mainProgress.Value -lt 100 -and $mainProgress.Value -gt 0) { $mainProgress.Value = 0 }
        Update-SelectionCounter
    }
}

function Update-SelectionCounter {
    if (-not $script:CurrentTableSelectable -or $null -eq $script:CurrentTable) {
        $txtSelectionCount.Text = ''
        return
    }
    $checked = 0
    $visible = $script:CurrentTable.DefaultView.Count
    $total = $script:CurrentTable.Rows.Count
    foreach ($drv in $script:CurrentTable.DefaultView) {
        if ($drv['_checked'] -eq $true) { $checked++ }
    }
    if ($visible -lt $total) {
        $txtSelectionCount.Text = "$checked von $visible sichtbar ausgewählt ($total gesamt)"
    } else {
        $txtSelectionCount.Text = "$checked von $total ausgewählt"
    }

    # Buttons mit requiresSelection aktivieren/deaktivieren
    if ($null -ne $script:ActiveTool -and $script:ToolButtons.ContainsKey($script:ActiveTool.Id)) {
        foreach ($entry in $script:ToolButtons[$script:ActiveTool.Id]) {
            if ($entry.Def.PSObject.Properties['requiresSelection'] -and $entry.Def.requiresSelection -eq $true) {
                $entry.Button.IsEnabled = ($checked -gt 0)
            }
        }
    }
}

$script:LastStatsItems = @()
$script:LastTableEvent = $null
$script:NavHistory = New-Object 'System.Collections.Generic.List[object]'
$script:SelectedFolderPath = ''

$script:LastStatsWidth = 285.0

function Set-StatsSidebarVisible {
    param([bool]$Visible)
    if ($Visible) {
        if ($statsSidebar.Visibility -ne 'Visible') {
            $w = if ($script:LastStatsWidth -ge 180) { $script:LastStatsWidth } else { 285.0 }
            $statsSidebar.Visibility = 'Visible'
            $statsSplitter.Visibility = 'Visible'
            $statsSplitterCol.Width = New-Object System.Windows.GridLength(6)
            $statsCol.MinWidth = 180
            $statsCol.Width = New-Object System.Windows.GridLength($w)
        }
    } else {
        if ($statsSidebar.Visibility -eq 'Visible' -and $statsCol.ActualWidth -ge 180) {
            $script:LastStatsWidth = $statsCol.ActualWidth
        }
        $statsSidebar.Visibility = 'Collapsed'
        $statsSplitter.Visibility = 'Collapsed'
        $statsSplitterCol.Width = New-Object System.Windows.GridLength(0)
        $statsCol.MinWidth = 0
        $statsCol.Width = New-Object System.Windows.GridLength(0)
    }
}

# --- Zentrale & modulare Einstellungen (%LOCALAPPDATA%\ctools\settings.json) ---
$script:SettingsPath = Join-Path (Join-Path $env:LOCALAPPDATA 'ctools') 'settings.json'

function Get-DefaultGeneralSettings {
    return [ordered]@{
        previewEnabled    = $true
        useGimpThumbCache = $true
        maxXcfPreviewMB   = 60
        maxPdfPreviewMB   = 150
        magickMemoryMB    = 256
        previewTimeoutSec = 3.5
    }
}

function Load-AppSettings {
    $gen = Get-DefaultGeneralSettings
    $mods = @{}
    if ([System.IO.File]::Exists($script:SettingsPath)) {
        try {
            $raw = [System.IO.File]::ReadAllText($script:SettingsPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($raw.PSObject.Properties['general'] -and $raw.general) {
                foreach ($k in @($gen.Keys)) {
                    if ($raw.general.PSObject.Properties[$k] -and $null -ne $raw.general.$k) {
                        $gen[$k] = $raw.general.$k
                    }
                }
            }
            if ($raw.PSObject.Properties['modules'] -and $raw.modules) {
                foreach ($mp in $raw.modules.PSObject.Properties) {
                    $mHash = @{}
                    if ($null -ne $mp.Value) {
                        foreach ($sp in $mp.Value.PSObject.Properties) { $mHash[$sp.Name] = $sp.Value }
                    }
                    $mods[$mp.Name] = $mHash
                }
            }
        } catch {}
    }
    return [pscustomobject]@{ general = $gen; modules = $mods }
}

function Save-AppSettings {
    param($SettingsObj)
    try {
        $dir = [System.IO.Path]::GetDirectoryName($script:SettingsPath)
        if (-not [System.IO.Directory]::Exists($dir)) { [void][System.IO.Directory]::CreateDirectory($dir) }
        $out = [ordered]@{ general = $SettingsObj.general; modules = $SettingsObj.modules }
        [System.IO.File]::WriteAllText($script:SettingsPath, ($out | ConvertTo-Json -Depth 8), [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Get-EffectiveModuleSettings {
    param($Tool)
    $res = @{}
    if ($null -eq $Tool) { return $res }
    foreach ($def in @($Tool.Settings)) {
        $id = [string]$def.id
        if (-not $id) { continue }
        $res[$id] = if ($def.PSObject.Properties['default']) { $def.default } else { '' }
    }
    if ($script:AppSettings.modules.ContainsKey($Tool.Id)) {
        foreach ($kv in $script:AppSettings.modules[$Tool.Id].GetEnumerator()) {
            $res[$kv.Key] = $kv.Value
        }
    }
    return $res
}

$script:AppSettings = Load-AppSettings

function Show-SettingsDialog {
    $bc = New-Object System.Windows.Media.BrushConverter
    $dlg = New-Object System.Windows.Window
    $dlg.Title = 'ctools – Einstellungen'
    $dlg.Width = 540
    $dlg.Height = 460
    $dlg.MinWidth = 460
    $dlg.MinHeight = 360
    $dlg.WindowStartupLocation = 'CenterOwner'
    $dlg.Owner = $window
    $dlg.Background = $bc.ConvertFromString('#F4F6F9')
    $dlg.FontFamily = New-Object System.Windows.Media.FontFamily('Segoe UI')

    $root = New-Object System.Windows.Controls.DockPanel
    $root.Margin = New-Object System.Windows.Thickness(12)

    $btnBar = New-Object System.Windows.Controls.DockPanel
    $btnBar.Margin = New-Object System.Windows.Thickness(0, 10, 0, 0)
    [System.Windows.Controls.DockPanel]::SetDock($btnBar, 'Bottom')

    $leftBtns = New-Object System.Windows.Controls.StackPanel
    $leftBtns.Orientation = 'Horizontal'
    [System.Windows.Controls.DockPanel]::SetDock($leftBtns, 'Left')

    $btnReset = New-Object System.Windows.Controls.Button
    $btnReset.Content = 'Standardwerte'
    $btnReset.Style = $window.FindResource('HeaderBtn')
    $btnReset.Margin = New-Object System.Windows.Thickness(0, 0, 6, 0)
    [void]$leftBtns.Children.Add($btnReset)

    $btnOpenLogs = New-Object System.Windows.Controls.Button
    $btnOpenLogs.Content = 'Log-Ordner öffnen'
    $btnOpenLogs.Style = $window.FindResource('HeaderBtn')
    $btnOpenLogs.ToolTip = $script:LogDir
    $btnOpenLogs.add_Click({
        if (-not [System.IO.Directory]::Exists($script:LogDir)) {
            [void][System.IO.Directory]::CreateDirectory($script:LogDir)
        }
        Start-Process -FilePath 'explorer.exe' -ArgumentList $script:LogDir
    })
    [void]$leftBtns.Children.Add($btnOpenLogs)
    [void]$btnBar.Children.Add($leftBtns)

    $rightBtns = New-Object System.Windows.Controls.StackPanel
    $rightBtns.Orientation = 'Horizontal'
    $rightBtns.HorizontalAlignment = 'Right'

    $btnOk = New-Object System.Windows.Controls.Button
    $btnOk.Content = 'Speichern'
    $btnOk.Style = $window.FindResource('RibbonBtnBase')
    $btnOk.Background = $bc.ConvertFromString('#2563EB')
    $btnOk.Foreground = $bc.ConvertFromString('#FFFFFF')
    $btnOk.BorderBrush = $bc.ConvertFromString('#1D4ED8')
    $btnOk.Width = 100
    [void]$rightBtns.Children.Add($btnOk)

    $btnCancelDlg = New-Object System.Windows.Controls.Button
    $btnCancelDlg.Content = 'Abbrechen'
    $btnCancelDlg.Style = $window.FindResource('RibbonBtnBase')
    $btnCancelDlg.Width = 95
    [void]$rightBtns.Children.Add($btnCancelDlg)

    [void]$btnBar.Children.Add($rightBtns)
    [void]$root.Children.Add($btnBar)

    $tabs = New-Object System.Windows.Controls.TabControl
    $tabs.Background = $bc.ConvertFromString('#FFFFFF')

    # Hilfsfunktion zum Bauen eines Einstellungs-Feldes
    $addFieldRow = {
        param([System.Windows.Controls.StackPanel]$Panel, [hashtable]$Def, $CurrentVal)
        $row = New-Object System.Windows.Controls.Border
        $row.BorderBrush = $bc.ConvertFromString('#E2E8F0')
        $row.BorderThickness = New-Object System.Windows.Thickness(0, 0, 0, 1)
        $row.Padding = New-Object System.Windows.Thickness(4, 7, 4, 7)

        $outer = New-Object System.Windows.Controls.StackPanel
        $line = New-Object System.Windows.Controls.DockPanel
        $ctrl = $null

        switch ($Def.type) {
            'checkbox' {
                $chk = New-Object System.Windows.Controls.CheckBox
                $chk.Content = [string]$Def.label
                $chk.IsChecked = ([bool]$CurrentVal)
                $chk.FontSize = 12.5
                $chk.FontWeight = 'SemiBold'
                $chk.Foreground = $bc.ConvertFromString('#1E293B')
                [void]$line.Children.Add($chk)
                $ctrl = $chk
            }
            'folder' {
                $lbl = New-Object System.Windows.Controls.TextBlock
                $lbl.Text = [string]$Def.label
                $lbl.Width = 220
                $lbl.VerticalAlignment = 'Center'
                $lbl.FontSize = 12.5
                [System.Windows.Controls.DockPanel]::SetDock($lbl, 'Left')
                [void]$line.Children.Add($lbl)

                $pick = New-Object System.Windows.Controls.Button
                $pick.Content = '…'
                $pick.Width = 28
                $pick.Height = 26
                $pick.Margin = New-Object System.Windows.Thickness(4, 0, 0, 0)
                [System.Windows.Controls.DockPanel]::SetDock($pick, 'Right')
                [void]$line.Children.Add($pick)

                $tb = New-Object System.Windows.Controls.TextBox
                $tb.Text = [string]$CurrentVal
                $tb.Height = 26
                $tb.VerticalContentAlignment = 'Center'
                $tb.Padding = New-Object System.Windows.Thickness(5, 0, 5, 0)
                $tb.Tag = 'folder'
                [void]$line.Children.Add($tb)
                $pick.Tag = $tb
                $pick.add_Click({
                    param($s, $e)
                    $fd = New-Object System.Windows.Forms.FolderBrowserDialog
                    if ([System.IO.Directory]::Exists($s.Tag.Text.Trim())) { $fd.SelectedPath = $s.Tag.Text.Trim() }
                    if ($fd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $s.Tag.Text = $fd.SelectedPath }
                })
                $ctrl = $tb
            }
            'select' {
                $lbl = New-Object System.Windows.Controls.TextBlock
                $lbl.Text = [string]$Def.label
                $lbl.Width = 220
                $lbl.VerticalAlignment = 'Center'
                $lbl.FontSize = 12.5
                [System.Windows.Controls.DockPanel]::SetDock($lbl, 'Left')
                [void]$line.Children.Add($lbl)

                $cb = New-Object System.Windows.Controls.ComboBox
                $cb.Height = 26
                $cb.DisplayMemberPath = 'Label'
                $selIdx = 0; $idx = 0
                foreach ($opt in @($Def.options)) {
                    [void]$cb.Items.Add([pscustomobject]@{ Value = [string]$opt.value; Label = [string]$opt.label })
                    if ([string]$opt.value -eq [string]$CurrentVal) { $selIdx = $idx }
                    $idx++
                }
                if ($cb.Items.Count -gt 0) { $cb.SelectedIndex = $selIdx }
                [void]$line.Children.Add($cb)
                $ctrl = $cb
            }
            default {
                $lbl = New-Object System.Windows.Controls.TextBlock
                $lbl.Text = [string]$Def.label
                $lbl.Width = 250
                $lbl.VerticalAlignment = 'Center'
                $lbl.FontSize = 12.5
                [System.Windows.Controls.DockPanel]::SetDock($lbl, 'Left')
                [void]$line.Children.Add($lbl)

                $tb = New-Object System.Windows.Controls.TextBox
                $tb.Text = [string]$CurrentVal
                $tb.Height = 26
                $tb.VerticalContentAlignment = 'Center'
                $tb.Padding = New-Object System.Windows.Thickness(5, 0, 5, 0)
                $tb.Tag = [string]$Def.type
                if ($Def.type -eq 'number') { $tb.Width = 90; $tb.HorizontalAlignment = 'Left' }
                [void]$line.Children.Add($tb)
                $ctrl = $tb
            }
        }
        [void]$outer.Children.Add($line)

        if ($Def.ContainsKey('hint') -and $Def.hint) {
            $ht = New-Object System.Windows.Controls.TextBlock
            $ht.Text = [string]$Def.hint
            $ht.FontSize = 11
            $ht.Foreground = $bc.ConvertFromString('#64748B')
            $ht.TextWrapping = 'Wrap'
            $ht.Margin = New-Object System.Windows.Thickness(0, 3, 0, 0)
            [void]$outer.Children.Add($ht)
        }
        $row.Child = $outer
        [void]$Panel.Children.Add($row)
        return $ctrl
    }

    # --- Tab 1: Allgemein (Vorschau-Sicherheitslimits & Host-Optionen) ---
    $genDefs = @(
        @{ id = 'previewEnabled';    type = 'checkbox'; label = 'Live-Vorschau im rechten Infobereich aktivieren'; hint = 'Zeigt Vorschaubilder für markierte PDFs, XCFs und Bilder.' }
        @{ id = 'useGimpThumbCache'; type = 'checkbox'; label = 'GIMP-Thumbnail-Cache bevorzugen (1 ms, 0 MB RAM)'; hint = 'Lädt bereits von GIMP erzeugte Vorschaubilder sofort – funktioniert selbst bei Multi-GB-XCFs.' }
        @{ id = 'maxXcfPreviewMB';   type = 'number';   label = 'Max. XCF/PSD-Größe für ImageMagick (MB):'; hint = 'Dateien oberhalb dieser Grenze werden nicht von ImageMagick gerendert (Schutz vor RAM-Überlastung).' }
        @{ id = 'maxPdfPreviewMB';   type = 'number';   label = 'Max. PDF-Größe für Ghostscript (MB):'; hint = 'Maximale PDF-Dateigröße für den Ghostscript-Vorschau-Fallback.' }
        @{ id = 'magickMemoryMB';    type = 'number';   label = 'ImageMagick RAM-Limit (MiB):'; hint = 'Harte Speicherbegrenzung (-limit memory) für magick.exe.' }
        @{ id = 'previewTimeoutSec'; type = 'number';   label = 'Vorschau-Timeout (Sekunden):'; hint = 'Bricht hängende Vorschau-Prozesse nach dieser Zeit automatisch per Kill ab.' }
    )
    $genTab = New-Object System.Windows.Controls.TabItem
    $genTab.Header = 'Allgemein'
    $genScroll = New-Object System.Windows.Controls.ScrollViewer
    $genScroll.VerticalScrollBarVisibility = 'Auto'
    $genPanel = New-Object System.Windows.Controls.StackPanel
    $genPanel.Margin = New-Object System.Windows.Thickness(12, 8, 12, 8)
    $genControls = @{}
    foreach ($d in $genDefs) {
        $genControls[$d.id] = & $addFieldRow $genPanel $d $script:AppSettings.general[$d.id]
    }
    $genScroll.Content = $genPanel
    $genTab.Content = $genScroll
    [void]$tabs.Items.Add($genTab)

    # --- Tabs 2..N: Modul-spezifische Einstellungen aus tool.json ("settings": [...]) ---
    $modControls = @{}
    foreach ($t in $script:Tools) {
        if ($t.Settings.Count -eq 0) { continue }
        $mTab = New-Object System.Windows.Controls.TabItem
        $mTab.Header = $t.Title
        $mScroll = New-Object System.Windows.Controls.ScrollViewer
        $mScroll.VerticalScrollBarVisibility = 'Auto'
        $mPanel = New-Object System.Windows.Controls.StackPanel
        $mPanel.Margin = New-Object System.Windows.Thickness(12, 8, 12, 8)
        $eff = Get-EffectiveModuleSettings -Tool $t
        $modControls[$t.Id] = @{}
        foreach ($sd in $t.Settings) {
            $htDef = @{
                id    = [string]$sd.id
                type  = if ($sd.PSObject.Properties['type']) { [string]$sd.type } else { 'text' }
                label = if ($sd.PSObject.Properties['label']) { [string]$sd.label } else { [string]$sd.id }
                hint  = if ($sd.PSObject.Properties['hint']) { [string]$sd.hint } else { '' }
                options = if ($sd.PSObject.Properties['options']) { @($sd.options) } else { @() }
            }
            $modControls[$t.Id][$htDef.id] = & $addFieldRow $mPanel $htDef $eff[$htDef.id]
        }
        $mScroll.Content = $mPanel
        $mTab.Content = $mScroll
        [void]$tabs.Items.Add($mTab)
    }

    [void]$root.Children.Add($tabs)
    $dlg.Content = $root

    $readControlVal = {
        param($Ctrl)
        if ($Ctrl -is [System.Windows.Controls.CheckBox]) { return [bool]$Ctrl.IsChecked }
        if ($Ctrl -is [System.Windows.Controls.ComboBox]) {
            if ($null -ne $Ctrl.SelectedItem -and $Ctrl.SelectedItem.PSObject.Properties['Value']) { return [string]$Ctrl.SelectedItem.Value }
            return ''
        }
        if ($Ctrl -is [System.Windows.Controls.TextBox]) {
            if ($Ctrl.Tag -eq 'number') {
                $v = 0.0
                if ([double]::TryParse($Ctrl.Text.Replace(',', '.'), [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
                return 0
            }
            return [string]$Ctrl.Text
        }
        return ''
    }

    $btnReset.add_Click({
        $defs = Get-DefaultGeneralSettings
        foreach ($k in $defs.Keys) {
            $c = $genControls[$k]
            if ($c -is [System.Windows.Controls.CheckBox]) { $c.IsChecked = [bool]$defs[$k] }
            elseif ($c -is [System.Windows.Controls.TextBox]) { $c.Text = [string]$defs[$k] }
        }
    })

    $btnCancelDlg.add_Click({ $dlg.DialogResult = $false; $dlg.Close() })
    $btnOk.add_Click({
        foreach ($k in $genControls.Keys) {
            $script:AppSettings.general[$k] = & $readControlVal $genControls[$k]
        }
        foreach ($tid in $modControls.Keys) {
            if (-not $script:AppSettings.modules.ContainsKey($tid)) { $script:AppSettings.modules[$tid] = @{} }
            foreach ($sid in $modControls[$tid].Keys) {
                $script:AppSettings.modules[$tid][$sid] = & $readControlVal $modControls[$tid][$sid]
            }
        }
        Save-AppSettings -SettingsObj $script:AppSettings
        $script:PreviewCache.Clear()
        Write-AppLog 'Einstellungen gespeichert (Vorschau-Cache aktualisiert).' 'ok'
        $dlg.DialogResult = $true
        $dlg.Close()
    })

    if ($dlg.ShowDialog() -eq $true) {
        Update-PreviewForSelectedRow
    }
}

function Render-Stats {
    param([object[]]$Items)
    $script:LastStatsItems = @($Items)
    $statsPanel.Children.Clear()
    if ($null -eq $Items -or $Items.Count -eq 0) {
        if ($detailCard.Visibility -ne 'Visible' -and $selectedFolderCard.Visibility -ne 'Visible' -and $previewCard.Visibility -ne 'Visible') {
            Set-StatsSidebarVisible -Visible $false
        }
        return
    }
    $bc = New-Object System.Windows.Media.BrushConverter
    foreach ($item in $Items) {
        $tone = if ($item.PSObject.Properties['tone']) { [string]$item.tone } else { 'normal' }
        $accentHex = switch ($tone) {
            'ok'     { '#16A34A' }
            'warn'   { '#D97706' }
            'danger' { '#DC2626' }
            default  { '#2563EB' }
        }
        $card = New-Object System.Windows.Controls.Border
        $card.Background = $bc.ConvertFromString('#FFFFFF')
        $card.BorderBrush = $bc.ConvertFromString('#CBD5E1')
        $card.BorderThickness = New-Object System.Windows.Thickness(1)
        $card.CornerRadius = New-Object System.Windows.CornerRadius(6)
        $card.Padding = New-Object System.Windows.Thickness(10, 8, 10, 8)
        $card.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)

        $outer = New-Object System.Windows.Controls.DockPanel

        $bar = New-Object System.Windows.Controls.Border
        $bar.Width = 4
        $bar.CornerRadius = New-Object System.Windows.CornerRadius(2)
        $bar.Background = $bc.ConvertFromString($accentHex)
        $bar.Margin = New-Object System.Windows.Thickness(0, 2, 10, 2)
        [System.Windows.Controls.DockPanel]::SetDock($bar, 'Left')
        [void]$outer.Children.Add($bar)

        $stack = New-Object System.Windows.Controls.StackPanel
        $lbl = New-Object System.Windows.Controls.TextBlock
        $lbl.Text = [string]$item.label
        $lbl.FontSize = 11.5
        $lbl.Foreground = $bc.ConvertFromString('#64748B')
        $lbl.TextTrimming = 'CharacterEllipsis'
        [void]$stack.Children.Add($lbl)

        $val = New-Object System.Windows.Controls.TextBlock
        $val.Text = [string]$item.value
        $val.FontSize = 16
        $val.FontWeight = 'SemiBold'
        $val.Foreground = $bc.ConvertFromString('#0F172A')
        $val.TextTrimming = 'CharacterEllipsis'
        $val.ToolTip = [string]$item.value
        [void]$stack.Children.Add($val)

        if ($item.PSObject.Properties['sub'] -and $item.sub) {
            $sub = New-Object System.Windows.Controls.TextBlock
            $sub.Text = [string]$item.sub
            $sub.FontSize = 11
            $sub.Foreground = $bc.ConvertFromString('#64748B')
            $sub.TextWrapping = 'Wrap'
            [void]$stack.Children.Add($sub)
        }

        [void]$outer.Children.Add($stack)
        $card.Child = $outer
        [void]$statsPanel.Children.Add($card)
    }
    Set-StatsSidebarVisible -Visible $true
}

$script:ActiveColumnFilters = @{} # fieldName -> HashSet[string]
$script:FilterButtons = @{}       # fieldName -> Button
$script:ActiveFilterPopup = $null

function Close-MainGridEdit {
    try {
        [void]$mainGrid.CommitEdit([System.Windows.Controls.DataGridEditingUnit]::Cell, $true)
        [void]$mainGrid.CommitEdit([System.Windows.Controls.DataGridEditingUnit]::Row, $true)
    } catch {}
    try {
        [void]$mainGrid.CancelEdit([System.Windows.Controls.DataGridEditingUnit]::Cell)
        [void]$mainGrid.CancelEdit([System.Windows.Controls.DataGridEditingUnit]::Row)
    } catch {}
}

function Apply-TableFilters {
    if ($null -eq $script:CurrentTable) { return }
    Close-MainGridEdit
    $bc = New-Object System.Windows.Media.BrushConverter
    $parts = New-Object 'System.Collections.Generic.List[string]'

    foreach ($kv in $script:ActiveColumnFilters.GetEnumerator()) {
        $colName = [string]$kv.Key
        $allowed = @($kv.Value)
        $escapedCol = '[' + ($colName -replace '\]', '\]') + ']'
        if ($allowed.Count -eq 0) {
            [void]$parts.Add('1 = 0')
            continue
        }
        $isNumericCol = ($script:CurrentTable.Columns.Contains($colName) -and $script:CurrentTable.Columns[$colName].DataType -eq [double])
        $orConds = New-Object 'System.Collections.Generic.List[string]'
        $quotedVals = New-Object 'System.Collections.Generic.List[string]'
        foreach ($v in $allowed) {
            $sv = [string]$v
            if ($isNumericCol) {
                $numVal = 0.0
                if ([double]::TryParse($sv.Replace(',', '.'), [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$numVal)) {
                    [void]$quotedVals.Add($numVal.ToString([System.Globalization.CultureInfo]::InvariantCulture))
                }
            } else {
                if ($sv -eq '') {
                    [void]$orConds.Add("($escapedCol = '' OR $escapedCol IS NULL)")
                } else {
                    [void]$quotedVals.Add("'" + ($sv -replace "'", "''") + "'")
                }
            }
        }
        if ($quotedVals.Count -gt 0) {
            [void]$orConds.Add("$escapedCol IN (" + ($quotedVals -join ', ') + ')')
        }
        if ($orConds.Count -gt 0) {
            [void]$parts.Add('(' + ($orConds -join ' OR ') + ')')
        }
    }

    try {
        $script:CurrentTable.DefaultView.RowFilter = ($parts -join ' AND ')
    } catch {
        Write-AppLog "Filterfehler: $($_.Exception.Message)" 'warn'
        $script:CurrentTable.DefaultView.RowFilter = ''
    }

    foreach ($kv in $script:FilterButtons.GetEnumerator()) {
        $isActive = $script:ActiveColumnFilters.ContainsKey($kv.Key)
        if ($isActive) {
            $kv.Value.Background = $bc.ConvertFromString('#DBEAFE')
            $kv.Value.Foreground = $bc.ConvertFromString('#1D4ED8')
            $kv.Value.BorderBrush = $bc.ConvertFromString('#93C5FD')
            $kv.Value.Content = '▼'
        } else {
            $kv.Value.Background = [System.Windows.Media.Brushes]::Transparent
            $kv.Value.Foreground = $bc.ConvertFromString('#64748B')
            $kv.Value.BorderBrush = [System.Windows.Media.Brushes]::Transparent
            $kv.Value.Content = '▾'
        }
    }

    $cnt = $script:ActiveColumnFilters.Count
    if ($cnt -gt 0) {
        $btnClearFilters.Content = "Filter löschen ($cnt)"
        $btnClearFilters.Visibility = 'Visible'
    } else {
        $btnClearFilters.Visibility = 'Collapsed'
    }
    Update-SelectionCounter
}

function Show-ColumnFilterPopup {
    param(
        [string]$ColumnField,
        [string]$ColumnHeader,
        [System.Windows.Controls.Button]$AnchorButton
    )
    if ($null -eq $script:CurrentTable -or -not $script:CurrentTable.Columns.Contains($ColumnField)) { return }
    if ($null -ne $script:ActiveFilterPopup) {
        try { $script:ActiveFilterPopup.IsOpen = $false } catch {}
    }

    # Alle eindeutigen Werte dieser Spalte inkl. Häufigkeit sammeln
    $counts = @{}
    foreach ($dr in $script:CurrentTable.Rows) {
        $rawVal = if ($dr.IsNull($ColumnField)) { '' } else { [string]$dr[$ColumnField] }
        if (-not $counts.ContainsKey($rawVal)) { $counts[$rawVal] = 0 }
        $counts[$rawVal]++
    }
    $uniqueVals = @($counts.Keys | Sort-Object)

    $existingFilter = if ($script:ActiveColumnFilters.ContainsKey($ColumnField)) { $script:ActiveColumnFilters[$ColumnField] } else { $null }
    $bc = New-Object System.Windows.Media.BrushConverter

    $popup = New-Object System.Windows.Controls.Primitives.Popup
    $popup.PlacementTarget = $AnchorButton
    $popup.Placement = [System.Windows.Controls.Primitives.PlacementMode]::Bottom
    $popup.StaysOpen = $false
    $popup.AllowsTransparency = $true

    $outer = New-Object System.Windows.Controls.Border
    $outer.Background = $bc.ConvertFromString('#FFFFFF')
    $outer.BorderBrush = $bc.ConvertFromString('#94A3B8')
    $outer.BorderThickness = New-Object System.Windows.Thickness(1)
    $outer.CornerRadius = New-Object System.Windows.CornerRadius(6)
    $outer.Padding = New-Object System.Windows.Thickness(10)
    $outer.Width = 265
    $outer.MaxHeight = 360

    $dock = New-Object System.Windows.Controls.DockPanel

    $hdr = New-Object System.Windows.Controls.TextBlock
    $hdr.Text = "Filter: $ColumnHeader"
    $hdr.FontWeight = 'SemiBold'
    $hdr.FontSize = 12
    $hdr.Foreground = $bc.ConvertFromString('#0F172A')
    $hdr.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
    [System.Windows.Controls.DockPanel]::SetDock($hdr, 'Top')
    [void]$dock.Children.Add($hdr)

    $searchBox = New-Object System.Windows.Controls.TextBox
    $searchBox.Height = 25
    $searchBox.VerticalContentAlignment = 'Center'
    $searchBox.Padding = New-Object System.Windows.Thickness(5, 0, 5, 0)
    $searchBox.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
    $searchBox.ToolTip = 'Werte durchsuchen…'
    [System.Windows.Controls.DockPanel]::SetDock($searchBox, 'Top')
    [void]$dock.Children.Add($searchBox)

    $quickBar = New-Object System.Windows.Controls.StackPanel
    $quickBar.Orientation = 'Horizontal'
    $quickBar.Margin = New-Object System.Windows.Thickness(0, 0, 0, 6)
    $btnAll = New-Object System.Windows.Controls.Button
    $btnAll.Content = 'Alle'
    $btnAll.Style = $window.FindResource('HeaderBtn')
    $btnAll.Padding = New-Object System.Windows.Thickness(8, 2, 8, 2)
    $btnAll.MinHeight = 22
    $btnNone = New-Object System.Windows.Controls.Button
    $btnNone.Content = 'Keine'
    $btnNone.Style = $window.FindResource('HeaderBtn')
    $btnNone.Padding = New-Object System.Windows.Thickness(8, 2, 8, 2)
    $btnNone.MinHeight = 22
    [void]$quickBar.Children.Add($btnAll)
    [void]$quickBar.Children.Add($btnNone)
    [System.Windows.Controls.DockPanel]::SetDock($quickBar, 'Top')
    [void]$dock.Children.Add($quickBar)

    $actionBar = New-Object System.Windows.Controls.StackPanel
    $actionBar.Orientation = 'Horizontal'
    $actionBar.HorizontalAlignment = 'Right'
    $actionBar.Margin = New-Object System.Windows.Thickness(0, 8, 0, 0)
    $btnResetCol = New-Object System.Windows.Controls.Button
    $btnResetCol.Content = 'Zurücksetzen'
    $btnResetCol.Style = $window.FindResource('HeaderBtn')
    $btnApply = New-Object System.Windows.Controls.Button
    $btnApply.Content = 'Anwenden'
    $btnApply.Style = $window.FindResource('HeaderBtn')
    $btnApply.Background = $bc.ConvertFromString('#2563EB')
    $btnApply.Foreground = $bc.ConvertFromString('#FFFFFF')
    $btnApply.BorderBrush = $bc.ConvertFromString('#1D4ED8')
    [void]$actionBar.Children.Add($btnResetCol)
    [void]$actionBar.Children.Add($btnApply)
    [System.Windows.Controls.DockPanel]::SetDock($actionBar, 'Bottom')
    [void]$dock.Children.Add($actionBar)

    $scroll = New-Object System.Windows.Controls.ScrollViewer
    $scroll.VerticalScrollBarVisibility = 'Auto'
    $scroll.MaxHeight = 210
    $listPanel = New-Object System.Windows.Controls.StackPanel
    $checkBoxes = New-Object 'System.Collections.Generic.List[object]'

    foreach ($val in $uniqueVals) {
        $chk = New-Object System.Windows.Controls.CheckBox
        $disp = if ($val -eq '') { '(Leer)' } else { $val }
        $chk.Content = "$disp ($($counts[$val]))"
        $chk.Tag = $val
        $chk.Margin = New-Object System.Windows.Thickness(2, 2, 2, 2)
        $chk.FontSize = 12
        $chk.IsChecked = if ($null -eq $existingFilter) { $true } else { $existingFilter.Contains($val) }
        [void]$listPanel.Children.Add($chk)
        [void]$checkBoxes.Add($chk)
    }
    $scroll.Content = $listPanel
    [void]$dock.Children.Add($scroll)

    $popupState = [pscustomobject]@{
        ColumnField = $ColumnField
        CheckBoxes  = $checkBoxes
        Popup       = $popup
        SearchBox   = $searchBox
    }

    $searchBox.Tag = $popupState
    $searchBox.add_TextChanged({
        param($s, $e)
        $st = $s.Tag
        $q = $s.Text.Trim()
        foreach ($cb in $st.CheckBoxes) {
            if ([string]::IsNullOrEmpty($q) -or ([string]$cb.Content).IndexOf($q, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $cb.Visibility = 'Visible'
            } else {
                $cb.Visibility = 'Collapsed'
            }
        }
    })

    $btnAll.Tag = $popupState
    $btnAll.add_Click({
        param($s, $e)
        foreach ($cb in $s.Tag.CheckBoxes) { if ($cb.Visibility -eq 'Visible') { $cb.IsChecked = $true } }
    })

    $btnNone.Tag = $popupState
    $btnNone.add_Click({
        param($s, $e)
        foreach ($cb in $s.Tag.CheckBoxes) { if ($cb.Visibility -eq 'Visible') { $cb.IsChecked = $false } }
    })

    $btnResetCol.Tag = $popupState
    $btnResetCol.add_Click({
        param($s, $e)
        try {
            $st = $s.Tag
            $script:ActiveColumnFilters.Remove($st.ColumnField)
            Apply-TableFilters
            $st.Popup.IsOpen = $false
        } catch {
            Write-AppLog "Filter-Reset fehlgeschlagen: $($_.Exception.Message)" 'error'
        }
    })

    $btnApply.Tag = $popupState
    $btnApply.add_Click({
        param($s, $e)
        try {
            $st = $s.Tag
            $selSet = New-Object 'System.Collections.Generic.HashSet[string]'
            $allChecked = $true
            foreach ($cb in $st.CheckBoxes) {
                if ($cb.IsChecked -eq $true) { [void]$selSet.Add([string]$cb.Tag) } else { $allChecked = $false }
            }
            if ($allChecked) {
                $script:ActiveColumnFilters.Remove($st.ColumnField)
            } else {
                $script:ActiveColumnFilters[$st.ColumnField] = $selSet
            }
            Apply-TableFilters
            $st.Popup.IsOpen = $false
        } catch {
            Write-AppLog "Filter-Anwenden fehlgeschlagen: $($_.Exception.Message)" 'error'
        }
    })

    $outer.Child = $dock
    $popup.Child = $outer
    $script:ActiveFilterPopup = $popup
    $popup.IsOpen = $true
}

function Render-Table {
    param($EventObj)
    Close-MainGridEdit
    $script:LastTableEvent = $EventObj
    $script:ActiveColumnFilters.Clear()
    $script:FilterButtons.Clear()
    $btnClearFilters.Visibility = 'Collapsed'
    $mainGrid.Columns.Clear()
    $mainGrid.ItemsSource = $null

    $selectable = ($EventObj.PSObject.Properties['selectable'] -and $EventObj.selectable -eq $true)
    $filterable = ($EventObj.PSObject.Properties['filterable'] -and $EventObj.filterable -eq $true)
    $keyField = if ($EventObj.PSObject.Properties['keyField']) { [string]$EventObj.keyField } else { '' }
    $columns = @($EventObj.columns)
    $rows = @($EventObj.rows)

    $dt = New-Object System.Data.DataTable
    if ($selectable) {
        $colCheck = New-Object System.Data.DataColumn('_checked', [bool])
        $colCheck.DefaultValue = $false
        [void]$dt.Columns.Add($colCheck)
    }
    $colIdx = New-Object System.Data.DataColumn('_rowIndex', [int])
    [void]$dt.Columns.Add($colIdx)
    $colTone = New-Object System.Data.DataColumn('_rowTone', [string])
    [void]$dt.Columns.Add($colTone)

    $sortFieldsAdded = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($c in $columns) {
        $colType = if ($c.PSObject.Properties['type'] -and $c.type -eq 'number') { [double] } else { [string] }
        [void]$dt.Columns.Add([string]$c.field, $colType)
        if ($c.PSObject.Properties['sortField'] -and $c.sortField) {
            $sf = [string]$c.sortField
            if (-not $dt.Columns.Contains($sf)) {
                [void]$dt.Columns.Add($sf, [double])
                [void]$sortFieldsAdded.Add($sf)
            }
        }
    }

    $idx = 0
    foreach ($r in $rows) {
        $dr = $dt.NewRow()
        $dr['_rowIndex'] = $idx
        $dr['_rowTone'] = if ($r.PSObject.Properties['_rowTone'] -and $r._rowTone) { [string]$r._rowTone } else { '' }
        if ($selectable) {
            $isChecked = ($r.PSObject.Properties['_checked'] -and $r._checked -eq $true)
            $dr['_checked'] = $isChecked
        }
        foreach ($c in $columns) {
            $f = [string]$c.field
            $isNum = ($c.PSObject.Properties['type'] -and $c.type -eq 'number')
            if ($r.PSObject.Properties[$f] -and $null -ne $r.$f) {
                if ($isNum) {
                    $numVal = 0.0
                    if ([double]::TryParse(([string]$r.$f).Replace(',', '.'), [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$numVal)) {
                        $dr[$f] = $numVal
                    } else { $dr[$f] = 0.0 }
                } else {
                    $dr[$f] = [string]$r.$f
                }
            } else {
                $dr[$f] = if ($isNum) { 0.0 } else { '' }
            }
        }
        foreach ($sf in $sortFieldsAdded) {
            $numVal = 0.0
            if ($r.PSObject.Properties[$sf] -and $null -ne $r.$sf) {
                [void][double]::TryParse(([string]$r.$sf).Replace(',', '.'), [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$numVal)
            }
            $dr[$sf] = $numVal
        }
        [void]$dt.Rows.Add($dr)
        $idx++
    }

    if ($selectable) {
        $chkCol = New-Object System.Windows.Controls.DataGridCheckBoxColumn
        $chkCol.Header = '✓'
        $chkCol.Width = 36
        $binding = New-Object System.Windows.Data.Binding('_checked')
        $binding.UpdateSourceTrigger = [System.Windows.Data.UpdateSourceTrigger]::PropertyChanged
        $chkCol.Binding = $binding
        [void]$mainGrid.Columns.Add($chkCol)
    }

    foreach ($c in $columns) {
        $txtCol = New-Object System.Windows.Controls.DataGridTextColumn
        $colField = [string]$c.field
        $colHeaderText = [string]$c.header
        if ($filterable) {
            $hdrPanel = New-Object System.Windows.Controls.StackPanel
            $hdrPanel.Orientation = 'Horizontal'
            $hdrPanel.VerticalAlignment = 'Center'
            $hdrTxt = New-Object System.Windows.Controls.TextBlock
            $hdrTxt.Text = $colHeaderText
            $hdrTxt.VerticalAlignment = 'Center'
            [void]$hdrPanel.Children.Add($hdrTxt)

            $fBtn = New-Object System.Windows.Controls.Button
            $fBtn.Content = '▾'
            $fBtn.FontSize = 11
            $fBtn.Width = 18
            $fBtn.Height = 18
            $fBtn.Padding = New-Object System.Windows.Thickness(0)
            $fBtn.Margin = New-Object System.Windows.Thickness(4, 0, 0, 0)
            $fBtn.Background = [System.Windows.Media.Brushes]::Transparent
            $fBtn.BorderBrush = [System.Windows.Media.Brushes]::Transparent
            $fBtn.Foreground = (New-Object System.Windows.Media.BrushConverter).ConvertFromString('#64748B')
            $fBtn.Cursor = [System.Windows.Input.Cursors]::Hand
            $fBtn.ToolTip = "Spalte '$colHeaderText' filtern"
            $fBtn.Tag = [pscustomobject]@{ Field = $colField; Header = $colHeaderText }
            $fBtn.add_Click({
                param($s, $e)
                $e.Handled = $true
                Show-ColumnFilterPopup -ColumnField $s.Tag.Field -ColumnHeader $s.Tag.Header -AnchorButton $s
            })
            $script:FilterButtons[$colField] = $fBtn
            [void]$hdrPanel.Children.Add($fBtn)
            $txtCol.Header = $hdrPanel
        } else {
            $txtCol.Header = $colHeaderText
        }
        $isEditable = ($c.PSObject.Properties['editable'] -and $c.editable -eq $true)
        $txtCol.IsReadOnly = (-not $isEditable)
        $colBinding = New-Object System.Windows.Data.Binding($colField)
        if ($isEditable) {
            $colBinding.UpdateSourceTrigger = [System.Windows.Data.UpdateSourceTrigger]::PropertyChanged
        }
        $txtCol.Binding = $colBinding
        if ($c.PSObject.Properties['sortField'] -and $c.sortField) {
            $txtCol.SortMemberPath = [string]$c.sortField
        }
        if ($c.PSObject.Properties['width'] -and [int]$c.width -gt 0) {
            $txtCol.Width = [int]$c.width
        } else {
            $txtCol.Width = New-Object System.Windows.Controls.DataGridLength(1, [System.Windows.Controls.DataGridLengthUnitType]::Star)
        }
        [void]$mainGrid.Columns.Add($txtCol)
    }

    $script:CurrentTable = $dt
    $script:CurrentTableKeyField = $keyField
    $script:CurrentTableSelectable = $selectable
    $script:CurrentRowsRaw = $rows

    $dt.add_ColumnChanged({ Update-SelectionCounter })
    $mainGrid.ItemsSource = $dt.DefaultView

    $selectionBar.Visibility = if ($selectable) { 'Visible' } else { 'Collapsed' }
    Update-SelectionCounter
}

function Get-ToolParamValues {
    param($Tool)
    $values = @{}
    if (-not $script:ToolControls.ContainsKey($Tool.Id)) { return $values }
    foreach ($kv in $script:ToolControls[$Tool.Id].GetEnumerator()) {
        $ctrl = $kv.Value
        if ($ctrl -is [System.Windows.Controls.CheckBox]) {
            $values[$kv.Key] = [bool]$ctrl.IsChecked
        } elseif ($ctrl -is [System.Windows.Controls.ComboBox]) {
            $sel = $ctrl.SelectedItem
            if ($null -ne $sel -and $sel.PSObject.Properties['Value']) {
                $values[$kv.Key] = [string]$sel.Value
            } elseif ($null -ne $sel) {
                $values[$kv.Key] = [string]$sel
            } else {
                $values[$kv.Key] = ''
            }
        } elseif ($ctrl -is [System.Windows.Controls.TextBox]) {
            if ($ctrl.Tag -eq 'number') {
                $num = 0
                if ([double]::TryParse($ctrl.Text.Replace(',', '.'), [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$num)) {
                    $values[$kv.Key] = $num
                } else {
                    $values[$kv.Key] = 0
                }
            } else {
                $values[$kv.Key] = [string]$ctrl.Text
            }
        }
    }
    return $values
}

function Get-TableRowObject {
    param([System.Data.DataRow]$DataRow)
    $rawIdx = [int]$DataRow['_rowIndex']
    $rawRow = $script:CurrentRowsRaw[$rawIdx]
    $merged = [ordered]@{}
    foreach ($prop in $rawRow.PSObject.Properties) {
        $merged[$prop.Name] = $prop.Value
    }
    foreach ($col in $DataRow.Table.Columns) {
        $cn = $col.ColumnName
        if ($cn -eq '_rowIndex' -or $cn -eq '_rowTone') { continue }
        $merged[$cn] = $DataRow[$cn]
    }
    $keyVal = ''
    if ($script:CurrentTableKeyField -and $merged.Contains($script:CurrentTableKeyField)) {
        $keyVal = [string]$merged[$script:CurrentTableKeyField]
    }
    return [pscustomobject]@{
        key     = $keyVal
        checked = if ($DataRow.Table.Columns.Contains('_checked')) { [bool]$DataRow['_checked'] } else { $false }
        row     = [pscustomobject]$merged
    }
}

function Get-AllTableItems {
    $all = New-Object 'System.Collections.Generic.List[object]'
    if ($null -eq $script:CurrentTable) { return @() }
    foreach ($dr in $script:CurrentTable.Rows) {
        $all.Add((Get-TableRowObject -DataRow $dr))
    }
    return $all.ToArray()
}

function Get-SelectedTableItems {
    $selected = New-Object 'System.Collections.Generic.List[object]'
    if (-not $script:CurrentTableSelectable -or $null -eq $script:CurrentTable) { return @() }
    # Nur aktuell sichtbare (nicht weggefilterte) Zeilen übergeben!
    foreach ($drv in $script:CurrentTable.DefaultView) {
        if ($drv['_checked'] -eq $true) {
            $selected.Add((Get-TableRowObject -DataRow $drv.Row))
        }
    }
    return $selected.ToArray()
}

function Set-ToolParamValues {
    param($Tool, $ParamsObj)
    if ($null -eq $Tool -or $null -eq $ParamsObj) { return }
    if (-not $script:ToolControls.ContainsKey($Tool.Id)) { return }
    $ctrlMap = $script:ToolControls[$Tool.Id]
    foreach ($prop in $ParamsObj.PSObject.Properties) {
        $k = [string]$prop.Name
        if (-not $ctrlMap.ContainsKey($k)) { continue }
        $ctrl = $ctrlMap[$k]
        $val = $prop.Value
        if ($ctrl -is [System.Windows.Controls.CheckBox]) {
            $ctrl.IsChecked = [bool]$val
        } elseif ($ctrl -is [System.Windows.Controls.ComboBox]) {
            $want = [string]$val
            for ($i = 0; $i -lt $ctrl.Items.Count; $i++) {
                $it = $ctrl.Items[$i]
                if ($null -ne $it -and $it.PSObject.Properties['Value'] -and [string]::Equals([string]$it.Value, $want, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $ctrl.SelectedIndex = $i; break
                } elseif ([string]::Equals([string]$it, $want, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $ctrl.SelectedIndex = $i; break
                }
            }
        } elseif ($ctrl -is [System.Windows.Controls.TextBox]) {
            $ctrl.Text = [string]$val
        }
    }
}

function Invoke-ToolAction {
    param(
        $Tool,
        [string]$Action,
        [string]$ConfirmText = '',
        [object[]]$OverrideSelectedItems = $null,
        [object[]]$JobItems = $null
    )
    if ($null -ne $script:Runner -and $script:Runner.IsRunning) {
        Write-AppLog 'Es läuft bereits eine Aktion.' 'warn'
        return
    }
    if (-not [System.IO.File]::Exists($Tool.ScriptPath)) {
        Write-AppLog "Modul-Skript fehlt: $($Tool.ScriptPath)" 'error'
        return
    }

    $workingDir = $txtWorkingDir.Text.Trim()
    if (-not [System.IO.Directory]::Exists($workingDir)) {
        [System.Windows.MessageBox]::Show("Der angegebene Ordner existiert nicht:`n$workingDir", 'ctools', 'OK', 'Warning') | Out-Null
        return
    }
    $script:WorkingDir = $workingDir

    if (-not [string]::IsNullOrWhiteSpace($ConfirmText)) {
        $ans = [System.Windows.MessageBox]::Show($ConfirmText, "ctools – $($Tool.Title)", 'YesNo', 'Question')
        if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { return }
    }

    # Eventuell noch offene Zell-Eingabe im DataGrid vor dem Auslesen abschließen
    try {
        [void]$mainGrid.CommitEdit([System.Windows.Controls.DataGridEditingUnit]::Cell, $true)
        [void]$mainGrid.CommitEdit([System.Windows.Controls.DataGridEditingUnit]::Row, $true)
    } catch {}

    $selToSend = if ($null -ne $OverrideSelectedItems) { @($OverrideSelectedItems) } else { @(Get-SelectedTableItems) }

    $ctxObj = [ordered]@{
        action        = $Action
        workingDir    = $workingDir
        toolDir       = $Tool.ToolDir
        params        = (Get-ToolParamValues -Tool $Tool)
        settings      = (Get-EffectiveModuleSettings -Tool $Tool)
        selectedItems = $selToSend
        allItems      = @(Get-AllTableItems)
        jobItems      = if ($null -ne $JobItems) { @($JobItems) } else { @() }
    }

    $tmpFile = Join-Path ([System.IO.Path]::GetTempPath()) ("ctools_ctx_" + [Guid]::NewGuid().ToString('N') + '.json')
    [System.IO.File]::WriteAllText($tmpFile, ($ctxObj | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))

    $script:RunnerContextFile = $tmpFile
    $script:RunnerNeedsRefresh = $false
    $mainProgress.IsIndeterminate = $true
    $mainProgress.Value = 0
    $txtStatus.Text = "$($Tool.Title): $Action läuft…"
    Set-BusyState $true

    $argStr = '-NoProfile -ExecutionPolicy Bypass -STA -File "' + $Tool.ScriptPath + '" -ContextFile "' + $tmpFile + '"'
    $script:Runner = New-Object Ctools.ProcessRunner
    $script:Runner.Start($script:PowerShellExe, $argStr, $Tool.ToolDir)
    $script:PollTimer.Start()
}

function Process-ToolEventLine {
    param([string]$Line)
    if ([string]::IsNullOrWhiteSpace($Line)) { return }
    $trimmed = $Line.Trim()
    if (-not $trimmed.StartsWith('{')) {
        Write-AppLog $trimmed 'info'
        return
    }
    try {
        $ev = $trimmed | ConvertFrom-Json
    } catch {
        Write-AppLog $trimmed 'info'
        return
    }

    switch ([string]$ev.type) {
        'stats' {
            Render-Stats -Items @($ev.items)
        }
        'table' {
            Render-Table -EventObj $ev
        }
        'progress' {
            $pct = if ($ev.PSObject.Properties['percent']) { [int]$ev.percent } else { -1 }
            if ($pct -lt 0) {
                $mainProgress.IsIndeterminate = $true
                $txtProgressPct.Text = '…'
            } else {
                $clamped = [Math]::Max(0, [Math]::Min(100, $pct))
                $mainProgress.IsIndeterminate = $false
                $mainProgress.Value = $clamped
                $txtProgressPct.Text = "$clamped %"
            }
            if ($ev.PSObject.Properties['text'] -and $ev.text) {
                $txtStatus.Text = [string]$ev.text
            }
        }
        'log' {
            $lvl = if ($ev.PSObject.Properties['level']) { [string]$ev.level } else { 'info' }
            Write-AppLog ([string]$ev.text) $lvl
        }
        'message' {
            $lvl = if ($ev.PSObject.Properties['level']) { [string]$ev.level } else { 'info' }
            $title = if ($ev.PSObject.Properties['title'] -and $ev.title) { [string]$ev.title } else { 'ctools' }
            $icon = switch ($lvl) {
                'warn'  { [System.Windows.MessageBoxImage]::Warning }
                'error' { [System.Windows.MessageBoxImage]::Error }
                default { [System.Windows.MessageBoxImage]::Information }
            }
            [System.Windows.MessageBox]::Show([string]$ev.text, $title, 'OK', $icon) | Out-Null
        }
        'refresh' {
            $script:RunnerNeedsRefresh = $true
        }
    }
}

# --- Timer zum Auslesen des laufenden Modul-Prozesses ---
$script:PollTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:PollTimer.Interval = [TimeSpan]::FromMilliseconds(75)
$script:PollTimer.add_Tick({
    if ($null -eq $script:Runner) {
        $script:PollTimer.Stop()
        return
    }
    $line = $null
    $count = 0
    while ($count -lt 40 -and $script:Runner.TryDequeueStdout([ref]$line)) {
        Process-ToolEventLine -Line $line
        $count++
    }
    while ($script:Runner.TryDequeueStderr([ref]$line)) {
        if (-not [string]::IsNullOrWhiteSpace($line)) {
            Write-AppLog $line 'error'
        }
    }

    if (-not $script:Runner.IsRunning) {
        # Restliche Ausgaben abholen
        while ($script:Runner.TryDequeueStdout([ref]$line)) { Process-ToolEventLine -Line $line }
        while ($script:Runner.TryDequeueStderr([ref]$line)) {
            if (-not [string]::IsNullOrWhiteSpace($line)) { Write-AppLog $line 'error' }
        }
        $exitCode = $script:Runner.ExitCode
        $script:Runner.Dispose()
        $script:Runner = $null
        $script:PollTimer.Stop()

        if ($script:RunnerContextFile -and [System.IO.File]::Exists($script:RunnerContextFile)) {
            Remove-Item -LiteralPath $script:RunnerContextFile -Force -ErrorAction SilentlyContinue
            $script:RunnerContextFile = $null
        }

        Set-BusyState $false
        if ($exitCode -eq 0) {
            $mainProgress.Value = 100
            $txtProgressPct.Text = '100 %'
            if ($txtStatus.Text.EndsWith('läuft…')) { $txtStatus.Text = 'Fertig.' }
        } else {
            $mainProgress.Value = 0
            $txtProgressPct.Text = ''
            $txtStatus.Text = "Beendet mit Fehler (ExitCode $exitCode)."
            Write-AppLog "Modul beendet mit ExitCode $exitCode." 'error'
        }

        if ($script:RunnerNeedsRefresh -and $null -ne $script:ActiveTool -and $script:ActiveTool.OnActivateAction) {
            $script:RunnerNeedsRefresh = $false
            Update-WorkingDirBadge -DirPath $script:WorkingDir
            if ($treeSidebar.Visibility -eq 'Visible') {
                Refresh-FolderTreePath -TargetPath $script:WorkingDir
            }
            Invoke-ToolAction -Tool $script:ActiveTool -Action $script:ActiveTool.OnActivateAction
        }
    }
})

# --- Ribbon dynamisch aus tool.json aufbauen ---
function Build-RibbonForTool {
    param($Tool)
    $bc = New-Object System.Windows.Media.BrushConverter
    $tab = New-Object System.Windows.Controls.TabItem
    $tab.Header = $Tool.Title
    $tab.Tag = $Tool
    $tab.Padding = New-Object System.Windows.Thickness(14, 6, 14, 6)
    $tab.FontSize = 13

    $paramMap = @{}
    $btnList = New-Object 'System.Collections.Generic.List[object]'
    $script:ToolControls[$Tool.Id] = $paramMap
    $script:ToolButtons[$Tool.Id] = $btnList

    $ribbonBar = New-Object System.Windows.Controls.WrapPanel
    $ribbonBar.Margin = New-Object System.Windows.Thickness(6, 6, 6, 4)
    $ribbonBar.Orientation = 'Horizontal'

    # Harmonische Pastell-Palette zur klaren optischen Trennung der Ribbon-Gruppen
    $pastelPalette = @(
        @{ Bg = '#EFF6FF'; Border = '#BFDBFE'; Title = '#2563EB' } # Zartes Blau
        @{ Bg = '#ECFDF5'; Border = '#A7F3D0'; Title = '#047857' } # Zartes Mint
        @{ Bg = '#FFFBEB'; Border = '#FDE68A'; Title = '#B45309' } # Zartes Pfirsich/Amber
        @{ Bg = '#F5F3FF'; Border = '#DDD6FE'; Title = '#6D28D9' } # Zartes Lavendel
        @{ Bg = '#FDF2F8'; Border = '#FBCFE8'; Title = '#BE185D' } # Zartes Rosé
    )
    $grpIndex = 0

    foreach ($grp in $Tool.Ribbon) {
        $pal = $pastelPalette[$grpIndex % $pastelPalette.Count]
        $grpIndex++

        $grpBorder = New-Object System.Windows.Controls.Border
        $grpBorder.Background = $bc.ConvertFromString($pal.Bg)
        $grpBorder.BorderBrush = $bc.ConvertFromString($pal.Border)
        $grpBorder.BorderThickness = New-Object System.Windows.Thickness(1)
        $grpBorder.CornerRadius = New-Object System.Windows.CornerRadius(6)
        $grpBorder.Padding = New-Object System.Windows.Thickness(8, 5, 8, 4)
        $grpBorder.Margin = New-Object System.Windows.Thickness(0, 0, 8, 4)

        $grpDock = New-Object System.Windows.Controls.DockPanel
        $grpTitle = New-Object System.Windows.Controls.TextBlock
        $grpTitle.Text = [string]$grp.group
        $grpTitle.FontSize = 10.5
        $grpTitle.FontWeight = 'SemiBold'
        $grpTitle.Foreground = $bc.ConvertFromString($pal.Title)
        $grpTitle.HorizontalAlignment = 'Center'
        $grpTitle.Margin = New-Object System.Windows.Thickness(0, 4, 0, 0)
        [System.Windows.Controls.DockPanel]::SetDock($grpTitle, 'Bottom')
        [void]$grpDock.Children.Add($grpTitle)

        $ctrlPanel = New-Object System.Windows.Controls.StackPanel
        $ctrlPanel.Orientation = 'Horizontal'
        $ctrlPanel.VerticalAlignment = 'Center'

        foreach ($ctrlDef in @($grp.controls)) {
            $type = [string]$ctrlDef.type
            switch ($type) {
                'button' {
                    $btn = New-Object System.Windows.Controls.Button
                    $btn.Content = [string]$ctrlDef.label
                    $btn.Style = $window.FindResource('RibbonBtnBase')
                    if ($ctrlDef.PSObject.Properties['tooltip'] -and $ctrlDef.tooltip) {
                        $btn.ToolTip = [string]$ctrlDef.tooltip
                    }
                    $styleName = if ($ctrlDef.PSObject.Properties['style']) { [string]$ctrlDef.style } else { 'default' }
                    switch ($styleName) {
                        'primary' {
                            $btn.Background = $bc.ConvertFromString('#2563EB')
                            $btn.Foreground = $bc.ConvertFromString('#FFFFFF')
                            $btn.BorderBrush = $bc.ConvertFromString('#1D4ED8')
                        }
                        'accent' {
                            $btn.Background = $bc.ConvertFromString('#0D9488')
                            $btn.Foreground = $bc.ConvertFromString('#FFFFFF')
                            $btn.BorderBrush = $bc.ConvertFromString('#0F766E')
                        }
                        'danger' {
                            $btn.Background = $bc.ConvertFromString('#DC2626')
                            $btn.Foreground = $bc.ConvertFromString('#FFFFFF')
                            $btn.BorderBrush = $bc.ConvertFromString('#B91C1C')
                        }
                    }
                    if ($ctrlDef.PSObject.Properties['requiresSelection'] -and $ctrlDef.requiresSelection -eq $true) {
                        $btn.IsEnabled = $false
                    }

                    $capturedTool = $Tool
                    $capturedAction = [string]$ctrlDef.action
                    $capturedConfirm = if ($ctrlDef.PSObject.Properties['confirm']) { [string]$ctrlDef.confirm } else { '' }
                    $btn.Tag = [pscustomobject]@{ Tool = $capturedTool; Action = $capturedAction; Confirm = $capturedConfirm }
                    $btn.add_Click({
                        param($s, $e)
                        Invoke-ToolAction -Tool $s.Tag.Tool -Action $s.Tag.Action -ConfirmText $s.Tag.Confirm
                    })

                    [void]$btnList.Add([pscustomobject]@{ Button = $btn; Def = $ctrlDef })
                    [void]$ctrlPanel.Children.Add($btn)
                }
                'number' {
                    $wrap = New-Object System.Windows.Controls.StackPanel
                    $wrap.Orientation = 'Horizontal'
                    $wrap.VerticalAlignment = 'Center'
                    $wrap.Margin = New-Object System.Windows.Thickness(4, 2, 6, 2)
                    if ($ctrlDef.PSObject.Properties['label'] -and $ctrlDef.label) {
                        $lbl = New-Object System.Windows.Controls.TextBlock
                        $lbl.Text = [string]$ctrlDef.label
                        $lbl.VerticalAlignment = 'Center'
                        $lbl.Margin = New-Object System.Windows.Thickness(0, 0, 5, 0)
                        $lbl.FontSize = 12
                        [void]$wrap.Children.Add($lbl)
                    }
                    $tb = New-Object System.Windows.Controls.TextBox
                    $tb.Tag = 'number'
                    $tb.Text = if ($ctrlDef.PSObject.Properties['default']) { [string]$ctrlDef.default } else { '100' }
                    $tb.Width = if ($ctrlDef.PSObject.Properties['width']) { [int]$ctrlDef.width } else { 70 }
                    $tb.Height = 28
                    $tb.VerticalContentAlignment = 'Center'
                    $tb.Padding = New-Object System.Windows.Thickness(5, 0, 5, 0)
                    [void]$wrap.Children.Add($tb)
                    $paramMap[[string]$ctrlDef.id] = $tb
                    [void]$ctrlPanel.Children.Add($wrap)
                }
                'text' {
                    $wrap = New-Object System.Windows.Controls.StackPanel
                    $wrap.Orientation = 'Horizontal'
                    $wrap.VerticalAlignment = 'Center'
                    $wrap.Margin = New-Object System.Windows.Thickness(4, 2, 6, 2)
                    if ($ctrlDef.PSObject.Properties['label'] -and $ctrlDef.label) {
                        $lbl = New-Object System.Windows.Controls.TextBlock
                        $lbl.Text = [string]$ctrlDef.label
                        $lbl.VerticalAlignment = 'Center'
                        $lbl.Margin = New-Object System.Windows.Thickness(0, 0, 5, 0)
                        $lbl.FontSize = 12
                        [void]$wrap.Children.Add($lbl)
                    }
                    $tb = New-Object System.Windows.Controls.TextBox
                    $tb.Tag = 'text'
                    $tb.Text = if ($ctrlDef.PSObject.Properties['default']) { [string]$ctrlDef.default } else { '' }
                    $tb.Width = if ($ctrlDef.PSObject.Properties['width']) { [int]$ctrlDef.width } else { 140 }
                    $tb.Height = 28
                    $tb.VerticalContentAlignment = 'Center'
                    $tb.Padding = New-Object System.Windows.Thickness(5, 0, 5, 0)
                    [void]$wrap.Children.Add($tb)
                    $paramMap[[string]$ctrlDef.id] = $tb
                    [void]$ctrlPanel.Children.Add($wrap)
                }
                'folder' {
                    $wrap = New-Object System.Windows.Controls.StackPanel
                    $wrap.Orientation = 'Horizontal'
                    $wrap.VerticalAlignment = 'Center'
                    $wrap.Margin = New-Object System.Windows.Thickness(4, 2, 6, 2)
                    if ($ctrlDef.PSObject.Properties['label'] -and $ctrlDef.label) {
                        $lbl = New-Object System.Windows.Controls.TextBlock
                        $lbl.Text = [string]$ctrlDef.label
                        $lbl.VerticalAlignment = 'Center'
                        $lbl.Margin = New-Object System.Windows.Thickness(0, 0, 5, 0)
                        $lbl.FontSize = 12
                        [void]$wrap.Children.Add($lbl)
                    }
                    $tb = New-Object System.Windows.Controls.TextBox
                    $tb.Tag = 'folder'
                    $defVal = if ($ctrlDef.PSObject.Properties['default']) { [string]$ctrlDef.default } else { '{workingDir}' }
                    if ($defVal -eq '{workingDir}') {
                        $tb.Text = $script:WorkingDir
                        [void]$script:AutoSyncFolderBoxes.Add($tb)
                    } else {
                        $tb.Text = $defVal
                    }
                    $tb.Width = if ($ctrlDef.PSObject.Properties['width']) { [int]$ctrlDef.width } else { 210 }
                    $tb.Height = 28
                    $tb.VerticalContentAlignment = 'Center'
                    $tb.Padding = New-Object System.Windows.Thickness(5, 0, 5, 0)
                    [void]$wrap.Children.Add($tb)

                    $pickBtn = New-Object System.Windows.Controls.Button
                    $pickBtn.Content = '…'
                    $pickBtn.Style = $window.FindResource('HeaderBtn')
                    $pickBtn.Width = 30
                    $pickBtn.Height = 28
                    $pickBtn.Padding = New-Object System.Windows.Thickness(0)
                    $pickBtn.Margin = New-Object System.Windows.Thickness(3, 0, 0, 0)
                    $pickBtn.ToolTip = 'Zielordner auswählen'
                    $pickBtn.Tag = $tb
                    $pickBtn.add_Click({
                        param($s, $e)
                        $targetBox = $s.Tag
                        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
                        $dlg.Description = 'Zielordner auswählen'
                        if ([System.IO.Directory]::Exists($targetBox.Text.Trim())) {
                            $dlg.SelectedPath = $targetBox.Text.Trim()
                        } elseif ([System.IO.Directory]::Exists($txtWorkingDir.Text.Trim())) {
                            $dlg.SelectedPath = $txtWorkingDir.Text.Trim()
                        }
                        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                            $targetBox.Text = $dlg.SelectedPath
                        }
                    })
                    [void]$wrap.Children.Add($pickBtn)
                    $paramMap[[string]$ctrlDef.id] = $tb
                    [void]$ctrlPanel.Children.Add($wrap)
                }
                'file' {
                    $wrap = New-Object System.Windows.Controls.StackPanel
                    $wrap.Orientation = 'Horizontal'
                    $wrap.VerticalAlignment = 'Center'
                    $wrap.Margin = New-Object System.Windows.Thickness(4, 2, 6, 2)
                    if ($ctrlDef.PSObject.Properties['label'] -and $ctrlDef.label) {
                        $lbl = New-Object System.Windows.Controls.TextBlock
                        $lbl.Text = [string]$ctrlDef.label
                        $lbl.VerticalAlignment = 'Center'
                        $lbl.Margin = New-Object System.Windows.Thickness(0, 0, 5, 0)
                        $lbl.FontSize = 12
                        [void]$wrap.Children.Add($lbl)
                    }
                    $tb = New-Object System.Windows.Controls.TextBox
                    $tb.Tag = 'file'
                    $tb.Text = if ($ctrlDef.PSObject.Properties['default'] -and $ctrlDef.default) { [string]$ctrlDef.default } else { '' }
                    $tb.Width = if ($ctrlDef.PSObject.Properties['width']) { [int]$ctrlDef.width } else { 175 }
                    $tb.Height = 28
                    $tb.VerticalContentAlignment = 'Center'
                    $tb.Padding = New-Object System.Windows.Thickness(5, 0, 5, 0)
                    if ($ctrlDef.PSObject.Properties['tooltip'] -and $ctrlDef.tooltip) { $tb.ToolTip = [string]$ctrlDef.tooltip }
                    [void]$wrap.Children.Add($tb)

                    $fileFilter = if ($ctrlDef.PSObject.Properties['filter'] -and $ctrlDef.filter) { [string]$ctrlDef.filter } else { 'Alle Dateien (*.*)|*.*' }
                    $pickBtn = New-Object System.Windows.Controls.Button
                    $pickBtn.Content = '…'
                    $pickBtn.Style = $window.FindResource('HeaderBtn')
                    $pickBtn.Width = 28
                    $pickBtn.Height = 28
                    $pickBtn.Padding = New-Object System.Windows.Thickness(0)
                    $pickBtn.Margin = New-Object System.Windows.Thickness(3, 0, 0, 0)
                    $pickBtn.ToolTip = 'Datei auswählen'
                    $pickBtn.Tag = [pscustomobject]@{ Box = $tb; Filter = $fileFilter }
                    $pickBtn.add_Click({
                        param($s, $e)
                        $st = $s.Tag
                        $dlg = New-Object System.Windows.Forms.OpenFileDialog
                        $dlg.Title = 'Datei auswählen'
                        $dlg.Filter = $st.Filter
                        $cur = $st.Box.Text.Trim()
                        if ($cur -and [System.IO.File]::Exists($cur)) {
                            $dlg.InitialDirectory = [System.IO.Path]::GetDirectoryName($cur)
                            $dlg.FileName = [System.IO.Path]::GetFileName($cur)
                        } elseif ([System.IO.Directory]::Exists($txtWorkingDir.Text.Trim())) {
                            $dlg.InitialDirectory = $txtWorkingDir.Text.Trim()
                        }
                        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                            $st.Box.Text = $dlg.FileName
                        }
                    })
                    [void]$wrap.Children.Add($pickBtn)

                    $clrBtn = New-Object System.Windows.Controls.Button
                    $clrBtn.Content = '✕'
                    $clrBtn.Style = $window.FindResource('HeaderBtn')
                    $clrBtn.Width = 24
                    $clrBtn.Height = 28
                    $clrBtn.Padding = New-Object System.Windows.Thickness(0)
                    $clrBtn.Margin = New-Object System.Windows.Thickness(2, 0, 0, 0)
                    $clrBtn.ToolTip = 'Feld leeren'
                    $clrBtn.Tag = $tb
                    $clrBtn.add_Click({ param($s, $e) $s.Tag.Text = '' })
                    [void]$wrap.Children.Add($clrBtn)

                    $paramMap[[string]$ctrlDef.id] = $tb
                    [void]$ctrlPanel.Children.Add($wrap)
                }
                'select' {
                    $wrap = New-Object System.Windows.Controls.StackPanel
                    $wrap.Orientation = 'Horizontal'
                    $wrap.VerticalAlignment = 'Center'
                    $wrap.Margin = New-Object System.Windows.Thickness(4, 2, 6, 2)
                    if ($ctrlDef.PSObject.Properties['label'] -and $ctrlDef.label) {
                        $lbl = New-Object System.Windows.Controls.TextBlock
                        $lbl.Text = [string]$ctrlDef.label
                        $lbl.VerticalAlignment = 'Center'
                        $lbl.Margin = New-Object System.Windows.Thickness(0, 0, 5, 0)
                        $lbl.FontSize = 12
                        [void]$wrap.Children.Add($lbl)
                    }
                    $cb = New-Object System.Windows.Controls.ComboBox
                    $cb.Width = if ($ctrlDef.PSObject.Properties['width']) { [int]$ctrlDef.width } else { 200 }
                    $cb.Height = 28
                    $cb.VerticalContentAlignment = 'Center'
                    $cb.DisplayMemberPath = 'Label'

                    $items = New-Object 'System.Collections.Generic.List[object]'
                    if ($ctrlDef.PSObject.Properties['optionsFrom'] -and ([string]$ctrlDef.optionsFrom).StartsWith('files:')) {
                        $pattern = ([string]$ctrlDef.optionsFrom).Substring(6)
                        $fullPattern = Join-Path $Tool.ToolDir $pattern
                        $searchDir = Split-Path $fullPattern -Parent
                        $filter = Split-Path $fullPattern -Leaf
                        if ([System.IO.Directory]::Exists($searchDir)) {
                            foreach ($f in (Get-ChildItem -LiteralPath $searchDir -Filter $filter -File | Sort-Object Name)) {
                                $label = switch -Regex ($f.Name) {
                                    '^ISOcoated_v2_300_eci\.icc$' { 'ISO Coated v2 300% (★ print24 Bilderdruck)'; break }
                                    '^ISOcoated_v2_eci\.icc$'     { 'ISO Coated v2 (★ print24 Bilderdruck)'; break }
                                    default { [System.IO.Path]::GetFileNameWithoutExtension($f.Name) }
                                }
                                $items.Add([pscustomobject]@{ Value = $f.Name; Label = $label })
                            }
                        }
                    } elseif ($ctrlDef.PSObject.Properties['options']) {
                        foreach ($opt in @($ctrlDef.options)) {
                            $items.Add([pscustomobject]@{ Value = [string]$opt.value; Label = [string]$opt.label })
                        }
                    }
                    foreach ($it in $items) { [void]$cb.Items.Add($it) }
                    if ($cb.Items.Count -gt 0) { $cb.SelectedIndex = 0 }
                    [void]$wrap.Children.Add($cb)
                    $paramMap[[string]$ctrlDef.id] = $cb
                    [void]$ctrlPanel.Children.Add($wrap)
                }
                'checkbox' {
                    $chk = New-Object System.Windows.Controls.CheckBox
                    $chk.Content = [string]$ctrlDef.label
                    $chk.IsChecked = ($ctrlDef.PSObject.Properties['default'] -and $ctrlDef.default -eq $true)
                    $chk.VerticalAlignment = 'Center'
                    $chk.Margin = New-Object System.Windows.Thickness(6, 2, 8, 2)
                    $chk.FontSize = 12
                    $paramMap[[string]$ctrlDef.id] = $chk
                    [void]$ctrlPanel.Children.Add($chk)
                }
            }
        }

        [void]$grpDock.Children.Add($ctrlPanel)
        $grpBorder.Child = $grpDock
        [void]$ribbonBar.Children.Add($grpBorder)
    }

    $tab.Content = $ribbonBar
    return $tab
}

foreach ($tool in $script:Tools) {
    [void]$ribbonTabs.Items.Add((Build-RibbonForTool -Tool $tool))
}

# --- Git-Update-Logik ---
function Invoke-UpdateCheck {
    param([switch]$Silent)
    if (-not (Get-Command 'git' -ErrorAction SilentlyContinue)) {
        if (-not $Silent) {
            [System.Windows.MessageBox]::Show('Git ist auf diesem Rechner nicht installiert. Für automatische Updates bitte Git installieren.', 'ctools – Update', 'OK', 'Warning') | Out-Null
        }
        return
    }
    if (-not [System.IO.Directory]::Exists((Join-Path $script:AppRoot '.git'))) {
        if (-not $Silent) {
            [System.Windows.MessageBox]::Show("Dieser ctools-Ordner ist noch kein Git-Repository:`n$($script:AppRoot)`n`nSobald ctools per 'git clone' eingerichtet ist, holt dieser Button automatisch alle Updates.", 'ctools – Update', 'OK', 'Information') | Out-Null
        }
        return
    }

    $upstream = Invoke-GitSync 'rev-parse --abbrev-ref --symbolic-full-name @{u}'
    if ($upstream.ExitCode -ne 0) {
        if (-not $Silent) {
            [System.Windows.MessageBox]::Show('Kein Git-Remote/Upstream-Branch konfiguriert (z. B. origin/main).', 'ctools – Update', 'OK', 'Information') | Out-Null
        }
        return
    }

    if (-not $Silent) { Write-AppLog 'Prüfe Git-Repository auf Updates…' 'info' }
    $fetch = Invoke-GitSync 'fetch --quiet'
    if ($fetch.ExitCode -ne 0) {
        if (-not $Silent) {
            if ($fetch.Stderr -match 'Permission denied|cannot open|Unable to create') {
                [System.Windows.MessageBox]::Show("Dieses Benutzerkonto hat nur Leserechte auf den ctools-Ordner ($($script:AppRoot)).`n`nUpdates werden direkt über das Entwickler-/Admin-Konto eingespielt und sind hier danach automatisch aktiv.", 'ctools – Update', 'OK', 'Information') | Out-Null
            } else {
                [System.Windows.MessageBox]::Show("Git-Fetch fehlgeschlagen:`n$($fetch.Stderr)", 'ctools – Update', 'OK', 'Warning') | Out-Null
            }
        }
        return
    }

    $countRes = Invoke-GitSync 'rev-list --count HEAD..@{u}'
    $behind = 0
    [void][int]::TryParse($countRes.Stdout, [ref]$behind)

    if ($behind -le 0) {
        $btnUpdate.Content = 'Aktuell ✓'
        if (-not $Silent) {
            Write-AppLog "ctools ist auf dem neuesten Stand ($($script:VersionInfo.Display))." 'ok'
            [System.Windows.MessageBox]::Show("ctools ist aktuell ($($script:VersionInfo.Display)).", 'ctools – Update', 'OK', 'Information') | Out-Null
        }
        return
    }

    $bc = New-Object System.Windows.Media.BrushConverter
    $btnUpdate.Content = "Update verfügbar ($behind)"
    $btnUpdate.Background = $bc.ConvertFromString('#16A34A')
    $btnUpdate.BorderBrush = $bc.ConvertFromString('#15803D')

    if ($Silent) {
        Write-AppLog "$behind neue(s) Update(s) im Git-Repository verfügbar. Klicke oben rechts auf 'Update verfügbar'." 'ok'
        return
    }

    $logRes = Invoke-GitSync 'log --oneline -n 10 HEAD..@{u}'
    $msg = "Es sind $behind neue Änderungen verfügbar:`n`n$($logRes.Stdout)`n`nJetzt aktualisieren (git pull --ff-only) und ctools neu starten?"
    $ans = [System.Windows.MessageBox]::Show($msg, 'ctools – Update verfügbar', 'YesNo', 'Question')
    if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { return }

    $pull = Invoke-GitSync 'pull --ff-only'
    if ($pull.ExitCode -ne 0) {
        [System.Windows.MessageBox]::Show("Update konnte nicht automatisch eingespielt werden:`n$($pull.Stderr)", 'ctools – Update fehlgeschlagen', 'OK', 'Error') | Out-Null
        return
    }

    Write-AppLog 'Update erfolgreich! Starte ctools neu…' 'ok'
    $argsList = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + (Join-Path $script:AppRoot 'ctools.ps1') + '" "' + $txtWorkingDir.Text.Trim() + '"'
    Start-Process -FilePath $script:PowerShellExe -ArgumentList $argsList
    $window.Close()
}

# --- UI-Events ---
$ribbonTabs.add_SelectionChanged({
    param($sender, $e)
    # WPF-Bubbling abfangen: ComboBox-SelectionChanged im Ribbon-Inhalt darf keinen Tab-Wechsel auslösen!
    if ($e.OriginalSource -ne $ribbonTabs) { return }
    if ($script:SuppressTabActivate) { return }
    if ($ribbonTabs.SelectedItem -is [System.Windows.Controls.TabItem]) {
        $tool = $ribbonTabs.SelectedItem.Tag
        if ($null -eq $tool -or $tool -eq $script:ActiveTool) { return }
        $script:ActiveTool = $tool
        $txtToolHint.Text = $tool.Description
        $statsPanel.Children.Clear()
        $detailCard.Visibility = 'Collapsed'
        $selectedFolderCard.Visibility = 'Collapsed'
        $script:SelectedFolderPath = ''
        $previewCard.Visibility = 'Collapsed'
        $imgPreview.Source = $null
        Set-StatsSidebarVisible -Visible $false
        $mainGrid.Columns.Clear()
        $mainGrid.ItemsSource = $null
        $selectionBar.Visibility = 'Collapsed'
        if ($tool.OnActivateAction) {
            Invoke-ToolAction -Tool $tool -Action $tool.OnActivateAction
        }
    }
})

function Sync-WorkingDirFolderControls {
    param([string]$OldDir, [string]$NewDir)
    foreach ($tb in $script:AutoSyncFolderBoxes) {
        $cur = $tb.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($cur) -or [string]::Equals($cur, $OldDir, [System.StringComparison]::OrdinalIgnoreCase)) {
            $tb.Text = $NewDir
        }
    }
}

function Update-WorkingDirBadge {
    param([string]$DirPath)
    $bc = New-Object System.Windows.Media.BrushConverter
    $state = 'local'
    try {
        if (-not [string]::IsNullOrWhiteSpace($DirPath) -and [System.IO.Directory]::Exists($DirPath)) {
            $cur = [System.IO.Path]::GetFullPath($DirPath).TrimEnd('\')
            $isDirect = $true
            while (-not [string]::IsNullOrWhiteSpace($cur) -and $cur.Length -gt 3) {
                $attr = [System.IO.File]::GetAttributes($cur)
                if (($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    $state = if ($isDirect) { 'junction' } else { 'inside_junction' }
                    break
                }
                $isDirect = $false
                $parent = [System.IO.Path]::GetDirectoryName($cur)
                if (-not $parent -or $parent -eq $cur) { break }
                $cur = $parent
            }
        }
    } catch {}

    switch ($state) {
        'junction' {
            $folderStateBorder.Background = $bc.ConvertFromString('#D97706')
            $txtFolderState.Text = '🔗 AUSGELAGERT'
            $txtFolderState.Foreground = $bc.ConvertFromString('#FFFBEB')
            $txtWorkingDir.BorderBrush = $bc.ConvertFromString('#F59E0B')

            $statusFolderBorder.Background = $bc.ConvertFromString('#FEF3C7')
            $statusFolderBorder.BorderBrush = $bc.ConvertFromString('#F59E0B')
            $txtStatusFolder.Text = '🔗 Ausgelagerter Ordner (Junction → große Platte)'
            $txtStatusFolder.Foreground = $bc.ConvertFromString('#92400E')
        }
        'inside_junction' {
            $folderStateBorder.Background = $bc.ConvertFromString('#B45309')
            $txtFolderState.Text = '🔗 IN AUSGELAGERTEM ORDNER'
            $txtFolderState.Foreground = $bc.ConvertFromString('#FFFBEB')
            $txtWorkingDir.BorderBrush = $bc.ConvertFromString('#F59E0B')

            $statusFolderBorder.Background = $bc.ConvertFromString('#FEF3C7')
            $statusFolderBorder.BorderBrush = $bc.ConvertFromString('#F59E0B')
            $txtStatusFolder.Text = '🔗 Unterordner eines ausgelagerten Ordners (große Platte)'
            $txtStatusFolder.Foreground = $bc.ConvertFromString('#92400E')
        }
        default {
            $folderStateBorder.Background = $bc.ConvertFromString('#065F46')
            $txtFolderState.Text = 'LOKAL'
            $txtFolderState.Foreground = $bc.ConvertFromString('#ECFDF5')
            $txtWorkingDir.BorderBrush = $bc.ConvertFromString('#475569')

            $statusFolderBorder.Background = $bc.ConvertFromString('#DCFCE7')
            $statusFolderBorder.BorderBrush = $bc.ConvertFromString('#86EFAC')
            $txtStatusFolder.Text = 'Lokaler Ordner (nicht ausgelagert)'
            $txtStatusFolder.Foreground = $bc.ConvertFromString('#166534')
        }
    }
}

# --- Ordnerbaum links (Virtualisiert, Lazy-Loading via .NET EnumerateDirectories, 1 zentraler Handler) ---
$script:SuppressTreeSelection = $false
$_treeBc = New-Object System.Windows.Media.BrushConverter
$script:TreeBrushQuick    = $_treeBc.ConvertFromString('#1D4ED8'); $script:TreeBrushQuick.Freeze()
$script:TreeBrushJunction = $_treeBc.ConvertFromString('#B45309'); $script:TreeBrushJunction.Freeze()
$script:TreeBrushNormal   = $_treeBc.ConvertFromString('#1E293B'); $script:TreeBrushNormal.Freeze()
$script:TreeNodePadding   = New-Object System.Windows.Thickness(2, 2, 4, 2)

function New-FolderTreeNode {
    param(
        [string]$Path,
        [string]$DisplayName = '',
        [switch]$IsQuickAccess,
        [object]$IsJunctionHint = $null
    )
    $item = New-Object System.Windows.Controls.TreeViewItem
    $item.Tag = $Path
    $item.Padding = $script:TreeNodePadding

    $isJunction = $false
    if ($null -ne $IsJunctionHint) {
        $isJunction = [bool]$IsJunctionHint
    } else {
        try {
            if ([System.IO.Directory]::Exists($Path)) {
                $attr = [System.IO.File]::GetAttributes($Path)
                $isJunction = (($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
            }
        } catch {}
    }

    $label = if (-not [string]::IsNullOrWhiteSpace($DisplayName)) { $DisplayName } else {
        $leaf = [System.IO.Path]::GetFileName($Path.TrimEnd('\'))
        if ([string]::IsNullOrWhiteSpace($leaf)) { $Path } else { $leaf }
    }

    $tb = New-Object System.Windows.Controls.TextBlock
    if ($IsQuickAccess) {
        $tb.Text = "★ $label"
        $tb.FontWeight = 'SemiBold'
        $tb.Foreground = $script:TreeBrushQuick
    } elseif ($isJunction) {
        $tb.Text = "🔗 $label"
        $tb.FontWeight = 'SemiBold'
        $tb.Foreground = $script:TreeBrushJunction
        $item.ToolTip = "Ausgelagerter Ordner (Junction): $Path"
    } else {
        $tb.Text = "📁 $label"
        $tb.Foreground = $script:TreeBrushNormal
    }
    $item.Header = $tb

    # Immer einen Dummy-Kindknoten anlegen (0 Extra-Plattenzugriffe beim Anzeigen)
    $dummy = New-Object System.Windows.Controls.TreeViewItem
    $dummy.Tag = '__DUMMY__'
    [void]$item.Items.Add($dummy)

    return $item
}

function Populate-FolderTreeNode {
    param(
        [System.Windows.Controls.TreeViewItem]$Node,
        [switch]$Force
    )
    if ($null -eq $Node) { return }
    $isDummy = ($Node.Items.Count -eq 1 -and $Node.Items[0] -is [System.Windows.Controls.TreeViewItem] -and $Node.Items[0].Tag -eq '__DUMMY__')
    if (-not $isDummy -and -not $Force) { return }

    $Node.Items.Clear()
    $dirPath = [string]$Node.Tag
    if ([string]::IsNullOrWhiteSpace($dirPath)) { return }
    try {
        $di = New-Object System.IO.DirectoryInfo($dirPath)
        $list = New-Object 'System.Collections.Generic.List[System.IO.DirectoryInfo]'
        foreach ($sub in $di.EnumerateDirectories()) {
            [void]$list.Add($sub)
        }
        if ($list.Count -gt 1) {
            $arr = $list.ToArray()
            $keys = New-Object string[] $arr.Length
            for ($i = 0; $i -lt $arr.Length; $i++) { $keys[$i] = $arr[$i].Name }
            [Array]::Sort($keys, $arr, [System.StringComparer]::CurrentCultureIgnoreCase)
        } else {
            $arr = $list.ToArray()
        }
        foreach ($sub in $arr) {
            $isJ = (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
            [void]$Node.Items.Add((New-FolderTreeNode -Path $sub.FullName -DisplayName $sub.Name -IsJunctionHint $isJ))
        }
    } catch {}
}

$folderTree.AddHandler(
    [System.Windows.Controls.TreeViewItem]::ExpandedEvent,
    [System.Windows.RoutedEventHandler]{
        param($s, $e)
        $node = $e.OriginalSource
        if ($node -is [System.Windows.Controls.TreeViewItem]) {
            Populate-FolderTreeNode -Node $node
        }
    }
)

function Find-TreeNodeByPath {
    param(
        [System.Windows.Controls.ItemCollection]$Items,
        [string]$TargetPath
    )
    $targetNorm = $TargetPath.TrimEnd('\')
    foreach ($it in $Items) {
        if (-not ($it -is [System.Windows.Controls.TreeViewItem]) -or $it.Tag -eq '__DUMMY__') { continue }
        $np = ([string]$it.Tag).TrimEnd('\')
        if ([string]::Equals($np, $targetNorm, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $it
        }
        if ($targetNorm.StartsWith($np + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            $found = Find-TreeNodeByPath -Items $it.Items -TargetPath $targetNorm
            if ($null -ne $found) { return $found }
        }
    }
    return $null
}

function Refresh-FolderTreePath {
    param([string]$TargetPath)
    if ($folderTree.Items.Count -eq 0) {
        Initialize-FolderTree -ExpandToPath $TargetPath
        return
    }
    if ([string]::IsNullOrWhiteSpace($TargetPath)) { return }
    $script:SuppressTreeSelection = $true
    try {
        # Gezielt nur den betroffenen Knoten (und ggf. Elternknoten für Junction-Symbol) neu laden
        $parentPath = [System.IO.Path]::GetDirectoryName($TargetPath.TrimEnd('\'))
        $node = Find-TreeNodeByPath -Items $folderTree.Items -TargetPath $TargetPath
        if ($null -ne $node) {
            if ($node.IsExpanded) {
                Populate-FolderTreeNode -Node $node -Force
            }
            # Eigenes Junction-Icon ggf. aktualisieren
            if ($node.Header -is [System.Windows.Controls.TextBlock] -and -not $node.Header.Text.StartsWith('★')) {
                try {
                    $isJ = (([System.IO.File]::GetAttributes($TargetPath) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
                    $leaf = [System.IO.Path]::GetFileName($TargetPath.TrimEnd('\'))
                    if ($isJ) {
                        $node.Header.Text = "🔗 $leaf"
                        $node.Header.FontWeight = 'SemiBold'
                        $node.Header.Foreground = $script:TreeBrushJunction
                    } else {
                        $node.Header.Text = "📁 $leaf"
                        $node.Header.FontWeight = 'Normal'
                        $node.Header.Foreground = $script:TreeBrushNormal
                    }
                } catch {}
            }
        } elseif ($parentPath) {
            $pNode = Find-TreeNodeByPath -Items $folderTree.Items -TargetPath $parentPath
            if ($null -ne $pNode -and $pNode.IsExpanded) {
                Populate-FolderTreeNode -Node $pNode -Force
            }
        }
    } finally {
        $script:SuppressTreeSelection = $false
    }
}

function Expand-TreeNodeToPath {
    param(
        [System.Windows.Controls.TreeViewItem]$Node,
        [string]$TargetPath
    )
    $nodePath = ([string]$Node.Tag).TrimEnd('\')
    $targetNorm = $TargetPath.TrimEnd('\')
    if ([string]::Equals($nodePath, $targetNorm, [System.StringComparison]::OrdinalIgnoreCase)) {
        $Node.IsSelected = $true
        $Node.BringIntoView()
        return $true
    }
    if (-not $targetNorm.StartsWith($nodePath + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    Populate-FolderTreeNode -Node $Node
    $Node.IsExpanded = $true
    foreach ($child in $Node.Items) {
        if ($child -is [System.Windows.Controls.TreeViewItem] -and $child.Tag -ne '__DUMMY__') {
            if (Expand-TreeNodeToPath -Node $child -TargetPath $targetNorm) { return $true }
        }
    }
    return $false
}

function Initialize-FolderTree {
    param([string]$ExpandToPath = '')
    $script:SuppressTreeSelection = $true
    try {
        $folderTree.Items.Clear()

        # Schnellzugriff: Projekt-Stamm
        $quickRoot = 'C:\Users\carme\Desktop\Bildbearbeitung'
        if ([System.IO.Directory]::Exists($quickRoot)) {
            $qNode = New-FolderTreeNode -Path $quickRoot -DisplayName ([System.IO.Path]::GetFileName($quickRoot)) -IsQuickAccess
            [void]$folderTree.Items.Add($qNode)
        }

        # Bereite Festplatten sofort (Fixed = ~4 ms); Wechsel-/Netzlaufwerke asynchron nachladen (verhindert 10s-Timeout bei leeren Kartenlesern wie F:\)
        $asyncDrives = New-Object 'System.Collections.Generic.List[string]'
        foreach ($drv in [System.IO.DriveInfo]::GetDrives()) {
            if ($drv.DriveType -eq [System.IO.DriveType]::Fixed) {
                try {
                    if ($drv.IsReady) {
                        $lbl = if ($drv.VolumeLabel) { "$($drv.Name.TrimEnd('\')) ($($drv.VolumeLabel))" } else { $drv.Name.TrimEnd('\') }
                        [void]$folderTree.Items.Add((New-FolderTreeNode -Path $drv.RootDirectory.FullName -DisplayName $lbl -IsJunctionHint $false))
                    }
                } catch {}
            } elseif ($drv.DriveType -in @([System.IO.DriveType]::Removable, [System.IO.DriveType]::Network)) {
                [void]$asyncDrives.Add($drv.Name)
            }
        }

        if ($asyncDrives.Count -gt 0) {
            try {
                $ps = [powershell]::Create()
                [void]$ps.AddScript({
                    param($names)
                    $res = @()
                    foreach ($n in $names) {
                        try {
                            $di = New-Object System.IO.DriveInfo($n)
                            if ($di.IsReady) {
                                $lbl = if ($di.VolumeLabel) { "$($di.Name.TrimEnd('\')) ($($di.VolumeLabel))" } else { $di.Name.TrimEnd('\') }
                                $res += [pscustomobject]@{ Path = $di.RootDirectory.FullName; Label = $lbl }
                            }
                        } catch {}
                    }
                    return $res
                }).AddArgument($asyncDrives.ToArray())
                $ar = $ps.BeginInvoke()
                $drvTimer = New-Object System.Windows.Threading.DispatcherTimer
                $drvTimer.Interval = [TimeSpan]::FromMilliseconds(250)
                $drvTimer.Tag = [pscustomobject]@{ Ps = $ps; Ar = $ar }
                $drvTimer.add_Tick({
                    param($s, $e)
                    $st = $s.Tag
                    if (-not $st.Ar.IsCompleted) { return }
                    $s.Stop()
                    try {
                        $readyDrives = $st.Ps.EndInvoke($st.Ar)
                        foreach ($rd in @($readyDrives)) {
                            if ($rd -and $rd.Path) {
                                $exists = $false
                                foreach ($it in $folderTree.Items) {
                                    if ($it -is [System.Windows.Controls.TreeViewItem] -and [string]::Equals(([string]$it.Tag).TrimEnd('\'), ([string]$rd.Path).TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
                                        $exists = $true; break
                                    }
                                }
                                if (-not $exists) {
                                    [void]$folderTree.Items.Add((New-FolderTreeNode -Path $rd.Path -DisplayName $rd.Label -IsJunctionHint $false))
                                }
                            }
                        }
                    } catch {} finally {
                        try { $st.Ps.Dispose() } catch {}
                    }
                })
                $drvTimer.Start()
            } catch {}
        }

        if (-not [string]::IsNullOrWhiteSpace($ExpandToPath) -and [System.IO.Directory]::Exists($ExpandToPath)) {
            $expanded = $false
            foreach ($rootNode in $folderTree.Items) {
                if ($rootNode -is [System.Windows.Controls.TreeViewItem]) {
                    if (Expand-TreeNodeToPath -Node $rootNode -TargetPath $ExpandToPath) {
                        $expanded = $true
                        break
                    }
                }
            }
            if (-not $expanded -and $folderTree.Items.Count -gt 0) {
                $folderTree.Items[0].IsExpanded = $true
            }
        } elseif ($folderTree.Items.Count -gt 0) {
            $folderTree.Items[0].IsExpanded = $true
        }
    } finally {
        $script:SuppressTreeSelection = $false
    }
}

$folderTree.add_SelectedItemChanged({
    param($s, $e)
    if ($script:SuppressTreeSelection) { return }
    $sel = $folderTree.SelectedItem
    if ($sel -is [System.Windows.Controls.TreeViewItem] -and $sel.Tag -and $sel.Tag -ne '__DUMMY__') {
        $p = [string]$sel.Tag
        if ([System.IO.Directory]::Exists($p) -and -not [string]::Equals($p.TrimEnd('\'), $script:WorkingDir.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
            Set-WorkingDir -NewDir $p
        }
    }
})

$btnRefreshTree.add_Click({
    Initialize-FolderTree -ExpandToPath $script:WorkingDir
})

# --- UI-Zustand pro Windows-Benutzer speichern & laden ---
$script:UiStatePath = Join-Path (Join-Path $env:LOCALAPPDATA 'ctools') 'ui-state.json'
$script:LastTreeWidth = 245.0
$script:RecentDirs = New-Object 'System.Collections.Generic.List[string]'
$script:SuppressComboSelection = $false

function Add-RecentDir {
    param([string]$DirPath)
    if ([string]::IsNullOrWhiteSpace($DirPath) -or -not [System.IO.Directory]::Exists($DirPath)) { return }
    $norm = [System.IO.Path]::GetFullPath($DirPath).TrimEnd('\')
    if ($norm.Length -eq 2 -and $norm[1] -eq ':') { $norm += '\' }

    $script:SuppressComboSelection = $true
    try {
        for ($i = $script:RecentDirs.Count - 1; $i -ge 0; $i--) {
            if ([string]::Equals($script:RecentDirs[$i], $norm, [System.StringComparison]::OrdinalIgnoreCase)) {
                $script:RecentDirs.RemoveAt($i)
            }
        }
        $script:RecentDirs.Insert(0, $norm)
        while ($script:RecentDirs.Count -gt 15) {
            $script:RecentDirs.RemoveAt($script:RecentDirs.Count - 1)
        }
        $txtWorkingDir.Items.Clear()
        foreach ($d in $script:RecentDirs) {
            [void]$txtWorkingDir.Items.Add($d)
        }
        $txtWorkingDir.Text = $norm
    } finally {
        $script:SuppressComboSelection = $false
    }
}

function Set-TreeVisibility {
    param([bool]$Visible, [double]$Width = 245.0)
    if (-not $Visible) {
        if ($treeCol.ActualWidth -ge 120) { $script:LastTreeWidth = $treeCol.ActualWidth }
        $treeSidebar.Visibility = 'Collapsed'
        $treeSplitter.Visibility = 'Collapsed'
        $treeCol.MinWidth = 0
        $treeCol.Width = New-Object System.Windows.GridLength(0)
        $splitterCol.Width = New-Object System.Windows.GridLength(0)
    } else {
        $w = if ($Width -ge 120) { $Width } else { $script:LastTreeWidth }
        $treeSidebar.Visibility = 'Visible'
        $treeSplitter.Visibility = 'Visible'
        $treeCol.MinWidth = 150
        $treeCol.Width = New-Object System.Windows.GridLength($w)
        $splitterCol.Width = New-Object System.Windows.GridLength(6)
        if ($folderTree.Items.Count -eq 0) {
            Initialize-FolderTree -ExpandToPath $script:WorkingDir
        }
    }
}

function Set-LogVisibility {
    param([bool]$Visible)
    if (-not $Visible) {
        $logBorder.Visibility = 'Collapsed'
        $logRow.Height = New-Object System.Windows.GridLength(0)
    } else {
        $logBorder.Visibility = 'Visible'
        $logRow.Height = New-Object System.Windows.GridLength(130)
    }
}

function Load-UiState {
    if (-not [System.IO.File]::Exists($script:UiStatePath)) { return $null }
    try {
        return ([System.IO.File]::ReadAllText($script:UiStatePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
    } catch { return $null }
}

function Save-UiState {
    try {
        $dir = [System.IO.Path]::GetDirectoryName($script:UiStatePath)
        if (-not [System.IO.Directory]::Exists($dir)) { [void][System.IO.Directory]::CreateDirectory($dir) }
        $treeVis = ($treeSidebar.Visibility -eq 'Visible')
        $treeW = if ($treeVis -and $treeCol.ActualWidth -ge 120) { [Math]::Round($treeCol.ActualWidth) } else { [Math]::Round($script:LastTreeWidth) }
        $statsW = if ($statsSidebar.Visibility -eq 'Visible' -and $statsCol.ActualWidth -ge 180) { [Math]::Round($statsCol.ActualWidth) } else { [Math]::Round($script:LastStatsWidth) }
        $state = [ordered]@{
            width       = [Math]::Round($window.Width)
            height      = [Math]::Round($window.Height)
            maximized   = ($window.WindowState -eq [System.Windows.WindowState]::Maximized)
            treeVisible = $treeVis
            treeWidth   = $treeW
            statsWidth  = $statsW
            logVisible  = ($logBorder.Visibility -eq 'Visible')
            activeTabId = if ($null -ne $script:ActiveTool) { [string]$script:ActiveTool.Id } else { '' }
            recentDirs  = @($script:RecentDirs.ToArray())
        }
        [System.IO.File]::WriteAllText($script:UiStatePath, ($state | ConvertTo-Json), [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Import-JobFile {
    param([string]$JobPath)
    if ([string]::IsNullOrWhiteSpace($JobPath) -or -not [System.IO.File]::Exists($JobPath)) {
        Write-AppLog "Auftragsdatei nicht gefunden: $JobPath" 'error'
        return
    }
    try {
        $raw = [System.IO.File]::ReadAllText($JobPath, [System.Text.Encoding]::UTF8)
        $job = $raw | ConvertFrom-Json
    } catch {
        Write-AppLog "Auftragsdatei konnte nicht gelesen werden: $($_.Exception.Message)" 'error'
        [System.Windows.MessageBox]::Show("Ungültige Auftragsdatei:`n$JobPath`n`n$($_.Exception.Message)", 'ctools – Auftrag laden', 'OK', 'Error') | Out-Null
        return
    }

    # 1. Ziel-Modul finden & Reiter umschalten
    $targetTool = $script:ActiveTool
    if ($job.PSObject.Properties['tool'] -and $job.tool) {
        $wantId = [string]$job.tool
        for ($i = 0; $i -lt $ribbonTabs.Items.Count; $i++) {
            $t = $ribbonTabs.Items[$i].Tag
            if ([string]::Equals($t.Id, $wantId, [System.StringComparison]::OrdinalIgnoreCase)) {
                $targetTool = $t
                $prevSuppress = $script:SuppressTabActivate
                $script:SuppressTabActivate = $true
                try {
                    $ribbonTabs.SelectedIndex = $i
                    $script:ActiveTool = $t
                    $txtToolHint.Text = $t.Description
                } finally {
                    $script:SuppressTabActivate = $prevSuppress
                }
                break
            }
        }
    }
    if ($null -eq $targetTool) {
        Write-AppLog "Kein passendes Modul für Auftragsdatei gefunden." 'error'
        return
    }

    # 2. Arbeitsverzeichnis setzen (falls im Auftrag angegeben)
    if ($job.PSObject.Properties['workingDir'] -and $job.workingDir -and [System.IO.Directory]::Exists([string]$job.workingDir)) {
        $oldDir = $script:WorkingDir
        $script:WorkingDir = [string]$job.workingDir
        Add-RecentDir -DirPath $script:WorkingDir
        Sync-WorkingDirFolderControls -OldDir $oldDir -NewDir $script:WorkingDir
        Update-WorkingDirBadge -DirPath $script:WorkingDir
    }

    # 3. Ribbon-Parameter vorbefüllen
    if ($job.PSObject.Properties['params'] -and $job.params) {
        Set-ToolParamValues -Tool $targetTool -ParamsObj $job.params
    }

    # 4. Items & Aktion ausführen
    $jItems = if ($job.PSObject.Properties['items'] -and $job.items) { @($job.items) } else { @() }
    $act = if ($job.PSObject.Properties['action'] -and $job.action) { [string]$job.action }
           elseif ($jItems.Count -gt 0) { 'LoadJob' }
           else { $targetTool.OnActivateAction }

    # Falls gerade noch ein anderer Scan läuft, sauber abbrechen, damit der neue Auftrag sofort startet
    if ($null -ne $script:Runner -and $script:Runner.IsRunning) {
        try {
            $script:Runner.Kill()
            $script:PollTimer.Stop()
            $script:Runner.Dispose()
            $script:Runner = $null
            Set-BusyState $false
        } catch {}
    }

    Write-AppLog "Auftrag geladen: $([System.IO.Path]::GetFileName($JobPath)) -> Modul '$($targetTool.Title)' ($($jItems.Count) Eintrag/Einträge)" 'ok'
    if ($act) {
        Invoke-ToolAction -Tool $targetTool -Action $act -JobItems $jItems
    }
}

$btnLoadJob.add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = 'ctools-Auftragsdatei laden'
    $dlg.Filter = 'ctools-Aufträge (*.ctools.json;*.json)|*.ctools.json;*.json|Alle Dateien (*.*)|*.*'
    if ([System.IO.Directory]::Exists($script:WorkingDir)) { $dlg.InitialDirectory = $script:WorkingDir }
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        Import-JobFile -JobPath $dlg.FileName
    }
})

# --- Globales Drag & Drop auf das gesamte ctools-Fenster ---
$window.add_PreviewDragEnter({
    param($s, $e)
    if ($e.Data.GetDataPresent([System.Windows.DataFormats]::FileDrop)) {
        $e.Effects = [System.Windows.DragDropEffects]::Copy
        $dragOverlay.Visibility = 'Visible'
    } else {
        $e.Effects = [System.Windows.DragDropEffects]::None
    }
    $e.Handled = $true
})

$window.add_PreviewDragOver({
    param($s, $e)
    if ($e.Data.GetDataPresent([System.Windows.DataFormats]::FileDrop)) {
        $e.Effects = [System.Windows.DragDropEffects]::Copy
    } else {
        $e.Effects = [System.Windows.DragDropEffects]::None
    }
    $e.Handled = $true
})

$window.add_PreviewDragLeave({
    param($s, $e)
    $dragOverlay.Visibility = 'Collapsed'
})

$window.add_Drop({
    param($s, $e)
    $dragOverlay.Visibility = 'Collapsed'
    if (-not $e.Data.GetDataPresent([System.Windows.DataFormats]::FileDrop)) { return }
    $dropped = @($e.Data.GetData([System.Windows.DataFormats]::FileDrop))
    if ($dropped.Count -eq 0) { return }

    # 1. Auftragsdatei (.ctools.json / .json)?
    $jsonFile = $dropped | Where-Object { (Test-Path -LiteralPath $_ -PathType Leaf) -and $_.EndsWith('.json', [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
    if ($jsonFile) {
        Import-JobFile -JobPath $jsonFile
        return
    }

    # 2. Im Reiter Sammel-PDF: PDF-Dateien direkt zur Liste hinzufügen!
    $pdfFiles = @($dropped | Where-Object { (Test-Path -LiteralPath $_ -PathType Leaf) -and $_.EndsWith('.pdf', [System.StringComparison]::OrdinalIgnoreCase) })
    if ($pdfFiles.Count -gt 0 -and $null -ne $script:ActiveTool -and $script:ActiveTool.Id -eq 'sammeldruck') {
        $pdfItems = @($pdfFiles | ForEach-Object { @{ path = $_ } })
        Invoke-ToolAction -Tool $script:ActiveTool -Action 'AddDroppedFiles' -JobItems $pdfItems
        return
    }

    # 3. Ordner reingezogen → Arbeitsverzeichnis wechseln
    $firstDir = $dropped | Where-Object { Test-Path -LiteralPath $_ -PathType Container } | Select-Object -First 1
    if ($firstDir) {
        Set-WorkingDir -NewDir $firstDir
        return
    }

    # 4. Sonstige Datei → in deren Elternordner wechseln
    $firstFile = $dropped | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if ($firstFile) {
        $parent = [System.IO.Path]::GetDirectoryName($firstFile)
        if ($parent -and [System.IO.Directory]::Exists($parent)) {
            Set-WorkingDir -NewDir $parent
        }
    }
})

$btnToggleTree.add_Click({
    Set-TreeVisibility -Visible ($treeSidebar.Visibility -ne 'Visible') -Width $script:LastTreeWidth
})

$btnToggleLog.add_Click({
    Set-LogVisibility -Visible ($logBorder.Visibility -ne 'Visible')
})

function Push-NavHistory {
    if ([string]::IsNullOrWhiteSpace($script:WorkingDir)) { return }
    $entry = [pscustomobject]@{
        WorkingDir = $script:WorkingDir
        ToolId     = if ($null -ne $script:ActiveTool) { [string]$script:ActiveTool.Id } else { '' }
        StatsItems = $script:LastStatsItems
        TableEvent = $script:LastTableEvent
        StatusText = $txtStatus.Text
    }
    [void]$script:NavHistory.Add($entry)
    while ($script:NavHistory.Count -gt 30) { $script:NavHistory.RemoveAt(0) }
    $btnBack.IsEnabled = ($script:NavHistory.Count -gt 0)
}

function Set-WorkingDir {
    param([string]$NewDir, [switch]$SkipHistory)
    if ([string]::IsNullOrWhiteSpace($NewDir) -or -not [System.IO.Directory]::Exists($NewDir)) { return }
    if (-not $SkipHistory -and -not [string]::Equals($NewDir.TrimEnd('\'), $script:WorkingDir.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
        Push-NavHistory
    }
    $oldDir = $script:WorkingDir
    $script:WorkingDir = $NewDir
    Add-RecentDir -DirPath $NewDir
    Sync-WorkingDirFolderControls -OldDir $oldDir -NewDir $NewDir
    Update-WorkingDirBadge -DirPath $NewDir
    $detailCard.Visibility = 'Collapsed'
    $selectedFolderCard.Visibility = 'Collapsed'
    $script:SelectedFolderPath = ''
    if ($null -ne $script:ActiveTool -and $script:ActiveTool.OnActivateAction) {
        Invoke-ToolAction -Tool $script:ActiveTool -Action $script:ActiveTool.OnActivateAction
    }
}

$btnBack.add_Click({
    if ($script:NavHistory.Count -eq 0) { return }
    $lastIdx = $script:NavHistory.Count - 1
    $prev = $script:NavHistory[$lastIdx]
    $script:NavHistory.RemoveAt($lastIdx)
    $btnBack.IsEnabled = ($script:NavHistory.Count -gt 0)

    $oldDir = $script:WorkingDir
    $script:WorkingDir = $prev.WorkingDir
    Add-RecentDir -DirPath $prev.WorkingDir
    Sync-WorkingDirFolderControls -OldDir $oldDir -NewDir $prev.WorkingDir
    Update-WorkingDirBadge -DirPath $prev.WorkingDir
    $detailCard.Visibility = 'Collapsed'
    $selectedFolderCard.Visibility = 'Collapsed'
    $script:SelectedFolderPath = ''

    # Falls eine gespeicherte Ansicht/Suchliste vorhanden ist, sofort (ohne Neuscan) wiederherstellen!
    if ($null -ne $prev.TableEvent) {
        if ($prev.StatsItems -and $prev.StatsItems.Count -gt 0) {
            Render-Stats -Items $prev.StatsItems
        }
        Render-Table -EventObj $prev.TableEvent
        $txtStatus.Text = if ($prev.StatusText) { $prev.StatusText } else { 'Vorherige Ansicht wiederhergestellt.' }
    } elseif ($null -ne $script:ActiveTool -and $script:ActiveTool.OnActivateAction) {
        Invoke-ToolAction -Tool $script:ActiveTool -Action $script:ActiveTool.OnActivateAction
    }
})

$txtWorkingDir.add_SelectionChanged({
    if ($script:SuppressComboSelection) { return }
    $sel = $txtWorkingDir.SelectedItem
    if ($null -ne $sel) {
        $p = [string]$sel
        if ([System.IO.Directory]::Exists($p) -and -not [string]::Equals($p.TrimEnd('\'), $script:WorkingDir.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
            Set-WorkingDir -NewDir $p
        }
    }
})

# --- Hybrid-Vorschaubild (1. Windows Shell / PowerToys Thumbnail-Provider, 2. Ghostscript-Fallback für PDFs) ---
$script:PreviewCache = @{}
$script:CurrentPreviewPath = ''
$script:GhostscriptExeCache = $null
$script:MagickExeCache = $null

function Initialize-ShellThumbnailHelper {
    if ('Ctools.ShellThumbnail' -as [type]) { return }
    Add-Type -Language CSharp -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;

namespace Ctools {
    public static class ShellThumbnail {
        [StructLayout(LayoutKind.Sequential)]
        public struct SIZE { public int cx; public int cy; public SIZE(int x, int y) { cx = x; cy = y; } }

        [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("bcc18b79-ba16-442f-80c4-8a59c30c463b")]
        interface IShellItemImageFactory {
            [PreserveSig] int GetImage(SIZE size, int flags, out IntPtr phbm);
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
        static extern void SHCreateItemFromParsingName(string pszPath, IntPtr pbc, [MarshalAs(UnmanagedType.LPStruct)] Guid riid, out IShellItemImageFactory ppv);

        [DllImport("gdi32.dll")]
        static extern bool DeleteObject(IntPtr hObject);

        public static byte[] GetPngBytes(string path, int maxSize) {
            try {
                IShellItemImageFactory factory;
                SHCreateItemFromParsingName(path, IntPtr.Zero, new Guid("bcc18b79-ba16-442f-80c4-8a59c30c463b"), out factory);
                IntPtr hbm;
                int hr = factory.GetImage(new SIZE(maxSize, maxSize), 0x08 | 0x01, out hbm); // THUMBNAILONLY | BIGGERSIZEOK
                if (hr != 0 || hbm == IntPtr.Zero) return null;
                try {
                    using (var bmp = Image.FromHbitmap(hbm))
                    using (var ms = new MemoryStream()) {
                        bmp.Save(ms, ImageFormat.Png);
                        return ms.ToArray();
                    }
                } finally {
                    DeleteObject(hbm);
                }
            } catch {
                return null;
            }
        }
    }
}
'@
}

function Get-HostGhostscriptExe {
    if ($null -ne $script:GhostscriptExeCache) { return $script:GhostscriptExeCache }
    $gsRoot = Join-Path $env:ProgramFiles 'gs'
    if ([System.IO.Directory]::Exists($gsRoot)) {
        $found = Get-ChildItem -LiteralPath $gsRoot -Filter 'gswin64c.exe' -File -Recurse -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
        if ($found) { $script:GhostscriptExeCache = $found; return $found }
    }
    $cmd = Get-Command 'gswin64c.exe' -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { $script:GhostscriptExeCache = $cmd.Source; return $cmd.Source }
    $script:GhostscriptExeCache = ''
    return ''
}

function Get-HostMagickExe {
    if ($null -ne $script:MagickExeCache) { return $script:MagickExeCache }
    $cmd = Get-Command 'magick.exe' -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { $script:MagickExeCache = $cmd.Source; return $cmd.Source }
    $imDirs = Get-ChildItem -LiteralPath $env:ProgramFiles -Directory -Filter 'ImageMagick*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending
    foreach ($d in $imDirs) {
        $exe = Join-Path $d.FullName 'magick.exe'
        if ([System.IO.File]::Exists($exe)) { $script:MagickExeCache = $exe; return $exe }
    }
    $script:MagickExeCache = ''
    return ''
}

function Get-GimpCachedThumbnailBytes {
    param([string]$FilePath)
    try {
        $uriStr = ([System.Uri]::new($FilePath)).AbsoluteUri
        $md5 = [System.Security.Cryptography.MD5]::Create()
        try {
            $hashBytes = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($uriStr))
            $hashHex = ([System.BitConverter]::ToString($hashBytes).Replace('-', '').ToLowerInvariant())
        } finally { $md5.Dispose() }

        $fileName = "$hashHex.png"
        $dirs = @(
            (Join-Path $env:LOCALAPPDATA 'thumbnails\large'),
            (Join-Path $env:LOCALAPPDATA 'thumbnails\normal'),
            (Join-Path $env:USERPROFILE '.cache\thumbnails\large'),
            (Join-Path $env:USERPROFILE '.cache\thumbnails\normal'),
            (Join-Path $env:USERPROFILE '.thumbnails\large'),
            (Join-Path $env:USERPROFILE '.thumbnails\normal')
        )
        foreach ($d in $dirs) {
            $cand = Join-Path $d $fileName
            if ([System.IO.File]::Exists($cand)) {
                return [System.IO.File]::ReadAllBytes($cand)
            }
        }
    } catch {}
    return $null
}

function Get-ShopAssistentThumbBytes {
    param([string]$FilePath)
    $thumbsDir = 'C:\meine Projekte\shop-assistent\app\thumbs'
    if (-not [System.IO.Directory]::Exists($thumbsDir)) { return $null }
    try {
        $normLower = [System.IO.Path]::GetFullPath($FilePath).ToLowerInvariant()
        $md5 = [System.Security.Cryptography.MD5]::Create()
        try {
            $hashBytes = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($normLower))
            $hashHex = ([System.BitConverter]::ToString($hashBytes).Replace('-', '').ToLowerInvariant())
        } finally { $md5.Dispose() }
        $candidate = Join-Path $thumbsDir ($hashHex.Substring(0, 14) + '.jpg')
        if ([System.IO.File]::Exists($candidate)) {
            return [System.IO.File]::ReadAllBytes($candidate)
        }
    } catch {}
    return $null
}

function Get-FilePreviewImage {
    param([string]$FilePath)
    if (-not [bool]$script:AppSettings.general['previewEnabled']) {
        return [pscustomobject]@{ Image = $null; Reason = '' }
    }
    if ([string]::IsNullOrWhiteSpace($FilePath) -or -not [System.IO.File]::Exists($FilePath)) {
        return [pscustomobject]@{ Image = $null; Reason = '' }
    }
    if ($script:PreviewCache.ContainsKey($FilePath)) { return $script:PreviewCache[$FilePath] }

    $ext = [System.IO.Path]::GetExtension($FilePath).ToLowerInvariant()
    $isXcfGz = $FilePath.EndsWith('.xcf.gz', [System.StringComparison]::OrdinalIgnoreCase)
    if (-not $isXcfGz -and $ext -notin @('.pdf', '.xcf', '.psd', '.png', '.jpg', '.jpeg', '.bmp', '.webp', '.tif', '.tiff', '.mp4', '.mov')) {
        return [pscustomobject]@{ Image = $null; Reason = '' }
    }

    $maxXcfMB     = [Math]::Max(1, [double]$script:AppSettings.general['maxXcfPreviewMB'])
    $maxPdfMB     = [Math]::Max(1, [double]$script:AppSettings.general['maxPdfPreviewMB'])
    $magickMemMB  = [Math]::Max(64, [int]$script:AppSettings.general['magickMemoryMB'])
    $timeoutSec   = [Math]::Max(1.0, [double]$script:AppSettings.general['previewTimeoutSec'])
    $timeoutMs    = [int][Math]::Round($timeoutSec * 1000)
    $useGimpCache = [bool]$script:AppSettings.general['useGimpThumbCache']

    $fileBytes = [long]0
    try { $fileBytes = (Get-Item -LiteralPath $FilePath).Length } catch {}

    $pngBytes = $null
    $reason = ''

    # Stufe 0 (1 ms, 0 MB RAM, auch für Multi-GB-XCFs!): GIMP / FreeDesktop Thumbnail-Cache
    if ($useGimpCache -and ($isXcfGz -or $ext -eq '.xcf')) {
        $pngBytes = Get-GimpCachedThumbnailBytes -FilePath $FilePath
    }

    # Stufe 0b (<1 ms, 0 MB Ghostscript-RAM!): Fertiger PDF-Thumbnail-Cache der Shopverwaltung (app\thumbs\)
    if ($null -eq $pngBytes -and $ext -eq '.pdf') {
        $pngBytes = Get-ShopAssistentThumbBytes -FilePath $FilePath
    }

    # Stufe 1: Windows Shell / PowerToys Thumbnail-Cache (~15 ms)
    if ($null -eq $pngBytes -and -not $isXcfGz) {
        try {
            Initialize-ShellThumbnailHelper
            $pngBytes = [Ctools.ShellThumbnail]::GetPngBytes($FilePath, 280)
        } catch {}
    }

    # Stufe 2a: Ghostscript-Fallback für PDFs (konfigurierbares Limit + harter Kill)
    if ($null -eq $pngBytes -and $ext -eq '.pdf') {
        if ($fileBytes -gt ([long]($maxPdfMB * 1MB))) {
            $reason = "PDF zu groß für Live-Vorschau ($([Math]::Round($fileBytes / 1MB, 0)) MB > $maxPdfMB MB Limit – änderbar unter ⚙)."
        } else {
            $gs = Get-HostGhostscriptExe
            if (-not $gs) {
                $reason = 'Kein PDF-Vorschau-Renderer (PowerToys/Ghostscript) gefunden.'
            } else {
                $tmpPng = Join-Path ([System.IO.Path]::GetTempPath()) ('ctools_prev_' + [Guid]::NewGuid().ToString('N') + '.png')
                $p = $null
                try {
                    $psi = New-Object System.Diagnostics.ProcessStartInfo
                    $psi.FileName = $gs
                    $psi.Arguments = '-dSAFER -dBATCH -dNOPAUSE -dNOPROMPT -sDEVICE=png16m -r72 -dFirstPage=1 -dLastPage=1 "-sOutputFile=' + $tmpPng + '" "' + $FilePath + '"'
                    $psi.UseShellExecute = $false
                    $psi.CreateNoWindow = $true
                    $p = [System.Diagnostics.Process]::Start($psi)
                    if (-not $p.WaitForExit($timeoutMs)) {
                        try { $p.Kill() } catch {}
                        try { $p.WaitForExit(1000) } catch {}
                        $reason = "PDF-Vorschau abgebrochen (Timeout > $timeoutSec s)."
                    } elseif ([System.IO.File]::Exists($tmpPng) -and (Get-Item -LiteralPath $tmpPng).Length -gt 0) {
                        $pngBytes = [System.IO.File]::ReadAllBytes($tmpPng)
                    } else {
                        $reason = 'Ghostscript konnte keine Vorschau für diese PDF erzeugen.'
                    }
                } catch {
                    $reason = "Fehler bei PDF-Vorschau: $($_.Exception.Message)"
                } finally {
                    if ($null -ne $p) { try { $p.Dispose() } catch {} }
                    if ([System.IO.File]::Exists($tmpPng)) { Remove-Item -LiteralPath $tmpPng -Force -ErrorAction SilentlyContinue }
                }
            }
        }
    }

    # Stufe 2b: ImageMagick-Fallback für .xcf, .xcf.gz und .psd (Limits aus ⚙ Einstellungen)
    if ($null -eq $pngBytes -and ($isXcfGz -or $ext -in @('.xcf', '.psd'))) {
        if ($fileBytes -gt ([long]($maxXcfMB * 1MB))) {
            $sizeMb = [Math]::Round($fileBytes / 1MB, 1)
            $reason = "Vorschau übersprungen: Datei zu groß ($sizeMb MB > $maxXcfMB MB Limit – änderbar unter ⚙) und kein GIMP-Cache vorhanden."
            Write-AppLog "Vorschau übersprungen ($sizeMb MB > $maxXcfMB MB): $(Split-Path $FilePath -Leaf)" 'info'
        } else {
            $magick = Get-HostMagickExe
            if (-not $magick) {
                $reason = 'Kein XCF-Vorschau-Renderer (ImageMagick) gefunden.'
            } else {
                $tmpPng = Join-Path ([System.IO.Path]::GetTempPath()) ('ctools_imprev_' + [Guid]::NewGuid().ToString('N') + '.png')
                $p = $null
                $imTime = [int][Math]::Ceiling($timeoutSec)
                $imMap = $magickMemMB * 2
                try {
                    $psi = New-Object System.Diagnostics.ProcessStartInfo
                    $psi.FileName = $magick
                    $psi.Arguments = "-limit memory ${magickMemMB}MiB -limit map ${imMap}MiB -limit disk ${imMap}MiB -limit time $imTime `"$FilePath`" -background none -flatten -thumbnail 280x280 `"$tmpPng`""
                    $psi.UseShellExecute = $false
                    $psi.CreateNoWindow = $true
                    $psi.RedirectStandardError = $true
                    $p = [System.Diagnostics.Process]::Start($psi)
                    $stderrTask = $p.StandardError.ReadToEndAsync()
                    if (-not $p.WaitForExit($timeoutMs)) {
                        try { $p.Kill() } catch {}
                        try { $p.WaitForExit(1000) } catch {}
                        $reason = "Vorschau abgebrochen: Timeout (> $timeoutSec s, änderbar unter ⚙)."
                        Write-AppLog "Vorschau Timeout (> $timeoutSec s): $(Split-Path $FilePath -Leaf)" 'warn'
                    } elseif ([System.IO.File]::Exists($tmpPng) -and (Get-Item -LiteralPath $tmpPng).Length -gt 0) {
                        $pngBytes = [System.IO.File]::ReadAllBytes($tmpPng)
                    } else {
                        $errTxt = ''
                        try { if ($stderrTask.Wait(500)) { $errTxt = $stderrTask.Result.Trim() } } catch {}
                        if ($errTxt -match 'data storage type is not supported') {
                            $reason = 'Keine Vorschau: ImageMagick unterstützt dieses XCF-Speicherformat nicht (meist 32-Bit Float / GIMP 3). Einmal in GIMP speichern legt einen Cache an.'
                        } elseif ($errTxt -match 'cache resources exhausted|time limit exceeded') {
                            $reason = "Vorschau abgebrochen: RAM-/Zeitlimit ($magickMemMB MiB / $timeoutSec s) erreicht – änderbar unter ⚙."
                        } elseif ($errTxt) {
                            $shortErr = ($errTxt -split "`r?`n")[0]
                            if ($shortErr.Length -gt 140) { $shortErr = $shortErr.Substring(0, 140) + '…' }
                            $reason = "Keine Vorschau (ImageMagick): $shortErr"
                        } else {
                            $reason = 'Keine Vorschau verfügbar (ImageMagick lieferte kein Bild).'
                        }
                    }
                } catch {
                    $reason = "Vorschau-Fehler: $($_.Exception.Message)"
                } finally {
                    if ($null -ne $p) { try { $p.Dispose() } catch {} }
                    if ([System.IO.File]::Exists($tmpPng)) { Remove-Item -LiteralPath $tmpPng -Force -ErrorAction SilentlyContinue }
                }
            }
        }
    }

    if ($null -eq $pngBytes -or $pngBytes.Length -eq 0) {
        if (-not $reason) { $reason = 'Keine Vorschau für diese Datei verfügbar.' }
        $resObj = [pscustomobject]@{ Image = $null; Reason = $reason }
        $script:PreviewCache[$FilePath] = $resObj
        return $resObj
    }
    try {
        $ms = New-Object System.IO.MemoryStream(,$pngBytes)
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.StreamSource = $ms
        $bmp.EndInit()
        $bmp.Freeze()
        $ms.Dispose()
        if ($script:PreviewCache.Count -gt 80) { $script:PreviewCache.Clear() }
        $resObj = [pscustomobject]@{ Image = $bmp; Reason = '' }
        $script:PreviewCache[$FilePath] = $resObj
        return $resObj
    } catch {
        return [pscustomobject]@{ Image = $null; Reason = 'Vorschaubild konnte nicht dekodiert werden.' }
    }
}

function Render-RowDetailCard {
    param($RawRow, [string]$RowPath)
    $detailItemsPanel.Children.Clear()
    $detailActionsPanel.Children.Clear()
    if ($null -eq $RawRow -or -not $RawRow.PSObject.Properties['_details'] -or $null -eq $RawRow._details) {
        $detailCard.Visibility = 'Collapsed'
        return
    }
    $det = $RawRow._details
    $bc = New-Object System.Windows.Media.BrushConverter
    $txtDetailTitle.Text = if ($det.PSObject.Properties['title'] -and $det.title) { [string]$det.title } else { [System.IO.Path]::GetFileName($RowPath) }
    $txtDetailTitle.ToolTip = $RowPath

    foreach ($it in @($det.items)) {
        $tone = if ($it.PSObject.Properties['tone']) { [string]$it.tone } else { 'normal' }
        $pal = switch ($tone) {
            'danger' { @{ Bg = '#FEF2F2'; Border = '#FCA5A5'; Title = '#991B1B'; Icon = '❗' } }
            'warn'   { @{ Bg = '#FFFBEB'; Border = '#FCD34D'; Title = '#92400E'; Icon = '⚠' } }
            'ok'     { @{ Bg = '#F0FDF4'; Border = '#86EFAC'; Title = '#166534'; Icon = '✓' } }
            default  { @{ Bg = '#EFF6FF'; Border = '#BFDBFE'; Title = '#1E40AF'; Icon = 'ℹ' } }
        }
        $box = New-Object System.Windows.Controls.Border
        $box.Background = $bc.ConvertFromString($pal.Bg)
        $box.BorderBrush = $bc.ConvertFromString($pal.Border)
        $box.BorderThickness = New-Object System.Windows.Thickness(1)
        $box.CornerRadius = New-Object System.Windows.CornerRadius(5)
        $box.Padding = New-Object System.Windows.Thickness(8, 5, 8, 5)
        $box.Margin = New-Object System.Windows.Thickness(0, 0, 0, 5)
        $box.Cursor = [System.Windows.Input.Cursors]::Hand

        $sp = New-Object System.Windows.Controls.StackPanel
        $hdr = New-Object System.Windows.Controls.TextBlock
        $hdr.Text = "$($pal.Icon) $([string]$it.label): $([string]$it.value)"
        $hdr.FontSize = 11.5
        $hdr.FontWeight = 'SemiBold'
        $hdr.Foreground = $bc.ConvertFromString($pal.Title)
        $hdr.TextWrapping = 'Wrap'
        [void]$sp.Children.Add($hdr)

        $hasExplain = ($it.PSObject.Properties['explain'] -and -not [string]::IsNullOrWhiteSpace([string]$it.explain))
        if ($hasExplain) {
            $box.ToolTip = [string]$it.explain
            $exp = New-Object System.Windows.Controls.TextBlock
            $exp.Text = [string]$it.explain
            $exp.FontSize = 11
            $exp.Foreground = $bc.ConvertFromString('#334155')
            $exp.TextWrapping = 'Wrap'
            $exp.Margin = New-Object System.Windows.Thickness(0, 4, 0, 0)
            # Bei Warnung/Fehler direkt ausgeklappt, sonst per Klick aufklappbar
            $exp.Visibility = if ($tone -in @('danger', 'warn')) { 'Visible' } else { 'Collapsed' }
            [void]$sp.Children.Add($exp)
            $box.Tag = $exp
            $box.add_MouseLeftButtonUp({
                param($s, $e)
                if ($s.Tag -is [System.Windows.Controls.TextBlock]) {
                    $s.Tag.Visibility = if ($s.Tag.Visibility -eq 'Visible') { 'Collapsed' } else { 'Visible' }
                }
            })
        }

        $box.Child = $sp
        [void]$detailItemsPanel.Children.Add($box)
    }

    if ($det.PSObject.Properties['actions']) {
        $actList = @($det.actions)
        $detailActionsPanel.Columns = if ($actList.Count -le 1) { 1 } else { 2 }
        foreach ($act in $actList) {
            $b = New-Object System.Windows.Controls.Button
            $b.Content = [string]$act.label
            $b.Style = $window.FindResource('HeaderBtn')
            $b.HorizontalAlignment = 'Stretch'
            $b.HorizontalContentAlignment = 'Center'
            $b.Margin = New-Object System.Windows.Thickness(2, 2, 2, 2)
            $st = if ($act.PSObject.Properties['style']) { [string]$act.style } else { 'default' }
            switch ($st) {
                'primary' { $b.Background = $bc.ConvertFromString('#2563EB'); $b.Foreground = $bc.ConvertFromString('#FFFFFF'); $b.BorderBrush = $bc.ConvertFromString('#1D4ED8') }
                'accent'  { $b.Background = $bc.ConvertFromString('#0D9488'); $b.Foreground = $bc.ConvertFromString('#FFFFFF'); $b.BorderBrush = $bc.ConvertFromString('#0F766E') }
            }
            if ($act.PSObject.Properties['type'] -and $act.type -eq 'openFile') {
                $b.Tag = $RowPath
                $b.add_Click({
                    param($s, $e)
                    if ($s.Tag -and [System.IO.File]::Exists([string]$s.Tag)) {
                        Start-Process -FilePath ([string]$s.Tag)
                    }
                })
            } elseif ($act.PSObject.Properties['type'] -and $act.type -eq 'openFolder') {
                $targetDir = if ($act.PSObject.Properties['path'] -and $act.path) { [string]$act.path } else { $RowPath }
                $b.Tag = $targetDir
                $b.ToolTip = $targetDir
                $b.add_Click({
                    param($s, $e)
                    if ($s.Tag -and [System.IO.Directory]::Exists([string]$s.Tag)) {
                        Start-Process -FilePath 'explorer.exe' -ArgumentList ([string]$s.Tag)
                    }
                })
            } elseif ($act.PSObject.Properties['action'] -and $act.action) {
                $b.Tag = [pscustomobject]@{
                    Tool    = $script:ActiveTool
                    Action  = [string]$act.action
                    Confirm = if ($act.PSObject.Properties['confirm']) { [string]$act.confirm } else { '' }
                    Item    = [pscustomobject]@{ key = $RowPath; checked = $true; row = $RawRow }
                }
                $b.add_Click({
                    param($s, $e)
                    Invoke-ToolAction -Tool $s.Tag.Tool -Action $s.Tag.Action -ConfirmText $s.Tag.Confirm -OverrideSelectedItems @($s.Tag.Item)
                })
            }
            [void]$detailActionsPanel.Children.Add($b)
        }
    }

    $detailCard.Visibility = 'Visible'
    Set-StatsSidebarVisible -Visible $true
    $statsScrollViewer.ScrollToTop()
}

function Update-PreviewForSelectedRow {
    try {
        $path = ''
        $raw = $null
        if ($null -ne $mainGrid.SelectedItem -and $mainGrid.SelectedItem -is [System.Data.DataRowView] -and $script:CurrentTableKeyField) {
            $idx = [int]$mainGrid.SelectedItem['_rowIndex']
            if ($idx -ge 0 -and $idx -lt $script:CurrentRowsRaw.Count) {
                $raw = $script:CurrentRowsRaw[$idx]
                if ($raw.PSObject.Properties[$script:CurrentTableKeyField]) {
                    $path = [string]$raw.($script:CurrentTableKeyField)
                }
            }
        }

        Render-RowDetailCard -RawRow $raw -RowPath $path
        # Fall A: Markierte Zeile ist ein Ordner -> Karte "Im Explorer öffnen" anzeigen
        if (-not [string]::IsNullOrWhiteSpace($path) -and [System.IO.Directory]::Exists($path)) {
            $previewCard.Visibility = 'Collapsed'
            $imgPreview.Source = $null
            $script:CurrentPreviewPath = ''
            $script:SelectedFolderPath = $path
            $leaf = [System.IO.Path]::GetFileName($path.TrimEnd('\'))
            $txtSelectedFolderName.Text = if ($leaf) { $leaf } else { $path }
            $txtSelectedFolderName.ToolTip = $path
            $selectedFolderCard.Visibility = 'Visible'
            Set-StatsSidebarVisible -Visible $true
            return
        }

        $selectedFolderCard.Visibility = 'Collapsed'
        $script:SelectedFolderPath = ''

        if ([string]::IsNullOrWhiteSpace($path) -or -not [System.IO.File]::Exists($path)) {
            $previewCard.Visibility = 'Collapsed'
            $imgPreview.Source = $null
            $script:CurrentPreviewPath = ''
            return
        }
        $prevRes = Get-FilePreviewImage -FilePath $path
        if ($null -ne $prevRes -and $null -ne $prevRes.Image) {
            $script:CurrentPreviewPath = $path
            $imgPreview.Source = $prevRes.Image
            $imgPreview.Visibility = 'Visible'
            $txtPreviewReason.Text = ''
            $txtPreviewReason.Visibility = 'Collapsed'
            $previewImageBox.Height = 215
            $txtPreviewCaption.Text = [System.IO.Path]::GetFileName($path)
            $txtPreviewCaption.ToolTip = $path
            $previewCard.Visibility = 'Visible'
            Set-StatsSidebarVisible -Visible $true
        } elseif ($null -ne $prevRes -and -not [string]::IsNullOrWhiteSpace($prevRes.Reason)) {
            $script:CurrentPreviewPath = $path
            $imgPreview.Source = $null
            $imgPreview.Visibility = 'Collapsed'
            $txtPreviewReason.Text = $prevRes.Reason
            $txtPreviewReason.Visibility = 'Visible'
            $previewImageBox.Height = 95
            $txtPreviewCaption.Text = [System.IO.Path]::GetFileName($path)
            $txtPreviewCaption.ToolTip = $path
            $previewCard.Visibility = 'Visible'
            Set-StatsSidebarVisible -Visible $true
        } else {
            $previewCard.Visibility = 'Collapsed'
            $imgPreview.Source = $null
            $txtPreviewReason.Visibility = 'Collapsed'
            $script:CurrentPreviewPath = ''
        }
    } catch {
        $previewCard.Visibility = 'Collapsed'
    }
}

$mainGrid.add_SelectionChanged({
    Update-PreviewForSelectedRow
})

$btnOpenSelectedFolder.add_Click({
    if ($script:SelectedFolderPath -and [System.IO.Directory]::Exists($script:SelectedFolderPath)) {
        Start-Process 'explorer.exe' -ArgumentList "`"$($script:SelectedFolderPath)`""
    }
})

$btnOpenPreviewFile.add_Click({
    if ($script:CurrentPreviewPath -and [System.IO.File]::Exists($script:CurrentPreviewPath)) {
        Start-Process -FilePath $script:CurrentPreviewPath
    }
})

# Farbliche Hervorhebung einzelner Tabellenzeilen (z. B. ausgelagerte Junctions)
$mainGrid.add_LoadingRow({
    param($s, $e)
    try {
        $drv = $e.Row.Item
        if ($drv -is [System.Data.DataRowView] -and $drv.Row.Table.Columns.Contains('_rowTone')) {
            $tone = [string]$drv['_rowTone']
            $bc = New-Object System.Windows.Media.BrushConverter
            switch ($tone) {
                'junction' { $e.Row.Background = $bc.ConvertFromString('#FEF3C7') }
                'ok'       { $e.Row.Background = $bc.ConvertFromString('#DCFCE7') }
                'warn'     { $e.Row.Background = $bc.ConvertFromString('#FEE2E2') }
                default    { $e.Row.ClearValue([System.Windows.Controls.Control]::BackgroundProperty) }
            }
        }
    } catch {}
})

# Doppelklick auf einen Unterordner in der Tabelle wechselt direkt hinein
$mainGrid.add_MouseDoubleClick({
    param($s, $e)
    try {
        if ($null -eq $mainGrid.SelectedItem) { return }
        $drv = $mainGrid.SelectedItem
        if ($drv -is [System.Data.DataRowView] -and $script:CurrentTableKeyField) {
            $idx = [int]$drv['_rowIndex']
            if ($idx -ge 0 -and $idx -lt $script:CurrentRowsRaw.Count) {
                $raw = $script:CurrentRowsRaw[$idx]
                if ($raw.PSObject.Properties[$script:CurrentTableKeyField]) {
                    $p = [string]$raw.($script:CurrentTableKeyField)
                    if (-not [string]::IsNullOrWhiteSpace($p) -and [System.IO.Directory]::Exists($p)) {
                        Set-WorkingDir -NewDir $p
                    }
                }
            }
        }
    } catch {}
})

$btnUp.add_Click({
    $cur = $txtWorkingDir.Text.Trim().TrimEnd('\')
    if ($cur.Length -le 3) { return }
    $parent = [System.IO.Path]::GetDirectoryName($cur)
    if ($parent -and [System.IO.Directory]::Exists($parent)) {
        Set-WorkingDir -NewDir $parent
    }
})

$btnBrowse.add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Arbeitsverzeichnis für ctools wählen'
    if ([System.IO.Directory]::Exists($txtWorkingDir.Text.Trim())) {
        $dlg.SelectedPath = $txtWorkingDir.Text.Trim()
    }
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        Set-WorkingDir -NewDir $dlg.SelectedPath
    }
})

$txtWorkingDir.add_KeyDown({
    param($s, $e)
    if ($e.Key -eq [System.Windows.Input.Key]::Enter) {
        $newDir = $txtWorkingDir.Text.Trim()
        if ([System.IO.Directory]::Exists($newDir)) {
            Set-WorkingDir -NewDir $newDir
        }
    }
})

$btnOpenExplorer.add_Click({
    $dir = $txtWorkingDir.Text.Trim()
    if ([System.IO.Directory]::Exists($dir)) {
        Start-Process 'explorer.exe' -ArgumentList "`"$dir`""
    }
})

$btnSendTo.add_Click({
    try {
        $sc = Install-SendToShortcut
        Write-AppLog "SendTo-Verknüpfung erstellt: $sc" 'ok'
        [System.Windows.MessageBox]::Show("Verknüpfung eingerichtet:`n$sc`n`nRechtsklick auf einen Ordner -> Senden an -> Hier ctools öffnen", 'ctools – SendTo', 'OK', 'Information') | Out-Null
    } catch {
        [System.Windows.MessageBox]::Show($_.Exception.Message, 'ctools – Fehler', 'OK', 'Error') | Out-Null
    }
})

$btnUpdate.add_Click({
    Invoke-UpdateCheck
})

$btnSettings.add_Click({
    Show-SettingsDialog
})

$btnSelectAll.add_Click({
    if ($null -ne $script:CurrentTable -and $script:CurrentTableSelectable) {
        foreach ($drv in $script:CurrentTable.DefaultView) { $drv['_checked'] = $true }
        Update-SelectionCounter
    }
})

$btnSelectNone.add_Click({
    if ($null -ne $script:CurrentTable -and $script:CurrentTableSelectable) {
        foreach ($drv in $script:CurrentTable.DefaultView) { $drv['_checked'] = $false }
        Update-SelectionCounter
    }
})

$btnClearFilters.add_Click({
    $script:ActiveColumnFilters.Clear()
    Apply-TableFilters
})

$btnCancel.add_Click({
    if ($null -ne $script:Runner -and $script:Runner.IsRunning) {
        $script:Runner.Kill()
        Write-AppLog 'Vorgang wurde abgebrochen.' 'warn'
    }
})

$window.add_Closing({
    Save-UiState
    if ($null -ne $script:Runner -and $script:Runner.IsRunning) {
        $script:Runner.Kill()
    }
})

# Gespeicherten UI-Zustand laden, erstes/letztes Modul aktivieren & optionalen stillen Git-Check starten
$window.add_ContentRendered({
    $ui = Load-UiState
    $startTabIndex = 0
    if ($null -ne $ui) {
        try {
            if ($ui.PSObject.Properties['width'] -and [double]$ui.width -ge 820) { $window.Width = [double]$ui.width }
            if ($ui.PSObject.Properties['height'] -and [double]$ui.height -ge 500) { $window.Height = [double]$ui.height }
            if ($ui.PSObject.Properties['maximized'] -and $ui.maximized -eq $true) { $window.WindowState = [System.Windows.WindowState]::Maximized }
            if ($ui.PSObject.Properties['treeWidth'] -and [double]$ui.treeWidth -ge 150) { $script:LastTreeWidth = [double]$ui.treeWidth }
            if ($ui.PSObject.Properties['statsWidth'] -and [double]$ui.statsWidth -ge 180) { $script:LastStatsWidth = [double]$ui.statsWidth }
            if ($ui.PSObject.Properties['treeVisible']) { Set-TreeVisibility -Visible ([bool]$ui.treeVisible) -Width $script:LastTreeWidth }
            if ($ui.PSObject.Properties['logVisible']) { Set-LogVisibility -Visible ([bool]$ui.logVisible) }
            if ($ui.PSObject.Properties['activeTabId'] -and $ui.activeTabId) {
                for ($i = 0; $i -lt $ribbonTabs.Items.Count; $i++) {
                    if ($ribbonTabs.Items[$i].Tag.Id -eq $ui.activeTabId) { $startTabIndex = $i; break }
                }
            }
            if ($ui.PSObject.Properties['recentDirs'] -and $ui.recentDirs) {
                foreach ($rd in @($ui.recentDirs)) {
                    $rds = [string]$rd
                    if (-not [string]::IsNullOrWhiteSpace($rds) -and [System.IO.Directory]::Exists($rds) -and (-not $script:RecentDirs.Contains($rds))) {
                        [void]$script:RecentDirs.Add($rds)
                    }
                }
            }
        } catch {}
    }

    Add-RecentDir -DirPath $script:WorkingDir
    Update-WorkingDirBadge -DirPath $script:WorkingDir
    if ($treeSidebar.Visibility -eq 'Visible' -and $folderTree.Items.Count -eq 0) {
        Initialize-FolderTree -ExpandToPath $script:WorkingDir
    }
    Write-AppLog "ctools $($script:VersionInfo.Display) gestartet. Ordner: $($script:WorkingDir)" 'info'
    try {
        if (-not [string]::IsNullOrWhiteSpace($script:StartupJobFile) -and [System.IO.File]::Exists($script:StartupJobFile)) {
            Import-JobFile -JobPath $script:StartupJobFile
        } elseif ($ribbonTabs.Items.Count -gt 0) {
            $ribbonTabs.SelectedIndex = $startTabIndex
            $tool = $ribbonTabs.SelectedItem.Tag
            $script:ActiveTool = $tool
            $txtToolHint.Text = $tool.Description
            if ($tool.OnActivateAction) {
                Invoke-ToolAction -Tool $tool -Action $tool.OnActivateAction
            }
        } else {
            Write-AppLog "Keine Module im Ordner '$($script:ToolsRoot)' gefunden." 'warn'
        }
    } finally {
        $script:SuppressTabActivate = $false
    }

    # Stiller Update-Check nach dem Start (nur wenn Git-Repo vorhanden)
    if ($script:VersionInfo.IsGit) {
        $bgTimer = New-Object System.Windows.Threading.DispatcherTimer
        $bgTimer.Interval = [TimeSpan]::FromMilliseconds(1200)
        $bgTimer.add_Tick({
            param($s, $e)
            $s.Stop()
            Invoke-UpdateCheck -Silent
        })
        $bgTimer.Start()
    }
})

# Unbehandelte WPF-UI-Fehler mit Stacktrace in die Logdatei schreiben
$window.Dispatcher.add_UnhandledException({
    param($s, $e)
    try {
        $exStr = $e.Exception.ToString()
        # Bekannter .NET-4.8-WPF-DataGrid-Automation-Bug (CellAutomationValueHolder -> UIElementAutomationPeer.FromElement(null))
        if ($e.Exception -is [System.ArgumentNullException] -and $exStr -match 'UIElementAutomationPeer\.FromElement' -and $exStr -match 'CellAutomationValueHolder') {
            Write-FileLog -Text "ABGEFANGENER WPF-DATAGRID-AUTOMATION-BUG (kein Absturz): $($e.Exception.Message)" -Level 'warn'
            $e.Handled = $true
            return
        }
        $msg = "UNHANDLED WPF EXCEPTION: $exStr"
        Write-FileLog -Text $msg -Level 'error'
    } catch {}
})

[void]$window.ShowDialog()
