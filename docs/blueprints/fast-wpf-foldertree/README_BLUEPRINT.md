# Blaupause: Blitzschneller WPF-Ordnerbaum (PowerShell 5.1)

Diese Vorlage (`FastFolderTree.ps1`) ist ein eigenständiger, sofort einsatzbereiter Ordnerbaum für Windows PowerShell 5.1 + WPF. Sie löst alle typischen Performance- und Freeze-Probleme von WPF-`TreeView`s auf Windows.

## Nutzung in einem neuen Projekt (Copy & Paste)

### 1. XAML-Snippet
```xml
<TreeView x:Name="FolderTree" BorderThickness="0" Background="Transparent" FontSize="12.5"
          VirtualizingStackPanel.IsVirtualizing="True"
          VirtualizingStackPanel.VirtualizationMode="Recycling"
          ScrollViewer.HorizontalScrollBarVisibility="Auto"
          ScrollViewer.VerticalScrollBarVisibility="Auto"/>
```

### 2. Einbinden in PowerShell (3 Zeilen)
```powershell
. (Join-Path $PSScriptRoot 'FastFolderTree.ps1')

$folderTree = $window.FindName('FolderTree')
Initialize-FastFolderTree -TreeView $folderTree `
    -QuickAccessPaths @('C:\Pfad\Zu\Meinem\Projekt') `
    -ExpandToPath $currentDir `
    -OnFolderSelected { param($selectedPath)
        # Deine Logik bei Ordnerwechsel
        Write-Host "Gewählt: $selectedPath"
    }
```

### 3. Nach Datei-/Ordner-Änderungen aktualisieren (ohne Komplett-Reset)
```powershell
Refresh-FastFolderTreePath -TreeView $folderTree -TargetPath $changedFolder
```

---

## Architektur & Regeln für die KI (Warum es so schnell ist)

Wenn du diesen Baustein anpasst oder in ein anderes Projekt integrierst, halte **alle 6 Regeln** strikt ein:

1. **WPF-Virtualisierung aktivieren:** `VirtualizingStackPanel.IsVirtualizing="True"` und `VirtualizationMode="Recycling"` — sonst rendert WPF alle Kindknoten sofort statt nur die sichtbaren Zeilen.
2. **Kein synchrones `$drv.IsReady` auf Wechsel-/Netzlaufwerken:** Feste Laufwerke (`DriveType::Fixed`) antworten in ~3–4 ms; leere Kartenleser/USB-Slots (`Removable`) oder getrennte Netzlaufwerke (`Network`) blockieren den UI-Thread bis zu **10–15 Sekunden**. Daher `Fixed` sofort laden und `Removable`/`Network` per `[powershell]::Create()` + `BeginInvoke()` + `DispatcherTimer` asynchron nachladen.
3. **Direktes .NET `DirectoryInfo.EnumerateDirectories()` + `[Array]::Sort`:** Niemals `Get-ChildItem | Sort-Object` in UI-Handlern verwenden (5–15× langsamer). Das `ReparsePoint`-Flag (NTFS-Junction) direkt aus `$sub.Attributes` übernehmen → **0 Extra-Syscalls** (`Exists`/`GetAttributes`) pro Knoten.
4. **Gefrorene Brushes & 1 zentraler `ExpandedEvent`-Handler:** Brushes einmalig erzeugen + `.Freeze()`, und statt pro `TreeViewItem` einen eigenen `add_Expanded`-Handler zu registrieren, genau **einen** RoutedEvent-Handler auf dem `TreeView` nutzen.
5. **Kein `.GetNewClosure()` in PowerShell 5.1:** `.GetNewClosure()` isoliert Eventhandler in ein leeres dynamisches Modul und bricht `$script:`-Zugriffe. State immer über `.Tag` übergeben.
6. **Nicht doppelt beim Start initialisieren & kein Voll-Reset bei Refresh:** Beim Fensterstart prüfen (`if ($folderTree.Items.Count -eq 0)`), und nach Dateiaktionen `Refresh-FastFolderTreePath` nutzen statt `Items.Clear()`.

---

## Fertiger Prompt für neue Projekte

> „Lies `FastFolderTree.ps1` und `README_BLUEPRINT.md` in diesem Projekt und binde den Ordnerbaum links in unsere WPF-Oberfläche ein. Verbinde `-OnFolderSelected` mit unserer Ordnerwechsel-Funktion und nutze `Refresh-FastFolderTreePath` statt eines kompletten Baum-Resets.“
