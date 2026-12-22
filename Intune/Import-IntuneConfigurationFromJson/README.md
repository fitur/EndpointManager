# Intune Configuration Import

Takes the sidecar JSON files produced by `Export-IntuneConfigurationInventory.ps1` and creates
those policies in a different Intune tenant, one `POST` per file, over Graph REST. Written for
the case the export leaves open: you have customer A's configuration on disk and you want it
in customer B's tenant without rebuilding it by hand in the portal.

One script, `Import-IntuneConfigurationFromJson.ps1`. The area folder name decides which Graph
endpoint each file is posted to; the script never guesses an endpoint from a file's contents.

Three things are true of every run:

- **Everything is created unassigned.** No groups, no filters, no assignment intent. Assigning
  is a deliberate second step in the portal, not something a bulk import should guess at.
- **There is no rollback.** The script only ever creates. It cannot update, cannot delete, and
  cannot undo half a run. The import report is the only record of what was created — which is
  why it is written even when the run is aborted.
- **Nothing is created that a `-WhatIf` run has not already shown.** See
  [The hard requirement](#the-hard-requirement).

## Quick start

Six steps from an export folder to policies in a target tenant. Every step has a fuller
section further down; every parameter is in the [Parameters](#parameters) table.

**1. Check PowerShell.** 7.5 or later.

```powershell
$PSVersionTable.PSVersion
```

**2. Unpack the export.** Run folders from export 1.12.0 and later hold the area folders inside
`<Tenant>_<stamp>_sidecars.zip`, not loose. The import needs them unpacked; the script says so
if it finds no area folders, but it cannot read the archive itself yet.

```powershell
Expand-Archive -Path './Contoso-AB_2026-08-20_0914_sidecars.zip' -DestinationPath ~/Import
```

**3. Create an Entra ID app registration in the TARGET tenant** and grant admin consent for the
four *Application* permissions in the [Requirements](#requirements) table — Application, not
Delegated, and `ReadWrite`, not `Read`.

**4. Give the script a credential** for that app registration.

```powershell
$env:INTUNE_TENANT_ID     = '<target-tenant-guid>'
$env:INTUNE_CLIENT_ID     = '<app-guid>'
$env:INTUNE_CLIENT_SECRET = '<secret>'
```

More than one tenant? Skip this step and put the credentials in a file instead — see
[Several customers](#several-customers). A certificate is preferred over a secret — see
[Certificate authentication](#certificate-authentication).

**5. Check the token before writing anything.**

```powershell
./Import-IntuneConfigurationFromJson.ps1 -SourceDirectory ~/Import -TestPermissionOnly
```

Expect `AllAreasReady : True`. Anything under `BlockedAreas` names the scope it is missing.
This step reads nothing, writes nothing and posts nothing.

**6. Dry run, then for real.**

```powershell
# Dry run. Contacts Graph only to read existing names; writes the report with whatIf: true
./Import-IntuneConfigurationFromJson.ps1 -SourceDirectory ~/Import -WhatIf -Verbose

# For real, one area at a time. -PlanPath is the dry run's report (a file, or the folder it
# sits in - the newest usable one is chosen); a real run without it throws
./Import-IntuneConfigurationFromJson.ps1 -SourceDirectory ~/Import -PlanPath ~/Import -Area 'Assignment-Filter'

# The rest, once the first area looks right in the portal - same plan
./Import-IntuneConfigurationFromJson.ps1 -SourceDirectory ~/Import -PlanPath ~/Import -Verbose
```

A real run **needs `-PlanPath`**. Do the real run one area at a time, at least the first time.
Both runs write an `_importreport_<stamp>.json` into the source folder, and `whatIf` in it tells
them apart — see [Output](#output). What a real run asks you before it writes is in
[How a run works](#how-a-run-works).

## Requirements

**PowerShell 7.5 or later.** Ternary operators, null-coalescing and
`ConvertFrom-Json -DateKind`. Developed on macOS 7.6.5, run against production tenants.

No modules. Graph is called directly with `Invoke-RestMethod` — no SDK to install and no
version to pin. `Microsoft.PowerShell.SecretManagement` is imported only on the path where a
customer entry asks for a vault.

**An Entra ID app registration in the target tenant**, with Application permissions and admin
consent. These are the scopes Graph wants to **create** each resource, read off each endpoint's
own Create page:

| Permission | Areas it covers |
|---|---|
| `DeviceManagementConfiguration.ReadWrite.All` | Assignment filters, Settings Catalog, device configuration templates, compliance policies, feature/quality/driver update profiles, quality update policies |
| `DeviceManagementScripts.ReadWrite.All` | Remediation scripts, platform scripts (Windows), shell scripts (macOS) |
| `DeviceManagementApps.ReadWrite.All` | App protection (iOS, Android), app configuration (managed apps, managed devices — and reading the target tenant's apps to map their ids) |
| `DeviceManagementServiceConfig.ReadWrite.All` | Autopilot deployment profiles |

Application, not Delegated — client credentials ignores delegated permissions entirely.

Two traps:

- **A `Read` scope does not satisfy a `ReadWrite` requirement.** It works the other way around,
  and only that way: `ReadWrite` covers `Read`, because Graph emits only one of the two claims.
  An app registration built for the export will authenticate here and then 403 on the first
  POST.
- **Assignment filters.** The export *reads* `assignmentFilters` with
  `DeviceManagementServiceConfig.Read.All`, but creating one needs
  `DeviceManagementConfiguration.ReadWrite.All`. The scope table in the script was read off the
  Create documentation for exactly this reason rather than derived from the export's read
  scopes.

Microsoft moved the three script endpoints from `DeviceManagementConfiguration.*` to
`DeviceManagementScripts.ReadWrite.All` on 2025-07-31. Older documentation says otherwise.

Run `-TestPermissionOnly` first. It decodes the token and names every area *present in your
source folder* that it cannot create — areas with no folder are not worth a warning.

## Environment variables

| Variable | Required | Purpose |
|---|---|---|
| `INTUNE_TENANT_ID` | Yes | Target tenant ID or verified domain |
| `INTUNE_CLIENT_ID` | Yes | App registration client ID |
| `INTUNE_CLIENT_SECRET` | One of these three | App registration secret |
| `INTUNE_CERT_THUMBPRINT` | One of these three | Certificate in the CurrentUser store |
| `INTUNE_CERT_PATH` | One of these three | PFX file on disk, for hosts with no usable store |
| `INTUNE_CERT_PASSWORD` | Only with `INTUNE_CERT_PATH` | PFX password, if the file has one |

All of these have matching parameters, but prefer the variables. Passing `-ClientSecret` on the
command line puts it in PSReadLine history and any active transcript.

## Certificate authentication

A certificate is preferred over a client secret and, when one is resolved, always wins over a
secret left in the environment — nothing has to be unset by hand.

The certificate is created and uploaded exactly as for the export; see that script's README for
the `openssl` and `New-SelfSignedCertificate` commands. Upload the `.cer` to the target
tenant's app registration under **Certificates & secrets**; the private key never leaves
wherever it was generated.

| Source | Parameter / variable | When to use |
|---|---|---|
| Certificate store | `-CertificateThumbprint` / `INTUNE_CERT_THUMBPRINT` | Interactive use. On macOS the `CurrentUser\My` store is the login Keychain. |
| PFX file | `-CertificatePath` (+ `-CertificatePassword`) / `INTUNE_CERT_PATH` (+ `INTUNE_CERT_PASSWORD`) | Unattended runs and Azure Functions, or any environment with no usable certificate store. |

`-CertificatePassword` takes a `SecureString`, not a plain string — `-CertificatePassword "text"`
does not work. Let `INTUNE_CERT_PASSWORD` populate it, or build one with
`-CertificatePassword (Read-Host -AsSecureString)`.

**macOS:** signing with a certificate whose private key ACL doesn't list `pwsh` triggers a
Keychain dialog from Security.framework, and that dialog is **not** suppressed by
`pwsh -NonInteractive`. A scheduled run hangs with nothing to answer it. Use `-CertificatePath`
for anything unattended. A PFX file *is* a credential — keep it out of synchronised folders and
out of version control.

### Several customers

`-CustomerConfigPath` reads credentials from a local JSON file instead of the environment.
`-CustomerName` picks one without prompting; leaving it out prompts — a native picker on macOS,
a numbered console menu elsewhere.

**It is the same file, the same field names and the same four precedence rules as the export**,
so one `customers.json` serves both scripts. Use the export's `customers.sample.json` as the
template. Add the filled-in copy to `.gitignore`, and `chmod 600` it — the script warns if it
is readable beyond its owner.

```powershell
./Import-IntuneConfigurationFromJson.ps1 -SourceDirectory ~/Import `
    -CustomerConfigPath ~/.intune/customers.json -CustomerName 'Fabrikam AB' -WhatIf
```

What differs from the export is what the selection *means*: there it names the tenant being
read, here it names the tenant being **written to**. Nothing checks that the target is the
tenant the source data came from — importing customer A's configuration into customer B is the
entire point of the script, so the run banner makes both sides visible instead:

```
Source : /Users/you/Import
         (export 2026-08-20T09:14:00, Contoso AB / 1111-…)
Target : Fabrikam AB  (4444-…)   WRITE
Areas  : 14 of 14 folder(s) selected, 18 file(s)
```

The source line is filled in from the export's `_manifest_*.json` if one is sitting in the
source folder, and costs no extra Graph call. Without a manifest it shows the path alone.

**`-SourceDirectory` is deliberately not readable from the customer file**, unlike the export's
`outputDirectory`. It is the data being imported, not a property of the target tenant, and
letting a customer entry supply it would make "which folder am I about to push into this
tenant" depend on which customer was picked.

## The hard requirement

**Nothing is created that a `-WhatIf` run has not already shown, and everything that is
created is on disk before the process can exit.**

The first half is enforced by the code, not by discipline: a real run needs `-PlanPath`, the
report of a `-WhatIf` run against the same tenant, and creates only the files that report
listed as `whatif` with the same content hash. See [The plan](#the-plan).

There is no rollback. When half a run fails, the import report is all that is left, so it is
written from a `finally` block rather than after the loop — the case that needs it most is the
one that never reaches the end. A global 401 halfway through leaves real objects in the target
tenant that exist nowhere else in writing, and the report is what tells you which ones.

That is also why the report is written on a `-WhatIf` run. A dry run you can read afterwards,
diff, and hand to someone else is the point of the dry run.

Two consequences that follow from the same constraint:

- **A `POST` is retried only on 429.** A 5xx or a dropped connection can happen *after* the
  service has already created the policy, so replaying it would create a second copy. 429 means
  the request was rejected before it was processed, which makes it the one status that is safe.
  `GET` keeps the export's wider retry set.
- **One confirmation, before the first write, not one per object.** See
  [How a run works](#how-a-run-works) and [Design notes](#design-notes).

## How a run works

A dry run, a plan, one confirmation, then a report.

1. **`-WhatIf`** reads the existing names once per area, writes nothing, and writes the report
   with `whatIf: true`.
2. **`-PlanPath`** binds the real run to that report; see [The plan](#the-plan).
3. **One confirmation.** A real run prints the banner and asks once, before the first write.
   `-Force` skips that prompt, which is what a scheduled run needs; interactive runs should not
   use it. A non-interactive session with no `-Force` refuses to write and stops before
   anything is created, rather than blocking on a `Read-Host` nobody will answer.
   `-Force` only skips this one prompt; it does not turn off `ShouldProcess`. `-Force -Confirm`
   therefore still prompts once per object, and an answer of No is recorded as `declined` (a
   `-WhatIf` run records `whatif`).
4. **The report** is written whatever happens next; see [Output](#output). `-ReportDirectory`
   moves it somewhere other than the source folder — use it when the source sits in OneDrive
   or Dropbox, see [Data sensitivity](#data-sensitivity).

**Scheduled runs:** run `-WhatIf` first, then `-Force -PlanPath <that report>`. A scheduled
real run without a plan throws before anything is created.

### The plan

`-PlanPath` binds a real run to a dry run. It takes the `_importreport_*.json` of a `-WhatIf`
run, or a folder, in which case the newest report in it that is a `-WhatIf` report for the
same target tenant is used. The banner names the report that was chosen. The run is refused,
before the confirmation prompt and before anything is written, when the plan:

- is not a `-WhatIf` report (`whatIf: true`), or was made against another tenant than the
  token's, or has `schemaVersion` below 2 (older reports carry no file hashes);
- cannot be found in the folder at all — the message is "run `-WhatIf` first".

A file is created only if the plan listed it as `whatif` **with the same area, file name and
SHA-256 of its content**. Any other file — added since, edited since, or shown as something
else in the plan — gets the status `not-in-plan`, a warning, and a count in `totals.notInPlan`;
the run carries on with the rest.

- The plan decides what *may* be created, `-Area` what is created *now*. `-Area` can only
  narrow the selection, so one dry run over the whole source can be followed by a real run per
  area against the same plan.
- There is no maximum age; the content hash and the name check against the tenant are what
  keep a stale plan from doing harm.
- `-WhatIf` and `-TestPermissionOnly` need no plan.

## What it covers

16 areas, all posted to `beta`:

| Area folder | Graph resource |
|---|---|
| `Assignment-Filter` | `deviceManagement/assignmentFilters` |
| `Settings-Catalog` | `deviceManagement/configurationPolicies` |
| `Device-Configuration-Templates` | `deviceManagement/deviceConfigurations` |
| `Compliance-Policy` | `deviceManagement/deviceCompliancePolicies` |
| `Remediation-Script` | `deviceManagement/deviceHealthScripts` |
| `Platform-Script-Windows` | `deviceManagement/deviceManagementScripts` |
| `Shell-Script-macOS` | `deviceManagement/deviceShellScripts` |
| `Autopilot-Deployment-Profile` | `deviceManagement/windowsAutopilotDeploymentProfiles` |
| `Windows-Feature-Update-Profile` | `deviceManagement/windowsFeatureUpdateProfiles` |
| `Windows-Quality-Update-Profile` | `deviceManagement/windowsQualityUpdateProfiles` |
| `Windows-Quality-Update-Policy` | `deviceManagement/windowsQualityUpdatePolicies` |
| `Windows-Driver-Update-Profile` | `deviceManagement/windowsDriverUpdateProfiles` |
| `App-Protection-Policy-iOS` | `deviceAppManagement/iosManagedAppProtections` |
| `App-Protection-Policy-Android` | `deviceAppManagement/androidManagedAppProtections` |
| `App-Configuration-Managed-Apps` | `deviceAppManagement/targetedManagedAppConfigurations` |
| `App-Configuration-Managed-Devices` | `deviceAppManagement/mobileAppConfigurations` — app ids are mapped, see [App configuration for managed devices](#app-configuration-for-managed-devices) |

Four more areas appear in an export and are **not** importable. They are listed explicitly in
the script so a run reports them with the reason rather than leaving you wondering why a folder
was ignored — see [Known limitations](#known-limitations).

A sidecar is a record of what a policy looked like, not a request body. Three things happen to
each file before it is posted:

- the service-owned properties are stripped;
- the double-wrapped `settings` array written by exports before 1.11.0 is flattened;
- the required properties are checked up front, so a file that cannot produce a valid policy is
  reported rather than half-created.

Duplicates are handled by reading the existing display names once per area. A file whose name
matches something already in the target tenant is skipped and reported.

### Managed installer policies

A managed installer policy (Endpoint security > App Control for Business > Managed installer)
is a `deviceHealthScript` with `deviceHealthScriptType: managedInstallerScript`, and the export
writes it into `Remediation-Script` (export 1.19.0 and later). It has no script content — Intune
supplies the script — and its one setting is `detectionScriptParameters` (`Enabled`).

- **Accepted without script content.** `detectionScriptContent` and `remediationScriptContent`
  may be null or absent for this type; a regular remediation still needs both.
- **Seen by the duplicate check.** Graph leaves these out of `GET deviceHealthScripts` unless it
  is filtered on `deviceHealthScriptType eq 'managedInstallerScript'`, so the area's names are
  read once more with that filter. One that already exists in the target is `duplicate`.
- **Not created.** Whether Graph accepts a `POST` of one is not documented — the Create
  deviceHealthScript page lists the enum value, but it is generated from the schema and has no
  example of it — and has not been tested. Rather than guess, the file gets an `unsupported`
  row, in a `-WhatIf` run and a real run alike, whose `detail` names the portal path. Create it
  there.

### App configuration for managed devices

An app configuration policy for managed devices (iOS/iPadOS, Android Enterprise) names its apps
in `targetedMobileApps` — by the **source** tenant's app ids, which do not exist in the target.
The script translates them before the POST:

1. **The source app** is looked up by id in the source folder's `Application` area. That folder
   is not imported itself (it stays `unsupported`), but it is read for this even when `-Area`
   does not select it. **Copy it into the source folder together with
   `App-Configuration-Managed-Devices`.**
2. **The target app** must have the same `@odata.type` and share a `bundleId`, `packageId` or
   `appIdentifier` with the source app. An app with none of those (a web link, for example) is
   matched on its display name, compared the same way as the duplicate check.
3. **Exactly one** target app must match. Two candidates — a VPP and a store copy of the same
   bundle, or two apps with one name — are reported as ambiguous, not guessed at. A type change
   is not followed either: an `iosVppApp` in the source does not map to an `iosStoreApp` in the
   target.

An Android Enterprise configuration that targets a single app also carries the app's package
itself (`packageId: "app:<package>"`). When that app has no sidecar in `Application`, the
package is used instead, without the type check.

If any app cannot be mapped, the file is `invalid` and `detail` says which app and why. Nothing
is posted with fewer apps than the source had. **The apps therefore have to exist in the target
tenant first** — add them, then run `-WhatIf` again.

The `detail` of a `whatif` or `created` row lists every mapping, `source-id -> target-id`. The
target tenant's apps are read once per run, so a real run maps again rather than reusing the
plan's mapping. The plan binds the file's content; an app added to or removed from the target
between the plan and the run changes what the run maps to, and the run's report shows that.

## Parameters

Read off the script's `param()` block. The script also supports the common `-WhatIf`,
`-Confirm` and `-Verbose`.

| Parameter | Type | Default | Purpose |
|---|---|---|---|
| `-SourceDirectory` | string, **required** | — | Folder containing the area sub-folders to import from. Must exist. Never read from the customer file. |
| `-PlanPath` | string | — | The `-WhatIf` report a real run is bound to: a file, or a folder (newest usable report is chosen). **A real run throws without it**; `-WhatIf` and `-TestPermissionOnly` need none. See [The plan](#the-plan). |
| `-Area` | string[] | empty = every folder found | Restrict the run to one or more area folders. Narrows the plan, never widens it. |
| `-WhatIf` | switch | — | Dry run: reads existing names, creates nothing, writes the report with `whatIf: true`. |
| `-TestPermissionOnly` | switch | — | Decode the token, report tenant, roles and the areas present in the source that it cannot create, then exit. Reads nothing and writes nothing. |
| `-Force` | switch | — | Skip the one confirmation before the first write. See [How a run works](#how-a-run-works). |
| `-ReportDirectory` | string | the source folder | Where the report is written. Must exist. Use it when the source is synchronised; see [Data sensitivity](#data-sensitivity). |
| `-TenantId` | string | `INTUNE_TENANT_ID` | Target tenant. |
| `-ClientId` | string | `INTUNE_CLIENT_ID` | App registration client ID. |
| `-ClientSecret` | string | `INTUNE_CLIENT_SECRET` | App registration secret. Prefer the variable. |
| `-CertificateThumbprint` | string | `INTUNE_CERT_THUMBPRINT` | Certificate in the CurrentUser store. |
| `-CertificatePath` | string | `INTUNE_CERT_PATH` | PFX file on disk. |
| `-CertificatePassword` | SecureString | `INTUNE_CERT_PASSWORD` | PFX password; see [Certificate authentication](#certificate-authentication). |
| `-CustomerConfigPath` | string | — | Local JSON file with per-customer credentials; the customer selected is the **target**. See [Several customers](#several-customers). |
| `-CustomerName` | string | — | Picks the target customer without prompting. Without it the run prompts; a non-interactive session stops instead. |

## Output

Two things: the result objects on the pipeline, and `_importreport_<stamp>.json` written into
the source folder next to the data it describes — the same place and the same `_` prefix
convention the export uses for its `_manifest_`. Loose `_`-prefixed files in the source root
are skipped by the "files in the root were ignored" warning, so a second run does not complain
about the first run's report.

```
Import/
  _manifest_2026-08-20_0914.json          ← the export's, if you kept it
  _importreport_2026-09-01_120437.json    ← this script's
  Settings-Catalog/
  Compliance-Policy/
```

The file name uses local time, to the second, so a run is easy to identify while browsing; the
report records the same instant in UTC, in local time, and with the offset. The file is created
before the first write and is never overwritten: if it cannot be created (it exists, or the
folder is not writable) the run stops with nothing created.

```json
{
  "schemaVersion": 2,
  "runTimestampUtc": "2026-09-01T10:04:54.0274400Z",
  "runTimestampLocal": "2026-09-01T12:04:54",
  "utcOffset": "02:00:00",
  "timeZone": "Europe/Stockholm",
  "scriptVersion": "1.4.0",
  "whatIf": true,
  "targetTenantId": "4444-…",
  "targetCustomerName": "Fabrikam AB",
  "sourceDirectory": "/Users/you/Import",
  "sourceTenantId": "1111-…",
  "sourceTenantName": "Contoso AB",
  "sourceRun": "2026-08-20T09:14:00",
  "areasSelected": "",
  "runComplete": true,
  "abortReason": "",
  "totals": { "created": 0, "duplicate": 0, "invalid": 1, "failed": 0, "indeterminate": 0,
              "whatif": 2, "declined": 0, "notInPlan": 0, "unsupported": 1, "unknownArea": 1, "blocked": 0,
              "notAttempted": 0 },
  "results": [
    { "area": "Settings-Catalog", "file": "a.json", "name": "SC test",
      "status": "whatif", "detail": "deviceManagement/configurationPolicies",
      "createdId": "", "sha256": "9F2C…" }
  ]
}
```

- `totals` is built from a fixed key list, not from `Group-Object`. A status that did not occur
  reads as `0` rather than being absent, because "no rows" and "did not happen" are different
  states and both have to be legible without interpreting the warning stream.
- `runComplete` and `abortReason` are what tell an aborted run from a finished one.
- `detail` carries the reason a row got the status it has — for a failure, Graph's own `code`
  and `message`. `createdId` is its own field so `detail` never has to be both.
- A row is written *before* its POST leaves, as `indeterminate`, and becomes `created` or
  `failed` when the answer arrives. That is what lets an interrupted run (Ctrl+C,
  `runComplete: false`, `abortReason` saying so) still name the object that was in flight. A
  re-run is safe once the object is listable in the tenant, because the name check will then
  skip it; the name stays taken for the rest of the run, so a second file with the same name
  is not posted meanwhile.

| `status` | Meaning |
|---|---|
| `created` | Posted successfully; `createdId` holds the new object's id |
| `duplicate` | A policy with that name already exists in the target tenant |
| `invalid` | The sidecar cannot produce a valid body; nothing was posted |
| `failed` | Graph refused the POST with a 4xx, so nothing was created; `detail` has the service's message |
| `indeterminate` | The POST was sent but no answer was recorded - a timeout, a dropped connection, a 5xx, or the run was interrupted. **The object may exist.** Check the target tenant before re-running |
| `whatif` | Would have been created; `sha256` is the hash of the file that was planned |
| `declined` | A real run where the answer to a per-object `-Confirm` prompt was No; nothing was posted |
| `not-in-plan` | A real run skipped it: the plan did not list it as `whatif`, or the file has changed since |
| `unsupported` | The area cannot be created from a single POST; or, with a file named, the object is a managed installer policy, which the script does not create |
| `unknown-area` | Folder name does not match a known export area |
| `blocked` | 403 — the token lacks the scope. On the area's name check the row has no file; on a POST it names the file that was refused |
| `not-attempted` | A file left in an area after a 403 on a POST stopped it; nothing was sent for it |

## Error semantics

| Error | What the script does |
|---|---|
| **403** on an area's name check | One `blocked` row for the area, no file named — every file in it would fail identically — then the next area. Intune names the scope it wants. |
| **403** on a POST | The `blocked` row names the file that was refused, every file after it in the area gets a `not-attempted` row, and the run moves on. A 403 can also be about one object, and the files before it may already have been created. |
| **Any other error** reading an area's existing names (a 400, a 5xx that outlasts the retries) | Skips that area with one `failed` row and goes on to the next. Nothing is posted into an area whose names could not be read, since there would be no duplicate check. |
| **401** | Global: the token itself is not accepted. One automatic refresh covers a genuinely stale token; a second 401 aborts the run. The report is still written, with `runComplete: false`. |
| **401 with a generic message that names no scope** | Not a permission problem; see below. |
| **400** | The report gets the full response body; see below. |

**A 401 that names no scope** is not a permission problem at all. Graph wraps an Intune-side
rejection this way, and on a developer tenant it usually means an expired Intune licence: Entra
ID keeps working, `/groups` answers fine, and every `deviceManagement` endpoint returns 401 no
matter who asks. Check `GET /v1.0/subscribedSkus` before touching the app registration.

**400** is the interesting one, and the reason `Get-GraphErrorDetail` exists. `Invoke-RestMethod`
puts the response body in `ErrorDetails.Message` and its own exception says only
`400 (Bad Request)`. The report gets the full thing:

```
Response status code does not indicate success: 400 (Bad Request). |
BadRequest: Property platforms has an invalid value notAPlatform.
```

The `configurationPolicies` endpoint is less tidy about it: it packs an entire JSON document,
`\n`-escaped, into `error.message`. `Get-GraphErrorDetail` returns that verbatim, which is the
right behaviour — the function is shared word-for-word with the export script and is not going
to be forked to unpack an Intune-internal blob.

## Known limitations

- **Four areas cannot be imported.** They are reported with the reason when their folder is
  present, rather than silently ignored:

  | Area | Why |
  |---|---|
  | `Group-Policy-Configuration-ADMX` | Needs the container created first, then one `definitionValue` per setting |
  | `Endpoint-Security-Intent` | Bound to a template ID that is not portable between tenants |
  | `Enrollment-Configuration` | Largely tenant singletons that can be edited but not created |
  | `Application` | Needs content upload, not a JSON body. Still read as a lookup for `App-Configuration-Managed-Devices` |

- **Managed installer policies are not created.** A file in `Remediation-Script` with
  `deviceHealthScriptType: managedInstallerScript` is reported as `unsupported`, because
  creating one through Graph is neither documented nor tested. Create it in the portal. See
  [Managed installer policies](#managed-installer-policies).

- **App configuration for managed devices needs its apps in the target tenant first.** Until
  1.5.0 the area was not imported at all. Now its app ids are mapped, and a file whose apps
  cannot all be found is `invalid`. See
  [App configuration for managed devices](#app-configuration-for-managed-devices).

- **Template-bound Settings Catalog policies may not be portable.** A policy whose
  `templateReference.templateFamily` is anything other than `none` — security baselines, and
  Endpoint Security in the newer `configurationPolicies` model — is validated against the
  *target* tenant's revision of that template.
  - Every setting carries a `settingInstanceTemplateReference`, and one the target does not
    recognise fails the whole POST, not just that setting. Measured: a Windows 11 baseline of
    326 settings rejected on a single reference, `deviceguard_machineidentityisolation`.
  - This is the same problem that makes `Endpoint-Security-Intent` unimportable, except it
    arrives in an area folder that looks ordinary.
  - Stripping the template references would create the policy as a plain configuration profile
    instead of a baseline — a different object in a different part of the portal — so the
    script does not do it silently. The script warns before the POST when it sees one.
- **The three script areas are not importable yet, and that is the export's gap.** The
  collection GET returns an empty `scriptContent` / `detectionScriptContent`, and those areas
  have no `DetailResourceFormat` in the export's `$policyDefinitions`, so nothing ever fetches
  the bodies. The import rejects such files as `invalid`, which is the right behaviour — a
  remediation script with no script in it is not worth creating. The fix belongs in the export.
- **A compliance policy may get an injected `scheduledActionsForRule`.** Graph refuses to
  create one without at least one scheduled action. `scheduledActionsForRule` is a navigation
  property, so a plain collection GET omits it; the export asks for it with `$expand`, so a
  current sidecar carries it. Older sidecars, and any run where the expanded query failed and
  the export fell back to a flat one, do not — and for those the import injects **block after
  0 hours** and warns. **Review the grace period in the portal afterwards.**
- **Area folders live in a zip** in export run folders from 1.12.0 onwards. Unpack first. The
  script says so if it finds no area folders, but it cannot read the archive itself yet.
- **App protection and app configuration policies are created without target apps.** The
  export does not expand `apps` for `App-Protection-Policy-iOS`, `App-Protection-Policy-Android`
  and `App-Configuration-Managed-Apps`, and the import drops the key, so the policy is created
  (201) but protects or configures no app until `targetApps` is set in the portal. The script
  warns once per created policy in those areas. Setting the apps from the script would be a
  second, writing call and is not done.
- **Compliance notification templates are not carried over.** A scheduled action's
  `notificationTemplateId` points at a template in the source tenant. It is cleared, with a
  warning naming the policy, so no notification is sent until a template is chosen in the
  portal.
- **Device configuration profiles with secrets are rejected as `invalid`.** An encrypted OMA-URI
  value (`isEncrypted: true`) or a `secretReferenceValueId` is masked or referenced to the
  source tenant in the export, so posting it would fail or create a profile with a placeholder
  instead of the secret. Create those in the portal.
- **Quality update policies and profiles are two areas.** `Windows-Quality-Update-Policy`
  holds the approval rules, hotpatch and Quick machine recovery (export 1.17.0 and later);
  `Windows-Quality-Update-Profile` holds the expedite profiles. A policy with
  `hotpatchEnabled: true` may need hotpatch prerequisites or licensing in the target tenant
  (assumed, not verified against one); without them Intune refuses the POST and the row is
  `blocked` or `failed`, nothing is created.
- **Everything is created unassigned.** Assignments are never imported.
- **File order is ordinal, and `._*` files are skipped.** Folders and files are processed in
  byte order of their names, the same on every host, because the order decides which of two
  files with the same policy name is created and which is a duplicate. `._*` AppleDouble files
  that SMB and exFAT shares add are ignored. Without `-CustomerName` a non-interactive session
  stops instead of asking which customer to use.
- **The duplicate check is name-based.** Names are compared case-insensitively after trimming
  surrounding whitespace and normalising Unicode to NFC; the name that is posted is unchanged.
  An object renamed in the target tenant is not recognised and gets created a second time.
- **No updates.** Creation only. A name that already exists is skipped, never patched — there
  is no `PATCH` path and no rollback.
- **Beta endpoints throughout.** Required for remediations, shell scripts and driver update
  profiles. Beta can change without notice.
- **Shared authentication code has drifted.** `Get-ClientCertificate` exists in three files —
  this one, the export and `New-IntuneWin32AppJson.ps1` — in three different versions, and
  `ConvertTo-Base64Url` and `New-ClientAssertion` in two. Do not "resynchronise" them by
  pasting one copy over another; the win32 copy takes a `[string]` password and catches only
  `PlatformNotSupportedException`, which the export widened deliberately.

## Data sensitivity

The source folder holds the tenant's complete security configuration, including script bodies
and security baselines. Nothing here protects it.

The **import report** is its own item, and it crosses a customer boundary: it describes the
*target* tenant — its tenant ID and every policy name created there — but by default it is
written into the *source* customer's folder. Import Contoso's export into Fabrikam's tenant and
you end up with Fabrikam's tenant ID and policy names sitting in Contoso's directory, which for
a synchronised source folder means in Contoso's OneDrive.

That is the same sensitivity class as the export's own output. Use `-ReportDirectory` to send
the report somewhere that belongs to the target customer, or somewhere that belongs to neither.

## Design notes

Why the script is shaped the way it is. Nothing here is needed to run it.

### One confirmation, not one per object

`ConfirmImpact = 'High'` would ask eighteen times, and an operator clicking through eighteen
prompts has stopped reading by the third. One gate before the first write, after the banner
that shows both sides, is the one an operator actually reads.

### On the code itself

This was written with heavy AI assistance, over days rather than a long slow burn. Worth saying
plainly rather than leaving to be discovered.

What it has going for it is that the bugs were found by **running it**, not by reading it:

- `Get-ExistingName` returned its `HashSet` without a comma guard. PowerShell enumerates a
  collection on the way out of a function, so an empty set came back as `$null` and a
  one-element set as a bare string — and a string's `.Contains()` does substring matching, so
  a policy named `Windows` would have matched `Windows 11 Baseline` and been skipped as a
  duplicate. Both failures are silent.
- Exports before 1.11.0 wrote `settings` as `[[{...}]]`, one array too deep. Posting that
  creates a Settings Catalog policy with no settings at all and returns 201. The detection is
  shape-based rather than version-based so it keeps working once every run folder has been
  regenerated.
- The export's `Invoke-GraphRequest` treats a status of `0` — no response, network error,
  timeout — as retryable. Correct for a `GET`, dangerous for a `POST`; see
  [The hard requirement](#the-hard-requirement).
- Copying the export's 401 handler verbatim would have looked right and done nothing. It nulls
  a single `$script:TokenCache`; this script caches the token and its expiry in two fields, and
  clearing only the token hands the same rejected token straight back on the retry.

Judge it on the behaviour, not the provenance. It is not certified, warrantied or supported —
and unlike the export, which only ever issues `GET`, this one writes. Read it before running it
against a tenant you care about, and start with `-TestPermissionOnly` and `-WhatIf`.

## License

MIT.
