# New-IntuneWin32AppJson.ps1

Publishes a zip-packaged PSADT application as an Intune Win32 app in one command. The script
extracts the zip, reads the metadata, builds the detection rule, uploads the app, supersedes
the previous version and assigns the app to a group.

```powershell
./New-IntuneWin32AppJson.ps1 -AppPath "./IgorPavlov_7Zip_26.02_Intune.zip"
```

## Requirements

- PowerShell 7.4 or later.
- The [IntuneWin32App](https://github.com/MSEndpointMgr/IntuneWin32App) module. The script
  installs it on first run. Pin a version with `-IntuneWin32AppVersion`.
- An Entra app registration with the `DeviceManagementApps.ReadWrite.All` **Application**
  permission and admin consent. It can authenticate with a certificate (preferred) or a client
  secret. If the upload fails with `403 Forbidden`, this permission is usually what's missing.

## Package

```
IgorPavlov_7Zip_26.02_Intune.zip
├── ApplicationInformation.md     ← or ApplicationInformation.txt, never both
├── 7Zip_26.02.intunewin          ← exactly one
└── 7Zip.png                      ← optional icon
```

### ApplicationInformation.md

The script reads the bold value on each bullet line:

```
* Application - Name          **BankID**
* Application - Publisher     **FinansiellIDTeknik**
* Application - Version       **7.19.101.3096**
* Install command             **Invoke-AppDeployToolkit.exe Install Silent**
* Uninstall command           **Invoke-AppDeployToolkit.exe Uninstall Silent**
* Architecture                **x86**
* Disk space required (MB)    **60**
* Detection type              **REG**
* Detection string            **HKEY\_LOCAL\_MACHINE\\SOFTWARE\\Wow6432Node\\BankID\\BankID Security Application\\Version = 7.19.101.3096**
```

- The script undoes Markdown escapes (`\_`, `\\`) when every backslash in a value is an escape.
  A hand-written value such as `HKLM\Software\App = Installed` is read exactly as written.
- `Architecture` is the package's architecture and sets the requirement unless you pass
  `-Architecture`. `x86` gives `x64x86`, so a 32-bit app installs on 64-bit Windows too.
  `x64` and `arm64` are used as they are.
- A value of `n/a` or `None` counts as missing. A label that appears twice stops the run.

### ApplicationInformation.txt

The older format, with the same values:

```
Application - Vendor..: IgorPavlov
Application - Name....: 7Zip
Application - Version.: 26.02
Install command.......: Invoke-AppDeployToolkit.exe Install Silent
Uninstall command.....: Invoke-AppDeployToolkit.exe Uninstall Silent
DetectionMethod.(REG).: HKLM\Software\<COMPANY>\IgorPavlov 7Zip 26.02 x64 = Installed
Estimated Disk Space..: 15 MB
```

Older packages label the commands `Intune Install command` and `Intune Uninst command`; both
spellings work.

### Detection rules

| Type | Example |
|---|---|
| Registry, version | `HKLM\SOFTWARE\...\ClientState\{GUID}\pv >= 149.0.7827.54` |
| Registry, string | `HKLM\Software\<COMPANY>\IgorPavlov 7Zip 26.02 x64 = Installed` |
| MSI | `{D9275287-A12D-49AB-94DD-EC5AC30E95FC}` |
| File, version | `%ProgramFiles%\App\file.exe >= 1.2.3` |

The script expands `HKLM`, `HKCR` and `HKCC`. It refuses `HKCU` and `HKU` because detection
runs as the system account. A file rule must compare a version, and a path may not contain a
doubled backslash. Quotes around a value (`= "Installed"`) are ignored. A value name of `(Default)` or `(Standard)`, as regedit shows the key's
unnamed value, is sent as an empty value name, which is how Intune reads the default value. If the declared detection type doesn't match the rule, the run stops.

## Authentication

Set environment variables rather than passing secrets on the command line:

```powershell
$env:INTUNE_TENANT_ID           = "..."
$env:INTUNE_CLIENT_ID           = "..."
$env:INTUNE_CERT_THUMBPRINT     = "A1B2C3..."   # or INTUNE_CLIENT_SECRET, or INTUNE_CERT_PATH + INTUNE_CERT_PASSWORD
$env:INTUNE_ASSIGNMENT_GROUP_ID = "..."         # optional; without it, the app is not assigned
```

If you have several tenants, keep the credentials in one local file (see
`customers.sample.json`). The script then asks which customer to use:

```powershell
./New-IntuneWin32AppJson.ps1 -AppPath "./App.zip" -CustomerConfigPath ~/.config/em/customers.json -CustomerName "Contoso"
```

The customer file overrides the environment variables. Anything a customer doesn't set is
cleared, so another customer's group ID can't leak in. Keep the file private (`chmod 600`)
and out of the repository.

## Examples

```powershell
# Dry run: validates the package and writes the JSON without touching Intune
./New-IntuneWin32AppJson.ps1 -AppPath "./App_1.0_Intune.zip" -WhatIf

# Required install, effective immediately
./New-IntuneWin32AppJson.ps1 -AppPath "./App_1.0_Intune.zip"

# Available in Company Portal
./New-IntuneWin32AppJson.ps1 -AppPath "./App_1.0_Intune.zip" -AssignmentIntent available

# Next Patch Tuesday: available 00:00, deadline 12:00
./New-IntuneWin32AppJson.ps1 -AppPath "./App_1.0_Intune.zip" -PatchTuesday

# Your own schedule
./New-IntuneWin32AppJson.ps1 -AppPath "./App_1.0_Intune.zip" `
    -AvailableTime (Get-Date "2026-09-01 08:00") -DeadlineTime (Get-Date "2026-09-08 17:00")

# Pilot now, production 24 h later, then retire earlier versions
./New-IntuneWin32AppJson.ps1 -AppPath "./App_1.0_Intune.zip" `
    -PilotGroupId "1111..." -ProductionGroupId "2222..." -RetireSuperseded
```

The script returns an object you can use in further automation:

```powershell
$result = ./New-IntuneWin32AppJson.ps1 -AppPath "./App.zip"
$result.AppId; $result.SupersededApp; $result.UploadVerified
```

## Version handling

- **Supersedence is automatic.** Uploading `7-Zip 26.02` supersedes the latest deployed lower
  version with the same base name, such as `7-Zip 26.01`. Similar names like `7-Zip Pro 26.01`
  or `My 7-Zip 26.01` are left alone. `-SupersedenceType Replace` uninstalls the old version
  first; the default `Update` installs over it.
- **`-RetireSuperseded`** cleans up the remaining older versions once the upload and the
  assignment have succeeded. It removes their assignments and supersedence links and renames
  them `... (TBD)` so you can delete them by hand later.
- **Duplicates are refused.** If the same name and version already exist in the tenant, the
  script stops before uploading.

## Names and descriptions

`IntuneAppDescriptions.json` supplies the Company Portal description and, optionally, the
display name. Entries are matched against `Application - Name`, ignoring case and punctuation:

```json
"7Zip": { "displayName": "7-Zip", "description": "## 7-Zip\n\n..." }
```

With this entry the app is named `7-Zip 26.02`. Without one, it is named
`<Publisher> <Name> <Version>`.

## Parameters

| Parameter | Default | Description |
|---|---|---|
| `-AppPath` | — | **Required.** Path to the zip file |
| `-AssignmentGroupId` | env var | Entra group to assign to |
| `-AssignmentIntent` | `required` | `required`, `available` or `uninstall` |
| `-AssignmentNotification` | `showAll` | `showAll`, `showReboot` or `hideAll` |
| `-PatchTuesday` / `-AvailableTime` / `-DeadlineTime` | — | Schedule (see the examples) |
| `-UseLocalTime` | `$true` | Interpret times as each device's local time |
| `-PilotGroupId` / `-ProductionGroupId` | — | Two-ring rollout; set both |
| `-ProductionDelayHours` / `-DeadlineOffsetHours` | `24` / `24` | Production ring schedule |
| `-RetireSuperseded` | off | Retire older versions |
| `-SupersedenceType` | `Update` | `Update` or `Replace` |
| `-Architecture` | `x64` | `x64`, `x86`, `arm64`, `x64x86`, `AllWithARM64` |
| `-MinimumWindowsRelease` | `W11_21H2` | Minimum OS version |
| `-DescriptionsPath` | repo copy | Path or URL to the descriptions file |
| `-Owner` | env var | Owner shown on the app |
| `-Developer` | `Advania` | Developer shown on the app |
| `-CustomerConfigPath` / `-CustomerName` | — | Credentials for several tenants |
| `-CertificateThumbprint` / `-CertificateStoreLocation` | — / `CurrentUser` | Certificate from the OS store |
| `-CertificatePath` / `-CertificatePassword` | — | Certificate from a PFX file |
| `-IntuneWin32AppVersion` | — | Pins the module version |
| `-Quiet` | off | Hides upload progress |
| `-WhatIf` | — | Dry run |

## Good to know

- The app is uploaded immediately, even when the assignment is scheduled for later.
- Times use the clock of the machine running the script. Run it in the same time zone as the
  devices, or pass explicit times.
- Each app gets one detection rule.
- The script changes return code 1641 from hard reboot to soft reboot after the upload.
- The generated JSON (Graph format, UTF-16 LE) is saved next to the zip file.
- The script was written with heavy AI assistance and has been tested against production
  tenants. Run it with `-WhatIf` first.

## License

MIT.
