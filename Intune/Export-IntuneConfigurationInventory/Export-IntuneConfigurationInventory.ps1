<#
.SYNOPSIS
    Exports an inventory of Intune policies/configurations to a per-run folder containing a
    CSV, a manifest and one JSON file per policy, via Microsoft Graph REST.

.DESCRIPTION
    Reads policies from Microsoft Graph using the client credentials flow (no Graph SDK).

    Output layout:

        <OutputDirectory>/
            <TenantName>/
                <yyyy-MM-dd HH-mm>/
                    IntuneConfigurationInventory_<Tenant>_<yyyy-MM-dd_HHmm>.csv
                    _manifest_<yyyy-MM-dd_HHmm>.json
                    <Tenant>_<yyyy-MM-dd_HHmm>_sidecars.zip
                        <Policy-Area>/<Name>_<Id>.json   (one archive entry per policy)
                        <Policy-Area>/<Name>_<Id>.ps1|.sh   (script areas; remediations get _detect / _remediate)
                    _changeset_<...>.json   (only with -CompareWithPrevious)
                    AppInstallStatus_<yyyy-MM-dd_HHmm>.csv   (only with -IncludeAppInstallStatus)
                    DeviceInventory_<yyyy-MM-dd_HHmm>.csv   (only with -IncludeDeviceInventory)
                    _auditevents_<yyyy-MM-dd_HHmm>.json   (only with -IncludeAuditActor)
                    _settingdefinitions_<yyyy-MM-dd_HHmm>.json   (only with -IncludeSettingDefinitions)

    Folder and file names use LOCAL time so a run is easy to identify while browsing.
    The manifest records the same instant in UTC, in local time and with the UTC offset,
    so nothing is ambiguous. Note that a scheduled run on a UTC host (Azure Functions)
    will name its folder in UTC.

    The CSV holds one row per policy with metadata, assignments, a SHA256 hash of the
    configuration and the path to its JSON file, relative to the run folder. The
    configuration itself lives in the sidecar file: embedding it inline produced single
    cells of 284 000 characters, far past Excel's 32 767 limit and past the default field
    limit of most CSV readers. The per-area sidecar folders are packed into
    <Tenant>_<stamp>_sidecars.zip at the end of the run, so ConfigurationFile in the CSV
    (and in the change set) is the name of an entry in that archive, not a loose path.

    Both the JSON files and the hash are built from a canonicalised object (keys sorted
    with ordinal comparison, array order preserved). Graph does not guarantee property
    order, so without this every run would look like a change. JSON is written indented
    so per-policy diffs are readable line by line.

    The manifest records every area with its status and object count, which lets a
    diffing agent tell "this area was empty" from "we could not read this area" - the
    difference between no change and an apparent mass deletion.

    File names are reduced to ASCII. macOS stores names decomposed (NFD) while Linux
    compares byte-exact, so a Swedish character in a path would make every entry in the
    CSV unresolvable once the folder is copied to another platform.

    The sidecar archive is written after the comparison, so a run being diffed still reads
    its own sidecars as loose files and only earlier runs are read out of their archive.
    A consumer that resolves ConfigurationFile opens <run>/<Tenant>_<stamp>_sidecars.zip
    and reads the named entry; the manifest carries the archive name and entry count.

.NOTES
    REQUIRED MICROSOFT GRAPH *APPLICATION* PERMISSIONS (admin consent required):
        DeviceManagementConfiguration.Read.All  - Settings Catalog, templates (deviceConfigurations),
                                                  ADMX, compliance policies, Endpoint Security intents,
                                                  Windows update profiles and quality update
                                                  policies (approval rules, hotpatch)
        DeviceManagementScripts.Read.All        - Remediation scripts and managed installer policies
                                                  (deviceHealthScripts), PowerShell platform scripts,
                                                  macOS shell scripts.
                                                  Enforced separately from Configuration.Read.All -
                                                  those areas return 403 without it.
        DeviceManagementApps.Read.All           - App protection / app configuration policies
        DeviceManagementServiceConfig.Read.All  - Autopilot profiles, enrollment configurations,
                                                  assignment filters
        Group.Read.All                          - Resolve group object IDs to display names
        Policy.Read.All                         - ONLY needed when -IncludeConditionalAccess is used
        DeviceManagementManagedDevices.Read.All - ONLY needed when -IncludeDeviceInventory is used

    OPTIONAL:
        Organization.Read.All                   - Tenant display name for the root folder.
                                                  Without it the folder falls back to the tenant GUID.

    A ReadWrite variant satisfies its Read counterpart; Graph emits only one of the two claims.

    Known empty columns: Endpoint Security intents do not expose createdDateTime, so that
    column is always blank for that area. Not a defect.

    Error semantics: Intune names the missing scope on 403 ("Application must have one of the
    following scopes: ..."). A 401 with a generic Forbidden and no scope name is not a permission
    problem - check that the tenant has an active Intune licence.

    DATA SENSITIVITY: the output contains the tenant's complete security configuration,
    including script bodies, baselines and any credential-bearing profiles. Nothing in this
    script protects the artefacts - the folder and the zip are unencrypted and inherit the
    permissions of -OutputDirectory. Do not point -OutputDirectory at a synchronised folder
    (OneDrive, Dropbox) unless that is a deliberate decision, and treat the zip as customer
    confidential material when handing it over.

    Execution policy: signed or RemoteSigned/Bypass. No elevation required.
    Secrets: read from environment variables by default. Prefer SecretManagement or a
    certificate credential over a client secret for anything long-lived.

    Certificate authentication (-CertificateThumbprint or -CertificatePath) is preferred over
    a client secret and takes precedence whenever a certificate is resolved. On macOS, the
    CurrentUser\My store used for thumbprint lookup is Keychain-backed, and signing triggers a
    Keychain access dialog from Security.framework - not suppressed by pwsh -NonInteractive,
    reproduced on a production machine. Thumbprint lookup is therefore for interactive use
    only; -CertificatePath is what unattended runs and Azure Functions need, since neither has
    a Keychain to prompt against. A PFX is itself a credential, unlike a thumbprint, and does
    not belong in a synchronised folder (OneDrive, Dropbox) or in version control.

    Version:        1.19.0
    Creation Date:  2026-07-30
    Last Updated:   2026-12-22
    Author:         Peter Olausson
    Contact:        fitur@duck.com

    CHANGELOG

        1.19.0 - 2026-12-22
            Managed installer policies (Endpoint security > App Control for Business > Managed
            installer) are exported. They are deviceHealthScripts with deviceHealthScriptType
            'managedInstallerScript', and Graph leaves them out of GET deviceHealthScripts unless
            the request filters on that type, so no earlier version ever saw them. The Remediation
            Script area now makes one more list call with
            $filter=deviceHealthScriptType eq 'managedInstallerScript' and merges the result in by
            id, so an object is never exported twice. Same permission,
            DeviceManagementScripts.Read.All.

            New-PolicyDefinition takes -ExtraFilter for this. -ExtraQuery could not be used: it is
            appended inside $expand= and cannot carry a $filter. A filtered read that rejects
            $expand=assignments is retried flat with the assignments read per object, like the
            list fallback. Any other failure of it skips the whole area rather than exporting it
            without them, which the next comparison would have reported as their removal.

            Both script bodies are null for this type. No entity GET is made for it and no .ps1 is
            written, so nothing warns and the record is not degraded. detectionScriptParameters
            (Enabled) is kept as the list returns it. PolicyType is 'managedInstallerScript' rather
            than the shared odata type 'deviceHealthScript'; the platform stays Windows.

            CHANGED OUTPUT (once): new CSV rows in the Remediation Script area, and the first
            comparison after upgrading lists each managed installer policy as added on the
            Remediation Scripts page. The area itself is not new, so the change set stays reliable
            and no comparabilityNotes entry is written. No ConfigurationHash moves.

        1.18.0 - 2026-12-08
            -OutputDirectory accepts '~' and relative paths. '~/Downloads' used to fail (or
            land in a folder literally named '~'), because the files are written with .NET
            methods that do not expand '~' and resolve relative paths against the process
            working directory instead of the PowerShell location. The folder is now resolved
            to an absolute path once, before anything is written. Applies to outputDirectory
            in the customer file too.

            -IncludeAuditActor reads every change of the last 30 days. The window no longer
            starts at the previous run, so a run the day after another still shows the last
            month's changes; the 20-page cap (4000 events) is gone; failed write attempts are
            left out alongside reads, since they changed nothing.

            CHANGED OUTPUT: _auditevents_ and auditActors can hold more events than before
            (always 30 days) and no longer hold failed attempts. windowStartUtc is always 30
            days before the run. No ConfigurationHash moves.

        1.17.1 - 2026-11-23
            Follow-up fixes (W48). No change in output for an unchanged tenant.

            No more "Parameter 'NoTypeInformation' is obsolete" warning per CSV on PowerShell
            7.5+: the parameter has had no effect since 7.0 and is gone from Export-StableCsv;
            the CSV bytes are the same.

            -CustomerName "A,B" now works with pwsh -File, which is how a scheduled task,
            launchd or cron calls the script and which passes the list as one string. A name
            that matches a customer as a whole still wins, since a customer name may contain a
            comma; otherwise the string is split on commas and every part must be a customer.
            README updated.

            -NoPlatformSplit is removed from the internal comparison: nothing ever set it.
            platformSplit stays in the change set and is always true.

        1.17.0 - 2026-11-23
            Added the area "Windows Quality Update Policy"
            (deviceManagement/windowsQualityUpdatePolicies). Intune shows two kinds of object on
            its Quality updates tab: the expedite profiles, which were already exported, and the
            quality update policies - approval rules, hotpatch, Quick machine recovery - which
            Graph keeps in a separate collection and which were missing from the export, the CSV
            and the change set. Hotpatch policies and the approval policies that Autopatch
            deploys with are now read. The same permission as the other update profiles,
            DeviceManagementConfiguration.Read.All; nothing new to consent to. If the list call
            rejects $expand=assignments, the existing fallback reads the assignments per object.

            The change set page that held the feature, quality and driver update policies is now
            titled "Windows Updates" instead of "Windows Update Rings": update rings are
            deviceConfigurations and sit on the configuration page, not there. pageKey is
            unchanged.

            README: area count and list, the permission table, and a note that Autopatch groups
            and policies created through the Windows Updates API are not exported.

            CHANGED OUTPUT (once): a new area in the manifest and new CSV rows; the first
            comparison after upgrading lists every quality update policy as added, and, because
            the area is absent from the baseline, writes a comparabilityNotes entry and sets
            reliable = false for that run; pageTitle and category of the updates page change.
            No ConfigurationHash moves.

        1.16.0 - 2026-11-11
            Review fixes (W46) and several customers in one run. No ConfigurationHash moves.
            What changes in the output, once, is listed under CHANGED OUTPUT.

            Several customers. -CustomerName takes several names, -AllCustomers takes every
            customer in the file, and the picker allows multiple selection (cmd-click on
            macOS; 1,3,5-7 or A in the console). With more than one customer the script runs
            itself once per customer, in turn, each in its own script scope, passing on only
            the customer name. A failed customer does not stop the others; the run ends with a
            summary and, if any failed, an error. -TenantId, -ClientId, -ClientSecret,
            -Certificate* and -TenantName cannot be combined with several customers.
            -CustomerName and -AllCustomers now require -CustomerConfigPath (before, a
            -CustomerName without it was silently ignored). The rest of the customer file is
            cleared from memory once the chosen customer's values are read.

            Correctness. Run and audit timestamps are written as ISO 8601 UTC; before, they
            went through [string] on a DateTime (MM/dd/yyyy, no zone), which also sorted
            auditActors wrongly across a year boundary and shifted the audit window by the
            host's UTC offset. The script stops before writing if the tenant folder's newest
            run belongs to another tenant, and the comparison refuses a baseline from another
            tenant. A failed per-object assignment read marks the record degraded. An unknown
            filter degrades a record only when the filter area itself could not be read. An
            area read only in the current run makes the change set reliable = false. Paths
            from the user are used with -LiteralPath, so a folder like "out [test]" works.

            Other. A broadly readable customer file is warned about on Windows too. The git
            work tree warning covers any output folder. Ordinal ordering for fieldChanges,
            unreliableAreas, _settingdefinitions_ and deviceInventorySummary. exportComplete
            and the incomplete-export warning come from the per-area results. The platform
            functions read the taxonomy directly. OutputType added on the array-returning
            helpers. Changelog entries 1.10.0 to 1.14.0 compressed to one line each.

            CHANGED OUTPUT (once): baselineRunUtc / currentRunUtc in the change set and
            activityDateTime in _auditevents_ and auditActors are ISO 8601 (...Z); the order
            of fieldChanges and of the keys in the manifest's deviceInventorySummary can
            change (ordinal: Windows before iOS); the INCOMPLETE EXPORT warning names each
            area with its role. Not done: -NoPlatformSplit removal (waiting for a decision),
            the hash of raw script bytes, datetime offsets, Functions timeout and folder names.

        Earlier releases, one line each. Full entries are in git history.

        1.15.0 - 2026-11-02  Review fixes (W44): LF in JSON and CSV on every OS, ordinal sorting,
                            a deterministic sidecar archive without the run stamp in entry names,
                            comparability notes and degradedRecords, owner-only output folders.
        1.14.0 - 2026-10-21  -IncludeDeviceInventory: DeviceInventory_<stamp>.csv with one row per
                            managed device (OS, build and release, compliance, last sync, owner
                            type); needs DeviceManagementManagedDevices.Read.All.
        1.13.0 - 2026-09-03  Script bodies of remediations, platform and shell scripts exported,
                            in the sidecar and as .ps1/.sh files. ONE-TIME WAVE: the hash of the
                            three script areas moved once.
        1.12.1 - 2026-08-31  Documentation only: changelog entries 1.9.0 and older compressed.
        1.12.0 - 2026-08-31  Sidecar folders packed into one <Tenant>_<stamp>_sidecars.zip per
                            run; BREAKING for a consumer that opened ConfigurationFile as a
                            path. -CompressOutput removed.
        1.11.0 - 2026-08-28  [[...]] double-wrapping of detail settings and relationships fixed
                            (ONE-TIME WAVE for those policies); -IncludeSettingDefinitions added.
        1.10.1 - 2026-08-28  -IncludeAppInstallStatus moved to the getAppsInstallSummaryReport
                            report: a cached aggregation, apps without a row left out.
        1.10.0 - 2026-08-27  -IncludeAuditActor: a projected _auditevents_ sidecar and auditActors
                            on added and modified policies in the change set.
        1.9.0 - 2026-08-27  Merged Compare-IntuneConfigurationInventory.ps1 in as the Comparison
                            region and Invoke-InventoryComparison; -ComparePath removed.
        1.8.0 - 2026-08-26  Certificate authentication (-CertificateThumbprint / -CertificatePath)
                            as an alternative to a client secret, preferred when both resolve;
                            -CertificatePassword became a SecureString; usedLicenseCount and
                            releaseDateTime dropped from the configuration and the hash.
        1.7.0 - 2026-08-20  Applications added as their own area, with an AssignmentIntent column;
                            largeIcon and per-device install counts kept out of the hash.
        1.6.0 - 2026-08-20  Multi-customer credentials via -CustomerConfigPath / -CustomerName; an
                            optional value the customer does not define is cleared, not inherited.
        1.5.0 - 2026-08-05  Explicit credential preflight, split 401/403 handling, phantom-row
                            fix, per-second file stamps, and -CompareWithPrevious.
        1.4.0 - 2026-07-31  Added -CompressOutput, a run-folder zip for handover (removed in 1.12.0).
        1.3.0 - 2026-07-31  Output restructured into <Tenant>/<timestamp>/ with ASCII-only names.
        1.2.0 - 2026-07-30  Configuration moved from the CSV into one JSON sidecar per policy, with
                            a manifest recording each area's status and count.
        1.1.0 - 2026-07-30  Ordinal key canonicalisation before hashing, JSON depth 10 to 20, split
                            401/403 exceptions, empty-value-array phantom-row fix.
        1.0.0 - 2026-07-30  First working version: 18 policy areas over Graph REST, no SDK; nextLink
                            pagination, Retry-After backoff, deterministic CSV row and column order.

.EXAMPLE
    $env:INTUNE_TENANT_ID     = '00000000-0000-0000-0000-000000000000'
    $env:INTUNE_CLIENT_ID     = '00000000-0000-0000-0000-000000000000'
    $env:INTUNE_CLIENT_SECRET = 'your-secret'
    .\Export-IntuneConfigurationInventory.ps1 -Verbose

.EXAMPLE
    # Export and diff against the previous run in one command. The change set lands in the
    # new run folder as _changeset_vs_<previous>.json, or _changeset_baseline.json on a
    # first run.
    .\Export-IntuneConfigurationInventory.ps1 -CompareWithPrevious -Verbose

.EXAMPLE
    # Pick one or more customers from a local credential file - prompts when -CustomerName is
    # omitted (1,3,5-7 or A for all in the console menu; multiple selection on macOS)
    .\Export-IntuneConfigurationInventory.ps1 -CustomerConfigPath ~/.intune/customers.json -Verbose

.EXAMPLE
    # Unattended run against one named customer
    .\Export-IntuneConfigurationInventory.ps1 -CustomerConfigPath ~/.intune/customers.json `
        -CustomerName 'Contoso' -CompareWithPrevious

.EXAMPLE
    # Several customers in one command, one after the other; one customer's failure does not
    # stop the rest, and the run ends with an error if any failed
    .\Export-IntuneConfigurationInventory.ps1 -CustomerConfigPath ~/.intune/customers.json `
        -CustomerName 'Contoso', 'Fabrikam' -OutputDirectory ~/Intune-Data -CompareWithPrevious

.EXAMPLE
    # Permission check for every customer in the file - one line per customer
    .\Export-IntuneConfigurationInventory.ps1 -CustomerConfigPath ~/.intune/customers.json `
        -AllCustomers -TestPermissionOnly

.EXAMPLE
    # Permission check only - decodes the token, reports tenant, roles and affected areas.
    .\Export-IntuneConfigurationInventory.ps1 -TestPermissionOnly -Verbose

.EXAMPLE
    # Certificate from the CurrentUser store (login Keychain on macOS) - no secret involved.
    $env:INTUNE_CERT_THUMBPRINT = '0123456789ABCDEF0123456789ABCDEF01234567'
    .\Export-IntuneConfigurationInventory.ps1 -Verbose

.EXAMPLE
    # PFX on disk - the form for Azure Functions and other environments with no usable
    # certificate store. CertificatePassword is a SecureString, so it is never passed as a
    # plain string on the command line: leave it to the INTUNE_CERT_PASSWORD fallback, or
    # build one with (Read-Host -AsSecureString) if the parameter is needed explicitly.
    $env:INTUNE_CERT_PATH     = '/home/site/wwwroot/intune.pfx'
    $env:INTUNE_CERT_PASSWORD = 'your-pfx-password'
    .\Export-IntuneConfigurationInventory.ps1 -Verbose
#>

#Requires -Version 7.4

[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSAvoidUsingConvertToSecureStringWithPlainText', '',
    Justification = 'Plaintext originates outside the script; conversion is the containment point.')]
param(
    [string]$TenantId = $env:INTUNE_TENANT_ID,

    [string]$ClientId = $env:INTUNE_CLIENT_ID,

    [string]$ClientSecret = $env:INTUNE_CLIENT_SECRET,

    # Certificate authentication, preferred over a client secret. Thumbprint looks the
    # certificate up in the current user's store - the login Keychain on macOS, the
    # certificate store on Windows - so the private key never leaves the OS keystore.
    # Use the path form where no store exists, such as a Linux-based Azure Function.
    [string]$CertificateThumbprint = $env:INTUNE_CERT_THUMBPRINT,

    [string]$CertificatePath = $env:INTUNE_CERT_PATH,

    # SecureString rather than string: X509Certificate2 has a SecureString overload, so the
    # plaintext never has to be materialised, and PSScriptAnalyzer stops flagging the
    # parameter. The environment variable is still plaintext - it is converted here rather
    # than carried any further.
    [securestring]$CertificatePassword = $(
        if (-not [string]::IsNullOrEmpty($env:INTUNE_CERT_PASSWORD)) {
            ConvertTo-SecureString -String $env:INTUNE_CERT_PASSWORD -AsPlainText -Force
        }
    ),

    # Root under which the per-tenant folder is created. Defaults to the script folder.
    [string]$OutputDirectory,

    # Overrides the tenant name looked up from Graph. Useful when the organisation
    # display name is unhelpful but the folder should say something else.
    [string]$TenantName,

    # Comma keeps the CSV parseable even though group lists inside cells are semicolon-separated.
    [ValidateSet(',', ';', "`t")]
    [string]$Delimiter = ',',

    # Default 20, not 10: measured Settings Catalog settingInstance trees reach depth 12,
    # and ConvertTo-Json truncates silently past the limit.
    [ValidateRange(2, 100)]
    [int]$JsonDepth = 20,

    # Produce a change set against the previous run once the export finishes, in the same
    # command. Runs Invoke-InventoryComparison over this tenant's run folders; a failure
    # there is warned about, never fatal, since the export on disk is already complete.
    [switch]$CompareWithPrevious,

    # Settings Catalog / Endpoint Security settings, and remediation / platform / shell script
    # bodies, each need one extra call per policy. Skip for a fast run.
    [switch]$SkipDetailedSettings,

    # Collect per-app installation counts into a separate CSV. Deliberately not part of the
    # inventory: install counts change every time a device checks in, so folding them into
    # ConfigurationHash would report every app as changed on every run. One reports call now,
    # not one per app; the counts are a cached aggregation whose age Intune does not report.
    [switch]$IncludeAppInstallStatus,

    # Collect one row per managed device - OS version, Windows release, compliance state,
    # last sync - into DeviceInventory_<stamp>.csv. Same rule as -IncludeAppInstallStatus:
    # device state changes on every check-in, so it stays out of the inventory, out of every
    # ConfigurationHash and out of the change set. Needs DeviceManagementManagedDevices.Read.All,
    # which the other areas do not; without it the switch warns and the export is unaffected.
    [switch]$IncludeDeviceInventory,

    # Fetch every Intune audit event of the last 30 days that made a change (successful
    # Create/Patch/Delete/Action/(Set|Remove)Reference; reads and failed attempts are left
    # out) and attach the actor (person or automation) to added/modified policies in the
    # change set. Without the switch
    # no auditEvents call is made at all - not "fetch and filter out". Needs no new Entra
    # permission: the audit log sits behind DeviceManagementApps.Read.All, which the app
    # already has. actor.ipAddress / userId / userPermissions are never written to disk.
    [switch]$IncludeAuditActor,

    # Fetch Settings Catalog detail with $expand=settingDefinitions and write a run-wide
    # _settingdefinitions_<stamp>.json so a consumer can turn a settingDefinitionId (and a
    # choice value like ..._letappsaccesslocation_1) into readable text. The definitions are
    # stripped back out of each policy's configuration before hashing, so the switch never
    # moves a ConfigurationHash. Without it, no $expand and no file.
    [switch]$IncludeSettingDefinitions,

    [switch]$IncludeConditionalAccess,

    # Local JSON file holding per-customer credentials. When supplied, the customer is
    # selected (prompted for unless -CustomerName or -AllCustomers is given) and its values
    # are used instead of the environment variables.
    [string]$CustomerConfigPath,

    # One or more customers from the customer file. With more than one, the script runs once
    # per customer, in turn, and the credential parameters (-TenantId, -ClientId,
    # -ClientSecret, -Certificate*) and -TenantName cannot be used: they belong to one tenant.
    [string[]]$CustomerName,

    # Every customer in the customer file, without the picker. Not combinable with -CustomerName.
    [switch]$AllCustomers,

    # Decode the token, report tenant, roles and affected areas, exit.
    [switch]$TestPermissionOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#region Customer selection

# Resolves credentials from a local multi-customer JSON file. Self-contained on purpose:
# the script stays a single file that can be copied to a machine on its own.
#
# The credential parameters default to the INTUNE_* environment variables, which are
# evaluated when the script is invoked, so the values have to be assigned here rather than
# by setting the environment. This must also run BEFORE the credential preflight below,
# which throws on an empty TenantId - with a customer file the environment is legitimately
# empty until this block has populated the variables.
function Get-BroadReadRule {
    # The allow rules among the given file access rules that let Everyone, Users or
    # Authenticated Users read the file. SIDs are compared, since the group names are
    # localised. Same logic as New-IntuneWin32AppJson.ps1, so the two scripts warn alike.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rule)

    $broadSids = 'S-1-1-0', 'S-1-5-32-545', 'S-1-5-11'
    $readData = [System.Security.AccessControl.FileSystemRights]::ReadData
    return , @($Rule | Where-Object {
        [string]$PSItem.AccessControlType -eq 'Allow' -and
        $PSItem.IdentityReference.Value -in $broadSids -and
        ($PSItem.FileSystemRights -band $readData) -eq $readData
    })
}

function ConvertFrom-SelectionAnswer {
    # '1,3,5-7' or 'A' for all -> 1-based indexes in the order given, no duplicates.
    # Returns nothing for anything that is not a valid selection; callers wrap the call in @().
    [CmdletBinding()]
    [OutputType([int[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Answer,
        [Parameter(Mandatory)][int]$Count
    )

    $trimmed = $Answer.Trim()
    if ($trimmed -match '^(a|all|\*)$') { return (1..$Count) }

    $indexes = [System.Collections.Generic.List[int]]::new()
    $tokens = @($trimmed -split '[,\s]+' | Where-Object { $PSItem -ne '' })
    if ($tokens.Count -eq 0) { return }

    foreach ($token in $tokens) {
        $first = 0
        $last = 0
        if ($token -match '^(\d+)$' -and [int]::TryParse($Matches[1], [ref]$first)) {
            $last = $first
        }
        elseif ($token -match '^(\d+)-(\d+)$' -and
               [int]::TryParse($Matches[1], [ref]$first) -and [int]::TryParse($Matches[2], [ref]$last)) {
            if ($first -gt $last) { return }
        }
        else { return }

        if ($first -lt 1 -or $last -gt $Count) { return }
        foreach ($index in $first..$last) {
            if (-not $indexes.Contains($index)) { $indexes.Add($index) }
        }
    }
    return $indexes.ToArray()
}

if ($AllCustomers -and $CustomerName) {
    throw '-AllCustomers and -CustomerName cannot be combined.'
}
if (($AllCustomers -or $CustomerName) -and -not $CustomerConfigPath) {
    throw '-CustomerName and -AllCustomers select from a customer file; pass -CustomerConfigPath.'
}

if ($CustomerConfigPath) {

    if (-not (Test-Path -LiteralPath $CustomerConfigPath -PathType Leaf)) {
        throw "Customer config '$CustomerConfigPath' does not exist or is not a file."
    }
    $customerConfigResolved = (Resolve-Path -LiteralPath $CustomerConfigPath).Path

    # Warn when the file is readable by more than its owner. UnixMode is not populated on Windows.
    if (-not $IsWindows) {
        $configItem = Get-Item -LiteralPath $customerConfigResolved
        if ($configItem.PSObject.Properties.Name -contains "UnixMode" -and
            $configItem.UnixMode.Substring(4) -match '[rwx]') {
            Write-Warning "'$customerConfigResolved' is readable beyond its owner ($($configItem.UnixMode)). Run: chmod 600 '$customerConfigResolved'"
        }
    }
    else {
        # Windows has no UnixMode; look at the ACL for read access granted to everyone. A failure
        # to read the ACL is not worth stopping for, so it only produces a verbose note.
        try {
            $broadRules = Get-BroadReadRule -Rule (Get-Acl -LiteralPath $customerConfigResolved).GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])
            if ($broadRules.Count -gt 0) {
                Write-Warning "'$customerConfigResolved' is readable by Everyone, Users or Authenticated Users. Run: icacls '$customerConfigResolved' /inheritance:r /grant:r `"$($env:USERNAME):(R,W)`""
            }
        }
        catch {
            Write-Verbose "Could not read the ACL of '$customerConfigResolved': $($PSItem.Exception.Message)"
        }
    }

    try {
        $customerConfig = Get-Content -LiteralPath $customerConfigResolved -Raw -Encoding UTF8 |
            ConvertFrom-Json -AsHashtable -ErrorAction Stop
    }
    catch {
        throw "Could not parse '$customerConfigResolved' as JSON: $($PSItem.Exception.Message)"
    }

    if (-not $customerConfig.ContainsKey("customers")) {
        throw "'$customerConfigResolved' has no 'customers' array."
    }

    $customers = @($customerConfig["customers"] | Where-Object { $_ -and $_.ContainsKey("name") -and $_["name"] })
    if ($customers.Count -eq 0) {
        throw "'$customerConfigResolved' contains no usable customer entries."
    }

    $duplicateNames = @($customers | Group-Object { $_["name"] } | Where-Object { $_.Count -gt 1 })
    if ($duplicateNames.Count -gt 0) {
        throw "Duplicate customer names in '$customerConfigResolved': $(($duplicateNames.Name) -join ', ')"
    }

    # Select the customers: all of them, by name, or ask. $selectedNames holds the names as
    # the file spells them, in the order chosen, without duplicates.
    $selectedNames = [System.Collections.Generic.List[string]]::new()
    if ($AllCustomers) {
        foreach ($entry in $customers) { $selectedNames.Add([string]$entry['name']) }
    }
    elseif ($CustomerName) {
        # pwsh -File does not split 'A,B' into an array, so a scheduled call passes one string.
        # A name that matches as a whole wins - a customer name may itself contain a comma -
        # and only otherwise is the string split on commas.
        $requestedNames = foreach ($entry in $CustomerName) {
            $wholeMatch = $customers | Where-Object { $PSItem['name'] -eq $entry } | Select-Object -First 1
            if ($wholeMatch -or $entry -notmatch ',') { $entry }
            else { ($entry -split ',') | ForEach-Object { $PSItem.Trim() } | Where-Object { $PSItem } }
        }
        foreach ($requested in $requestedNames) {
            $match = $customers | Where-Object { $PSItem['name'] -eq $requested } | Select-Object -First 1
            if (-not $match) {
                throw ('Customer ''{0}'' not found. Available: {1}' -f $requested, (($customers | ForEach-Object { $PSItem['name'] }) -join ', '))
            }
            if ($selectedNames -notcontains [string]$match['name']) { $selectedNames.Add([string]$match['name']) }
        }
    }
    else {
        # No console to ask in: Read-Host would hang or throw in a non-interactive host.
        if (-not [string]::IsNullOrWhiteSpace($env:FUNCTIONS_WORKER_RUNTIME)) {
            throw '-CustomerName or -AllCustomers is required when running in Azure Functions; there is no console to pick a customer in.'
        }

        # Native picker on macOS, console menu everywhere else and on cancel/failure
        if ($IsMacOS) {
            $quotedNames = ($customers | ForEach-Object { '"' + (($PSItem['name'] -replace '\\', '\\') -replace '"', '\"') + '"' }) -join ', '
            # One name per line: a joined list would be ambiguous for a name that contains ', '.
            $appleScript = @(
                ('set chosen to choose from list {{{0}}} with prompt "Select customer tenant(s)" with title "EndpointManager" with multiple selections allowed' -f $quotedNames)
                'if chosen is false then return "false"'
                'set AppleScript''s text item delimiters to linefeed'
                'return chosen as text'
            )
            $osaArgs = foreach ($line in $appleScript) { '-e'; $line }
            $chosenNames = @(& osascript @osaArgs 2>$null)
            if ($chosenNames.Count -eq 1 -and $chosenNames[0] -eq 'false') { throw 'Customer selection cancelled.' }
            if ($LASTEXITCODE -eq 0) {
                foreach ($chosen in $chosenNames) {
                    $match = $customers | Where-Object { $PSItem['name'] -eq ([string]$chosen).Trim() } | Select-Object -First 1
                    if ($match -and $selectedNames -notcontains [string]$match['name']) { $selectedNames.Add([string]$match['name']) }
                }
            }
        }

        if ($selectedNames.Count -eq 0) {
            Write-Host "`nAvailable customers:" -ForegroundColor Cyan
            for ($i = 0; $i -lt $customers.Count; $i++) {
                Write-Host ('  [{0}] {1}' -f ($i + 1), $customers[$i]['name'])
            }
            while ($selectedNames.Count -eq 0) {
                $answer = Read-Host "`nSelect customer(s) (e.g. 1,3,5-7, A for all, Q to quit)"
                if ($answer -match '^\s*[Qq]') { throw 'Customer selection cancelled.' }
                $picked = @(ConvertFrom-SelectionAnswer -Answer $answer -Count $customers.Count)
                if ($picked.Count -eq 0) {
                    Write-Warning ('Enter numbers between 1 and {0}, for example 1,3,5-7, or A for all, or Q to quit.' -f $customers.Count)
                    continue
                }
                foreach ($index in $picked) { $selectedNames.Add([string]$customers[$index - 1]['name']) }
            }
        }
    }

    # More than one customer: run this script once per customer and stop here. Each run gets
    # its own script scope, so the token cache, the name caches and the policy definitions
    # (which the $expand fallback mutates) cannot follow one tenant into the next. The child
    # reads the customer file itself - only the name is passed on, never a secret.
    if ($selectedNames.Count -gt 1) {
        $tenantBound = @(@('TenantId', 'ClientId', 'ClientSecret', 'CertificateThumbprint', 'CertificatePath',
                'CertificatePassword', 'TenantName') | Where-Object { $PSBoundParameters.ContainsKey($PSItem) })
        if ($tenantBound.Count -gt 0) {
            throw ('-{0} belongs to one tenant and cannot be combined with several customers. Remove it, or select one customer.' -f ($tenantBound -join ', -'))
        }
        if ([string]::IsNullOrWhiteSpace($PSCommandPath)) {
            throw 'Several customers need the script to run from a file, so that it can start itself once per customer.'
        }

        $sharedTenants = @($customers | Where-Object { $selectedNames -contains [string]$PSItem['name'] } |
            Group-Object -Property { [string]$PSItem['tenantId'] } | Where-Object { $PSItem.Count -gt 1 })
        foreach ($shared in $sharedTenants) {
            Write-Warning ('Tenant {0} is selected more than once under different customer names.' -f $shared.Name)
        }

        $customerConfig = $null
        $customers = $null

        $outcomes = [System.Collections.Generic.List[pscustomobject]]::new()
        $position = 0
        foreach ($selectedName in $selectedNames) {
            $position++
            Write-Host ('=== [{0}/{1}] {2} ===' -f $position, $selectedNames.Count, $selectedName) -ForegroundColor Cyan

            $childArgs = @{} + $PSBoundParameters
            [void]$childArgs.Remove('AllCustomers')
            $childArgs['CustomerName'] = @($selectedName)

            $emitted = [System.Collections.Generic.List[object]]::new()
            try {
                # Emitted as they arrive, with the customer attached, so a pipeline consumer
                # sees the same object as from a single run plus one property.
                & $PSCommandPath @childArgs | ForEach-Object {
                    $emitted.Add($PSItem)
                    $PSItem | Add-Member -NotePropertyName Customer -NotePropertyValue $selectedName -PassThru
                }
                $childResult = ($emitted.Count -gt 0) ? $emitted[$emitted.Count - 1] : $null
                $complete = ($null -ne $childResult -and $null -ne $childResult.PSObject.Properties['ExportComplete']) ? [bool]$childResult.ExportComplete : $true
                $outcomes.Add([pscustomobject]@{ Customer = $selectedName; Succeeded = $true; Complete = $complete; Message = '' })
            }
            catch [System.Exception] {
                # One tenant's failure must not cost the others their run.
                Write-Warning ('{0}: failed - {1}' -f $selectedName, $PSItem.Exception.Message)
                $outcomes.Add([pscustomobject]@{ Customer = $selectedName; Succeeded = $false; Complete = $false; Message = $PSItem.Exception.Message })
            }
        }

        $failed = @($outcomes | Where-Object { -not $PSItem.Succeeded })
        $incomplete = @($outcomes | Where-Object { $PSItem.Succeeded -and -not $PSItem.Complete })
        Write-Host ('Customers: {0} succeeded, {1} failed.' -f ($outcomes.Count - $failed.Count), $failed.Count)
        if ($incomplete.Count -gt 0) {
            Write-Warning ('Export incomplete for: {0}' -f (($incomplete | ForEach-Object { $PSItem.Customer }) -join ', '))
        }
        if ($failed.Count -gt 0) {
            # Terminating (ErrorActionPreference is Stop), so a scheduled caller sees a failure.
            Write-Error ('{0} of {1} customer(s) failed: {2}' -f $failed.Count, $outcomes.Count, (($failed | ForEach-Object { $PSItem.Customer }) -join ', '))
        }
        return
    }

    $customer = $customers | Where-Object { $PSItem['name'] -eq $selectedNames[0] } | Select-Object -First 1

    foreach ($requiredKey in "tenantId", "clientId") {
        if (-not ($customer.ContainsKey($requiredKey) -and $customer[$requiredKey])) {
            throw "Customer '$($customer["name"])' is missing '$requiredKey'."
        }
    }

    # Secret comes either inline or from a SecretManagement vault
    $usesVault = ($customer.ContainsKey("secretVault") -and $customer["secretVault"]) -or
                 ($customer.ContainsKey("secretName")  -and $customer["secretName"])

    # Certificate takes precedence over a secret when the customer defines one
    $customerThumbprint = $customer.ContainsKey("certificateThumbprint") ? [string]$customer["certificateThumbprint"] : ""
    $customerCertPath   = $customer.ContainsKey("certificatePath")       ? [string]$customer["certificatePath"]       : ""

    if ($customerThumbprint -or $customerCertPath) {
        if (-not $PSBoundParameters.ContainsKey("CertificateThumbprint")) { $CertificateThumbprint = $customerThumbprint }
        if (-not $PSBoundParameters.ContainsKey("CertificatePath"))       { $CertificatePath       = $customerCertPath }

        # Rule 3 of the credential pattern taken to its conclusion: an explicit parameter
        # wins, which means it also has to clear the competing source. Without this, a
        # customer thumbprint plus a command-line -CertificatePath trips the "not both"
        # guard in preflight.
        if ($PSBoundParameters.ContainsKey("CertificatePath")) {
            $CertificateThumbprint = ""
        }
        elseif ($PSBoundParameters.ContainsKey("CertificateThumbprint")) {
            $CertificatePath = ""
        }

        if (-not $PSBoundParameters.ContainsKey("CertificatePassword")) {
            $customerCertPassword = $customer.ContainsKey("certificatePassword") ? [string]$customer["certificatePassword"] : ""
            # No implicit String -> SecureString conversion exists in PowerShell, so convert
            # explicitly. An omitted key has to become $null, not an empty SecureString.
            if ([string]::IsNullOrEmpty($customerCertPassword)) {
                $CertificatePassword = $null
            }
            else {
                $CertificatePassword = ConvertTo-SecureString -String $customerCertPassword -AsPlainText -Force
            }
        }
        # Make sure a secret left in the environment cannot shadow the certificate
        $ClientSecret = $null
    }
    elseif ($usesVault) {
        if (-not (($customer.ContainsKey("secretVault") -and $customer["secretVault"]) -and
                  ($customer.ContainsKey("secretName")  -and $customer["secretName"]))) {
            throw "Customer '$($customer["name"])' must define both secretVault and secretName, or neither."
        }
        if (-not (Get-Module -ListAvailable -Name Microsoft.PowerShell.SecretManagement)) {
            throw "Customer '$($customer["name"])' uses a secret vault, but Microsoft.PowerShell.SecretManagement is not installed."
        }
        Import-Module Microsoft.PowerShell.SecretManagement -ErrorAction Stop
        $ClientSecret = Get-Secret -Vault $customer["secretVault"] -Name $customer["secretName"] -AsPlainText -ErrorAction Stop
        if (-not $ClientSecret) {
            throw "Secret '$($customer["secretName"])' in vault '$($customer["secretVault"])' is empty."
        }
    }
    elseif ($customer.ContainsKey("clientSecret") -and $customer["clientSecret"]) {
        $ClientSecret = [string]$customer["clientSecret"]
    }
    else {
        throw "Customer '$($customer["name"])' has no certificate, no clientSecret and no secretVault/secretName."
    }

    $TenantId = [string]$customer["tenantId"]
    $ClientId = [string]$customer["clientId"]

    # --- script-specific optional values ---
    # The file is authoritative: a value the customer does not define is cleared rather than
    # left at whatever the environment held, so a value from a previously selected customer
    # cannot follow into this run.
    #
    # TenantName is the one that matters here, and it is this script's equivalent of the
    # assignment group in the upload script: it names the output folder. Inheriting customer
    # A's name would write customer B's complete security configuration into A's folder.
    # Cleared it falls back to the name read from Graph, which is always correct.
    if (-not $PSBoundParameters.ContainsKey("TenantName")) {
        $TenantName = $customer.ContainsKey("tenantName") ? [string]$customer["tenantName"] : $null
    }
    if (-not $PSBoundParameters.ContainsKey("OutputDirectory")) {
        $OutputDirectory = $customer.ContainsKey("outputDirectory") ? [string]$customer["outputDirectory"] : $null
    }
    # Conditional Access needs Policy.Read.All, which not every customer grants. Cleared it
    # returns to $false, so a customer that does not opt in cannot inherit a skipped area.
    if (-not $PSBoundParameters.ContainsKey("IncludeConditionalAccess")) {
        $IncludeConditionalAccess = [bool]($customer.ContainsKey("includeConditionalAccess") -and $customer["includeConditionalAccess"])
    }
    # Same reasoning: DeviceManagementManagedDevices.Read.All is not granted everywhere.
    if (-not $PSBoundParameters.ContainsKey("IncludeDeviceInventory")) {
        $IncludeDeviceInventory = [bool]($customer.ContainsKey("includeDeviceInventory") -and $customer["includeDeviceInventory"])
    }
    # Values with a working default are only replaced, never cleared
    if ($customer.ContainsKey("jsonDepth") -and $customer["jsonDepth"] -and
        -not $PSBoundParameters.ContainsKey("JsonDepth")) {
        $JsonDepth = [int]$customer["jsonDepth"]
    }

    # The customer file holds every customer's secret in clear text. Only the chosen one was
    # needed, and it is now in the credential parameters; do not let the rest outlive the
    # read (a dot-sourced run or a reused runspace would keep them).
    $selectedCustomerName = [string]$customer['name']
    $customerConfig = $null
    $customers = $null
    $customer = $null
    $customerCertPassword = $null

    Write-Host ('Customer: {0}  (tenant {1})' -f $selectedCustomerName, $TenantId) -ForegroundColor Green
}

# Azure Functions: the default output folder is $PSScriptRoot, which is read-only under
# run-from-package, and a local path there does not survive the instance. Fail before the
# first Graph call rather than after reading every policy.
if (-not [string]::IsNullOrWhiteSpace($env:FUNCTIONS_WORKER_RUNTIME) -and
    [string]::IsNullOrWhiteSpace($OutputDirectory)) {
    throw '-OutputDirectory is required when running in Azure Functions; point it at mounted storage (for example Azure Files).'
}

#endregion Customer selection

#region Credential preflight

# Validation attributes only run on BOUND parameters, never on default values. With
# [ValidateNotNullOrEmpty()] on these three, an unset INTUNE_* variable passes silently
# and surfaces much later as a request against "login.microsoftonline.com//oauth2/...".
# Checking here turns that into one clear message.
foreach ($credential in @(
        @{ Name = 'TenantId'; Value = $TenantId; Variable = 'INTUNE_TENANT_ID' }
        @{ Name = 'ClientId'; Value = $ClientId; Variable = 'INTUNE_CLIENT_ID' })) {
    if ([string]::IsNullOrWhiteSpace($credential.Value)) {
        throw ('Missing {0}. Pass -{0} or set $env:{1}.' -f $credential.Name, $credential.Variable)
    }
}

# Either a certificate or a secret, and a certificate wins when both are present.
$script:UseCertificate = -not ([string]::IsNullOrWhiteSpace($CertificateThumbprint) -and
                               [string]::IsNullOrWhiteSpace($CertificatePath))

if ($script:UseCertificate) {
    if ($CertificateThumbprint -and $CertificatePath) {
        throw 'Specify either -CertificateThumbprint or -CertificatePath, not both.'
    }
    if (-not [string]::IsNullOrWhiteSpace($ClientSecret)) {
        Write-Verbose 'A certificate and a client secret are both present - the certificate is used and the secret ignored.'
    }
}
elseif ([string]::IsNullOrWhiteSpace($ClientSecret)) {
    throw 'No credential supplied. Provide a certificate (-CertificateThumbprint or -CertificatePath, or $env:INTUNE_CERT_THUMBPRINT / $env:INTUNE_CERT_PATH) or a client secret (-ClientSecret or $env:INTUNE_CLIENT_SECRET).'
}

$guidPattern = '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'

if ($ClientId -notmatch $guidPattern) {
    throw ('ClientId "{0}" is not a GUID.' -f $ClientId)
}

# A tenant may legitimately be addressed by GUID or by verified domain name. The
# multi-tenant aliases (common/organizations) are not valid for client credentials.
if ($TenantId -notmatch $guidPattern -and $TenantId -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*\.[A-Za-z]{2,}$') {
    throw ('TenantId "{0}" is neither a GUID nor a domain name.' -f $TenantId)
}

if ($PSBoundParameters.ContainsKey('ClientSecret')) {
    Write-Warning 'ClientSecret was passed as a parameter - it is now in PSReadLine history, any active transcript and potentially the process list. Prefer $env:INTUNE_CLIENT_SECRET, a SecretManagement vault or a certificate credential.'
}

#endregion Credential preflight

# Two distinct types so the main loop can tell a global auth failure (abort) from a
# per-resource permission gap (skip that area, keep the rest of the inventory).
class GraphAuthenticationException : System.Exception {
    GraphAuthenticationException([string]$message) : base($message) {}
}
class GraphAuthorizationException : System.Exception {
    GraphAuthorizationException([string]$message) : base($message) {}
}

# Script-scoped state must exist before first read - StrictMode throws on unassigned variables.
$script:TokenCache = $null
$script:AuthContext = [pscustomobject]@{
    TenantId     = $TenantId
    ClientId     = $ClientId
    ClientSecret = $ClientSecret
    # Populated in the Main region, once Get-ClientCertificate has been defined. Resolving
    # it once up front rather than per token request matters because a Keychain lookup can
    # prompt, and a bad certificate should surface before any Graph work starts. The resolved
    # object is deliberately never disposed: New-ClientAssertion needs its private key to
    # re-sign an assertion on every token renewal, not just the first, for the life of the run.
    Certificate  = $null
}
$script:GroupNameCache = @{}
$script:FilterNameCache = @{}
# True once the assignment-filter area has been read, so an id missing from the cache then
# means a filter that no longer exists, not a lookup that could not be made.
$script:FilterAreaRead = $false
# Group ids whose lookup failed for a reason other than 404 - the name is unknown, not gone.
$script:GroupLookupFailed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

#region Helpers

function Get-ObjectProperty {
    # StrictMode Latest throws on missing properties of a PSCustomObject, and Graph omits
    # properties instead of returning null - so every property read goes through here.
    # The comparison region relies on it for the same reason: exports written by different
    # script versions legitimately lack a column, and a missing one must read as absent.
    # CAUTION: an empty array value is unrolled by 'return' and comes back as $null.
    # Callers that must distinguish "property absent" from "property is an empty array"
    # have to probe PSObject.Properties directly - see Get-GraphCollection.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowNull()]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )
    if ($null -eq $InputObject) { return $null }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Get-GraphErrorDetail {
    # Invoke-RestMethod puts the raw HTTP response body in ErrorDetails.Message. Without this the
    # caller only sees "403 (Forbidden)" and never sees which scope Intune actually wants.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $message = $ErrorRecord.Exception.Message
    $details = $ErrorRecord.ErrorDetails
    if ($null -eq $details -or [string]::IsNullOrWhiteSpace($details.Message)) { return $message }

    try {
        $parsed = $details.Message | ConvertFrom-Json
        $graphError = Get-ObjectProperty -InputObject $parsed -Name 'error'
        if ($null -ne $graphError) {
            return '{0} | {1}: {2}' -f $message,
                (Get-ObjectProperty -InputObject $graphError -Name 'code'),
                (Get-ObjectProperty -InputObject $graphError -Name 'message')
        }
    }
    catch [System.Exception] {
        # Body was not JSON - fall through and return it verbatim.
    }
    return '{0} | {1}' -f $message, $details.Message
}

function Join-OrdinalUnique {
    # Ordinal and case-sensitive. Sort-Object collates by the host culture (sv-SE puts A-ring
    # after Z, en-US after A) and -Unique folds case, so the same set of groups joined differently
    # on another machine, and two groups differing only in case collapsed into one.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyCollection()][string[]]$Value, [string]$Separator = ';')
    $set = [System.Collections.Generic.SortedSet[string]]::new(
        [string[]]@($Value | Where-Object { $null -ne $PSItem }), [System.StringComparer]::Ordinal)
    return ($set -join $Separator)
}

function Get-OrdinalSortedRow {
    # Sort-Object has no ordinal mode. OrderBy is stable and takes an explicit comparer;
    # the key joins the properties with NUL so they compare field by field.
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row,
        [Parameter(Mandatory)][string[]]$Property
    )
    $names = $Property
    $keySelector = [System.Func[object, string]] {
        param($item)
        @(foreach ($name in $names) { [string]$item.$name }) -join [char]0
    }.GetNewClosure()
    return [object[]][System.Linq.Enumerable]::ToArray(
        [System.Linq.Enumerable]::OrderBy([object[]]@($Row), $keySelector, [System.StringComparer]::Ordinal))
}

function ConvertTo-CanonicalObject {
    <#
        Recursively rebuilds an object with dictionary/property keys sorted.
        Ordinal sorting, not Sort-Object: culture-aware collation would order the same
        keys differently on a Swedish workstation and on an agent running elsewhere,
        which is exactly the instability this is meant to remove.
        Array order is preserved - element order can carry meaning in Graph payloads.

        The dictionary and PSCustomObject branches are deliberately kept separate: this
        is the hot path, and merging them behind a common key/value projection costs
        readability and pipeline overhead for no functional gain.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()]$InputObject)

    if ($null -eq $InputObject) { return $null }

    # Strings are IEnumerable - must be handled before the collection branch.
    if ($InputObject -is [string]) { return $InputObject }

    if ($InputObject -is [System.Collections.IDictionary]) {
        $keys = [string[]]@($InputObject.Keys)
        [System.Array]::Sort($keys, [System.StringComparer]::Ordinal)

        $ordered = [ordered]@{}
        foreach ($key in $keys) {
            $ordered[$key] = ConvertTo-CanonicalObject -InputObject $InputObject[$key]
        }
        return $ordered
    }

    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $names = [string[]]@($InputObject.PSObject.Properties.Name)
        [System.Array]::Sort($names, [System.StringComparer]::Ordinal)

        $ordered = [ordered]@{}
        foreach ($name in $names) {
            $ordered[$name] = ConvertTo-CanonicalObject -InputObject $InputObject.PSObject.Properties[$name].Value
        }
        return $ordered
    }

    if ($InputObject -is [System.Collections.IEnumerable]) {
        $list = @(foreach ($element in $InputObject) { ConvertTo-CanonicalObject -InputObject $element })
        return , $list
    }

    return $InputObject
}

function ConvertFrom-JwtPayload {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Token)

    $segments = $Token.Split('.')
    if ($segments.Count -lt 2) { throw 'Token is not a JWT.' }

    # Base64url -> base64, and restore the padding that JWT encoding strips.
    $payload = $segments[1].Replace('-', '+').Replace('_', '/')
    switch ($payload.Length % 4) {
        2 { $payload += '==' }
        3 { $payload += '=' }
    }
    return [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($payload)) | ConvertFrom-Json
}

function Test-RoleSatisfied {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$GrantedRole,
        [Parameter(Mandatory)][string]$RequiredRole
    )
    if ($RequiredRole -in $GrantedRole) { return $true }
    # ReadWrite is a superset of Read, and Graph emits only one of the two claims.
    return (($RequiredRole -replace '\.Read\.', '.ReadWrite.') -in $GrantedRole)
}

function ConvertTo-SafeFileNamePart {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)

    # ASCII-only file names. macOS stores names in NFD, Linux compares byte-exact, and a
    # normalisation mismatch would make every path in the CSV unresolvable on the consuming
    # side. Decompose first, then drop the combining marks: a-ring -> a, o-diaeresis -> o.
    # This also neutralises path traversal from a hostile tenant display name.
    $decomposed = $Value.Normalize([System.Text.NormalizationForm]::FormD)
    $builder = [System.Text.StringBuilder]::new()
    foreach ($char in $decomposed.ToCharArray()) {
        if ([System.Globalization.CharUnicodeInfo]::GetUnicodeCategory($char) -ne
            [System.Globalization.UnicodeCategory]::NonSpacingMark) {
            [void]$builder.Append($char)
        }
    }

    $safe = $builder.ToString() -replace '[^A-Za-z0-9._-]+', '-'
    $safe = $safe -replace '-{2,}', '-'
    # Regex rather than Trim(): no dependency on .NET overload resolution.
    return ($safe -replace '^[-._]+|[-._]+$', '')
}

function New-ConfigurationFileName {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$DisplayName,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Id
    )
    # Name first so the folder is navigable, id second so the file survives a rename. No run
    # stamp: entry names inside the sidecar archive must not change between two runs against
    # an unchanged tenant, or the archive can never be byte-identical. The run folder, the
    # archive name and the manifest carry the stamp instead.
    # 40 characters keeps the deepest path well inside Windows' 260 character limit;
    # the id guarantees uniqueness, so the name only has to be recognisable.
    $namePart = ConvertTo-SafeFileNamePart -Value $DisplayName
    if ($namePart.Length -gt 40) {
        $namePart = ($namePart.Substring(0, 40) -replace '[-._]+$', '')
    }
    if ([string]::IsNullOrWhiteSpace($namePart)) { $namePart = 'unnamed' }

    $idPart = [string]::IsNullOrWhiteSpace($Id) ? 'no-id' : (ConvertTo-SafeFileNamePart -Value $Id)
    return '{0}_{1}.json' -f $namePart, $idPart
}

function New-AreaResult {
    # Single shape for the manifest's per-area records, used by both skip paths and the
    # success path so they cannot drift apart.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]$Definition,
        [Parameter(Mandatory)][ValidateSet('exported', 'skipped')][string]$Status,
        [int]$ObjectCount = 0,
        [AllowEmptyString()][string]$Reason = ''
    )
    return [pscustomobject][ordered]@{
        area         = $Definition.Area
        resource     = $Definition.Resource
        status       = $Status
        objectCount  = $ObjectCount
        requiredRole = $Definition.RequiredRole
        reason       = $Reason
    }
}

function Get-TenantDisplayName {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$TenantId)

    # Organization.Read.All is optional, so every failure path falls back to the GUID
    # rather than derailing the export over a cosmetic folder name.
    try {
        $org = Invoke-GraphRequest -Uri 'https://graph.microsoft.com/v1.0/organization?$select=displayName,verifiedDomains'
        $organizations = @(Get-ObjectProperty -InputObject $org -Name 'value')

        if ($organizations.Count -gt 0) {
            $name = [string](Get-ObjectProperty -InputObject $organizations[0] -Name 'displayName')
            if (-not [string]::IsNullOrWhiteSpace($name)) { return $name }

            # No display name set - the initial onmicrosoft.com prefix is the next best label.
            $domains = @(Get-ObjectProperty -InputObject $organizations[0] -Name 'verifiedDomains')
            $initial = $domains | Where-Object {
                $true -eq (Get-ObjectProperty -InputObject $PSItem -Name 'isInitial')
            } | Select-Object -First 1

            if ($null -ne $initial) {
                return ([string](Get-ObjectProperty -InputObject $initial -Name 'name')) -replace '\.onmicrosoft\.com$', ''
            }
        }
    }
    catch [System.Exception] {
        Write-Verbose ('Could not read organisation name - using tenant ID for the folder. {0}' -f $PSItem.Exception.Message)
    }
    return $TenantId
}

function Get-ClientCertificate {
    <#
    .SYNOPSIS
        Resolves the client certificate used for app-only authentication.

    .DESCRIPTION
        Two sources are supported, in this order:

          Thumbprint : looked up in the CurrentUser\My store. That store is the login
                       Keychain on macOS and the certificate store on Windows, so the key
                       never leaves the OS keystore. Preferred for interactive use.
          Path       : a PFX file, for environments with no usable store such as a
                       Linux-based Azure Function or a container.

        Returns $null when neither is supplied, which tells the caller to fall back to
        client secret authentication.

    .NOTES
        New-IntuneWin32AppJson.ps1 has a similar function, but the two are deliberately not
        kept in step (decided when that script was reviewed). The copies have drifted: this
        one takes the PFX password as a SecureString, like -CertificatePassword everywhere in
        this script, and its catch around the EphemeralKeySet attempt is broad, for the reason
        given at the catch. A later move to Key Vault is a one-line addition here: fetch the
        PFX bytes and construct the same object.
    #>
    [CmdletBinding()]
    [OutputType([System.Security.Cryptography.X509Certificates.X509Certificate2])]
    param(
        [Parameter()][AllowEmptyString()][string]$Thumbprint,
        [Parameter()][AllowEmptyString()][string]$Path,
        [Parameter()][securestring]$Password
    )

    if ($Thumbprint -and $Path) {
        throw 'Specify either a certificate thumbprint or a certificate path, not both.'
    }

    if ($Thumbprint) {
        # Strip spaces and any invisible characters that survive a copy from the portal
        $normalized = ($Thumbprint -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()

        $store = [System.Security.Cryptography.X509Certificates.X509Store]::new('My', 'CurrentUser')
        try {
            $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadOnly)
            $found = $store.Certificates | Where-Object { $PSItem.Thumbprint -eq $normalized }
        }
        finally {
            $store.Close()
        }

        $certificate = @($found) | Select-Object -First 1
        if (-not $certificate) {
            throw "No certificate with thumbprint '$normalized' in the CurrentUser store. Import the PFX first, or use -CertificatePath."
        }
        if (-not $certificate.HasPrivateKey) {
            throw "Certificate '$normalized' has no private key. Import the PFX, not just the .cer public part."
        }
        return $certificate
    }

    if ($Path) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
            throw "Certificate file '$Path' does not exist or is not a file."
        }
        $bytes = [System.IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Path).Path)
        $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]

        # EphemeralKeySet keeps the private key out of any on-disk keystore, but it is not
        # supported on macOS, where it throws. Fall back rather than fail there.
        try {
            $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
                $bytes, $Password, $flags::EphemeralKeySet)
        }
        catch [System.Exception] {
            # Broadened from PlatformNotSupportedException: a wrong PFX password throws
            # CryptographicException on the EphemeralKeySet attempt too, so narrowing the
            # catch would only delay the same error to the DefaultKeySet retry below, not
            # prevent it. Trade-off: an unrelated load failure (corrupt PFX) is retried here
            # as well, and the message the user sees is whatever the retry throws, not
            # necessarily the original cause.
            Write-Verbose 'Could not load with EphemeralKeySet - retrying with the default key set.'
            $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
                $bytes, $Password, $flags::DefaultKeySet)
        }

        if (-not $certificate.HasPrivateKey) {
            throw "Certificate '$Path' has no private key. Export the PFX with the private key included."
        }
        return $certificate
    }

    return $null
}

function ConvertTo-Base64Url {
    # JWT uses base64url: '+' and '/' swapped for '-' and '_', padding stripped.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][byte[]]$Bytes)

    return [System.Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function New-ClientAssertion {
    <#
    .SYNOPSIS
        Builds a signed JWT for the client_credentials certificate flow.

    .DESCRIPTION
        The IntuneWin32App module does this internally when handed a certificate; with raw
        REST there is no module, so the assertion is built here. Entra ID validates:

          x5t   base64url of the certificate's SHA1 hash, which is how it picks the right
                public key among those registered on the app
          aud   the exact token endpoint being posted to
          iss   and sub, both the client ID
          jti   a unique identifier, to make replay detectable
          exp   short lived - ten minutes is ample for one token request

        RS256 with PKCS#1 padding is the only algorithm Entra ID accepts here.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate,
        [Parameter(Mandatory)][string]$ClientId,
        [Parameter(Mandatory)][string]$TokenUri
    )

    $privateKey = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($Certificate)
    if ($null -eq $privateKey) {
        throw 'The certificate has no usable RSA private key. ECDSA certificates are not supported by Entra ID for client assertions.'
    }

    $now = [System.DateTimeOffset]::UtcNow
    $header = [ordered]@{
        alg = 'RS256'
        typ = 'JWT'
        x5t = ConvertTo-Base64Url -Bytes $Certificate.GetCertHash()
    }
    $claims = [ordered]@{
        aud = $TokenUri
        iss = $ClientId
        sub = $ClientId
        jti = [guid]::NewGuid().ToString()
        # MSAL sets nbf = iat = now, verified against a live tenant from both a store
        # thumbprint and a PFX. The previous value (now - 5 min) was accepted too, so this
        # was not a fix - it narrows the assertion's validity window from 15 minutes to 10
        # and keeps the claim set identical to a reference client, rather than relying on
        # our own judgment about how much clock skew an STS will tolerate.
        nbf = $now.ToUnixTimeSeconds()
        iat = $now.ToUnixTimeSeconds()
        exp = $now.AddMinutes(10).ToUnixTimeSeconds()
    }

    $encodedHeader = ConvertTo-Base64Url -Bytes ([System.Text.Encoding]::UTF8.GetBytes(
        (ConvertTo-Json -InputObject $header -Compress)))
    $encodedClaims = ConvertTo-Base64Url -Bytes ([System.Text.Encoding]::UTF8.GetBytes(
        (ConvertTo-Json -InputObject $claims -Compress)))

    $signingInput = '{0}.{1}' -f $encodedHeader, $encodedClaims
    $signature = $privateKey.SignData(
        [System.Text.Encoding]::UTF8.GetBytes($signingInput),
        [System.Security.Cryptography.HashAlgorithmName]::SHA256,
        [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)

    return '{0}.{1}' -f $signingInput, (ConvertTo-Base64Url -Bytes $signature)
}

function Get-GraphAccessToken {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    # 5-minute safety margin so a long-running export never dies mid-page on an expired token.
    if ($null -ne $script:TokenCache -and $script:TokenCache.ExpiresOn -gt (Get-Date).AddMinutes(5)) {
        return $script:TokenCache.AccessToken
    }

    $tokenUri = 'https://login.microsoftonline.com/{0}/oauth2/v2.0/token' -f $script:AuthContext.TenantId

    $body = @{
        client_id  = $script:AuthContext.ClientId
        scope      = 'https://graph.microsoft.com/.default'
        grant_type = 'client_credentials'
    }

    # A certificate wins whenever one was resolved, so a stale secret left in the
    # environment cannot quietly shadow it.
    if ($null -ne $script:AuthContext.Certificate) {
        $body['client_assertion_type'] = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
        $body['client_assertion'] = New-ClientAssertion -Certificate $script:AuthContext.Certificate `
            -ClientId $script:AuthContext.ClientId -TokenUri $tokenUri
    }
    else {
        $body['client_secret'] = $script:AuthContext.ClientSecret
    }

    try {
        $response = Invoke-RestMethod -Method Post -Uri $tokenUri -Body $body `
            -ContentType 'application/x-www-form-urlencoded' -ErrorAction Stop
    }
    catch [System.Exception] {
        # The AADSTS code in this message is the fastest way to separate "app not registered
        # in this tenant" (AADSTS700016) from "wrong secret" (AADSTS7000215).
        # GraphAuthenticationException, not a plain exception: Invoke-GraphRequest retries
        # anything without a status code, and a rejected credential does not get better.
        throw [GraphAuthenticationException]::new(('Failed to acquire Graph token for tenant {0}: {1}' -f
            $script:AuthContext.TenantId, (Get-GraphErrorDetail -ErrorRecord $PSItem)))
    }

    $script:TokenCache = [pscustomobject]@{
        AccessToken = $response.access_token
        ExpiresOn   = (Get-Date).AddSeconds([int]$response.expires_in)
    }
    return $script:TokenCache.AccessToken
}

function Invoke-GraphRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Uri,
        # Additive: every existing call omits these and keeps GET with no body. Only the
        # reports endpoint (getAppsInstallSummaryReport) needs POST.
        [ValidateSet('Get', 'Post')][string]$Method = 'Get',
        [string]$Body,
        [ValidateRange(1, 10)][int]$MaxAttempt = 5
    )

    $attempt = 0
    $tokenRefreshed = $false

    while ($true) {
        $attempt++
        try {
            $token = Get-GraphAccessToken
            $requestArgs = @{
                Uri         = $Uri
                Method      = $Method
                ErrorAction = 'Stop'
                Headers     = @{ Authorization = "Bearer $token"; Accept = 'application/json' }
            }
            if ($Method -ne 'Get' -and -not [string]::IsNullOrEmpty($Body)) {
                $requestArgs['Body'] = $Body
                $requestArgs['ContentType'] = 'application/json'
            }
            return Invoke-RestMethod @requestArgs
        }
        catch [GraphAuthenticationException] {
            # From Get-GraphAccessToken: no response, no point in retrying.
            throw
        }
        catch [System.Exception] {
            $statusCode = 0
            $retryAfterSeconds = $null
            $detail = Get-GraphErrorDetail -ErrorRecord $PSItem

            $response = $PSItem.Exception.PSObject.Properties['Response']
            if ($null -ne $response -and $null -ne $response.Value) {
                $statusCode = [int]$response.Value.StatusCode
                $retryHeader = $response.Value.Headers.RetryAfter
                if ($null -ne $retryHeader) {
                    if ($null -ne $retryHeader.Delta) {
                        $retryAfterSeconds = [int]$retryHeader.Delta.TotalSeconds
                    }
                    elseif ($null -ne $retryHeader.Date) {
                        $retryAfterSeconds = [int]([datetimeoffset]$retryHeader.Date - [datetimeoffset]::UtcNow).TotalSeconds
                    }
                }
            }

            if ($statusCode -eq 401) {
                # One refresh covers a genuinely stale token. A second 401 is global - either the
                # token is rejected outright or the tenant has no active Intune licence.
                if (-not $tokenRefreshed) {
                    $tokenRefreshed = $true
                    $script:TokenCache = $null
                    continue
                }
                throw [GraphAuthenticationException]::new(
                    ('Graph rejected the token for {0}. {1}' -f $Uri, $detail))
            }

            if ($statusCode -eq 403) {
                # Scoped to this resource only - the caller skips the area and keeps going.
                throw [GraphAuthorizationException]::new(
                    ('Access denied for {0}. {1}' -f $Uri, $detail))
            }

            $isRetryable = ($statusCode -in @(429, 500, 502, 503, 504)) -or ($statusCode -eq 0)
            if (-not $isRetryable -or $attempt -ge $MaxAttempt) { throw }

            # Retry-After wins over backoff: Graph knows the actual throttle window, we don't.
            # Capped: a bogus header value must not freeze the run for an hour.
            $delay = ($null -ne $retryAfterSeconds) ? [math]::Min($retryAfterSeconds, 300) : [int][math]::Min([math]::Pow(2, $attempt), 60)
            Write-Warning ('Graph {0} on attempt {1}/{2}, waiting {3}s: {4}' -f $statusCode, $attempt, $MaxAttempt, $delay, $Uri)
            Start-Sleep -Seconds ([math]::Max($delay, 1))
        }
    }
}

function Get-GraphCollection {
    # Follows @odata.nextLink until exhausted; returns a flat list.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][string]$Uri)

    $results = [System.Collections.Generic.List[object]]::new()
    $nextLink = $Uri

    while (-not [string]::IsNullOrWhiteSpace($nextLink)) {
        $page = Invoke-GraphRequest -Uri $nextLink

        # Probe the property itself: an empty 'value' array is unrolled to $null by any
        # helper that returns it, which would make an empty collection look like a single
        # object and put the raw Graph envelope into the inventory as a phantom row.
        # The inner null check covers a literal "value": null, where @($null) would
        # otherwise add one null element and produce a row of empty fields.
        $valueProperty = $page.PSObject.Properties['value']
        if ($null -ne $valueProperty) {
            if ($null -ne $valueProperty.Value) { $results.AddRange(@($valueProperty.Value)) }
        }
        else { $results.Add($page) }

        $nextLink = Get-ObjectProperty -InputObject $page -Name '@odata.nextLink'
    }

    return , $results
}

function Get-AppInstallSummaryReport {
    <#
        deviceManagement/reports/getAppsInstallSummaryReport in one POST (plus pagination on
        skip). Replaces the per-app mobileApps/{id}/installSummary navigation, which Graph
        retired - it now answers 400 "Resource not found for the segment 'installSummary'".

        The response is column-oriented: Values is a list of arrays ordered by Schema. Reading
        a cell by name would break silently the day Microsoft adds a column, so every value is
        read through a name -> index map rebuilt from Schema once per response.

        Returns @{ Rows = @{ <applicationId lowercased> = [ordered]@{ <counter> = <int> } } }.
        The numbers are a cached aggregation, not a live per-app read - see the note by the
        response parse about why their age is not recoverable.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([int]$PageSize = 200, [int]$MaxPages = 20)

    $endpoint = 'https://graph.microsoft.com/beta/deviceManagement/reports/getAppsInstallSummaryReport'

    # Only the counters the CSV writes. Nothing platform-related: Platform_loc is localised and
    # would make the output non-deterministic, and FailedDevicePercentage is a SqlDecimal that
    # a Swedish locale renders with a comma - into a CSV whose delimiter can be a comma.
    $wantedColumns = @(
        'InstalledDeviceCount', 'FailedDeviceCount', 'NotInstalledDeviceCount',
        'PendingInstallDeviceCount', 'NotApplicableDeviceCount',
        'InstalledUserCount', 'FailedUserCount'
    )

    $rows = @{}
    $sessionId = $null
    $rowsRead = 0
    $totalRowCount = [int]::MaxValue
    $page = 0

    while ($rowsRead -lt $totalRowCount -and $page -lt $MaxPages) {
        $page++
        $bodyMap = [ordered]@{ skip = $rowsRead; top = $PageSize }
        if (-not [string]::IsNullOrWhiteSpace($sessionId)) { $bodyMap['sessionId'] = $sessionId }

        $response = Invoke-GraphRequest -Uri $endpoint -Method 'Post' `
            -Body (ConvertTo-Json -InputObject $bodyMap -Compress)

        if ([string]::IsNullOrWhiteSpace($sessionId)) {
            $sessionId = [string](Get-ObjectProperty -InputObject $response -Name 'SessionId')
        }

        # The reports envelope carries a LastUpdatedTime, but Graph returns it null for this
        # report - verified 2026-08-28 against a live tenant, with and without an Accept header.
        # There is therefore no way to tell how old the aggregation is; RunTimestamp on each row
        # is when we fetched it, not when Intune computed it.
        $reportedTotal = Get-ObjectProperty -InputObject $response -Name 'TotalRowCount'
        if ($null -ne $reportedTotal) { $totalRowCount = [int]$reportedTotal }

        # Column name -> position, rebuilt per response so a reordered page cannot misread.
        $columnIndex = @{}
        $schema = @(Get-ObjectProperty -InputObject $response -Name 'Schema' | Where-Object { $null -ne $PSItem })
        for ($i = 0; $i -lt $schema.Count; $i++) {
            $columnName = [string](Get-ObjectProperty -InputObject $schema[$i] -Name 'Column')
            if (-not [string]::IsNullOrWhiteSpace($columnName)) { $columnIndex[$columnName] = $i }
        }
        $appIdIndex = $columnIndex['ApplicationId']

        $values = @(Get-ObjectProperty -InputObject $response -Name 'Values' | Where-Object { $null -ne $PSItem })
        if ($values.Count -eq 0) { break }

        foreach ($valueRow in $values) {
            $cells = @($valueRow)
            $rowsRead++
            if ($null -eq $appIdIndex -or $appIdIndex -ge $cells.Count) { continue }

            $appId = [string]$cells[$appIdIndex]
            if ([string]::IsNullOrWhiteSpace($appId)) { continue }

            $counters = [ordered]@{}
            foreach ($column in $wantedColumns) {
                $idx = $columnIndex[$column]
                if ($null -ne $idx -and $idx -lt $cells.Count) {
                    $counters[$column] = ($cells[$idx] -as [int]) ?? 0
                }
                else {
                    $counters[$column] = 0
                }
            }
            $rows[$appId.ToLowerInvariant()] = $counters
        }
    }

    if ($rowsRead -lt $totalRowCount -and $totalRowCount -ne [int]::MaxValue) {
        Write-Warning ('App install summary report truncated at {0} page(s): {1} of {2} row(s) read.' -f
            $MaxPages, $rowsRead, $totalRowCount)
    }

    return @{ Rows = $rows }
}

function Get-DeviceInventory {
    <#
        One row per Intune-managed device, all platforms. $select keeps the request to the
        fields that are written - userPrincipalName, userDisplayName, emailAddress,
        serialNumber, imei, phoneNumber and the MAC addresses never leave Graph. The
        projection below is the actual guarantee: even if $select were ignored, only these
        columns reach disk. deviceName is kept on purpose - a non-compliant device has to be
        findable to be fixed.
        Returns a flat list, comma-guarded like Get-GraphCollection.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][string]$RunTimestamp)

    $select = 'id,deviceName,operatingSystem,osVersion,complianceState,lastSyncDateTime,managedDeviceOwnerType'
    $uri = 'https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?$select={0}' -f $select

    $rows = [System.Collections.Generic.List[pscustomobject]]::new()
    foreach ($device in (Get-GraphCollection -Uri $uri)) {
        $operatingSystem = [string](Get-ObjectProperty -InputObject $device -Name 'operatingSystem')
        $osVersion = [string](Get-ObjectProperty -InputObject $device -Name 'osVersion')
        $windows = Get-WindowsRelease -OperatingSystem $operatingSystem -OsVersion $osVersion

        $rows.Add([pscustomobject][ordered]@{
            RunTimestamp     = $RunTimestamp
            DeviceName       = [string](Get-ObjectProperty -InputObject $device -Name 'deviceName')
            Id               = [string](Get-ObjectProperty -InputObject $device -Name 'id')
            OperatingSystem  = $operatingSystem
            OsVersion        = $osVersion
            OsBuild          = $windows.Build
            OsRevision       = $windows.Revision
            WindowsRelease   = $windows.Release
            ComplianceState  = [string](Get-ObjectProperty -InputObject $device -Name 'complianceState')
            LastSyncDateTime = ConvertTo-StableDateString -Value (Get-ObjectProperty -InputObject $device -Name 'lastSyncDateTime')
            OwnerType        = [string](Get-ObjectProperty -InputObject $device -Name 'managedDeviceOwnerType')
        })
    }
    return , $rows
}

function Get-DeviceInventorySummary {
    # Ordinal key order (Windows sorts before iOS) so the manifest is byte-stable between
    # runs and machines with the same devices, whatever the host culture or ICU version.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)

    $countBy = {
        param($Items, $Property)
        $map = [ordered]@{}
        $groups = @($Items | Group-Object -Property $Property)
        foreach ($group in (Get-OrdinalSortedRow -Row $groups -Property Name)) {
            $map[([string]::IsNullOrEmpty($group.Name) ? '<empty>' : $group.Name)] = $group.Count
        }
        return $map
    }

    $windows = @($Row | Where-Object { $PSItem.OperatingSystem -eq 'Windows' })
    return [ordered]@{
        byOperatingSystem        = & $countBy $Row 'OperatingSystem'
        windowsByRelease         = & $countBy $windows 'WindowsRelease'
        windowsByComplianceState = & $countBy $windows 'ComplianceState'
    }
}

function Split-SettingDefinition {
    <#
        Walks a Settings Catalog settings tree, moves every $expand=settingDefinitions payload
        into $Catalog (keyed on definition id, projected to id/displayName/description and the
        options needed to translate a choice value), and removes the key from the node.

        Recursive on purpose. Settings Catalog nests settingInstance ->
        choiceSettingValue.children[] -> settingInstance arbitrarily deep, and Graph attaches
        the expanded definitions at more than the top level. A top-level-only strip leaves
        residue, which diverges the ConfigurationHash - the one thing this switch must not do.

        $Catalog is mutated in place; the return value is not used.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]$Node,
        [Parameter(Mandatory)][hashtable]$Catalog
    )

    if ($null -eq $Node) { return }

    if ($Node -isnot [string] -and $Node -is [System.Collections.IEnumerable]) {
        foreach ($element in $Node) { Split-SettingDefinition -Node $element -Catalog $Catalog }
        return
    }

    if ($Node -isnot [System.Management.Automation.PSCustomObject]) { return }

    # Snapshot the names: the loop removes properties from the live collection.
    foreach ($propertyName in @($Node.PSObject.Properties.Name)) {
        if ($propertyName -eq 'settingDefinitions' -or $propertyName -like 'settingDefinitions@*') {
            foreach ($definition in @($Node.PSObject.Properties[$propertyName].Value)) {
                if ($null -eq $definition) { continue }
                $definitionId = [string](Get-ObjectProperty -InputObject $definition -Name 'id')
                if ([string]::IsNullOrWhiteSpace($definitionId) -or $Catalog.ContainsKey($definitionId)) { continue }

                $options = [System.Collections.Generic.List[object]]::new()
                foreach ($option in @(Get-ObjectProperty -InputObject $definition -Name 'options')) {
                    if ($null -eq $option) { continue }
                    $options.Add([ordered]@{
                        itemId      = [string](Get-ObjectProperty -InputObject $option -Name 'itemId')
                        displayName = [string](Get-ObjectProperty -InputObject $option -Name 'displayName')
                    })
                }

                $Catalog[$definitionId] = [ordered]@{
                    id          = $definitionId
                    displayName = [string](Get-ObjectProperty -InputObject $definition -Name 'displayName')
                    description = [string](Get-ObjectProperty -InputObject $definition -Name 'description')
                    options     = @($options)
                }
            }
            $Node.PSObject.Properties.Remove($propertyName)
            continue
        }

        Split-SettingDefinition -Node $Node.PSObject.Properties[$propertyName].Value -Catalog $Catalog
    }
}

function Expand-ScriptContent {
    <#
        Remediation and platform-script bodies are absent from the list response: Graph
        returns detectionScriptContent / remediationScriptContent as "" and scriptContent as
        null, and fills them only on the entity GET. One extra GET per script object fetches
        them. The entity GET returns the exact same key set as the list - measured on eight
        objects - so nothing but the content fields can slip into the hash.

        The content is written in two places, for two reasons. Into the configuration (decoded)
        because the hash is taken over exactly the sidecar's bytes - without it a changed
        script body is invisible in the change set. And as a standalone .ps1/.sh next to the
        sidecar, because a script inside a JSON string cannot be read, run or diffed line by
        line.

        The text is NOT touched: no BOM stripped, no line endings normalised. BOM and CRLF/LF
        vary between individual scripts - in one measurement one body of a remediation object
        carried a BOM and the other did not - so it is a property of the file the admin
        uploaded, not drift on Intune's side. A BOM that disappears means someone re-uploaded
        the file, and that must show in the diff. The standalone file is written from the
        decoded bytes, not from the decoded text, so it is byte-exact against what Graph
        returned even for a script that is not valid UTF-8 (Windows-1252, UTF-16) and can be
        uploaded again as it is. The sidecar holds the UTF-8 decoding, which replaces invalid
        bytes with U+FFFD; the hash is taken over that.

        A failure on one object warns and moves on, like the relationships fetch. Microsoft's
        built-in remediations (isGlobalScript = true) do not always hand out their body; that
        must not fail the area.

        $Configuration is mutated in place; the return value is the number of script files
        written.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][System.Collections.Specialized.OrderedDictionary]$Configuration,
        [Parameter(Mandatory)][string]$EntityUri,
        [Parameter(Mandatory)][string[]]$PropertyNames,
        [Parameter(Mandatory)][string]$AreaFolderPath,
        [Parameter(Mandatory)][string]$FileBaseName,
        [Parameter(Mandatory)][string]$DefaultExtension
    )

    $entity = Invoke-GraphRequest -Uri $EntityUri
    $written = 0

    # Remediations are the only two-body area; the map covers it, the fallback is defensive.
    $suffixLabels = @{ detectionScriptContent = 'detect'; remediationScriptContent = 'remediate' }

    foreach ($propertyName in $PropertyNames) {
        $encoded = [string](Get-ObjectProperty -InputObject $entity -Name $propertyName)
        if ([string]::IsNullOrWhiteSpace($encoded)) { continue }

        $bytes = [System.Convert]::FromBase64String($encoded)
        $text = [System.Text.Encoding]::UTF8.GetString($bytes)

        $Configuration[$propertyName] = $text

        # Suffix only when the object carries more than one body, so the common case stays
        # <sidecar name>.ps1 and remediations become ..._detect.ps1 / ..._remediate.ps1.
        # Remediations expose no fileName to derive a name from - measured, absent on every one.
        $suffix = ''
        if ($PropertyNames.Count -gt 1) {
            $label = $suffixLabels.ContainsKey($propertyName) ? $suffixLabels[$propertyName] : ($propertyName -replace 'ScriptContent$', '').ToLowerInvariant()
            $suffix = '_' + $label
        }

        $scriptFileName = '{0}{1}{2}' -f $FileBaseName, $suffix, $DefaultExtension
        [System.IO.File]::WriteAllBytes((Join-Path -Path $AreaFolderPath -ChildPath $scriptFileName), $bytes)
        $written++
    }

    return $written
}

function Resolve-GroupDisplayName {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$GroupId)

    # Cached: the same handful of groups is referenced by dozens of policies. This is an
    # N+1 pattern; /directoryObjects/getByIds would collapse it to a single POST, which is
    # worth doing only once a tenant has enough distinct target groups to notice.
    if ($script:GroupNameCache.ContainsKey($GroupId)) { return $script:GroupNameCache[$GroupId] }

    # A 404 here is normal - assignments survive deletion of the target group.
    $displayName = "<deleted-or-unresolved:$GroupId>"
    try {
        $uri = 'https://graph.microsoft.com/v1.0/groups/{0}?$select=displayName' -f $GroupId
        $group = Invoke-GraphRequest -Uri $uri
        $name = Get-ObjectProperty -InputObject $group -Name 'displayName'
        if (-not [string]::IsNullOrWhiteSpace($name)) { $displayName = $name }
    }
    catch [System.Exception] {
        # 404 is the normal deleted-group case. Anything else (403 without Group.Read.All,
        # retries exhausted) leaves the same placeholder, so the record is marked degraded.
        $lookupResponse = $PSItem.Exception.PSObject.Properties['Response']
        if ($null -eq $lookupResponse -or $null -eq $lookupResponse.Value -or
            [int]$lookupResponse.Value.StatusCode -ne 404) {
            [void]$script:GroupLookupFailed.Add($GroupId)
        }
        Write-Verbose ('Could not resolve group {0}: {1}' -f $GroupId, $PSItem.Exception.Message)
    }

    $script:GroupNameCache[$GroupId] = $displayName
    return $displayName
}

function ConvertTo-AssignmentDetail {
    # Splits raw assignment objects into include/exclude/filter strings.
    [CmdletBinding()]
    param([AllowNull()]$Assignment)

    $included = [System.Collections.Generic.List[string]]::new()
    $excluded = [System.Collections.Generic.List[string]]::new()
    $filters = [System.Collections.Generic.List[string]]::new()
    $intents = [System.Collections.Generic.List[string]]::new()
    $count = 0
    $degraded = $false

    foreach ($item in @($Assignment)) {
        if ($null -eq $item) { continue }
        $count++

        # Only app assignments carry an intent (required/available/uninstall). For an app
        # this is half the meaning of the assignment, so it gets its own column rather than
        # being buried in the group string.
        $intent = [string](Get-ObjectProperty -InputObject $item -Name 'intent')
        if (-not [string]::IsNullOrWhiteSpace($intent)) { $intents.Add($intent) }

        $target = Get-ObjectProperty -InputObject $item -Name 'target'
        if ($null -eq $target) { continue }

        $targetType = [string](Get-ObjectProperty -InputObject $target -Name '@odata.type')
        $groupId = [string](Get-ObjectProperty -InputObject $target -Name 'groupId')

        switch ($targetType) {
            '#microsoft.graph.groupAssignmentTarget' { $included.Add((Resolve-GroupDisplayName -GroupId $groupId)) }
            '#microsoft.graph.exclusionGroupAssignmentTarget' { $excluded.Add((Resolve-GroupDisplayName -GroupId $groupId)) }
            '#microsoft.graph.allDevicesAssignmentTarget' { $included.Add('All devices') }
            '#microsoft.graph.allLicensedUsersAssignmentTarget' { $included.Add('All users') }
            '#microsoft.graph.configurationManagerCollectionAssignmentTarget' {
                $included.Add('ConfigMgr collection: ' + [string](Get-ObjectProperty -InputObject $target -Name 'collectionId'))
            }
            default { $included.Add(($targetType -replace '^#microsoft\.graph\.', '')) }
        }
        if (-not [string]::IsNullOrWhiteSpace($groupId) -and $script:GroupLookupFailed.Contains($groupId)) { $degraded = $true }

        $filterId = [string](Get-ObjectProperty -InputObject $target -Name 'deviceAndAppManagementAssignmentFilterId')
        if (-not [string]::IsNullOrWhiteSpace($filterId) -and $filterId -ne '00000000-0000-0000-0000-000000000000') {
            $filterType = [string](Get-ObjectProperty -InputObject $target -Name 'deviceAndAppManagementAssignmentFilterType')
            $filterName = $filterId
            if ($script:FilterNameCache.ContainsKey($filterId)) { $filterName = $script:FilterNameCache[$filterId] }
            elseif (-not $script:FilterAreaRead) { $degraded = $true }
            $filters.Add(('{0} ({1})' -f $filterName, $filterType))
        }
    }

    # Sorted so an unchanged assignment set always produces an identical string between runs.
    return [pscustomobject]@{
        Included = Join-OrdinalUnique -Value $included
        Excluded = Join-OrdinalUnique -Value $excluded
        Filters  = Join-OrdinalUnique -Value $filters
        Intents  = Join-OrdinalUnique -Value $intents
        Count    = $count
        Degraded = $degraded
    }
}

function ConvertTo-StableDateString {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()]$Value)

    if ($null -eq $Value) { return '' }
    if ($Value -is [datetime]) { return ([datetime]$Value).ToUniversalTime().ToString('o') }
    if ($Value -is [datetimeoffset]) { return ([datetimeoffset]$Value).ToUniversalTime().ToString('o') }
    return [string]$Value
}

function Get-StringHash {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)

    # Hashed over exactly the text written to the sidecar file, so the hash can be
    # re-verified against the file on disk with Get-FileHash.
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Value)
    return [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes))
}

function Write-Utf8File {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content
    )
    # No BOM: JSON consumers expect plain UTF-8, unlike the CSV where Excel needs the BOM.
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

function ConvertTo-StableJson {
    # ConvertTo-Json indents with Environment.NewLine: CRLF on Windows, LF on macOS/Linux.
    # ConfigurationHash is taken over these bytes, so the host OS would move every hash.
    # Literal line breaks only come from indentation - inside string values they are
    # escaped (\r\n) - so the replacement cannot touch data.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()]$InputObject, [Parameter(Mandatory)][int]$Depth)
    return (ConvertTo-Json -InputObject $InputObject -Depth $Depth) -replace "`r`n", "`n"
}

function Export-StableCsv {
    # Export-Csv ends every line with Environment.NewLine. Fixed LF, UTF-8 with BOM (Excel
    # needs it): byte-identical to Export-Csv -Encoding utf8BOM on macOS.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$InputObject,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Delimiter
    )
    # No -NoTypeInformation: it has no effect since PowerShell 7.0 (type information is
    # omitted by default) and 7.5+ warns that it is obsolete.
    $lines = $InputObject | ConvertTo-Csv -Delimiter $Delimiter
    [System.IO.File]::WriteAllText($Path, (($lines -join "`n") + "`n"), [System.Text.UTF8Encoding]::new($true))
}

function Get-PolicyVersion {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()]$Item)

    # Policies use 'version'. Win32 apps expose 'displayVersion', iOS/Android store apps
    # 'versionNumber' - without the fallback the column is empty for exactly the apps that
    # matter most when reviewing what is deployed.
    foreach ($property in @('version', 'displayVersion', 'versionNumber')) {
        $value = [string](Get-ObjectProperty -InputObject $Item -Name $property)
        if (-not [string]::IsNullOrWhiteSpace($value)) { return $value }
    }
    return ''
}

function Get-PolicyPlatform {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()]$Item)

    $platforms = Get-ObjectProperty -InputObject $Item -Name 'platforms'
    if ($null -ne $platforms) { return (@($platforms) -join ';') }

    $odataType = [string](Get-ObjectProperty -InputObject $Item -Name '@odata.type')
    switch -Regex ($odataType) {
        'macOS'   { return 'macOS' }
        'android' { return 'android' }
        'ios'     { return 'iOS' }
        'windows' { return 'windows' }
        default   { return '' }
    }
}

function Get-WindowsRelease {
    <#
        Splits a Windows osVersion ("10.0.26100.6584") into build and revision and names the
        release. Exact lookup, never a range: 26H1 (28000) is numerically above 26H2 (26300)
        but is a new-hardware-only branch, so "build >= x means release y or later" is wrong.
        An unknown build is reported as "unmapped build N" rather than guessed - extend the
        table by hand when Microsoft ships the next release.

        Source: learn.microsoft.com, Windows 11 release information, read 2026-10-21.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowEmptyString()][string]$OperatingSystem,
        [AllowEmptyString()][string]$OsVersion
    )

    $releaseByBuild = @{
        '19044' = 'Windows 10 21H2'
        '19045' = 'Windows 10 22H2'
        '22000' = 'Windows 11 21H2'
        '22621' = 'Windows 11 22H2'
        '22631' = 'Windows 11 23H2'
        '26100' = 'Windows 11 24H2'
        '26200' = 'Windows 11 25H2'
        '26300' = 'Windows 11 26H2'
        '28000' = 'Windows 11 26H1'
    }

    $result = [pscustomobject][ordered]@{ Build = ''; Revision = ''; Release = '' }
    if ($OperatingSystem -ne 'Windows') { return $result }
    if ($OsVersion -notmatch '^10\.0\.(\d+)\.(\d+)$') { return $result }

    $result.Build = $Matches[1]
    $result.Revision = $Matches[2]
    $result.Release = $releaseByBuild.ContainsKey($Matches[1]) ? $releaseByBuild[$Matches[1]] : ('unmapped build {0}' -f $Matches[1])
    return $result
}

function New-PolicyDefinition {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Area,
        [Parameter(Mandatory)][string]$Resource,
        [Parameter(Mandatory)][string]$RequiredRole,
        [string]$ApiVersion = 'beta',
        [string]$NameProperty = 'displayName',
        [bool]$ExpandAssignments = $true,
        [string]$ExtraQuery = '',
        [string]$DetailResourceFormat = '',
        [string]$DetailKey = '',
        # Script-body properties that only the entity GET returns, base64-encoded. Empty for
        # every area except the three script areas - see Expand-ScriptContent.
        [string[]]$ScriptContentProperties = @(),
        # OData $filter expressions, each read as one more list call and merged into the area by
        # id. For collections where Graph leaves objects out of the unfiltered list. Not
        # ExtraQuery: that one is appended inside $expand= and cannot carry a $filter.
        [string[]]$ExtraFilter = @()
    )
    return [pscustomobject]@{
        Area                    = $Area
        Resource                = $Resource
        RequiredRole            = $RequiredRole
        ApiVersion              = $ApiVersion
        NameProperty            = $NameProperty
        ExpandAssignments       = $ExpandAssignments
        ExtraQuery              = $ExtraQuery
        DetailResourceFormat    = $DetailResourceFormat
        DetailKey               = $DetailKey
        ScriptContentProperties = $ScriptContentProperties
        ExtraFilter             = $ExtraFilter
        FetchAssignmentsPerItem = $false
    }
}

function Get-AuditEventWindow {
    <#
        Intune audit events since $Since, projected down to (who, when, what, which resource)
        as each page is read. The raw events never leave this function - in particular
        actor.ipAddress, actor.userId, actor.userPermissions and resources[].modifiedProperties
        are dropped here and never reach disk. Only changes are kept: Get/Search are reads,
        and a write whose activityResult is a failure changed nothing. Every page is read;
        $MaxPages = 0 (the default) means no limit.
        A 403 (or any other failure) is treated like a skipped area: warn, return nothing,
        let the export finish. Returns a flat list, comma-guarded like Get-GraphCollection.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][datetime]$Since,
        [ValidateRange(0, [int]::MaxValue)]
        [int]$MaxPages = 0
    )

    $projected = [System.Collections.Generic.List[object]]::new()

    # activityOperationType values that represent a change. Get and Search are reads - Search
    # alone was 30 of 177 events in the 2026-08-27 measurement, all from a monitoring app.
    $writeOperations = @('Create', 'Patch', 'Delete', 'Action', 'SetReference', 'RemoveReference')

    $sinceIso = $Since.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss'Z'")
    $filter = [uri]::EscapeDataString(('activityDateTime gt {0}' -f $sinceIso))
    $orderBy = [uri]::EscapeDataString('activityDateTime desc')
    $uri = 'https://graph.microsoft.com/v1.0/deviceManagement/auditEvents?$filter={0}&$orderby={1}&$top=200' -f $filter, $orderBy

    $page = 0
    while (-not [string]::IsNullOrWhiteSpace($uri) -and ($MaxPages -eq 0 -or $page -lt $MaxPages)) {
        $page++
        try {
            $response = Invoke-GraphRequest -Uri $uri
        }
        catch [System.Exception] {
            # 403 = the app cannot read the audit log; anything else = a transient or bad
            # request already retried by Invoke-GraphRequest. Either way the export stands.
            Write-Warning ('Audit events skipped - {0}' -f $PSItem.Exception.Message)
            return , ([System.Collections.Generic.List[object]]::new())
        }

        foreach ($auditEvent in @(Get-ObjectProperty -InputObject $response -Name 'value')) {
            if ($null -eq $auditEvent) { continue }

            $operation = [string](Get-ObjectProperty -InputObject $auditEvent -Name 'activityOperationType')
            if ($operation -notin $writeOperations) { continue }

            # A failed attempt changed nothing. Intune writes 'Success' for a change that went
            # through; anything naming a failure is left out. An empty result is kept, since the
            # change cannot be ruled out.
            $result = [string](Get-ObjectProperty -InputObject $auditEvent -Name 'activityResult')
            if ($result -match 'fail|error|denied') { continue }

            $actor = Get-ObjectProperty -InputObject $auditEvent -Name 'actor'
            $upn = [string](Get-ObjectProperty -InputObject $actor -Name 'userPrincipalName')
            $appName = [string](Get-ObjectProperty -InputObject $actor -Name 'applicationDisplayName')
            if (-not [string]::IsNullOrWhiteSpace($upn)) { $actorMode = 'person' }
            elseif (-not [string]::IsNullOrWhiteSpace($appName)) { $actorMode = 'app' }
            else { $actorMode = 'unknown' }

            $resources = [System.Collections.Generic.List[object]]::new()
            foreach ($resource in @(Get-ObjectProperty -InputObject $auditEvent -Name 'resources')) {
                if ($null -eq $resource) { continue }

                # auditResourceType arrives bare (Win32LobApp) or fully qualified
                # (Microsoft.Management.Services.Api.DeviceManagementScript). Keep the last segment.
                $rawType = [string](Get-ObjectProperty -InputObject $resource -Name 'auditResourceType')
                $resourceType = [string]($rawType -split '\.')[-1]

                $resources.Add([ordered]@{
                    resourceId   = [string](Get-ObjectProperty -InputObject $resource -Name 'resourceId')
                    displayName  = [string](Get-ObjectProperty -InputObject $resource -Name 'displayName')
                    resourceType = $resourceType
                })
            }

            $projected.Add([ordered]@{
                # Not [string]: Invoke-RestMethod has already turned the value into a DateTime,
                # and a cast would write it as MM/dd/yyyy with no zone.
                activityDateTime      = ConvertTo-StableDateString -Value (Get-ObjectProperty -InputObject $auditEvent -Name 'activityDateTime')
                activityType          = [string](Get-ObjectProperty -InputObject $auditEvent -Name 'activityType')
                activityOperationType = $operation
                activityResult        = $result
                actor                 = [ordered]@{
                    mode                   = $actorMode
                    userPrincipalName      = $upn
                    applicationDisplayName = $appName
                }
                resources             = @($resources)
            })
        }

        $uri = [string](Get-ObjectProperty -InputObject $response -Name '@odata.nextLink')
    }

    if (-not [string]::IsNullOrWhiteSpace($uri)) {
        Write-Warning ('Audit events truncated at {0} page(s); older events in the window were not read.' -f $MaxPages)
    }

    return , $projected
}

# Opened <run>_sidecars.zip handles, keyed by run folder path. Populated lazily by
# Get-SidecarContent and disposed by the -CompareWithPrevious caller once the comparison
# returns - at most two are ever live at once, the baseline run and the current one.
$script:sidecarArchiveCache = @{}

function Get-SidecarContent {
    <#
        Returns a sidecar's raw JSON text, or '' when it cannot be found.

        Loose file first, the run's _sidecars.zip second. A run that has just finished still
        has its area folders on disk - the archive is written last, after the comparison - so
        the current run is always read loose, while any earlier run has only the archive.
        Routing both comparison readers (the platform peek and the field-level diff) through
        here makes a fresh run and an already-archived one behave identically.

        Archive entry names are written with '/' on every platform, the same convention
        ConfigurationFile uses (see the note at $relativeConfigPath), so $RelativeFile matches
        an entry verbatim - no separator conversion. The archive is opened once per run path,
        not once per lookup: the field diff calls this once per changed policy and the
        platform peek once per row in three areas.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$RunPath,
        [Parameter(Mandatory)][AllowEmptyString()][string]$RelativeFile
    )

    if ([string]::IsNullOrWhiteSpace($RelativeFile)) { return '' }

    $loosePath = Join-Path -Path $RunPath -ChildPath $RelativeFile
    if (Test-Path -LiteralPath $loosePath -PathType Leaf) {
        return [string](Get-Content -LiteralPath $loosePath -Raw -Encoding utf8)
    }

    if (-not $script:sidecarArchiveCache.ContainsKey($RunPath)) {
        $archiveFile = @(Get-ChildItem -LiteralPath $RunPath -Filter '*_sidecars.zip' -File) | Select-Object -First 1
        if ($null -eq $archiveFile) {
            $script:sidecarArchiveCache[$RunPath] = $null
        }
        else {
            $script:sidecarArchiveCache[$RunPath] = [System.IO.Compression.ZipFile]::OpenRead($archiveFile.FullName)
        }
    }

    $archive = $script:sidecarArchiveCache[$RunPath]
    if ($null -eq $archive) { return '' }

    $entry = $archive.GetEntry($RelativeFile)
    if ($null -eq $entry) { return '' }

    # Write-Utf8File writes without a BOM, so read the entry the same way.
    $reader = [System.IO.StreamReader]::new($entry.Open(), [System.Text.UTF8Encoding]::new($false))
    try { return $reader.ReadToEnd() }
    finally { $reader.Dispose() }
}

#endregion Helpers

#region Comparison

# The change-set engine, a separate script until 1.9.0 (see the 1.9.0 changelog for why it
# was folded in). Nothing invoked it standalone - the documentation agent reads the
# change-set JSON, not the script - so -CompareWithPrevious was its only caller. Moved
# verbatim: the taxonomy (now $script:-scoped, alongside $policyDefinitions - static config
# that would bury the logic if it sat inside the function), the nine helpers, and Main as
# Invoke-InventoryComparison.

# Category grouping. Order controls page order in the change set.
$script:categoryDefinitions = @(
    [pscustomobject]@{ Order = 1; Key = 'compliance'; Title = 'Compliance Policies'
        Areas = @('Compliance Policy') }

    [pscustomobject]@{ Order = 2; Key = 'configuration'; Title = 'Configuration Profiles & Endpoint Security'
        Areas = @('Settings Catalog', 'Device Configuration (Templates)',
                  'Group Policy Configuration (ADMX)', 'Endpoint Security (Intent)') }

    [pscustomobject]@{ Order = 3; Key = 'remediations'; Title = 'Remediation Scripts'
        Areas = @('Remediation Script') }

    [pscustomobject]@{ Order = 4; Key = 'scripts'; Title = 'Platform & Shell Scripts'
        Areas = @('Platform Script (Windows)', 'Shell Script (macOS)') }

    [pscustomobject]@{ Order = 5; Key = 'apps'; Title = 'App Protection & App Configuration'
        Areas = @('App Protection Policy (iOS)', 'App Protection Policy (Android)',
                  'App Configuration (Managed Apps)', 'App Configuration (Managed Devices)') }

    [pscustomobject]@{ Order = 6; Key = 'applications'; Title = 'Applications'
        Areas = @('Application') }

    [pscustomobject]@{ Order = 7; Key = 'enrollment'; Title = 'Enrollment & Autopilot'
        Areas = @('Autopilot Deployment Profile', 'Enrollment Configuration') }

    # Not "Update Rings": rings are deviceConfigurations and land on the configuration page.
    # This page holds the feature, quality and driver update policies.
    [pscustomobject]@{ Order = 8; Key = 'updates'; Title = 'Windows Updates'
        Areas = @('Windows Feature Update Profile', 'Windows Quality Update Profile',
                  'Windows Quality Update Policy', 'Windows Driver Update Profile') }

    [pscustomobject]@{ Order = 9; Key = 'filters'; Title = 'Assignment Filters'
        Areas = @('Assignment Filter') }

    [pscustomobject]@{ Order = 10; Key = 'conditionalaccess'; Title = 'Conditional Access'
        Areas = @('Conditional Access Policy') }
)

# Canonical platforms. Order controls page order within a category.
$script:platformDefinitions = @(
    [pscustomobject]@{ Order = 1; Name = 'Windows'; Slug = 'windows' }
    [pscustomobject]@{ Order = 2; Name = 'macOS'; Slug = 'macos' }
    [pscustomobject]@{ Order = 3; Name = 'iOS/iPadOS'; Slug = 'ios' }
    [pscustomobject]@{ Order = 4; Name = 'Android'; Slug = 'android' }
    [pscustomobject]@{ Order = 5; Name = 'Linux'; Slug = 'linux' }
    [pscustomobject]@{ Order = 6; Name = 'Cross-platform'; Slug = 'cross-platform' }
)

# Lowercase lookup for whatever Graph put in the Platform column.
$script:platformAliases = @{
    'windows'                  = 'Windows'
    'windows10'                = 'Windows'
    'windows10andlater'        = 'Windows'
    'windows10xprofile'        = 'Windows'
    'windows11'                = 'Windows'
    'windows81andlater'        = 'Windows'
    'windowsphone81'           = 'Windows'
    'macos'                    = 'macOS'
    'macosandlater'            = 'macOS'
    'ios'                      = 'iOS/iPadOS'
    'iosandipados'             = 'iOS/iPadOS'
    'ipados'                   = 'iOS/iPadOS'
    'android'                  = 'Android'
    'androidaosp'              = 'Android'
    'androiddeviceowner'       = 'Android'
    'androidenterprise'        = 'Android'
    'androidforwork'           = 'Android'
    'androidmobileapplicationmanagement' = 'Android'
    'androidworkprofile'       = 'Android'
    'aosp'                     = 'Android'
    'iosmobileapplicationmanagement'     = 'iOS/iPadOS'
    'windowsmobileapplicationmanagement' = 'Windows'
    'linux'                    = 'Linux'
    'all'                      = 'Cross-platform'
    'allplatforms'             = 'Cross-platform'
}

# PolicyType carries the Graph odata type for most areas. Anchored patterns first so
# "macOSGeneralDeviceConfiguration" cannot be caught by a loose windows/ios pattern.
#
# App odata types need explicit entries: winGetApp, officeSuiteApp and
# microsoftStoreForBusinessApp match none of the platform-prefixed patterns, and
# managedIOSStoreApp does not start with "ios". A loose 'ios' pattern is deliberately NOT
# added - "kiosk" contains the letters i-o-s, so windows10KioskConfiguration would be
# misfiled as iOS the moment the ordering changed.
$script:typePatterns = @(
    [pscustomobject]@{ Pattern = '^macos'; Platform = 'macOS' }
    [pscustomobject]@{ Pattern = '^(ios|ipad)'; Platform = 'iOS/iPadOS' }
    [pscustomobject]@{ Pattern = '^managedios'; Platform = 'iOS/iPadOS' }
    [pscustomobject]@{ Pattern = '^(android|aosp)'; Platform = 'Android' }
    [pscustomobject]@{ Pattern = '^managedandroid'; Platform = 'Android' }
    [pscustomobject]@{ Pattern = '^(windows|win32|defender|sharedpc|editionupgrade)'; Platform = 'Windows' }
    [pscustomobject]@{ Pattern = '^(winget|officesuite|microsoftstore)'; Platform = 'Windows' }
    [pscustomobject]@{ Pattern = 'macos'; Platform = 'macOS' }
    [pscustomobject]@{ Pattern = 'windows'; Platform = 'Windows' }
    [pscustomobject]@{ Pattern = 'android'; Platform = 'Android' }
)

# The platform an area implies when Graph exposes none.
$script:areaPlatformDefaults = @{
    'Remediation Script'                = 'Windows'
    'Platform Script (Windows)'         = 'Windows'
    'Shell Script (macOS)'              = 'macOS'
    'Autopilot Deployment Profile'      = 'Windows'
    'Windows Feature Update Profile'    = 'Windows'
    'Windows Quality Update Profile'    = 'Windows'
    'Windows Quality Update Policy'     = 'Windows'
    'Windows Driver Update Profile'     = 'Windows'
    'Group Policy Configuration (ADMX)' = 'Windows'
    'App Protection Policy (iOS)'       = 'iOS/iPadOS'
    'App Protection Policy (Android)'   = 'Android'
}

# Areas whose sidecar files are worth opening purely to read a platform hint. Intents are
# included despite carrying their settings inline: there are normally few of them, and it
# is the only way to tell a Windows baseline from a macOS Defender one.
$script:sidecarPeekAreas = @('Assignment Filter', 'Enrollment Configuration', 'Endpoint Security (Intent)')

function Get-RunManifest {
    # Just the manifest of one run folder, without reading its CSV.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $manifestFile = Get-ChildItem -LiteralPath $Path -Filter '_manifest_*.json' -File |
        Sort-Object Name | Select-Object -Last 1
    if ($null -eq $manifestFile) {
        throw ('No _manifest_*.json found in "{0}". Is this an export run folder?' -f $Path)
    }
    return (Get-Content -LiteralPath $manifestFile.FullName -Raw -Encoding utf8 | ConvertFrom-Json)
}

function Get-RunContext {
    <#
        Loads one run folder: its manifest, its CSV rows indexed by RecordKey, and the set
        of areas that cannot support deletion claims.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $manifest = Get-RunManifest -Path $Path

    $schema = [int](Get-ObjectProperty -InputObject $manifest -Name 'schemaVersion')
    if ($schema -ne 2) {
        Write-Warning ('Manifest in "{0}" is schemaVersion {1}; this script targets 2. Field names may differ.' -f $Path, $schema)
    }

    $csvName = [string](Get-ObjectProperty -InputObject $manifest -Name 'csvFile')
    $csvPath = Join-Path -Path $Path -ChildPath $csvName
    if (-not (Test-Path -LiteralPath $csvPath)) {
        throw ('CSV "{0}" named by the manifest is missing from "{1}".' -f $csvName, $Path)
    }

    # The CSV is read with the delimiter it was written with. A manifest from before 1.15.0
    # has no csvDelimiter, and those runs were always written with a comma.
    $csvDelimiter = [string](Get-ObjectProperty -InputObject $manifest -Name 'csvDelimiter')
    if ([string]::IsNullOrEmpty($csvDelimiter)) { $csvDelimiter = ',' }

    $index = @{}
    foreach ($row in (Import-Csv -LiteralPath $csvPath -Delimiter $csvDelimiter)) {
        $index[$row.RecordKey] = $row
    }
    Write-Verbose ('Loaded {0} record(s) from {1}' -f $index.Count, $csvName)

    # Skipped areas are the ones where "missing" and "unreadable" are indistinguishable.
    $unreliable = @(
        @(Get-ObjectProperty -InputObject $manifest -Name 'areas') |
            Where-Object { $PSItem.status -ne 'exported' } |
            ForEach-Object { [string]$PSItem.area }
    )

    return [pscustomobject]@{
        Path       = $Path
        FolderName = Split-Path -Path $Path -Leaf
        Manifest   = $manifest
        Records    = $index
        Unreliable = $unreliable
        Degraded   = @(Get-ObjectProperty -InputObject $manifest -Name 'degradedRecords')
    }
}

function Get-LatestRunFolder {
    # The newest run folder that holds a manifest, ordered by the manifest's own
    # runTimestampUtc. Folder names are local time, so at the end of daylight saving (02:00-03:00
    # twice) or with hosts in different time zones the last name is not always the last run,
    # and a run that died before writing its manifest is not a baseline at all.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$TenantDirectory,
        [string]$ExcludeName
    )

    if (-not (Test-Path -LiteralPath $TenantDirectory -PathType Container)) { return $null }

    $candidates = foreach ($folder in @(Get-ChildItem -LiteralPath $TenantDirectory -Directory)) {
        if ($folder.Name -ceq $ExcludeName) { continue }
        $manifestFile = @(Get-ChildItem -LiteralPath $folder.FullName -Filter '_manifest_*.json' -File |
            Sort-Object Name) | Select-Object -Last 1
        if ($null -eq $manifestFile) { continue }
        try {
            $manifest = Get-Content -LiteralPath $manifestFile.FullName -Raw -Encoding utf8 | ConvertFrom-Json
            $parsed = [datetimeoffset]::MinValue
            $stamp = ConvertTo-StableDateString -Value (Get-ObjectProperty -InputObject $manifest -Name 'runTimestampUtc')
            if (-not [datetimeoffset]::TryParse($stamp, [cultureinfo]::InvariantCulture,
                    [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) { continue }
            [pscustomobject]@{ Folder = $folder; RunUtc = $parsed.UtcDateTime }
        }
        catch [System.Exception] {
            Write-Verbose ('Run folder "{0}" skipped as baseline: {1}' -f $folder.Name, $PSItem.Exception.Message)
        }
    }

    $latest = @($candidates | Sort-Object -Property RunUtc, @{ Expression = { $PSItem.Folder.Name } }) |
        Select-Object -Last 1
    return ($null -eq $latest) ? $null : $latest.Folder
}

function Get-SidecarPlatform {
    # Some areas carry a singular 'platform' or 'platformType' that the exporter's
    # Get-PolicyPlatform (which looks for 'platforms') never sees.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$RunPath,
        [Parameter(Mandatory)][AllowEmptyString()][string]$RelativeFile
    )

    # Comma operator on every return: PowerShell unrolls a returned array, so an empty
    # result arrives as $null and a single value as a bare string - and .Count on either
    # throws under StrictMode.
    if ([string]::IsNullOrWhiteSpace($RelativeFile)) { return , [string[]]@() }

    # Loose file first, then the run's _sidecars.zip - see Get-SidecarContent. An earlier run
    # has only the archive, so a bare Test-Path here would lose the peek after archiving.
    $raw = Get-SidecarContent -RunPath $RunPath -RelativeFile $RelativeFile
    if ([string]::IsNullOrWhiteSpace($raw)) { return , [string[]]@() }

    try {
        $json = $raw | ConvertFrom-Json
    }
    catch [System.Exception] {
        Write-Verbose ('Could not read {0} for platform detection: {1}' -f $RelativeFile, $PSItem.Exception.Message)
        return , [string[]]@()
    }

    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($property in @('platform', 'platformType', 'platforms')) {
        $value = Get-ObjectProperty -InputObject $json -Name $property
        foreach ($token in @($value)) {
            $key = ([string]$token).Trim().ToLowerInvariant()
            if ($script:platformAliases.ContainsKey($key)) { $found.Add($script:platformAliases[$key]) }
        }
    }

    # Endpoint Security intents expose no platform property at all, but their settings
    # encode it in the definitionId prefix, e.g.
    # deviceConfiguration--windows10EndpointProtectionConfiguration_defenderSecurityCentre...
    if ($found.Count -eq 0) {
        foreach ($setting in @(Get-ObjectProperty -InputObject $json -Name 'settings')) {
            $definitionId = [string](Get-ObjectProperty -InputObject $setting -Name 'definitionId')
            if ([string]::IsNullOrWhiteSpace($definitionId)) { continue }

            # macOS first: a macOS definitionId never contains "windows", but checking the
            # other way round would let a broad windows match win on some identifiers.
            if ($definitionId -match 'macos') { $found.Add('macOS'); break }
            if ($definitionId -match 'windows') { $found.Add('Windows'); break }
            if ($definitionId -match 'android') { $found.Add('Android'); break }
            if ($definitionId -match '(^|-)ios') { $found.Add('iOS/iPadOS'); break }
        }
    }

    return , [string[]]@($found | Sort-Object -Unique)
}

function Resolve-RowPlatform {
    <#
        Four-step resolution described in .DESCRIPTION. Returns one or more canonical
        platform names; never returns an empty set. The taxonomy is read from the $script:
        platformAliases / typePatterns / areaPlatformDefaults / sidecarPeekAreas tables.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]$Row,
        [Parameter(Mandatory)][string]$RunPath
    )

    # 1 - the Platform column, which the exporter joins with ';' for multi-platform policies.
    $resolved = [System.Collections.Generic.List[string]]::new()
    foreach ($token in ([string]$Row.Platform -split ';')) {
        $key = $token.Trim().ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($key)) { continue }
        if ($script:platformAliases.ContainsKey($key)) { $resolved.Add($script:platformAliases[$key]) }
    }
    if ($resolved.Count -gt 0) { return , [string[]]@($resolved | Sort-Object -Unique) }

    # 2 - PolicyType, which holds the Graph odata type for most areas.
    $policyType = [string]$Row.PolicyType
    if (-not [string]::IsNullOrWhiteSpace($policyType)) {
        foreach ($pattern in $script:typePatterns) {
            if ($policyType -match $pattern.Pattern) { return , [string[]]@($pattern.Platform) }
        }
    }

    # 3 - the area's implicit platform.
    $area = [string]$Row.PolicyArea
    if ($script:areaPlatformDefaults.ContainsKey($area)) { return , [string[]]@($script:areaPlatformDefaults[$area]) }

    # 4 - a look inside the sidecar file, for the few areas where that is cheap.
    if ($area -in $script:sidecarPeekAreas) {
        # No @() here: Get-SidecarPlatform already protects its return with the comma
        # operator. Wrapping it again nests the array inside a second one-element array,
        # which makes every later -in comparison fail silently.
        $peeked = Get-SidecarPlatform -RunPath $RunPath -RelativeFile ([string]$Row.ConfigurationFile)
        if ($peeked.Count -gt 0) { return , [string[]]$peeked }
    }

    return , [string[]]@('Cross-platform')
}

function Format-DiffValue {
    # Long values (script bodies, base64 icons) would swamp the change set. The agent is
    # told the field changed and can open the JSON file when the detail matters.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()]$Value, [Parameter(Mandatory)][int]$MaxLength)

    if ($null -eq $Value) { return '<null>' }

    $text = ($Value -is [string]) ? $Value : (ConvertTo-Json -InputObject $Value -Compress -Depth 6)
    if ($text.Length -le $MaxLength) { return $text }
    return ('{0}... [{1} characters total, truncated]' -f $text.Substring(0, $MaxLength), $text.Length)
}

function Test-IsMap {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()]$Value)
    return ($Value -is [System.Management.Automation.PSCustomObject])
}

function Test-IsList {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()]$Value)
    # Strings are IEnumerable but not IList, so this is safe for them.
    return ($Value -is [System.Collections.IList])
}

function Get-ListMatchKey {
    <#
        Returns the property name to match array elements on when every element of both
        lists carries it uniquely, otherwise $null. Matching by identity rather than
        position keeps a reordered array from reading as "everything changed".
    #>
    [CmdletBinding()]
    param([AllowNull()]$Reference, [AllowNull()]$Difference)

    foreach ($candidate in @('id', 'settingDefinitionId', 'displayName')) {
        $ok = $true
        foreach ($list in @($Reference, $Difference)) {
            $values = [System.Collections.Generic.List[string]]::new()
            foreach ($element in @($list)) {
                if (-not (Test-IsMap $element)) { $ok = $false; break }
                $value = Get-ObjectProperty -InputObject $element -Name $candidate
                if ([string]::IsNullOrWhiteSpace([string]$value)) { $ok = $false; break }
                $values.Add([string]$value)
            }
            if (-not $ok) { break }
            if (($values | Sort-Object -Unique).Count -ne $values.Count) { $ok = $false; break }
        }
        if ($ok) { return $candidate }
    }
    return $null
}

function Compare-JsonNode {
    <#
        Recursive field-level diff. Appends flat records so the agent can read a change as
        one line rather than reconstructing it from two documents.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]$Reference,
        [AllowNull()]$Difference,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Path,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Changes,
        [Parameter(Mandatory)][int]$MaxValueLength,
        [int]$Depth = 0
    )

    if ($Depth -gt 25) { return }

    $refNull = $null -eq $Reference
    $diffNull = $null -eq $Difference
    if ($refNull -and $diffNull) { return }

    if ($refNull -or $diffNull) {
        $Changes.Add([pscustomobject][ordered]@{
            path       = $Path
            changeType = $refNull ? 'added' : 'removed'
            oldValue   = Format-DiffValue -Value $Reference -MaxLength $MaxValueLength
            newValue   = Format-DiffValue -Value $Difference -MaxLength $MaxValueLength
        })
        return
    }

    if ((Test-IsMap $Reference) -and (Test-IsMap $Difference)) {
        # Ordinal and case-sensitive, so the order of fieldChanges does not depend on the host.
        $names = [System.Collections.Generic.SortedSet[string]]::new(
            [string[]]@(@($Reference.PSObject.Properties.Name) + @($Difference.PSObject.Properties.Name)), [System.StringComparer]::Ordinal)
        foreach ($name in $names) {
            Compare-JsonNode -Reference (Get-ObjectProperty -InputObject $Reference -Name $name) `
                -Difference (Get-ObjectProperty -InputObject $Difference -Name $name) `
                -Path (([string]::IsNullOrEmpty($Path)) ? $name : ('{0}.{1}' -f $Path, $name)) `
                -Changes $Changes -MaxValueLength $MaxValueLength -Depth ($Depth + 1)
        }
        return
    }

    if ((Test-IsList $Reference) -and (Test-IsList $Difference)) {
        $refItems = @($Reference)
        $diffItems = @($Difference)
        $matchKey = Get-ListMatchKey -Reference $refItems -Difference $diffItems

        if ($null -ne $matchKey) {
            $refMap = @{}
            foreach ($element in $refItems) { $refMap[[string](Get-ObjectProperty -InputObject $element -Name $matchKey)] = $element }
            $diffMap = @{}
            foreach ($element in $diffItems) { $diffMap[[string](Get-ObjectProperty -InputObject $element -Name $matchKey)] = $element }

            $matchKeys = [System.Collections.Generic.SortedSet[string]]::new(
                [string[]]@(@($refMap.Keys) + @($diffMap.Keys)), [System.StringComparer]::Ordinal)
            foreach ($key in $matchKeys) {
                Compare-JsonNode -Reference ($refMap.ContainsKey($key) ? $refMap[$key] : $null) `
                    -Difference ($diffMap.ContainsKey($key) ? $diffMap[$key] : $null) `
                    -Path ('{0}[{1}={2}]' -f $Path, $matchKey, $key) `
                    -Changes $Changes -MaxValueLength $MaxValueLength -Depth ($Depth + 1)
            }
            return
        }

        # No stable identity - fall back to positional comparison.
        $maxCount = [math]::Max($refItems.Count, $diffItems.Count)
        for ($i = 0; $i -lt $maxCount; $i++) {
            Compare-JsonNode -Reference (($i -lt $refItems.Count) ? $refItems[$i] : $null) `
                -Difference (($i -lt $diffItems.Count) ? $diffItems[$i] : $null) `
                -Path ('{0}[{1}]' -f $Path, $i) `
                -Changes $Changes -MaxValueLength $MaxValueLength -Depth ($Depth + 1)
        }
        return
    }

    # Scalars, or a type change between runs.
    # -cne: a change that only differs in case (true/True, a renamed script) is a change.
    if ([string]$Reference -cne [string]$Difference) {
        $Changes.Add([pscustomobject][ordered]@{
            path       = $Path
            changeType = 'modified'
            oldValue   = Format-DiffValue -Value $Reference -MaxLength $MaxValueLength
            newValue   = Format-DiffValue -Value $Difference -MaxLength $MaxValueLength
        })
    }
}

function New-RecordSummary {
    # Compact shape shared by baseline/added/removed/modified entries, so the agent gets
    # the same fields regardless of change type.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Row,
        [Parameter(Mandatory)][string]$RunFolder,
        [Parameter(Mandatory)][string[]]$Platforms
    )
    return [ordered]@{
        recordKey             = [string]$Row.RecordKey
        policyArea            = [string]$Row.PolicyArea
        policyType            = [string]$Row.PolicyType
        displayName           = [string]$Row.DisplayName
        id                    = [string]$Row.Id
        description           = [string]$Row.Description
        platforms             = @($Platforms)
        sharedAcrossPlatforms = ($Platforms.Count -gt 1)
        assignedGroups        = [string]$Row.AssignedGroups
        excludedGroups        = [string]$Row.ExcludedGroups
        assignmentFilters     = [string]$Row.AssignmentFilters
        # Absent from baselines produced before the Application area existed.
        assignmentIntent      = [string](Get-ObjectProperty -InputObject $Row -Name 'AssignmentIntent')
        lastModifiedDateTime  = [string]$Row.LastModifiedDateTime
        configurationFile     = ('{0}/{1}' -f $RunFolder, ([string]$Row.ConfigurationFile))
    }
}

function Get-PolicyAuditActor {
    <#
        The audit events from the run's _auditevents_ sidecar whose resources include this
        policy's id, newest first. $Index is $null when the export did not fetch audit events
        (no -IncludeAuditActor); the caller then omits the field entirely rather than
        emitting an empty list, so "no field" and "field is []" stay distinguishable.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [AllowNull()]$Index,
        [Parameter(Mandatory)][AllowEmptyString()][string]$PolicyId
    )

    if ($null -eq $Index) { return , @() }
    $key = $PolicyId.ToLowerInvariant()
    if (-not $Index.ContainsKey($key)) { return , @() }

    # Newest first. Two events can share a timestamp, and the index holds them in the order
    # the audit pages happened to arrive, so activityType and the first resource id break the
    # tie. Ordinal throughout, like every other sort that reaches disk.
    # ISO 8601 in UTC sorts chronologically as text; a DateTime cast to string does not.
    $byTime = [System.Func[object, string]] { param($e) ConvertTo-StableDateString -Value $e.activityDateTime }
    $byType = [System.Func[object, string]] { param($e) [string]$e.activityType }
    $byResource = [System.Func[object, string]] {
        param($e)
        $first = @(Get-ObjectProperty -InputObject $e -Name 'resources') | Select-Object -First 1
        [string](Get-ObjectProperty -InputObject $first -Name 'resourceId')
    }
    $ordered = [System.Linq.Enumerable]::OrderByDescending([object[]]@($Index[$key]), $byTime, [System.StringComparer]::Ordinal)
    $ordered = [System.Linq.Enumerable]::ThenBy($ordered, $byType, [System.StringComparer]::Ordinal)
    $ordered = [System.Linq.Enumerable]::ThenBy($ordered, $byResource, [System.StringComparer]::Ordinal)
    return , [object[]][System.Linq.Enumerable]::ToArray($ordered)
}

function Invoke-InventoryComparison {
    # The old comparison script's Main, verbatim bar three points: -CurrentRun is dropped
    # (the current run is always the one just produced), the taxonomy reads are
    # $script:-qualified, and the trailing Write-Output stays as the return path.
    #
    # Only -TenantDirectory, -CurrentRunPath and -SidecarArchiveName are ever set by the
    # in-script caller; the other three are not dead. -BaselineRun and -OutputPath are the seam that let the 1.9.0
    # merge be proven byte-identical against the old standalone script - run the comparison
    # over a chosen pair of runs and write the change set outside the run folder, the only way
    # to verify a change to this function without writing into a customer's data.
    # -MaxValueLength keeps parity with the standalone parameter set and is the knob the open
    # Format-DiffValue depth question will need.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$TenantDirectory,
        [string]$BaselineRun,
        # The run just produced. Without it the last folder by name is taken as current.
        [string]$CurrentRunPath,
        [string]$OutputPath,
        # Filename of the current run's sidecar archive, echoed into the change set so a
        # consumer knows configurationFile now points inside a zip. Discovered from the
        # current run folder when not supplied.
        [string]$SidecarArchiveName,
        [ValidateRange(50, 10000)][int]$MaxValueLength = 300
    )

    # Run folders are named yyyy-MM-dd HH-mm, so lexical order is chronological.
    $runFolders = @(Get-ChildItem -LiteralPath $TenantDirectory -Directory | Sort-Object -Property Name)
    if ($runFolders.Count -eq 0) {
        throw ('No run folders found under "{0}".' -f $TenantDirectory)
    }

    $currentFolder = [string]::IsNullOrWhiteSpace($CurrentRunPath) ? $runFolders[-1].Name : (Split-Path -Path $CurrentRunPath -Leaf)
    $current = Get-RunContext -Path (Join-Path -Path $TenantDirectory -ChildPath $currentFolder)

    $baselineFolder = $null
    if (-not [string]::IsNullOrWhiteSpace($BaselineRun)) {
        $baselineFolder = $BaselineRun
    }
    elseif ($runFolders.Count -ge 2) {
        $latestOther = Get-LatestRunFolder -TenantDirectory $TenantDirectory -ExcludeName $currentFolder
        if ($null -ne $latestOther) { $baselineFolder = $latestOther.Name }
    }

    $isBaselineMode = [string]::IsNullOrWhiteSpace($baselineFolder)
    $baseline = $isBaselineMode ? $null : (Get-RunContext -Path (Join-Path -Path $TenantDirectory -ChildPath $baselineFolder))

    # Two runs of different tenants must never be diffed against each other.
    if (-not $isBaselineMode) {
        $baselineTenantId = [string](Get-ObjectProperty -InputObject $baseline.Manifest -Name 'tenantId')
        $currentTenantId = [string](Get-ObjectProperty -InputObject $current.Manifest -Name 'tenantId')
        if ($baselineTenantId -ne $currentTenantId) {
            throw ('Baseline "{0}" is for tenant {1} and the current run for tenant {2}; they cannot be compared.' -f
                $baselineFolder, $baselineTenantId, $currentTenantId)
        }
    }

    if ($isBaselineMode) {
        Write-Verbose 'Only one run folder present - emitting a baseline change set (every policy listed as baseline).'
    }
    else {
        Write-Verbose ('Comparing "{0}" -> "{1}"' -f $baselineFolder, $currentFolder)
    }

    # A standalone caller (not the -CompareWithPrevious path) runs after the current run was
    # already archived, so the name can be read off disk. The wired caller passes it because
    # the archive does not exist yet when the comparison runs.
    if ([string]::IsNullOrWhiteSpace($SidecarArchiveName)) {
        $discoveredArchive = @(Get-ChildItem -LiteralPath $current.Path -Filter '*_sidecars.zip' -File) | Select-Object -First 1
        if ($null -ne $discoveredArchive) { $SidecarArchiveName = $discoveredArchive.Name }
    }

    # Union of areas skipped in either run. Deletions cannot be asserted for these.
    $unreliableAreas = @([System.Collections.Generic.SortedSet[string]]::new(
        [string[]]@(@($current.Unreliable) + ($isBaselineMode ? @() : @($baseline.Unreliable))), [System.StringComparer]::Ordinal))

    # An area present in only one manifest was not read at all in the other run - typically
    # -IncludeConditionalAccess toggled between runs, or a baseline from an older version.
    # Its absence proves deletion no more than a skipped area does.
    $comparabilityNotes = [System.Collections.Generic.List[string]]::new()
    if (-not $isBaselineMode) {
        $currentAreas = @(@(Get-ObjectProperty -InputObject $current.Manifest -Name 'areas') | ForEach-Object { [string]$PSItem.area })
        $baselineAreas = @(@(Get-ObjectProperty -InputObject $baseline.Manifest -Name 'areas') | ForEach-Object { [string]$PSItem.area })
        $oneSided = @($baselineAreas | Where-Object { $PSItem -cnotin $currentAreas })
        $unreliableAreas = @([System.Collections.Generic.SortedSet[string]]::new(
            [string[]]@(@($unreliableAreas) + $oneSided), [System.StringComparer]::Ordinal))

        # The other way round: an area read now but not in the baseline lists all its policies
        # as added, with nothing to say that they were not read before.
        $newAreas = @($currentAreas | Where-Object { $PSItem -cnotin $baselineAreas })
        foreach ($newArea in $newAreas) {
            $comparabilityNotes.Add(('Area "{0}" was not read in the baseline; its policies are listed as added.' -f $newArea))
        }

        # A hash taken with and without detail settings, or at another depth, is not the same
        # measurement - every policy with detail would read as modified.
        foreach ($setting in @('detailedSettingsIncluded', 'jsonDepth')) {
            $oldSetting = [string](Get-ObjectProperty -InputObject $baseline.Manifest -Name $setting)
            $newSetting = [string](Get-ObjectProperty -InputObject $current.Manifest -Name $setting)
            if ($oldSetting -cne $newSetting) {
                $comparabilityNotes.Add(('{0} differs: {1} -> {2}' -f $setting, $oldSetting, $newSetting))
            }
        }
        foreach ($note in $comparabilityNotes) {
            Write-Warning ('Runs are not comparable - {0}. Configuration changes in this change set are not trustworthy.' -f $note)
        }
    }
    if ($unreliableAreas.Count -gt 0) {
        Write-Warning ('{0} area(s) were skipped in one or both runs - removals there are reported as uncertain: {1}' -f
            $unreliableAreas.Count, ($unreliableAreas -join '; '))
    }

    # Audit actors, if the export wrote the sidecar. Still pure local file processing - the
    # comparison never calls Graph. Index is policy id (lowercase) -> list of projected
    # events; an event is filed under every GUID-shaped resourceId it carries, so an
    # assignment change reaches its parent policy through the parent resource in the same
    # event. $auditByPolicy stays $null when the file is absent, which the field emit checks.
    $auditByPolicy = $null
    $auditFile = @(Get-ChildItem -LiteralPath $current.Path -Filter '_auditevents_*.json' -File |
        Sort-Object -Property Name) | Select-Object -Last 1
    if ($null -ne $auditFile) {
        try {
            $auditByPolicy = @{}
            $guidPattern = '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$'
            $auditDoc = Get-Content -LiteralPath $auditFile.FullName -Raw -Encoding utf8 | ConvertFrom-Json
            $auditEvents = @(Get-ObjectProperty -InputObject $auditDoc -Name 'events' | Where-Object { $null -ne $PSItem })
            foreach ($auditEvent in $auditEvents) {
                $eventKeys = [System.Collections.Generic.List[string]]::new()
                foreach ($resource in @(Get-ObjectProperty -InputObject $auditEvent -Name 'resources')) {
                    $rid = [string](Get-ObjectProperty -InputObject $resource -Name 'resourceId')
                    # Assignment resources carry non-GUID, non-unique ids - only the parent
                    # policy resource has a GUID, and that is the one worth matching on.
                    if ($rid -match $guidPattern) { $eventKeys.Add($rid.ToLowerInvariant()) }
                }
                foreach ($eventKey in ($eventKeys | Sort-Object -Unique)) {
                    if (-not $auditByPolicy.ContainsKey($eventKey)) {
                        $auditByPolicy[$eventKey] = [System.Collections.Generic.List[object]]::new()
                    }
                    $auditByPolicy[$eventKey].Add($auditEvent)
                }
            }
            Write-Verbose ('Audit sidecar: {0} event(s) across {1} policy id(s)' -f
                $auditEvents.Count, $auditByPolicy.Count)
        }
        catch [System.Exception] {
            # The audit field is additive - a broken sidecar must not sink the whole change
            # set. Drop back to "not fetched" and carry on.
            Write-Warning ('Audit sidecar "{0}" could not be read ({1}); the change set is produced without actor data.' -f
                $auditFile.Name, $PSItem.Exception.Message)
            $auditByPolicy = $null
        }
    }

    # Platform is resolved once per record and cached on RecordKey. The current run wins when
    # a policy exists in both, so a policy that changed platform is filed under its new one.
    $platformCache = @{}
    foreach ($row in $current.Records.Values) {
        # No @() here either, for the same reason as the Get-SidecarPlatform call above:
        # Resolve-RowPlatform's return values already use the comma operator to survive
        # unrolling. An extra @() nests them a second time instead of flattening anything.
        $platformCache[$row.RecordKey] = Resolve-RowPlatform -Row $row -RunPath $current.Path
    }
    if (-not $isBaselineMode) {
        foreach ($row in $baseline.Records.Values) {
            if (-not $platformCache.ContainsKey($row.RecordKey)) {
                $platformCache[$row.RecordKey] = Resolve-RowPlatform -Row $row -RunPath $baseline.Path
            }
        }
    }

    # Reported up front: if this line shows zero records, or everything under Cross-platform,
    # the fault is in platform resolution rather than in the page grouping below.
    # Built with explicit loops - a pipeline that emits nothing leaves $null behind, and
    # $null.Count throws under StrictMode.
    $platformSpread = @()
    if ($platformCache.Count -gt 0) {
        $flatPlatforms = [System.Collections.Generic.List[string]]::new()
        foreach ($entry in $platformCache.Values) {
            foreach ($name in @($entry)) { $flatPlatforms.Add([string]$name) }
        }
        $platformSpread = @(
            $flatPlatforms | Group-Object | Sort-Object -Property Name |
                ForEach-Object { '{0}={1}' -f $PSItem.Name, $PSItem.Count }
        )
    }
    Write-Verbose ('Platforms resolved for {0} record(s): {1}' -f
        $platformCache.Count, (($platformSpread.Count -gt 0) ? ($platformSpread -join ', ') : '<none>'))

    # AssignmentIntent belongs here rather than in metadata: for an app, moving from required
    # to available is an assignment change, and like the group columns it lives outside
    # ConfigurationHash.
    $assignmentFields = @('AssignedGroups', 'ExcludedGroups', 'AssignmentFilters', 'AssignmentIntent')
    $metadataFields = @('DisplayName', 'Description', 'Version', 'TemplateName', 'Platform')

    $pages = [System.Collections.Generic.List[object]]::new()
    $totals = [ordered]@{ baseline = 0; added = 0; removed = 0; uncertain = 0; modified = 0; unchanged = 0 }
    $platformTotals = [ordered]@{}

    Write-Verbose ('Grouping {0} categor(ies) across {1} platform(s)' -f
        $script:categoryDefinitions.Count, $script:platformDefinitions.Count)

    foreach ($category in $script:categoryDefinitions) {

        # Area filter once per category rather than once per category and platform: fewer scans,
        # and the verbose line below separates an area-matching failure from a platform one.
        $categoryCurrent = @($current.Records.Values |
            Where-Object { [string]$PSItem.PolicyArea -in $category.Areas })

        $categoryBaseline = @()
        if (-not $isBaselineMode) {
            $categoryBaseline = @($baseline.Records.Values |
                Where-Object { [string]$PSItem.PolicyArea -in $category.Areas })
        }

        Write-Verbose ('{0}: {1} record(s) in scope' -f $category.Title, $categoryCurrent.Count)

        foreach ($platform in $script:platformDefinitions) {

            $currentRows = @($categoryCurrent | Where-Object { $platform.Name -in $platformCache[$PSItem.RecordKey] })

            $baselineRows = @($categoryBaseline | Where-Object { $platform.Name -in $platformCache[$PSItem.RecordKey] })

            # A category/platform combination with nothing on either side produces no page.
            if ($currentRows.Count -eq 0 -and $baselineRows.Count -eq 0) { continue }

            $baselineItems = [System.Collections.Generic.List[object]]::new()
            $added = [System.Collections.Generic.List[object]]::new()
            $removed = [System.Collections.Generic.List[object]]::new()
            $uncertain = [System.Collections.Generic.List[object]]::new()
            $modified = [System.Collections.Generic.List[object]]::new()
            $unchangedCount = 0

            if ($isBaselineMode) {
                foreach ($row in (Get-OrdinalSortedRow -Row $currentRows -Property PolicyArea, DisplayName, RecordKey)) {
                    $baselineItems.Add((New-RecordSummary -Row $row -RunFolder $currentFolder -Platforms $platformCache[$row.RecordKey]))
                }
            }
            else {
                foreach ($row in (Get-OrdinalSortedRow -Row $currentRows -Property PolicyArea, DisplayName, RecordKey)) {
                    $platforms = $platformCache[$row.RecordKey]

                    if (-not $baseline.Records.ContainsKey($row.RecordKey)) {
                        $addedEntry = New-RecordSummary -Row $row -RunFolder $currentFolder -Platforms $platforms
                        if ($null -ne $auditByPolicy) {
                            $addedEntry['auditActors'] = Get-PolicyAuditActor -Index $auditByPolicy -PolicyId ([string]$row.Id)
                        }
                        $added.Add($addedEntry)
                        continue
                    }

                    $old = $baseline.Records[$row.RecordKey]

                    # Three independent signals - see the note in .DESCRIPTION about assignments
                    # living outside ConfigurationHash.
                    $configChanged = ([string]$old.ConfigurationHash -ne [string]$row.ConfigurationHash)

                    # Get-ObjectProperty rather than $old.$field: a baseline produced by an
                    # earlier version of the exporter has no AssignmentIntent column, and
                    # StrictMode throws on a missing property. A column absent on one side
                    # simply compares as empty.
                    $assignmentChanges = [System.Collections.Generic.List[object]]::new()
                    foreach ($field in $assignmentFields) {
                        $oldValue = [string](Get-ObjectProperty -InputObject $old -Name $field)
                        $newValue = [string](Get-ObjectProperty -InputObject $row -Name $field)
                        # Compared as ordinal sets: the join order is presentation, and a
                        # baseline written with the old culture-sorted join must not read
                        # as re-targeted.
                        $oldSet = [System.Collections.Generic.SortedSet[string]]::new([string[]]($oldValue -split ';'), [System.StringComparer]::Ordinal)
                        $newSet = [System.Collections.Generic.SortedSet[string]]::new([string[]]($newValue -split ';'), [System.StringComparer]::Ordinal)
                        if (-not $oldSet.SetEquals($newSet)) {
                            $assignmentChanges.Add([pscustomobject][ordered]@{
                                field = $field; oldValue = $oldValue; newValue = $newValue
                            })
                        }
                    }

                    $metadataChanges = [System.Collections.Generic.List[object]]::new()
                    foreach ($field in $metadataFields) {
                        $oldValue = [string](Get-ObjectProperty -InputObject $old -Name $field)
                        $newValue = [string](Get-ObjectProperty -InputObject $row -Name $field)
                        if ($oldValue -cne $newValue) {
                            $metadataChanges.Add([pscustomobject][ordered]@{
                                field = $field; oldValue = $oldValue; newValue = $newValue
                            })
                        }
                    }

                    if (-not $configChanged -and $assignmentChanges.Count -eq 0 -and $metadataChanges.Count -eq 0) {
                        $unchangedCount++
                        continue
                    }

                    $fieldChanges = [System.Collections.Generic.List[object]]::new()
                    if ($configChanged) {
                        # Loose file first, then the run's _sidecars.zip - see Get-SidecarContent.
                        # The baseline has been archived by its own run; the current run is
                        # still loose because the archive is written after this comparison.
                        $oldRaw = Get-SidecarContent -RunPath $baseline.Path -RelativeFile ([string]$old.ConfigurationFile)
                        $newRaw = Get-SidecarContent -RunPath $current.Path -RelativeFile ([string]$row.ConfigurationFile)

                        if (-not [string]::IsNullOrWhiteSpace($oldRaw) -and -not [string]::IsNullOrWhiteSpace($newRaw)) {
                            $oldJson = $oldRaw | ConvertFrom-Json
                            $newJson = $newRaw | ConvertFrom-Json
                            Compare-JsonNode -Reference $oldJson -Difference $newJson -Path '' `
                                -Changes $fieldChanges -MaxValueLength $MaxValueLength
                        }
                        else {
                            Write-Warning ('Sidecar JSON missing for {0} - hash differs but no field diff could be produced.' -f $row.RecordKey)
                        }
                    }

                    $entry = New-RecordSummary -Row $row -RunFolder $currentFolder -Platforms $platforms
                    $entry['previousConfigurationFile'] = '{0}/{1}' -f $baselineFolder, ([string]$old.ConfigurationFile)
                    $entry['configurationChanged'] = $configChanged
                    $entry['assignmentChanges'] = @($assignmentChanges)
                    $entry['metadataChanges'] = @($metadataChanges)
                    $entry['fieldChanges'] = @($fieldChanges)
                    $entry['fieldChangeCount'] = $fieldChanges.Count
                    if ($null -ne $auditByPolicy) {
                        $entry['auditActors'] = Get-PolicyAuditActor -Index $auditByPolicy -PolicyId ([string]$row.Id)
                    }
                    if ($row.RecordKey -in $current.Degraded -or $row.RecordKey -in $baseline.Degraded) {
                        $entry['degraded'] = $true
                    }
                    $modified.Add($entry)
                }

                foreach ($row in (Get-OrdinalSortedRow -Row $baselineRows -Property PolicyArea, DisplayName, RecordKey)) {
                    if ($current.Records.ContainsKey($row.RecordKey)) { continue }

                    $entry = New-RecordSummary -Row $row -RunFolder $baselineFolder -Platforms $platformCache[$row.RecordKey]
                    if ([string]$row.PolicyArea -in $unreliableAreas) {
                        # The area could not be read - absence is not evidence of deletion.
                        $entry['reason'] = 'Area was skipped in one of the runs; the policy may still exist.'
                        $uncertain.Add($entry)
                    }
                    else {
                        $removed.Add($entry)
                    }
                }
            }

            $totals.baseline += $baselineItems.Count
            $totals.added += $added.Count
            $totals.removed += $removed.Count
            $totals.uncertain += $uncertain.Count
            $totals.modified += $modified.Count
            $totals.unchanged += $unchangedCount

            if (-not $platformTotals.Contains($platform.Name)) { $platformTotals[$platform.Name] = 0 }
            $platformTotals[$platform.Name] += $currentRows.Count

            $pageKey = '{0:d2}-{1}-{2:d2}-{3}' -f $category.Order, $category.Key, $platform.Order, $platform.Slug
            $pageTitle = '{0} - {1}' -f $category.Title, $platform.Name

            $pages.Add([ordered]@{
                pageKey        = $pageKey
                pageTitle      = $pageTitle
                category       = $category.Title
                platform       = $platform.Name
                areas          = @($category.Areas)
                currentCount   = $currentRows.Count
                baselineItems  = @($baselineItems)
                added          = @($added)
                removed        = @($removed)
                uncertain      = @($uncertain)
                modified       = @($modified)
                unchangedCount = $unchangedCount
                hasChanges     = (($added.Count + $removed.Count + $uncertain.Count + $modified.Count) -gt 0)
            })
        }
    }

    $changeSet = [ordered]@{
        schemaVersion   = 2
        mode            = $isBaselineMode ? 'baseline' : 'delta'
        generatedUtc    = (Get-Date).ToUniversalTime().ToString('o')
        tenantName      = [string](Get-ObjectProperty -InputObject $current.Manifest -Name 'tenantName')
        tenantId        = [string](Get-ObjectProperty -InputObject $current.Manifest -Name 'tenantId')
        # Folder name only, like the manifest: an absolute path leaks the local user name and
        # differs between machines.
        tenantDirectory = (Split-Path -Path $TenantDirectory -Leaf)
        baselineRun     = $baselineFolder
        currentRun      = $currentFolder
        # configurationFile / previousConfigurationFile now point inside a per-run archive of
        # this name, one in each run folder; a consumer opens <run>/<sidecarArchive> and reads
        # the entry rather than the loose path. Empty only when the archive step did not run.
        sidecarArchive  = [string]$SidecarArchiveName
        baselineRunUtc  = $isBaselineMode ? $null : (ConvertTo-StableDateString -Value (Get-ObjectProperty -InputObject $baseline.Manifest -Name 'runTimestampUtc'))
        currentRunUtc   = ConvertTo-StableDateString -Value (Get-ObjectProperty -InputObject $current.Manifest -Name 'runTimestampUtc')
        # Always true since 1.17.1, when the never-set -NoPlatformSplit switch was removed.
        # Kept because consumers of the change set may read it.
        platformSplit   = $true
        # False means at least one area is unreadable in one of the runs, so the change set is
        # not a complete picture and deletions in those areas are unproven.
        reliable        = ($unreliableAreas.Count -eq 0 -and $comparabilityNotes.Count -eq 0)
        unreliableAreas = @($unreliableAreas)
        # Why two runs cannot be compared field for field (different jsonDepth or detail
        # settings). Empty when they can.
        comparabilityNotes = @($comparabilityNotes)
        totals          = $totals
        platformTotals  = $platformTotals
        pages           = @($pages)
    }

    if ([string]::IsNullOrWhiteSpace($OutputPath)) {
        $suffix = $isBaselineMode ? 'baseline' : ('vs_{0}' -f ($baselineFolder -replace '[^0-9A-Za-z-]+', '-'))
        $OutputPath = Join-Path -Path $current.Path -ChildPath ('_changeset_{0}.json' -f $suffix)
    }

    # No BOM - this is machine input, not a spreadsheet.
    [System.IO.File]::WriteAllText($OutputPath,
        (ConvertTo-StableJson -InputObject $changeSet -Depth 12),
        [System.Text.UTF8Encoding]::new($false))

    Write-Verbose ('Change set written to {0}' -f $OutputPath)

    Write-Output ([pscustomobject]@{
        ChangeSetPath    = $OutputPath
        Mode             = $changeSet.mode
        TenantName       = $changeSet.tenantName
        BaselineRun      = $baselineFolder
        CurrentRun       = $currentFolder
        Reliable         = $changeSet.reliable
        PageCount        = $pages.Count
        Totals           = [pscustomobject]$totals
        PlatformTotals   = [pscustomobject]$platformTotals
        PagesWithChanges = @($pages | Where-Object { $PSItem.hasChanges } | ForEach-Object { $PSItem.pageTitle })
    })
}

#endregion Comparison

#region Policy definitions

$roleConfig = 'DeviceManagementConfiguration.Read.All'
$roleScripts = 'DeviceManagementScripts.Read.All'
$roleApps = 'DeviceManagementApps.Read.All'
$roleService = 'DeviceManagementServiceConfig.Read.All'

# Data-driven: every area goes through the same generic pipeline below.
#
# ORDER MATTERS for the first entry only. Assignment filters are referenced by
# assignments in every other area, and the loop populates the filter-name cache from
# this area's own result rather than fetching the same collection a second time.
# Moving it later leaves filters in earlier areas showing as raw GUIDs.

# The settingDefinitions expand is only worth its ~9x payload when the definitions are
# actually being collected. Built once here rather than repeating the format string.
$settingsCatalogDetail = 'deviceManagement/configurationPolicies/{0}/settings'
if ($IncludeSettingDefinitions) { $settingsCatalogDetail += '?$expand=settingDefinitions' }

$policyDefinitions = @(
    New-PolicyDefinition -Area 'Assignment Filter' -Resource 'deviceManagement/assignmentFilters' -RequiredRole $roleService -ExpandAssignments $false

    New-PolicyDefinition -Area 'Settings Catalog' -Resource 'deviceManagement/configurationPolicies' -RequiredRole $roleConfig `
        -NameProperty 'name' -DetailResourceFormat $settingsCatalogDetail -DetailKey 'settings'

    New-PolicyDefinition -Area 'Device Configuration (Templates)' -Resource 'deviceManagement/deviceConfigurations' -RequiredRole $roleConfig

    New-PolicyDefinition -Area 'Group Policy Configuration (ADMX)' -Resource 'deviceManagement/groupPolicyConfigurations' -RequiredRole $roleConfig `
        -DetailResourceFormat 'deviceManagement/groupPolicyConfigurations/{0}/definitionValues?$expand=presentationValues,definition' -DetailKey 'definitionValues'

    New-PolicyDefinition -Area 'Endpoint Security (Intent)' -Resource 'deviceManagement/intents' -RequiredRole $roleConfig `
        -DetailResourceFormat 'deviceManagement/intents/{0}/settings' -DetailKey 'settings'

    New-PolicyDefinition -Area 'Compliance Policy' -Resource 'deviceManagement/deviceCompliancePolicies' -RequiredRole $roleConfig `
        -ExtraQuery 'scheduledActionsForRule($expand=scheduledActionConfigurations)'

    # Managed installer policies (App Control for Business) are deviceHealthScripts too, but
    # Graph leaves them out of the list unless they are asked for by type. They are read here,
    # in the same area, so the record key and the comparison page are those of a remediation.
    New-PolicyDefinition -Area 'Remediation Script' -Resource 'deviceManagement/deviceHealthScripts' -RequiredRole $roleScripts `
        -ScriptContentProperties @('detectionScriptContent', 'remediationScriptContent') `
        -ExtraFilter @("deviceHealthScriptType eq 'managedInstallerScript'")
    New-PolicyDefinition -Area 'Platform Script (Windows)' -Resource 'deviceManagement/deviceManagementScripts' -RequiredRole $roleScripts `
        -ScriptContentProperties @('scriptContent')
    New-PolicyDefinition -Area 'Shell Script (macOS)' -Resource 'deviceManagement/deviceShellScripts' -RequiredRole $roleScripts `
        -ScriptContentProperties @('scriptContent')

    New-PolicyDefinition -Area 'Autopilot Deployment Profile' -Resource 'deviceManagement/windowsAutopilotDeploymentProfiles' -RequiredRole $roleService
    New-PolicyDefinition -Area 'Enrollment Configuration' -Resource 'deviceManagement/deviceEnrollmentConfigurations' -RequiredRole $roleService

    New-PolicyDefinition -Area 'Windows Feature Update Profile' -Resource 'deviceManagement/windowsFeatureUpdateProfiles' -RequiredRole $roleConfig
    New-PolicyDefinition -Area 'Windows Quality Update Profile' -Resource 'deviceManagement/windowsQualityUpdateProfiles' -RequiredRole $roleConfig
    # Quality update policies - approval rules, hotpatch, Quick machine recovery. Intune lists
    # them on the same Quality updates tab as the expedite profiles above, but Graph keeps them
    # in a separate collection, so reading only windowsQualityUpdateProfiles misses every
    # hotpatch policy and every approval policy Autopatch deploys with.
    New-PolicyDefinition -Area 'Windows Quality Update Policy' -Resource 'deviceManagement/windowsQualityUpdatePolicies' -RequiredRole $roleConfig
    New-PolicyDefinition -Area 'Windows Driver Update Profile' -Resource 'deviceManagement/windowsDriverUpdateProfiles' -RequiredRole $roleConfig

    New-PolicyDefinition -Area 'App Protection Policy (iOS)' -Resource 'deviceAppManagement/iosManagedAppProtections' -RequiredRole $roleApps
    New-PolicyDefinition -Area 'App Protection Policy (Android)' -Resource 'deviceAppManagement/androidManagedAppProtections' -RequiredRole $roleApps
    New-PolicyDefinition -Area 'App Configuration (Managed Apps)' -Resource 'deviceAppManagement/targetedManagedAppConfigurations' -RequiredRole $roleApps
    New-PolicyDefinition -Area 'App Configuration (Managed Devices)' -Resource 'deviceAppManagement/mobileAppConfigurations' -RequiredRole $roleApps

    # One area for every app type rather than one per platform: PolicyType carries the Graph
    # odata type (win32LobApp, iosStoreApp, macOSPkgApp), which the platform resolution in
    # the Comparison region already uses to split them onto per-platform pages.
    New-PolicyDefinition -Area 'Application' -Resource 'deviceAppManagement/mobileApps' -RequiredRole $roleApps
)

if ($IncludeConditionalAccess) {
    $policyDefinitions += New-PolicyDefinition -Area 'Conditional Access Policy' `
        -Resource 'identity/conditionalAccess/policies' -RequiredRole 'Policy.Read.All' `
        -ApiVersion 'v1.0' -ExpandAssignments $false
}

#endregion Policy definitions

#region Main

# Resolve the certificate before anything else touches Graph, so a missing key or a wrong
# thumbprint fails here rather than mid-export.
if ($script:UseCertificate) {
    $script:AuthContext.Certificate = Get-ClientCertificate -Thumbprint $CertificateThumbprint `
        -Path $CertificatePath -Password $CertificatePassword
    Write-Verbose ('Authenticating with certificate {0} (expires {1:yyyy-MM-dd})' -f
        $script:AuthContext.Certificate.Thumbprint, $script:AuthContext.Certificate.NotAfter)

    # A certificate that expires during a scheduled run fails with an opaque AADSTS error,
    # so warn while there is still time to rotate.
    $daysLeft = ($script:AuthContext.Certificate.NotAfter - (Get-Date)).TotalDays
    if ($daysLeft -lt 0) {
        throw ('Certificate {0} expired on {1:yyyy-MM-dd}.' -f
            $script:AuthContext.Certificate.Thumbprint, $script:AuthContext.Certificate.NotAfter)
    }
    if ($daysLeft -lt 30) {
        Write-Warning ('Certificate {0} expires in {1:N0} day(s), on {2:yyyy-MM-dd}.' -f
            $script:AuthContext.Certificate.Thumbprint, $daysLeft, $script:AuthContext.Certificate.NotAfter)
    }
}

# One instant, three representations: UTC for the record, local for the human-facing
# folder and file names, offset so the two can always be reconciled.
$runLocal = Get-Date
$runUtc = $runLocal.ToUniversalTime()
$runStamp = $runUtc.ToString('o')
$folderStamp = $runLocal.ToString('yyyy-MM-dd HH-mm')
$fileStamp = $runLocal.ToString('yyyy-MM-dd_HHmm')

# Preflight: report which areas the token cannot reach, but never block the run -
# a partial inventory is far more useful than none.
$claims = ConvertFrom-JwtPayload -Token (Get-GraphAccessToken)
$grantedRoles = @(Get-ObjectProperty -InputObject $claims -Name 'roles')
$tokenTenantId = [string](Get-ObjectProperty -InputObject $claims -Name 'tid')

if ([string]::IsNullOrWhiteSpace($TenantName)) {
    $TenantName = Get-TenantDisplayName -TenantId $tokenTenantId
}
$tenantNamePart = ConvertTo-SafeFileNamePart -Value $TenantName
if ([string]::IsNullOrWhiteSpace($tenantNamePart)) { $tenantNamePart = $tokenTenantId }

# The tenant part names a folder, the CSV and the archive, with no id behind it to make it
# unique. 40 characters like the policy names keeps the deepest path inside what Explorer,
# Excel and zip tools handle, and Windows refuses CON, PRN, AUX, NUL, COM1-9 and LPT1-9 as a
# name, with or without an extension. A name that is neither long nor reserved is unchanged.
if ($tenantNamePart.Length -gt 40) {
    $tenantNamePart = ($tenantNamePart.Substring(0, 40) -replace '[-._]+$', '')
}
$tenantNamePart = $tenantNamePart -replace '^((?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9]))(?=\.|$)', '${1}_'

Write-Verbose ('Tenant         : {0} ({1})' -f $TenantName, $tokenTenantId)
Write-Verbose ('Token audience : {0}' -f [string](Get-ObjectProperty -InputObject $claims -Name 'aud'))
Write-Verbose ('Token appid    : {0}' -f [string](Get-ObjectProperty -InputObject $claims -Name 'appid'))
Write-Verbose ('Token roles    : {0}' -f (($grantedRoles.Count -gt 0) ? ($grantedRoles -join ', ') : '<none>'))

if ($grantedRoles.Count -eq 0) {
    Write-Warning 'The token contains no "roles" claim. The app registration has no admin-consented APPLICATION permissions - delegated permissions are ignored by the client credentials flow.'
}

if (-not (Test-RoleSatisfied -GrantedRole $grantedRoles -RequiredRole 'Group.Read.All')) {
    Write-Warning 'Group.Read.All is missing - assigned/excluded groups will be exported as raw GUIDs.'
}

if ($IncludeDeviceInventory -and
    -not (Test-RoleSatisfied -GrantedRole $grantedRoles -RequiredRole 'DeviceManagementManagedDevices.Read.All')) {
    Write-Warning 'Device inventory will likely fail - token lacks DeviceManagementManagedDevices.Read.All.'
}

$blockedAreas = @($policyDefinitions | Where-Object {
    -not (Test-RoleSatisfied -GrantedRole $grantedRoles -RequiredRole $PSItem.RequiredRole)
})
foreach ($blocked in $blockedAreas) {
    Write-Warning ('{0} will likely fail - token lacks {1}.' -f $blocked.Area, $blocked.RequiredRole)
}

if ($TestPermissionOnly) {
    Write-Output ([pscustomobject]@{
        TenantName    = $TenantName
        TenantId      = $tokenTenantId
        GrantedRoles  = ($grantedRoles -join ', ')
        # Member enumeration over an empty collection throws under StrictMode Latest.
        BlockedAreas  = (@($blockedAreas | ForEach-Object { $PSItem.Area }) -join ', ')
        AllAreasReady = ($blockedAreas.Count -eq 0)
    })
    return
}

# <OutputDirectory>/<Tenant>/<yyyy-MM-dd HH-mm>/ - resolved before the loop because
# sidecar files are written as policies are read.
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = -not [string]::IsNullOrWhiteSpace($PSScriptRoot) ? $PSScriptRoot : (Get-Location).Path
}

# Turn the folder into an absolute file-system path once, here. The files are written with
# .NET methods ([System.IO.File], ZipFile, GetFullPath), which know nothing about PowerShell:
# '~/Downloads' was taken as a folder literally named '~' under the process working directory,
# and a relative path was resolved against that directory rather than the PowerShell location.
# Both failed or landed in the wrong place. The PowerShell resolver expands '~', resolves
# relative paths against the current location and accepts a folder that does not exist yet.
$OutputDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)

# The output folder, wherever it came from (parameter, customer file or the script folder),
# may sit inside a git checkout. The repository's .gitignore covers *.csv but not the
# manifest, the change set or the sidecar archive. Say so rather than write a tenant's
# security configuration one 'git add .' away from a remote. The folder may not exist yet, so
# the search starts at its nearest existing parent.
$probePath = [System.IO.Path]::GetFullPath($OutputDirectory)
while (-not [string]::IsNullOrEmpty($probePath) -and -not (Test-Path -LiteralPath $probePath)) {
    $probePath = Split-Path -Path $probePath -Parent
}
$probe = [string]::IsNullOrEmpty($probePath) ? $null : (Get-Item -LiteralPath $probePath)
while ($null -ne $probe -and -not (Test-Path -LiteralPath (Join-Path -Path $probe.FullName -ChildPath '.git'))) {
    $probe = $probe.Parent
}
if ($null -ne $probe) {
    Write-Warning ('The output folder "{0}" is inside the git work tree "{1}". Use an -OutputDirectory outside the repository, or make sure the run output is ignored.' -f $OutputDirectory, $probe.FullName)
}

$tenantRoot = Join-Path -Path $OutputDirectory -ChildPath $tenantNamePart
$runDirectory = Join-Path -Path $tenantRoot -ChildPath $folderStamp

# The folder is chosen by name, the data by token. If the newest run here was written for
# another tenant, a wrong or colliding tenant name is about to put this tenant's security
# configuration in someone else's folder and diff the two against each other. Stop before
# anything is written. An unreadable old manifest only warns.
$existingRun = Get-LatestRunFolder -TenantDirectory $tenantRoot
if ($null -ne $existingRun) {
    $existingTenantId = ''
    try {
        $existingTenantId = [string](Get-ObjectProperty -InputObject (Get-RunManifest -Path $existingRun.FullName) -Name 'tenantId')
    }
    catch [System.Exception] {
        Write-Warning ('Could not check which tenant "{0}" belongs to: {1}' -f $existingRun.FullName, $PSItem.Exception.Message)
    }
    if (-not [string]::IsNullOrWhiteSpace($existingTenantId) -and $existingTenantId -ne $tokenTenantId) {
        throw ('Tenant folder "{0}" holds runs for tenant {1}, but this token is for tenant {2}. Use another -TenantName / tenantName or another -OutputDirectory.' -f
            $tenantRoot, $existingTenantId, $tokenTenantId)
    }
}

# Minute precision collides when two exports start within the same minute. BOTH stamps
# get the seconds: $fileStamp names the CSV, the manifest, every JSON file and the zip,
# so leaving it at minute precision would let a second run silently overwrite the first
# run's archive even though its folder was uniquely named.
if (Test-Path -LiteralPath $runDirectory) {
    $seconds = $runLocal.ToString('ss')
    $folderStamp = '{0}-{1}' -f $folderStamp, $seconds
    $fileStamp = '{0}{1}' -f $fileStamp, $seconds
    $runDirectory = Join-Path -Path $tenantRoot -ChildPath $folderStamp
    Write-Warning ('A run folder for this minute already exists - using "{0}" instead.' -f $folderStamp)
}

# Audit-event window start: always the last 30 days, whenever the previous run was. A window
# that started at the previous run left out every change made before it, so a run made the
# day after another showed almost nothing.
$auditSince = $null
if ($IncludeAuditActor) {
    $auditSince = (Get-Date).ToUniversalTime().AddDays(-30)
    Write-Verbose ('Audit-event window starts {0:o}' -f $auditSince)
}

New-Item -Path $runDirectory -ItemType Directory -Force | Out-Null

# The output is the tenant's complete security configuration, and the umask would leave it
# world-readable (755/644). Owner-only on the two folders keeps every file below them
# unreachable for other local accounts. Windows has no Unix mode; its ACLs are inherited.
if (-not $IsWindows) {
    try {
        foreach ($protectedFolder in @($tenantRoot, $runDirectory)) {
            [System.IO.File]::SetUnixFileMode($protectedFolder, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
        }
    }
    catch [System.Exception] {
        Write-Warning ('Could not restrict "{0}" to its owner: {1}' -f $tenantRoot, $PSItem.Exception.Message)
    }
}

$csvName = 'IntuneConfigurationInventory_{0}_{1}.csv' -f $tenantNamePart, $fileStamp
$csvPath = Join-Path -Path $runDirectory -ChildPath $csvName

$inventory = [System.Collections.Generic.List[pscustomobject]]::new()
$appInstallStatus = [System.Collections.Generic.List[pscustomobject]]::new()
$deviceInventory = [System.Collections.Generic.List[pscustomobject]]::new()
$areaResults = [System.Collections.Generic.List[pscustomobject]]::new()
# Run-wide, deduplicated on definition id across every policy - see -IncludeSettingDefinitions.
$settingDefinitions = @{}
# Run-wide count of .ps1/.sh files written beside the sidecars - see Expand-ScriptContent.
$scriptFilesWritten = 0
# RecordKeys exported with an incomplete payload or unresolved assignment names.
$degradedRecords = [System.Collections.Generic.List[string]]::new()

foreach ($definition in $policyDefinitions) {
    $baseUri = 'https://graph.microsoft.com/{0}/{1}' -f $definition.ApiVersion, $definition.Resource

    $expandParts = [System.Collections.Generic.List[string]]::new()
    if ($definition.ExpandAssignments) { $expandParts.Add('assignments') }
    if (-not [string]::IsNullOrWhiteSpace($definition.ExtraQuery)) { $expandParts.Add($definition.ExtraQuery) }

    $listUri = ($expandParts.Count -gt 0) ? ($baseUri + '?$expand=' + ($expandParts -join ',')) : $baseUri

    Write-Verbose "Reading $($definition.Area) from $listUri"

    $items = $null
    try {
        $items = Get-GraphCollection -Uri $listUri
    }
    catch [GraphAuthenticationException] {
        # Global: the token itself is not accepted. Nothing else will work either.
        throw ('Aborting: {0}{1}If the message names no specific scope, this is not a permission problem - verify that the tenant has an active Intune licence.' -f
            $PSItem.Exception.Message, [System.Environment]::NewLine)
    }
    catch [GraphAuthorizationException] {
        # Local: this resource needs a scope the token lacks. Skip it, keep the rest.
        Write-Warning ('{0}: skipped - {1}' -f $definition.Area, $PSItem.Exception.Message)
        $areaResults.Add((New-AreaResult -Definition $definition -Status 'skipped' -Reason $PSItem.Exception.Message))
        continue
    }
    catch [System.Exception] {
        # Some resources reject $expand; retry flat and pull assignments per object instead.
        # Only for a rejected query: after throttling or a 5xx the fallback would drop
        # ExtraQuery from the payload - moving every hash in the area - and multiply the calls
        # against a service that is already pushing back. Skip the area instead.
        $failedStatus = 0
        $failedResponse = $PSItem.Exception.PSObject.Properties['Response']
        if ($null -ne $failedResponse -and $null -ne $failedResponse.Value) {
            $failedStatus = [int]$failedResponse.Value.StatusCode
        }
        if ($failedStatus -notin @(400, 501)) {
            Write-Warning ('{0}: skipped - {1}' -f $definition.Area, $PSItem.Exception.Message)
            $areaResults.Add((New-AreaResult -Definition $definition -Status 'skipped' -Reason $PSItem.Exception.Message))
            continue
        }
        Write-Warning ('{0}: expanded query failed ({1}). Retrying without $expand.' -f $definition.Area, $PSItem.Exception.Message)
        try {
            $items = Get-GraphCollection -Uri $baseUri
            $definition.ExtraQuery = ''
            $definition.ExpandAssignments = $false
            $definition.FetchAssignmentsPerItem = $true
        }
        catch [System.Exception] {
            Write-Warning ('{0}: skipped - {1}' -f $definition.Area, $PSItem.Exception.Message)
            $areaResults.Add((New-AreaResult -Definition $definition -Status 'skipped' -Reason $PSItem.Exception.Message))
            continue
        }
    }

    # Objects the unfiltered list leaves out - see -ExtraFilter. Each filter is read with the
    # same $expand as the list, merged in by id so nothing is exported twice should Graph ever
    # start listing them. A filtered read that rejects the $expand (400/501) is retried flat
    # and the assignments of what it returns are read per object, like the fallback above.
    # Any other failure skips the whole area: exported without them, the area would show each
    # of them as removed in the next comparison, whereas a skipped area reports removals as
    # uncertain.
    $perItemAssignmentIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if (@($definition.ExtraFilter).Count -gt 0) {
        $mergedItems = [System.Collections.Generic.List[object]]::new()
        $knownIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($listedItem in $items) {
            $mergedItems.Add($listedItem)
            [void]$knownIds.Add([string](Get-ObjectProperty -InputObject $listedItem -Name 'id'))
        }

        $extraFilterFailure = ''
        foreach ($extraFilter in $definition.ExtraFilter) {
            $filterQuery = '$filter=' + [uri]::EscapeDataString($extraFilter)
            $flatFilterUri = '{0}?{1}' -f $baseUri, $filterQuery
            # After the fallback above the list is read flat, and so is the filter.
            $readFlat = $definition.FetchAssignmentsPerItem -or $expandParts.Count -eq 0
            $filteredAssignmentsPerItem = $definition.FetchAssignmentsPerItem
            $filteredItems = $null
            try {
                $filteredItems = Get-GraphCollection -Uri ($readFlat ? $flatFilterUri : ('{0}&{1}' -f $listUri, $filterQuery))
            }
            catch [GraphAuthenticationException] {
                throw
            }
            catch [System.Exception] {
                $filterResponse = $PSItem.Exception.PSObject.Properties['Response']
                $filterStatus = ($null -ne $filterResponse -and $null -ne $filterResponse.Value) ? [int]$filterResponse.Value.StatusCode : 0
                if ($readFlat -or $filterStatus -notin @(400, 501)) {
                    $extraFilterFailure = '{0}: {1}' -f $extraFilter, $PSItem.Exception.Message
                    break
                }
                Write-Warning ('{0}: filtered query failed ({1}). Retrying it without $expand.' -f $definition.Area, $PSItem.Exception.Message)
                try {
                    $filteredItems = Get-GraphCollection -Uri $flatFilterUri
                    $filteredAssignmentsPerItem = $definition.ExpandAssignments
                }
                catch [GraphAuthenticationException] {
                    throw
                }
                catch [System.Exception] {
                    $extraFilterFailure = '{0}: {1}' -f $extraFilter, $PSItem.Exception.Message
                    break
                }
            }

            $filteredAdded = 0
            foreach ($filteredItem in $filteredItems) {
                $filteredId = [string](Get-ObjectProperty -InputObject $filteredItem -Name 'id')
                if (-not [string]::IsNullOrWhiteSpace($filteredId) -and -not $knownIds.Add($filteredId)) { continue }
                $mergedItems.Add($filteredItem)
                if ($filteredAssignmentsPerItem) { [void]$perItemAssignmentIds.Add($filteredId) }
                $filteredAdded++
            }
            Write-Verbose ('{0}: {1} more object(s) with $filter={2}' -f $definition.Area, $filteredAdded, $extraFilter)
        }

        if ($extraFilterFailure) {
            $extraFilterReason = 'filtered read failed - {0}' -f $extraFilterFailure
            Write-Warning ('{0}: skipped - {1}' -f $definition.Area, $extraFilterReason)
            $areaResults.Add((New-AreaResult -Definition $definition -Status 'skipped' -Reason $extraFilterReason))
            continue
        }
        $items = $mergedItems
    }

    # Doubles as the filter-name cache source - see the ordering note on $policyDefinitions.
    if ($definition.Resource -eq 'deviceManagement/assignmentFilters') {
        $script:FilterAreaRead = $true
        foreach ($filter in $items) {
            $script:FilterNameCache[[string]$filter.id] = [string]$filter.displayName
        }
    }

    # One subfolder per area, created only when the area actually returned objects.
    $areaFolderName = ConvertTo-SafeFileNamePart -Value $definition.Area
    $areaFolderPath = Join-Path -Path $runDirectory -ChildPath $areaFolderName
    if (@($items).Count -gt 0) {
        New-Item -Path $areaFolderPath -ItemType Directory -Force | Out-Null
    }

    foreach ($item in $items) {
        $id = [string](Get-ObjectProperty -InputObject $item -Name 'id')
        $assignments = Get-ObjectProperty -InputObject $item -Name 'assignments'

        $assignmentReadFailed = $false
        if (($definition.FetchAssignmentsPerItem -or $perItemAssignmentIds.Contains($id)) -and
            -not [string]::IsNullOrWhiteSpace($id)) {
            try {
                $assignments = Get-GraphCollection -Uri ('{0}/{1}/assignments' -f $baseUri, $id)
            }
            catch [System.Exception] {
                # An empty assignment list would read as "unassigned"; this is "unknown".
                Write-Warning ('{0} "{1}": could not read assignments - {2}' -f $definition.Area, $id, $PSItem.Exception.Message)
                $assignments = $null
                $assignmentReadFailed = $true
            }
        }

        $assignmentDetail = ConvertTo-AssignmentDetail -Assignment $assignments
        $recordDegraded = $assignmentDetail.Degraded -or $assignmentReadFailed

        # Resolved here rather than just before the write: Expand-ScriptContent below needs the
        # sidecar's base name to name the .ps1/.sh beside it. Both are pure reads of $item, $id
        # and $fileStamp, none of which the payload block changes.
        $displayName = [string](Get-ObjectProperty -InputObject $item -Name $definition.NameProperty)
        if ([string]::IsNullOrWhiteSpace($displayName)) {
            $displayName = [string](Get-ObjectProperty -InputObject $item -Name 'displayName')
        }
        $configFileName = New-ConfigurationFileName -DisplayName $displayName -Id $id

        # Build the configuration payload: the object itself minus noise, plus fetched detail.
        # largeIcon is a base64 PNG on Win32 apps - tens of kilobytes of payload that would
        # also change the hash if Intune ever re-encodes it, without anything having changed.
        # usedLicenseCount is VPP licence consumption: it changes whenever a user gains or
        # loses a licence, and reported six apps as modified in a production run that nobody
        # had touched. releaseDateTime was observed reset to DateTime.MinValue on eleven apps
        # by a Microsoft-side metadata sync, all with an unchanged lastModifiedDateTime - same
        # class of problem as installSummary: a field that drifts on its own turns every run
        # into a diff. informationUrl and publisher stay in - they are genuine configuration.
        $configuration = [ordered]@{}
        foreach ($property in $item.PSObject.Properties) {
            if ($property.Name -in @('assignments', 'largeIcon', '@odata.context', 'assignments@odata.context',
                                     'usedLicenseCount', 'releaseDateTime')) { continue }
            $configuration[$property.Name] = $property.Value
        }

        # Supersedence relationships, only for apps that actually have any. The list response
        # already reports the counts, so this stays a handful of calls rather than one per app.
        if ($definition.Resource -eq 'deviceAppManagement/mobileApps' -and -not [string]::IsNullOrWhiteSpace($id)) {
            $supersedingCount = [int](Get-ObjectProperty -InputObject $item -Name 'supersedingAppCount')
            $supersededCount = [int](Get-ObjectProperty -InputObject $item -Name 'supersededAppCount')

            if (($supersedingCount + $supersededCount) -gt 0) {
                try {
                    # No @() around the call: Get-GraphCollection already returns ', $results'
                    # so an empty collection survives as [], not $null. Wrapping it in @()
                    # nests the list inside a one-element array and the sidecar serialises as
                    # [[...]] - which then diverges the hash the day someone "cleans it up".
                    $configuration['relationships'] = Get-GraphCollection -Uri ('{0}/{1}/relationships' -f $baseUri, $id)
                }
                catch [System.Exception] {
                    Write-Warning ('Application "{0}": could not read supersedence relationships - {1}' -f $id, $PSItem.Exception.Message)
                    $recordDegraded = $true
                }
            }
        }

        if (-not $SkipDetailedSettings -and -not [string]::IsNullOrWhiteSpace($definition.DetailResourceFormat) -and -not [string]::IsNullOrWhiteSpace($id)) {
            try {
                $detailUri = 'https://graph.microsoft.com/{0}/{1}' -f $definition.ApiVersion, ($definition.DetailResourceFormat -f $id)
                # No @() - see the relationships call above. Get-GraphCollection's ', $results'
                # already keeps an empty collection as []; @() would nest it and serialise [[...]].
                $configuration[$definition.DetailKey] = Get-GraphCollection -Uri $detailUri

                # With -IncludeSettingDefinitions the Settings Catalog detail is fetched with
                # $expand=settingDefinitions. Lift those definitions into the run-wide catalog
                # and strip the key back out, recursively, so $configuration stays byte-for-byte
                # what it would have been without the switch and the hash is untouched.
                if ($IncludeSettingDefinitions -and $definition.Resource -eq 'deviceManagement/configurationPolicies') {
                    Split-SettingDefinition -Node $configuration[$definition.DetailKey] -Catalog $settingDefinitions
                }
            }
            catch [System.Exception] {
                Write-Warning ('{0} "{1}": could not read detail settings - {2}' -f $definition.Area, $id, $PSItem.Exception.Message)
                $recordDegraded = $true
            }
        }

        # A managed installer policy has no script of its own: Intune supplies it, and both
        # content properties are null. Its one setting, detectionScriptParameters (Enabled), is a
        # plain property that comes with the list. The entity GET below would add nothing, so it
        # is not made, and no .ps1 is written for it.
        $isManagedInstaller = $definition.Resource -eq 'deviceManagement/deviceHealthScripts' -and
            [string](Get-ObjectProperty -InputObject $item -Name 'deviceHealthScriptType') -eq 'managedInstallerScript'

        # Script bodies, one extra GET per script object. Same lever as the detail settings:
        # -SkipDetailedSettings means "skip the per-object fetches".
        if (-not $SkipDetailedSettings -and @($definition.ScriptContentProperties).Count -gt 0 -and
            -not $isManagedInstaller -and -not [string]::IsNullOrWhiteSpace($id)) {
            try {
                $scriptExtension = if ($definition.Resource -eq 'deviceManagement/deviceShellScripts') { '.sh' } else { '.ps1' }
                $scriptFilesWritten += Expand-ScriptContent -Configuration $configuration `
                    -EntityUri ('{0}/{1}' -f $baseUri, $id) `
                    -PropertyNames $definition.ScriptContentProperties `
                    -AreaFolderPath $areaFolderPath `
                    -FileBaseName ($configFileName -replace '\.json$', '') `
                    -DefaultExtension $scriptExtension
            }
            catch [System.Exception] {
                Write-Warning ('{0} "{1}": could not read script content - {2}' -f $definition.Area, $displayName, $PSItem.Exception.Message)
                $recordDegraded = $true
            }
        }

        # Canonicalise before serialising - otherwise Graph's property order leaks into the
        # hash and every run looks like a change. Indented, not compressed: the whole point
        # of the sidecar is a diff a human or an agent can read line by line.
        $canonical = ConvertTo-CanonicalObject -InputObject $configuration
        $configurationJson = ConvertTo-StableJson -InputObject $canonical -Depth $JsonDepth

        Write-Utf8File -Path (Join-Path -Path $areaFolderPath -ChildPath $configFileName) -Content $configurationJson

        # Relative to the run folder, so the CSV and its JSON files stay together when moved.
        # Forward slashes regardless of platform - the path is data for a consumer that may
        # well not be running on the machine that produced it.
        $relativeConfigPath = '{0}/{1}' -f $areaFolderName, $configFileName

        $templateReference = Get-ObjectProperty -InputObject $item -Name 'templateReference'
        $templateName = [string](Get-ObjectProperty -InputObject $templateReference -Name 'templateDisplayName')

        $odataType = [string](Get-ObjectProperty -InputObject $item -Name '@odata.type')
        $policyType = if (-not [string]::IsNullOrWhiteSpace($odataType)) {
            $odataType -replace '^#microsoft\.graph\.', ''
        }
        elseif (-not [string]::IsNullOrWhiteSpace($templateName)) { $templateName }
        else { $definition.Area }
        # Same odata type as a remediation; the script type is what tells the two apart in the
        # CSV and the change set. Matches no platform pattern, so the area's Windows still applies.
        if ($isManagedInstaller) { $policyType = 'managedInstallerScript' }

        # Built before the hashtable literal - a bare -f with a comma inside @{} is a parser error.
        $recordKey = '{0}|{1}' -f $definition.Area, $id
        $resourceUri = '{0}/{1}' -f $baseUri, $id

        $inventory.Add([pscustomobject][ordered]@{
            RunTimestamp         = $runStamp
            RecordKey            = $recordKey
            PolicyArea           = $definition.Area
            PolicyType           = $policyType
            DisplayName          = $displayName
            Id                   = $id
            Description          = [string](Get-ObjectProperty -InputObject $item -Name 'description')
            Platform             = Get-PolicyPlatform -Item $item
            TemplateName         = $templateName
            Version              = Get-PolicyVersion -Item $item
            CreatedDateTime      = ConvertTo-StableDateString -Value (Get-ObjectProperty -InputObject $item -Name 'createdDateTime')
            LastModifiedDateTime = ConvertTo-StableDateString -Value (Get-ObjectProperty -InputObject $item -Name 'lastModifiedDateTime')
            AssignedGroups       = $assignmentDetail.Included
            ExcludedGroups       = $assignmentDetail.Excluded
            AssignmentFilters    = $assignmentDetail.Filters
            AssignmentIntent     = $assignmentDetail.Intents
            AssignmentCount      = $assignmentDetail.Count
            ConfigurationHash    = Get-StringHash -Value $configurationJson
            ConfigurationFile    = $relativeConfigPath
            GraphResourceUri     = $resourceUri
        })
        if ($recordDegraded) { $degradedRecords.Add($recordKey) }
    }

    $areaResults.Add((New-AreaResult -Definition $definition -Status 'exported' -ObjectCount @($items).Count))
    Write-Verbose ('{0}: {1} object(s)' -f $definition.Area, @($items).Count)
}

if ($inventory.Count -eq 0) {
    throw 'No policies were exported - run with -TestPermissionOnly to inspect the token.'
}

# App install status is no longer a per-app navigation - Graph retired
# mobileApps/{id}/installSummary. One reports call covers every app, so it runs once here
# rather than inside the object loop, and only when the Application area was actually read:
# a 403 there leaves nothing to join the report rows against. A failure never fails the
# export - the inventory on disk is complete regardless, same rule as the comparison.
$appInstallStatusRequested = $IncludeAppInstallStatus.IsPresent
if ($appInstallStatusRequested) {
    $applicationExported = @($areaResults | Where-Object {
            $PSItem.area -eq 'Application' -and $PSItem.status -eq 'exported' }).Count -gt 0

    if (-not $applicationExported) {
        Write-Warning 'App install status requested, but the Application area was not exported - nothing to correlate against.'
    }
    else {
        try {
            $report = Get-AppInstallSummaryReport
            $reportRows = $report.Rows
            $missingFromReport = 0

            foreach ($appRow in ($inventory | Where-Object { [string]$PSItem.PolicyArea -eq 'Application' })) {
                $appKey = ([string]$appRow.Id).ToLowerInvariant()
                if (-not $reportRows.ContainsKey($appKey)) {
                    # A missing row is not zero installs. Skipping is honest; zeros would not be.
                    $missingFromReport++
                    continue
                }
                $counts = $reportRows[$appKey]
                $appInstallStatus.Add([pscustomobject][ordered]@{
                    RunTimestamp              = [string]$appRow.RunTimestamp
                    RecordKey                 = [string]$appRow.RecordKey
                    DisplayName               = [string]$appRow.DisplayName
                    Id                        = [string]$appRow.Id
                    AppType                   = [string]$appRow.PolicyType
                    InstalledDeviceCount      = $counts['InstalledDeviceCount']
                    FailedDeviceCount         = $counts['FailedDeviceCount']
                    NotInstalledDeviceCount   = $counts['NotInstalledDeviceCount']
                    PendingInstallDeviceCount = $counts['PendingInstallDeviceCount']
                    NotApplicableDeviceCount  = $counts['NotApplicableDeviceCount']
                    InstalledUserCount        = $counts['InstalledUserCount']
                    FailedUserCount           = $counts['FailedUserCount']
                })
            }

            if ($missingFromReport -gt 0) {
                Write-Warning ('{0} exported app(s) had no row in the install summary report and were left out of the CSV.' -f $missingFromReport)
            }
            Write-Verbose ('App install status: {0} row(s) from one report call, {1} app(s) not in it.' -f
                $appInstallStatus.Count, $missingFromReport)
        }
        catch [System.Exception] {
            Write-Warning ('App install status could not be read, export unaffected - {0}' -f
                (Get-GraphErrorDetail -ErrorRecord $PSItem))
        }
    }
}

# Device state, not configuration - read once, written to its own CSV, never hashed. A 403
# (DeviceManagementManagedDevices.Read.All not granted) warns and leaves the export intact;
# the manifest then shows deviceInventoryRequested = true with zero rows.
$deviceInventoryRequested = $IncludeDeviceInventory.IsPresent
if ($deviceInventoryRequested) {
    try {
        # No @() - Get-DeviceInventory already returns ', $rows'.
        $deviceInventory = Get-DeviceInventory -RunTimestamp $runStamp
        Write-Verbose ('Device inventory: {0} device(s).' -f $deviceInventory.Count)
    }
    catch [System.Exception] {
        Write-Warning ('Device inventory could not be read, export unaffected - {0}' -f
            (Get-GraphErrorDetail -ErrorRecord $PSItem))
    }
}

# Deterministic row order - required for a meaningful line-by-line diff between runs.
Export-StableCsv -Path $csvPath -Delimiter $Delimiter `
    -InputObject (Get-OrdinalSortedRow -Row $inventory -Property PolicyArea, DisplayName, Id)

# The per-area sidecar folders are packed into one archive at the end of the run - after the
# comparison, so the current run is still diffed loose (see the archive block below). The
# name is fixed and every sidecar file exists by now, so the count and the name go into the
# single manifest write here rather than forcing a second one.
$sidecarAreaFolders = @(Get-ChildItem -LiteralPath $runDirectory -Directory)
$sidecarFiles = @($sidecarAreaFolders | ForEach-Object { Get-ChildItem -LiteralPath $PSItem.FullName -File -Recurse })
$sidecarArchiveName = '{0}_{1}_sidecars.zip' -f $tenantNamePart, $fileStamp

# The manifest is what lets a diffing agent tell an empty area from an unreadable one.
$manifest = [ordered]@{
    schemaVersion            = 2
    runTimestampUtc          = $runStamp
    runTimestampLocal        = $runLocal.ToString('yyyy-MM-ddTHH:mm:ss')
    utcOffset                = [System.TimeZoneInfo]::Local.GetUtcOffset($runLocal).ToString()
    timeZone                 = [System.TimeZoneInfo]::Local.Id
    tenantName               = $TenantName
    tenantId                 = $tokenTenantId
    tenantDirectory          = $tenantNamePart
    runDirectory             = $folderStamp
    csvFile                  = $csvName
    csvDelimiter             = $Delimiter
    jsonDepth                = $JsonDepth
    detailedSettingsIncluded = (-not $SkipDetailedSettings.IsPresent)
    totalPolicies            = $inventory.Count
    areasExported            = @($areaResults | Where-Object { $PSItem.status -eq 'exported' }).Count
    areasSkipped             = @($areaResults | Where-Object { $PSItem.status -eq 'skipped' }).Count
    exportComplete           = (@($areaResults | Where-Object { $PSItem.status -eq 'skipped' }).Count -eq 0)
    # Exported, but with a payload or assignment names that a failed call left incomplete.
    # A change on one of these is not evidence of a change in the tenant.
    degradedRecords          = @([System.Collections.Generic.SortedSet[string]]::new([string[]]@($degradedRecords), [System.StringComparer]::Ordinal))
    # Requested-but-zero-rows is a real state (report unreachable, or the report knows none of
    # the apps) and must be visible without reading the warning stream, like areasSkipped.
    appInstallStatusRequested = $appInstallStatusRequested
    appInstallStatusRows      = $appInstallStatus.Count
    deviceInventoryRequested  = $deviceInventoryRequested
    deviceInventoryRows       = $deviceInventory.Count
    # Counts for a report to quote without parsing the CSV. $null when not requested -
    # absence means "not asked for", an empty map means "asked for, nothing came back".
    deviceInventorySummary    = $deviceInventoryRequested ? (Get-DeviceInventorySummary -Row $deviceInventory) : $null
    settingDefinitionsCount   = $settingDefinitions.Count
    scriptFilesWritten        = $scriptFilesWritten
    # Area folders are archived into this file at the end of the run; count is the number of
    # sidecar files that go in. Both loose in the run root: the CSV, AppInstallStatus_*.csv,
    # DeviceInventory_*.csv and the four _*.json files.
    sidecarArchive            = $sidecarArchiveName
    sidecarCount              = $sidecarFiles.Count
    areas                    = @($areaResults)
}
$manifestPath = Join-Path -Path $runDirectory -ChildPath ('_manifest_{0}.json' -f $fileStamp)
Write-Utf8File -Path $manifestPath -Content (ConvertTo-StableJson -InputObject $manifest -Depth 6)

# Run-wide Settings Catalog definitions, collected and deduplicated during the area loop and
# already stripped out of every policy's configuration. Written even when empty, like
# _auditevents_: its absence means "not requested", not "no definitions".
$settingDefinitionsPath = $null
if ($IncludeSettingDefinitions) {
    $settingDefinitionsPath = Join-Path -Path $runDirectory -ChildPath ('_settingdefinitions_{0}.json' -f $fileStamp)
    $definitionList = Get-OrdinalSortedRow -Row @($settingDefinitions.Values) -Property id
    $settingDefinitionsDocument = [ordered]@{
        schemaVersion   = 1
        generatedUtc    = (Get-Date).ToUniversalTime().ToString('o')
        definitionCount = $definitionList.Count
        definitions     = $definitionList
    }
    Write-Utf8File -Path $settingDefinitionsPath -Content (ConvertTo-StableJson -InputObject $settingDefinitionsDocument -Depth 8)
    Write-Verbose ('Setting definitions: {0} -> {1}' -f $definitionList.Count, $settingDefinitionsPath)
}

# Kept out of the inventory CSV and out of every hash on purpose: install counts are a
# point-in-time reading, not configuration, and folding them in would make every app look
# changed on every run.
$appInstallStatusPath = $null
if ($IncludeAppInstallStatus -and $appInstallStatus.Count -gt 0) {
    $appInstallStatusPath = Join-Path -Path $runDirectory -ChildPath ('AppInstallStatus_{0}.csv' -f $fileStamp)
    Export-StableCsv -Path $appInstallStatusPath -Delimiter $Delimiter `
        -InputObject (Get-OrdinalSortedRow -Row $appInstallStatus -Property DisplayName, Id)
    Write-Verbose ('Install status for {0} app(s): {1}' -f $appInstallStatus.Count, $appInstallStatusPath)
}

# Same rule as AppInstallStatus: a point-in-time reading, kept out of the inventory CSV and
# out of every hash.
$deviceInventoryPath = $null
if ($IncludeDeviceInventory -and $deviceInventory.Count -gt 0) {
    $deviceInventoryPath = Join-Path -Path $runDirectory -ChildPath ('DeviceInventory_{0}.csv' -f $fileStamp)
    Export-StableCsv -Path $deviceInventoryPath -Delimiter $Delimiter `
        -InputObject (Get-OrdinalSortedRow -Row $deviceInventory -Property OperatingSystem, DeviceName, Id)
    Write-Verbose ('Device inventory for {0} device(s): {1}' -f $deviceInventory.Count, $deviceInventoryPath)
}

# Audit events of the last 30 days. The projection in Get-AuditEventWindow
# has already dropped every raw field; only (who, when, what, which resource) is left. The
# comparison reads this file from disk and correlates it - it never calls Graph itself. The
# file is written even when empty: its absence means "not fetched", not "no changes". A 403
# or any other failure here must not fail the export - the inventory on disk is already done.
$auditEventsPath = $null
if ($IncludeAuditActor) {
    try {
        $auditProjection = Get-AuditEventWindow -Since $auditSince
        $auditEventsPath = Join-Path -Path $runDirectory -ChildPath ('_auditevents_{0}.json' -f $fileStamp)
        $auditDocument = [ordered]@{
            schemaVersion  = 1
            generatedUtc   = (Get-Date).ToUniversalTime().ToString('o')
            windowStartUtc = $auditSince.ToString('o')
            eventCount     = $auditProjection.Count
            events         = @($auditProjection)
        }
        Write-Utf8File -Path $auditEventsPath -Content (ConvertTo-StableJson -InputObject $auditDocument -Depth 8)
        Write-Verbose ('Audit events in window: {0} -> {1}' -f $auditProjection.Count, $auditEventsPath)
    }
    catch [System.Exception] {
        Write-Warning ('Audit events not written, export unaffected: {0}' -f $PSItem.Exception.Message)
        $auditEventsPath = $null
    }
}

# Optional downstream step. The comparison was a separate script until 1.9.0; it is now
# Invoke-InventoryComparison in the region above. What the merge gave up: pointing the
# comparison at a root above the per-customer folders to sweep every customer in one pass.
# A failure here must never fail the export, because the exported data on disk is complete
# and valid regardless.
$changeSetPath = $null
if ($CompareWithPrevious) {
    try {
        # -SidecarArchiveName: the current run is not archived yet, so the name is passed in
        # rather than discovered, for the change set's sidecarArchive field.
        $comparison = @(Invoke-InventoryComparison -TenantDirectory $tenantRoot -CurrentRunPath $runDirectory -SidecarArchiveName $sidecarArchiveName)
        if ($comparison.Count -gt 0) {
            $changeSetPath = $comparison[-1].ChangeSetPath
            Write-Verbose ('Change set: {0}' -f $changeSetPath)
        }
    }
    catch [System.Exception] {
        Write-Warning ('Comparison failed, export unaffected: {0}' -f $PSItem.Exception.Message)
    }
    finally {
        # Release any earlier-run archives Get-SidecarContent opened during the diff.
        foreach ($openArchive in $script:sidecarArchiveCache.Values) {
            if ($null -ne $openArchive) { $openArchive.Dispose() }
        }
        $script:sidecarArchiveCache = @{}
    }
}

# Pack the per-area sidecar folders into one archive in the run folder. Standard now, not
# opt-in. Written after the comparison so the current run is diffed from loose files and only
# earlier runs are read through their archive (see Get-SidecarContent). The loose CSV,
# AppInstallStatus_*.csv, DeviceInventory_*.csv and _*.json files in the run root stay where
# they are.
#
# A failure here does not fail the export - the inventory on disk is complete, same rule as
# the comparison and the audit fetch. The area folders are removed only once the archive has
# been verified to hold every file that went in; on a mismatch both are kept for inspection.
$sidecarArchivePath = $null
try {
    if ($sidecarFiles.Count -gt 0) {
        $sidecarArchivePath = Join-Path -Path $runDirectory -ChildPath $sidecarArchiveName

        # Unreachable now that $fileStamp gains seconds on a folder collision; a guard so a
        # manually re-created archive cannot fail the run.
        if (Test-Path -LiteralPath $sidecarArchivePath) {
            Write-Warning ('Overwriting existing archive {0}.' -f $sidecarArchivePath)
            Remove-Item -LiteralPath $sidecarArchivePath -Force
        }

        # ZipFile::Open + explicit entries, not CreateFromDirectory: the latter would sweep in
        # the CSV, the manifest and every _*.json in the run root. Entry names are the path
        # relative to the run folder with '/' separators, matching ConfigurationFile in the
        # CSV and the change set. PS7 resolves the type without Add-Type.
        #
        # Byte-identical between runs against an unchanged tenant: entries in ordinal name
        # order (Get-ChildItem order depends on the filesystem), a fixed timestamp and no
        # file-mode bits - CreateEntryFromFile would copy LastWriteTime and the Unix mode.
        # 2000-01-01 rather than a "zero" date: the zip format cannot store years before 1980.
        $entryTime = [System.DateTimeOffset]::new(2000, 1, 1, 0, 0, 0, [System.TimeSpan]::Zero)
        $entries = [System.Collections.Generic.SortedDictionary[string, string]]::new([System.StringComparer]::Ordinal)
        foreach ($file in $sidecarFiles) {
            $entryName = [System.IO.Path]::GetRelativePath($runDirectory, $file.FullName).Replace(
                [System.IO.Path]::DirectorySeparatorChar, '/')
            $entries[$entryName] = $file.FullName
        }
        $archive = [System.IO.Compression.ZipFile]::Open(
            $sidecarArchivePath, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($pair in $entries.GetEnumerator()) {
                $entry = $archive.CreateEntry($pair.Key, [System.IO.Compression.CompressionLevel]::Optimal)
                $entry.LastWriteTime = $entryTime
                $entry.ExternalAttributes = 0
                $stream = $entry.Open()
                try {
                    $bytes = [System.IO.File]::ReadAllBytes($pair.Value)
                    $stream.Write($bytes, 0, $bytes.Length)
                }
                finally { $stream.Dispose() }
            }
        }
        finally {
            $archive.Dispose()
        }

        # Count the entries back out of the finished archive before deleting 229 source files
        # on trust.
        $verifyArchive = [System.IO.Compression.ZipFile]::OpenRead($sidecarArchivePath)
        try { $archivedEntryCount = $verifyArchive.Entries.Count }
        finally { $verifyArchive.Dispose() }

        if ($archivedEntryCount -eq $sidecarFiles.Count) {
            $sidecarAreaFolders | Remove-Item -Recurse -Force
            Write-Verbose ('Sidecars archived: {0} file(s) -> {1}' -f $archivedEntryCount, $sidecarArchivePath)
        }
        else {
            Write-Warning ('Sidecar archive {0} holds {1} entr(ies) but {2} file(s) were packed - the area folders are left in place.' -f
                $sidecarArchivePath, $archivedEntryCount, $sidecarFiles.Count)
        }
    }
}
catch [System.Exception] {
    Write-Warning ('Sidecar archive not created, export unaffected: {0}' -f $PSItem.Exception.Message)
    $sidecarArchivePath = $null
}

# Incomplete exports must be obvious - a diffing agent would otherwise read a skipped
# area as "everything in it was deleted".
$skippedAreas = @($areaResults | Where-Object { $PSItem.status -eq 'skipped' })
if ($skippedAreas.Count -gt 0) {
    Write-Warning ('INCOMPLETE EXPORT - {0} area(s) skipped: {1}' -f $skippedAreas.Count,
        (($skippedAreas | ForEach-Object { '{0} (role: {1})' -f $PSItem.area, $PSItem.requiredRole }) -join '; '))
}
if ($degradedRecords.Count -gt 0) {
    Write-Warning ('{0} record(s) exported with an incomplete payload or unresolved assignment names - listed as degradedRecords in the manifest.' -f $degradedRecords.Count)
}

Write-Verbose ('Exported {0} policies from {1} area(s) in tenant {2}' -f
    $inventory.Count, $manifest.areasExported, $TenantName)

Write-Output ([pscustomobject]@{
    TenantRoot             = $tenantRoot
    RunDirectory           = $runDirectory
    CsvPath                = $csvPath
    ManifestPath           = $manifestPath
    SidecarArchivePath     = $sidecarArchivePath
    AppInstallStatusPath   = $appInstallStatusPath
    DeviceInventoryPath    = $deviceInventoryPath
    AuditEventsPath        = $auditEventsPath
    SettingDefinitionsPath = $settingDefinitionsPath
    ChangeSetPath          = $changeSetPath
    PolicyCount            = $inventory.Count
    ExportComplete         = $manifest.exportComplete
})

#endregion Main