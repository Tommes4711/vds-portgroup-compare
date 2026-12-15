# vds-portgroup-compare

PowerShell/PowerCLI tools to **compare distributed port group settings per category** across all vSphere Distributed Switches (vDS) of a vCenter – and to **create new port groups from a saved reference** by entering only name and VLAN.

*Kurz auf Deutsch:* Vergleicht die Portgruppen-Einstellungen aller vDS eines vCenters kategorieweise (Traffic Shaping, Teaming/Failover, LAG), merkt sich pro Kategorie eine Referenz-Portgruppe und legt neue Portgruppen daraus an (nur Name + VLAN).

## Scripts

| Script | Purpose |
|---|---|
| `Compare-VDPortgroupSettings.ps1` | Read-only comparison per category, deviation report in the console and as colored HTML export; stores a reference port group per vCenter/category in a readable JSON file. |
| `New-VDPortgroupFromReference.ps1` | Creates port groups from the stored reference. Asks only for name and VLAN ID; LAG/uplinks are resolved once per category/vDS. |

## Features

**Compare**
- Categories are detected by regex on vDS / port group name (configurable, see below)
- Compares Traffic Shaping (in/out), Load Balancing, Notify Switches, Failback, Network Failure Detection, LAG usage – shown with the **vSphere Client (GUI) labels**
- All fields displayed: green = matches reference, yellow = deviation; summary with the affected port groups
- Progress bar, HTML export named after the checked categories, loop for further categories
- Rule check: category expects LAG or not
- Excludes e.g. quarantine port groups (`$ExcludeNamePatterns`)
- Never changes the vCenter configuration

**New-VDPortgroupFromReference**
- Pick category → target vDS (only vDS matching the category, plus "back" option)
- Shows LAG details with GUI labels; LAG rule: if a LAG is the single active uplink, standby stays empty, other uplinks are unused and load balancing is *Route based on originating virtual port* unless the reference says otherwise
- `-WhatIf`, logging, `-NumPorts` (default 8), `-PortBinding` (default Static)

## Requirements

- PowerShell 5.1 or PowerShell 7
- VMware PowerCLI (`VMware.VimAutomation.Core`, `VMware.VimAutomation.Vds`)

## Usage

```powershell
# 1) Compare a category and optionally store the reference port group
.\Compare-VDPortgroupSettings.ps1 -VCenterServer vcenter01.example.local

# 2) Create new port groups from the stored reference
.\New-VDPortgroupFromReference.ps1 -VCenterServer vcenter01.example.local -WhatIf
```

The reference is stored in `Compare-VDPortgroupSettings.ReferenceConfig.json` next to the script (see `Compare-VDPortgroupSettings.ReferenceConfig.example.json` for the structure). The file is git-ignored because it contains environment-specific names.

## Adapt the categories to your naming convention

Both scripts contain the section `Kategorie-Muster` with regexes. The shipped defaults are examples:

```powershell
$CategoryPatterns = [ordered]@{
    'Produktion Tenant-A' = '(?i)(?=.*Tenant-?A)(?=.*Produktion)'
    'Produktion Tenant-B' = '(?i)(?=.*Tenant-?B)(?=.*Produktion)'
    'Produktion'          = '(?i)(^|[_\-])(Produktion|Prod)([_\-]|$)'
    'Backend'             = '(?i)(^|[_\-])(Backend)([_\-]|$)'
    'Backup'              = '(?i)(^|[_\-])(Backup)([_\-]|$)'
    'VMAdmin'             = '(?i)(^|[_\-])(VM[\-]?Admin|VMAdm)([_\-]|$)'
}
$CategoryExpectedLag = @{ ... }   # should the category use a LAG?
```

The first match wins. Keep the patterns identical in both scripts.

## Related

[vds-portgroup-copy](https://github.com/Tommes4711/vds-portgroup-copy) – copy port groups between clusters/vDS.

## Disclaimer

Provided as is. Run `New-VDPortgroupFromReference.ps1` with `-WhatIf` first.

## License

[MIT](LICENSE)
