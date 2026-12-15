<#
.SYNOPSIS
    Legt vDS Portgruppen anhand der Referenz-Konfigdatei (aus Compare-VDPortgroupSettings.ps1)
    an - es müssen nur noch Name und VLAN-ID angegeben werden.

.DESCRIPTION
    Das Script:
      1. Verbindet sich mit dem vCenter (falls noch keine Session besteht)
      2. Lädt die lesbare Referenz-Konfigdatei (JSON), die Compare-VDPortgroupSettings.ps1
         pflegt - dort stehen je Kategorie die Soll-Werte (Traffic Shaping, Load Balancing,
         Notify Switches, Failback, Network Failure Detection, LAG-Nutzung)
      3. Lässt dich eine Kategorie und einen Ziel-vDS wählen
      4. Löst LAG/Uplinks für diese Kombination EINMALIG auf (Rückfrage bei mehreren LAGs
         am Ziel-vDS, Warnung falls die Kategorie LAG erwartet aber keine vorhanden ist)
      5. Fragt danach nur noch Name und VLAN-ID pro Portgruppe ab (Schleife), alle übrigen
         Einstellungen werden automatisch aus der Referenz übernommen

    Voraussetzung: Für die gewünschte(n) Kategorie(n) muss bereits eine Referenz in der
    Konfigdatei gespeichert sein (einmal Compare-VDPortgroupSettings.ps1 mit Referenz-Wahl
    laufen lassen).

.PARAMETER VCenterServer
    Optional. FQDN/IP des vCenter Servers. Wird abgefragt, falls nicht angegeben
    und keine bestehende Verbindung existiert.

.PARAMETER ReferenceConfigPath
    Optional. Pfad zur Referenz-Konfigdatei (JSON). Standard: dieselbe Datei, die
    Compare-VDPortgroupSettings.ps1 im Script-Verzeichnis anlegt/pflegt
    (Compare-VDPortgroupSettings.ReferenceConfig.json).

.PARAMETER NumPorts
    Optional. Portanzahl der neu angelegten Portgruppen. Standard: 8.

.PARAMETER PortBinding
    Optional. Port-Binding der neu angelegten Portgruppen (Static/Dynamic/Ephemeral).
    Standard: Static.

.PARAMETER LogPath
    Optional. Pfad zur Log-Datei. Standard: .\Logs\New-VDPortgroupFromReference_<Zeitstempel>.log
    im Script-Verzeichnis (Fallback: %TEMP%, falls der Ordner nicht beschreibbar ist).

.EXAMPLE
    .\New-VDPortgroupFromReference.ps1

.EXAMPLE
    .\New-VDPortgroupFromReference.ps1 -VCenterServer vcenter01.contoso.local -WhatIf

.NOTES
    Autor: Tommes4711
    Benötigt: VMware.PowerCLI Module (VMware.VimAutomation.Core, VMware.VimAutomation.Vds)
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $false)]
    [string]$VCenterServer,

    [Parameter(Mandatory = $false)]
    [string]$ReferenceConfigPath,

    [Parameter(Mandatory = $false)]
    [int]$NumPorts = 8,

    [Parameter(Mandatory = $false)]
    [ValidateSet('Static', 'Dynamic', 'Ephemeral')]
    [string]$PortBinding = 'Static',

    [Parameter(Mandatory = $false)]
    [string]$LogPath
)

#region Konsolen-Encoding --------------------------------------------------------

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
}
catch {
    # In manchen Hosts (z.B. ISE) nicht änderbar - dann einfach ignorieren
}

#endregion -----------------------------------------------------------------------

#region Logging ----------------------------------------------------------------

if (-not $LogPath) {
    $logDir = Join-Path -Path $PSScriptRoot -ChildPath "Logs"

    if (-not (Test-Path -Path $logDir -PathType Container)) {
        try {
            New-Item -Path $logDir -ItemType Directory -Force -ErrorAction Stop -WhatIf:$false | Out-Null
        }
        catch {
            Write-Host "Konnte Log-Verzeichnis '$logDir' nicht anlegen ($($_.Exception.Message)). Nutze TEMP-Verzeichnis stattdessen." -ForegroundColor Yellow
            $logDir = $null
        }
    }

    if (-not $logDir -or -not (Test-Path -Path $logDir -PathType Container)) {
        $logDir = $env:TEMP
        Write-Host "Log-Verzeichnis nicht verfügbar, verwende TEMP-Verzeichnis: $logDir" -ForegroundColor Yellow
    }

    $LogPath = Join-Path -Path $logDir -ChildPath ("New-VDPortgroupFromReference_{0}.log" -f (Get-Date -Format "yyyyMMdd_HHmmss"))
}

# UTF8 mit BOM, damit Umlaute im Log korrekt lesbar sind (z.B. in Notepad)
$logEncoding = New-Object System.Text.UTF8Encoding($true)
try {
    [System.IO.File]::WriteAllText($LogPath, "", $logEncoding)
}
catch {
    Write-Host "Konnte Log-Datei '$LogPath' nicht anlegen ($($_.Exception.Message)). Nutze TEMP-Verzeichnis stattdessen." -ForegroundColor Yellow
    $LogPath = Join-Path -Path $env:TEMP -ChildPath ("New-VDPortgroupFromReference_{0}.log" -f (Get-Date -Format "yyyyMMdd_HHmmss"))
    [System.IO.File]::WriteAllText($LogPath, "", $logEncoding)
}

function Write-Log {
    <#
        Schreibt eine Meldung gleichzeitig farbig in die Konsole und (zeitgestempelt,
        ohne Farbcodes) in die Log-Datei. -WhatIf:$false erzwingt das Schreiben auch dann,
        wenn das Script selbst mit -WhatIf läuft (Logging soll immer passieren).
    #>
    param(
        [Parameter(Mandatory = $true)] [string]$Message,
        [ValidateSet('Info', 'OK', 'Hinweis', 'Warnung', 'Fehler', 'WhatIf', 'Section')]
        [string]$Level = 'Info'
    )

    $color = switch ($Level) {
        'OK'      { 'Green' }
        'Hinweis' { 'Yellow' }
        'Warnung' { 'Yellow' }
        'Fehler'  { 'Red' }
        'WhatIf'  { 'DarkCyan' }
        'Section' { 'Cyan' }
        default   { 'Gray' }
    }

    Write-Host $Message -ForegroundColor $color

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Add-Content -Path $LogPath -Value "[$timestamp] [$Level] $Message" -Encoding UTF8 -WhatIf:$false
}

#endregion -----------------------------------------------------------------------

#region Kategorie-Muster ----------------------------------------------------------

# Dieselben Muster wie in Compare-VDPortgroupSettings.ps1 - wird genutzt, um bei der
# vDS-Auswahl nur die zur gewählten Kategorie passenden vDS anzuzeigen.
$CategoryPatterns = [ordered]@{
    'Produktion Tenant-A' = '(?i)(?=.*Tenant-?A)(?=.*Produktion)'
    'Produktion Tenant-B' = '(?i)(?=.*Tenant-?B)(?=.*Produktion)'
    'Produktion'          = '(?i)(^|[_\-])(Produktion|Prod)([_\-]|$)'
    'Backend'             = '(?i)(^|[_\-])(Backend)([_\-]|$)'
    'Backup'              = '(?i)(^|[_\-])(Backup)([_\-]|$)'
    'VMAdmin'             = '(?i)(^|[_\-])(VM[\-]?Admin|VMAdm)([_\-]|$)'
}

#endregion -----------------------------------------------------------------------

#region Hilfsfunktionen -------------------------------------------------------

function Write-Section {
    param([string]$Text)
    Write-Host ""
    Add-Content -Path $script:LogPath -Value "" -Encoding UTF8 -WhatIf:$false
    Write-Log -Message "=== $Text ===" -Level Section
}

function Select-SingleItem {
    <#
        Zeigt eine nummerierte Liste an und lässt genau ein Element auswählen.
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
        Write-Host ("  [{0}] {1}" -f ($i + 1), $Items[$i].$DisplayProperty)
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

function Get-VDSwitchLagNames {
    param([Parameter(Mandatory = $true)] $VDSwitch)
    $lagConfig = $VDSwitch.ExtensionData.Config.LacpGroupConfig
    if ($lagConfig) {
        return @($lagConfig | Select-Object -ExpandProperty Name)
    }
    return @()
}

function Get-VDSwitchLagConfig {
    <#
        Liefert das volle LAG-Konfigurationsobjekt (Mode, Load-Balancing-Algorithmus,
        Anzahl Uplinks, Uplink-Namen) zu einem gegebenen LAG-Namen am vDS.
    #>
    param(
        [Parameter(Mandatory = $true)] $VDSwitch,
        [Parameter(Mandatory = $true)] [string]$LagName
    )
    $lagConfig = @($VDSwitch.ExtensionData.Config.LacpGroupConfig)
    return @($lagConfig | Where-Object { $_.Name -eq $LagName }) | Select-Object -First 1
}

function Get-LagAlgorithmGuiLabel {
    <#
        Übersetzt den rohen LACP Load-Balancing-Algorithmus-String in die Bezeichnung,
        wie sie im (englischen) vSphere Client bei der LAG-Konfiguration angezeigt wird.
    #>
    param([string]$RawValue)

    switch ($RawValue) {
        'destIp'                  { return 'Destination IP address' }
        'destIpTcpUdpPort'        { return 'Destination IP address and TCP/UDP port' }
        'destIpVlan'              { return 'Destination IP address and VLAN' }
        'destIpTcpUdpPortVlan'    { return 'Destination IP address, TCP/UDP port and VLAN' }
        'destMac'                 { return 'Destination MAC address' }
        'destTcpUdpPort'          { return 'Destination TCP/UDP port' }
        'srcIp'                   { return 'Source IP address' }
        'srcIpTcpUdpPort'         { return 'Source IP address and TCP/UDP port' }
        'srcIpVlan'               { return 'Source IP address and VLAN' }
        'srcIpTcpUdpPortVlan'     { return 'Source IP address, TCP/UDP port and VLAN' }
        'srcMac'                  { return 'Source MAC address' }
        'srcDestIp'                { return 'Source and destination IP address' }
        'srcDestIpTcpUdpPort'      { return 'Source and destination IP address and TCP/UDP port' }
        'srcDestIpVlan'            { return 'Source and destination IP address and VLAN' }
        'srcDestIpTcpUdpPortVlan'  { return 'Source and destination IP address, TCP/UDP port and VLAN' }
        'srcDestMac'               { return 'Source and destination MAC address' }
        'srcDestTcpUdpPort'        { return 'Source and destination TCP/UDP port' }
        'srcPortId'                { return 'Source port ID' }
        'srcTcpUdpPort'            { return 'Source TCP/UDP port' }
        'vlan'                     { return 'VLAN' }
        default                    { return $RawValue }
    }
}

function Write-LagDetails {
    <#
        Gibt die Details einer LAG (Mode, Load-Balancing-Algorithmus, Uplink-Anzahl/-Namen)
        farbig in der Konsole aus - Load Balancing Algorithm in der GUI-Bezeichnung.
    #>
    param(
        [Parameter(Mandatory = $true)] $LagConfigObj,
        [string]$Indent = "    "
    )
    if (-not $LagConfigObj) { return }

    $uplinkNames = @($LagConfigObj.UplinkName)
    $modeDisplay = if ($LagConfigObj.Mode) { (Get-Culture).TextInfo.ToTitleCase($LagConfigObj.Mode) } else { $LagConfigObj.Mode }
    Write-Host "${Indent}Mode: $modeDisplay" -ForegroundColor DarkGray
    Write-Host "${Indent}Load Balancing Algorithm: $(Get-LagAlgorithmGuiLabel -RawValue $LagConfigObj.LoadbalanceAlgorithm)" -ForegroundColor DarkGray
    Write-Host "${Indent}Uplinks in LAG: $($LagConfigObj.UplinkNum) ($($uplinkNames -join ', '))" -ForegroundColor DarkGray
}

function Get-TeamingPolicyRawValue {
    <# GUI-Bezeichnung (Load Balancing) -> roher vSphere API Policy-String. #>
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
    <# GUI-Bezeichnung (Network Failure Detection) -> CheckBeacon (bool). #>
    param([string]$GuiLabel)
    return ($GuiLabel -eq 'Beacon probing')
}

function ConvertFrom-MbitString {
    <# "X Mbit/s" -> Bit/s (long). #>
    param([string]$MbitString)
    if (-not $MbitString -or $MbitString -eq '-') { return $null }
    $numPart = ($MbitString -replace '[^0-9.,]', '') -replace ',', '.'
    if (-not $numPart) { return $null }
    return [long]([double]$numPart * 1000000)
}

function Get-SettingValue {
    param($Settings, [string]$Label)
    $match = @($Settings | Where-Object { $_.Label -eq $Label }) | Select-Object -First 1
    if ($match) { return $match.Value }
    return $null
}

function Import-ReferenceConfig {
    <#
        Lädt die lesbare Referenz-Konfigdatei (JSON, Struktur: vCenter -> Kategorie -> Eintrag),
        wie sie von Compare-VDPortgroupSettings.ps1 erzeugt wird.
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
            Write-Log -Message "Konnte Referenz-Konfigdatei nicht laden: $($_.Exception.Message)" -Level Fehler
        }
    }
    return $config
}

function Resolve-TargetUplinks {
    <#
        Löst die zu setzenden Active/Standby Uplinks für einen Ziel-vDS anhand der
        Referenz-Vorgabe (LAG-Nutzung + Anzahl) auf. Fragt bei Mehrdeutigkeit nach.
        Gibt $null zurück, wenn der Anwender abbricht.
    #>
    param(
        [Parameter(Mandatory = $true)] $TargetVDSwitch,
        [Parameter(Mandatory = $true)] [bool]$UsesLag,
        [Parameter(Mandatory = $true)] [int]$ActiveCount,
        [Parameter(Mandatory = $true)] [int]$StandbyCount
    )

    # Wichtig: explizit in @() wrappen! Bei genau einer LAG "entrollt" PowerShell das
    # 1-Element-Array beim Function-Return sonst zu einem reinen String - dann würde
    # $lagNames.Count fälschlich 1 sein (jeder String hat Count=1) und $lagNames[0]
    # nur das erste ZEICHEN des Namens liefern statt des ganzen Namens.
    $lagNames = @(Get-VDSwitchLagNames -VDSwitch $TargetVDSwitch)

    if ($UsesLag) {
        if ($lagNames.Count -eq 1) {
            Write-Log -Message "  LAG '$($lagNames[0])' am Ziel-vDS gefunden, wird verwendet." -Level OK
            Write-LagDetails -LagConfigObj (Get-VDSwitchLagConfig -VDSwitch $TargetVDSwitch -LagName $lagNames[0])
            return [PSCustomObject]@{ Active = @($lagNames[0]); Standby = @(); IsLag = $true; IsLagOverride = $false }
        }
        elseif ($lagNames.Count -gt 1) {
            Write-Log -Message "  Mehrere LAGs am Ziel-vDS gefunden: $($lagNames -join ', ')" -Level Info
            foreach ($ln in $lagNames) {
                Write-Host "  - $ln" -ForegroundColor Cyan
                Write-LagDetails -LagConfigObj (Get-VDSwitchLagConfig -VDSwitch $TargetVDSwitch -LagName $ln) -Indent "      "
            }
            $lagOptions = @($lagNames | ForEach-Object { [PSCustomObject]@{ Label = $_; Value = $_ } })
            $lagChoice = Select-SingleItem -Items $lagOptions -DisplayProperty Label -Prompt "  Welche LAG verwenden?"
            Write-Log -Message "  Gewählt: '$($lagChoice.Value)'" -Level OK
            Write-LagDetails -LagConfigObj (Get-VDSwitchLagConfig -VDSwitch $TargetVDSwitch -LagName $lagChoice.Value)
            return [PSCustomObject]@{ Active = @($lagChoice.Value); Standby = @(); IsLag = $true; IsLagOverride = $false }
        }
        else {
            Write-Log -Message "  [WARNUNG] Referenz erwartet LAG-Nutzung, aber am Ziel-vDS '$($TargetVDSwitch.Name)' ist keine LAG konfiguriert." -Level Warnung
            $proceed = Read-Host "  Trotzdem mit normalen Uplinks fortfahren (ohne LAG)? (J/N)"
            if ($proceed -notmatch '^[jJyY]') { return $null }
        }
    }
    elseif ($lagNames.Count -gt 0) {
        # Referenz nutzt zwar KEINE LAG, aber am Ziel-vDS ist trotzdem (mind.) eine
        # konfiguriert - das muss der Anwender bewusst entscheiden, nicht das Script.
        Write-Log -Message "  [HINWEIS] Referenz für diese Kategorie nutzt keine LAG, aber am Ziel-vDS '$($TargetVDSwitch.Name)' ist LAG-Konfiguration vorhanden: $($lagNames -join ', ')" -Level Hinweis
        foreach ($ln in $lagNames) {
            Write-Host "  - $ln" -ForegroundColor Yellow
            Write-LagDetails -LagConfigObj (Get-VDSwitchLagConfig -VDSwitch $TargetVDSwitch -LagName $ln) -Indent "      "
        }

        $useLagChoice = Read-Host "  Stattdessen die LAG verwenden (statt Active/Standby Uplinks laut Referenz)? (J/N)"
        if ($useLagChoice -match '^[jJyY]') {
            if ($lagNames.Count -eq 1) {
                Write-Log -Message "  LAG '$($lagNames[0])' wird verwendet." -Level OK
                return [PSCustomObject]@{ Active = @($lagNames[0]); Standby = @(); IsLag = $true; IsLagOverride = $true }
            }
            else {
                $lagOptions = @($lagNames | ForEach-Object { [PSCustomObject]@{ Label = $_; Value = $_ } })
                $lagChoice = Select-SingleItem -Items $lagOptions -DisplayProperty Label -Prompt "  Welche LAG verwenden?"
                Write-Log -Message "  Gewählt: '$($lagChoice.Value)'" -Level OK
                return [PSCustomObject]@{ Active = @($lagChoice.Value); Standby = @(); IsLag = $true; IsLagOverride = $true }
            }
        }
        Write-Log -Message "  -> Verwende stattdessen normale Uplinks gemäß Referenz." -Level Info
    }

    $uplinkNames = @($TargetVDSwitch.ExtensionData.Config.UplinkPortPolicy.UplinkPortName)
    if ($uplinkNames.Count -eq 0) {
        Write-Log -Message "  [WARNUNG] Am Ziel-vDS sind keine Uplinks konfiguriert." -Level Warnung
        return [PSCustomObject]@{ Active = @(); Standby = @(); IsLag = $false; IsLagOverride = $false }
    }

    $active    = @($uplinkNames | Select-Object -First $ActiveCount)
    $remaining = @($uplinkNames | Select-Object -Skip $ActiveCount)
    $standby   = @($remaining | Select-Object -First $StandbyCount)

    if ($active.Count -lt $ActiveCount) {
        Write-Log -Message "  [HINWEIS] Ziel-vDS hat nur $($uplinkNames.Count) Uplink(s), Referenz erwartet $ActiveCount aktive. Es werden alle verfügbaren verwendet." -Level Hinweis
    }

    Write-Log -Message "  Aktive Uplinks: $($active -join ', ')" -Level OK
    if ($standby.Count -gt 0) {
        Write-Log -Message "  Standby Uplinks: $($standby -join ', ')" -Level OK
    }

    return [PSCustomObject]@{ Active = $active; Standby = $standby; IsLag = $false; IsLagOverride = $false }
}

function New-VDPortgroupFromReferenceEntry {
    <#
        Legt eine Portgruppe am Ziel-vDS an und wendet die Referenz-Einstellungen
        (Shaping/Teaming/LAG) sowie die angegebene VLAN-ID an.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)] [string]$Name,
        [Parameter(Mandatory = $true)] [int]$VlanId,
        [Parameter(Mandatory = $true)] $TargetVDSwitch,
        [Parameter(Mandatory = $true)] $ReferenceEntry,
        [Parameter(Mandatory = $true)] $ResolvedUplinks,
        [Parameter(Mandatory = $true)] [int]$NumPorts,
        [Parameter(Mandatory = $true)] [string]$PortBinding
    )

    $existing = Get-VDPortgroup -VDSwitch $TargetVDSwitch -Name $Name -ErrorAction SilentlyContinue
    if ($existing) {
        Write-Log -Message "  [ÜBERSPRUNGEN] '$Name' existiert bereits am Ziel-vDS." -Level Hinweis
        return
    }

    if (-not $PSCmdlet.ShouldProcess("$($TargetVDSwitch.Name)", "Portgruppe '$Name' (VLAN $VlanId) anlegen")) {
        Write-Log -Message "  [WHATIF] Portgruppe '$Name' (VLAN $VlanId) würde am Ziel-vDS '$($TargetVDSwitch.Name)' angelegt." -Level WhatIf
        return
    }

    try {
        $newPg = New-VDPortgroup -VDSwitch $TargetVDSwitch -Name $Name -NumPorts $NumPorts -PortBinding $PortBinding -Confirm:$false -ErrorAction Stop
    }
    catch {
        Write-Log -Message "  [FEHLER] Anlegen von '$Name' fehlgeschlagen: $($_.Exception.Message)" -Level Fehler
        return
    }

    try {
        $newPgView = Get-View -Id $newPg.ExtensionData.MoRef

        $s = $ReferenceEntry.Settings

        $defaultPortConfig = New-Object VMware.Vim.VMwareDVSPortSetting

        # VLAN
        $vlanSpec = New-Object VMware.Vim.VmwareDistributedVirtualSwitchVlanIdSpec
        $vlanSpec.VlanId = $VlanId
        $vlanSpec.Inherited = $false
        $defaultPortConfig.Vlan = $vlanSpec

        # Traffic Shaping In
        $shapeIn = New-Object VMware.Vim.DVSTrafficShapingPolicy
        $shapeIn.Enabled = New-Object VMware.Vim.BoolPolicy
        $shapeIn.Enabled.Value = ((Get-SettingValue $s "Traffic Shaping In - Enabled") -eq 'Yes')
        $shapeIn.Enabled.Inherited = $false
        $avgIn = ConvertFrom-MbitString (Get-SettingValue $s "Traffic Shaping In - Average Bandwidth")
        if ($null -ne $avgIn) {
            $shapeIn.AverageBandwidth = New-Object VMware.Vim.LongPolicy
            $shapeIn.AverageBandwidth.Value = $avgIn
            $shapeIn.AverageBandwidth.Inherited = $false
        }
        $peakIn = ConvertFrom-MbitString (Get-SettingValue $s "Traffic Shaping In - Peak Bandwidth")
        if ($null -ne $peakIn) {
            $shapeIn.PeakBandwidth = New-Object VMware.Vim.LongPolicy
            $shapeIn.PeakBandwidth.Value = $peakIn
            $shapeIn.PeakBandwidth.Inherited = $false
        }
        $burstInRaw = Get-SettingValue $s "Traffic Shaping In - Burst Size"
        if ($burstInRaw -and $burstInRaw -match '^\d+$') {
            $shapeIn.BurstSize = New-Object VMware.Vim.LongPolicy
            $shapeIn.BurstSize.Value = [long]$burstInRaw
            $shapeIn.BurstSize.Inherited = $false
        }
        $defaultPortConfig.InShapingPolicy = $shapeIn

        # Traffic Shaping Out
        $shapeOut = New-Object VMware.Vim.DVSTrafficShapingPolicy
        $shapeOut.Enabled = New-Object VMware.Vim.BoolPolicy
        $shapeOut.Enabled.Value = ((Get-SettingValue $s "Traffic Shaping Out - Enabled") -eq 'Yes')
        $shapeOut.Enabled.Inherited = $false
        $avgOut = ConvertFrom-MbitString (Get-SettingValue $s "Traffic Shaping Out - Average Bandwidth")
        if ($null -ne $avgOut) {
            $shapeOut.AverageBandwidth = New-Object VMware.Vim.LongPolicy
            $shapeOut.AverageBandwidth.Value = $avgOut
            $shapeOut.AverageBandwidth.Inherited = $false
        }
        $peakOut = ConvertFrom-MbitString (Get-SettingValue $s "Traffic Shaping Out - Peak Bandwidth")
        if ($null -ne $peakOut) {
            $shapeOut.PeakBandwidth = New-Object VMware.Vim.LongPolicy
            $shapeOut.PeakBandwidth.Value = $peakOut
            $shapeOut.PeakBandwidth.Inherited = $false
        }
        $burstOutRaw = Get-SettingValue $s "Traffic Shaping Out - Burst Size"
        if ($burstOutRaw -and $burstOutRaw -match '^\d+$') {
            $shapeOut.BurstSize = New-Object VMware.Vim.LongPolicy
            $shapeOut.BurstSize.Value = [long]$burstOutRaw
            $shapeOut.BurstSize.Inherited = $false
        }
        $defaultPortConfig.OutShapingPolicy = $shapeOut

        # Teaming / Failover
        $teaming = New-Object VMware.Vim.VmwareUplinkPortTeamingPolicy

        $teaming.Policy = New-Object VMware.Vim.StringPolicy

        if ($ResolvedUplinks.IsLag -and $ResolvedUplinks.IsLagOverride) {
            # LAG wird verwendet, obwohl die Referenz selbst keine LAG vorsieht (Override
            # aufgrund der Ziel-vDS-Konfiguration) -> Load Balancing wird NICHT aus der
            # Referenz übernommen (die galt für Active/Standby, nicht für LAG), sondern
            # auf "Route based on originating virtual port" gesetzt - das ist die Vorgabe
            # für Portgruppen mit LAG als aktivem Uplink, sofern die Referenz nichts anderes
            # vorgibt (was hier per Definition nicht der Fall ist, da UsesLag=No war).
            $rawTeamingPolicy = 'loadbalance_srcid'
            Write-Log -Message "  [HINWEIS] LAG als aktiver Uplink, Referenz sieht aber keine LAG vor -> Load Balancing wird auf 'Route based on originating virtual port' gesetzt." -Level Hinweis
        }
        else {
            $rawTeamingPolicy = Get-TeamingPolicyRawValue (Get-SettingValue $s "Load Balancing")
            $knownRawPolicies = @('loadbalance_srcid', 'loadbalance_ip', 'loadbalance_srcmac', 'loadbalance_loadbased', 'failover_explicit')
            if ($knownRawPolicies -notcontains $rawTeamingPolicy) {
                Write-Log -Message "  [WARNUNG] Load Balancing Wert '$rawTeamingPolicy' aus der Referenz ist unbekannt, verwende Fallback 'loadbalance_srcid' (Portbasiert)." -Level Warnung
                $rawTeamingPolicy = 'loadbalance_srcid'
            }
        }
        $teaming.Policy.Value = $rawTeamingPolicy
        $teaming.Policy.Inherited = $false

        $teaming.NotifySwitches = New-Object VMware.Vim.BoolPolicy
        $teaming.NotifySwitches.Value = ((Get-SettingValue $s "Notify Switches") -eq 'Yes')
        $teaming.NotifySwitches.Inherited = $false

        # Failback (GUI) = NICHT RollingOrder (API)
        $teaming.RollingOrder = New-Object VMware.Vim.BoolPolicy
        $teaming.RollingOrder.Value = -not ((Get-SettingValue $s "Failback") -eq 'Yes')
        $teaming.RollingOrder.Inherited = $false

        $teaming.FailureCriteria = New-Object VMware.Vim.DVSFailureCriteria
        $teaming.FailureCriteria.CheckBeacon = New-Object VMware.Vim.BoolPolicy
        $teaming.FailureCriteria.CheckBeacon.Value = Get-FailureDetectionRawValue (Get-SettingValue $s "Network Failure Detection")
        $teaming.FailureCriteria.CheckBeacon.Inherited = $false

        $activeUplinkArray  = [string[]]@($ResolvedUplinks.Active  | Where-Object { $_ })
        $standbyUplinkArray = [string[]]@($ResolvedUplinks.Standby | Where-Object { $_ })

        # Plausibilitätsprüfung: Uplink-/LAG-Namen sind nie nur 1 Zeichen lang. Falls doch,
        # ist irgendwo ein String statt eines Arrays "zerlegt" worden (PowerShell-Falle) -
        # dann lieber abbrechen als eine kaputte Teaming-Policy zu senden.
        $suspicious = @($activeUplinkArray + $standbyUplinkArray) | Where-Object { $_.Length -le 1 }
        if ($suspicious.Count -gt 0) {
            throw "Ungültige Uplink-/LAG-Namen ermittelt (zu kurz: '$($suspicious -join ", ")'). Abbruch vor dem Reconfigure, um keine kaputte Teaming-Policy zu senden. ResolvedUplinks.Active='$($ResolvedUplinks.Active -join ', ')' Standby='$($ResolvedUplinks.Standby -join ', ')'"
        }

        Write-Log -Message "  Setze Active Uplinks: $($activeUplinkArray -join ', ')" -Level Info
        if ($standbyUplinkArray.Count -gt 0) {
            Write-Log -Message "  Setze Standby Uplinks: $($standbyUplinkArray -join ', ')" -Level Info
        }

        $uplinkOrder = New-Object VMware.Vim.VMwareUplinkPortOrderPolicy
        $uplinkOrder.ActiveUplinkPort = $activeUplinkArray
        $uplinkOrder.StandbyUplinkPort = $standbyUplinkArray
        $teaming.UplinkPortOrder = $uplinkOrder

        $defaultPortConfig.UplinkTeamingPolicy = $teaming

        $spec = New-Object VMware.Vim.DVPortgroupConfigSpec
        $spec.ConfigVersion = $newPgView.Config.ConfigVersion
        $spec.DefaultPortConfig = $defaultPortConfig

        $newPgView.ReconfigureDVPortgroup_Task($spec) | Out-Null

        Write-Log -Message "  [OK] '$Name' (VLAN $VlanId) angelegt und Referenz-Einstellungen übernommen." -Level OK
    }
    catch {
        Write-Log -Message "  [WARNUNG] '$Name' wurde angelegt, aber Referenz-Einstellungen konnten nicht vollständig übernommen werden: $($_.Exception.Message)" -Level Warnung
    }
}

#endregion ---------------------------------------------------------------------

#region Modul & Verbindung ------------------------------------------------------

Write-Section "Vorbereitung"

$requiredModules = @('VMware.VimAutomation.Core', 'VMware.VimAutomation.Vds')
$missingModules = @()
foreach ($mod in $requiredModules) {
    if (-not (Get-Module -ListAvailable -Name $mod)) { $missingModules += $mod }
}
if ($missingModules.Count -gt 0) {
    Write-Log -Message "Folgende benötigte PowerCLI Module wurden nicht gefunden: $($missingModules -join ', ')" -Level Fehler
    Write-Log -Message "Installation z.B. mit: Install-Module -Name VMware.PowerCLI -Scope CurrentUser" -Level Fehler
    return
}
Import-Module VMware.VimAutomation.Core -ErrorAction Stop | Out-Null
Import-Module VMware.VimAutomation.Vds -ErrorAction Stop | Out-Null
Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Confirm:$false | Out-Null

$existingConnection = $global:DefaultVIServer
if (-not $existingConnection -or -not $existingConnection.IsConnected) {
    if (-not $VCenterServer) { $VCenterServer = Read-Host "vCenter Server (FQDN/IP)" }
    Write-Log -Message "Verbinde mit $VCenterServer ..." -Level Info
    Connect-VIServer -Server $VCenterServer -ErrorAction Stop | Out-Null
}
else {
    Write-Log -Message "Bestehende Verbindung zu $($existingConnection.Name) wird verwendet." -Level OK
}

$vcName = $global:DefaultVIServer.Name

if (-not $ReferenceConfigPath) {
    $refDir = $PSScriptRoot
    if (-not $refDir -or -not (Test-Path -Path $refDir -PathType Container)) { $refDir = $env:TEMP }
    $ReferenceConfigPath = Join-Path -Path $refDir -ChildPath "Compare-VDPortgroupSettings.ReferenceConfig.json"
}

$referenceConfig = Import-ReferenceConfig -Path $ReferenceConfigPath

if (-not $referenceConfig.ContainsKey($vcName) -or $referenceConfig[$vcName].Count -eq 0) {
    Write-Log -Message "Keine Referenz-Konfiguration für vCenter '$vcName' gefunden ($ReferenceConfigPath)." -Level Fehler
    Write-Log -Message "Bitte zuerst Compare-VDPortgroupSettings.ps1 laufen lassen und für die gewünschte(n) Kategorie(n) eine Referenz-Portgruppe wählen." -Level Fehler
    return
}

#endregion -----------------------------------------------------------------------

#region Hauptschleife ------------------------------------------------------------

$allVDS = @(Get-VDSwitch -ErrorAction Stop | Sort-Object Name)
$runAgain = $true

while ($runAgain) {

    Write-Section "Kategorie & Ziel-vDS wählen"

    $catOptions = @($referenceConfig[$vcName].Keys | Sort-Object | ForEach-Object {
        [PSCustomObject]@{ Label = $_; Value = $_ }
    })
    $catChoice = Select-SingleItem -Items $catOptions -DisplayProperty Label -Prompt "Kategorie wählen"
    $refEntry = $referenceConfig[$vcName][$catChoice.Value]

    Write-Host ""
    Write-Log -Message "Referenz-Einstellungen für '$($catChoice.Value)' (Quelle: '$($refEntry.SourcePortgroup)', vDS: '$($refEntry.SourceVDSwitch)'):" -Level OK
    foreach ($setting in $refEntry.Settings) {
        Write-Host ("  {0,-40} {1}" -f $setting.Label, $setting.Value) -ForegroundColor DarkGray
        Add-Content -Path $LogPath -Value ("[{0}] [Info]   {1,-40} {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $setting.Label, $setting.Value) -Encoding UTF8 -WhatIf:$false
    }

    $matchingVDS = @($allVDS | Where-Object { $_.Name -match $CategoryPatterns[$catChoice.Value] })
    if ($matchingVDS.Count -eq 0) {
        Write-Log -Message "Kein vDS gefunden, dessen Name zur Kategorie '$($catChoice.Value)' passt - zeige alle vDS." -Level Hinweis
        $matchingVDS = $allVDS
    }
    Write-Host ""
    Write-Host "Folgende Distributed Switches für '$($catChoice.Value)' gefunden, bitte Auswahl treffen:" -ForegroundColor Cyan
    $vdsOptions = @($matchingVDS | ForEach-Object { [PSCustomObject]@{ Label = $_.Name; Item = $_ } })
    $vdsOptions += [PSCustomObject]@{ Label = "<- Zurück zur Kategorie-Auswahl"; Item = $null }
    $vdsChoice = Select-SingleItem -Items $vdsOptions -DisplayProperty Label -Prompt "Ziel-vDS wählen"

    if (-not $vdsChoice.Item) {
        continue
    }
    $targetVDS = $vdsChoice.Item

    $usesLag     = ((Get-SettingValue $refEntry.Settings "Uses LAG") -eq 'Yes')
    $activeCount = [int](Get-SettingValue $refEntry.Settings "Active Uplinks")
    $standbyCount = [int](Get-SettingValue $refEntry.Settings "Standby Uplinks")

    Write-Host ""
    Write-Log -Message "Uplinks/LAG für '$($targetVDS.Name)' auflösen..." -Level Info
    $resolvedUplinks = Resolve-TargetUplinks -TargetVDSwitch $targetVDS -UsesLag $usesLag -ActiveCount $activeCount -StandbyCount $standbyCount

    if (-not $resolvedUplinks) {
        Write-Log -Message "Abgebrochen." -Level Hinweis
    }
    else {
        Write-Section "Portgruppen anlegen (Kategorie: $($catChoice.Value), vDS: $($targetVDS.Name))"
        Write-Host "Für jede Portgruppe nur Name und VLAN-ID angeben. Leerer Name beendet die Eingabe." -ForegroundColor DarkGray

        $createAnother = $true
        while ($createAnother) {
            Write-Host ""
            $pgName = Read-Host "Portgruppen-Name (leer = fertig)"
            if (-not $pgName) { break }

            $vlanInput = Read-Host "VLAN-ID (0-4094, 0 = kein VLAN)"
            if ($vlanInput -notmatch '^\d+$' -or [int]$vlanInput -lt 0 -or [int]$vlanInput -gt 4094) {
                Write-Host "Ungültige VLAN-ID, bitte Zahl zwischen 0 und 4094 eingeben." -ForegroundColor Yellow
                continue
            }
            $vlanId = [int]$vlanInput

            New-VDPortgroupFromReferenceEntry -Name $pgName -VlanId $vlanId -TargetVDSwitch $targetVDS `
                -ReferenceEntry $refEntry -ResolvedUplinks $resolvedUplinks -NumPorts $NumPorts -PortBinding $PortBinding `
                -WhatIf:$WhatIfPreference
        }
    }

    Write-Host ""
    $again = Read-Host "Weitere Kategorie/vDS bearbeiten? (J/N)"
    $runAgain = ($again -match '^[jJyY]')
}

Write-Section "Fertig"

Write-Log -Message "Log-Datei gespeichert unter: $LogPath" -Level Info

#endregion
