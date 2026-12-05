# Configuration Manager Inventory

Read-only inventory of a Configuration Manager (MECM/SCCM) environment. One script,
`Invoke-CMInventory.ps1`, uses the ConfigurationManager PowerShell module (plus WMI/DCOM
against the SMS Provider for status and inventory data) and writes a unique timestamped run folder:

- CSVs of selected inventory fields (semicolon-delimited, UTF-8 with BOM)
- With `-IncludeSensitiveData`, `Raw\Xml` for deeper analysis and `Raw\Scripts` for detection,
  CI discovery/remediation and Run Scripts bodies
- `00_Summary.html` with key metrics, expandable inventory areas and CSV previews, plus
  `00_Summary.csv` and `00_Log.txt`
- a ZIP of the whole folder

Useful as a take-over/assessment snapshot ("what is actually in this site?") and as input for
migration planning towards Intune and co-management.

The script queries the site without changing its settings. It raises the ConfigMgr query limit
(`Set-CMQueryResultMaximum`) to 100000 for the current PowerShell session so large sites are not
truncated at the module default of 1000, and restores the previous value when it finishes.

The default export is shaped for planning a move from ConfigMgr to Intune: it includes what you
need to rebuild applications (install/uninstall commands, detection, requirements, dependencies,
source paths), collection queries for mapping to Entra groups, client setting values, CI settings,
co-management state and primary users per device, and distribution point PXE settings.

## Quick start

Run on a machine with the Configuration Manager console installed, in Windows PowerShell 5.1
(x64) or PowerShell 7.

```powershell
.\Invoke-CMInventory.ps1
```

If no CMSite drive exists, specify the site and SMS Provider:

```powershell
.\Invoke-CMInventory.ps1 -SiteCode P01 -ProviderMachineName cm01.contoso.local -CustomerTag k-xyz
```

A lighter report that skips per-object parsing and per-device exports:

```powershell
.\Invoke-CMInventory.ps1 -SkipDetails -SkipDeviceList
```

To check an update against a site with smaller inputs, run:

```powershell
.\Invoke-CMInventory.ps1 -QuickTest -NoZip
```

Quick test runs collect up to 20 rows per section and bound the slower per-object lookups.
They still connect to the site and write a separate `QuickTest` folder. The HTML and summary CSV
mark counts as sampled. Early sampling can miss matches or leave some joins incomplete, and provider
cmdlets that buffer their own results can still take time. Filters (latest application
revisions, subscribed update categories, co-management policies, local admin inventory classes)
are applied before sampling. Omit `-QuickTest` for a full inventory.

## Parameters

| Parameter | Default | Purpose |
| --- | --- | --- |
| `-SiteCode` | Current CMSite drive, or the only available CMSite drive | Site code |
| `-ProviderMachineName` | Provider from the connected site | Explicit provider must match the connected provider |
| `-OutputPath` | `Desktop\CMInventory` | Root for unique run folders. Use an absolute filesystem path when starting from a CMSite drive |
| `-CustomerTag` | `CM` | Prefix for the run folder and ZIP |
| `-Delimiter` | `;` | CSV delimiter |
| `-SkipDetails` | off | Skips slow per-object parsing: deployment types, CI settings, TS steps, client setting values |
| `-SkipDeviceList` | off | Omits device, BitLocker and co-management rows, direct collection membership rules, and detailed local administrator inventory. Queries needed for aggregate counts still run |
| `-NoZip` | off | Does not create the ZIP |
| `-QuickTest` | off | Samples up to 20 rows per section and bounds detail lookups |
| `-IncludeSensitiveData` | off | Adds raw XML, script bodies, task sequence command lines, trace excerpts, collection variable values and every provider property |
| `-ExploitGuardPolicyName` | none | One or more exact policy names from the Exploit Guard console view, for policies that lack identifying metadata |

## Requirements

- Configuration Manager console installed (provides the `ConfigurationManager` module)
- PowerShell 5.1 or 7
- Read access in CM (e.g. *Read-only Analyst*) with **all** security scopes and collections
- A verified SMS Provider connection and WMI/DCOM access for the sections that query WMI directly.

`00_Summary.csv` and the HTML summary distinguish successful, empty, partial, failed, unavailable
and intentionally skipped sections. A missing cmdlet or WMI connection makes a section unavailable.
Counts reflect records the caller could see. Verify site and collection coverage before using totals.

Start with `00_Summary.html`. Expand any of the 17 areas to see section status, row counts,
and up to eight rows of selected fields per CSV. Deployment and distribution previews show
the rows with the most errors first. Use the CSV links for complete results. The previews use
the default inventory fields even when `-IncludeSensitiveData` is enabled. Additional sensitive
hardware inventory CSVs are listed by name and row count.

## What is collected

| # | Area | Contents |
| --- | --- | --- |
| 01 | Site infrastructure | Sites and versions, updates, site system roles and status, component status, maintenance tasks, distribution points (PXE, multicast, pull/peer), DP groups, content status, boundaries and groups, discovery methods, accounts, CMG, Azure services |
| 02 | Security (RBAC) | Administrative users, security roles, security scopes |
| 03 | Devices | Device list with co-management flag and primary user, client versions, activity and OS builds from hardware inventory |
| 04 | Client settings | Settings, assignments and every setting value |
| 05 | Collections | Collections, membership rules including WQL queries, maintenance windows, collection variable names (values require opt-in) |
| 06 | Applications | Applications and deployment types: install/uninstall commands, content location, detection, requirements, dependencies, supersedence. Detection script bodies require opt-in |
| 07 | Deployments | All deployments, with a flag for broad targets (All Systems / All Users) |
| 08 | Packages | Packages with source paths, and programs with command lines |
| 09 | OSD | Task sequences and steps, boot images, OS images, upgrade packages, driver packages |
| 10 | Software updates | SUGs, ADRs (+ raw XML), deployment packages, subscribed products/classifications, sync status, servicing plans, third-party catalogs |
| 11 | Compliance | Configuration items with setting locations (registry, file, WMI), baselines, baseline deployments. Script bodies require opt-in |
| 12 | Endpoint Protection | Antimalware, firewall, exploit guard, all configuration policies |
| 13 | BitLocker | BitLocker management policies, per-volume protection status |
| 14 | Co-management | Co-management policy and workloads, per-device state |
| 15 | Resource access | Wi-Fi (SSID/auth only), VPN, certificate and other profiles |
| 16 | Run Scripts | Scripts and approval state. Bodies require opt-in |
| 17 | Local admins | Traces of local admin/LAPS handling in CIs, apps, programs, TS steps and scripts, plus hardware inventory classes that look like local group data |

Each section is written as `NN_SectionName.csv`; sections that return no rows produce no file.

## Sensitive data

The default report uses an allowlist of inventory columns. It contains customer-specific names,
infrastructure details, user names (primary user, administrative users) and command lines for
applications and programs, which occasionally carry credentials. Review it before sharing and keep
run folders out of source control. The HTML summary does not show command lines or paths.

`00_Log.txt` and the summary CSV contain full error messages, so a failed section can be diagnosed
without a second run. They can include server and object names.

`-IncludeSensitiveData` adds raw and detailed output. XML masking is best effort. Script bodies,
command lines and other free text may contain credentials. Review all opted-in output before sharing.

## Notes

- The co-management workload value is read best-effort from the policy XML. Verify against the
  console (Cloud Attach > Workloads).
- The workload bit map is a reasonable default; confirm it for your site version.
- Large environments: the deployment type and TS step sections are the slowest. Use
  `-SkipDetails` for a first pass.
- BitLocker reports protection for distinct devices with a known `C:` status and shows coverage
  separately. Unknown or conflicting states do not count as `Protection off`.
- The Exploit Guard section uses the general configuration policy inventory. It labels matches by
  category, model, or display name. If a policy visible in the console is missing, pass its exact
  name with `-ExploitGuardPolicyName`. An empty match list is inconclusive.
- `-SkipDeviceList` reduces report output. Names and other identifiers can still appear in site
  metadata or opted-in raw content. Review the report before sharing.

## Offline regression test

From this directory, run `./tests/Test-CMInventory.ps1` in Windows PowerShell 5.1 or PowerShell 7.
The test uses mocked ConfigMgr and CIM commands and writes only temporary output.
