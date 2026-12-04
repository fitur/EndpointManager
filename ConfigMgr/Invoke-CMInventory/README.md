# Configuration Manager Inventory

Read-only inventory of a Configuration Manager (MECM/SCCM) environment. One script,
`Invoke-CMInventory.ps1`, uses the ConfigurationManager PowerShell module (plus WMI/DCOM
against the SMS Provider for status and inventory data) and writes a timestamped run folder:

- one CSV per section (semicolon-delimited, UTF-8 with BOM so Excel opens it correctly)
- `Raw\Xml` with sanitized policy, ADR, CI, firewall and co-management XML for deeper analysis
- `Raw\Scripts` with detection scripts, CI discovery/remediation scripts and Run Scripts bodies
- `00_Summary.html` / `00_Summary.csv` with key metrics and per-section status, and `00_Log.txt`
- a ZIP of the whole folder

Useful as a take-over/assessment snapshot ("what is actually in this site?") and as input for
migration planning towards Intune and co-management.

**The script only reads. Nothing is changed in the environment.**

## Quick start

Run on a machine with the Configuration Manager console installed, in Windows PowerShell 5.1
(x64) or PowerShell 7.

```powershell
.\Invoke-CMInventory.ps1
```

If no CMSite drive exists, or you want to be explicit:

```powershell
.\Invoke-CMInventory.ps1 -SiteCode P01 -ProviderMachineName cm01.contoso.local -CustomerTag k-xyz
```

A faster, lighter run that skips per-object parsing and the full device list:

```powershell
.\Invoke-CMInventory.ps1 -SkipDetails -SkipDeviceList
```

## Parameters

| Parameter | Default | Purpose |
| --- | --- | --- |
| `-SiteCode` | auto-detected from CMSite drive | Site code |
| `-ProviderMachineName` | auto-detected from CMSite drive | SMS Provider server |
| `-OutputPath` | `Desktop\CMInventory` | Root folder; a timestamped subfolder is created per run |
| `-CustomerTag` | `CM` | Prefix for the run folder and ZIP |
| `-Delimiter` | `;` | CSV delimiter |
| `-SkipDetails` | off | Skips slow per-object parsing: deployment types, CI settings, TS steps, client setting values |
| `-SkipDeviceList` | off | Skips the full device CSV (summaries are still produced) |
| `-NoZip` | off | Does not create the ZIP |

## Requirements

- Configuration Manager console installed (provides the `ConfigurationManager` module)
- PowerShell 5.1 or 7
- Read access in CM (e.g. *Read-only Analyst*) with **all** security scopes and collections
- WMI/DCOM access to the SMS Provider for the status and inventory sections. Without it those
  sections are skipped and logged; the rest still runs.

Sections whose cmdlets do not exist in the site's CM version (for example resource access
profiles, removed from 2203) are skipped and noted as such in the summary.

## What is collected

| # | Area | Contents |
| --- | --- | --- |
| 01 | Site infrastructure | Sites and versions, updates, site system roles and status, component status, maintenance tasks, DP groups, content status, boundaries and groups, discovery methods, accounts, CMG, Azure services |
| 02 | Security (RBAC) | Administrative users, security roles, security scopes |
| 03 | Devices | Device list, client version and OS build summaries, active/inactive, co-managed |
| 04 | Client settings | All client settings, every setting type/value, and their assignments |
| 05 | Collections | Collections, membership rules, maintenance windows, collection variables (masked values hidden) |
| 06 | Applications | Apps and deployment types: install/uninstall, detection, requirements, dependencies, supersedence |
| 07 | Deployments | All deployments, with a flag for broad targets (All Systems / All Users) |
| 08 | Packages | Packages and programs with command lines |
| 09 | OSD | Task sequences and steps, boot images, OS images, upgrade packages, driver packages |
| 10 | Software updates | SUGs, ADRs (+ raw XML), deployment packages, subscribed products/classifications, sync status, servicing plans, third-party catalogs |
| 11 | Compliance | Configuration items (+ settings and scripts), baselines, baseline deployments |
| 12 | Endpoint Protection | Antimalware, firewall, exploit guard, all configuration policies |
| 13 | BitLocker | BitLocker management policies, per-volume protection status |
| 14 | Co-management | Co-management policy and workloads, per-device state |
| 15 | Resource access | Wi-Fi (SSID/auth only), VPN, certificate and other profiles |
| 16 | Run Scripts | Scripts, approval state, bodies |
| 17 | Local admins | Traces of local admin/LAPS handling in CIs, apps, programs, TS steps and scripts, plus hardware inventory classes that look like local group data |

Each section is written as `NN_SectionName.csv`; sections that return no rows produce no file.

## Sensitive data

- Wi-Fi pre-shared keys, passwords and BitLocker key material are masked in the raw XML;
  BitLocker recovery keys are not read at all.
- **Script bodies are exported as-is** (`Raw\Scripts`), and may contain hostnames, paths or
  embedded credentials. Review the folder before the ZIP leaves the team.
- Output contains device names, user names and infrastructure details. The repository
  `.gitignore` excludes `*.csv` and `*.log`, but keep run folders out of source control anyway.

## Notes

- The co-management workload value is read best-effort from the policy XML. Verify against the
  console (Cloud Attach > Workloads).
- The workload bit map is a reasonable default; confirm it for your site version.
- Large environments: the deployment type and TS step sections are the slowest. Use
  `-SkipDetails` for a first pass.
- `Set-CMQueryResultMaximum` is raised to 100000 so large device/collection sets are not truncated.
