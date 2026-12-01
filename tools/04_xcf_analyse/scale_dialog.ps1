#requires -Version 5.1
<#
ctools 04_xcf_analyse – Interaktiver WPF-Dialog: Skalieren & Druckmaß-Rechner
Ermöglicht Umrechnung zwischen cm / mm / px bei Ziel-DPI, Seitenverhältnis-Sperre,
Algorithmus-Wahl (NoHalo / LoHalo / Kubisch / Linear / Keine) und Live-Qualitäts-Ampel.
#>

function Show-ScaleXcfDialog {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][int]$OrigWidth,
        [Parameter(Mandatory = $true)][int]$OrigHeight,
        [double]$OrigDpi = 300.0,
        [string]$PrecisionText = ''
    )

    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase

    $fileName = [System.IO.Path]::GetFileName($FilePath)
    $safeDpi = if ($OrigDpi -ge 10) { [Math]::Round($OrigDpi, 1) } else { 300.0 }
    $origCmW300 = [Math]::Round($OrigWidth * 2.54 / 300.0, 1)
    $origCmH300 = [Math]::Round($OrigHeight * 2.54 / 300.0, 1)
    $aspect = [double]$OrigWidth / [double][Math]::Max(1, $OrigHeight)

    [xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="GIMP Werkstatt – Skalieren &amp; Druckmaß-Rechner"
        Width="560" SizeToContent="Height" ResizeMode="NoResize"
        WindowStartupLocation="CenterScreen" Background="#F8FAFC" FontFamily="Segoe UI">
    <StackPanel Margin="16">
        <!-- Kopf: Ist-Zustand -->
        <Border Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="6" Padding="12,10" Margin="0,0,0,12">
            <StackPanel>
                <TextBlock x:Name="TxtFileName" FontSize="14" FontWeight="SemiBold" Foreground="#0F172A" TextTrimming="CharacterEllipsis"/>
                <TextBlock x:Name="TxtOrigInfo" FontSize="12" Foreground="#475569" Margin="0,3,0,0"/>
            </StackPanel>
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

        <!-- Speicher-Option -->
        <Border Background="#FFFFFF" BorderBrush="#CBD5E1" BorderThickness="1" CornerRadius="6" Padding="10,8" Margin="0,0,0,14">
            <StackPanel>
                <RadioButton x:Name="RadSaveCopy" Content="Als neue Kopie neben Original speichern (empfohlen)" IsChecked="True" FontSize="12" Foreground="#0F172A" Margin="0,0,0,4"/>
                <RadioButton x:Name="RadOverwrite" Content="Original-XCF ersetzen (mit .bak-Backup)" FontSize="12" Foreground="#475569"/>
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
    $radSaveCopy     = $win.FindName('RadSaveCopy')
    $btnCancel       = $win.FindName('BtnCancel')
    $btnOk           = $win.FindName('BtnOk')

    $txtFileName.Text = $fileName
    $txtOrigInfo.Text = "Ist: ${OrigWidth} × ${OrigHeight} px · ${safeDpi} dpi · ${PrecisionText}  |  Bei 300 dpi: ${origCmW300} × ${origCmH300} cm"

    # Presets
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

        # Aspect distortion check
        $targetAspect = [double]$tW / [double][Math]::Max(1, $tH)
        $diffPct = [Math]::Abs(($targetAspect - $aspect) / $aspect) * 100.0
        if ($diffPct -gt 1.5) {
            $propH = [Math]::Round($tW / $aspect, 0)
            $propCmH = [Math]::Round($propH * 2.54 / $dpi, 1)
            $txtAspectWarn.Text = "⚠ Seitenverhältnis weicht um $([Math]::Round($diffPct, 1)) % vom Original ab (Bild wird gestreckt/gestaucht). Proportional zu ${cmW} cm Breite wären ${propCmH} cm Höhe."
            $txtAspectWarn.Visibility = 'Visible'
        } else {
            $txtAspectWarn.Visibility = 'Collapsed'
        }

        # Auto-select best interpolation unless user explicitly picked one
        $scaleX = [double]$tW / [double][Math]::Max(1, $OrigWidth)
        $scaleY = [double]$tH / [double][Math]::Max(1, $OrigHeight)
        $maxScale = [Math]::Max($scaleX, $scaleY)
        $minScale = [Math]::Min($scaleX, $scaleY)
        $pixMult = ([double]$tW * [double]$tH) / ([double][Math]::Max(1, $OrigWidth) * [double][Math]::Max(1, $OrigHeight))

        if (-not $script:UserPickedInterp) {
            $script:SuppressEvents = $true
            if ($maxScale -lt 0.99) {
                $cmbInterp.SelectedIndex = 1 # LoHalo for downscale
            } else {
                $cmbInterp.SelectedIndex = 0 # NoHalo for upscale
            }
            $script:SuppressEvents = $false
        }

        # Effective original DPI on target physical print size
        $effDpiX = $OrigWidth / ([double]$tW / $dpi)
        $effDpiY = $OrigHeight / ([double]$tH / $dpi)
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
            $txtQualityDetail.Text = "Technisch machbar, wird aber sichtbar grobpixelig/matschig und bläht die XCF-Datei gewaltig auf. Besser: Original mit höherer Scanner-Auflösung (600–1200 dpi) neu einscannen, ein kleineres Druckformat wählen oder bei Wandbildern auf 150 dpi reduzieren."
        }
    }

    # Initialize width/height to current size in cm @ 300 dpi
    $script:SuppressEvents = $true
    $txtDpi.Text = ([Math]::Round($safeDpi, 0)).ToString('0')
    $txtWidth.Text  = & $fmtNum (& $fromPx $OrigWidth 'cm' $safeDpi) 'cm'
    $txtHeight.Text = & $fmtNum (& $fromPx $OrigHeight 'cm' $safeDpi) 'cm'
    $script:SuppressEvents = $false
    & $updateCalc

    # Events
    $txtWidth.add_TextChanged({
        if ($script:SuppressEvents) { return }
        if ($chkLockAspect.IsChecked -eq $true) {
            $wVal = & $parseNum $txtWidth.Text
            if ($wVal -gt 0) {
                $script:SuppressEvents = $true
                $txtHeight.Text = & $fmtNum ($wVal / $aspect) (& $getUnit)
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
                $txtWidth.Text = & $fmtNum ($hVal * $aspect) (& $getUnit)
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
            # Long-side preset (e.g. 2048 px)
            if ($OrigWidth -ge $OrigHeight) {
                $txtWidth.Text  = & $fmtNum $pw 'px'
                $txtHeight.Text = & $fmtNum ($pw / $aspect) 'px'
            } else {
                $txtHeight.Text = & $fmtNum $ph 'px'
                $txtWidth.Text  = & $fmtNum ($ph * $aspect) 'px'
            }
        } else {
            # Match orientation to original when aspect is locked
            if ($chkLockAspect.IsChecked -eq $true) {
                $origLandscape = ($OrigWidth -gt $OrigHeight)
                $presetLandscape = ($pw -gt $ph)
                if ($origLandscape -ne $presetLandscape) {
                    $tmp = $pw; $pw = $ph; $ph = $tmp
                }
                $txtWidth.Text  = & $fmtNum $pw $targetUnit
                $txtHeight.Text = & $fmtNum ($pw / $aspect) $targetUnit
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

        $script:ResultObj = @{
            TargetWidth   = [int]$tW
            TargetHeight  = [int]$tH
            TargetDpi     = [double]$dpi
            Interpolation = $interp
            SaveAsCopy    = ($radSaveCopy.IsChecked -eq $true)
            CopySuffix    = $suffix
        }
        $win.DialogResult = $true
        $win.Close()
    })

    $null = $win.ShowDialog()
    return $script:ResultObj
}
