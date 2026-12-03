#requires -Version 5.1
<#
ctools 04_xcf_analyse – Interaktiver WPF-Dialog: Skalieren & Druckmaß-Rechner
Unterstützt XCF, XCF.GZ, PNG, JPG, TIFF, BMP & WebP.
Bietet Live-Umrechnung (cm / mm / px bei Ziel-DPI), Seitenverhältnis-Sperre,
Algorithmus-Wahl (NoHalo / LoHalo / Kubisch / Linear / Keine), Qualitäts-Ampel,
'Andere Datei…'-Auswahl und Direkt-Export als PNG / JPG / TIFF / WebP.
#>

function Get-ScaleImageMeta {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Datei nicht gefunden: $Path"
    }
    $isXcf = ($Path.EndsWith('.xcf', [System.StringComparison]::OrdinalIgnoreCase) -or
              $Path.EndsWith('.xcf.gz', [System.StringComparison]::OrdinalIgnoreCase))

    if ($isXcf) {
        if (-not ('CToolsXcf.XcfReader' -as [type])) {
            $csPath = Join-Path (Split-Path -Parent $PSCommandPath) 'xcf_reader.cs'
            if (Test-Path -LiteralPath $csPath) {
                Add-Type -TypeDefinition ([System.IO.File]::ReadAllText($csPath, [System.Text.Encoding]::UTF8)) -Language CSharp
            }
        }
        $info = [CToolsXcf.XcfReader]::Inspect($Path, $false)
        if (-not $info.IsValid) { throw "XCF konnte nicht gelesen werden: $($info.Error)" }
        return [pscustomobject]@{
            Path          = $Path
            Width         = [int]$info.Width
            Height        = [int]$info.Height
            Dpi           = if ($info.DpiX -ge 10) { [double]$info.DpiX } else { 300.0 }
            PrecisionText = [string]$info.PrecisionText
            IsXcf         = $true
        }
    }

    # Raster image (PNG, JPG, TIFF, BMP, ...) via WPF BitmapDecoder (fast, header-only, preserves DPI)
    Add-Type -AssemblyName PresentationCore
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $dec = [System.Windows.Media.Imaging.BitmapDecoder]::Create(
            $fs,
            [System.Windows.Media.Imaging.BitmapCreateOptions]::DelayCreation,
            [System.Windows.Media.Imaging.BitmapCacheOption]::None
        )
        $frame = $dec.Frames[0]
        $dpi = if ($frame.DpiX -ge 10 -and $frame.DpiX -le 2400) { [Math]::Round($frame.DpiX, 1) } else { 96.0 }
        $extLabel = ([System.IO.Path]::GetExtension($Path).TrimStart('.').ToUpperInvariant())
        return [pscustomobject]@{
            Path          = $Path
            Width         = [int]$frame.PixelWidth
            Height        = [int]$frame.PixelHeight
            Dpi           = [double]$dpi
            PrecisionText = "$extLabel ($($frame.Format.BitsPerPixel)-bit)"
            IsXcf         = $false
        }
    } finally {
        $fs.Dispose()
    }
}

function Show-ScaleFilePicker {
    param([string]$InitialDirectory = '')
    Add-Type -AssemblyName PresentationFramework
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Title = 'Bild oder XCF zum Skalieren auswählen'
    $dlg.Filter = 'Bilder & GIMP (*.png;*.jpg;*.jpeg;*.tif;*.tiff;*.bmp;*.xcf;*.xcf.gz)|*.png;*.jpg;*.jpeg;*.tif;*.tiff;*.bmp;*.xcf;*.xcf.gz|PNG-Dateien (*.png)|*.png|GIMP XCF (*.xcf;*.xcf.gz)|*.xcf;*.xcf.gz|Alle Dateien (*.*)|*.*'
    if ($InitialDirectory -and (Test-Path -LiteralPath $InitialDirectory -PathType Container)) {
        $dlg.InitialDirectory = $InitialDirectory
    }
    if ($dlg.ShowDialog() -eq $true) {
        return $dlg.FileName
    }
    return $null
}

function Show-ScaleXcfDialog {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [int]$OrigWidth = 0,
        [int]$OrigHeight = 0,
        [double]$OrigDpi = 300.0,
        [string]$PrecisionText = ''
    )

    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase

    if ($OrigWidth -le 0 -or $OrigHeight -le 0) {
        $m = Get-ScaleImageMeta -Path $FilePath
        $OrigWidth     = $m.Width
        $OrigHeight    = $m.Height
        $OrigDpi       = $m.Dpi
        $PrecisionText = $m.PrecisionText
    }

    [xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="GIMP Werkstatt – Skalieren &amp; Druckmaß-Rechner"
        Width="580" SizeToContent="Height" ResizeMode="NoResize"
        WindowStartupLocation="CenterScreen" Background="#F8FAFC" FontFamily="Segoe UI">
    <StackPanel Margin="16">
        <!-- Kopf: Ist-Zustand + Andere Datei wählen -->
        <Border Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="6" Padding="12,10" Margin="0,0,0,12">
            <DockPanel>
                <Button x:Name="BtnPickFile" DockPanel.Dock="Right" Content="Andere Datei…" Padding="10,4" Height="28"
                        Margin="10,0,0,0" VerticalAlignment="Center"
                        Background="#EFF6FF" BorderBrush="#93C5FD" Foreground="#1D4ED8" FontSize="12" FontWeight="SemiBold"/>
                <StackPanel>
                    <TextBlock x:Name="TxtFileName" FontSize="14" FontWeight="SemiBold" Foreground="#0F172A" TextTrimming="CharacterEllipsis"/>
                    <TextBlock x:Name="TxtOrigInfo" FontSize="12" Foreground="#475569" Margin="0,3,0,0" TextWrapping="Wrap"/>
                </StackPanel>
            </DockPanel>
        </Border>

        <!-- Presets -->
        <Grid Margin="0,0,0,10">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="125"/>
                <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>
            <TextBlock Text="Schnell-Preset:" VerticalAlignment="Center" FontSize="12.5" Foreground="#334155"/>
            <ComboBox x:Name="CmbPreset" Grid.Column="1" Height="28" FontSize="12.5" VerticalContentAlignment="Center"/>
        </Grid>

        <!-- Ziel-Maße & DPI -->
        <Border Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="6" Padding="12,10" Margin="0,0,0,10">
            <StackPanel>
                <Grid Margin="0,0,0,8">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="95"/>
                        <ColumnDefinition Width="95"/>
                        <ColumnDefinition Width="24"/>
                        <ColumnDefinition Width="95"/>
                        <ColumnDefinition Width="12"/>
                        <ColumnDefinition Width="*"/>
                    </Grid.ColumnDefinitions>
                    <TextBlock Text="Zielgröße:" VerticalAlignment="Center" FontSize="12.5" Foreground="#334155"/>
                    <TextBox x:Name="TxtWidth" Grid.Column="1" Height="28" FontSize="13" VerticalContentAlignment="Center" Padding="6,0"/>
                    <TextBlock Grid.Column="2" Text="×" HorizontalAlignment="Center" VerticalAlignment="Center" FontSize="14" Foreground="#64748B"/>
                    <TextBox x:Name="TxtHeight" Grid.Column="3" Height="28" FontSize="13" VerticalContentAlignment="Center" Padding="6,0"/>
                    <ComboBox x:Name="CmbUnit" Grid.Column="5" Height="28" FontSize="12.5" VerticalContentAlignment="Center">
                        <ComboBoxItem Content="cm" Tag="cm" IsSelected="True"/>
                        <ComboBoxItem Content="mm" Tag="mm"/>
                        <ComboBoxItem Content="px" Tag="px"/>
                    </ComboBox>
                </Grid>

                <Grid Margin="0,0,0,8">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="95"/>
                        <ColumnDefinition Width="95"/>
                        <ColumnDefinition Width="12"/>
                        <ColumnDefinition Width="*"/>
                    </Grid.ColumnDefinitions>
                    <TextBlock Text="Ziel-DPI:" VerticalAlignment="Center" FontSize="12.5" Foreground="#334155"/>
                    <TextBox x:Name="TxtDpi" Grid.Column="1" Height="28" FontSize="13" VerticalContentAlignment="Center" Padding="6,0" Text="300"/>
                    <StackPanel Grid.Column="3" Orientation="Horizontal" VerticalAlignment="Center">
                        <Button x:Name="BtnDpi300" Content="300" Padding="8,3" Margin="0,0,5,0" Background="#EFF6FF" BorderBrush="#93C5FD" Foreground="#1D4ED8" FontSize="11.5"/>
                        <Button x:Name="BtnDpi200" Content="200" Padding="8,3" Margin="0,0,5,0" Background="#F1F5F9" BorderBrush="#CBD5E1" Foreground="#334155" FontSize="11.5"/>
                        <Button x:Name="BtnDpi150" Content="150" Padding="8,3" Margin="0,0,5,0" Background="#F1F5F9" BorderBrush="#CBD5E1" Foreground="#334155" FontSize="11.5"/>
                        <Button x:Name="BtnDpi72"  Content="72"  Padding="8,3" Background="#F1F5F9" BorderBrush="#CBD5E1" Foreground="#334155" FontSize="11.5"/>
                    </StackPanel>
                </Grid>

                <CheckBox x:Name="ChkLockAspect" Content="Seitenverhältnis sperren (keine Verzerrung)" IsChecked="True" FontSize="12" Foreground="#334155" Margin="95,2,0,6"/>

                <Border Background="#F8FAFC" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="4" Padding="8,6">
                    <StackPanel>
                        <TextBlock x:Name="TxtCalcPixels" FontSize="12.5" FontWeight="SemiBold" Foreground="#0F172A"/>
                        <TextBlock x:Name="TxtAspectWarn" FontSize="11.5" Foreground="#B45309" Margin="0,2,0,0" Visibility="Collapsed" TextWrapping="Wrap"/>
                    </StackPanel>
                </Border>
            </StackPanel>
        </Border>

        <!-- Algorithmus -->
        <Grid Margin="0,0,0,10">
            <Grid.ColumnDefinitions>
                <ColumnDefinition Width="125"/>
                <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>
            <TextBlock Text="Algorithmus:" VerticalAlignment="Center" FontSize="12.5" Foreground="#334155"/>
            <ComboBox x:Name="CmbInterp" Grid.Column="1" Height="28" FontSize="12.5" VerticalContentAlignment="Center">
                <ComboBoxItem Content="NoHalo (Empfohlen zum Hochskalieren / Malerei)" Tag="nohalo" IsSelected="True"/>
                <ComboBoxItem Content="LoHalo (Empfohlen zum Verkleinern / Schärfe)" Tag="lohalo"/>
                <ComboBoxItem Content="Kubisch (Klassisch weich)" Tag="cubic"/>
                <ComboBoxItem Content="Linear (Schnell)" Tag="linear"/>
                <ComboBoxItem Content="Keine (Pixel-Art / harte Kanten)" Tag="none"/>
            </ComboBox>
        </Grid>

        <!-- Live Qualitäts-Ampel -->
        <Border x:Name="BoxQuality" Background="#F0FDF4" BorderBrush="#86EFAC" BorderThickness="1" CornerRadius="6" Padding="11,9" Margin="0,0,0,12">
            <StackPanel>
                <TextBlock x:Name="TxtQualityTitle" FontSize="12.5" FontWeight="SemiBold" Foreground="#166534"/>
                <TextBlock x:Name="TxtQualityDetail" FontSize="12" Foreground="#1E293B" TextWrapping="Wrap" Margin="0,3,0,0"/>
            </StackPanel>
        </Border>

        <!-- Ausgabe / Speicher-Option -->
        <Border Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="6" Padding="10,8" Margin="0,0,0,14">
            <StackPanel>
                <DockPanel Margin="0,0,0,6">
                    <RadioButton x:Name="RadExportDirect" Content="Direkt exportieren als:" IsChecked="True" VerticalAlignment="Center" FontSize="12" FontWeight="SemiBold" Foreground="#0F172A" Margin="0,0,10,0"/>
                    <ComboBox x:Name="CmbExportFmt" Height="25" FontSize="12" VerticalContentAlignment="Center">
                        <ComboBoxItem Content="PNG (verlustfrei, mit Transparenz)" Tag="png" IsSelected="True"/>
                        <ComboBoxItem Content="JPG (sRGB, Qualität 92 %, ohne Transparenz)" Tag="jpg"/>
                        <ComboBoxItem Content="TIFF (LZW verlustfrei, Druck)" Tag="tiff"/>
                        <ComboBoxItem Content="WebP (kompakt, Web/Social)" Tag="webp"/>
                    </ComboBox>
                </DockPanel>
                <RadioButton x:Name="RadSaveCopy" Content="Als neue XCF-Kopie neben Original speichern" FontSize="12" Foreground="#334155" Margin="0,0,0,4"/>
                <RadioButton x:Name="RadOverwrite" Content="Original-XCF ersetzen (mit .bak-Backup)" FontSize="12" Foreground="#64748B" Margin="0,0,0,6"/>
                <CheckBox x:Name="ChkOpenExplorer" Content="Erzeugte Datei danach im Explorer zeigen" IsChecked="True" FontSize="11.5" Foreground="#475569"/>
            </StackPanel>
        </Border>

        <!-- Buttons -->
        <DockPanel>
            <Button x:Name="BtnCancel" DockPanel.Dock="Right" Content="Abbrechen" Width="105" Height="32" Margin="8,0,0,0"
                    Background="#FFFFFF" BorderBrush="#CBD5E1" Foreground="#334155" FontSize="12.5"/>
            <Button x:Name="BtnOk" DockPanel.Dock="Right" Content="Jetzt mit GIMP skalieren" Padding="16,0" Height="32"
                    Background="#1D4ED8" BorderBrush="#1E40AF" Foreground="#FFFFFF" FontWeight="SemiBold" FontSize="12.5"/>
            <Grid/>
        </DockPanel>
    </StackPanel>
</Window>
"@

    $reader = New-Object System.Xml.XmlNodeReader $xaml
    $win = [Windows.Markup.XamlReader]::Load($reader)

    $btnPickFile     = $win.FindName('BtnPickFile')
    $txtFileName     = $win.FindName('TxtFileName')
    $txtOrigInfo     = $win.FindName('TxtOrigInfo')
    $cmbPreset       = $win.FindName('CmbPreset')
    $txtWidth        = $win.FindName('TxtWidth')
    $txtHeight       = $win.FindName('TxtHeight')
    $cmbUnit         = $win.FindName('CmbUnit')
    $txtDpi          = $win.FindName('TxtDpi')
    $btnDpi300       = $win.FindName('BtnDpi300')
    $btnDpi200       = $win.FindName('BtnDpi200')
    $btnDpi150       = $win.FindName('BtnDpi150')
    $btnDpi72        = $win.FindName('BtnDpi72')
    $chkLockAspect   = $win.FindName('ChkLockAspect')
    $txtCalcPixels   = $win.FindName('TxtCalcPixels')
    $txtAspectWarn   = $win.FindName('TxtAspectWarn')
    $cmbInterp       = $win.FindName('CmbInterp')
    $boxQuality      = $win.FindName('BoxQuality')
    $txtQualityTitle = $win.FindName('TxtQualityTitle')
    $txtQualityDetail= $win.FindName('TxtQualityDetail')
    $radExportDirect = $win.FindName('RadExportDirect')
    $cmbExportFmt    = $win.FindName('CmbExportFmt')
    $radSaveCopy     = $win.FindName('RadSaveCopy')
    $radOverwrite    = $win.FindName('RadOverwrite')
    $chkOpenExplorer = $win.FindName('ChkOpenExplorer')
    $btnCancel       = $win.FindName('BtnCancel')
    $btnOk           = $win.FindName('BtnOk')

    # Mutable state for the currently loaded file (updated when 'Andere Datei…' is clicked)
    $script:CurPath       = $FilePath
    $script:CurOrigW      = [int]$OrigWidth
    $script:CurOrigH      = [int]$OrigHeight
    $script:CurOrigDpi    = if ($OrigDpi -ge 10) { [Math]::Round($OrigDpi, 1) } else { 300.0 }
    $script:CurPrecText   = $PrecisionText
    $script:CurAspect     = [double]$OrigWidth / [double][Math]::Max(1, $OrigHeight)
    $script:CurIsXcf      = ($FilePath.EndsWith('.xcf', [System.StringComparison]::OrdinalIgnoreCase) -or $FilePath.EndsWith('.xcf.gz', [System.StringComparison]::OrdinalIgnoreCase))

    $presets = @(
        @{ Label = '— Freie Eingabe —';                               Unit = '';   W = 0;    H = 0;    Dpi = 0 }
        @{ Label = 'DIN A5 (14,8 × 21,0 cm @ 300 dpi)';               Unit = 'cm'; W = 14.8; H = 21.0; Dpi = 300 }
        @{ Label = 'DIN A4 (21,0 × 29,7 cm @ 300 dpi)';               Unit = 'cm'; W = 21.0; H = 29.7; Dpi = 300 }
        @{ Label = 'DIN A3 (29,7 × 42,0 cm @ 300 dpi)';               Unit = 'cm'; W = 29.7; H = 42.0; Dpi = 300 }
        @{ Label = 'DIN A2 (42,0 × 59,4 cm @ 300 dpi)';               Unit = 'cm'; W = 42.0; H = 59.4; Dpi = 300 }
        @{ Label = 'Poster 50 × 70 cm (@ 300 dpi)';                   Unit = 'cm'; W = 50.0; H = 70.0; Dpi = 300 }
        @{ Label = 'Poster 50 × 70 cm (@ 200 dpi – Wandbild)';        Unit = 'cm'; W = 50.0; H = 70.0; Dpi = 200 }
        @{ Label = 'Poster 70 × 100 cm (@ 300 dpi)';                  Unit = 'cm'; W = 70.0; H = 100.0; Dpi = 300 }
        @{ Label = 'Poster 70 × 100 cm (@ 150 dpi – Wandbild)';       Unit = 'cm'; W = 70.0; H = 100.0; Dpi = 150 }
        @{ Label = '★ print24 Klappkarte A6 offen (21,4 × 15,2 cm)';  Unit = 'cm'; W = 21.4; H = 15.2; Dpi = 300 }
        @{ Label = '★ print24 Lesezeichen (5,6 × 15,2 cm inkl. 2mm)'; Unit = 'cm'; W = 5.6;  H = 15.2; Dpi = 300 }
        @{ Label = '★ print24 Geschenkanhänger (8,9 × 5,9 cm)';       Unit = 'cm'; W = 8.9;  H = 5.9;  Dpi = 300 }
        @{ Label = 'Social Media / Web (2048 px lange Seite @ 72 dpi)'; Unit = 'px'; W = 2048; H = 2048; Dpi = 72 }
    )
    foreach ($pr in $presets) {
        $ci = New-Object System.Windows.Controls.ComboBoxItem
        $ci.Content = $pr.Label
        $ci.Tag = $pr
        [void]$cmbPreset.Items.Add($ci)
    }
    $cmbPreset.SelectedIndex = 0

    $script:SuppressEvents = $false
    $script:UserPickedInterp = $false
    $script:LastUnit = 'cm'
    $script:ResultObj = $null
    $bc = New-Object System.Windows.Media.BrushConverter

    $parseNum = {
        param([string]$s)
        if ([string]::IsNullOrWhiteSpace($s)) { return 0.0 }
        $norm = $s.Trim().Replace(',', '.')
        $v = 0.0
        if ([double]::TryParse($norm, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v)) {
            return $v
        }
        return 0.0
    }

    $fmtNum = {
        param([double]$v, [string]$unit)
        if ($unit -eq 'px') { return ([Math]::Round($v, 0)).ToString('0') }
        return ([Math]::Round($v, 1)).ToString('0.0', [System.Globalization.CultureInfo]::GetCultureInfo('de-DE'))
    }

    $getUnit = {
        if ($cmbUnit.SelectedItem -and $cmbUnit.SelectedItem.Tag) { return [string]$cmbUnit.SelectedItem.Tag }
        return 'cm'
    }

    $toPx = {
        param([double]$val, [string]$unit, [double]$dpi)
        if ($unit -eq 'px') { return [int][Math]::Max(1, [Math]::Round($val, 0)) }
        if ($unit -eq 'mm') { return [int][Math]::Max(1, [Math]::Round($val * $dpi / 25.4, 0)) }
        return [int][Math]::Max(1, [Math]::Round($val * $dpi / 2.54, 0))
    }

    $fromPx = {
        param([int]$px, [string]$unit, [double]$dpi)
        if ($unit -eq 'px') { return [double]$px }
        if ($unit -eq 'mm') { return ([double]$px * 25.4 / $dpi) }
        return ([double]$px * 2.54 / $dpi)
    }

    $updateCalc = {
        $unit = & $getUnit
        $dpi = & $parseNum $txtDpi.Text
        if ($dpi -lt 10) { $dpi = 300.0 }
        $wVal = & $parseNum $txtWidth.Text
        $hVal = & $parseNum $txtHeight.Text

        if ($wVal -le 0 -or $hVal -le 0) {
            $txtCalcPixels.Text = 'Bitte gültige Breite und Höhe eingeben.'
            $btnOk.IsEnabled = $false
            return
        }
        $btnOk.IsEnabled = $true

        $tW = & $toPx $wVal $unit $dpi
        $tH = & $toPx $hVal $unit $dpi
        $cmW = [Math]::Round($tW * 2.54 / $dpi, 1)
        $cmH = [Math]::Round($tH * 2.54 / $dpi, 1)

        $txtCalcPixels.Text = "Ziel: ${tW} × ${tH} px  (${cmW} × ${cmH} cm bei $([Math]::Round($dpi, 0)) dpi)"

        $targetAspect = [double]$tW / [double][Math]::Max(1, $tH)
        $diffPct = [Math]::Abs(($targetAspect - $script:CurAspect) / $script:CurAspect) * 100.0
        if ($diffPct -gt 1.5) {
            $propH = [Math]::Round($tW / $script:CurAspect, 0)
            $propCmH = [Math]::Round($propH * 2.54 / $dpi, 1)
            $txtAspectWarn.Text = "⚠ Seitenverhältnis weicht um $([Math]::Round($diffPct, 1)) % vom Original ab (Bild wird gestreckt/gestaucht). Proportional zu ${cmW} cm Breite wären ${propCmH} cm Höhe."
            $txtAspectWarn.Visibility = 'Visible'
        } else {
            $txtAspectWarn.Visibility = 'Collapsed'
        }

        $scaleX = [double]$tW / [double][Math]::Max(1, $script:CurOrigW)
        $scaleY = [double]$tH / [double][Math]::Max(1, $script:CurOrigH)
        $maxScale = [Math]::Max($scaleX, $scaleY)
        $minScale = [Math]::Min($scaleX, $scaleY)
        $pixMult = ([double]$tW * [double]$tH) / ([double][Math]::Max(1, $script:CurOrigW) * [double][Math]::Max(1, $script:CurOrigH))

        if (-not $script:UserPickedInterp) {
            $script:SuppressEvents = $true
            if ($maxScale -lt 0.99) {
                $cmbInterp.SelectedIndex = 1 # LoHalo
            } else {
                $cmbInterp.SelectedIndex = 0 # NoHalo
            }
            $script:SuppressEvents = $false
        }

        $effDpiX = $script:CurOrigW / ([double]$tW / $dpi)
        $effDpiY = $script:CurOrigH / ([double]$tH / $dpi)
        $effDpi = [int][Math]::Round([Math]::Min($effDpiX, $effDpiY), 0)
        $facTxt = ('{0:N2}×' -f $maxScale)
        $pixTxt = ('{0:N1}×' -f $pixMult)

        if ($tW -gt 40000 -or $tH -gt 40000) {
            $boxQuality.Background = $bc.ConvertFromString('#FEF2F2')
            $boxQuality.BorderBrush = $bc.ConvertFromString('#FCA5A5')
            $txtQualityTitle.Foreground = $bc.ConvertFromString('#991B1B')
            $txtQualityTitle.Text = "❗ Extrem riesige Pixelmaße (${tW} × ${tH} px)!"
            $txtQualityDetail.Text = "Das würde mehrere Gigabyte RAM verschlingen. Für große Poster ab 1 m Betrachtungsabstand reichen in der Regel 150 dpi völlig aus!"
        } elseif ($maxScale -le 1.25) {
            $boxQuality.Background = $bc.ConvertFromString('#F0FDF4')
            $boxQuality.BorderBrush = $bc.ConvertFromString('#86EFAC')
            $txtQualityTitle.Foreground = $bc.ConvertFromString('#166534')
            if ($minScale -lt 0.98) {
                $txtQualityTitle.Text = "✓ Top-Qualität – Verkleinerung (${facTxt}, effektiv ${effDpi} dpi)"
                $txtQualityDetail.Text = "Gestochen scharf für Druck & Web. Empfohlener Algorithmus: LoHalo."
            } else {
                $txtQualityTitle.Text = "✓ Top-Qualität (${facTxt}, effektiv ${effDpi} dpi)"
                $txtQualityDetail.Text = "Nahezu Originalgröße – gestochen scharf selbst bei Karten aus nächster Nähe."
            }
        } elseif ($maxScale -le 2.0) {
            $boxQuality.Background = $bc.ConvertFromString('#FFFBEB')
            $boxQuality.BorderBrush = $bc.ConvertFromString('#FCD34D')
            $txtQualityTitle.Foreground = $bc.ConvertFromString('#92400E')
            $txtQualityTitle.Text = "ℹ Moderates Hochskalieren (${facTxt}, effektiv ${effDpi} dpi · ${pixTxt} Pixel)"
            $txtQualityDetail.Text = "Gut machbar – besonders bei Aquarell/Malerei oder Prints ab ~0,5–1 m Betrachtungsabstand sehr ansehnlich. Empfehlung: NoHalo."
        } elseif ($maxScale -le 3.0) {
            $boxQuality.Background = $bc.ConvertFromString('#FFF7ED')
            $boxQuality.BorderBrush = $bc.ConvertFromString('#FDBA74')
            $txtQualityTitle.Foreground = $bc.ConvertFromString('#9A3412')
            $txtQualityTitle.Text = "⚠ Grenzbereich (${facTxt} vergrößert · nur ~${effDpi} echte dpi · ${pixTxt} Pixel)"
            $txtQualityDetail.Text = "Aus der Hand (z. B. Grußkarte) wird es sichtbar weich. Für große Wandbilder (ab 1,5 m Abstand) oft noch akzeptabel – Tipp: Ziel-DPI auf 150–200 dpi senken spart massiv Speicherplatz!"
        } else {
            $boxQuality.Background = $bc.ConvertFromString('#FEF2F2')
            $boxQuality.BorderBrush = $bc.ConvertFromString('#FCA5A5')
            $txtQualityTitle.Foreground = $bc.ConvertFromString('#991B1B')
            $txtQualityTitle.Text = "❗ Eher keine gute Idee (${facTxt} vergrößert · nur ~${effDpi} echte dpi · ${pixTxt} Pixel!)"
            $txtQualityDetail.Text = "Technisch machbar, wird aber sichtbar grobpixelig/matschig und bläht die Datei gewaltig auf. Besser: Original mit höherer Scanner-Auflösung (600–1200 dpi) neu einscannen, ein kleineres Druckformat wählen oder bei Wandbildern auf 150 dpi reduzieren."
        }
    }

    $applyLoadedFileToUi = {
        $script:SuppressEvents = $true
        $txtFileName.Text = [System.IO.Path]::GetFileName($script:CurPath)
        $txtFileName.ToolTip = $script:CurPath
        $cmW300 = [Math]::Round($script:CurOrigW * 2.54 / 300.0, 1)
        $cmH300 = [Math]::Round($script:CurOrigH * 2.54 / 300.0, 1)
        $txtOrigInfo.Text = "Ist: $($script:CurOrigW) × $($script:CurOrigH) px · $($script:CurOrigDpi) dpi · $($script:CurPrecText)  |  Bei 300 dpi: ${cmW300} × ${cmH300} cm"

        $cmbPreset.SelectedIndex = 0
        $cmbUnit.SelectedIndex = 0
        $script:LastUnit = 'cm'
        $script:UserPickedInterp = $false

        $initDpi = if ($script:CurOrigDpi -ge 10) { $script:CurOrigDpi } else { 300.0 }
        $txtDpi.Text = ([Math]::Round($initDpi, 0)).ToString('0')
        $txtWidth.Text  = & $fmtNum (& $fromPx $script:CurOrigW 'cm' $initDpi) 'cm'
        $txtHeight.Text = & $fmtNum (& $fromPx $script:CurOrigH 'cm' $initDpi) 'cm'

        # Enable XCF overwrite only when source is XCF; default to direct PNG export
        $radOverwrite.IsEnabled = $script:CurIsXcf
        if (-not $script:CurIsXcf) {
            $radExportDirect.IsChecked = $true
        }
        $script:SuppressEvents = $false
        & $updateCalc
    }

    & $applyLoadedFileToUi

    # Events
    $btnPickFile.add_Click({
        $picked = Show-ScaleFilePicker -InitialDirectory (Split-Path -Parent $script:CurPath)
        if (-not $picked) { return }
        try {
            $meta = Get-ScaleImageMeta -Path $picked
            $script:CurPath     = $meta.Path
            $script:CurOrigW    = $meta.Width
            $script:CurOrigH    = $meta.Height
            $script:CurOrigDpi  = $meta.Dpi
            $script:CurPrecText = $meta.PrecisionText
            $script:CurAspect   = [double]$meta.Width / [double][Math]::Max(1, $meta.Height)
            $script:CurIsXcf    = $meta.IsXcf
            & $applyLoadedFileToUi
        } catch {
            [System.Windows.MessageBox]::Show("Datei konnte nicht geladen werden:`n$($_.Exception.Message)", 'Skalieren', 'OK', 'Warning') | Out-Null
        }
    })

    $txtWidth.add_TextChanged({
        if ($script:SuppressEvents) { return }
        if ($chkLockAspect.IsChecked -eq $true) {
            $wVal = & $parseNum $txtWidth.Text
            if ($wVal -gt 0) {
                $script:SuppressEvents = $true
                $txtHeight.Text = & $fmtNum ($wVal / $script:CurAspect) (& $getUnit)
                $script:SuppressEvents = $false
            }
        }
        & $updateCalc
    })

    $txtHeight.add_TextChanged({
        if ($script:SuppressEvents) { return }
        if ($chkLockAspect.IsChecked -eq $true) {
            $hVal = & $parseNum $txtHeight.Text
            if ($hVal -gt 0) {
                $script:SuppressEvents = $true
                $txtWidth.Text = & $fmtNum ($hVal * $script:CurAspect) (& $getUnit)
                $script:SuppressEvents = $false
            }
        }
        & $updateCalc
    })

    $txtDpi.add_TextChanged({
        if ($script:SuppressEvents) { return }
        & $updateCalc
    })

    $btnDpi300.add_Click({ $txtDpi.Text = '300' })
    $btnDpi200.add_Click({ $txtDpi.Text = '200' })
    $btnDpi150.add_Click({ $txtDpi.Text = '150' })
    $btnDpi72.add_Click({  $txtDpi.Text = '72'  })

    $cmbUnit.add_SelectionChanged({
        if ($script:SuppressEvents) { return }
        $newUnit = & $getUnit
        $dpi = & $parseNum $txtDpi.Text; if ($dpi -lt 10) { $dpi = 300.0 }
        $wPx = & $toPx (& $parseNum $txtWidth.Text) $script:LastUnit $dpi
        $hPx = & $toPx (& $parseNum $txtHeight.Text) $script:LastUnit $dpi
        $script:LastUnit = $newUnit
        $script:SuppressEvents = $true
        $txtWidth.Text  = & $fmtNum (& $fromPx $wPx $newUnit $dpi) $newUnit
        $txtHeight.Text = & $fmtNum (& $fromPx $hPx $newUnit $dpi) $newUnit
        $script:SuppressEvents = $false
        & $updateCalc
    })

    $cmbInterp.add_SelectionChanged({
        if ($script:SuppressEvents) { return }
        $script:UserPickedInterp = $true
    })

    $cmbExportFmt.add_SelectionChanged({
        if ($script:SuppressEvents) { return }
        $radExportDirect.IsChecked = $true
    })

    $cmbPreset.add_SelectionChanged({
        if ($script:SuppressEvents) { return }
        $pr = $cmbPreset.SelectedItem.Tag
        if (-not $pr -or -not $pr.Unit) { return }

        $script:SuppressEvents = $true
        $targetUnit = [string]$pr.Unit
        $script:LastUnit = $targetUnit
        for ($i = 0; $i -lt $cmbUnit.Items.Count; $i++) {
            if ([string]$cmbUnit.Items[$i].Tag -eq $targetUnit) { $cmbUnit.SelectedIndex = $i; break }
        }
        $txtDpi.Text = ([int]$pr.Dpi).ToString()

        $pw = [double]$pr.W
        $ph = [double]$pr.H
        if ($targetUnit -eq 'px' -and $pw -eq $ph) {
            if ($script:CurOrigW -ge $script:CurOrigH) {
                $txtWidth.Text  = & $fmtNum $pw 'px'
                $txtHeight.Text = & $fmtNum ($pw / $script:CurAspect) 'px'
            } else {
                $txtHeight.Text = & $fmtNum $ph 'px'
                $txtWidth.Text  = & $fmtNum ($ph * $script:CurAspect) 'px'
            }
        } else {
            if ($chkLockAspect.IsChecked -eq $true) {
                $origLandscape = ($script:CurOrigW -gt $script:CurOrigH)
                $presetLandscape = ($pw -gt $ph)
                if ($origLandscape -ne $presetLandscape) {
                    $tmp = $pw; $pw = $ph; $ph = $tmp
                }
                $txtWidth.Text  = & $fmtNum $pw $targetUnit
                $txtHeight.Text = & $fmtNum ($pw / $script:CurAspect) $targetUnit
            } else {
                $txtWidth.Text  = & $fmtNum $pw $targetUnit
                $txtHeight.Text = & $fmtNum $ph $targetUnit
            }
        }
        $script:SuppressEvents = $false
        & $updateCalc
    })

    $btnCancel.add_Click({
        $script:ResultObj = $null
        $win.DialogResult = $false
        $win.Close()
    })

    $btnOk.add_Click({
        $unit = & $getUnit
        $dpi = & $parseNum $txtDpi.Text; if ($dpi -lt 10) { $dpi = 300.0 }
        $tW = & $toPx (& $parseNum $txtWidth.Text) $unit $dpi
        $tH = & $toPx (& $parseNum $txtHeight.Text) $unit $dpi
        $interp = if ($cmbInterp.SelectedItem -and $cmbInterp.SelectedItem.Tag) { [string]$cmbInterp.SelectedItem.Tag } else { 'nohalo' }
        $cmW = [Math]::Round($tW * 2.54 / $dpi, 0)
        $cmH = [Math]::Round($tH * 2.54 / $dpi, 0)
        $suffix = if ($unit -eq 'px') { "_${tW}x${tH}px" } else { "_${cmW}x${cmH}cm_$([Math]::Round($dpi, 0))dpi" }

        $outMode = if ($radExportDirect.IsChecked -eq $true) { 'export' }
                   elseif ($radOverwrite.IsChecked -eq $true -and $script:CurIsXcf) { 'xcf_overwrite' }
                   else { 'xcf_copy' }
        $expFmt = if ($cmbExportFmt.SelectedItem -and $cmbExportFmt.SelectedItem.Tag) { [string]$cmbExportFmt.SelectedItem.Tag } else { 'png' }

        $script:ResultObj = @{
            SourcePath     = $script:CurPath
            TargetWidth    = [int]$tW
            TargetHeight   = [int]$tH
            TargetDpi      = [double]$dpi
            Interpolation  = $interp
            OutputMode     = $outMode
            ExportFormat   = $expFmt
            CopySuffix     = $suffix
            OpenInExplorer = ($chkOpenExplorer.IsChecked -eq $true)
        }
        $win.DialogResult = $true
        $win.Close()
    })

    $null = $win.ShowDialog()
    return $script:ResultObj
}
