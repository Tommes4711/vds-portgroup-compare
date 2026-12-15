<#
.SYNOPSIS
    Vergleicht die Portgruppen-Einstellungen (Traffic Shaping, Teaming/Failover, LAG-Nutzung)
    aller Distributed Switches (vDS) in einem vCenter und gibt Abweichungen aus.

.DESCRIPTION
    Das Script:
      1. Verbindet sich mit dem vCenter (falls noch keine Session besteht)
      2. Sammelt alle Portgruppen (ohne Uplink-Portgruppen) aller vDS im vCenter
      3. Kategorisiert sie anhand des vDS-/Portgruppennamens in: Produktion Tenant-A,
         Produktion Tenant-B, Backend, Backup, VMAdmin
         (Portgruppen, die zu keinem Muster passen, werden separat als "nicht kategorisiert"
         aufgelistet und nicht in die Analyse einbezogen)
      4. Ermittelt pro Kategorie die häufigste Konfiguration (Traffic Shaping In/Out,
         Teaming-Policy, Notify Switches, Rolling Order, Beacon Probing, LAG-Nutzung)
         als "Basis-Einstellung"
      5. Prüft zusätzlich die harte Regel: Produktion/Backend/Backup sollen LAG nutzen,
         VMAdmin nicht
      6. Gibt alle Abweichungen farbig mit Detail-Diff in der Konsole aus

    Reine Lese-/Analyse-Operation - es werden keine Änderungen an der vCenter-Konfiguration
    vorgenommen.

.PARAMETER VCenterServer
    Optional. FQDN/IP des vCenter Servers. Wird abgefragt, falls nicht angegeben
    und keine bestehende Verbindung existiert.

.PARAMETER ReferenceConfigPath
    Optional. Pfad zur lesbaren Referenz-Konfigdatei (JSON), in der je vCenter/Kategorie
    die Soll-Werte der gewählten Referenz-Portgruppe gespeichert werden. Standard:
    .\Compare-VDPortgroupSettings.ReferenceConfig.json im Script-Verzeichnis (Fallback:
    %TEMP%, falls der Ordner nicht beschreibbar ist).

.EXAMPLE
    .\Compare-VDPortgroupSettings.ps1

.EXAMPLE
    .\Compare-VDPortgroupSettings.ps1 -VCenterServer vcenter01.contoso.local

.NOTES
    Autor: Tommes4711
    Benötigt: VMware.PowerCLI Module (VMware.VimAutomation.Core, VMware.VimAutomation.Vds)
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$VCenterServer,

    [Parameter(Mandatory = $false)]
    [string]$ReferenceConfigPath
)

#region Konsolen-Encoding --------------------------------------------------------

# Sicherstellen, dass Umlaute in der Konsole korrekt dargestellt werden (Windows PowerShell
# 5.1 nutzt sonst oft die System-Codepage statt UTF-8, wodurch ä/ö/ü/ß verstümmelt werden).
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
}
catch {
    # In manchen Hosts (z.B. ISE) nicht änderbar - dann einfach ignorieren
}

#endregion -----------------------------------------------------------------------

#region Kategorie-Muster ----------------------------------------------------------

# Anpassbar: Regex-Muster zur Erkennung der Kategorie anhand des Portgruppennamens.
# Reihenfolge relevant - erstes Match gewinnt.
$CategoryPatterns = [ordered]@{
    'Produktion Tenant-A' = '(?i)(?=.*Tenant-?A)(?=.*Produktion)'
    'Produktion Tenant-B' = '(?i)(?=.*Tenant-?B)(?=.*Produktion)'
    'Produktion'          = '(?i)(^|[_\-])(Produktion|Prod)([_\-]|$)'
    'Backend'             = '(?i)(^|[_\-])(Backend)([_\-]|$)'
    'Backup'              = '(?i)(^|[_\-])(Backup)([_\-]|$)'
    'VMAdmin'             = '(?i)(^|[_\-])(VM[\-]?Admin|VMAdm)([_\-]|$)'
}

# Harte Regel: soll diese Kategorie LAG/LACP nutzen?
$CategoryExpectedLag = @{
    'Produktion Tenant-A' = $true
    'Produktion Tenant-B' = $true
    'Produktion'          = $true
    'Backend'             = $true
    'Backup'              = $true
    'VMAdmin'             = $false
}

# Portgruppen, deren NAME auf eines dieser Muster passt, werden komplett von der Analyse
# ausgeschlossen (z.B. automatisch von vCenter angelegte Quarantäne-Portgruppen).
$ExcludeNamePatterns = @(
    '(?i)quarantine'
)

#endregion -----------------------------------------------------------------------

#region Hilfsfunktionen -------------------------------------------------------

function Write-Section {
    param([string]$Text)
    Write-Host ""
    Write-Host "=== $Text ===" -ForegroundColor Cyan
}

function Select-SingleItem {
    <#
        Zeigt eine nummerierte Liste an und lässt genau ein Element auswählen.
        Gibt das ausgewählte Objekt zurück.
    #>
    param(
        [Parameter(Mandatory = $true)] [array]$Items,
        [Parameter(Mandatory = $true)] [string]$DisplayProperty,
        [Parameter(Mandatory = $true)] [string]$Prompt
    )

    if (-not $Items -or $Items.Count -eq 0) {
        throw "Keine Elemente zur Auswahl vorhanden."
    }

    for ($i = 0; $i -lt $Items.Count; $i++) {
        $label = $Items[$i].$DisplayProperty
        Write-Host ("  [{0}] {1}" -f ($i + 1), $label)
    }

    while ($true) {
        $selection = Read-Host $Prompt
        if ($selection -match '^\d+$') {
            $idx = [int]$selection - 1
            if ($idx -ge 0 -and $idx -lt $Items.Count) {
                return $Items[$idx]
            }
        }
        Write-Host "Ungültige Auswahl, bitte Zahl zwischen 1 und $($Items.Count) eingeben." -ForegroundColor Yellow
    }
}

function Get-PortgroupCategory {
    <#
        Ermittelt die Kategorie primär über den vDS-Namen (zuverlässiger, da die
        Namenskonvention der vDS die Kategorie meist eindeutig enthält, z.B.
        "..._Backend_vDS", "..._VMAdmin_vDS"). Fallback auf den Portgruppennamen,
        falls der vDS-Name zu keinem Muster passt.
    #>
    param(
        [string]$PortgroupName,
        [string]$VDSwitchName
    )

    foreach ($cat in $CategoryPatterns.Keys) {
        if ($VDSwitchName -match $CategoryPatterns[$cat]) {
            return $cat
        }
    }

    foreach ($cat in $CategoryPatterns.Keys) {
        if ($PortgroupName -match $CategoryPatterns[$cat]) {
            return $cat
        }
    }

    return $null
}

function Get-VDSwitchLagNames {
    <#
        Liefert die Namen der am vDS konfigurierten LACP LAGs (Link Aggregation Groups).
    #>
    param(
        [Parameter(Mandatory = $true)] $VDSwitch
    )

    $lagConfig = $VDSwitch.ExtensionData.Config.LacpGroupConfig
    if ($lagConfig) {
        return @($lagConfig | Select-Object -ExpandProperty Name)
    }
    return @()
}

function Get-VlanDisplay {
    <#
        Liefert eine lesbare Kurzform der VLAN-Konfiguration einer Portgruppe.
        Nur zur Anzeige/Information, nicht Teil der Abweichungsprüfung.
    #>
    param($VlanConfig)

    if (-not $VlanConfig) { return "-" }

    $typeName = $VlanConfig.GetType().Name

    if ($typeName -like '*TrunkVlanSpec*') {
        $ranges = $VlanConfig.VlanId | ForEach-Object {
            if ($_.Start -eq $_.End) { "$($_.Start)" } else { "$($_.Start)-$($_.End)" }
        }
        return "Trunk($($ranges -join ','))"
    }
    elseif ($typeName -like '*PvlanSpec*') {
        return "PVLAN $($VlanConfig.PvlanId)"
    }
    elseif ($typeName -like '*VlanIdSpec*') {
        return "$($VlanConfig.VlanId)"
    }
    else {
        return "-"
    }
}

function Format-Mbit {
    <#
        Formatiert einen Bandbreitenwert (Bit/s aus der vSphere API) als Mbit/s.
    #>
    param($BitsPerSecond)

    if ($null -eq $BitsPerSecond) { return "-" }
    return "$([math]::Round($BitsPerSecond / 1000000, 2)) Mbit/s"
}

function Get-TeamingPolicyGuiLabel {
    <#
        Übersetzt den rohen vSphere API Policy-String in die Bezeichnung, wie sie im
        (englischen) vSphere Client unter "Load Balancing" angezeigt wird.
    #>
    param([string]$RawPolicy)

    switch ($RawPolicy) {
        'loadbalance_srcid'     { return 'Route based on originating virtual port' }
        'loadbalance_ip'        { return 'Route based on IP hash' }
        'loadbalance_srcmac'    { return 'Route based on source MAC hash' }
        'loadbalance_loadbased' { return 'Route based on physical NIC load' }
        'failover_explicit'     { return 'Use explicit failover order' }
        default                 { return $RawPolicy }
    }
}

function Get-FailureDetectionLabel {
    <#
        Übersetzt CheckBeacon (bool) in die Bezeichnung des GUI-Felds
        "Network Failure Detection".
    #>
    param([bool]$CheckBeacon)

    if ($CheckBeacon) { return 'Beacon probing' }
    else { return 'Link status only' }
}

function Get-PortgroupSettingsSummary {
    <#
        Extrahiert die für den Vergleich relevanten Einstellungen (Shaping, Teaming, LAG)
        einer Portgruppe in ein flaches, gut vergleichbares Objekt.
    #>
    param(
        [Parameter(Mandatory = $true)] $Portgroup,
        [Parameter(Mandatory = $true)] [string]$VDSwitchName,
        [Parameter(Mandatory = $false)] [AllowNull()] [array]$VDSwitchLagNames = @()
    )

    if ($null -eq $VDSwitchLagNames) { $VDSwitchLagNames = @() }

    $cfg     = $Portgroup.ExtensionData.Config.DefaultPortConfig
    $shapeIn = $cfg.InShapingPolicy
    $shapeOut = $cfg.OutShapingPolicy
    $teaming = $cfg.UplinkTeamingPolicy

    $activeUplinks  = @()
    $standbyUplinks = @()
    if ($teaming -and $teaming.UplinkPortOrder) {
        if ($null -ne $teaming.UplinkPortOrder.ActiveUplinkPort) {
            $activeUplinks = @($teaming.UplinkPortOrder.ActiveUplinkPort | Where-Object { $_ })
        }
        if ($null -ne $teaming.UplinkPortOrder.StandbyUplinkPort) {
            $standbyUplinks = @($teaming.UplinkPortOrder.StandbyUplinkPort | Where-Object { $_ })
        }
    }

    $usesLag = $false
    foreach ($u in (@($activeUplinks) + @($standbyUplinks))) {
        if ($VDSwitchLagNames -contains $u) { $usesLag = $true; break }
    }

    [PSCustomObject]@{
        Name               = $Portgroup.Name
        VDSwitch           = $VDSwitchName
        Vlan               = Get-VlanDisplay -VlanConfig $cfg.Vlan

        ShapingInEnabled   = [bool]$shapeIn.Enabled.Value
        ShapingInAvgBW     = $shapeIn.AverageBandwidth.Value
        ShapingInPeakBW    = $shapeIn.PeakBandwidth.Value
        ShapingInBurst     = $shapeIn.BurstSize.Value

        ShapingOutEnabled  = [bool]$shapeOut.Enabled.Value
        ShapingOutAvgBW    = $shapeOut.AverageBandwidth.Value
        ShapingOutPeakBW   = $shapeOut.PeakBandwidth.Value
        ShapingOutBurst    = $shapeOut.BurstSize.Value

        TeamingPolicy      = $teaming.Policy.Value
        NotifySwitches     = [bool]$teaming.NotifySwitches.Value
        RollingOrder       = [bool]$teaming.RollingOrder.Value
        BeaconProbing      = [bool]$teaming.FailureCriteria.CheckBeacon.Value

        ActiveUplinkCount  = @($activeUplinks).Count
        StandbyUplinkCount = @($standbyUplinks).Count
        UsesLag            = $usesLag
    }
}

function Compare-Field {
    <#
        Vergleicht ein einzelnes Feld zwischen einer Portgruppe und der Referenz-Einstellung.
        Gibt IMMER ein Ergebnis-Objekt zurück (Label/Ist-/Referenz-Wert/IsMatch) - auch bei
        Übereinstimmung - damit die finale Ausgabe ALLE Felder zeigen kann (übereinstimmende
        grün, abweichende gelb).
    #>
    param(
        [string]$FieldLabel,
        $ActualValue,
        $BaselineValue,
        [string]$FormatAs = 'Plain'   # 'Plain', 'YesNo', 'Mbit', 'TeamingPolicy', 'FailureDetection'
    )

    $isMatch = ("$ActualValue" -eq "$BaselineValue")

    switch ($FormatAs) {
        'YesNo' {
            $actualDisplay   = if ($ActualValue)   { 'Yes' } else { 'No' }
            $baselineDisplay = if ($BaselineValue) { 'Yes' } else { 'No' }
        }
        'Mbit' {
            $actualDisplay   = Format-Mbit $ActualValue
            $baselineDisplay = Format-Mbit $BaselineValue
        }
        'TeamingPolicy' {
            $actualDisplay   = Get-TeamingPolicyGuiLabel -RawPolicy $ActualValue
            $baselineDisplay = Get-TeamingPolicyGuiLabel -RawPolicy $BaselineValue
        }
        'FailureDetection' {
            $actualDisplay   = Get-FailureDetectionLabel -CheckBeacon $ActualValue
            $baselineDisplay = Get-FailureDetectionLabel -CheckBeacon $BaselineValue
        }
        default {
            $actualDisplay   = $ActualValue
            $baselineDisplay = $BaselineValue
        }
    }

    return [PSCustomObject]@{
        Label    = $FieldLabel
        Actual   = $actualDisplay
        Baseline = $baselineDisplay
        IsMatch  = $isMatch
    }
}

function Get-TeamingPolicyRawValue {
    <#
        Rückübersetzung: GUI-Bezeichnung (Load Balancing) -> roher vSphere API Policy-String.
        Gegenstück zu Get-TeamingPolicyGuiLabel.
    #>
    param([string]$GuiLabel)

    switch ($GuiLabel) {
        'Route based on originating virtual port' { return 'loadbalance_srcid' }
        'Route based on IP hash'                  { return 'loadbalance_ip' }
        'Route based on source MAC hash'          { return 'loadbalance_srcmac' }
        'Route based on physical NIC load'        { return 'loadbalance_loadbased' }
        'Use explicit failover order'             { return 'failover_explicit' }
        default                                   { return $GuiLabel }
    }
}

function Get-FailureDetectionRawValue {
    <#
        Rückübersetzung: GUI-Bezeichnung (Network Failure Detection) -> CheckBeacon (bool).
        Gegenstück zu Get-FailureDetectionLabel.
    #>
    param([string]$GuiLabel)
    return ($GuiLabel -eq 'Beacon probing')
}

function ConvertFrom-MbitString {
    <#
        Wandelt eine "X Mbit/s"-Anzeige zurück in Bit/s (long). Gegenstück zu Format-Mbit.
    #>
    param([string]$MbitString)

    if (-not $MbitString -or $MbitString -eq '-') { return $null }
    $numPart = ($MbitString -replace '[^0-9.,]', '') -replace ',', '.'
    if (-not $numPart) { return $null }
    return [long]([double]$numPart * 1000000)
}

function Get-SettingValue {
    <#
        Liest einen einzelnen Wert aus dem Settings-Array (Label/Value-Paare) einer
        gespeicherten Referenz.
    #>
    param($Settings, [string]$Label)

    $match = @($Settings | Where-Object { $_.Label -eq $Label }) | Select-Object -First 1
    if ($match) { return $match.Value }
    return $null
}

function ConvertTo-ReferenceSettingsArray {
    <#
        Baut aus einem Portgruppen-Summary-Objekt die lesbare Settings-Liste (GUI-Begriffe/
        -Werte) für die Referenz-Konfigdatei.
    #>
    param($Summary)

    return @(
        [PSCustomObject]@{ Label = "Traffic Shaping In - Enabled";           Value = $(if ($Summary.ShapingInEnabled) { 'Yes' } else { 'No' }) }
        [PSCustomObject]@{ Label = "Traffic Shaping In - Average Bandwidth"; Value = (Format-Mbit $Summary.ShapingInAvgBW) }
        [PSCustomObject]@{ Label = "Traffic Shaping In - Peak Bandwidth";    Value = (Format-Mbit $Summary.ShapingInPeakBW) }
        [PSCustomObject]@{ Label = "Traffic Shaping In - Burst Size";        Value = "$($Summary.ShapingInBurst)" }
        [PSCustomObject]@{ Label = "Traffic Shaping Out - Enabled";          Value = $(if ($Summary.ShapingOutEnabled) { 'Yes' } else { 'No' }) }
        [PSCustomObject]@{ Label = "Traffic Shaping Out - Average Bandwidth"; Value = (Format-Mbit $Summary.ShapingOutAvgBW) }
        [PSCustomObject]@{ Label = "Traffic Shaping Out - Peak Bandwidth";   Value = (Format-Mbit $Summary.ShapingOutPeakBW) }
        [PSCustomObject]@{ Label = "Traffic Shaping Out - Burst Size";       Value = "$($Summary.ShapingOutBurst)" }
        [PSCustomObject]@{ Label = "Load Balancing";                        Value = (Get-TeamingPolicyGuiLabel -RawPolicy $Summary.TeamingPolicy) }
        [PSCustomObject]@{ Label = "Notify Switches";                       Value = $(if ($Summary.NotifySwitches) { 'Yes' } else { 'No' }) }
        [PSCustomObject]@{ Label = "Failback";                              Value = $(if (-not $Summary.RollingOrder) { 'Yes' } else { 'No' }) }
        [PSCustomObject]@{ Label = "Network Failure Detection";             Value = (Get-FailureDetectionLabel -CheckBeacon $Summary.BeaconProbing) }
        [PSCustomObject]@{ Label = "Uses LAG";                              Value = $(if ($Summary.UsesLag) { 'Yes' } else { 'No' }) }
        [PSCustomObject]@{ Label = "Active Uplinks";                        Value = "$($Summary.ActiveUplinkCount)" }
        [PSCustomObject]@{ Label = "Standby Uplinks";                       Value = "$($Summary.StandbyUplinkCount)" }
    )
}

function ConvertFrom-ReferenceEntry {
    <#
        Baut aus einem gespeicherten Referenz-Eintrag (lesbare Settings-Liste) wieder ein
        internes Vergleichsobjekt im selben Format wie Get-PortgroupSettingsSummary, damit
        es direkt als Baseline in Compare-Field verwendet werden kann.
    #>
    param($Entry)

    $s = $Entry.Settings

    return [PSCustomObject]@{
        Name               = $Entry.SourcePortgroup
        VDSwitch           = $Entry.SourceVDSwitch
        Vlan               = "-"
        ShapingInEnabled   = (Get-SettingValue $s "Traffic Shaping In - Enabled")  -eq 'Yes'
        ShapingInAvgBW     = ConvertFrom-MbitString (Get-SettingValue $s "Traffic Shaping In - Average Bandwidth")
        ShapingInPeakBW    = ConvertFrom-MbitString (Get-SettingValue $s "Traffic Shaping In - Peak Bandwidth")
        ShapingInBurst     = [long](Get-SettingValue $s "Traffic Shaping In - Burst Size")
        ShapingOutEnabled  = (Get-SettingValue $s "Traffic Shaping Out - Enabled") -eq 'Yes'
        ShapingOutAvgBW    = ConvertFrom-MbitString (Get-SettingValue $s "Traffic Shaping Out - Average Bandwidth")
        ShapingOutPeakBW   = ConvertFrom-MbitString (Get-SettingValue $s "Traffic Shaping Out - Peak Bandwidth")
        ShapingOutBurst    = [long](Get-SettingValue $s "Traffic Shaping Out - Burst Size")
        TeamingPolicy      = Get-TeamingPolicyRawValue (Get-SettingValue $s "Load Balancing")
        NotifySwitches     = (Get-SettingValue $s "Notify Switches") -eq 'Yes'
        RollingOrder       = -not ((Get-SettingValue $s "Failback") -eq 'Yes')
        BeaconProbing      = Get-FailureDetectionRawValue (Get-SettingValue $s "Network Failure Detection")
        ActiveUplinkCount  = [int](Get-SettingValue $s "Active Uplinks")
        StandbyUplinkCount = [int](Get-SettingValue $s "Standby Uplinks")
        UsesLag            = (Get-SettingValue $s "Uses LAG") -eq 'Yes'
    }
}

function Import-ReferenceConfig {
    <#
        Lädt die lesbare Referenz-Konfigdatei (JSON, Struktur: vCenter -> Kategorie -> Eintrag).
        Gibt bei Fehlern/fehlender Datei ein leeres Hashtable zurück.
    #>
    param([string]$Path)

    $config = @{}
    if (Test-Path -Path $Path) {
        try {
            $loaded = Get-Content -Path $Path -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            foreach ($vcProp in $loaded.PSObject.Properties) {
                $catHash = @{}
                foreach ($catProp in $vcProp.Value.PSObject.Properties) {
                    $catHash[$catProp.Name] = $catProp.Value
                }
                $config[$vcProp.Name] = $catHash
            }
        }
        catch {
            Write-Host "Konnte Referenz-Konfigdatei nicht laden ($($_.Exception.Message)) - starte ohne gespeicherte Referenzen." -ForegroundColor Yellow
        }
    }
    return $config
}

function Save-ReferenceConfig {
    <#
        Speichert die Referenz-Konfiguration (lesbare Settings je vCenter/Kategorie) als JSON-Datei.
    #>
    param(
        [hashtable]$Config,
        [string]$Path
    )

    try {
        $Config | ConvertTo-Json -Depth 8 | Set-Content -Path $Path -Encoding UTF8 -ErrorAction Stop
    }
    catch {
        Write-Host "Konnte Referenz-Konfigdatei nicht speichern ($($_.Exception.Message))." -ForegroundColor Yellow
    }
}

function ConvertTo-HtmlSafe {
    <#
        Escaped Sonderzeichen (&, <, >) für die sichere Einbettung in HTML.
    #>
    param($Text)
    if ($null -eq $Text) { return '' }
    return ([string]$Text) -replace '&', '&amp;' -replace '<', '&lt;' -replace '>', '&gt;'
}

function Export-HtmlReport {
    <#
        Erstellt einen HTML-Report der Analyse (inkl. Grün/Gelb-Färbung wie in der Konsole)
        zur Weitergabe, z.B. per Mail oder Ablage.
    #>
    param(
        [array]$SummaryTable,
        [array]$Deviations,
        [array]$SelectedCategories,
        [string]$VCenterName,
        [string]$Path
    )

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('<!DOCTYPE html>')
    [void]$sb.AppendLine('<html lang="de"><head><meta charset="UTF-8">')
    [void]$sb.AppendLine("<title>vDS Portgruppen-Vergleich - $(ConvertTo-HtmlSafe $VCenterName)</title>")
    [void]$sb.AppendLine('<style>')
    [void]$sb.AppendLine('body { font-family: "Segoe UI", Arial, sans-serif; margin: 24px; color: #222; }')
    [void]$sb.AppendLine('h1 { font-size: 20px; margin-bottom: 4px; }')
    [void]$sb.AppendLine('h2 { font-size: 16px; color: #0b5ed7; margin-top: 32px; border-bottom: 1px solid #ccc; padding-bottom: 4px; }')
    [void]$sb.AppendLine('h3 { font-size: 14px; color: #b02a37; margin-bottom: 4px; }')
    [void]$sb.AppendLine('table { border-collapse: collapse; margin-bottom: 16px; }')
    [void]$sb.AppendLine('th, td { border: 1px solid #ccc; padding: 4px 10px; text-align: left; font-size: 13px; }')
    [void]$sb.AppendLine('th { background: #f0f0f0; }')
    [void]$sb.AppendLine('tr.match { background: #d4edda; }')
    [void]$sb.AppendLine('tr.mismatch { background: #fff3cd; }')
    [void]$sb.AppendLine('.meta { color: #666; font-size: 12px; margin-bottom: 20px; }')
    [void]$sb.AppendLine('</style></head><body>')
    [void]$sb.AppendLine('<h1>vDS Portgruppen-Einstellungsvergleich</h1>')
    [void]$sb.AppendLine("<div class='meta'>vCenter: $(ConvertTo-HtmlSafe $VCenterName) &nbsp;|&nbsp; Erstellt: $timestamp &nbsp;|&nbsp; Kategorien: $(ConvertTo-HtmlSafe ($SelectedCategories -join ', '))</div>")

    [void]$sb.AppendLine('<h2>Zusammenfassung</h2>')
    [void]$sb.AppendLine('<table><tr><th>Kategorie</th><th>Gesamt</th><th>Abweichungen</th></tr>')
    foreach ($row in $SummaryTable) {
        [void]$sb.AppendLine("<tr><td>$(ConvertTo-HtmlSafe $row.Kategorie)</td><td>$($row.Gesamt)</td><td>$($row.Abweichungen)</td></tr>")
    }
    [void]$sb.AppendLine('</table>')

    if ($Deviations.Count -gt 0) {
        [void]$sb.AppendLine('<h2>Abweichungen im Detail</h2>')
        foreach ($cat in $SelectedCategories) {
            $catDev = @($Deviations | Where-Object { $_.Kategorie -eq $cat } | Sort-Object VDSwitch, Name)
            if ($catDev.Count -eq 0) { continue }

            [void]$sb.AppendLine("<h2>$(ConvertTo-HtmlSafe $cat)</h2>")
            foreach ($d in $catDev) {
                [void]$sb.AppendLine("<h3>$(ConvertTo-HtmlSafe $d.Name) (vDS: $(ConvertTo-HtmlSafe $d.VDSwitch), VLAN: $(ConvertTo-HtmlSafe $d.Vlan))</h3>")
                [void]$sb.AppendLine('<table><tr><th>Field</th><th>Actual</th><th>Reference</th></tr>')
                foreach ($fr in $d.FieldResults) {
                    $cls = if ($fr.IsMatch) { 'match' } else { 'mismatch' }
                    [void]$sb.AppendLine("<tr class='$cls'><td>$(ConvertTo-HtmlSafe $fr.Label)</td><td>$(ConvertTo-HtmlSafe $fr.Actual)</td><td>$(ConvertTo-HtmlSafe $fr.Baseline)</td></tr>")
                }
                [void]$sb.AppendLine('</table>')
            }
        }
    }
    else {
        [void]$sb.AppendLine('<p>Keine Abweichungen gefunden.</p>')
    }

    [void]$sb.AppendLine('</body></html>')

    try {
        $sb.ToString() | Set-Content -Path $Path -Encoding UTF8 -ErrorAction Stop
        return $true
    }
    catch {
        Write-Host "Konnte HTML-Report nicht speichern ($($_.Exception.Message))." -ForegroundColor Red
        return $false
    }
}

#endregion ---------------------------------------------------------------------

#region Modul & Verbindung ------------------------------------------------------

Write-Section "Vorbereitung"

$requiredModules = @('VMware.VimAutomation.Core', 'VMware.VimAutomation.Vds')
$missingModules = @()

foreach ($mod in $requiredModules) {
    if (-not (Get-Module -ListAvailable -Name $mod)) {
        $missingModules += $mod
    }
}

if ($missingModules.Count -gt 0) {
    Write-Host "Folgende benötigte PowerCLI Module wurden nicht gefunden: $($missingModules -join ', ')" -ForegroundColor Red
    Write-Host "Installation z.B. mit:" -ForegroundColor Red
    Write-Host "  Install-Module -Name VMware.PowerCLI -Scope CurrentUser" -ForegroundColor Red
    return
}

try {
    Import-Module VMware.VimAutomation.Core -ErrorAction Stop | Out-Null
    Import-Module VMware.VimAutomation.Vds -ErrorAction Stop | Out-Null
}
catch {
    Write-Host "Fehler beim Import der PowerCLI Module: $($_.Exception.Message)" -ForegroundColor Red
    return
}

Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Confirm:$false | Out-Null

$existingConnection = $global:DefaultVIServer
if (-not $existingConnection -or -not $existingConnection.IsConnected) {
    if (-not $VCenterServer) {
        $VCenterServer = Read-Host "vCenter Server (FQDN/IP)"
    }
    Write-Host "Verbinde mit $VCenterServer ..."
    Connect-VIServer -Server $VCenterServer -ErrorAction Stop | Out-Null
}
else {
    Write-Host "Bestehende Verbindung zu $($existingConnection.Name) wird verwendet." -ForegroundColor Green
}

$vcName = $global:DefaultVIServer.Name

# Lesbare Referenz-Konfigdatei (JSON) laden - enthält je vCenter/Kategorie die zuletzt
# gewählte Referenz-Portgruppe UND deren tatsächliche Soll-Werte in GUI-Begriffen,
# damit die Datei auch ohne Script-Lauf inspizierbar/dokumentierend ist.
if (-not $ReferenceConfigPath) {
    $refDir = $PSScriptRoot
    if (-not $refDir -or -not (Test-Path -Path $refDir -PathType Container)) {
        $refDir = $env:TEMP
    }
    $ReferenceConfigPath = Join-Path -Path $refDir -ChildPath "Compare-VDPortgroupSettings.ReferenceConfig.json"
}
$referenceConfig = Import-ReferenceConfig -Path $ReferenceConfigPath

#endregion -----------------------------------------------------------------------

#region Daten sammeln --------------------------------------------------------------

$allVDS = @(Get-VDSwitch -ErrorAction Stop | Sort-Object Name)

if ($allVDS.Count -eq 0) {
    Write-Host "Keine vDS im vCenter gefunden. Abbruch." -ForegroundColor Red
    return
}

$lagNamesByVDS = @{}
$allSummaries  = @()
$totalVDS      = $allVDS.Count
$vdsIndex      = 0

foreach ($vds in $allVDS) {
    $vdsIndex++
    Write-Progress -Activity "Sammle Portgruppen-Daten" -Status "$($vds.Name) ($vdsIndex / $totalVDS)" -PercentComplete (($vdsIndex / $totalVDS) * 100)

    # Wichtig: explizit in @() wrappen! Sonst "entrollt" PowerShell ein leeres Array beim
    # Function-Return zu $null statt zu einem echten leeren Array (klassische PS-Falle).
    $lagNamesByVDS[$vds.Name] = @(Get-VDSwitchLagNames -VDSwitch $vds)

    $pgs = Get-VDPortgroup -VDSwitch $vds | Where-Object { -not $_.IsUplink }
    foreach ($pg in $pgs) {
        $allSummaries += Get-PortgroupSettingsSummary -Portgroup $pg -VDSwitchName $vds.Name -VDSwitchLagNames $lagNamesByVDS[$vds.Name]
    }
}

Write-Progress -Activity "Sammle Portgruppen-Daten" -Completed

# Ausschlussfilter anwenden (z.B. Quarantäne-Portgruppen)
$excludedSummaries = @($allSummaries | Where-Object {
    $name = $_.Name
    ($ExcludeNamePatterns | Where-Object { $name -match $_ }).Count -gt 0
})
if ($excludedSummaries.Count -gt 0) {
    $allSummaries = @($allSummaries | Where-Object {
        $name = $_.Name
        ($ExcludeNamePatterns | Where-Object { $name -match $_ }).Count -eq 0
    })
}

# Kategorie zuordnen
foreach ($s in $allSummaries) {
    $s | Add-Member -MemberType NoteProperty -Name Category -Value (Get-PortgroupCategory -PortgroupName $s.Name -VDSwitchName $s.VDSwitch) -Force
}

$categorized   = @($allSummaries | Where-Object { $_.Category })
$uncategorized = @($allSummaries | Where-Object { -not $_.Category })

Write-Host "Gefunden: $($allVDS.Count) vDS, $($allSummaries.Count) Portgruppen ($($excludedSummaries.Count) ausgeschlossen, $($uncategorized.Count) nicht kategorisiert)" -ForegroundColor DarkGray

if ($uncategorized.Count -gt 0) {
    Write-Host ""
    Write-Host "--- Nicht kategorisierte Portgruppen: $($uncategorized.Count) (nicht analysiert) ---" -ForegroundColor DarkGray
    foreach ($item in ($uncategorized | Sort-Object VDSwitch, Name)) {
        Write-Host "  - $($item.Name) (vDS: $($item.VDSwitch))" -ForegroundColor DarkGray
    }
}

#endregion -----------------------------------------------------------------------

#region Kategorie-Auswahl & Analyse (wiederholbar, ohne Daten neu zu laden) --------

$runAgain = $true

while ($runAgain) {

Write-Section "Kategorie-Auswahl"

$categoryCounts = @{}
foreach ($cat in $CategoryPatterns.Keys) {
    $categoryCounts[$cat] = @($categorized | Where-Object { $_.Category -eq $cat }).Count
}

$categoryOptions = @()
foreach ($cat in $CategoryPatterns.Keys) {
    if ($categoryCounts[$cat] -gt 0) {
        $categoryOptions += [PSCustomObject]@{ Label = "$cat ($($categoryCounts[$cat]) Portgruppen)"; Value = $cat }
    }
}

if ($categoryOptions.Count -eq 0) {
    Write-Host "Keine kategorisierbaren Portgruppen gefunden. Abbruch." -ForegroundColor Red
    return
}

$categoryOptions += [PSCustomObject]@{ Label = "Alle Kategorien"; Value = 'Alle' }

$selectedCategoryOption = Select-SingleItem -Items $categoryOptions -DisplayProperty Label -Prompt "Welche Kategorie möchtest du analysieren?"

$selectedCategories = if ($selectedCategoryOption.Value -eq 'Alle') {
    @($CategoryPatterns.Keys | Where-Object { $categoryCounts[$_] -gt 0 })
}
else {
    @($selectedCategoryOption.Value)
}

#endregion -----------------------------------------------------------------------

#region Analyse pro Kategorie -------------------------------------------------------

Write-Section "Analyse"

$summaryTable = @()
$allDeviations = @()

foreach ($cat in $selectedCategories) {

    $catItems = @($categorized | Where-Object { $_.Category -eq $cat })

    Write-Host ""
    Write-Host "--- Kategorie: $($cat.ToUpper()) ($($catItems.Count) Portgruppe(n)) ---" -ForegroundColor Cyan

    if ($catItems.Count -eq 0) {
        Write-Host "  Keine Portgruppen in dieser Kategorie gefunden." -ForegroundColor DarkGray
        $summaryTable += [PSCustomObject]@{ Kategorie = $cat; Gesamt = 0; Abweichungen = 0 }
        continue
    }

    $expectedLag = $CategoryExpectedLag[$cat]
    Write-Host "  Erwartete LAG-Nutzung: $(if ($expectedLag) { 'Ja' } else { 'Nein' })"

    # Referenz-Portgruppe festlegen: gespeicherte Referenz-Konfig anbieten, sonst live wählen
    $savedEntry = $null
    if ($referenceConfig.ContainsKey($vcName) -and $referenceConfig[$vcName].ContainsKey($cat)) {
        $savedEntry = $referenceConfig[$vcName][$cat]
    }
    $baseline = $null

    if ($catItems.Count -eq 1) {
        $baseline = $catItems[0]
        Write-Host "  Nur eine Portgruppe in dieser Kategorie - wird automatisch als Referenz verwendet." -ForegroundColor Green
    }
    elseif ($savedEntry) {
        Write-Host "  Gespeicherte Referenz-Konfig gefunden (Quelle: '$($savedEntry.SourcePortgroup)', vDS: '$($savedEntry.SourceVDSwitch)', gespeichert am $($savedEntry.SavedAt)):" -ForegroundColor Green
        foreach ($setting in $savedEntry.Settings) {
            Write-Host ("    {0,-40} {1}" -f $setting.Label, $setting.Value) -ForegroundColor DarkGray
        }
        $keepChoice = Read-Host "  Diese gespeicherte Referenz-Konfig verwenden? (J = ja / N = neue Referenz-Portgruppe live wählen)"
        if ($keepChoice -match '^[jJyY]') {
            $baseline = ConvertFrom-ReferenceEntry -Entry $savedEntry
        }
    }

    if (-not $baseline) {
        $refOptions = @($catItems | Sort-Object VDSwitch, Name | ForEach-Object {
            [PSCustomObject]@{ Label = "$($_.Name)  (vDS: $($_.VDSwitch), VLAN: $($_.Vlan))"; Item = $_ }
        })
        $refChoice = Select-SingleItem -Items $refOptions -DisplayProperty Label -Prompt "  Referenz-Portgruppe für Kategorie '$cat' wählen"
        $baseline = $refChoice.Item
    }

    if (-not $referenceConfig.ContainsKey($vcName)) { $referenceConfig[$vcName] = @{} }
    $referenceConfig[$vcName][$cat] = [PSCustomObject]@{
        SourcePortgroup = $baseline.Name
        SourceVDSwitch  = $baseline.VDSwitch
        SavedAt         = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
        Settings        = ConvertTo-ReferenceSettingsArray -Summary $baseline
    }

    Write-Host "  Referenz: '$($baseline.Name)' (vDS: $($baseline.VDSwitch))" -ForegroundColor Green
    Write-Host "    Traffic Shaping In:  Enabled=$(if($baseline.ShapingInEnabled){'Yes'}else{'No'}), Avg=$(Format-Mbit $baseline.ShapingInAvgBW), Peak=$(Format-Mbit $baseline.ShapingInPeakBW), Burst=$($baseline.ShapingInBurst)"
    Write-Host "    Traffic Shaping Out: Enabled=$(if($baseline.ShapingOutEnabled){'Yes'}else{'No'}), Avg=$(Format-Mbit $baseline.ShapingOutAvgBW), Peak=$(Format-Mbit $baseline.ShapingOutPeakBW), Burst=$($baseline.ShapingOutBurst)"
    Write-Host "    Load Balancing:            $(Get-TeamingPolicyGuiLabel -RawPolicy $baseline.TeamingPolicy)"
    Write-Host "    Notify Switches:           $(if($baseline.NotifySwitches){'Yes'}else{'No'})"
    Write-Host "    Failback:                  $(if(-not $baseline.RollingOrder){'Yes'}else{'No'})"
    Write-Host "    Network Failure Detection: $(Get-FailureDetectionLabel -CheckBeacon $baseline.BeaconProbing)"
    Write-Host "    LAG verwendet:             $(if($baseline.UsesLag){'Yes'}else{'No'})"
    Write-Host "    Active/Standby Uplinks:    $($baseline.ActiveUplinkCount) / $($baseline.StandbyUplinkCount)"

    if ($baseline.UsesLag -ne $expectedLag) {
        Write-Host "  Achtung: Die gewählte Referenz-Portgruppe selbst verletzt die LAG-Regel für diese Kategorie!" -ForegroundColor Magenta
    }

    $baselineKey = "$($baseline.Name)|$($baseline.VDSwitch)"
    $deviatingItems = @()

    foreach ($item in ($catItems | Sort-Object VDSwitch, Name)) {
        $key = "$($item.Name)|$($item.VDSwitch)"
        if ($key -eq $baselineKey) { continue }

        $fieldResults = @()

        $fieldResults += [PSCustomObject]@{
            Label    = "LAG"
            Actual   = $(if ($item.UsesLag) { 'Yes' } else { 'No' })
            Baseline = $(if ($expectedLag) { 'Yes' } else { 'No' })
            IsMatch  = ($item.UsesLag -eq $expectedLag)
        }

        $fieldResults += Compare-Field -FieldLabel "Traffic Shaping In - Enabled"  -ActualValue $item.ShapingInEnabled  -BaselineValue $baseline.ShapingInEnabled  -FormatAs YesNo
        $fieldResults += Compare-Field -FieldLabel "Traffic Shaping In - Avg"      -ActualValue $item.ShapingInAvgBW    -BaselineValue $baseline.ShapingInAvgBW    -FormatAs Mbit
        $fieldResults += Compare-Field -FieldLabel "Traffic Shaping In - Peak"     -ActualValue $item.ShapingInPeakBW   -BaselineValue $baseline.ShapingInPeakBW   -FormatAs Mbit
        $fieldResults += Compare-Field -FieldLabel "Traffic Shaping In - Burst"    -ActualValue $item.ShapingInBurst    -BaselineValue $baseline.ShapingInBurst
        $fieldResults += Compare-Field -FieldLabel "Traffic Shaping Out - Enabled" -ActualValue $item.ShapingOutEnabled -BaselineValue $baseline.ShapingOutEnabled -FormatAs YesNo
        $fieldResults += Compare-Field -FieldLabel "Traffic Shaping Out - Avg"     -ActualValue $item.ShapingOutAvgBW   -BaselineValue $baseline.ShapingOutAvgBW   -FormatAs Mbit
        $fieldResults += Compare-Field -FieldLabel "Traffic Shaping Out - Peak"    -ActualValue $item.ShapingOutPeakBW  -BaselineValue $baseline.ShapingOutPeakBW  -FormatAs Mbit
        $fieldResults += Compare-Field -FieldLabel "Traffic Shaping Out - Burst"   -ActualValue $item.ShapingOutBurst   -BaselineValue $baseline.ShapingOutBurst
        $fieldResults += Compare-Field -FieldLabel "Load Balancing"                -ActualValue $item.TeamingPolicy     -BaselineValue $baseline.TeamingPolicy     -FormatAs TeamingPolicy
        $fieldResults += Compare-Field -FieldLabel "Notify Switches"               -ActualValue $item.NotifySwitches    -BaselineValue $baseline.NotifySwitches    -FormatAs YesNo
        $fieldResults += Compare-Field -FieldLabel "Failback"                      -ActualValue (-not $item.RollingOrder) -BaselineValue (-not $baseline.RollingOrder) -FormatAs YesNo
        $fieldResults += Compare-Field -FieldLabel "Network Failure Detection"     -ActualValue $item.BeaconProbing     -BaselineValue $baseline.BeaconProbing     -FormatAs FailureDetection
        $fieldResults += Compare-Field -FieldLabel "Active Uplinks (Count)"        -ActualValue $item.ActiveUplinkCount -BaselineValue $baseline.ActiveUplinkCount
        $fieldResults += Compare-Field -FieldLabel "Standby Uplinks (Count)"       -ActualValue $item.StandbyUplinkCount -BaselineValue $baseline.StandbyUplinkCount

        $hasDeviation = (@($fieldResults | Where-Object { -not $_.IsMatch })).Count -gt 0

        if ($hasDeviation) {
            $deviatingItems += $item
            $allDeviations += [PSCustomObject]@{
                Kategorie    = $cat
                Name         = $item.Name
                VDSwitch     = $item.VDSwitch
                Vlan         = $item.Vlan
                FieldResults = $fieldResults
            }
        }
    }

    Write-Host ""
    if ($deviatingItems.Count -eq 0) {
        Write-Host "  Keine Abweichungen gefunden." -ForegroundColor Green
    }
    else {
        Write-Host "  Abweichungen: $($deviatingItems.Count) Portgruppe(n) - Details siehe Abschnitt 'Abweichungen im Detail' am Ende" -ForegroundColor Yellow
    }

    $summaryTable += [PSCustomObject]@{
        Kategorie    = $cat
        Gesamt       = $catItems.Count
        Abweichungen = $deviatingItems.Count
    }
}

#endregion -----------------------------------------------------------------------

#region Zusammenfassung -------------------------------------------------------------

Write-Section "Zusammenfassung"

$summaryTable | Format-Table -AutoSize | Out-String | Write-Host

$totalDeviations = ($summaryTable | Measure-Object -Property Abweichungen -Sum).Sum
if ($totalDeviations -eq 0) {
    Write-Host "Keine Abweichungen in allen Kategorien gefunden." -ForegroundColor Green
}
else {
    Write-Host "Gesamt Abweichungen: $totalDeviations" -ForegroundColor Yellow

    Write-Section "Abweichungen im Detail"

    foreach ($cat in $selectedCategories) {
        $catDeviations = @($allDeviations | Where-Object { $_.Kategorie -eq $cat } | Sort-Object VDSwitch, Name)
        if ($catDeviations.Count -eq 0) { continue }

        Write-Host ""
        Write-Host "  Kategorie: $($cat.ToUpper())" -ForegroundColor Cyan

        foreach ($d in $catDeviations) {
            Write-Host ""
            Write-Host "    $($d.Name)  (vDS: $($d.VDSwitch), VLAN: $($d.Vlan))" -ForegroundColor Red
            Write-Host ("        {0,-30} {1,-45} {2}" -f "Field", "Actual", "Reference") -ForegroundColor DarkGray
            Write-Host ("        {0,-30} {1,-45} {2}" -f "-----", "------", "---------") -ForegroundColor DarkGray
            foreach ($fr in $d.FieldResults) {
                $color = if ($fr.IsMatch) { 'Green' } else { 'Yellow' }
                Write-Host ("        {0,-30} {1,-45} {2}" -f $fr.Label, $fr.Actual, $fr.Baseline) -ForegroundColor $color
            }
        }
    }
}

#endregion -----------------------------------------------------------------------

#region Export -----------------------------------------------------------------------

$exportChoice = Read-Host "`nMöchtest du diese Analyse als HTML-Datei exportieren? (J/N)"
if ($exportChoice -match '^[jJyY]') {
    $reportDir = Split-Path -Path $ReferenceConfigPath -Parent
    $safeVcName = ($vcName -replace '[\\/:*?"<>|]', '_')

    $categoryLabel = if ($selectedCategoryOption.Value -eq 'Alle') {
        'AlleKategorien'
    }
    else {
        (($selectedCategories -join '_') -replace '[\\/:*?"<>|]', '') -replace '\s+', ''
    }

    $reportPath = Join-Path -Path $reportDir -ChildPath ("PortgroupCompare_${safeVcName}_${categoryLabel}_{0}.html" -f (Get-Date -Format "yyyyMMdd_HHmmss"))

    if (Export-HtmlReport -SummaryTable $summaryTable -Deviations $allDeviations -SelectedCategories $selectedCategories -VCenterName $vcName -Path $reportPath) {
        Write-Host "Report gespeichert unter: $reportPath" -ForegroundColor Green
    }
}

#endregion -----------------------------------------------------------------------

#region Weitere Kategorien? -----------------------------------------------------------

$again = Read-Host "`nMöchtest du weitere Kategorien analysieren (Daten wurden bereits geladen)? (J/N)"
if ($again -match '^[jJyY]') {
    $runAgain = $true
}
else {
    $runAgain = $false
}

#endregion

} # Ende while ($runAgain)

Save-ReferenceConfig -Config $referenceConfig -Path $ReferenceConfigPath

#endregion
