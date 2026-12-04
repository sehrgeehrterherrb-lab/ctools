<#
.SYNOPSIS
    Wiederverwendbarer, hochperformanter WPF-Ordnerbaum für Windows PowerShell 5.1.
.DESCRIPTION
    Eigenständiges Modul/Include (keine Abhängigkeiten zu ctools.ps1).
    Enthält alle Performance- und PS-5.1-Best-Practices:
    - WPF UI-Virtualisierung (IsVirtualizing + Recycling)
    - Direktes .NET DirectoryInfo.EnumerateDirectories() + [Array]::Sort (0 Extra-Syscalls für Junctions)
    - Gefrorene Brushes + 1 zentraler ExpandedEvent-Handler (0 ScriptBlocks pro Knoten)
    - Sofortiger Aufbau von Schnellzugriff & Fixed-Laufwerken (~4 ms)
    - Asynchrones Nachladen von Removable/Network-Laufwerken (kein 10s-Freeze bei leeren Kartenlesern)
    - Inkrementelles Aktualisieren einzelner Pfade ohne Komplett-Reset
    - Kein .GetNewClosure() (sicher in PowerShell 5.1)
#>

function Initialize-FastFolderTree {
    param(
        [Parameter(Mandatory = $true)]
        [System.Windows.Controls.TreeView]$TreeView,

        [string[]]$QuickAccessPaths = @(),

        [string]$ExpandToPath = '',

        [scriptblock]$OnFolderSelected = $null
    )

    # Einmalig gecachte, gefrorene Brushes & State am TreeView.Tag ablegen
    if ($null -eq $TreeView.Tag -or -not ($TreeView.Tag.PSObject.Properties['IsFastFolderTree'])) {
        $bc = New-Object System.Windows.Media.BrushConverter
        $bQuick    = $bc.ConvertFromString('#1D4ED8'); $bQuick.Freeze()
        $bJunction = $bc.ConvertFromString('#B45309'); $bJunction.Freeze()
        $bNormal   = $bc.ConvertFromString('#1E293B'); $bNormal.Freeze()

        $state = [pscustomobject]@{
            IsFastFolderTree  = $true
            SuppressSelection = $false
            OnFolderSelected  = $OnFolderSelected
            BrushQuick        = $bQuick
            BrushJunction     = $bJunction
            BrushNormal       = $bNormal
            NodePadding       = New-Object System.Windows.Thickness(2, 2, 4, 2)
        }
        $TreeView.Tag = $state

        # Virtualisierung sicherstellen (auch falls im XAML vergessen)
        [System.Windows.Controls.VirtualizingPanel]::SetIsVirtualizing($TreeView, $true)
        [System.Windows.Controls.VirtualizingPanel]::SetVirtualizationMode($TreeView, [System.Windows.Controls.VirtualizationMode]::Recycling)

        # Ein einziger zentraler Expanded-Handler für den gesamten Baum
        $TreeView.AddHandler(
            [System.Windows.Controls.TreeViewItem]::ExpandedEvent,
            [System.Windows.RoutedEventHandler]{
                param($s, $e)
                $node = $e.OriginalSource
                if ($node -is [System.Windows.Controls.TreeViewItem]) {
                    Populate-FastFolderTreeNode -TreeView $s -Node $node
                }
            }
        )

        # Auswahl-Handler
        $TreeView.add_SelectedItemChanged({
            param($s, $e)
            $st = $s.Tag
            if ($null -eq $st -or $st.SuppressSelection) { return }
            $sel = $s.SelectedItem
            if ($sel -is [System.Windows.Controls.TreeViewItem] -and $sel.Tag -and $sel.Tag -ne '__DUMMY__') {
                $p = [string]$sel.Tag
                if ([System.IO.Directory]::Exists($p) -and $null -ne $st.OnFolderSelected) {
                    & $st.OnFolderSelected $p
                }
            }
        })
    } else {
        if ($null -ne $OnFolderSelected) {
            $TreeView.Tag.OnFolderSelected = $OnFolderSelected
        }
    }

    $st = $TreeView.Tag
    $st.SuppressSelection = $true
    try {
        $TreeView.Items.Clear()

        # 1. Schnellzugriff-Ordner
        foreach ($qp in @($QuickAccessPaths)) {
            if (-not [string]::IsNullOrWhiteSpace($qp) -and [System.IO.Directory]::Exists($qp)) {
                $leaf = [System.IO.Path]::GetFileName($qp.TrimEnd('\'))
                if ([string]::IsNullOrWhiteSpace($leaf)) { $leaf = $qp }
                $qNode = New-FastFolderTreeNode -State $st -Path $qp -DisplayName $leaf -IsQuickAccess
                [void]$TreeView.Items.Add($qNode)
            }
        }

        # 2. Feste Laufwerke sofort (~4 ms), Wechsel-/Netzlaufwerke asynchron nachladen
        $asyncDrives = New-Object 'System.Collections.Generic.List[string]'
        foreach ($drv in [System.IO.DriveInfo]::GetDrives()) {
            if ($drv.DriveType -eq [System.IO.DriveType]::Fixed) {
                try {
                    if ($drv.IsReady) {
                        $lbl = if ($drv.VolumeLabel) { "$($drv.Name.TrimEnd('\')) ($($drv.VolumeLabel))" } else { $drv.Name.TrimEnd('\') }
                        [void]$TreeView.Items.Add((New-FastFolderTreeNode -State $st -Path $drv.RootDirectory.FullName -DisplayName $lbl -IsJunctionHint $false))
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
                $drvTimer.Tag = [pscustomobject]@{ Ps = $ps; Ar = $ar; TreeView = $TreeView }
                $drvTimer.add_Tick({
                    param($s, $e)
                    $ctx = $s.Tag
                    if (-not $ctx.Ar.IsCompleted) { return }
                    $s.Stop()
                    try {
                        $tv = $ctx.TreeView
                        $readyDrives = $ctx.Ps.EndInvoke($ctx.Ar)
                        foreach ($rd in @($readyDrives)) {
                            if ($rd -and $rd.Path) {
                                $exists = $false
                                foreach ($it in $tv.Items) {
                                    if ($it -is [System.Windows.Controls.TreeViewItem] -and
                                        [string]::Equals(([string]$it.Tag).TrimEnd('\'), ([string]$rd.Path).TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
                                        $exists = $true; break
                                    }
                                }
                                if (-not $exists) {
                                    [void]$tv.Items.Add((New-FastFolderTreeNode -State $tv.Tag -Path $rd.Path -DisplayName $rd.Label -IsJunctionHint $false))
                                }
                            }
                        }
                    } catch {} finally {
                        try { $ctx.Ps.Dispose() } catch {}
                    }
                })
                $drvTimer.Start()
            } catch {}
        }

        # 3. Optional bis zum Zielpfad aufklappen
        if (-not [string]::IsNullOrWhiteSpace($ExpandToPath) -and [System.IO.Directory]::Exists($ExpandToPath)) {
            $expanded = $false
            foreach ($rootNode in $TreeView.Items) {
                if ($rootNode -is [System.Windows.Controls.TreeViewItem]) {
                    if (Expand-FastFolderTreeToPath -TreeView $TreeView -Node $rootNode -TargetPath $ExpandToPath) {
                        $expanded = $true
                        break
                    }
                }
            }
            if (-not $expanded -and $TreeView.Items.Count -gt 0) {
                $TreeView.Items[0].IsExpanded = $true
            }
        } elseif ($TreeView.Items.Count -gt 0) {
            $TreeView.Items[0].IsExpanded = $true
        }
    } finally {
        $st.SuppressSelection = $false
    }
}

function New-FastFolderTreeNode {
    param(
        [Parameter(Mandatory = $true)]$State,
        [string]$Path,
        [string]$DisplayName = '',
        [switch]$IsQuickAccess,
        [object]$IsJunctionHint = $null
    )
    $item = New-Object System.Windows.Controls.TreeViewItem
    $item.Tag = $Path
    $item.Padding = $State.NodePadding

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
        $tb.Foreground = $State.BrushQuick
    } elseif ($isJunction) {
        $tb.Text = "🔗 $label"
        $tb.FontWeight = 'SemiBold'
        $tb.Foreground = $State.BrushJunction
        $item.ToolTip = "Ausgelagerter Ordner (Junction): $Path"
    } else {
        $tb.Text = "📁 $label"
        $tb.Foreground = $State.BrushNormal
    }
    $item.Header = $tb

    # Dummy-Kindknoten für Lazy-Loading (0 Extra-Plattenzugriffe beim Anzeigen)
    $dummy = New-Object System.Windows.Controls.TreeViewItem
    $dummy.Tag = '__DUMMY__'
    [void]$item.Items.Add($dummy)

    return $item
}

function Populate-FastFolderTreeNode {
    param(
        [Parameter(Mandatory = $true)][System.Windows.Controls.TreeView]$TreeView,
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
        $arr = $list.ToArray()
        if ($arr.Length -gt 1) {
            $keys = New-Object string[] $arr.Length
            for ($i = 0; $i -lt $arr.Length; $i++) { $keys[$i] = $arr[$i].Name }
            [Array]::Sort($keys, $arr, [System.StringComparer]::CurrentCultureIgnoreCase)
        }
        $st = $TreeView.Tag
        foreach ($sub in $arr) {
            $isJ = (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
            [void]$Node.Items.Add((New-FastFolderTreeNode -State $st -Path $sub.FullName -DisplayName $sub.Name -IsJunctionHint $isJ))
        }
    } catch {}
}

function Expand-FastFolderTreeToPath {
    param(
        [Parameter(Mandatory = $true)][System.Windows.Controls.TreeView]$TreeView,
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
    Populate-FastFolderTreeNode -TreeView $TreeView -Node $Node
    $Node.IsExpanded = $true
    foreach ($child in $Node.Items) {
        if ($child -is [System.Windows.Controls.TreeViewItem] -and $child.Tag -ne '__DUMMY__') {
            if (Expand-FastFolderTreeToPath -TreeView $TreeView -Node $child -TargetPath $targetNorm) { return $true }
        }
    }
    return $false
}

function Find-FastFolderTreeNode {
    param(
        [System.Windows.Controls.ItemCollection]$Items,
        [string]$TargetPath
    )
    $targetNorm = $TargetPath.TrimEnd('\')
    foreach ($it in $Items) {
        if (-not ($it -is [System.Windows.Controls.TreeViewItem]) -or $it.Tag -eq '__DUMMY__') { continue }
        $np = ([string]$it.Tag).TrimEnd('\')
        if ([string]::Equals($np, $targetNorm, [System.StringComparison]::OrdinalIgnoreCase)) { return $it }
        if ($targetNorm.StartsWith($np + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            $found = Find-FastFolderTreeNode -Items $it.Items -TargetPath $targetNorm
            if ($null -ne $found) { return $found }
        }
    }
    return $null
}

function Refresh-FastFolderTreePath {
    param(
        [Parameter(Mandatory = $true)][System.Windows.Controls.TreeView]$TreeView,
        [string]$TargetPath
    )
    if ([string]::IsNullOrWhiteSpace($TargetPath) -or $TreeView.Items.Count -eq 0) { return }
    $st = $TreeView.Tag
    $st.SuppressSelection = $true
    try {
        $node = Find-FastFolderTreeNode -Items $TreeView.Items -TargetPath $TargetPath
        if ($null -ne $node) {
            if ($node.IsExpanded) {
                Populate-FastFolderTreeNode -TreeView $TreeView -Node $node -Force
            }
        } else {
            $parentPath = [System.IO.Path]::GetDirectoryName($TargetPath.TrimEnd('\'))
            if ($parentPath) {
                $pNode = Find-FastFolderTreeNode -Items $TreeView.Items -TargetPath $parentPath
                if ($null -ne $pNode -and $pNode.IsExpanded) {
                    Populate-FastFolderTreeNode -TreeView $TreeView -Node $pNode -Force
                }
            }
        }
    } finally {
        $st.SuppressSelection = $false
    }
}
