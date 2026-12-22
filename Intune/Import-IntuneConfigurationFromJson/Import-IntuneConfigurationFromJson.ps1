<#
.SYNOPSIS
    Creates Intune policies in a target tenant from sidecar JSON files produced by
    Export-IntuneConfigurationInventory.ps1. Everything is created unassigned.

.DESCRIPTION
    Reads a folder that mirrors the export's area sub-folder layout, for example:

        <SourceDirectory>/
            Settings-Catalog/
                WIN-B-CP-SC-Teams-Integrity_<id>_<stamp>.json
            Compliance-Policy/
                ...

    The area folder name decides which Graph endpoint each file is posted to. Files sitting
    directly in the root, or in a folder that is not a known area, are reported and skipped -
    the script never guesses an endpoint from a file's contents.

    A sidecar is a record of what a policy looked like, not a request body. Three things are
    done to each file before it is posted:

      1. The service-owned properties are removed (id, createdDateTime, settingCount,
         endOfSupportDate and so on). Graph rejects some of them outright and silently
         ignores the rest, so leaving them in produces confusing failures.
      2. The double-wrapped 'settings' array from exports before v1.11.0 is flattened.
         Those files carry [[{...}]] rather than [{...}] and would create a policy with no
         settings at all.
      3. Required properties are verified up front. A file that cannot produce a valid
         policy is reported as skipped rather than posted and half-created.

    Duplicate handling: the display names already present in the target tenant are read once
    per area. A file whose name matches an existing policy is skipped and reported.

    NOT SUPPORTED, by design rather than omission. These need more than a single POST and
    are reported with the reason when their folder is present:
      Group-Policy-Configuration-ADMX     container first, then one definitionValue per setting
      Endpoint-Security-Intent            bound to a template ID that differs between tenants
      Enrollment-Configuration            largely tenant singletons that cannot be created
      Application                         needs content upload, not a JSON body

    Managed installer policies (App Control for Business) are exported into Remediation-Script
    as deviceHealthScripts of type managedInstallerScript, with no script content. They pass
    the checks without it and are seen by the duplicate check, but are NOT created: whether
    Graph accepts a POST of one is neither documented nor tested. Each such file is reported as
    'unsupported' with the portal path to create it instead.

    App-Configuration-Managed-Devices names its apps by the SOURCE tenant's app ids. They are
    translated to the target tenant's ids before the POST: each source app is looked up in the
    source folder's Application area and matched in the target by @odata.type plus
    bundleId/packageId/appIdentifier (display name for apps that have none). Exactly one
    target app must match per source app, and every app must resolve - otherwise the file is
    'invalid' and nothing is posted. The apps therefore have to exist in the target first.

.NOTES
    Version:        1.6.1
    Creation Date:  2026-09-01
    Last Updated:   2026-12-22
    Author:         Peter Olausson
    Contact:        fitur@duck.com

    Requires:       DeviceManagementConfiguration.ReadWrite.All
                    DeviceManagementApps.ReadWrite.All      (app protection / app config)
                    DeviceManagementScripts.ReadWrite.All   (scripts and remediations)
                    DeviceManagementServiceConfig.ReadWrite.All (Autopilot)
                    Application permissions, client credentials flow.

    SHARED CODE, AND IT IS NOT IN SYNC. Get-ClientCertificate exists in three files - here
    (52 lines), Export-IntuneConfigurationInventory.ps1 (90) and New-IntuneWin32AppJson.ps1
    (83) - in three different versions. ConvertTo-Base64Url and New-ClientAssertion exist
    here and in the export, and those two have drifted as well.

    So do NOT "resynchronise" by pasting one copy over another. The win32 copy takes a
    [string] password, has no [CmdletBinding()], and catches only
    PlatformNotSupportedException where the export deliberately widened to System.Exception
    because a wrong PFX password throws CryptographicException. Pasting the export's copy
    over it, or its copy over this one, silently changes behaviour in a credential path.
    Change the copy you are actually working on, and record what you changed here.

    Changed in THIS file's copy only: New-ClientAssertion carries a SuppressMessage for
    PSUseShouldProcessForStateChangingFunctions (1.2.0). Adding ShouldProcess instead would
    break the token request under -WhatIf. The export and win32 copies are untouched.
    Get-ClientCertificate reads -CertificatePath with -LiteralPath (1.5.1), as the export
    and win32 copies already did.

    This writes to a customer tenant. Run it with -WhatIf first, every time.

    CHANGELOG

        1.6.1 - 2026-12-22
            Script bodies (detectionScriptContent, remediationScriptContent, scriptContent) are
            base64 encoded before the POST. The export writes them as decoded text and Graph
            expects Binary. A value that already is base64 is sent as it is.

        1.6.0 - 2026-12-22
            Managed installer policies (deviceHealthScriptType 'managedInstallerScript'), which
            the export writes into Remediation-Script from its 1.19.0 on, are recognised.

            Their sidecar has no detectionScriptContent or remediationScriptContent - null, or
            absent in a hand-trimmed file - and is no longer 'invalid' for that. The rest of
            Require (displayName) still applies; regular remediations still need both bodies.

            The duplicate check reads deviceHealthScripts a second time with
            $filter=deviceHealthScriptType eq 'managedInstallerScript', because Graph leaves
            these out of the unfiltered list. A managed installer policy that already exists in
            the target is now 'duplicate', and so is any other file with its name. A failure of
            that read fails the area's name check like a failure of the first one: nothing in
            Remediation-Script is posted.

            They are NOT created. Whether Graph accepts a POST of one could not be verified: the
            Create deviceHealthScript page lists the enum value but is generated from the schema
            and has no example of it, and Intune documents creating the policy only in the admin
            center. Each such file gets an 'unsupported' row, in -WhatIf and in a real run, with
            the portal path in detail. It is never 'whatif', so a plan never lists it. Additive:
            no new parameter or status, the report's schemaVersion stays 2; 'unsupported' can now
            name a file, where until now it only named an area.

        1.5.1 - 2026-12-16
            -CertificatePath is read with Test-Path / Resolve-Path -LiteralPath instead of
            -Path. -Path treats '[', ']', '*' and '?' as wildcards, so a certificate file or
            folder with brackets in its name, such as 'certs [prod]/app.pfx', was reported as
            missing. '~' is still expanded. Only Get-ClientCertificate is changed; nothing
            else in a run or in the report differs.

        1.5.0 - 2026-11-26
            App-Configuration-Managed-Devices (deviceAppManagement/mobileAppConfigurations) is
            importable. Until now the folder was reported as 'unsupported' because the body's
            targetedMobileApps holds the source tenant's app ids. Those ids are now translated:
            the source app comes from the source folder's Application area (read for this even
            when -Area does not select it, and still not imported itself), and the target app
            is the one with the same @odata.type and a shared bundleId / packageId /
            appIdentifier - or, for an app with none of those, the same display name. An
            Android Enterprise configuration with a single app and no Application sidecar falls
            back to its own packageId. Zero or several matches, or any app left unmapped, make
            the file 'invalid' with the reason; nothing is posted with fewer apps than the
            source had. The target tenant's apps are read once per run, paged, with the
            area's existing scope (DeviceManagementApps.ReadWrite.All). The detail of a 'whatif' or
            'created' row names each source -> target app id; a real run maps afresh, so it
            follows apps added to the target after the plan. appSupportsOemConfig (read-only)
            is dropped. Additive: no new parameter, the report's schemaVersion stays 2.

        1.4.0 - 2026-11-23
            New area Windows-Quality-Update-Policy (deviceManagement/windowsQualityUpdatePolicies):
            quality update policies - approval rules, hotpatch, Quick machine recovery - which
            the export writes from its 1.17.0 on. Until now that folder was reported as
            unknown-area. Not the same as Windows-Quality-Update-Profile, which is the expedite
            profiles. Needs DeviceManagementConfiguration.ReadWrite.All like the other update
            areas; a file without approvalSettings is invalid. Additive: no new parameter, the
            report's schemaVersion stays 2.

        1.3.0 - 2026-11-02
            Follow-up to 1.2.0 from the same review. No new parameter; the report's
            schemaVersion stays 2. The minimum PowerShell version moves from 7.4 to 7.5.

            Stricter, never looser:
              - the duplicate check compares names after Trim and Unicode NFC, so a name typed
                in NFD (macOS) or with stray spaces matches the tenant's (the posted name is not
                changed)
              - a device configuration holding an encrypted or secret-referenced value
                (isEncrypted, secretReferenceValueId) is 'invalid' - the export cannot carry the
                secret
              - a 408 on POST is 'indeterminate', not 'failed' (it can follow a processed request)
              - the compliance notificationTemplateId, which points into the source tenant, is
                cleared with a warning

            Same result on every host: folders, files and the manifest are sorted ordinally
            instead of by the host's culture, which decided which of two same-named files was
            created; sidecars are parsed with ConvertFrom-Json -DateKind String (needs 7.5), so
            an offset date string is posted as written instead of in the host's time zone; ._*
            AppleDouble files are skipped, and the banner count and the loop share one file
            list; the report's timeZone is an IANA id on Windows.

            Hardening: the report is owner-only (600) on non-Windows and a row's detail is cut at
            2000 characters; the customers.json mode check follows a symlink; control characters
            are stripped from names shown in the banner and the confirmation text; without
            -CustomerName a non-interactive session stops instead of hanging in Read-Host.

        1.2.0 - 2026-11-02
            BREAKING: a real run now needs -PlanPath. Without it the script throws before
            anything is created. A -WhatIf or -TestPermissionOnly run is unchanged. The import
            report's schemaVersion is 2: every file row carries sha256, and there are four new
            statuses (indeterminate, not-in-plan, declined, not-attempted) with matching totals
            keys. The report file name has seconds: _importreport_yyyy-MM-dd_HHmmss.json.

            Hard requirement, now enforced in code. -PlanPath takes a -WhatIf report, or a
            folder, in which case the newest usable one is chosen. A real run creates only the
            files that report listed as 'whatif' with the same area, file name and SHA-256 of
            the content, against the same tenant; any other file is 'not-in-plan'. The file is
            read once, so the hash and the posted body are the same bytes.

            Nothing is created that cannot be accounted for in the report:
              - the report file is reserved (CreateNew) before the first POST, so two runs
                cannot overwrite each other and an unwritable folder stops the run with nothing
                created; a failed write in 'finally' falls back to the temp folder
              - each POST has its row written first, as 'indeterminate'; it becomes 'created'
                or 'failed' on the answer. A timeout, a 5xx or Ctrl+C leaves it indeterminate
                (the object may exist) and its name stays taken for the run. abortReason says
                so after a Ctrl+C
              - a non-interactive session without -Force refuses to write instead of warning
              - -WhatIf simulates in-run duplicates, so the plan matches the run row for row
              - a 403 on a POST names the refused file and reports the rest of the area as
                'not-attempted'; a No to -Confirm is 'declined', not 'whatif'

            Also: one area folder in the source no longer crashes the run; a failed name read
            skips the area instead of aborting; Retry-After is capped at 300 s (POST is still
            retried on 429 only); user-supplied paths use -LiteralPath; an empty 'settings' or
            scheduledActionsForRule is treated as missing; app protection/config policies warn
            that they have no target apps; PSScriptAnalyzer is clean (two findings suppressed
            with a reason; New-ClientAssertion's copy here only, see SHARED CODE).

        1.1.1 - 2026-09-01
            Fixes from the first real run. No new parameter, no changed parameter.

            A compliance policy could not be created. Graph annotates every $expand'd
            navigation property with '<name>@odata.context', the annotation travels into the
            sidecar, and a request body may carry only one annotation on a navigation link -
            '@odata.bind'. Anything else fails model validation before the payload is even
            looked at, so the policy's own settings were never the problem. Two of these sat
            in the sidecar: one at the top level and one inside each scheduledActionsForRule
            entry, where $script:CommonRemove could never have reached it.
            ConvertTo-AnnotationFreeObject now walks the whole structure and drops every
            '@odata.' key except '@odata.type', which has to survive - it selects the derived
            type and sits in four areas' Require list.

            The same sidecar carried the source tenant's ids on the scheduled action rule and
            on each action configuration. Those are stripped too, for compliance policies
            only - Settings Catalog settings legitimately carry id "0", "1", ... and importing
            them works.

            The banner now counts what will actually be attempted. Run with
            -Area 'Compliance-Policy' it said "7 folder(s), 20 file(s)" and then processed one
            file; it applies -Area, the unsupported list and unknown folder names, and reports
            "N of M folder(s) selected". The loop still walks every folder, because it has to
            report the unsupported and unknown-area rows.

            A Settings Catalog policy whose templateReference.templateFamily is not 'none' -
            a security baseline - now warns before the POST. Such a policy is validated
            against the target tenant's revision of that template and one unrecognised
            setting reference rejects the whole thing. Not fixed, and deliberately not:
            stripping the template references would create it as a plain configuration
            profile instead of a baseline. See README.md, "Known limitations".

        1.1.0 - 2026-09-01
            Brought in line with Export-IntuneConfigurationInventory.ps1. Additive - no
            existing switch changes meaning, and a command line that worked before still
            does.

            Graph errors now say what Graph said. Get-GraphErrorDetail reads the response
            body that Invoke-RestMethod hides in ErrorDetails.Message, so a rejected POST
            reports 'BadRequest: Property platforms has an invalid value ...' instead of
            '400 (Bad Request)'. 401 and 403 become typed exceptions: 401 aborts the run,
            403 marks the one area 'blocked' and moves on.

            A POST is retried only on 429. The export retries 429, 5xx and status 0 (no
            response), which is right for a GET and wrong for a create: 5xx and a dropped
            connection can both happen after the service has already made the policy.

            The run report, _importreport_<stamp>.json, written to the source folder or to
            -ReportDirectory. Written from a finally block, so an aborted run still leaves
            the list of what was created, with runComplete: false and abortReason. Written
            on -WhatIf runs too, marked whatIf: true.

            -TestPermissionOnly decodes the token and names the areas present in the source
            folder that it cannot create. Each area now carries the RequiredScope Graph
            wants to CREATE it, read off each endpoint's Create page - not derived from the
            export's read scopes, which would have got assignmentFilters wrong.

            -CustomerConfigPath / -CustomerName select the TARGET tenant from the same
            customers.json the export uses. A banner names source and target before the
            first write, followed by one confirmation prompt; -Force skips it.

            Fixes found while porting: the export's 401 handler nulls a single token cache
            variable and would have been a no-op here, where the token and its expiry are
            two fields; the source manifest's timestamp was rendered in the current culture;
            a misspelt -Area value produced a silent empty run.

            Regions, helper set and comment-based help now follow the export's layout.
            Get-ClientCertificate, ConvertTo-Base64Url and New-ClientAssertion are unchanged
            apart from being moved - see SHARED CODE above.

        1.0.0 - 2026-09-01
            First version. Creates policies in a target tenant from the export's sidecar
            JSON files, one POST per file, everything unassigned.

.EXAMPLE
    # Dry run - shows what would be created, contacts Graph only to read existing names.
    $env:INTUNE_CERT_THUMBPRINT = 'D9091502576A01A1150F4AE0486093DDF59E6B3E'
    .\Import-IntuneConfigurationFromJson.ps1 -SourceDirectory ~/Import -TenantId <guid> `
        -ClientId <guid> -WhatIf

.EXAMPLE
    # Only the Settings Catalog folder, for real. -PlanPath is the -WhatIf run's report (here
    # the folder it was written to); the run creates only what that report listed.
    .\Import-IntuneConfigurationFromJson.ps1 -SourceDirectory ~/Import -TenantId <guid> `
        -ClientId <guid> -PlanPath ~/Import -Area 'Settings-Catalog' -Verbose

.EXAMPLE
    # Pick the TARGET tenant from the same customers.json the export uses. Omit
    # -CustomerName to be prompted. The source folder is never read from the file.
    .\Import-IntuneConfigurationFromJson.ps1 -SourceDirectory ~/Import `
        -CustomerConfigPath ~/.intune/customers.json -CustomerName 'Fabrikam AB' -WhatIf

.EXAMPLE
    # Check the token before touching anything: which areas in the source folder can this
    # app registration actually create? Reads nothing, writes nothing, posts nothing.
    .\Import-IntuneConfigurationFromJson.ps1 -SourceDirectory ~/Import -TenantId <guid> `
        -ClientId <guid> -TestPermissionOnly
#>

#Requires -Version 7.5

[CmdletBinding(SupportsShouldProcess)]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSAvoidUsingConvertToSecureStringWithPlainText', '',
    Justification = 'Plaintext originates outside the script; conversion is the containment point.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSAvoidUsingWriteHost', '',
    Justification = 'The customer picker and the target banner are console UI. Write-Output would put them in the pipeline this script returns its results on, and Write-Verbose would hide the very prompt the operator has to answer.')]
param(
    # Folder containing the area sub-folders to import from.
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $PSItem -PathType Container })]
    [string]$SourceDirectory,

    [string]$TenantId = $env:INTUNE_TENANT_ID,

    [string]$ClientId = $env:INTUNE_CLIENT_ID,

    [string]$ClientSecret = $env:INTUNE_CLIENT_SECRET,

    [string]$CertificateThumbprint = $env:INTUNE_CERT_THUMBPRINT,

    [string]$CertificatePath = $env:INTUNE_CERT_PATH,

    [securestring]$CertificatePassword = $(
        if (-not [string]::IsNullOrEmpty($env:INTUNE_CERT_PASSWORD)) {
            ConvertTo-SecureString -String $env:INTUNE_CERT_PASSWORD -AsPlainText -Force
        }
    ),

    # Restrict the run to one or more area folders. Empty means every folder found.
    [string[]]$Area = @(),

    # Local JSON file holding per-customer credentials. When supplied, the customer selected
    # from it is the TARGET tenant - the one written to. Same file and field names as
    # Export-IntuneConfigurationInventory.ps1.
    [string]$CustomerConfigPath,

    # Picks the target customer without prompting. Without it the run prompts.
    [string]$CustomerName,

    # Decode the token, report tenant, roles and the areas present in the source that it
    # cannot create, then exit. Reads nothing and writes nothing.
    [switch]$TestPermissionOnly,

    # Skip the one confirmation prompt before the first write. Scheduled runs need this;
    # interactive ones should not use it.
    [switch]$Force,

    # Where the run report is written. Empty means the source folder, next to the data it
    # describes, mirroring where the export puts its _manifest_. Point it elsewhere when the
    # source sits in a synchronised folder: the report names the target tenant's ID and every
    # policy name that was created.
    [ValidateScript({ Test-Path -LiteralPath $PSItem -PathType Container })]
    [string]$ReportDirectory,

    # The -WhatIf report this run is bound to: a file, or a folder, in which case the newest
    # usable _importreport_*.json is chosen. A real run creates only what that report listed
    # as 'whatif' - same area, same file name, same content hash, same target tenant - and
    # throws without it. A -WhatIf or -TestPermissionOnly run needs none.
    [ValidateScript({ Test-Path -LiteralPath $PSItem })]
    [string]$PlanPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Set before the customer region so StrictMode has something to read when no customer file
# is in play; the import report and the target banner both print it.
$script:TargetCustomerName = ''

#region Customer selection

# Resolves credentials from a local multi-customer JSON file. Self-contained on purpose:
# the script stays a single file that can be copied to a machine on its own.
#
# Same file, same field names and same four precedence rules as
# Export-IntuneConfigurationInventory.ps1, so one customers.json serves both. What differs is
# what the selection means: in the export it names the tenant being read, here it names the
# tenant being WRITTEN TO. Nothing checks that it is the tenant the source data came from -
# importing customer A's configuration into customer B is the whole point of the script.
#
# The credential parameters default to the INTUNE_* environment variables, which are
# evaluated when the script is invoked, so the values have to be assigned here rather than
# by setting the environment. This must also run BEFORE the credential preflight below,
# which throws on an empty TenantId - with a customer file the environment is legitimately
# empty until this block has populated the variables.
if ($CustomerConfigPath) {

    if (-not (Test-Path -LiteralPath $CustomerConfigPath -PathType Leaf)) {
        throw "Customer config '$CustomerConfigPath' does not exist or is not a file."
    }
    $customerConfigResolved = (Resolve-Path -LiteralPath $CustomerConfigPath).Path

    # Warn when the file is readable by more than its owner. UnixMode is not populated on Windows.
    if (-not $IsWindows) {
        $configItem = Get-Item -LiteralPath $customerConfigResolved
        # A symlink's own mode is always lrwxr-xr-x; the file that holds the secrets is its target.
        if ($null -ne $configItem.ResolvedTarget -and $configItem.ResolvedTarget -ne $configItem.FullName) {
            $configItem = Get-Item -LiteralPath $configItem.ResolvedTarget
        }
        if ($configItem.PSObject.Properties.Name -contains "UnixMode" -and
            $configItem.UnixMode.Substring(4) -match '[rwx]') {
            Write-Warning "'$($configItem.FullName)' is readable beyond its owner ($($configItem.UnixMode)). Run: chmod 600 '$($configItem.FullName)'"
        }
    }
    else {
        Write-Verbose 'Windows: the access rights on the customer config file are not checked - keep it in a folder only you can read.'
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

    # Select the customer: by name when given, otherwise ask
    if ($CustomerName) {
        $customer = $customers | Where-Object { $_["name"] -eq $CustomerName } | Select-Object -First 1
        if (-not $customer) {
            throw "Customer '$CustomerName' not found. Available: $((($customers | ForEach-Object { $_["name"] }) -join ', '))"
        }
    }
    else {
        $customerNames = $customers | ForEach-Object { $_["name"] }
        $customer      = $null

        # Nobody to ask: stop here instead of hanging in Read-Host or throwing from it.
        if (-not ([Environment]::UserInteractive -and -not [System.Console]::IsInputRedirected)) {
            throw "No -CustomerName given and the session is not interactive, so the customer cannot be chosen. Available: $($customerNames -join ', ')"
        }

        # Native picker on macOS, console menu everywhere else and on cancel/failure
        if ($IsMacOS) {
            $quotedNames  = ($customerNames | ForEach-Object { '"' + ($_ -replace '"', '\"') + '"' }) -join ", "
            $chosenName   = & osascript -e ("choose from list {$quotedNames} with prompt ""Select customer tenant"" with title ""EndpointManager""") 2>$null
            if ($chosenName -eq "false") { throw "Customer selection cancelled." }
            if ($LASTEXITCODE -eq 0 -and $chosenName) {
                $customer = $customers | Where-Object { $_["name"] -eq $chosenName.Trim() } | Select-Object -First 1
            }
        }

        if (-not $customer) {
            Write-Host "`nAvailable customers:" -ForegroundColor Cyan
            for ($i = 0; $i -lt $customers.Count; $i++) {
                Write-Host ("  [{0}] {1}" -f ($i + 1), $customers[$i]["name"])
            }
            while (-not $customer) {
                $answer = Read-Host "`nSelect customer (1-$($customers.Count), or Q to quit)"
                if ($answer -match '^[Qq]') { throw "Customer selection cancelled." }
                $index = 0
                if ([int]::TryParse($answer, [ref]$index) -and $index -ge 1 -and $index -le $customers.Count) {
                    $customer = $customers[$index - 1]
                }
                else {
                    Write-Warning "Enter a number between 1 and $($customers.Count), or Q to quit."
                }
            }
        }
    }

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
    # The export reads tenantName, outputDirectory, includeConditionalAccess and jsonDepth
    # from the customer entry here. This script deliberately reads NONE. -SourceDirectory is
    # the one value that looks like a candidate and must never be one: it is the exported
    # data being imported, not a property of the target tenant, and letting a customer entry
    # supply it would make "which folder am I about to push into this tenant" depend on which
    # customer was picked. The omission is deliberate, not an oversight.
    $script:TargetCustomerName = [string]$customer["name"]
}

#endregion Customer selection

#region Credential preflight

# Validation attributes do not run on default values - enforce them explicitly so a missing
# environment variable fails here rather than as a cryptic HTTP error later.
foreach ($required in @(@{ Name = 'TenantId'; Value = $TenantId }, @{ Name = 'ClientId'; Value = $ClientId })) {
    if ([string]::IsNullOrWhiteSpace($required.Value)) {
        throw ('Missing {0}. Pass -{0} or set INTUNE_{1}.' -f $required.Name, $required.Name.ToUpperInvariant())
    }
}

if ($CertificateThumbprint -and $CertificatePath) {
    throw 'Specify either -CertificateThumbprint or -CertificatePath, not both.'
}

$useCertificate = -not ([string]::IsNullOrWhiteSpace($CertificateThumbprint) -and
                        [string]::IsNullOrWhiteSpace($CertificatePath))

if (-not $useCertificate -and [string]::IsNullOrWhiteSpace($ClientSecret)) {
    throw 'No credential supplied. Provide a certificate or a client secret.'
}

if ($useCertificate -and -not [string]::IsNullOrWhiteSpace($ClientSecret)) {
    Write-Verbose 'Certificate and client secret both present - the certificate wins.'
    $ClientSecret = $null
}

#endregion Credential preflight

# Two distinct types so the import loop can tell a global auth failure (abort) from a
# per-area permission gap (skip that area, keep importing the rest).
class GraphAuthenticationException : System.Exception {
    GraphAuthenticationException([string]$message) : base($message) {}
}
class GraphAuthorizationException : System.Exception {
    GraphAuthorizationException([string]$message) : base($message) {}
}

# Script-scoped state must exist before first read - StrictMode throws on unassigned variables.
# Certificate is populated in the Main region, once Get-ClientCertificate has been defined.
# Resolving it once up front rather than per token request matters because a Keychain lookup
# can prompt, and a bad certificate should surface before any Graph work starts. The resolved
# object is deliberately never disposed: New-ClientAssertion needs its private key to re-sign
# an assertion on every token renewal, not just the first, for the life of the run.
$script:AuthContext = @{ Token = $null; ExpiresOn = [datetime]::MinValue; Certificate = $null }

#region Helpers

function Get-ObjectProperty {
    # StrictMode Latest throws on missing properties of a PSCustomObject, and Graph omits
    # properties instead of returning null - so every property read goes through here.
    # CAUTION: an empty array value is unrolled by 'return' and comes back as $null.
    # Callers that must distinguish "property absent" from "property is an empty array"
    # have to probe PSObject.Properties directly - see Get-ExistingName.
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
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSAvoidUsingEmptyCatchBlock', '',
        Justification = 'A non-JSON error body is not an error condition here - the fall-through below returns it verbatim.')]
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

function Write-Utf8File {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content
    )
    # No BOM: JSON consumers expect plain UTF-8, unlike the CSV where Excel needs the BOM.
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

# One of three copies - see SHARED CODE in the .NOTES block above. This one behaves like the
# export's (securestring password, catch widened to System.Exception) with the commentary
# trimmed; New-IntuneWin32AppJson.ps1's does not. They are not interchangeable.
function Get-ClientCertificate {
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
        $normalised = ($Thumbprint -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
        $store = [System.Security.Cryptography.X509Certificates.X509Store]::new('My', 'CurrentUser')
        try {
            $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadOnly)
            $match = $store.Certificates | Where-Object { $PSItem.Thumbprint -eq $normalised }
        }
        finally { $store.Close() }

        if (-not $match) { throw "No certificate with thumbprint '$normalised' in CurrentUser\My." }
        $certificate = @($match)[0]
        if (-not $certificate.HasPrivateKey) { throw "Certificate '$normalised' has no private key." }
        return $certificate
    }

    if ($Path) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
            throw "Certificate file '$Path' does not exist or is not a file."
        }
        $bytes = [System.IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Path).Path)
        $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]
        try {
            $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
                $bytes, $Password, $flags::EphemeralKeySet)
        }
        catch [System.Exception] {
            # Broadened from PlatformNotSupportedException: a wrong PFX password throws
            # CryptographicException on the EphemeralKeySet attempt too, so a narrow catch
            # would only delay the same error to the retry below.
            Write-Verbose 'Could not load with EphemeralKeySet - retrying with the default key set.'
            $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new(
                $bytes, $Password, $flags::DefaultKeySet)
        }
        if (-not $certificate.HasPrivateKey) { throw "Certificate '$Path' has no private key." }
        return $certificate
    }

    return $null
}

function ConvertTo-Base64Url {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][byte[]]$Bytes)
    return [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function New-ClientAssertion {
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'It only builds and signs a string. ShouldProcess would return false under -WhatIf, no assertion would be built and the token request that a dry run needs would fail.')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate,
        [Parameter(Mandatory)][string]$ClientId,
        [Parameter(Mandatory)][string]$TokenUri
    )

    $now = [System.DateTimeOffset]::UtcNow
    $header = [ordered]@{
        alg = 'RS256'
        typ = 'JWT'
        x5t = ConvertTo-Base64Url -Bytes $Certificate.GetCertHash()
    }
    $payload = [ordered]@{
        aud = $TokenUri
        iss = $ClientId
        sub = $ClientId
        jti = [guid]::NewGuid().ToString()
        # MSAL sets nbf = iat = now. Keeping the claim set identical to a reference client
        # rather than relying on our own judgment about clock-skew tolerance.
        nbf = $now.ToUnixTimeSeconds()
        iat = $now.ToUnixTimeSeconds()
        exp = $now.AddMinutes(10).ToUnixTimeSeconds()
    }

    $encodedHeader = ConvertTo-Base64Url -Bytes ([Text.Encoding]::UTF8.GetBytes(
        (ConvertTo-Json -InputObject $header -Compress)))
    $encodedPayload = ConvertTo-Base64Url -Bytes ([Text.Encoding]::UTF8.GetBytes(
        (ConvertTo-Json -InputObject $payload -Compress)))
    $signingInput = '{0}.{1}' -f $encodedHeader, $encodedPayload

    $privateKey = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($Certificate)
    if ($null -eq $privateKey) { throw 'Could not obtain the certificate private key for signing.' }

    $signature = $privateKey.SignData(
        [Text.Encoding]::UTF8.GetBytes($signingInput),
        [System.Security.Cryptography.HashAlgorithmName]::SHA256,
        [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)

    return '{0}.{1}' -f $signingInput, (ConvertTo-Base64Url -Bytes $signature)
}

function Get-GraphAccessToken {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    # Five-minute margin: a token that expires mid-import turns into a 401 on a POST, and a
    # POST that has already reached the service is not safe to blindly retry.
    if ($null -ne $script:AuthContext.Token -and
        $script:AuthContext.ExpiresOn -gt (Get-Date).AddMinutes(5)) {
        return $script:AuthContext.Token
    }

    $tokenUri = 'https://login.microsoftonline.com/{0}/oauth2/v2.0/token' -f $TenantId
    $body = @{
        client_id  = $ClientId
        scope      = 'https://graph.microsoft.com/.default'
        grant_type = 'client_credentials'
    }

    if ($null -ne $script:AuthContext.Certificate) {
        $body['client_assertion_type'] = 'urn:ietf:params:oauth:client-assertion-type:jwt-bearer'
        $body['client_assertion'] = New-ClientAssertion -Certificate $script:AuthContext.Certificate `
            -ClientId $ClientId -TokenUri $tokenUri
    }
    else {
        $body['client_secret'] = $ClientSecret
    }

    $response = Invoke-RestMethod -Uri $tokenUri -Method Post -Body $body `
        -ContentType 'application/x-www-form-urlencoded' -ErrorAction Stop

    $script:AuthContext.Token = $response.access_token
    $script:AuthContext.ExpiresOn = (Get-Date).AddSeconds([int]$response.expires_in)
    return $script:AuthContext.Token
}

function Invoke-GraphRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Uri,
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
                # Bytes, not the string the export passes: this script POSTs policy names, and
                # letting Invoke-RestMethod pick an encoding for a name containing a, a or o
                # produces mojibake in the target tenant. The charset is stated explicitly for
                # the same reason.
                $requestArgs['Body'] = [Text.Encoding]::UTF8.GetBytes($Body)
                $requestArgs['ContentType'] = 'application/json; charset=utf-8'
            }
            # Deliberately not comma-guarded, unlike Get-ExistingName's return: every endpoint
            # this script calls answers with a single object - a {"value": [...]} envelope on
            # GET, the created resource on POST - so 'return' has no collection to unroll here.
            # Guarding it would instead hand every caller a one-element array.
            return Invoke-RestMethod @requestArgs
        }
        catch [System.Exception] {
            $statusCode = 0
            $retryAfterSeconds = $null
            $retryAfterCapped = $false
            $detail = Get-GraphErrorDetail -ErrorRecord $PSItem

            $response = $PSItem.Exception.PSObject.Properties['Response']
            if ($null -ne $response -and $null -ne $response.Value) {
                $statusCode = [int]$response.Value.StatusCode
                $retryHeader = $response.Value.Headers.RetryAfter
                if ($null -ne $retryHeader) {
                    $headerSeconds = $null
                    if ($null -ne $retryHeader.Delta) {
                        $headerSeconds = $retryHeader.Delta.TotalSeconds
                    }
                    elseif ($null -ne $retryHeader.Date) {
                        $headerSeconds = ([datetimeoffset]$retryHeader.Date - [datetimeoffset]::UtcNow).TotalSeconds
                    }
                    if ($null -ne $headerSeconds) {
                        # Capped before the [int] cast: an absurd value would overflow it and throw
                        # from inside this catch block.
                        $retryAfterCapped = $headerSeconds -gt 300
                        $retryAfterSeconds = [int][math]::Min($headerSeconds, 300)
                    }
                }
            }

            if ($statusCode -eq 401) {
                # One refresh covers a genuinely stale token. A second 401 is global - either the
                # token is rejected outright or the tenant has no active Intune licence.
                if (-not $tokenRefreshed) {
                    $tokenRefreshed = $true
                    # Both fields, not just the token. The export nulls a single $script:TokenCache;
                    # here the cache is two fields, and Get-GraphAccessToken returns early on
                    # ExpiresOn alone - clearing only the token would hand the same rejected token
                    # straight back and turn a renewable 401 into a fatal one.
                    $script:AuthContext.Token = $null
                    $script:AuthContext.ExpiresOn = [datetime]::MinValue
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

            # Where this deliberately differs from the export, which retries 429/5xx/0 on
            # everything: a GET can be replayed freely and keeps that set. A POST cannot. A 5xx
            # or a dropped connection (status 0 - network error, timeout) can happen AFTER the
            # service has already created the policy, so replaying it creates a second copy and
            # there is no rollback. 429 is the one status that is safe on a POST: the request
            # was rejected before it was processed. Everything else on a POST is thrown to the
            # caller and becomes a 'failed' row carrying Graph's own message.
            $retryable = ($Method -eq 'Get') ? @(429, 500, 502, 503, 504, 0) : @(429)
            if ($statusCode -notin $retryable -or $attempt -ge $MaxAttempt) { throw }

            # Retry-After wins over backoff: Graph knows the actual throttle window, we don't.
            $delay = $retryAfterSeconds ?? [int][math]::Min([math]::Pow(2, $attempt), 60)
            if ($retryAfterCapped) { Write-Warning 'Retry-After exceeds 300s - waiting 300s instead.' }
            Write-Warning ('Graph {0} on attempt {1}/{2}, waiting {3}s: {4}' -f $statusCode, $attempt, $MaxAttempt, $delay, $Uri)
            Start-Sleep -Seconds ([math]::Max($delay, 1))
        }
    }
}

function ConvertTo-AnnotationFreeObject {
    <#
        Graph annotates every $expand'd navigation property with '<name>@odata.context' - a
        receipt describing where the response came from. The annotation travels into the
        sidecar, and posting one back is rejected outright: in a request body OData allows
        exactly one annotation on a navigation link, '@odata.bind', so anything else fails
        model validation before the payload itself is looked at.

        $script:CommonRemove could not catch these. It holds two hard-coded top-level
        spellings, and the drop loop only ever compares it against top-level keys - while the
        copy that broke the compliance import sat one level down, inside each
        scheduledActionsForRule entry.

        Measured over one 20-file export: 1227 '@odata.type' keys, which MUST survive (they
        select the derived type and sit in four areas' Require list) and exactly two
        '@odata.context' keys, which must not. Hence keep-the-type, drop-the-rest rather than
        a list of known annotation names - a list would miss the next $expand the same way.
    #>
    [CmdletBinding()]
    # All three, or PSUseOutputTypeCorrectly flags the comma-guarded array return: the
    # dictionary branch gives a Hashtable, the collection branch an Object[], and a scalar
    # comes back as whatever it already was.
    [OutputType([hashtable], [object[]], [object])]
    param([Parameter(Mandatory)][AllowNull()]$InputObject)

    if ($null -eq $InputObject) { return $null }
    # Strings are IEnumerable - must be handled before the collection branch.
    if ($InputObject -is [string]) { return $InputObject }

    if ($InputObject -is [System.Collections.IDictionary]) {
        $clean = @{}
        foreach ($key in $InputObject.Keys) {
            if ($key -like '*@odata.*' -and $key -notlike '*@odata.type') { continue }
            $clean[$key] = ConvertTo-AnnotationFreeObject -InputObject $InputObject[$key]
        }
        return $clean
    }

    if ($InputObject -is [System.Collections.IEnumerable]) {
        $list = @(foreach ($element in $InputObject) { ConvertTo-AnnotationFreeObject -InputObject $element })
        # Comma guard, same reason as Get-ExistingName: a one-element array returned bare comes
        # back as the element itself, and a settings array of one would stop being an array.
        return , $list
    }

    return $InputObject
}

function ConvertTo-ScriptBinary {
    # Base64 has no whitespace and a length divisible by four; a script practically never
    # looks like that, so such a value is taken to be encoded already.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) { return $Text }
    if ($Text.Length % 4 -eq 0 -and $Text -cmatch '^[A-Za-z0-9+/]+={0,2}$') { return $Text }
    return [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Text))
}

function ConvertTo-CreationBody {
    <#
        Turns a sidecar into something Graph will accept: drops the OData annotations that
        a request body may not carry, strips the service-owned properties, flattens the
        legacy double-wrapped settings array, and either injects the compliance scheduled
        action Graph insists on or clears the source tenant's ids off the one already there.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][hashtable]$Sidecar,
        [Parameter(Mandatory)][hashtable]$Definition,
        [Parameter(Mandatory)][string]$AreaName
    )

    # Annotations first: they are meaningless in a request body and one of them is a hard
    # rejection. See ConvertTo-AnnotationFreeObject.
    $Sidecar = ConvertTo-AnnotationFreeObject -InputObject $Sidecar

    $body = @{}
    $drop = @($script:CommonRemove) + @($Definition.Remove)
    foreach ($key in $Sidecar.Keys) {
        if ($key -in $drop) { continue }
        $body[$key] = $Sidecar[$key]
    }

    # The export writes script bodies as decoded text (Expand-ScriptContent); Graph takes them
    # as Binary, so they are encoded back here. A BOM survives as U+FEFF and comes out as the
    # same three bytes.
    if ($Definition.Resource -in $script:ScriptResources) {
        foreach ($property in 'detectionScriptContent', 'remediationScriptContent', 'scriptContent') {
            if ($body.ContainsKey($property) -and $body[$property] -is [string]) {
                $body[$property] = ConvertTo-ScriptBinary -Text $body[$property]
            }
        }
    }

    # Exports before v1.11.0 wrote 'settings' as [[{...}]] - the call site wrapped an
    # already comma-guarded collection a second time. Posting that creates a policy with no
    # settings at all. Detection is shape-based so the script keeps working once the export
    # is fixed: a genuine settings array holds objects, never a nested collection.
    if ($body.ContainsKey('settings') -and $null -ne $body['settings']) {
        $settings = @($body['settings'])
        if ($settings.Count -eq 1 -and $settings[0] -is [System.Collections.IList]) {
            Write-Verbose ('{0}: flattened a double-wrapped settings array.' -f $AreaName)
            $body['settings'] = @($settings[0])
        }
    }

    # Graph refuses to create a compliance policy without at least one scheduled action.
    # scheduledActionsForRule is a navigation property, so a plain collection GET omits it;
    # the export asks for it with $expand and a current sidecar therefore has it. Sidecars
    # from before that was added, and any run where the expanded query failed and the export
    # fell back to a flat one, do not - and those are the ones this fills in. A block action
    # with no grace period is the least surprising default, but it is still a decision the
    # script is making on the operator's behalf.
    # An empty array or null counts as absent: it fails the POST the same way.
    if ($Definition.Resource -eq 'deviceManagement/deviceCompliancePolicies' -and
        (-not $body.ContainsKey('scheduledActionsForRule') -or
         $null -eq $body['scheduledActionsForRule'] -or
         @($body['scheduledActionsForRule']).Count -eq 0)) {
        Write-Warning ('Compliance policy "{0}": no scheduled actions in the sidecar - creating with block after 0 hours. Review the grace period in the portal, and see "Known limitations" in README.md.' -f $body['displayName'])
        $body['scheduledActionsForRule'] = @(
            @{
                ruleName = 'PasswordRequired'
                scheduledActionConfigurations = @(
                    @{ actionType = 'block'; gracePeriodHours = 0; notificationTemplateId = '' }
                )
            }
        )
    }

    # Template-bound policies are validated against the TARGET tenant's revision of the
    # template, and one setting reference it does not recognise fails the whole POST. Say so
    # before the request rather than leaving it as a 400 afterwards. $body is a hashtable here,
    # not a Graph object, so this is ContainsKey - Get-ObjectProperty is for PSCustomObject.
    if ($Definition.Resource -eq 'deviceManagement/configurationPolicies' -and
        $body.ContainsKey('templateReference') -and
        $body['templateReference'] -is [System.Collections.IDictionary] -and
        $body['templateReference'].ContainsKey('templateFamily') -and
        [string]$body['templateReference']['templateFamily'] -ne 'none') {
        Write-Warning ('Settings Catalog policy "{0}" is bound to template family "{1}" - the target tenant validates every setting against its own revision of that template, and one unrecognised reference rejects the whole policy. See "Known limitations" in README.md.' -f
            $body['name'], [string]$body['templateReference']['templateFamily'])
    }

    # The other half of the same problem: a current sidecar HAS scheduledActionsForRule, and it
    # carries the source tenant's rule id - identical to the source policy id - plus one id per
    # action configuration. Stripped here rather than in $script:CommonRemove, which is
    # top-level only, and deliberately NOT recursively for every area: Settings Catalog
    # settings legitimately carry id "0", "1", ... and those imports work today.
    if ($Definition.Resource -eq 'deviceManagement/deviceCompliancePolicies' -and
        $body.ContainsKey('scheduledActionsForRule')) {
        foreach ($rule in @($body['scheduledActionsForRule'])) {
            if ($rule -isnot [System.Collections.IDictionary]) { continue }
            $rule.Remove('id')
            if (-not $rule.ContainsKey('scheduledActionConfigurations')) { continue }
            foreach ($action in @($rule['scheduledActionConfigurations'])) {
                if ($action -isnot [System.Collections.IDictionary]) { continue }
                $action.Remove('id')
                # A notification template lives in the SOURCE tenant; its id means nothing here.
                $templateId = $action.ContainsKey('notificationTemplateId') ? [string]$action['notificationTemplateId'] : ''
                if (-not [string]::IsNullOrWhiteSpace($templateId) -and $templateId -ne [guid]::Empty.ToString()) {
                    Write-Warning ('Compliance policy "{0}": notification template {1} belongs to the source tenant and was cleared - no notification will be sent until one is chosen in the portal.' -f $body['displayName'], $templateId)
                    $action['notificationTemplateId'] = ''
                }
            }
        }
    }

    return $body
}

function Test-SecretPlaceholder {
    # The export cannot carry a secret: an encrypted OMA-URI value or a Wi-Fi/VPN secret comes
    # back masked, null or as a reference to a store in the SOURCE tenant. Posting it either
    # fails or creates a profile with a placeholder in place of the secret.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()]$InputObject)

    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) {
            if ([string]$key -eq 'secretReferenceValueId' -and -not [string]::IsNullOrWhiteSpace([string]$InputObject[$key])) { return $true }
            if ([string]$key -eq 'isEncrypted' -and $InputObject[$key] -eq $true) { return $true }
            if (Test-SecretPlaceholder -InputObject $InputObject[$key]) { return $true }
        }
    }
    elseif ($InputObject -is [System.Collections.IList]) {
        foreach ($item in $InputObject) {
            if (Test-SecretPlaceholder -InputObject $item) { return $true }
        }
    }
    return $false
}

function Test-ManagedInstaller {
    # A managed installer policy (Endpoint security > App Control for Business > Managed
    # installer) is a deviceHealthScript whose deviceHealthScriptType is managedInstallerScript.
    # Intune supplies its script, so the export leaves detectionScriptContent and
    # remediationScriptContent null; its one setting is detectionScriptParameters (Enabled).
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][hashtable]$Body,
        [Parameter(Mandatory)][hashtable]$Definition
    )
    return ($Definition.Resource -eq 'deviceManagement/deviceHealthScripts' -and
        $Body.ContainsKey('deviceHealthScriptType') -and
        [string]$Body['deviceHealthScriptType'] -eq 'managedInstallerScript')
}

function Test-CreationBody {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][hashtable]$Body,
        [Parameter(Mandatory)][hashtable]$Definition
    )

    # A managed installer policy has no script content to require; null or absent, both are
    # what the export writes for it. Everything else in Require still applies.
    $required = @($Definition.Require)
    if (Test-ManagedInstaller -Body $Body -Definition $Definition) {
        $required = @($required | Where-Object { $PSItem -notin @('detectionScriptContent', 'remediationScriptContent') })
    }

    foreach ($property in $required) {
        if (-not $Body.ContainsKey($property)) { return ('missing required property "{0}"' -f $property) }
        $value = $Body[$property]
        if ($null -eq $value) { return ('required property "{0}" is null' -f $property) }
        if ($value -is [string] -and [string]::IsNullOrWhiteSpace($value)) {
            return ('required property "{0}" is empty' -f $property)
        }
        # An empty 'settings' array would create a Settings Catalog policy with no settings (201).
        if ($value -is [System.Collections.IList] -and $value.Count -eq 0) {
            return ('required property "{0}" is empty' -f $property)
        }
    }
    if ($Definition.Resource -eq 'deviceManagement/deviceConfigurations' -and (Test-SecretPlaceholder -InputObject $Body)) {
        return 'contains an encrypted value or a secret reference (isEncrypted / secretReferenceValueId) that the export cannot carry - create this profile in the portal'
    }
    return ''
}

function Read-ImportPlanFile {
    # One candidate plan. Returns the rejection reason, or '' with the planned keys filled in.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$TenantId
    )

    $keys = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    try {
        $plan = Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json
    }
    catch [System.Exception] {
        return @{ Reason = ('is not readable JSON ({0})' -f $PSItem.Exception.Message); Keys = $keys }
    }
    if ($null -eq $plan -or $plan -isnot [pscustomobject]) {
        return @{ Reason = 'is not an import report'; Keys = $keys }
    }
    if (-not (Get-ObjectProperty -InputObject $plan -Name 'whatIf')) {
        return @{ Reason = 'is not a -WhatIf report (whatIf is not true)'; Keys = $keys }
    }
    # Reports before schemaVersion 2 carry no content hash, so they cannot bind a run to a file.
    if ([int](Get-ObjectProperty -InputObject $plan -Name 'schemaVersion') -lt 2) {
        return @{ Reason = 'has schemaVersion below 2 and carries no file hashes - run -WhatIf again'; Keys = $keys }
    }
    $plannedTenant = [string](Get-ObjectProperty -InputObject $plan -Name 'targetTenantId')
    if ($plannedTenant -ne $TenantId) {
        return @{ Reason = ('was planned against tenant {0}, this token is for {1}' -f $plannedTenant, $TenantId); Keys = $keys }
    }
    foreach ($row in @(Get-ObjectProperty -InputObject $plan -Name 'results')) {
        if ($null -eq $row -or [string](Get-ObjectProperty -InputObject $row -Name 'status') -ne 'whatif') { continue }
        $hash = [string](Get-ObjectProperty -InputObject $row -Name 'sha256')
        if ([string]::IsNullOrWhiteSpace($hash)) { continue }
        [void]$keys.Add(('{0}|{1}|{2}' -f (Get-ObjectProperty -InputObject $row -Name 'area'), (Get-ObjectProperty -InputObject $row -Name 'file'), $hash))
    }
    return @{ Reason = ''; Keys = $keys }
}

function Resolve-ImportPlan {
    # A file is used or rejected with the reason. A folder yields its newest _importreport_ that
    # qualifies (ordinal on the name, which is a timestamp); one that does not is skipped, and
    # if none qualifies the run stops. Called before the confirmation prompt and before the
    # report file is reserved, so a bad plan leaves nothing behind.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$TenantId
    )

    $item = Get-Item -LiteralPath $Path
    if (-not $item.PSIsContainer) {
        $result = Read-ImportPlanFile -Path $item.FullName -TenantId $TenantId
        if ($result.Reason) { throw ('"{0}" {1}. Nothing was created.' -f $item.FullName, $result.Reason) }
        return @{ Path = $item.FullName; Keys = $result.Keys }
    }

    $candidates = [System.Collections.Generic.List[System.IO.FileInfo]]::new(
        [System.IO.FileInfo[]]@(Get-ChildItem -LiteralPath $item.FullName -File -Filter '_importreport_*.json'))
    $candidates.Sort([Comparison[System.IO.FileInfo]]{ param($x, $y) [string]::CompareOrdinal($y.Name, $x.Name) })
    $rejected = [System.Collections.Generic.List[string]]::new()
    foreach ($candidate in $candidates) {
        $result = Read-ImportPlanFile -Path $candidate.FullName -TenantId $TenantId
        if (-not $result.Reason) { return @{ Path = $candidate.FullName; Keys = $result.Keys } }
        $rejected.Add(('{0} {1}' -f $candidate.Name, $result.Reason))
    }
    throw ('No usable -WhatIf report in "{0}". Run -WhatIf first, then pass its report as -PlanPath. Nothing was created.{1}' -f
        $item.FullName, ($rejected.Count -gt 0 ? ([System.Environment]::NewLine + ($rejected -join [System.Environment]::NewLine)) : ''))
}

function Get-DisplayText {
    # Names come from the source tenant's export and are printed in the banner the operator
    # reads before typing YES. A control character - an ANSI escape - could redraw that line.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Text)
    return [regex]::Replace($Text, '\p{Cc}', '')
}

function Get-OrdinalSortedItem {
    # Sort-Object -Property Name follows the host's culture, so two machines can disagree on
    # the order of the same folder - and the order decides which of two same-named files wins.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowEmptyCollection()][object[]]$Item)
    $sorted = [System.Collections.Generic.List[object]]::new(@($Item))
    $sorted.Sort([Comparison[object]]{ param($x, $y) [string]::CompareOrdinal($x.Name, $y.Name) })
    return $sorted.ToArray()
}

function Get-SidecarFile {
    # One definition of "the files of an area", used by the banner count and by the loop. The
    # '._' files are AppleDouble resource forks that SMB and exFAT shares add next to every
    # real file; they are not JSON and would only show up as failed rows.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][string]$Path)
    $found = @(Get-ChildItem -LiteralPath $Path -File -Filter '*.json' | Where-Object { -not $PSItem.Name.StartsWith('._') })
    return Get-OrdinalSortedItem -Item $found
}

function Get-NameKey {
    # The duplicate check compares this, never the raw name. Trim and NFC make the check
    # stricter - a name typed on macOS in NFD, or with a stray space, now matches the tenant's
    # NFC one - so it can only report more duplicates, never fewer. The name that is POSTed is
    # not changed.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Name)
    return $Name.Trim().Normalize([System.Text.NormalizationForm]::FormC)
}

function Get-ExistingName {
    <#
        One call per area rather than one per file: a tenant has at most a few hundred
        policies per area, and the duplicate check is the only reason we read at all.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseOutputTypeCorrectly', '',
        Justification = 'False positive: the comma guard on the return wraps the HashSet in an Object[], which PowerShell unrolls on the way out, so the caller receives the HashSet.')]
    [OutputType([System.Collections.Generic.HashSet[string]])]
    param(
        [Parameter(Mandatory)][string]$Resource,
        [Parameter(Mandatory)][string]$NameProperty,
        # OData $filter expressions, each read as one more list, for objects that Graph leaves
        # out of the unfiltered one - see ExtraFilter on Remediation-Script. A failure in any of
        # the reads fails the whole name check, like a failure in the first.
        [string[]]$ExtraFilter = @()
    )

    $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $listUri = 'https://graph.microsoft.com/beta/{0}?$select=id,{1}' -f $Resource, $NameProperty
    $firstPages = @($listUri) + @($ExtraFilter | ForEach-Object { '{0}&$filter={1}' -f $listUri, [uri]::EscapeDataString($PSItem) })

    foreach ($uri in $firstPages) {
        while (-not [string]::IsNullOrWhiteSpace($uri)) {
            $page = Invoke-GraphRequest -Uri $uri

            # Probe the property itself rather than going through Get-ObjectProperty: an empty
            # 'value' array is unrolled to $null on the way out of that function, which would
            # make an empty area look like a single object and put the raw Graph envelope into
            # the name set. The inner null check covers a literal "value": null, where @($null)
            # would otherwise add one null element.
            $valueProperty = $page.PSObject.Properties['value']
            if ($null -ne $valueProperty -and $null -ne $valueProperty.Value) {
                foreach ($item in @($valueProperty.Value)) {
                    # A name is always a scalar string, so the unrolling caveat above does not apply.
                    $name = [string](Get-ObjectProperty -InputObject $item -Name $NameProperty)
                    if (-not [string]::IsNullOrWhiteSpace($name)) {
                        [void]$names.Add((Get-NameKey -Name $name))
                    }
                }
            }
            $uri = [string](Get-ObjectProperty -InputObject $page -Name '@odata.nextLink')
        }
    }

    # Comma guard: PowerShell enumerates a collection on the way out of a function, so a
    # bare return turns an empty set into $null and a one-item set into a bare string.
    # Both silently break the duplicate check - $null throws, a string does substring
    # matching, and an Object[] falls back to case-sensitive comparison.
    return , $names
}

function Get-AppField {
    # Source apps are hashtables (sidecars are read with -AsHashtable), target apps are
    # PSCustomObjects from Invoke-RestMethod. One StrictMode-safe accessor for both.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowNull()]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        return $InputObject.Contains($Name) ? $InputObject[$Name] : $null
    }
    return Get-ObjectProperty -InputObject $InputObject -Name $Name
}

function ConvertTo-AppKey {
    <#
        What identifies an app across a tenant move. The id does not: every tenant mints its
        own. bundleId (Apple), packageId and appIdentifier (Android) do, and they are kept as
        one set because which of them an app carries depends on its type. An Android Enterprise
        app configuration writes its own packageId as 'app:<package>' and the app does not, so
        the prefix is dropped on both sides. Apps that have none of the three - web links, some
        Microsoft 365 apps - fall back to their display name.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)]$App)

    $identifiers = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($field in 'bundleId', 'packageId', 'appIdentifier') {
        $value = [string](Get-AppField -InputObject $App -Name $field)
        if (-not [string]::IsNullOrWhiteSpace($value)) {
            [void]$identifiers.Add(($value.Trim() -replace '^app:', ''))
        }
    }
    $name = [string](Get-AppField -InputObject $App -Name 'displayName')
    return @{
        Id          = [string](Get-AppField -InputObject $App -Name 'id')
        Name        = $name
        NameKey     = Get-NameKey -Name $name
        # '#microsoft.graph.iosStoreApp' in both the sidecar and the response; compared without
        # the '#' so a hand-edited sidecar that drops it still matches.
        Type        = ([string](Get-AppField -InputObject $App -Name '@odata.type')) -replace '^#', ''
        Identifiers = $identifiers
    }
}

function Get-SourceAppIndex {
    <#
        Source tenant app id -> app identity, from the export's Application folder in the
        source directory. That area cannot itself be imported, but it is the only place the
        source tenant's app ids are tied to something portable - so it is read here whether or
        not -Area selected it. Missing folder: an empty index, and every app that is not an
        Android Enterprise one fails to map with a reason that says where to look.
    #>
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseOutputTypeCorrectly', '',
        Justification = 'Same comma guard as Get-ExistingName: the caller receives the Dictionary, not an Object[].')]
    [OutputType([System.Collections.Generic.Dictionary[string, hashtable]])]
    param([Parameter(Mandatory)][string]$SourceDirectory)

    $index = [System.Collections.Generic.Dictionary[string, hashtable]]::new([StringComparer]::OrdinalIgnoreCase)
    $folder = Join-Path -Path $SourceDirectory -ChildPath 'Application'
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) { return , $index }

    foreach ($file in @(Get-SidecarFile -Path $folder)) {
        try {
            $app = [System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes($file.FullName)).TrimStart([char]0xFEFF) |
                ConvertFrom-Json -AsHashtable -Depth 50 -DateKind String
        }
        catch [System.Exception] {
            Write-Warning ('Application/{0}: not readable JSON, not used for app mapping - {1}' -f $file.Name, $PSItem.Exception.Message)
            continue
        }
        if ($app -isnot [System.Collections.IDictionary]) { continue }
        $key = ConvertTo-AppKey -App $app
        if ([string]::IsNullOrWhiteSpace($key.Id)) { continue }
        $index[$key.Id] = $key
    }
    return , $index
}

function Get-TargetAppIndex {
    # Every app in the target tenant, read once per area. No $select: bundleId and packageId
    # are properties of the derived app types, not of mobileApp itself.
    [CmdletBinding()]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseOutputTypeCorrectly', '',
        Justification = 'Same comma guard as Get-ExistingName: the caller receives the List, not an Object[].')]
    [OutputType([System.Collections.Generic.List[hashtable]])]
    param()

    $apps = [System.Collections.Generic.List[hashtable]]::new()
    $uri = 'https://graph.microsoft.com/beta/deviceAppManagement/mobileApps'
    while (-not [string]::IsNullOrWhiteSpace($uri)) {
        $page = Invoke-GraphRequest -Uri $uri
        # Probed directly, not through Get-ObjectProperty - see Get-ExistingName.
        $valueProperty = $page.PSObject.Properties['value']
        if ($null -ne $valueProperty -and $null -ne $valueProperty.Value) {
            foreach ($item in @($valueProperty.Value)) { $apps.Add((ConvertTo-AppKey -App $item)) }
        }
        $uri = [string](Get-ObjectProperty -InputObject $page -Name '@odata.nextLink')
    }
    return , $apps
}

function Resolve-TargetedMobileApp {
    <#
        Translates a body's targetedMobileApps from source tenant ids to target tenant ids.
        Returns @{ Problem = ''; Ids = [string[]]; Summary = '' } - Problem set means do not post.

        A target app matches when it has the same @odata.type and shares an identifier
        (bundleId / packageId / appIdentifier) with the source app, or - for a source app with
        no identifier at all - the same display name. Exactly one must match. Two candidates
        (a VPP and a store copy of one bundle, two apps with one name) are reported, not
        guessed at, and so is a type change: an iosVppApp in the source is not silently
        replaced by an iosStoreApp in the target.

        Every app must resolve, or nothing is posted. A configuration that quietly lost one of
        its apps would configure less than the source did and still come back 201.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][hashtable]$Body,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.Dictionary[string, hashtable]]$SourceApp,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[hashtable]]$TargetApp
    )

    $sourceIds = @($Body['targetedMobileApps'] | ForEach-Object { [string]$PSItem } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($PSItem) })
    if ($sourceIds.Count -eq 0) {
        return @{ Problem = 'targetedMobileApps holds no app id'; Ids = [string[]]@(); Summary = '' }
    }
    $configPackage = ($Body.ContainsKey('packageId') ? [string]$Body['packageId'] : '').Trim() -replace '^app:', ''

    $mapped = [System.Collections.Generic.List[string]]::new()
    $notes = [System.Collections.Generic.List[string]]::new()
    $unresolved = [System.Collections.Generic.List[string]]::new()

    foreach ($sourceId in $sourceIds) {
        if ($SourceApp.ContainsKey($sourceId)) {
            $source = $SourceApp[$sourceId]
        }
        elseif ($configPackage -and $sourceIds.Count -eq 1) {
            # No Application sidecar for it, but an Android Enterprise configuration names its
            # app's package itself. Trusted only for a single targeted app - with several, the
            # package cannot be tied to one of them. The type is unknown, so it is not compared.
            $packageSet = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            [void]$packageSet.Add($configPackage)
            $source = @{ Id = $sourceId; Name = $configPackage; NameKey = ''; Type = ''; Identifiers = $packageSet }
        }
        else {
            $unresolved.Add(('{0} is not in the source folder''s Application area - copy the export''s Application folder next to this one' -f $sourceId))
            continue
        }

        $candidates = @($TargetApp | Where-Object { -not $source.Type -or $PSItem.Type -eq $source.Type })
        if ($source.Identifiers.Count -gt 0) {
            $how = 'by {0}' -f (@($source.Identifiers) -join '/')
            $hits = @($candidates | Where-Object { $PSItem.Identifiers.Overlaps($source.Identifiers) })
        }
        else {
            $how = 'by name'
            $hits = @($candidates | Where-Object { $PSItem.NameKey -eq $source.NameKey })
        }
        $label = '"{0}" ({1}{2})' -f $source.Name, ($source.Type ? $source.Type + ', ' : ''), $how

        if ($hits.Count -eq 0) {
            $unresolved.Add(('{0} has no match in the target tenant - add the app there first' -f $label))
            continue
        }
        if ($hits.Count -gt 1) {
            $unresolved.Add(('{0} matches {1} apps in the target tenant ({2}) - ambiguous' -f
                $label, $hits.Count, (@($hits | ForEach-Object { $PSItem.Id }) -join ', ')))
            continue
        }
        if (-not $mapped.Contains($hits[0].Id)) { $mapped.Add($hits[0].Id) }
        $notes.Add(('{0} {1} -> {2}' -f $label, $sourceId, $hits[0].Id))
    }

    if ($unresolved.Count -gt 0) {
        return @{ Problem = ('targeted app(s) could not be mapped to the target tenant: {0}' -f ($unresolved -join '; ')); Ids = [string[]]@(); Summary = '' }
    }
    return @{ Problem = ''; Ids = [string[]]$mapped.ToArray(); Summary = ('apps mapped: {0}' -f ($notes -join '; ')) }
}

#endregion Helpers

#region Area definitions

# Keyed by the export's area folder name. NameProperty differs: configurationPolicies and
# assignmentFilters call it 'name', everything else 'displayName'.
#
# Remove: properties the service owns. Some make Graph reject the request outright, the rest
# are silently ignored - either way they do not belong in a creation body.
# Require: without these the POST either fails or creates something useless.
#
# RequiredScope: the application permission Graph demands to CREATE this resource, read off
# each endpoint's own Create page - NOT derived from the export's read scopes by swapping
# Read for ReadWrite. Assignment-Filter is why: the export reads assignmentFilters with
# DeviceManagementServiceConfig.Read.All, but creating one needs
# DeviceManagementConfiguration.ReadWrite.All. Deriving it would have produced a preflight
# that passes and a POST that 403s.
# The three script areas moved from DeviceManagementConfiguration.* to
# DeviceManagementScripts.ReadWrite.All on 2025-07-31; older documentation says otherwise.
# Resources whose script bodies are Binary in Graph. See ConvertTo-ScriptBinary.
$script:ScriptResources = @(
    'deviceManagement/deviceHealthScripts'
    'deviceManagement/deviceManagementScripts'
    'deviceManagement/deviceShellScripts'
)

$script:AreaMap = [ordered]@{
    'Assignment-Filter' = @{
        Resource = 'deviceManagement/assignmentFilters'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementConfiguration.ReadWrite.All'
        Remove = @('payloads')
        Require = @('displayName', 'platform', 'rule')
    }
    'Settings-Catalog' = @{
        Resource = 'deviceManagement/configurationPolicies'
        NameProperty = 'name'
        RequiredScope = 'DeviceManagementConfiguration.ReadWrite.All'
        # settingDefinitions only exists in exports run with -IncludeSettingDefinitions; it is
        # documentation payload, not configuration.
        Remove = @('creationSource', 'settingCount', 'priorityMetaData', 'settingDefinitions', 'isAssigned')
        Require = @('name', 'platforms', 'technologies', 'settings')
    }
    'Device-Configuration-Templates' = @{
        Resource = 'deviceManagement/deviceConfigurations'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementConfiguration.ReadWrite.All'
        Remove = @('supportsScopeTags')
        Require = @('displayName', '@odata.type')
    }
    'Compliance-Policy' = @{
        Resource = 'deviceManagement/deviceCompliancePolicies'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementConfiguration.ReadWrite.All'
        Remove = @()
        Require = @('displayName', '@odata.type')
    }
    # Managed installer policies are deviceHealthScripts too, and Graph leaves them out of the
    # list unless it is filtered on their type. ExtraFilter adds that read to the duplicate
    # check, so one that already exists in the target is reported as a duplicate. They are not
    # created - see $script:ManagedInstallerNotCreated - and need no script content.
    'Remediation-Script' = @{
        Resource = 'deviceManagement/deviceHealthScripts'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementScripts.ReadWrite.All'
        Remove = @('isGlobalScript', 'highestAvailableVersion')
        Require = @('displayName', 'detectionScriptContent', 'remediationScriptContent')
        ExtraFilter = @("deviceHealthScriptType eq 'managedInstallerScript'")
    }
    'Platform-Script-Windows' = @{
        Resource = 'deviceManagement/deviceManagementScripts'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementScripts.ReadWrite.All'
        Remove = @()
        Require = @('displayName', 'scriptContent')
    }
    'Shell-Script-macOS' = @{
        Resource = 'deviceManagement/deviceShellScripts'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementScripts.ReadWrite.All'
        Remove = @()
        Require = @('displayName', 'scriptContent')
    }
    'Autopilot-Deployment-Profile' = @{
        Resource = 'deviceManagement/windowsAutopilotDeploymentProfiles'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementServiceConfig.ReadWrite.All'
        Remove = @()
        Require = @('displayName', '@odata.type')
    }
    'Windows-Feature-Update-Profile' = @{
        Resource = 'deviceManagement/windowsFeatureUpdateProfiles'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementConfiguration.ReadWrite.All'
        Remove = @('endOfSupportDate', 'deployableContentDisplayName')
        Require = @('displayName', 'featureUpdateVersion')
    }
    'Windows-Quality-Update-Profile' = @{
        Resource = 'deviceManagement/windowsQualityUpdateProfiles'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementConfiguration.ReadWrite.All'
        Remove = @('releaseDateTime', 'deployableContentDisplayName')
        Require = @('displayName')
    }
    # Quality update POLICIES - approval rules, hotpatch, Quick machine recovery - not the
    # expedite PROFILES above. The export writes them as 'Windows Quality Update Policy' from
    # 1.17.0 on. Graph caps approvalSettings at six entries; a policy without any is useless.
    'Windows-Quality-Update-Policy' = @{
        Resource = 'deviceManagement/windowsQualityUpdatePolicies'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementConfiguration.ReadWrite.All'
        Remove = @()
        Require = @('displayName', 'approvalSettings')
    }
    'Windows-Driver-Update-Profile' = @{
        Resource = 'deviceManagement/windowsDriverUpdateProfiles'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementConfiguration.ReadWrite.All'
        Remove = @('newUpdates', 'deviceReporting', 'inventorySyncStatus')
        Require = @('displayName', 'approvalType')
    }
    'App-Protection-Policy-iOS' = @{
        Resource = 'deviceAppManagement/iosManagedAppProtections'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementApps.ReadWrite.All'
        Remove = @('deployedAppCount', 'isAssigned', 'apps')
        Require = @('displayName')
    }
    'App-Protection-Policy-Android' = @{
        Resource = 'deviceAppManagement/androidManagedAppProtections'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementApps.ReadWrite.All'
        Remove = @('deployedAppCount', 'isAssigned', 'apps')
        Require = @('displayName')
    }
    'App-Configuration-Managed-Apps' = @{
        Resource = 'deviceAppManagement/targetedManagedAppConfigurations'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementApps.ReadWrite.All'
        Remove = @('deployedAppCount', 'isAssigned', 'apps')
        Require = @('displayName')
    }
    # Device-channel app configuration (iOS/iPadOS, Android Enterprise). Unlike the managed-apps
    # area above, the target apps are part of the body: targetedMobileApps holds the SOURCE
    # tenant's app ids, which mean nothing here. MapTargetedApps has them translated to the
    # target tenant's ids before the POST - see Resolve-TargetedMobileApp. A file whose apps
    # cannot all be found in the target is 'invalid', never posted with fewer apps.
    # appSupportsOemConfig is read-only on androidManagedStoreAppConfiguration.
    'App-Configuration-Managed-Devices' = @{
        Resource = 'deviceAppManagement/mobileAppConfigurations'
        NameProperty = 'displayName'
        RequiredScope = 'DeviceManagementApps.ReadWrite.All'
        Remove = @('appSupportsOemConfig')
        Require = @('displayName', '@odata.type', 'targetedMobileApps')
        MapTargetedApps = $true
    }
}

# Present in an export but not creatable from a single POST. Listed explicitly so the run
# reports them rather than leaving the operator wondering why a folder was ignored.
$script:UnsupportedAreas = [ordered]@{
    'Group-Policy-Configuration-ADMX'    = 'needs the container created first, then one definitionValue per setting'
    'Endpoint-Security-Intent'           = 'bound to a template ID that is not portable between tenants'
    'Enrollment-Configuration'           = 'largely tenant singletons that cannot be created, only edited'
    'Application'                        = 'needs content upload, not a JSON body'
}

# A managed installer policy sits in Remediation-Script, an importable area, but is not
# created. Whether Graph accepts a POST of one is not documented: the Create deviceHealthScript
# page lists managedInstallerScript among the values of deviceHealthScriptType, but that table is
# generated from the schema - it lists id and createdDateTime as required as well - and the page
# shows no example of the type. Intune's own documentation creates the policy only in the admin
# center. Not verified against a tenant either, so the script does not guess: the file gets an
# 'unsupported' row with this text, in a -WhatIf run and a real run alike.
$script:ManagedInstallerNotCreated = 'a managed installer policy is not created by this script - Graph does not document creating one and it has not been tested; create it in the portal: Endpoint security > App Control for Business > Managed installer > Create'

# Properties the service owns on every resource type.
# The two '@odata.context' entries are redundant since ConvertTo-AnnotationFreeObject took
# over annotation removal generally - they are left in place because they cost nothing and
# this list is what someone reads when looking for service-owned properties. The general
# rule lives in that function, not here: this list is compared against top-level keys only.
$script:CommonRemove = @(
    'id', 'createdDateTime', 'lastModifiedDateTime', 'version', 'assignments',
    '@odata.context', 'assignments@odata.context', 'roleScopeTagIds'
)

#endregion Area definitions

#region Main

if ($useCertificate) {
    $script:AuthContext.Certificate = Get-ClientCertificate -Thumbprint $CertificateThumbprint `
        -Path $CertificatePath -Password $CertificatePassword
    Write-Verbose ('Authenticating with certificate {0} (expires {1:yyyy-MM-dd})' -f
        $script:AuthContext.Certificate.Thumbprint, $script:AuthContext.Certificate.NotAfter)
}

$sourceDirectoryResolved = (Resolve-Path -LiteralPath $SourceDirectory).Path

$folders = @(Get-OrdinalSortedItem -Item @(Get-ChildItem -LiteralPath $sourceDirectoryResolved -Directory))
if ($folders.Count -eq 0) {
    throw ('No area sub-folders in "{0}". Copy the export''s area folders, not loose JSON files. If this is an export run folder from 1.12.0 or later, unpack <Tenant>_<stamp>_sidecars.zip first - the area folders live inside the archive.' -f $sourceDirectoryResolved)
}

# The '_' prefix is the export's convention for run-level files, and it is this script's
# convention for its own report. Skipping them keeps a second run from warning about the
# first run's _importreport_ and about the export's own _manifest_ / _changeset_ files.
$looseFiles = @(Get-ChildItem -LiteralPath $sourceDirectoryResolved -File -Filter '*.json' |
    Where-Object { -not $PSItem.Name.StartsWith('_') })
if ($looseFiles.Count -gt 0) {
    Write-Warning ('{0} JSON file(s) sit directly in the source root and were ignored - the area folder is what selects the endpoint.' -f $looseFiles.Count)
}

# Preflight: report which of the areas actually present in the source the token cannot
# create. Advisory only, never blocking - a 403 on the area is what really stops it, and
# that is handled in the loop below. Areas with no folder here are not worth a warning.
$claims = ConvertFrom-JwtPayload -Token (Get-GraphAccessToken)
# Filtered rather than the export's bare @(Get-ObjectProperty ...): an absent 'roles' claim
# comes back as $null, and @($null) is a one-element array, so an unfiltered count never
# reaches zero and the warning below would never fire.
$grantedRoles = @(Get-ObjectProperty -InputObject $claims -Name 'roles' |
    Where-Object { -not [string]::IsNullOrWhiteSpace([string]$PSItem) } |
    ForEach-Object { [string]$PSItem })
$tokenTenantId = [string](Get-ObjectProperty -InputObject $claims -Name 'tid')

Write-Verbose ('Target tenant  : {0}' -f $tokenTenantId)
Write-Verbose ('Token appid    : {0}' -f [string](Get-ObjectProperty -InputObject $claims -Name 'appid'))
Write-Verbose ('Token roles    : {0}' -f (($grantedRoles.Count -gt 0) ? ($grantedRoles -join ', ') : '<none>'))

if ($grantedRoles.Count -eq 0) {
    Write-Warning 'The token contains no "roles" claim. The app registration has no admin-consented APPLICATION permissions - delegated permissions are ignored by the client credentials flow.'
}

$areasPresent = @($folders |
    Where-Object { $script:AreaMap.Contains($PSItem.Name) } |
    ForEach-Object { [string]$PSItem.Name })

# Test-RoleSatisfied is the export's, written for Read scopes, and is correct here unchanged:
# its '.Read.' -> '.ReadWrite.' widening cannot match inside a '...ReadWrite.All' string
# (what follows '.Read' there is 'W', not '.'), so for a ReadWrite requirement it collapses
# to exact matching, which is what creating needs.
$blockedAreas = @($areasPresent | Where-Object {
    -not (Test-RoleSatisfied -GrantedRole $grantedRoles -RequiredRole $script:AreaMap[$PSItem].RequiredScope)
})

if ($TestPermissionOnly) {
    # Member enumeration over an empty collection throws under StrictMode Latest.
    Write-Output ([pscustomobject]@{
        TenantId      = $tokenTenantId
        GrantedRoles  = (@($grantedRoles | ForEach-Object { [string]$PSItem }) -join ', ')
        AreasPresent  = (@($areasPresent | ForEach-Object { [string]$PSItem }) -join ', ')
        BlockedAreas  = (@($blockedAreas | ForEach-Object { '{0} (needs {1})' -f $PSItem, $script:AreaMap[$PSItem].RequiredScope }) -join ', ')
        AllAreasReady = ($blockedAreas.Count -eq 0)
    })
    return
}

foreach ($blocked in $blockedAreas) {
    Write-Warning ('{0} will likely fail - token lacks {1}.' -f $blocked, $script:AreaMap[$blocked].RequiredScope)
}

# The export's manifest, if the source is an export run folder. It carries the tenant the
# data came FROM, which is the one thing that makes "these are not the same customer"
# visible, and it costs no Graph call.
$script:SourceTenantId = ''
$script:SourceTenantName = ''
$script:SourceRun = ''
$sourceManifest = @(Get-OrdinalSortedItem -Item @(Get-ChildItem -LiteralPath $sourceDirectoryResolved -File -Filter '_manifest_*.json'))
if ($sourceManifest.Count -gt 0) {
    try {
        $manifestData = Get-Content -LiteralPath $sourceManifest[-1].FullName -Raw -Encoding utf8 | ConvertFrom-Json
        $script:SourceTenantId = [string](Get-ObjectProperty -InputObject $manifestData -Name 'tenantId')
        $script:SourceTenantName = [string](Get-ObjectProperty -InputObject $manifestData -Name 'tenantName')
        # ConvertFrom-Json turns the export's yyyy-MM-ddTHH:mm:ss into a [datetime], and a bare
        # [string] cast on one of those renders it in the current culture - "08/20/2026" here,
        # "2026-08-20" on the next machine. Put it back into the export's own format.
        $sourceRunValue = Get-ObjectProperty -InputObject $manifestData -Name 'runTimestampLocal'
        $script:SourceRun = [string]$sourceRunValue
        if ($sourceRunValue -is [datetime]) { $script:SourceRun = $sourceRunValue.ToString('yyyy-MM-ddTHH:mm:ss') }
    }
    catch [System.Exception] {
        # An unreadable manifest costs the banner one line of context, nothing more.
        Write-Warning ('Could not read {0}: {1}' -f $sourceManifest[-1].Name, $PSItem.Exception.Message)
    }
}

# The plan this run is bound to, resolved before the banner, the prompt and the report
# reservation: a bad plan stops the run with nothing created and no empty report left behind.
# A -WhatIf run needs none; given one anyway, it shows what the plan would exclude.
$plannedKeys = $null
$planLabel = ''
if (-not $WhatIfPreference -or -not [string]::IsNullOrWhiteSpace($PlanPath)) {
    if ([string]::IsNullOrWhiteSpace($PlanPath)) {
        throw 'A real run needs -PlanPath: the _importreport_ of a -WhatIf run against this target. Nothing was created.'
    }
    $plan = Resolve-ImportPlan -Path $PlanPath -TenantId $tokenTenantId
    $plannedKeys = $plan.Keys
    $planLabel = '{0} ({1} file(s) planned)' -f $plan.Path, $plannedKeys.Count
}

# Every folder is classified once, here, and the banner and the loop below both read the
# result - two copies of the rule could drift apart, and the banner is what the operator reads
# before typing YES. The loop still walks every folder: it has to, to report the
# 'unsupported' and 'unknown-area' rows.
$folderClass = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
foreach ($folder in $folders) {
    $folderClass[$folder.Name] = if ($Area.Count -gt 0 -and $folder.Name -notin $Area) { 'not-selected' }
        elseif ($script:UnsupportedAreas.Contains($folder.Name)) { 'unsupported' }
        elseif (-not $script:AreaMap.Contains($folder.Name)) { 'unknown' }
        else { 'selected' }
}

# The banner describes what will actually be attempted: -Area, the unsupported list and
# unknown folder names all applied.
$selectedFolders = @($folders | Where-Object { $folderClass[$PSItem.Name] -eq 'selected' })
$selectedFileCount = @($selectedFolders | ForEach-Object { Get-SidecarFile -Path $PSItem.FullName }).Count
$sourceLabel = 'no export manifest'
if ($script:SourceTenantId -or $script:SourceRun) {
    $sourceLabel = 'export {0}, {1} / {2}' -f $script:SourceRun, (Get-DisplayText -Text $script:SourceTenantName), $script:SourceTenantId
}
$targetLabel = $tokenTenantId
if (-not [string]::IsNullOrWhiteSpace($script:TargetCustomerName)) {
    $targetLabel = '{0}  ({1})' -f (Get-DisplayText -Text $script:TargetCustomerName), $tokenTenantId
}

Write-Host ''
Write-Host ('Source : {0}' -f (Get-DisplayText -Text $sourceDirectoryResolved)) -ForegroundColor Cyan
Write-Host ('         ({0})' -f $sourceLabel)
Write-Host ('Target : {0}' -f $targetLabel) -ForegroundColor Yellow -NoNewline
Write-Host ($WhatIfPreference ? '   DRY RUN' : '   WRITE') -ForegroundColor ($WhatIfPreference ? 'Green' : 'Red')
Write-Host ('Areas  : {0} of {1} folder(s) selected, {2} file(s)' -f $selectedFolders.Count, $folders.Count, $selectedFileCount)
if ($planLabel) { Write-Host ('Plan   : {0}' -f $planLabel) }
Write-Host ''

# One gate for the whole run, not ConfirmImpact = 'High' - that asks once per object, and an
# operator clicking through eighteen prompts has stopped reading by the third. Asked only
# when something will actually be written. With nobody at the keyboard (redirected stdin, a
# service, a Function host) the run refuses rather than writes: an unattended write has to
# be asked for with -Force, never inferred from the absence of a console.
$sessionIsInteractive = [Environment]::UserInteractive -and -not [System.Console]::IsInputRedirected
if (-not $WhatIfPreference -and -not $Force) {
    if (-not $sessionIsInteractive) {
        throw 'Non-interactive session and no -Force - refusing to write without confirmation. Nothing was created.'
    }
    $answer = Read-Host 'Create the above in the TARGET tenant? Type YES to continue'
    if ($answer -cne 'YES') { throw 'Aborted at the confirmation prompt. Nothing was created.' }
}

$results = [System.Collections.Generic.List[pscustomobject]]::new()

function Add-Result {
    # CreatedId is its own field rather than being stuffed into Detail: Detail carries the
    # reason a row ended up with the status it has, and for a failure that reason is Graph's
    # own message. One column cannot be both.
    param(
        [string]$AreaName, [string]$File, [string]$Name, [string]$Status,
        [string]$Detail, [string]$CreatedId = '', [string]$Sha256 = ''
    )
    # Graph's own message goes in verbatim and can be a whole JSON document quoting the body.
    if ($Detail.Length -gt 2000) { $Detail = $Detail.Substring(0, 2000) + ' ... [truncated]' }
    $results.Add([pscustomobject][ordered]@{
        Area = $AreaName; File = $File; Name = $Name
        Status = $Status; Detail = $Detail; CreatedId = $CreatedId; Sha256 = $Sha256
    })
}

# One instant, three representations: UTC for the record, local for the file name, offset so
# the two can be reconciled. Same convention as the export's manifest.
$runLocal = Get-Date
$runUtc = $runLocal.ToUniversalTime()
$fileStamp = $runLocal.ToString('yyyy-MM-dd_HHmmss')

# Reserved here - after the confirmation prompt, before the first POST. CreateNew fails if
# the file exists, so two runs can never overwrite each other's record of what they created,
# and an unwritable report directory stops the run while nothing has been created yet.
$reportRoot = [string]::IsNullOrWhiteSpace($ReportDirectory) ? $sourceDirectoryResolved : (Resolve-Path -LiteralPath $ReportDirectory).Path
$reportPath = Join-Path -Path $reportRoot -ChildPath ('_importreport_{0}.json' -f $fileStamp)
try {
    [System.IO.File]::Open($reportPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write).Dispose()
}
catch [System.Exception] {
    throw ('Cannot create the import report "{0}" - nothing was created. {1}' -f $reportPath, $PSItem.Exception.Message)
}
# The report names the target tenant and every policy created there: owner only, not the umask's 644.
if (-not $IsWindows) { [System.IO.File]::SetUnixFileMode($reportPath, 'UserRead, UserWrite') }

$authAbortMessage = 'Aborting: {0}{1}If the message names no specific scope, this is not a permission problem - verify that the tenant has an active Intune licence.'

$runComplete = $false
# Overwritten by the catch below and cleared on completion. A Ctrl+C stops the pipeline
# without running any catch, so this is what an interrupted run's report says.
$abortReason = 'interrupted - stopped without an exception (Ctrl+C or host shutdown)'

# The report is the only record of what was created, and there is no rollback - so it is
# written in 'finally', not after the loop. The case that needs it most is the one that never
# reaches the end: a global 401 halfway through leaves objects in the target tenant that
# exist nowhere else in writing.
try {
    foreach ($folder in $folders) {
        $areaName = $folder.Name

        if ($folderClass[$areaName] -eq 'not-selected') {
            Write-Verbose ('{0}: not selected by -Area, skipping.' -f $areaName)
            continue
        }

        if ($folderClass[$areaName] -eq 'unsupported') {
            Write-Warning ('{0}: not supported - {1}.' -f $areaName, $script:UnsupportedAreas[$areaName])
            Add-Result -AreaName $areaName -File '' -Name '' -Status 'unsupported' -Detail $script:UnsupportedAreas[$areaName]
            continue
        }

        if ($folderClass[$areaName] -eq 'unknown') {
            Write-Warning ('{0}: unknown area folder, skipping. Expected one of: {1}' -f $areaName, ($script:AreaMap.Keys -join ', '))
            Add-Result -AreaName $areaName -File '' -Name '' -Status 'unknown-area' -Detail 'folder name does not match a known export area'
            continue
        }

        $definition = $script:AreaMap[$areaName]
        $files = @(Get-SidecarFile -Path $folder.FullName)
        if ($files.Count -eq 0) {
            Write-Verbose ('{0}: no JSON files.' -f $areaName)
            continue
        }

        Write-Verbose ('{0}: {1} file(s) -> {2}' -f $areaName, $files.Count, $definition.Resource)
        try {
            $extraFilter = $definition.ContainsKey('ExtraFilter') ? @($definition.ExtraFilter) : @()
            $existing = Get-ExistingName -Resource $definition.Resource -NameProperty $definition.NameProperty -ExtraFilter $extraFilter
        }
        catch [GraphAuthenticationException] {
            # Global: the token itself is not accepted. Nothing else will work either, so the
            # run ends here and 'finally' writes what was created up to this point.
            throw ($authAbortMessage -f $PSItem.Exception.Message, [System.Environment]::NewLine)
        }
        catch [GraphAuthorizationException] {
            # Local: this resource needs a scope the token lacks. One row for the area, not one
            # per file - every file in it would fail for the identical reason.
            Write-Warning ('{0}: skipped - {1}' -f $areaName, $PSItem.Exception.Message)
            Add-Result -AreaName $areaName -File '' -Name '' -Status 'blocked' -Detail $PSItem.Exception.Message
            continue
        }
        catch [System.Exception] {
            # Anything else - a 400, an exhausted 5xx retry. Without the names there is no
            # duplicate check, so nothing is posted in this area; the next area still runs.
            $message = Get-GraphErrorDetail -ErrorRecord $PSItem
            Write-Warning ('{0}: skipped - could not read the existing names: {1}' -f $areaName, $message)
            Add-Result -AreaName $areaName -File '' -Name '' -Status 'failed' -Detail ('could not read existing names: {0}' -f $message)
            continue
        }

        # Areas whose body names apps by id: both tenants' apps are read once for the area, and
        # each file's ids are translated before it is posted. Same three outcomes as the name
        # read above - without the target's apps nothing in this area can be mapped, so nothing
        # in it is posted.
        $sourceApps = $null
        $targetApps = $null
        if ($definition.ContainsKey('MapTargetedApps') -and $definition.MapTargetedApps) {
            $sourceApps = Get-SourceAppIndex -SourceDirectory $sourceDirectoryResolved
            try {
                $targetApps = Get-TargetAppIndex
            }
            catch [GraphAuthenticationException] {
                throw ($authAbortMessage -f $PSItem.Exception.Message, [System.Environment]::NewLine)
            }
            catch [GraphAuthorizationException] {
                Write-Warning ('{0}: skipped - {1}' -f $areaName, $PSItem.Exception.Message)
                Add-Result -AreaName $areaName -File '' -Name '' -Status 'blocked' -Detail $PSItem.Exception.Message
                continue
            }
            catch [System.Exception] {
                $message = Get-GraphErrorDetail -ErrorRecord $PSItem
                Write-Warning ('{0}: skipped - could not read the target tenant''s apps: {1}' -f $areaName, $message)
                Add-Result -AreaName $areaName -File '' -Name '' -Status 'failed' -Detail ('could not read the target tenant''s apps: {0}' -f $message)
                continue
            }
            Write-Verbose ('{0}: {1} app(s) in the source Application folder, {2} in the target tenant.' -f
                $areaName, $sourceApps.Count, $targetApps.Count)
        }

        $targetUri = 'https://graph.microsoft.com/beta/{0}' -f $definition.Resource

        foreach ($file in $files) {
            $displayName = ''
            $nameKey = ''
            $fileHash = ''
            $pendingRow = $null
            try {
                # Read once: the hash that is compared with the plan and the bytes that are parsed
                # and posted are the same bytes, so the file cannot change in between.
                $fileBytes = [System.IO.File]::ReadAllBytes($file.FullName)
                $fileHash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($fileBytes))
                # -DateKind String (7.5+): a date-looking string stays the string it was. The default
                # turns "2026-01-01T00:00:00+05:00" into a [datetime] that serialises back in the
                # host's time zone, so the body would depend on where the script runs.
                $sidecar = [System.Text.Encoding]::UTF8.GetString($fileBytes).TrimStart([char]0xFEFF) |
                    ConvertFrom-Json -AsHashtable -Depth 50 -DateKind String

                $body = ConvertTo-CreationBody -Sidecar $sidecar -Definition $definition -AreaName $areaName
                $displayName = $body.ContainsKey($definition.NameProperty) ? [string]$body[$definition.NameProperty] : ''
                $nameKey = Get-NameKey -Name $displayName

                $problem = Test-CreationBody -Body $body -Definition $definition
                if ($problem) {
                    Write-Warning ('{0}: skipped - {1}.' -f $file.Name, $problem)
                    Add-Result -AreaName $areaName -File $file.Name -Name $displayName -Status 'invalid' -Detail $problem -Sha256 $fileHash
                    continue
                }

                # The row's detail names the mapping, so the report says which target app each
                # source app became - in the plan and again in the real run, which maps afresh.
                $rowDetail = $definition.Resource
                if ($null -ne $targetApps) {
                    $mapping = Resolve-TargetedMobileApp -Body $body -SourceApp $sourceApps -TargetApp $targetApps
                    if ($mapping.Problem) {
                        Write-Warning ('{0}: skipped - {1}.' -f $file.Name, $mapping.Problem)
                        Add-Result -AreaName $areaName -File $file.Name -Name $displayName -Status 'invalid' -Detail $mapping.Problem -Sha256 $fileHash
                        continue
                    }
                    $body['targetedMobileApps'] = $mapping.Ids
                    $rowDetail = '{0}; {1}' -f $definition.Resource, $mapping.Summary
                    Write-Verbose ('{0}: "{1}" {2}' -f $areaName, $displayName, $mapping.Summary)
                }

                if ($existing.Contains($nameKey)) {
                    Write-Verbose ('{0}: "{1}" already exists in the tenant, skipping.' -f $areaName, $displayName)
                    Add-Result -AreaName $areaName -File $file.Name -Name $displayName -Status 'duplicate' -Detail 'a policy with this name already exists' -Sha256 $fileHash
                    continue
                }

                # After the duplicate check, so one that already exists in the target says so, and
                # before the plan check, so a real run reports it the way its -WhatIf run did.
                if (Test-ManagedInstaller -Body $body -Definition $definition) {
                    Write-Warning ('{0}: skipped - {1}.' -f $file.Name, $script:ManagedInstallerNotCreated)
                    Add-Result -AreaName $areaName -File $file.Name -Name $displayName -Status 'unsupported' `
                        -Detail $script:ManagedInstallerNotCreated -Sha256 $fileHash
                    continue
                }

                # Bound to the plan: only a file the -WhatIf run listed as 'whatif', with the
                # same content, is created. Anything else is reported and left alone, and the
                # rest of the plan still runs.
                if ($null -ne $plannedKeys -and -not $plannedKeys.Contains(('{0}|{1}|{2}' -f $areaName, $file.Name, $fileHash))) {
                    Write-Warning ('{0}: not in the plan - not shown as whatif there, or changed since. Skipped.' -f $file.Name)
                    Add-Result -AreaName $areaName -File $file.Name -Name $displayName -Status 'not-in-plan' `
                        -Detail 'not shown as whatif in the plan, or changed since' -Sha256 $fileHash
                    continue
                }

                if (-not $PSCmdlet.ShouldProcess((Get-DisplayText -Text ('{0} "{1}"' -f $areaName, $displayName)), 'Create in tenant')) {
                    # Claimed in the dry run too, so a second file with the same name shows as
                    # 'duplicate' here exactly as it will in the real run.
                    [void]$existing.Add($nameKey)
                    Add-Result -AreaName $areaName -File $file.Name -Name $displayName -Status ($WhatIfPreference ? 'whatif' : 'declined') -Detail $rowDetail -Sha256 $fileHash
                    continue
                }

                $json = ConvertTo-Json -InputObject $body -Depth 50

                # Write-ahead: the row exists BEFORE the request leaves. A timeout, a 5xx or an
                # interrupted run can all follow a successful create, and this row is then the
                # only record that the object may exist. The name joins the local set now for the
                # same reason - a second file with this name must not be posted while the first
                # one's outcome is unknown.
                Add-Result -AreaName $areaName -File $file.Name -Name $displayName -Status 'indeterminate' `
                    -Detail 'POST sent, no response recorded' -Sha256 $fileHash
                $pendingRow = $results[$results.Count - 1]
                [void]$existing.Add($nameKey)

                $created = Invoke-GraphRequest -Uri $targetUri -Method 'POST' -Body $json
                $pendingRow.Status = 'created'
                $pendingRow.Detail = $rowDetail
                $pendingRow.CreatedId = [string](Get-ObjectProperty -InputObject $created -Name 'id')
                Write-Verbose ('{0}: created "{1}" ({2}).' -f $areaName, $displayName, $pendingRow.CreatedId)
                $pendingRow = $null
                # The export does not expand 'apps' for these areas, and 'apps' is removed from the
                # body above, so the policy exists but targets no app until someone sets it.
                if ('apps' -in $definition.Remove) {
                    Write-Warning ('{0}: "{1}" was created with no target apps - it protects or configures nothing until they are set in the portal.' -f $areaName, $displayName)
                }
            }
            catch [GraphAuthenticationException] {
                # 401 is rejected before processing - nothing was created, so the row goes.
                if ($null -ne $pendingRow) { [void]$results.Remove($pendingRow) }
                # Same global abort as above. Must be declared before the catch-all below, or
                # the untyped handler swallows it and the run limps on with a dead token.
                throw ($authAbortMessage -f $PSItem.Exception.Message, [System.Environment]::NewLine)
            }
            catch [GraphAuthorizationException] {
                if ($null -ne $pendingRow) { [void]$results.Remove($pendingRow) }
                # A 403 that only shows up on the POST: the duplicate read needs a Read scope,
                # creating needs ReadWrite, and an app can hold one without the other. The area
                # stops here and the run moves on. The blocked row names the file that was
                # refused, and every file left in the area gets a 'not-attempted' row: a 403
                # can also be about this one object, and files before it may already exist.
                $blockedMessage = $PSItem.Exception.Message
                Write-Warning ('{0}: skipped - {1}' -f $areaName, $blockedMessage)
                Add-Result -AreaName $areaName -File $file.Name -Name $displayName -Status 'blocked' `
                    -Detail $blockedMessage -Sha256 $fileHash
                foreach ($skippedFile in @($files | Select-Object -Skip ([array]::IndexOf($files, $file) + 1))) {
                    Add-Result -AreaName $areaName -File $skippedFile.Name -Name '' -Status 'not-attempted' `
                        -Detail 'an earlier file in this area was refused with 403'
                }
                break
            }
            catch {
                # One bad file must not abort the rest of the import; the summary is what the
                # operator acts on. Get-GraphErrorDetail rather than Exception.Message alone:
                # the bare message is "400 (Bad Request)" and says nothing about which property
                # Graph objected to.
                $message = Get-GraphErrorDetail -ErrorRecord $PSItem
                if ($null -eq $pendingRow) {
                    Write-Warning ('{0}: failed - {1}' -f $file.Name, $message)
                    Add-Result -AreaName $areaName -File $file.Name -Name $displayName -Status 'failed' -Detail $message -Sha256 $fileHash
                    continue
                }
                # A 4xx is the service refusing the body: nothing was created. Anything else - no
                # response, timeout, 5xx - can follow a successful create, so the row stays
                # indeterminate and the name stays taken. Check the portal before re-running.
                $response = $PSItem.Exception.PSObject.Properties['Response']
                $statusCode = ($null -ne $response -and $null -ne $response.Value) ? [int]$response.Value.StatusCode : 0
                # 408 is a request timeout, which can follow a processed request: not a refusal.
                if ($statusCode -ge 400 -and $statusCode -lt 500 -and $statusCode -ne 408) {
                    $pendingRow.Status = 'failed'
                    [void]$existing.Remove($nameKey)
                }
                $pendingRow.Detail = $message
                Write-Warning ('{0}: {1} - {2}' -f $file.Name, $pendingRow.Status, $message)
                $pendingRow = $null
            }
        }
    }
    # A misspelt -Area value matches no folder, the filter at the top of the loop skips every
    # folder there is, and the run ends with zero rows and nothing said about why. Name them.
    $folderNames = @($folders | ForEach-Object { [string]$PSItem.Name })
    foreach ($requestedArea in $Area) {
        if ($requestedArea -notin $folderNames) {
            Write-Warning ('-Area "{0}" matched no folder in "{1}". Folders present: {2}' -f
                $requestedArea, $sourceDirectoryResolved, ($folderNames -join ', '))
        }
    }

    $runComplete = $true
    $abortReason = ''
}
catch [System.Exception] {
    $abortReason = $PSItem.Exception.Message
    throw
}
finally {
    # Fixed key list rather than Group-Object: a status that did not occur has to read as 0,
    # not be missing. "no rows" and "did not happen" are different states, and both have to
    # be legible without interpreting the warning stream.
    # 'unknown-area' keeps the spelling the result rows have always used; the report key is
    # camelCase like every other field in the schema.
    $statusKeyByStatus = [ordered]@{
        'created'      = 'created'
        'duplicate'    = 'duplicate'
        'invalid'      = 'invalid'
        'failed'       = 'failed'
        'indeterminate' = 'indeterminate'
        'whatif'      = 'whatif'
        'declined'    = 'declined'
        'not-in-plan' = 'notInPlan'
        'unsupported'  = 'unsupported'
        'unknown-area' = 'unknownArea'
        'blocked'      = 'blocked'
        'not-attempted' = 'notAttempted'
    }
    $totals = [ordered]@{}
    foreach ($statusKey in $statusKeyByStatus.Values) { $totals[$statusKey] = 0 }
    foreach ($row in $results) {
        if ($statusKeyByStatus.Contains($row.Status)) { $totals[$statusKeyByStatus[$row.Status]]++ }
    }

    # Windows reports its own ids ("W. Europe Standard Time"); the export's convention is IANA.
    $reportTimeZone = [System.TimeZoneInfo]::Local.Id
    $ianaTimeZone = $null
    if ($IsWindows -and [System.TimeZoneInfo]::TryConvertWindowsIdToIanaId($reportTimeZone, [ref]$ianaTimeZone)) {
        $reportTimeZone = $ianaTimeZone
    }

    $report = [ordered]@{
        schemaVersion      = 2
        runTimestampUtc    = $runUtc.ToString('o')
        runTimestampLocal  = $runLocal.ToString('yyyy-MM-ddTHH:mm:ss')
        utcOffset          = [System.TimeZoneInfo]::Local.GetUtcOffset($runLocal).ToString()
        timeZone           = $reportTimeZone
        scriptVersion      = '1.6.1'
        whatIf             = [bool]$WhatIfPreference
        targetTenantId     = $tokenTenantId
        targetCustomerName = $script:TargetCustomerName
        sourceDirectory    = $sourceDirectoryResolved
        sourceTenantId     = $script:SourceTenantId
        sourceTenantName   = $script:SourceTenantName
        sourceRun          = $script:SourceRun
        areasSelected      = (@($Area | ForEach-Object { [string]$PSItem }) -join ', ')
        runComplete        = $runComplete
        abortReason        = $abortReason
        totals             = $totals
        results            = @($results | ForEach-Object {
            [ordered]@{
                area      = $PSItem.Area
                file      = $PSItem.File
                name      = $PSItem.Name
                status    = $PSItem.Status
                detail    = $PSItem.Detail
                createdId = $PSItem.CreatedId
                sha256    = $PSItem.Sha256
            }
        })
    }

    $reportJson = ConvertTo-Json -InputObject $report -Depth 6
    try {
        # Written on a -WhatIf run too. A dry run that produces a file you can read afterwards
        # is the point of the dry run; whatIf: true is what tells the two apart.
        Write-Utf8File -Path $reportPath -Content $reportJson
        Write-Verbose ('Report: {0}' -f $reportPath)
    }
    catch [System.Exception] {
        # Never let a failed report write replace the exception that caused the abort - and
        # never end a run that may have created something without a copy on disk either.
        $fallbackPath = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath (Split-Path -Path $reportPath -Leaf)
        Write-Warning ('Could not write the import report to "{0}": {1} - writing it to "{2}" instead.' -f
            $reportPath, $PSItem.Exception.Message, $fallbackPath)
        try {
            Write-Utf8File -Path $fallbackPath -Content $reportJson
            if (-not $IsWindows) { [System.IO.File]::SetUnixFileMode($fallbackPath, 'UserRead, UserWrite') }
        }
        catch [System.Exception] { Write-Warning ('Fallback report failed too: {0}' -f $PSItem.Exception.Message) }
    }
}

# $totals is the report's own count, built in 'finally'; only the statuses that occurred are listed.
$summary = @($totals.GetEnumerator() | Where-Object { $PSItem.Value -gt 0 } |
    ForEach-Object { '{0}={1}' -f $PSItem.Key, $PSItem.Value })

Write-Verbose ('Done. {0}' -f ($summary -join ', '))
Write-Output $results

#endregion Main