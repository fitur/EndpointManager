<#
.SYNOPSIS
    Read-only inventory of a Configuration Manager (MECM/SCCM) environment using the ConfigurationManager module.

.DESCRIPTION
    Exports selected inventory fields to CSV (semicolon-delimited, UTF-8 with BOM for Excel), an HTML
    report with a preview for each inventory section, and a ZIP. The default fields are chosen to support
    a move from ConfigMgr to Intune (application commands and detection, collection queries, client setting
    values, co-management state, primary users, PXE settings). Use -IncludeSensitiveData to also export
    raw XML, script bodies and other detailed text to separate files.

    Areas covered:
      01 Site infrastructure  - sites, versions/updates, site system roles, component/system status,
                                maintenance tasks, DP groups, content status, boundaries, boundary groups,
                                discovery methods, accounts, CMG and Azure services (cloud attach)
      02 Security (RBAC)      - administrative users, security roles, security scopes
      03 Devices              - device list, client versions, OS builds, active/inactive, co-managed
      04 Client settings      - all client settings, every setting type/value, and their deployments
      05 Collections          - collections, membership rules, maintenance windows, collection variables
      06 Applications         - apps, deployment types (install/uninstall, detection, requirements,
                                dependencies, supersedence), detection scripts saved to Raw\Scripts
      07 Deployments          - all deployments (apps, packages, TS, updates, baselines, policies)
      08 Packages             - packages and programs (command lines)
      09 OSD                  - task sequences (+ steps), boot images, OS images, upgrade packages, drivers
      10 Software updates     - SUGs, ADRs (+ raw rule XML), deployment packages, subscribed products/
                                classifications, sync status, servicing plans, third-party catalogs
      11 Compliance           - configuration items (+ settings and scripts), baselines, baseline deployments
      12 Endpoint Protection  - antimalware, firewall, exploit guard, all configuration policies
      13 BitLocker            - BitLocker management (MBAM) policies, per-volume protection status
      14 Co-management/cloud  - co-management policy and workloads, per-device co-management state
      15 Resource access      - Wi-Fi (SSID/auth only, no keys), VPN, certificate and other profiles
      16 Run Scripts          - scripts, approval state, bodies saved to Raw\Scripts
      17 Local admins         - traces of local admin/LAPS management in CIs, apps, programs, TS steps and
                                scripts, plus any hardware inventory classes for local group membership

    Queries the site without changing its settings. The ConfigMgr query limit is raised to 100000 for this
    PowerShell session and restored afterwards. Review reports before sharing: the default inventory contains
    customer-specific names, topology and command lines. Optional raw data can contain credentials.

.PARAMETER SiteCode
    Site code. Uses the current CMSite drive or the only existing CMSite drive if omitted.

.PARAMETER ProviderMachineName
    SMS Provider server. When omitted, uses the provider from the active CMSite connection. When supplied,
    the connected provider must match. Specify it with -SiteCode to create a temporary CMSite drive.

.PARAMETER OutputPath
    Root folder for the output. Each run creates a unique timestamped subfolder. Use an absolute filesystem
    path if starting from a CMSite drive.

.PARAMETER CustomerTag
    Prefix for the output folder and ZIP, e.g. a customer short code.

.PARAMETER SkipDetails
    Skips the slow per-object parsing (deployment types, CI settings, TS steps, client setting values).

.PARAMETER SkipDeviceList
    Omits device, BitLocker and co-management row exports, direct collection membership rules, and
    detailed local administrator inventory. The queries needed for aggregate counts still run.

.PARAMETER NoZip
    Does not create a ZIP of the output folder.

.PARAMETER QuickTest
    Queries the connected site and samples up to 20 results per section. Expensive detail lookups are
    bounded as well. The report and its counts are for verification only.

.PARAMETER IncludeSensitiveData
    Also exports raw XML, script bodies, task sequence command lines, collection variable values, trace
    excerpts and every provider property. XML masking is best effort. Treat this output as sensitive and
    review it before sharing.

.PARAMETER ExploitGuardPolicyName
    One or more exact policy names from the Exploit Guard console view. Use when policy metadata does
    not identify a policy as Exploit Guard.

.EXAMPLE
    .\Invoke-CMInventory.ps1

.EXAMPLE
    .\Invoke-CMInventory.ps1 -SiteCode P01 -ProviderMachineName cm01.contoso.local -CustomerTag k-xyz

.EXAMPLE
    .\Invoke-CMInventory.ps1 -SkipDetails -SkipDeviceList

.EXAMPLE
    .\Invoke-CMInventory.ps1 -QuickTest -NoZip

.NOTES
    Run on a machine with the Configuration Manager console installed, in Windows PowerShell 5.1 (x64)
    or PowerShell 7. Requires at least read access (e.g. Read-only Analyst) with all security scopes,
    plus WMI/DCOM access to the SMS Provider for the status and inventory sections.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z0-9]{3}$')][string]$SiteCode,
    [string]$ProviderMachineName,
    [string]$OutputPath = (Join-Path -Path ([Environment]::GetFolderPath('Desktop')) -ChildPath 'CMInventory'),
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_.-]{0,59}$')][string]$CustomerTag = 'CM',
    [char]$Delimiter = ';',
    [switch]$SkipDetails,
    [switch]$SkipDeviceList,
    [switch]$NoZip,
    [switch]$QuickTest,
    [switch]$IncludeSensitiveData,
    [string[]]$ExploitGuardPolicyName = @()
)

$ErrorActionPreference = 'Stop'
$global:CMPSSuppressFastNotUsedCheck = $true
$sampleLimit = if ($QuickTest) { @{ First = 20 } } else { @{} }

#region ---------- Output setup ----------
$outputProvider = $null
$outputDrive = $null
$outputRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath, [ref]$outputProvider, [ref]$outputDrive)
if ($outputProvider.Name -ne 'FileSystem') { throw 'OutputPath must point to a filesystem directory. Use an absolute path from a CMSite drive.' }
[IO.Directory]::CreateDirectory($outputRoot) | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$runId = [guid]::NewGuid().ToString('N')
$runLabel = if ($QuickTest) { 'CMInventory-QuickTest' } else { 'CMInventory' }
$RunFolder = Join-Path $outputRoot ('{0}-{1}-{2}-{3}' -f $CustomerTag, $runLabel, $stamp, $runId)
if ([IO.Directory]::Exists($RunFolder)) { throw "Run folder already exists: $RunFolder" }
[IO.Directory]::CreateDirectory($RunFolder) | Out-Null
$RawXml = Join-Path $RunFolder 'Raw\Xml'
$RawScripts = Join-Path $RunFolder 'Raw\Scripts'

$LogFile     = Join-Path $RunFolder '00_Log.txt'
$CsvEncoding = if ($PSVersionTable.PSVersion.Major -ge 6) { 'utf8BOM' } else { 'UTF8' }

$script:Summary    = New-Object System.Collections.Generic.List[object]
$script:SectionStatus = @{}
$script:HtmlExports = @{}
$script:TextCorpus = New-Object System.Collections.Generic.List[object]
$script:Kpi        = [ordered]@{}
$script:DeviceMap  = @{}
$script:Cim        = $null
#endregion

#region ---------- Helpers ----------
function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR', 'OK')][string]$Level = 'INFO')
    $line  = '{0} [{1}] {2}' -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
    $color = switch ($Level) { 'WARN' { 'Yellow' } 'ERROR' { 'Red' } 'OK' { 'Green' } default { 'Gray' } }
    Write-Host $line -ForegroundColor $color
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
}

function Get-SafeName {
    param([string]$Name, [int]$Max = 80)
    $n = ($Name -replace '[\\/:*?"<>|\r\n\t]', '_').Trim()
    if ($n.Length -gt $Max) { $n = $n.Substring(0, $Max) }
    if (-not $n) { $n = 'unnamed' }
    $n
}

function Protect-Secret {
    param([string]$Text)
    if (-not $Text) { return $Text }
    $name = '(?:[\w.-]+:)?[\w.-]*(?:keyMaterial|password|pwd|secret|recoveryKey|accessToken)[\w.-]*'
    $text = $Text -replace "(?is)(<($name)(?=[\s>])[^>]*>).*?(</\2\s*>)", '$1***$3'
    $text = $text -replace "(?is)(&lt;($name)(?=\s|&gt;).*?&gt;).*?(&lt;/\2\s*&gt;)", '$1***$3'
    $text = $text -replace ('(?is)(?<![\w.:-])(' + $name + '\s*=\s*)(&quot;|&apos;)(?:(?!\2).)*\2'), '$1$2***$2'
    $text -replace ('(?is)(?<![\w.:-])(' + $name + '\s*=\s*)("|'')(?:(?!\2).)*\2'), '$1$2***$2'
}

function Save-RawText {
    param([string]$Folder, [string]$FileName, [string]$Content)
    if (-not $IncludeSensitiveData -or [string]::IsNullOrWhiteSpace($Content)) { return }
    [IO.Directory]::CreateDirectory($Folder) | Out-Null
    if ($FileName.EndsWith('.xml', [StringComparison]::OrdinalIgnoreCase)) { $Content = Protect-Secret $Content }
    Set-Content -LiteralPath (Join-Path $Folder $FileName) -Value $Content -Encoding UTF8
    $true
}

function Get-ReportError {
    param([System.Management.Automation.ErrorRecord]$Record)
    $description = '{0}: {1}' -f $Record.Exception.GetType().Name, $Record.Exception.Message
    $lineNumber = $Record.InvocationInfo.ScriptLineNumber
    if ($lineNumber -gt 0) { return '{0} (line {1})' -f $description, $lineNumber }
    $description
}

function Add-Corpus {
    param([string]$Source, [string]$Object, [string]$Field, [string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    $script:TextCorpus.Add([pscustomobject]@{ Source = $Source; Object = $Object; Field = $Field; Text = $Text })
}

$script:SkipProps = @(
    'SDMPackageXML', 'SmsProviderObjectPath', 'ObjectClass', 'PropertyNames', 'PropertyList', 'ConnectionManager',
    'NamedValueDictionary', 'Properties', 'OverridingObjectClass', 'TraceProperties', 'RegMultiStringLists',
    'UniqueIdentifier', 'ManagedObject', 'ManagedObjectType', 'Sequence', 'DisplayString', 'DisplayDescription',
    'EmbeddedProperties', 'EmbeddedPropertyLists', 'EmbeddedPropertyList', 'RetainObjectLock', 'AutoCommit',
    'AutoRefresh', 'GlobalDisplayString', 'ParentResultObject', 'ImageProperty', 'PackageXML',
    'CimClass', 'CimInstanceProperties', 'CimSystemProperties', 'PSComputerName'
)

# Default exports use these columns even when a provider adds new properties. Free text,
# variable values, command lines, account identifiers and raw payloads are opt-in.
$ReportFields = @{
    '01_Sites' = 'SiteCode SiteName ServerName Version BuildNumber ReportingSiteCode Type Status'
    '01_SiteUpdates' = 'Name FullVersion State DateReleased PackageGuid'
    '01_SiteSystemRoles' = 'SiteCode Server Role Type'
    '01_SiteSystemStatus' = 'SiteCode Server Role Status PercentFree FreeKB TotalKB DownSince'
    '01_ComponentStatus' = 'SiteCode MachineName ComponentName Status State Errors Warnings Infos LastContacted'
    '01_SiteMaintenanceTasks' = 'ItemName SiteCode Enabled DaysOfWeek BeginTime EndTime LatestUpdateTime'
    '01_DistributionPoints' = 'ServerName SiteCode IsPXE SupportUnknownMachines IsMulticast IsPullDP IsPeerDP IsActive IsProtected Description'
    '01_DistributionPointGroups' = 'Name GroupID MemberCount ContentCount HasMember CreatedOn'
    '01_ContentDistributionStatus' = 'SoftwareName PackageID ObjectTypeID Targeted NumberSuccess NumberInProgress NumberErrors NumberUnknown LastUpdateDate'
    '01_Boundaries' = 'Name Type Value BoundaryId GroupCount SiteSystems CreatedOn'
    '01_BoundaryGroups' = 'Name GroupID DefaultSiteCode MemberCount SiteSystemCount CreatedOn ModifiedOn'
    '01_DiscoveryMethods' = 'Component SiteCode Property'
    '01_Accounts' = 'SiteCode AccountID AccountUsage'
    '01_CloudManagementGateway' = 'Name ServiceName SiteCode DeploymentStatus ServiceState'
    '01_AzureServices' = 'Name ServiceName ServiceType ServiceID SiteCode'
    '02_AdministrativeUsers' = 'LogonName IsGroup Roles SecurityScopes Collections CreatedDate'
    '02_SecurityRoles' = 'RoleName RoleID IsBuiltIn NumberOfAdmins CopiedFromID LastModifiedDate'
    '02_SecurityScopes' = 'CategoryName CategoryID IsBuiltIn NumberOfAdmins NumberOfObjects'
    '03_Devices' = 'Name ResourceID IsClient IsActive ClientActiveStatus ClientVersion DeviceOS DeviceOSBuild Domain ADSiteName SiteCode CoManaged IsVirtualMachine PrimaryUser DeviceOwner LastActiveTime LastPolicyRequest LastDDR LastHardwareScan IsObsolete IsBlocked IsApproved ClientCertType'
    '03_ClientVersionSummary' = 'ClientVersion Count'
    '03_OSBuildSummary' = 'OS Build Count'
    '04_ClientSettings' = 'Name SettingsID Priority Type Enabled Assignments DateModified'
    '04_ClientSettingAssignments' = 'ClientSetting CollectionID CollectionName AssignmentID'
    '04_ClientSettingValues' = 'ClientSetting Priority SettingType Key Value'
    '05_Collections' = 'Name CollectionID Type BuiltIn MemberCount LimitingCollection LimitingCollectionID RefreshType MaintenanceWindows Variables IncludeExcludeCount FolderPath LastMemberChange LastRefresh'
    '05_CollectionRules' = 'Collection CollectionID RuleType RuleName Query ResourceID IncludeID ExcludeID'
    '05_MaintenanceWindows' = 'Collection CollectionID Name AppliesTo Enabled StartTime DurationMin UTC'
    '05_CollectionVariables' = 'Collection Name IsMasked'
    '06_Applications' = 'Name Version Manufacturer CI_ID DeploymentTypes Deployments DependentTS DependentDTs IsDeployed IsEnabled IsExpired IsSuperseded IsSuperseding Unused Categories FolderPath DateCreated DateLastModified'
    '06_DeploymentTypes' = 'Application DeploymentType Technology Priority InstallCommand UninstallCommand ContentLocation ExecutionContext RequiresLogOn UserInteraction PostInstallBehavior MaxExecuteTimeMin RunAs32Bit DetectionProvider MsiProductCode HasScriptDetection Detection DetectionRule Requirements Dependencies SupersedesCount'
    '07_Deployments' = 'Software FeatureType Intent Collection CollectionID BroadTarget DeploymentTime Deadline Targeted Success InProgress Errors Unknown Other DeploymentID'
    '08_Packages' = 'Name PackageID Version Manufacturer Language PkgSourcePath SourceDate LastRefresh ObjectPath'
    '08_Programs' = 'Package PackageID Program CommandLine DurationMin ProgramFlags'
    '09_TaskSequences' = 'Name PackageID BootImageID TsEnabled ReferencesCount LastRefresh ObjectPath'
    '09_TaskSequenceSteps' = 'TaskSequence Order Step Type Enabled ContinueOnError'
    '09_BootImages' = 'Name PackageID Architecture ImageOSVersion EnableLabShell LastRefresh'
    '09_OSImages' = 'Name PackageID Version ImageOSVersion Architecture LastRefresh'
    '09_OSUpgradePackages' = 'Name PackageID Version ImageOSVersion'
    '09_DriverPackages' = 'Name PackageID Version Manufacturer ObjectPath LastRefresh'
    '10_SoftwareUpdateGroups' = 'Name CI_ID Updates IsDeployed IsExpired ContainsExpiredOrSuperseded DateCreated DateLastModified'
    '10_AutomaticDeploymentRules' = 'Name Enabled CollectionID LastRunTime LastErrorCode LastErrorTime'
    '10_SUDeploymentPackages' = 'Name PackageID PackageSize LastRefresh'
    '10_SubscribedProductsAndClassifications' = 'Type Name'
    '10_SUSyncStatus' = 'SiteCode WSUSServerName SyncCatalogVersion LastSyncState LastSyncStateTime LastSuccessfulSyncTime LastSyncErrorCode'
    '10_WindowsServicingPlans' = 'Name AutoDeploymentID AutoDeploymentEnabled CollectionID LastRunTime LastErrorCode LastErrorTime'
    '10_ThirdPartyUpdateCatalogs' = 'Name CatalogID Vendor IsEnabled IsSubscribed'
    '11_ConfigurationItems' = 'Name CI_ID ModelName CIType_ID CIVersion IsUserDefined IsAssigned IsEnabled IsExpired ObjectPath DateCreated DateLastModified'
    '11_ConfigurationItemSettings' = 'ConfigurationItem CI_ID Setting SettingType DataType Location HasDiscoveryScript HasRemediationScript RulesInCI'
    '11_Baselines' = 'Name CI_ID CIVersion IsAssigned IsEnabled ObjectPath DateLastModified'
    '11_BaselineDeployments' = 'AssignmentName AssignmentID CollectionName TargetCollectionID ApplyToSubTargets Remediate Start Enabled'
    '12_AntimalwarePolicies' = 'Name SettingsID Priority AssignmentCount DateModified'
    '12_FirewallPolicies' = 'LocalizedDisplayName CI_ID ModelName IsAssigned IsEnabled DateLastModified'
    '12_ExploitGuardPolicies' = 'LocalizedDisplayName CI_ID ModelName IsAssigned IsEnabled MatchEvidence DateLastModified'
    '12_AllConfigurationPolicies' = 'Name CI_ID ModelName Categories IsAssigned IsEnabled IsExpired DateCreated DateLastModified'
    '13_BitLockerPolicies' = 'Name CI_ID IsAssigned Modified'
    '13_BitLockerVolumeStatus' = 'Device ResourceID DriveLetter ProtectionStatus'
    '14_CoManagementPolicy' = 'Name CI_ID IsAssigned WorkloadValue WorkloadsToIntune Modified'
    '14_CoManagementDeviceState' = 'Device ResourceID MachineId MDMEnrolled Authority ComgmtPolicyPresent MDMProvisioned CoManagementStatus ComgmtWorkloads WorkloadsDecoded'
    '15_WiFiProfiles' = 'Name CI_ID IsAssigned SSID Authentication Encryption UseOneX ConnectionMode'
    '15_VpnProfiles' = 'Name CI_ID IsAssigned Modified'
    '15_CertificateAndOtherProfiles' = 'ProfileType Name CI_ID IsAssigned Modified'
    '16_RunScripts' = 'Name ScriptGuid ApprovalState LastUpdate'
    '17_LocalAdmin_Traces' = 'Source Object Field Match'
    '17_HardwareInventoryClasses' = 'ClassName PossibleLocalAdminData RowsExported'
}

$HtmlPreviewLimit = 8
$HtmlPreviewLayout = @{
    '01_ComponentStatus' = @{
        Columns = 'MachineName ComponentName Status State Errors Warnings LastContacted'
        SortBy = 'Errors', 'Warnings'
        Counts = [ordered]@{ Errors = 'components with errors'; Warnings = 'with warnings' }
        Note = 'Most errors and warnings first.'
    }
    '01_ContentDistributionStatus' = @{
        Columns = 'SoftwareName PackageID Targeted NumberSuccess NumberInProgress NumberErrors NumberUnknown'
        SortBy = 'NumberErrors', 'NumberUnknown'
        Counts = [ordered]@{ NumberErrors = 'items with distribution errors'; NumberUnknown = 'with unknown results' }
        Note = 'Most errors and unknown results first.'
    }
    '01_DistributionPoints' = @{ Columns = 'ServerName SiteCode IsPXE SupportUnknownMachines IsMulticast IsPullDP' }
    '06_DeploymentTypes' = @{ Columns = 'Application DeploymentType Technology ExecutionContext UserInteraction DetectionProvider' }
    '08_Programs' = @{ Columns = 'Package Program DurationMin ProgramFlags' }
    '03_Devices' = @{ Columns = 'Name IsClient IsActive CoManaged ClientVersion DeviceOS DeviceOSBuild PrimaryUser LastActiveTime' }
    '05_Collections' = @{ Columns = 'Name CollectionID Type MemberCount LimitingCollection RefreshType'; SortBy = 'MemberCount'; Note = 'Largest collections first.' }
    '06_Applications' = @{ Columns = 'Name Version Manufacturer Deployments DependentTS DependentDTs Unused' }
    '07_Deployments' = @{
        Columns = 'Software FeatureType Intent Collection Targeted Errors Unknown'
        SortBy = 'Errors', 'Unknown'
        Counts = [ordered]@{ Errors = 'deployments with errors'; Unknown = 'with unknown results' }
        Note = 'Most errors and unknown results first.'
    }
    '14_CoManagementDeviceState' = @{ Columns = 'Device ResourceID CoManagementStatus MDMEnrolled ComgmtPolicyPresent WorkloadsDecoded' }
}

function Format-Value {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return $Value.ToString('yyyy-MM-dd HH:mm') }
    if ($Value -is [string]) { $s = $Value }
    elseif ($Value -is [ValueType]) { return $Value }
    elseif ($Value -is [System.Collections.IEnumerable]) {
        $items = foreach ($i in $Value) {
            if ($null -eq $i) { continue }
            $t = "$i"
            if ($t -ne $i.GetType().FullName) { $t }
        }
        $s = (@($items) -join ' | ')
    }
    else {
        $s = "$Value"
        if ($s -eq $Value.GetType().FullName) { return $null }
    }
    if ($s.Length -gt 32000) { $s = $s.Substring(0, 32000) + ' [truncated]' }
    $s
}

function ConvertTo-FlatObject {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$InputObject, [string[]]$Exclude = @())
    process {
        if ($null -eq $InputObject) { return }
        $h = [ordered]@{}
        foreach ($p in $InputObject.PSObject.Properties) {
            if ($script:SkipProps -contains $p.Name -or $Exclude -contains $p.Name) { continue }
            try { $v = $p.Value } catch { continue }
            $h[$p.Name] = Format-Value $v
        }
        [pscustomobject]$h
    }
}

function Export-Data {
    param([Parameter(Mandatory)][string]$Name, $Data)
    $rows = @($Data | Where-Object { $null -ne $_ })
    if ($rows.Count -gt 0) {
        if (-not $IncludeSensitiveData) {
            if (-not $ReportFields.ContainsKey($Name)) { throw "No default report fields were defined for $Name." }
            $rows = @($rows | Select-Object -Property ($ReportFields[$Name] -split ' '))
        }
        $rows | Export-Csv -LiteralPath (Join-Path $RunFolder "$Name.csv") -NoTypeInformation -Delimiter $Delimiter -Encoding $CsvEncoding
        $export = [pscustomobject]@{ Rows = $rows.Count; Preview = @(); Note = $null; Counts = @() }
        $script:HtmlExports[$Name] = $export
        if ($ReportFields.ContainsKey($Name)) {
            try {
                $fields = $ReportFields[$Name] -split ' '
                $layout = $HtmlPreviewLayout[$Name]
                $columns = if ($layout) { @($layout.Columns -split ' ' | Where-Object { $_ -in $fields }) }
                           else { @($fields | Select-Object -First 7) }
                $previewRows = if ($layout.SortBy) { $rows | Sort-Object -Property $layout.SortBy -Descending | Select-Object -First $HtmlPreviewLimit }
                               else { $rows | Select-Object -First $HtmlPreviewLimit }
                $export.Note = $layout.Note
                if ($layout.Counts) {
                    $export.Counts = @(foreach ($metric in $layout.Counts.GetEnumerator()) {
                        $count = @($rows | Where-Object -Property $metric.Key -GT 0).Count
                        '{0} {1}' -f $count, $metric.Value
                    })
                }
                $export.Preview = @(foreach ($row in $previewRows) {
                    $cells = [ordered]@{}
                    foreach ($column in $columns) {
                        $value = Format-Value $row.$column
                        if ($value -is [string] -and $value.Length -gt 180) { $value = $value.Substring(0, 177) + '...' }
                        $cells[$column] = $value
                    }
                    [pscustomobject]$cells
                })
            }
            catch { Add-SectionIssue ('Could not build HTML preview ({0})' -f $_.Exception.GetType().Name) }
        }
    }
    $rows.Count
}

function ConvertTo-InventoryAreaHtml {
    param([Parameter(Mandatory)]$Sections)

    $areas = $Sections | Group-Object -Property Area | Sort-Object { $_.Group[0].Section }
    $html = foreach ($area in $areas) {
        $firstSection = $area.Group[0].Section
        $areaNumber = $firstSection.Split('_')[0]
        $areaId = 'area-' + $areaNumber
        $areaTitle = [Net.WebUtility]::HtmlEncode($area.Name)
        $areaStats = @($area.Group | Group-Object -Property Status | ForEach-Object { '{0} {1}' -f $_.Count, $_.Name.ToLowerInvariant() }) -join ', '
        "<details id=`"$areaId`" class=`"inventory-area`">"
        "<summary><strong>$areaTitle</strong> <span class=`"muted`">$areaStats</span></summary>"
        foreach ($section in $area.Group) {
            $sectionName = $section.Section
            $label = ($sectionName -replace '^\d+_', '' -replace '(?<=[a-z0-9])(?=[A-Z])', ' ' -replace '_', ' ')
            $statusClass = $section.Status.ToLowerInvariant() -replace '\s+', '-'
            $export = $script:HtmlExports[$sectionName]
            "<section class=`"inventory-section`" id=`"section-$sectionName`">"
            "<h3>$label <span class=`"status $statusClass`">$($section.Status)</span></h3>"
            $info = @(
                if ($null -ne $section.Rows) { '{0} rows' -f $section.Rows }
                if ($export) { $export.Counts }
                if ($section.Issues) { '{0} collection issues. See the run log for details.' -f $section.Issues }
                elseif ($section.Detail) { [Net.WebUtility]::HtmlEncode($section.Detail) }
                if ($export) { '<a href="{0}">Open CSV</a>' -f [uri]::EscapeDataString("$sectionName.csv") }
            )
            if ($info.Count) { '<p class="muted">{0}</p>' -f ($info -join ' &middot; ') }
            if ($export -and $export.Preview.Count) {
                $previewNote = if ($export.Preview.Count -lt $export.Rows) { 'Showing first {0} of {1} rows.' -f $export.Preview.Count, $export.Rows }
                $notes = @($previewNote, $export.Note) | Where-Object { $_ }
                if ($notes) { '<p class="muted">{0}</p>' -f ($notes -join ' ') }
                '<div class="table-scroll">'
                $export.Preview | ConvertTo-Html -Fragment
                '</div>'
            }
            '</section>'
        }
        if ($areaNumber -eq '17') {
            foreach ($name in ($script:HtmlExports.Keys | Where-Object { $_ -like '17_LocalAdminData_*' } | Sort-Object)) {
                $fileName = [uri]::EscapeDataString("$name.csv")
                $label = [Net.WebUtility]::HtmlEncode(($name -replace '^17_LocalAdminData_', ''))
                '<p class="inventory-section"><a href="{0}">{1}</a> &middot; {2} rows &middot; sensitive CSV</p>' -f $fileName, $label, $script:HtmlExports[$name].Rows
            }
        }
        '</details>'
    }
    $html -join "`n"
}

function Add-SectionIssue {
    param([string]$Message)
    $sectionIssues.Add($Message)
    Write-Log ('{0}: {1}' -f $sectionLogName, $Message) 'WARN'
}

function Invoke-Section {
    param(
        [Parameter(Mandatory)][string]$Area,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [string[]]$RequiredCmdlets = @(),
        [string[]]$OneOfCmdlets = @(),
        [string[]]$RequiresSection = @(),
        [string]$EmptyDetail,
        [switch]$RequiresCim,
        [switch]$SuppressCsv,
        [switch]$Detail
    )
    $skipReason = $null
    if ($Detail -and $SkipDetails) { $skipReason = '-SkipDetails' }
    elseif ($RequiresCim -and -not $script:Cim) { $skipReason = 'No WMI session to SMS Provider' }
    else {
        $missing = @($RequiredCmdlets | Where-Object { -not (Get-Command -Name $_ -ErrorAction SilentlyContinue) })
        if ($missing.Count -gt 0) { $skipReason = 'Cmdlet unavailable: {0}' -f ($missing -join ', ') }
        if ($OneOfCmdlets.Count -and -not (Get-Command -Name $OneOfCmdlets -ErrorAction SilentlyContinue)) {
            $skipReason = 'No supported cmdlet available: {0}' -f ($OneOfCmdlets -join ', ')
        }
        foreach ($source in $RequiresSection) {
            if ($script:SectionStatus[$source] -notin @('OK', 'No results', 'Partial')) { $skipReason = "Source section unavailable: $source" }
        }
    }
    if ($skipReason) {
        Write-Log ('{0}: {1}' -f $Name, $skipReason) 'WARN'
        $status = if ($Detail -and $SkipDetails) { 'Skipped' } else { 'Unavailable' }
        $script:SectionStatus[$Name] = $status
        $script:Summary.Add([pscustomobject]@{ Area = $Area; Section = $Name; Rows = $null; Status = $status; Issues = 0; Detail = $skipReason; Seconds = 0 })
        return
    }

    Write-Log ('{0} ...' -f $Name)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $sectionLogName = $Name
    $sectionIssues = New-Object System.Collections.Generic.List[string]
    foreach ($source in $RequiresSection) {
        if ($script:SectionStatus[$source] -eq 'Partial') { Add-SectionIssue "Source section is partial: $source" }
    }
    try {
        $data = if ($QuickTest) { & $ScriptBlock | Where-Object { $null -ne $_ } | Select-Object @sampleLimit }
                else { & $ScriptBlock }
        $count = if ($SuppressCsv) { @($data | Where-Object { $null -ne $_ }).Count } else { Export-Data -Name $Name -Data $data }
        $status = if ($sectionIssues.Count) { if ($count) { 'Partial' } else { 'Failed' } } elseif ($count) { 'OK' } else { 'No results' }
        $level = if ($status -eq 'Failed') { 'ERROR' } elseif ($status -eq 'Partial') { 'WARN' } elseif ($status -eq 'OK') { 'OK' } else { 'INFO' }
        Write-Log ('{0}: {1} ({2} rows, {3} s)' -f $Name, $status, $count, [int]$sw.Elapsed.TotalSeconds) $level
    }
    catch {
        $count  = $null
        $status = 'Failed'
        $message = Get-ReportError $_
        $sectionIssues.Add($message)
        Write-Log ('{0}: {1}' -f $Name, $message) 'ERROR'
    }
    $detailText = if ($sectionIssues.Count) { (@($sectionIssues | Select-Object -Unique -First 3) -join ' | ') }
                  elseif ($status -eq 'No results') { $EmptyDetail }
                  elseif ($SuppressCsv) { 'Per-device CSV suppressed by -SkipDeviceList' }
    $script:SectionStatus[$Name] = $status
    $script:Summary.Add([pscustomobject]@{ Area = $Area; Section = $Name; Rows = $count; Status = $status; Issues = $sectionIssues.Count; Detail = $detailText; Seconds = [int]$sw.Elapsed.TotalSeconds })
}

function Get-SmsInstance {
    param([Parameter(Mandatory)][string]$ClassName, [string]$Filter, [string[]]$Property)
    $p = @{ CimSession = $script:Cim; Namespace = $script:Namespace; ClassName = $ClassName; ErrorAction = 'Stop' }
    if ($Filter) { $p.Filter = $Filter }
    if ($Property) { $p.Property = $Property }
    Get-CimInstance @p | Select-Object @sampleLimit
}

function Get-XmlText {
    param($Node, [string]$XPath)
    if (-not $Node) { return $null }
    $n = $Node.SelectSingleNode($XPath)
    if ($n -is [System.Xml.XmlAttribute]) { return ([string]$n.Value).Trim() }
    if ($n) { ([string]$n.InnerText).Trim() }
}

function Get-XmlTexts {
    param($Node, [string]$XPath, [string]$Separator = ' | ')
    if (-not $Node) { return $null }
    $vals = foreach ($n in $Node.SelectNodes($XPath)) {
        $v = if ($n -is [System.Xml.XmlAttribute]) { $n.Value } else { $n.InnerText }
        if ($v) { $v.Trim() }
    }
    (@($vals | Select-Object -Unique) -join $Separator)
}

function Get-ActionArg {
    param($Xml, [string]$Action, [string]$Name)
    Get-XmlText $Xml ("//*[local-name()='{0}']//*[local-name()='Arg'][@Name='{1}']" -f $Action, $Name)
}

function Get-ScriptExtension {
    param([string]$Type)
    switch -Regex ("$Type") {
        '^(0|PowerShell)$' { '.ps1'; break }
        '^(1|VBScript)$'   { '.vbs'; break }
        '^(2|JScript|JavaScript)$' { '.js'; break }
        default { '.txt' }
    }
}

function Get-DeviceName {
    param($ResourceId)
    if ($null -ne $ResourceId) { $script:DeviceMap[[string]$ResourceId] }
}

# Lookup tables
$BoundaryTypes   = @{ 0 = 'IP subnet'; 1 = 'AD site'; 2 = 'IPv6 prefix'; 3 = 'IP range'; 5 = 'VPN' }
$RefreshTypes    = @{ 1 = 'Manual'; 2 = 'Scheduled'; 4 = 'Incremental'; 6 = 'Scheduled + Incremental' }
$CollectionTypes = @{ 1 = 'User'; 2 = 'Device' }
$FeatureTypes    = @{ 1 = 'Application'; 2 = 'Program'; 3 = 'Mobile program'; 4 = 'Script'; 5 = 'Software update'; 6 = 'Baseline'; 7 = 'Task sequence'; 8 = 'Content distribution'; 9 = 'DP group'; 10 = 'DP health'; 11 = 'Configuration policy' }
$Intents         = @{ 1 = 'Required'; 2 = 'Available'; 3 = 'Simulate' }
$MwTypes         = @{ 1 = 'All deployments'; 4 = 'Software updates'; 5 = 'Task sequences' }
$ScriptApproval  = @{ 0 = 'Waiting'; 1 = 'Declined'; 3 = 'Approved' }
$BitLockerStatus = @{ 0 = 'Protection off'; 1 = 'Protection on'; 2 = 'Unknown' }

# Co-management workload bits (client CoManagementFlags). Verify against the console for this site version.
$CoMgmtWorkloads = [ordered]@{ 1 = 'Co-management enabled'; 2 = 'Compliance policies'; 4 = 'Resource access'; 8 = 'Device configuration'; 16 = 'Windows Update policies'; 32 = 'Endpoint Protection'; 64 = 'Client apps'; 128 = 'Office Click-to-Run apps' }
function ConvertFrom-WorkloadFlag {
    param($Value)
    $flags = 0L
    if (-not [long]::TryParse([string]$Value, [ref]$flags) -or $flags -lt 0) { return }
    $labels = foreach ($workload in $CoMgmtWorkloads.GetEnumerator()) {
        if ($flags -band $workload.Key) { $workload.Value }
    }
    $labels -join ', '
}

$LocalAdminPattern = '(?i)(net(\.exe)?\s+localgroup|(Add|Remove|Get)-LocalGroupMember|\bAdministrators\b|Administrat\u00f6rer|S-1-5-32-544|\bLAPS\b|AdmPwd|LocalAdmin|Local\s+Admin|Restricted\s*Groups)'
#endregion

#region ---------- Connect ----------
Write-Log ('Output folder: {0}' -f $RunFolder)
if ($QuickTest) { Write-Log ('Quick test: at most {0} rows per section. Counts describe the sample.' -f $sampleLimit.First) }
$OriginalLocation = Get-Location
$createdDrive = $false
$changedLocation = $false
$changedQueryLimit = $false
$originalQueryLimit = $null
$QueryResultMaximum = 100000

try {
if (-not (Get-Module -Name ConfigurationManager)) {
    $modulePath = $null
    if ($env:SMS_ADMIN_UI_PATH) { $modulePath = Join-Path (Split-Path $env:SMS_ADMIN_UI_PATH -Parent) 'ConfigurationManager.psd1' }
    if ($modulePath -and (Test-Path -LiteralPath $modulePath)) { Import-Module $modulePath -ErrorAction Stop }
    else { Import-Module ConfigurationManager -ErrorAction Stop }
}
$cmModule = Get-Module -Name ConfigurationManager
Write-Log ('ConfigurationManager module {0} loaded' -f $cmModule.Version)

if (-not $SiteCode -and $OriginalLocation.Provider.Name -eq 'CMSite') { $SiteCode = $OriginalLocation.Drive.Name }
if (-not $SiteCode) {
    $siteDrives = @(Get-PSDrive -PSProvider CMSite -ErrorAction SilentlyContinue)
    if ($siteDrives.Count -gt 1) { throw 'Multiple CMSite drives are available. Specify -SiteCode.' }
    if ($siteDrives.Count -eq 1) { $SiteCode = $siteDrives[0].Name }
}
if (-not $SiteCode) { throw 'No site code found. Run with -SiteCode and -ProviderMachineName.' }

$requestedProvider = ([string]$ProviderMachineName).Trim().TrimStart('\').TrimEnd('.')
$siteDrive = Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue
if (-not $siteDrive) {
    if (-not $requestedProvider) { throw "No CMSite drive for $SiteCode. Run with -ProviderMachineName." }
    New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $requestedProvider -Scope Script | Out-Null
    $createdDrive = $true
}
Set-Location -LiteralPath ('{0}:\' -f $SiteCode)
$changedLocation = $true

# The drive root can be a site server that redirected the SDK to a different machine.
# Read the connected provider and use it for all CIM queries.
$ProviderMachineName = $null
$connectedSiteCode = $null
$connectedProvider = $null
try {
    $connection = Get-CMConnectionManager -ErrorAction Stop
    $connectionValues = $connection.NamedValueDictionary
    $connectedSiteCode = [string]$connectionValues['ConnectedSiteCode']
    $connectedProvider = ([string]$connectionValues['ProviderMachineName']).Trim().TrimStart('\').TrimEnd('.')
}
catch { Write-Log ('Could not identify the connected SMS Provider: {0}' -f (Get-ReportError $_)) 'WARN' }
if ($connectedSiteCode -and $connectedSiteCode -ne $SiteCode) {
    throw "The CMSite connection reports site $connectedSiteCode but $SiteCode was requested. Inventory stopped."
}
if ($connectedSiteCode -eq $SiteCode) { $ProviderMachineName = $connectedProvider }
if ($requestedProvider -and $requestedProvider -ne $ProviderMachineName) {
    throw "The CMSite connection for $SiteCode could not be verified against -ProviderMachineName. Use the connected provider name or omit the parameter when reusing the drive."
}
if ($ProviderMachineName) {
    $script:Namespace = "root\SMS\site_$SiteCode"
    try {
        $script:Cim = New-CimSession -ComputerName $ProviderMachineName -SessionOption (New-CimSessionOption -Protocol Dcom) -ErrorAction Stop
        Write-Log ('WMI session to SMS Provider {0} ({1})' -f $ProviderMachineName, $script:Namespace) 'OK'
    }
    catch { Write-Log ('No WMI session to {0}: {1}' -f $ProviderMachineName, (Get-ReportError $_)) 'WARN' }
} else {
    Write-Log 'The connected SMS Provider could not be verified. CIM sections will be unavailable.' 'WARN'
}

# The module default (1000) silently truncates large result sets. The limit applies to this
# PowerShell session only: raise it once the connection is verified and restore it in finally.
if (Get-Command -Name Set-CMQueryResultMaximum -ErrorAction SilentlyContinue) {
    if (Get-Command -Name Get-CMQueryResultMaximum -ErrorAction SilentlyContinue) {
        try { $originalQueryLimit = [int](Get-CMQueryResultMaximum) }
        catch { Write-Log ('Could not read the current query limit: {0}' -f (Get-ReportError $_)) 'WARN' }
    }
    if (-not $originalQueryLimit) { $originalQueryLimit = 1000 }
    if ($originalQueryLimit -lt $QueryResultMaximum) {
        Set-CMQueryResultMaximum -Maximum $QueryResultMaximum
        $changedQueryLimit = $true
        Write-Log ('Query limit raised from {0} to {1} for this session' -f $originalQueryLimit, $QueryResultMaximum)
    }
}
else { Write-Log 'Set-CMQueryResultMaximum is unavailable. Results above the module default may be truncated.' 'WARN' }
#endregion

#region ---------- 01 Site infrastructure ----------
$A = 'Site'
Invoke-Section -Area $A -Name '01_Sites' -RequiredCmdlets 'Get-CMSite' -ScriptBlock {
    $sites = @(Get-CMSite | Select-Object @sampleLimit)
    $script:Kpi['Site version'] = (@($sites | ForEach-Object { '{0} {1} (build {2})' -f $_.SiteCode, $_.Version, $_.BuildNumber }) -join '; ')
    $sites | ConvertTo-FlatObject
}
Invoke-Section -Area $A -Name '01_SiteUpdates' -RequiredCmdlets 'Get-CMSiteUpdate' -ScriptBlock {
    Get-CMSiteUpdate -Fast | Select-Object Name, FullVersion, State, DateReleased, Description, PackageGuid
}
Invoke-Section -Area $A -Name '01_SiteSystemRoles' -RequiredCmdlets 'Get-CMSiteRole' -ScriptBlock {
    Get-CMSiteRole | Select-Object @sampleLimit | ForEach-Object {
        [pscustomobject]@{
            SiteCode = $_.SiteCode
            Server   = ($_.NetworkOSPath -replace '^\\\\', '')
            Role     = $_.RoleName
            Type     = $_.Type
        }
    } | Sort-Object Server, Role
}
Invoke-Section -Area $A -Name '01_SiteSystemStatus' -RequiresCim -ScriptBlock {
    Get-SmsInstance -ClassName 'SMS_SiteSystemSummarizer' |
        Select-Object SiteCode, @{n = 'Server'; e = { ($_.SiteSystem -replace '^\["Display=\\\\', '' -replace '\\"\].*$', '') } }, Role, Status, PercentFree,
            @{n = 'TotalKB'; e = { if ($_.BytesTotal -ge 0) { $_.BytesTotal } } }, @{n = 'FreeKB'; e = { if ($_.BytesFree -ge 0) { $_.BytesFree } } }, DownSince
}
Invoke-Section -Area $A -Name '01_ComponentStatus' -RequiresCim -ScriptBlock {
    Get-SmsInstance -ClassName 'SMS_ComponentSummarizer' -Filter "TallyInterval='0001128000100008'" |
        Select-Object SiteCode, MachineName, ComponentName, Status, State, Errors, Warnings, Infos, LastContacted
}
Invoke-Section -Area $A -Name '01_SiteMaintenanceTasks' -RequiredCmdlets 'Get-CMSiteMaintenanceTask' -ScriptBlock {
    Get-CMSiteMaintenanceTask -SiteCode $SiteCode | ConvertTo-FlatObject
}
Invoke-Section -Area $A -Name '01_DistributionPoints' -RequiredCmdlets 'Get-CMDistributionPointInfo' -ScriptBlock {
    # PXE, multicast and pull/peer flags matter when OSD moves to Autopilot or a separate PXE service.
    Get-CMDistributionPointInfo | ConvertTo-FlatObject
}
Invoke-Section -Area $A -Name '01_DistributionPointGroups' -RequiredCmdlets 'Get-CMDistributionPointGroup' -ScriptBlock {
    Get-CMDistributionPointGroup | Select-Object Name, GroupID, Description, MemberCount, ContentCount, HasMember, CreatedBy, CreatedOn
}
Invoke-Section -Area $A -Name '01_ContentDistributionStatus' -RequiredCmdlets 'Get-CMDistributionStatus' -ScriptBlock {
    Get-CMDistributionStatus | Select-Object SoftwareName, PackageID, ObjectTypeID, Targeted, NumberSuccess, NumberInProgress, NumberErrors, NumberUnknown, LastUpdateDate
}
Invoke-Section -Area $A -Name '01_Boundaries' -RequiredCmdlets 'Get-CMBoundary' -ScriptBlock {
    Get-CMBoundary | ForEach-Object {
        [pscustomobject]@{
            Name           = $_.DisplayName
            Type           = $BoundaryTypes[[int]$_.BoundaryType]
            Value          = $_.Value
            BoundaryId     = $_.BoundaryID
            GroupCount     = $_.GroupCount
            SiteSystems    = (@($_.SiteSystems) -join ' | ')
            CreatedBy      = $_.CreatedBy
            CreatedOn      = Format-Value $_.CreatedOn
        }
    }
}
Invoke-Section -Area $A -Name '01_BoundaryGroups' -RequiredCmdlets 'Get-CMBoundaryGroup' -ScriptBlock {
    Get-CMBoundaryGroup | Select-Object Name, GroupID, Description, DefaultSiteCode, MemberCount, SiteSystemCount, CreatedBy, CreatedOn, ModifiedBy, ModifiedOn
}
Invoke-Section -Area $A -Name '01_DiscoveryMethods' -RequiredCmdlets 'Get-CMDiscoveryMethod' -ScriptBlock {
    foreach ($dm in (Get-CMDiscoveryMethod | Select-Object @sampleLimit)) {
        foreach ($p in @($dm.Props)) {
            [pscustomobject]@{
                Component = $dm.ComponentName
                SiteCode  = $dm.SiteCode
                Property  = $p.PropertyName
                Value     = $p.Value
                Value1    = Format-Value $p.Value1
                Value2    = Format-Value $p.Value2
            }
        }
    }
}
Invoke-Section -Area $A -Name '01_Accounts' -RequiredCmdlets 'Get-CMAccount' -ScriptBlock {
    Get-CMAccount | Select-Object UserName, SiteCode, AccountID, AccountUsage
}
Invoke-Section -Area $A -Name '01_CloudManagementGateway' -RequiredCmdlets 'Get-CMCloudManagementGateway' -ScriptBlock {
    Get-CMCloudManagementGateway | ConvertTo-FlatObject
}
Invoke-Section -Area $A -Name '01_AzureServices' -RequiredCmdlets 'Get-CMAzureService' -ScriptBlock {
    Get-CMAzureService | ConvertTo-FlatObject
}
#endregion

#region ---------- 02 Security (RBAC) ----------
$A = 'Security'
Invoke-Section -Area $A -Name '02_AdministrativeUsers' -RequiredCmdlets 'Get-CMAdministrativeUser' -ScriptBlock {
    Get-CMAdministrativeUser | ForEach-Object {
        [pscustomobject]@{
            LogonName      = $_.LogonName
            DisplayName    = $_.DisplayName
            IsGroup        = $_.IsGroup
            Roles          = (@($_.RoleNames) -join ' | ')
            SecurityScopes = (@($_.CategoryNames) -join ' | ')
            Collections    = (@($_.CollectionNames) -join ' | ')
            CreatedBy      = $_.CreatedBy
            CreatedDate    = Format-Value $_.CreatedDate
        }
    }
}
Invoke-Section -Area $A -Name '02_SecurityRoles' -RequiredCmdlets 'Get-CMSecurityRole' -ScriptBlock {
    Get-CMSecurityRole | Select-Object RoleName, RoleID, IsBuiltIn, NumberOfAdmins, RoleDescription, CopiedFromID, CreatedBy, LastModifiedBy, LastModifiedDate
}
Invoke-Section -Area $A -Name '02_SecurityScopes' -RequiredCmdlets 'Get-CMSecurityScope' -ScriptBlock {
    Get-CMSecurityScope | Select-Object CategoryName, CategoryID, CategoryDescription, IsBuiltIn, NumberOfAdmins, NumberOfObjects, CreatedBy
}
#endregion

#region ---------- 03 Devices ----------
$A = 'Devices'
$script:Devices = @()
$script:OsBuilds = @{}
Invoke-Section -Area $A -Name '03_Devices' -RequiredCmdlets 'Get-CMDevice' -SuppressCsv:$SkipDeviceList `
    -EmptyDetail 'No visible All Systems records. Check collection access before interpreting counts.' -ScriptBlock {
    $script:Devices = @(Get-CMDevice -Fast | Select-Object @sampleLimit)
    foreach ($device in $script:Devices) {
        if ($null -ne $device.ResourceID) { $script:DeviceMap[[string]$device.ResourceID] = $device.Name }
    }
    if ($script:Devices.Count -and $script:Cim) {
        try {
            foreach ($os in Get-SmsInstance -ClassName 'SMS_G_System_OPERATING_SYSTEM' -Property 'ResourceID', 'BuildNumber') {
                if ($null -ne $os.ResourceID -and $os.BuildNumber) { $script:OsBuilds[[string]$os.ResourceID] = $os.BuildNumber }
            }
        }
        catch { Add-SectionIssue ('OS hardware inventory query failed ({0})' -f (Get-ReportError $_)) }
    }
    $script:Devices | Select-Object Name, ResourceID, IsClient, IsActive, ClientActiveStatus, ClientVersion, DeviceOS,
        @{n = 'DeviceOSBuild'; e = { $script:OsBuilds[[string]$_.ResourceID] } }, Domain, ADSiteName, SiteCode,
        CoManaged, IsVirtualMachine, PrimaryUser, UserName, DeviceOwner, @{n = 'LastActiveTime'; e = { Format-Value $_.LastActiveTime } },
        @{n = 'LastPolicyRequest'; e = { Format-Value $_.LastPolicyRequest } },
        @{n = 'LastDDR'; e = { Format-Value $_.LastDDR } }, @{n = 'LastHardwareScan'; e = { Format-Value $_.LastHardwareScan } },
        IsObsolete, IsBlocked, IsApproved, ClientCertType
}

$clients = @($script:Devices | Where-Object { $_.IsClient })
$script:Kpi['Devices (visible All Systems records)'] = 'Unknown'
$script:Kpi['Devices with client'] = 'Unknown'
$script:Kpi['Active clients'] = 'Unknown'
$script:Kpi['Co-managed devices (device list)'] = 'Unknown'
if ($script:Devices.Count -and $script:SectionStatus['03_Devices'] -in @('OK', 'Partial')) {
    $script:Kpi['Devices (visible All Systems records)'] = $script:Devices.Count
    $script:Kpi['Devices with client'] = $clients.Count
    $script:Kpi['Co-managed devices (device list)'] = @($script:Devices | Where-Object { $_.CoManaged }).Count
    $script:Kpi['Active clients'] = @($clients | Where-Object { $_.ClientActiveStatus -eq 1 -or $_.IsActive }).Count
}
Invoke-Section -Area $A -Name '03_ClientVersionSummary' -RequiresSection '03_Devices' -ScriptBlock {
    $clients | Group-Object ClientVersion | Sort-Object Count -Descending | Select-Object @{n = 'ClientVersion'; e = { $_.Name } }, Count
}
Invoke-Section -Area $A -Name '03_OSBuildSummary' -RequiresSection '03_Devices' -RequiresCim -ScriptBlock {
    $script:Devices | Select-Object @{n = 'OS'; e = { $_.DeviceOS } }, @{n = 'Build'; e = {
        $build = $script:OsBuilds[[string]$_.ResourceID]
        if ($build) { $build } else { 'Unknown' }
    } } | Group-Object OS, Build | Sort-Object Count -Descending | ForEach-Object {
        [pscustomobject]@{ OS = $_.Group[0].OS; Build = $_.Group[0].Build; Count = $_.Count }
    }
}
#endregion

#region ---------- 04 Client settings ----------
$A = 'Client settings'
$script:ClientSettings = @()
Invoke-Section -Area $A -Name '04_ClientSettings' -RequiredCmdlets 'Get-CMClientSetting' -ScriptBlock {
    $script:ClientSettings = @(Get-CMClientSetting | Select-Object @sampleLimit)
    $script:ClientSettings | ForEach-Object {
        [pscustomobject]@{
            Name        = $_.Name
            SettingsID  = $_.SettingsID
            Priority    = $_.Priority
            Type        = switch ([int]$_.Type) { 0 { 'Default' } 1 { 'Device' } 2 { 'User' } default { $_.Type } }
            Enabled     = $_.Enabled
            Assignments = $_.AssignmentCount
            Description = $_.Description
            LastModifiedBy   = $_.LastModifiedBy
            DateModified     = Format-Value $_.DateModified
        }
    }
}
Invoke-Section -Area $A -Name '04_ClientSettingAssignments' -RequiresCim -RequiresSection '04_ClientSettings' -ScriptBlock {
    $names = @{}
    foreach ($cs in $script:ClientSettings) { $names["$($cs.SettingsID)"] = $cs.Name }
    Get-SmsInstance -ClassName 'SMS_ClientSettingsAssignment' | ForEach-Object {
        [pscustomobject]@{
            ClientSetting  = $names["$($_.ClientSettingsID)"]
            CollectionID   = $_.CollectionID
            CollectionName = $_.CollectionName
            AssignmentID   = $_.UniqueID
        }
    }
}
Invoke-Section -Area $A -Name '04_ClientSettingValues' -Detail -RequiresSection '04_ClientSettings' -RequiredCmdlets 'Get-CMClientSetting' -ScriptBlock {
    $pType = (Get-Command Get-CMClientSetting).Parameters['Setting'].ParameterType
    if ($pType.IsGenericType) { $pType = $pType.GetGenericArguments()[0] }
    $types = @([Enum]::GetNames($pType) | Where-Object { $_ -ne 'All' })
    $lookups = 0
    :settings foreach ($cs in $script:ClientSettings) {
        foreach ($t in $types) {
            if ($QuickTest -and $lookups -ge $sampleLimit.First) { break settings }
            $lookups++
            try { $r = Get-CMClientSetting -Id $cs.SettingsID -Setting $t -ErrorAction Stop }
            catch { Add-SectionIssue ('Client setting {0}, type {1}: {2}' -f $cs.SettingsID, $t, (Get-ReportError $_)); continue }
            if ($null -eq $r) { continue }
            $pairs = if ($r -is [System.Collections.IDictionary]) { $r.GetEnumerator() | ForEach-Object { @{ K = "$($_.Key)"; V = $_.Value } } }
                     else { $r.PSObject.Properties | Where-Object { $script:SkipProps -notcontains $_.Name } | ForEach-Object { @{ K = $_.Name; V = $_.Value } } }
            foreach ($p in $pairs) {
                [pscustomobject]@{ ClientSetting = $cs.Name; Priority = $cs.Priority; SettingType = $t; Key = $p.K; Value = Format-Value $p.V }
            }
        }
    }
}
#endregion

#region ---------- 05 Collections ----------
$A = 'Collections'
$script:Collections = @()
Invoke-Section -Area $A -Name '05_Collections' -RequiredCmdlets 'Get-CMCollection' -ScriptBlock {
    $script:Collections = @(Get-CMCollection | Select-Object @sampleLimit)
    $script:Kpi['Collections'] = $script:Collections.Count
    $script:Collections | ForEach-Object {
        [pscustomobject]@{
            Name                 = $_.Name
            CollectionID         = $_.CollectionID
            Type                 = $CollectionTypes[[int]$_.CollectionType]
            BuiltIn              = ($_.CollectionID -like 'SMS*')
            MemberCount          = $_.MemberCount
            LimitingCollection   = $_.LimitToCollectionName
            LimitingCollectionID = $_.LimitToCollectionID
            RefreshType          = $RefreshTypes[[int]$_.RefreshType]
            MaintenanceWindows   = $_.ServiceWindowsCount
            Variables            = $_.CollectionVariablesCount
            IncludeExcludeCount  = $_.IncludeExcludeCollectionsCount
            FolderPath           = $_.ObjectPath
            Comment              = $_.Comment
            LastMemberChange     = Format-Value $_.LastMemberChangeTime
            LastRefresh          = Format-Value $_.LastRefreshTime
        }
    }
}
Invoke-Section -Area $A -Name '05_CollectionRules' -RequiresSection '05_Collections' -ScriptBlock {
    foreach ($c in $script:Collections) {
        foreach ($r in @($c.CollectionRules)) {
            if ($null -eq $r) { continue }
            $cls = "$($r.SmsProviderObjectPath)"
            if (-not $cls) { $cls = "$($r.ObjectClass)" }
            $kind = switch -Wildcard ($cls) {
                '*RuleQuery*'   { 'Query' }
                '*RuleDirect*'  { 'Direct' }
                '*IncludeColl*' { 'Include' }
                '*ExcludeColl*' { 'Exclude' }
                default         { $cls }
            }
            if ($SkipDeviceList -and ($kind -eq 'Direct' -or $null -ne $r.ResourceID)) { continue }
            [pscustomobject]@{
                Collection   = $c.Name
                CollectionID = $c.CollectionID
                RuleType     = $kind
                RuleName     = $r.RuleName
                Query        = $r.QueryExpression
                ResourceID   = $r.ResourceID
                IncludeID    = $r.IncludeCollectionID
                ExcludeID    = $r.ExcludeCollectionID
            }
        }
    }
}
Invoke-Section -Area $A -Name '05_MaintenanceWindows' -RequiresSection '05_Collections' -RequiredCmdlets 'Get-CMMaintenanceWindow' -ScriptBlock {
    foreach ($c in @($script:Collections | Where-Object { $_.ServiceWindowsCount -gt 0 })) {
        try { $windows = @(Get-CMMaintenanceWindow -CollectionId $c.CollectionID | Select-Object @sampleLimit) }
        catch { Add-SectionIssue ('Maintenance windows for {0}: {1}' -f $c.CollectionID, (Get-ReportError $_)); continue }
        foreach ($mw in $windows) {
            [pscustomobject]@{
                Collection   = $c.Name
                CollectionID = $c.CollectionID
                Name         = $mw.Name
                AppliesTo    = $MwTypes[[int]$mw.ServiceWindowType]
                Enabled      = $mw.IsEnabled
                Schedule     = $mw.Description
                StartTime    = Format-Value $mw.StartTime
                DurationMin  = $mw.Duration
                UTC          = $mw.IsGMT
            }
        }
    }
}
Invoke-Section -Area $A -Name '05_CollectionVariables' -RequiresSection '05_Collections' -RequiredCmdlets 'Get-CMDeviceCollectionVariable' -ScriptBlock {
    foreach ($c in @($script:Collections | Where-Object { $_.CollectionVariablesCount -gt 0 })) {
        try { $variables = @(Get-CMDeviceCollectionVariable -CollectionId $c.CollectionID | Select-Object @sampleLimit) }
        catch { Add-SectionIssue ('Collection variables for {0}: {1}' -f $c.CollectionID, (Get-ReportError $_)); continue }
        foreach ($v in $variables) {
            [pscustomobject]@{
                Collection = $c.Name
                Name       = $v.Name
                Value      = $(if ($v.IsMasked) { '***' } elseif ($IncludeSensitiveData) { $v.Value })
                IsMasked   = $v.IsMasked
            }
        }
    }
}
#endregion

#region ---------- 06 Applications ----------
$A = 'Applications'
$script:Apps = @()
Invoke-Section -Area $A -Name '06_Applications' -RequiredCmdlets 'Get-CMApplication' -ScriptBlock {
    $script:Apps = @(Get-CMApplication -Fast | Where-Object { $_.IsLatest -ne $false } | Select-Object @sampleLimit)
    $rows = @($script:Apps | ForEach-Object {
        [pscustomobject]@{
            Name             = $_.LocalizedDisplayName
            Version          = $_.SoftwareVersion
            Manufacturer     = $_.Manufacturer
            CI_ID            = $_.CI_ID
            DeploymentTypes  = $_.NumberOfDeploymentTypes
            Deployments      = $_.NumberOfDeployments
            DependentTS      = $_.NumberOfDependentTS
            DependentDTs     = $_.NumberOfDependentDTs
            IsDeployed       = $_.IsDeployed
            IsEnabled        = $_.IsEnabled
            IsExpired        = $_.IsExpired
            IsSuperseded     = $_.IsSuperseded
            IsSuperseding    = $_.IsSuperseding
            Unused           = $(if ($null -ne $_.IsDeployed -and $null -ne $_.NumberOfDependentTS -and $null -ne $_.NumberOfDependentDTs) {
                -not $_.IsDeployed -and $_.NumberOfDependentTS -eq 0 -and $_.NumberOfDependentDTs -eq 0
            })
            Categories       = Format-Value $_.LocalizedCategoryInstanceNames
            FolderPath       = $_.ObjectPath
            CreatedBy        = $_.CreatedBy
            DateCreated      = Format-Value $_.DateCreated
            DateLastModified = Format-Value $_.DateLastModified
        }
    })
    $script:Kpi['Applications'] = $rows.Count
    $script:Kpi['Application review candidates (no deployment or TS/DT dependency reported)'] = @($rows | Where-Object Unused).Count
    $script:Kpi['Applications with unknown deployment or dependency data'] = @($rows | Where-Object { $null -eq $_.Unused }).Count
    $rows
}
Invoke-Section -Area $A -Name '06_DeploymentTypes' -Detail -RequiresSection '06_Applications' -RequiredCmdlets 'Get-CMDeploymentType' -ScriptBlock {
    $i = 0
    foreach ($app in $script:Apps) {
        $i++
        if (-not $QuickTest) {
            Write-Progress -Activity 'Deployment types' -Status $app.LocalizedDisplayName -PercentComplete (100 * $i / [math]::Max(1, $script:Apps.Count))
        }
        try { $dts = @(Get-CMDeploymentType -InputObject $app | Select-Object @sampleLimit) }
        catch { Add-SectionIssue ('Deployment types for application {0}: {1}' -f $app.CI_ID, (Get-ReportError $_)); continue }
        foreach ($dt in $dts) {
            $obj = '{0} / {1}' -f $app.LocalizedDisplayName, $dt.LocalizedDisplayName
            $x = $null
            $xmlText = $null
            try {
                $xmlText = $dt.SDMPackageXML
                if (-not $xmlText) { Add-SectionIssue ('Deployment type {0} has no XML' -f $dt.CI_ID) }
                else { $x = [xml]$xmlText }
            }
            catch { Add-SectionIssue ('Deployment type {0} XML: {1}' -f $dt.CI_ID, (Get-ReportError $_)) }
            $xmlFile = 'DT_{0}_{1}_{2}.xml' -f $app.CI_ID, $dt.CI_ID, (Get-SafeName $dt.LocalizedDisplayName)
            [void](Save-RawText $RawXml $xmlFile $xmlText)

            $install   = Get-ActionArg $x 'InstallAction' 'InstallCommandLine'
            $uninstall = Get-ActionArg $x 'UninstallAction' 'InstallCommandLine'
            $provider  = Get-XmlText $x "//*[local-name()='DetectAction']/*[local-name()='Provider']"
            $detScript = Get-ActionArg $x 'DetectAction' 'ScriptBody'
            $detType   = Get-ActionArg $x 'DetectAction' 'ScriptType'
            $method    = Get-ActionArg $x 'DetectAction' 'MethodBody'
            $productCode = Get-ActionArg $x 'DetectAction' 'ProductCode'

            $detection = $null; $detValues = $null
            if ($method) {
                try {
                    $mb = [xml]$method
                    $detection = (@($mb.SelectNodes("//*[local-name()='Settings']/*") | ForEach-Object {
                        $parts = @($_.SelectNodes('.//text()') | ForEach-Object { $_.Value.Trim() } | Where-Object { $_ })
                        '{0}: {1}' -f $_.LocalName, ($parts -join ' \ ')
                    }) -join ' | ')
                    $ops  = Get-XmlTexts $mb "//*[local-name()='Expression']/*[local-name()='Operator']" ','
                    $vals = Get-XmlTexts $mb "//*[local-name()='ConstantValue']/@Value" ','
                    $detValues = ('Operators: {0}; Values: {1}' -f $ops, $vals)
                }
                catch { Add-SectionIssue ('Deployment type {0} detection XML: {1}' -f $dt.CI_ID, (Get-ReportError $_)) }
            }
            if ($detScript) {
                $ext = Get-ScriptExtension $detType
                $file = 'Detection_{0}_{1}_{2}{3}' -f $app.CI_ID, $dt.CI_ID, (Get-SafeName $dt.LocalizedDisplayName), $ext
                if (Save-RawText $RawScripts $file $detScript) { $detection = 'Script: Raw\Scripts\' + $file }
                Add-Corpus 'Application' $obj 'DetectionScript' $detScript
            }
            Add-Corpus 'Application' $obj 'InstallCommandLine' $install
            Add-Corpus 'Application' $obj 'UninstallCommandLine' $uninstall

            [pscustomobject]@{
                Application         = $app.LocalizedDisplayName
                DeploymentType      = $dt.LocalizedDisplayName
                Technology          = $dt.Technology
                Priority            = $dt.PriorityInLatestApp
                InstallCommand      = $install
                UninstallCommand    = $uninstall
                ContentLocation     = Get-XmlText $x "//*[local-name()='Content']/*[local-name()='Location']"
                ExecutionContext    = Get-ActionArg $x 'InstallAction' 'ExecutionContext'
                RequiresLogOn       = Get-ActionArg $x 'InstallAction' 'RequiresLogOn'
                UserInteraction     = Get-ActionArg $x 'InstallAction' 'UserInteractionMode'
                PostInstallBehavior = Get-ActionArg $x 'InstallAction' 'PostInstallBehavior'
                MaxExecuteTimeMin   = Get-ActionArg $x 'InstallAction' 'MaxExecuteTime'
                RunAs32Bit          = Get-ActionArg $x 'InstallAction' 'RunAs32Bit'
                DetectionProvider   = $provider
                MsiProductCode      = $productCode
                HasScriptDetection  = [bool]$detScript
                Detection           = $detection
                DetectionRule       = $detValues
                Requirements        = Get-XmlTexts $x "//*[local-name()='DeploymentType']/*[local-name()='Requirements']//*[local-name()='Annotation']/*[local-name()='DisplayName']/@Text"
                Dependencies        = Get-XmlTexts $x "//*[local-name()='Dependencies']//*[local-name()='Annotation']/*[local-name()='DisplayName']/@Text"
                SupersedesCount     = $(if ($x) { @($x.SelectNodes("//*[local-name()='Supersedes']//*[local-name()='DeploymentTypeReference']")).Count } else { $null })
            }
        }
    }
    if (-not $QuickTest) { Write-Progress -Activity 'Deployment types' -Completed }
}
#endregion

#region ---------- 07 Deployments ----------
$A = 'Deployments'
Invoke-Section -Area $A -Name '07_Deployments' -RequiredCmdlets 'Get-CMDeployment' -ScriptBlock {
    $rows = @(Get-CMDeployment | Select-Object @sampleLimit | ForEach-Object {
        [pscustomobject]@{
            Software          = $_.SoftwareName
            FeatureType       = $(if ($FeatureTypes.ContainsKey([int]$_.FeatureType)) { $FeatureTypes[[int]$_.FeatureType] } else { $_.FeatureType })
            Intent            = $Intents[[int]$_.DeploymentIntent]
            Collection        = $_.CollectionName
            CollectionID      = $_.CollectionID
            BroadTarget       = ($_.CollectionID -in @('SMS00001', 'SMS00002', 'SMS00004'))
            DeploymentTime    = Format-Value $_.DeploymentTime
            Deadline          = Format-Value $_.EnforcementDeadline
            Targeted          = $_.NumberTargeted
            Success           = $_.NumberSuccess
            InProgress        = $_.NumberInProgress
            Errors            = $_.NumberErrors
            Unknown           = $_.NumberUnknown
            Other             = $_.NumberOther
            DeploymentID      = $_.DeploymentID
        }
    })
    $script:Kpi['Deployments'] = $rows.Count
    $script:Kpi['Deployments to All Systems/All Users'] = @($rows | Where-Object BroadTarget).Count
    $rows
}
#endregion

#region ---------- 08 Packages ----------
$A = 'Packages'
Invoke-Section -Area $A -Name '08_Packages' -RequiredCmdlets 'Get-CMPackage' -ScriptBlock {
    Get-CMPackage -Fast | Select-Object Name, PackageID, Version, Manufacturer, Language, PkgSourcePath,
        @{n = 'SourceDate'; e = { Format-Value $_.SourceDate } }, @{n = 'LastRefresh'; e = { Format-Value $_.LastRefreshTime } }, ObjectPath, Description
}
Invoke-Section -Area $A -Name '08_Programs' -RequiredCmdlets 'Get-CMProgram' -ScriptBlock {
    Get-CMProgram | ForEach-Object {
        Add-Corpus 'Program' ('{0} / {1}' -f $_.PackageName, $_.ProgramName) 'CommandLine' $_.CommandLine
        [pscustomobject]@{
            Package     = $_.PackageName
            PackageID   = $_.PackageID
            Program     = $_.ProgramName
            CommandLine = $_.CommandLine
            WorkingDir  = $_.WorkingDirectory
            DurationMin = $_.Duration
            ProgramFlags = $_.ProgramFlags
            Comment     = $_.Comment
        }
    }
}
#endregion

#region ---------- 09 OSD ----------
$A = 'OSD'
$script:TaskSequences = @()
Invoke-Section -Area $A -Name '09_TaskSequences' -RequiredCmdlets 'Get-CMTaskSequence' -ScriptBlock {
    $script:TaskSequences = @(Get-CMTaskSequence -Fast | Select-Object @sampleLimit)
    $script:TaskSequences | Select-Object Name, PackageID, Description, BootImageID, TsEnabled, ReferencesCount,
        @{n = 'LastRefresh'; e = { Format-Value $_.LastRefreshTime } }, ObjectPath
}
Invoke-Section -Area $A -Name '09_TaskSequenceSteps' -Detail -RequiresSection '09_TaskSequences' -RequiredCmdlets 'Get-CMTaskSequenceStep' -ScriptBlock {
    foreach ($ts in $script:TaskSequences) {
        try {
            $full  = Get-CMTaskSequence -TaskSequencePackageId $ts.PackageID
            $steps = @(Get-CMTaskSequenceStep -InputObject $full | Select-Object @sampleLimit)
        }
        catch { Add-SectionIssue ('Task sequence {0}: {1}' -f $ts.PackageID, (Get-ReportError $_)); continue }
        $n = 0
        foreach ($s in $steps) {
            $n++
            $type = "$($s.SmsProviderObjectPath)"; if (-not $type) { $type = "$($s.ObjectClass)" }
            $cmd = $null
            try { $cmd = $s.CommandLine }
            catch { Add-SectionIssue ('Task sequence {0}, step {1}: {2}' -f $ts.PackageID, $n, (Get-ReportError $_)) }
            Add-Corpus 'TaskSequence' ('{0} / {1}' -f $ts.Name, $s.Name) 'CommandLine' $cmd
            [pscustomobject]@{
                TaskSequence    = $ts.Name
                Order           = $n
                Step            = $s.Name
                Type            = $type
                Enabled         = $s.Enabled
                ContinueOnError = $s.ContinueOnError
                CommandLine     = $cmd
                Description     = $s.Description
            }
        }
    }
}
Invoke-Section -Area $A -Name '09_BootImages' -RequiredCmdlets 'Get-CMBootImage' -ScriptBlock {
    Get-CMBootImage | Select-Object Name, PackageID, Architecture, ImageOSVersion, PkgSourcePath, EnableLabShell, @{n = 'LastRefresh'; e = { Format-Value $_.LastRefreshTime } }
}
Invoke-Section -Area $A -Name '09_OSImages' -RequiredCmdlets 'Get-CMOperatingSystemImage' -ScriptBlock {
    Get-CMOperatingSystemImage | Select-Object Name, PackageID, Version, ImageOSVersion, Architecture, PkgSourcePath, @{n = 'LastRefresh'; e = { Format-Value $_.LastRefreshTime } }
}
$upgradePackageCmdlets = @('Get-CMOperatingSystemUpgradePackage', 'Get-CMOperatingSystemInstaller')
Invoke-Section -Area $A -Name '09_OSUpgradePackages' -OneOfCmdlets $upgradePackageCmdlets -ScriptBlock {
    $cmdlet = Get-Command -Name $upgradePackageCmdlets -ErrorAction SilentlyContinue | Select-Object -First 1
    & $cmdlet | Select-Object Name, PackageID, Version, ImageOSVersion, PkgSourcePath
}
Invoke-Section -Area $A -Name '09_DriverPackages' -RequiredCmdlets 'Get-CMDriverPackage' -ScriptBlock {
    Get-CMDriverPackage -Fast | Select-Object Name, PackageID, Version, Manufacturer, PkgSourcePath, ObjectPath, @{n = 'LastRefresh'; e = { Format-Value $_.LastRefreshTime } }
}
#endregion

#region ---------- 10 Software updates ----------
$A = 'Software updates'
Invoke-Section -Area $A -Name '10_SoftwareUpdateGroups' -RequiredCmdlets 'Get-CMSoftwareUpdateGroup' -ScriptBlock {
    Get-CMSoftwareUpdateGroup | ForEach-Object {
        [pscustomobject]@{
            Name         = $_.LocalizedDisplayName
            CI_ID        = $_.CI_ID
            Updates      = $_.Updates.Count
            IsDeployed   = $_.IsDeployed
            IsExpired    = $_.IsExpired
            ContainsExpiredOrSuperseded = $_.ContainsExpiredOrSupersededUpdates
            CreatedBy    = $_.CreatedBy
            DateCreated  = Format-Value $_.DateCreated
            DateLastModified = Format-Value $_.DateLastModified
        }
    }
}
Invoke-Section -Area $A -Name '10_AutomaticDeploymentRules' -RequiredCmdlets 'Get-CMSoftwareUpdateAutoDeploymentRule' -ScriptBlock {
    Get-CMSoftwareUpdateAutoDeploymentRule | ForEach-Object {
        $base = '{0}_{1}' -f $_.AutoDeploymentID, (Get-SafeName $_.Name)
        $files = foreach ($part in 'UpdateRuleXML', 'DeploymentTemplate', 'AutoDeploymentProperties') {
            $file = "ADR_${base}_$part.xml"
            if (Save-RawText $RawXml $file $_.$part) { "Raw\Xml\$file" }
        }
        [pscustomobject]@{
            Name           = $_.Name
            Enabled        = $_.AutoDeploymentEnabled
            CollectionID   = $_.CollectionID
            LastRunTime    = Format-Value $_.LastRunTime
            LastErrorCode  = $_.LastErrorCode
            LastErrorTime  = Format-Value $_.LastErrorTime
            Schedule       = $_.Schedule
            Description    = $_.Description
            RawXml         = $files -join ' | '
        }
    }
}
Invoke-Section -Area $A -Name '10_SUDeploymentPackages' -RequiredCmdlets 'Get-CMSoftwareUpdateDeploymentPackage' -ScriptBlock {
    Get-CMSoftwareUpdateDeploymentPackage | Select-Object Name, PackageID, PkgSourcePath, PackageSize, @{n = 'LastRefresh'; e = { Format-Value $_.LastRefreshTime } }
}
Invoke-Section -Area $A -Name '10_SubscribedProductsAndClassifications' -RequiredCmdlets 'Get-CMSoftwareUpdateCategory' -ScriptBlock {
    Get-CMSoftwareUpdateCategory | Where-Object { $_.IsSubscribed } | Select-Object @sampleLimit |
        Select-Object @{n = 'Type'; e = { $_.CategoryTypeName } }, @{n = 'Name'; e = { $_.LocalizedCategoryInstanceName } } | Sort-Object Type, Name
}
Invoke-Section -Area $A -Name '10_SUSyncStatus' -RequiredCmdlets 'Get-CMSoftwareUpdateSyncStatus' -ScriptBlock {
    Get-CMSoftwareUpdateSyncStatus | ConvertTo-FlatObject
}
Invoke-Section -Area $A -Name '10_WindowsServicingPlans' -RequiredCmdlets 'Get-CMWindowsServicingPlan' -ScriptBlock {
    Get-CMWindowsServicingPlan | ConvertTo-FlatObject -Exclude 'UpdateRuleXML', 'DeploymentTemplate', 'AutoDeploymentProperties'
}
Invoke-Section -Area $A -Name '10_ThirdPartyUpdateCatalogs' -RequiredCmdlets 'Get-CMThirdPartyUpdateCatalog' -ScriptBlock {
    Get-CMThirdPartyUpdateCatalog | ConvertTo-FlatObject
}
#endregion

#region ---------- 11 Compliance ----------
$A = 'Compliance'
$script:CIs = @()
Invoke-Section -Area $A -Name '11_ConfigurationItems' -RequiredCmdlets 'Get-CMConfigurationItem' -ScriptBlock {
    $script:CIs = @(Get-CMConfigurationItem -Fast | Select-Object @sampleLimit)
    $script:CIs | Select-Object @{n = 'Name'; e = { $_.LocalizedDisplayName } }, CI_ID, ModelName, CIType_ID, CIVersion, IsUserDefined,
        IsAssigned, IsEnabled, IsExpired, LocalizedDescription, ObjectPath, CreatedBy, LastModifiedBy,
        @{n = 'DateCreated'; e = { Format-Value $_.DateCreated } }, @{n = 'DateLastModified'; e = { Format-Value $_.DateLastModified } }
}
Invoke-Section -Area $A -Name '11_ConfigurationItemSettings' -Detail -RequiresSection '11_ConfigurationItems' -RequiredCmdlets 'Get-CMConfigurationItem' -ScriptBlock {
    $getDefinition = Get-Command -Name Get-CMConfigurationItemXMLDefinition -ErrorAction SilentlyContinue
    foreach ($ci in ($script:CIs | Where-Object { $_.IsUserDefined -ne $false })) {
        $ciName = $ci.LocalizedDisplayName
        try {
            $xmlText = if ($getDefinition) { Get-CMConfigurationItemXMLDefinition -Id $ci.CI_ID }
                       else { (Get-CMConfigurationItem -Id $ci.CI_ID).SDMPackageXML }
            if ([string]::IsNullOrWhiteSpace($xmlText)) { Add-SectionIssue ('Configuration item {0} has no XML' -f $ci.CI_ID); continue }
            $x = [xml]$xmlText
            $settings = $x.SelectNodes("//*[local-name()='Settings']//*[*[local-name()='Annotation']]")
            $ruleCount = $x.SelectNodes("//*[local-name()='Rules']/*[local-name()='Rule']").Count
        }
        catch { Add-SectionIssue ('Configuration item {0} XML: {1}' -f $ci.CI_ID, (Get-ReportError $_)); continue }
        try { [void](Save-RawText $RawXml ('CI_{0}_{1}.xml' -f $ci.CI_ID, (Get-SafeName $ciName)) $xmlText) }
        catch { Add-SectionIssue ('Configuration item {0} XML export: {1}' -f $ci.CI_ID, (Get-ReportError $_)) }
        $settingIndex = 0
        foreach ($s in $settings) {
            $settingIndex++
            try {
                $sName = Get-XmlText $s "./*[local-name()='Annotation']/*[local-name()='DisplayName']/@Text"
                if (-not $sName) { $sName = Get-XmlText $s "./*[local-name()='Annotation']/*[local-name()='DisplayName']" }
                $disc = Get-XmlText $s ".//*[local-name()='DiscoveryScriptBody']"
                $rem = Get-XmlText $s ".//*[local-name()='RemediationScriptBody']"
                $sType = Get-XmlText $s ".//*[local-name()='DiscoveryScriptBody']/@ScriptType"
                $ext = Get-ScriptExtension $(if ($sType) { $sType } else { 'PowerShell' })
                $files = @()
                if ($disc) {
                    $f = 'CI_{0}_{1}_{2}_Discovery{3}' -f $ci.CI_ID, $settingIndex, (Get-SafeName $sName 40), $ext
                    if (Save-RawText $RawScripts $f $disc) { $files += $f }
                    Add-Corpus 'ConfigurationItem' "$ciName / $sName" 'DiscoveryScript' $disc
                }
                if ($rem) {
                    $f = 'CI_{0}_{1}_{2}_Remediation{3}' -f $ci.CI_ID, $settingIndex, (Get-SafeName $sName 40), $ext
                    if (Save-RawText $RawScripts $f $rem) { $files += $f }
                    Add-Corpus 'ConfigurationItem' "$ciName / $sName" 'RemediationScript' $rem
                }
                Add-Corpus 'ConfigurationItem' $ciName 'Setting' ('{0} {1}' -f $sName, $s.InnerText)
                [pscustomobject]@{
                    ConfigurationItem = $ciName
                    CI_ID = $ci.CI_ID
                    Setting = $sName
                    SettingType = $s.LocalName
                    DataType = $s.GetAttribute('DataType')
                    HasDiscoveryScript = [bool]$disc
                    HasRemediationScript = [bool]$rem
                    Location = Get-XmlTexts $s ".//*[local-name()='Key' or local-name()='ValueName' or local-name()='Path' or local-name()='Filter' or local-name()='Query' or local-name()='Namespace' or local-name()='Class' or local-name()='Property']" ' \ '
                    Scripts = $files -join ' | '
                    RulesInCI = $ruleCount
                }
            }
            catch { Add-SectionIssue ('Configuration item {0}, setting {1}: {2}' -f $ci.CI_ID, $settingIndex, (Get-ReportError $_)) }
        }
    }
}
Invoke-Section -Area $A -Name '11_Baselines' -RequiredCmdlets 'Get-CMBaseline' -ScriptBlock {
    Get-CMBaseline -Fast | Select-Object @{n = 'Name'; e = { $_.LocalizedDisplayName } }, CI_ID, CIVersion, IsAssigned, IsEnabled,
        LocalizedDescription, ObjectPath, CreatedBy, @{n = 'DateLastModified'; e = { Format-Value $_.DateLastModified } }
}
Invoke-Section -Area $A -Name '11_BaselineDeployments' -RequiredCmdlets 'Get-CMBaselineDeployment' -ScriptBlock {
    Get-CMBaselineDeployment | Select-Object AssignmentName, AssignmentID, CollectionName, TargetCollectionID, ApplyToSubTargets,
        @{n = 'Remediate'; e = { $_.ApplyRemediation } }, @{n = 'Start'; e = { Format-Value $_.StartTime } }, EvaluationSchedule, Enabled
}
#endregion

#region ---------- 12 Endpoint Protection and security policies ----------
$A = 'Endpoint Protection'
Invoke-Section -Area $A -Name '12_AntimalwarePolicies' -RequiredCmdlets 'Get-CMAntimalwarePolicy' -ScriptBlock {
    Get-CMAntimalwarePolicy | Select-Object Name, SettingsID, Priority, AssignmentCount, Description, LastModifiedBy, @{n = 'DateModified'; e = { Format-Value $_.DateModified } }
}
Invoke-Section -Area $A -Name '12_FirewallPolicies' -RequiredCmdlets 'Get-CMWindowsFirewallPolicy' -ScriptBlock {
    Get-CMWindowsFirewallPolicy | ForEach-Object {
        [void](Save-RawText $RawXml ('Firewall_{0}_{1}.xml' -f $_.CI_ID, (Get-SafeName $_.LocalizedDisplayName)) $_.SDMPackageXML)
        $_ | ConvertTo-FlatObject
    }
}
$configurationPolicyCommand = Get-Command -Name Get-CMConfigurationPolicy -ErrorAction SilentlyContinue
$script:ConfigurationPolicies = @()
Invoke-Section -Area $A -Name '12_AllConfigurationPolicies' -RequiresCim:(-not $configurationPolicyCommand) -ScriptBlock {
    $script:ConfigurationPolicies = @(if ($configurationPolicyCommand) { Get-CMConfigurationPolicy -Fast | Where-Object { $_.IsLatest -ne $false } | Select-Object @sampleLimit }
                                     else { Get-SmsInstance -ClassName 'SMS_ConfigurationPolicy' -Filter 'IsLatest=1' })
    $script:ConfigurationPolicies |
        Select-Object @{n = 'Name'; e = { $_.LocalizedDisplayName } }, CI_ID, ModelName, @{n = 'Categories'; e = { Format-Value $_.LocalizedCategoryInstanceNames } },
            IsAssigned, IsEnabled, IsExpired, CreatedBy, LastModifiedBy, DateCreated, DateLastModified
}
Invoke-Section -Area $A -Name '12_ExploitGuardPolicies' -RequiresSection '12_AllConfigurationPolicies' `
    -EmptyDetail 'No policy metadata matched Exploit Guard. If the console lists policies, pass their exact names with -ExploitGuardPolicyName.' -ScriptBlock {
    $exploitGuardPattern = '(?i)Exploit[\s_-]*Guard'
    $matchedNames = @{}
    foreach ($policy in $script:ConfigurationPolicies) {
        $policyName = [string]$policy.LocalizedDisplayName
        $policyType = @($policy.CategoryInstance_UniqueIDs; $policy.LocalizedCategoryInstanceNames; $policy.ModelName) -join ' '
        $matchEvidence = if ($policyName -in $ExploitGuardPolicyName) { 'Name supplied from console' }
                         elseif ($policyType -match $exploitGuardPattern) { 'Exploit Guard category or model match' }
                         elseif ($policyName -match $exploitGuardPattern) { 'Possible match by display name' }
        if (-not $matchEvidence) { continue }
        if ($policyName) { $matchedNames[$policyName] = $true }
        if ($IncludeSensitiveData -and $configurationPolicyCommand) {
            try {
                $definition = Get-CMConfigurationPolicy -Id $policy.CI_ID
                [void](Save-RawText $RawXml ('ExploitGuard_{0}_{1}.xml' -f $policy.CI_ID, (Get-SafeName $policyName)) $definition.SDMPackageXML)
            }
            catch { Add-SectionIssue ('Exploit Guard policy {0} XML: {1}' -f $policy.CI_ID, (Get-ReportError $_)) }
        }
        [pscustomobject]@{
            LocalizedDisplayName = $policyName
            CI_ID = $policy.CI_ID
            ModelName = $policy.ModelName
            IsAssigned = $policy.IsAssigned
            IsEnabled = $policy.IsEnabled
            MatchEvidence = $matchEvidence
            DateLastModified = Format-Value $policy.DateLastModified
        }
    }
    $missingNames = @($ExploitGuardPolicyName | Where-Object { -not $matchedNames.ContainsKey($_) })
    if ($missingNames.Count -and -not $QuickTest) { Add-SectionIssue ('{0} supplied Exploit Guard policy names were not returned by the provider.' -f $missingNames.Count) }
}
#endregion

#region ---------- 13 BitLocker ----------
$A = 'BitLocker'
Invoke-Section -Area $A -Name '13_BitLockerPolicies' -RequiredCmdlets 'Get-CMBlmSetting' -ScriptBlock {
    Get-CMBlmSetting | ForEach-Object {
        $name = $_.LocalizedDisplayName
        $file = 'BitLocker_{0}_{1}.xml' -f $_.CI_ID, (Get-SafeName $name)
        $saved = Save-RawText $RawXml $file $_.SDMPackageXML
        [pscustomobject]@{
            Name        = $name
            CI_ID       = $_.CI_ID
            IsAssigned  = $_.IsAssigned
            Description = $_.LocalizedDescription
            ModifiedBy  = $_.LastModifiedBy
            Modified    = Format-Value $_.DateLastModified
            RawXml      = $(if ($saved) { "Raw\Xml\$file" })
        }
    }
}
$script:Kpi['BitLocker C: protection (devices with known status)'] = 'Unknown'
$script:Kpi['BitLocker C: devices with unknown status'] = 'Unknown'
$script:Kpi['BitLocker C: known status coverage (visible All Systems records)'] = 'Unknown'
Invoke-Section -Area $A -Name '13_BitLockerVolumeStatus' -RequiresCim -SuppressCsv:$SkipDeviceList -ScriptBlock {
    $vols = @(Get-SmsInstance -ClassName 'SMS_G_System_ENCRYPTABLE_VOLUME' -Property 'ResourceID', 'DriveLetter', 'ProtectionStatus', 'PersistentVolumeID' | ForEach-Object {
        [pscustomobject]@{
            Device           = Get-DeviceName $_.ResourceID
            ResourceID       = $_.ResourceID
            DriveLetter      = $_.DriveLetter
            ProtectionStatus = $(if ([string]$_.ProtectionStatus -in @('0', '1', '2')) { $BitLockerStatus[[int]$_.ProtectionStatus] } else { 'Unknown' })
            PersistentVolumeID = $_.PersistentVolumeID
        }
    })
    $deviceStatus = @{}
    foreach ($group in ($vols | Where-Object { $_.DriveLetter -eq 'C:' -and $null -ne $_.ResourceID } | Group-Object ResourceID)) {
        $statuses = @($group.Group.ProtectionStatus | Select-Object -Unique)
        $deviceStatus[$group.Name] = if ($statuses.Count -eq 1) { $statuses[0] } else { 'Unknown' }
    }
    $known = @($deviceStatus.Keys | Where-Object { $deviceStatus[$_] -ne 'Unknown' })
    if ($known.Count) {
        $on = @($known | Where-Object { $deviceStatus[$_] -eq 'Protection on' }).Count
        $script:Kpi['BitLocker C: protection (devices with known status)'] = '{0} of {1} ({2:N0} %)' -f $on, $known.Count, (100 * $on / $known.Count)
    }
    if ($deviceStatus.Count) { $script:Kpi['BitLocker C: devices with unknown status'] = $deviceStatus.Count - $known.Count }
    if ($script:DeviceMap.Count) {
        $visibleKnown = @($known | Where-Object { $script:DeviceMap.ContainsKey($_) }).Count
        $script:Kpi['BitLocker C: known status coverage (visible All Systems records)'] = '{0} of {1}' -f $visibleKnown, $script:DeviceMap.Count
    }
    $vols
}
#endregion

#region ---------- 14 Co-management and cloud ----------
$A = 'Co-management'
Invoke-Section -Area $A -Name '14_CoManagementPolicy' -RequiredCmdlets 'Get-CMConfigurationPolicy' -ScriptBlock {
    $policies = @(Get-CMConfigurationPolicy -Fast | Where-Object {
        $_.CategoryInstance_UniqueIDs -contains 'SettingsAndPolicy:SMS_CoManagementSettings' -or
        $_.LocalizedDisplayName -in @('CoMgmtSettingsProd', 'CoMgmtSettingsPilot')
    } | Select-Object @sampleLimit)
    foreach ($policy in $policies) {
        try { $fullPolicy = Get-CMConfigurationPolicy -Id $policy.CI_ID }
        catch { Add-SectionIssue ('Co-management policy {0}: {1}' -f $policy.CI_ID, (Get-ReportError $_)); continue }
        $xmlText = [string]$fullPolicy.SDMPackageXML
        $name = $policy.LocalizedDisplayName
        $file = 'CoManagement_{0}_{1}.xml' -f $policy.CI_ID, (Get-SafeName $name)
        $saved = Save-RawText $RawXml $file $xmlText
        # Best-effort read of the workload value from the policy XML (setting containing "Capabilit").
        $flag = $null
        $m = [regex]::Match($xmlText, '(?is)Capabilit[^<]{0,200}?<[^>]*ConstantValue[^>]*Value="(\d+)"')
        if (-not $m.Success) { $m = [regex]::Match($xmlText, '(?is)Capabilit\w*"?[^>]*?Value="(\d+)"') }
        if ($m.Success) { $flag = $m.Groups[1].Value }
        else { Add-SectionIssue ('Workload value unavailable for policy {0}' -f $policy.CI_ID) }
        [pscustomobject]@{
            Name                 = $name
            CI_ID                = $policy.CI_ID
            IsAssigned           = $policy.IsAssigned
            WorkloadValue        = $flag
            WorkloadsToIntune    = ConvertFrom-WorkloadFlag $flag
            Note                 = 'Workloads are read best-effort from the policy XML. Verify in the console (Cloud Attach > Workloads).'
            Modified             = Format-Value $policy.DateLastModified
            RawXml               = $(if ($saved) { "Raw\Xml\$file" })
        }
    }
}
$script:Kpi['Co-managed devices (reported state)'] = 'Unknown'
$script:Kpi['Co-management devices with unknown state'] = 'Unknown'
Invoke-Section -Area $A -Name '14_CoManagementDeviceState' -RequiresCim -SuppressCsv:$SkipDeviceList -ScriptBlock {
    $states = @(Get-SmsInstance -ClassName 'SMS_Client_ComanagementState' | ForEach-Object {
        $row = $_ | ConvertTo-FlatObject
        $row | Add-Member -NotePropertyName Device -NotePropertyValue (Get-DeviceName $_.ResourceId) -Force
        $enrolled = [string]$_.MDMEnrolled
        $policyPresent = [string]$_.ComgmtPolicyPresent
        $status = if ($enrolled -in @('1', 'True') -and $policyPresent -in @('1', 'True')) { 'Co-managed' }
                  elseif ($enrolled -in @('0', 'False') -or $policyPresent -in @('0', 'False')) { 'Not co-managed' }
                  else { 'Unknown' }
        $row | Add-Member -NotePropertyName CoManagementStatus -NotePropertyValue $status -Force
        $row | Add-Member -NotePropertyName WorkloadsDecoded -NotePropertyValue (ConvertFrom-WorkloadFlag $_.ComgmtWorkloads) -Force
        $row
    })
    if ($states.Count) {
        $counts = @{ 'Co-managed' = 0; 'Not co-managed' = 0; Unknown = 0 }
        $identified = $states | Where-Object { $null -ne $_.ResourceID }
        foreach ($g in ($identified | Group-Object ResourceID)) {
            $values = @($g.Group.CoManagementStatus | Select-Object -Unique)
            $status = if ($values.Count -eq 1) { $values[0] } else { 'Unknown' }
            $counts[$status]++
        }
        if ($counts['Co-managed'] + $counts['Not co-managed']) { $script:Kpi['Co-managed devices (reported state)'] = $counts['Co-managed'] }
        if ($identified) { $script:Kpi['Co-management devices with unknown state'] = $counts.Unknown }
        if (@($identified).Count -lt $states.Count) { Add-SectionIssue 'Some co-management records have no resource ID and were excluded from device counts.' }
    }
    $states
}
#endregion

#region ---------- 15 Company resource access (removed from CM 2203 onwards) ----------
$A = 'Resource access'
Invoke-Section -Area $A -Name '15_WiFiProfiles' -RequiredCmdlets 'Get-CMWirelessProfileConfigurationItem' -ScriptBlock {
    Get-CMWirelessProfileConfigurationItem | ForEach-Object {
        $raw  = [System.Net.WebUtility]::HtmlDecode("$($_.SDMPackageXML)")
        $name = $_.LocalizedDisplayName
        [void](Save-RawText $RawXml ('WiFi_{0}_{1}.xml' -f $_.CI_ID, (Get-SafeName $name)) $raw)
        $wlan = [regex]::Match($raw, '(?is)<WLANProfile\b[^>]*>.*?</WLANProfile\s*>')
        $profile = $null
        if ($wlan.Success) {
            try { $profile = [xml]$wlan.Value }
            catch { Add-SectionIssue ('Wi-Fi profile {0} XML: {1}' -f $_.CI_ID, (Get-ReportError $_)) }
        } else { Add-SectionIssue ('Wi-Fi profile {0} has no WLAN profile XML' -f $_.CI_ID) }
        [pscustomobject]@{
            Name           = $name
            CI_ID          = $_.CI_ID
            IsAssigned     = $_.IsAssigned
            SSID           = Get-XmlTexts $profile "//*[local-name()='SSID']/*[local-name()='name']"
            Authentication = Get-XmlTexts $profile "//*[local-name()='authEncryption']/*[local-name()='authentication']"
            Encryption     = Get-XmlTexts $profile "//*[local-name()='authEncryption']/*[local-name()='encryption']"
            UseOneX        = Get-XmlTexts $profile "//*[local-name()='authEncryption']/*[local-name()='useOneX']"
            ConnectionMode = Get-XmlText $profile "/*[local-name()='WLANProfile']/*[local-name()='connectionMode']"
        }
    }
}
Invoke-Section -Area $A -Name '15_VpnProfiles' -RequiredCmdlets 'Get-CMVpnProfileConfigurationItem' -ScriptBlock {
    Get-CMVpnProfileConfigurationItem | ForEach-Object {
        [void](Save-RawText $RawXml ('VPN_{0}_{1}.xml' -f $_.CI_ID, (Get-SafeName $_.LocalizedDisplayName)) $_.SDMPackageXML)
        $_ | Select-Object @{n = 'Name'; e = { $_.LocalizedDisplayName } }, CI_ID, IsAssigned, LocalizedDescription, @{n = 'Modified'; e = { Format-Value $_.DateLastModified } }
    }
}
$profileCmdlets = [ordered]@{
    'Get-CMCertificateProfileScep'                     = 'SCEP certificate'
    'Get-CMCertificateProfilePfx'                      = 'PFX certificate'
    'Get-CMCertificateProfileTrustedRootCA'            = 'Trusted root CA'
    'Get-CMRemoteConnectionProfileConfigurationItem'   = 'Remote connection'
    'Get-CMUserDataAndProfileConfigurationItem'        = 'User data and profiles'
    'Get-CMEmailProfile'                               = 'Email profile'
}
Invoke-Section -Area $A -Name '15_CertificateAndOtherProfiles' -OneOfCmdlets @($profileCmdlets.Keys) -ScriptBlock {
    foreach ($cmd in $profileCmdlets.Keys) {
        if (-not (Get-Command -Name $cmd -ErrorAction SilentlyContinue)) { continue }
        try { $profiles = @(& $cmd | Select-Object @sampleLimit) }
        catch { Add-SectionIssue ('{0}: {1}' -f $cmd, (Get-ReportError $_)); continue }
        foreach ($o in $profiles) {
            [pscustomobject]@{
                ProfileType = $profileCmdlets[$cmd]
                Name        = $o.LocalizedDisplayName
                CI_ID       = $o.CI_ID
                IsAssigned  = $o.IsAssigned
                Description = $o.LocalizedDescription
                Modified    = Format-Value $o.DateLastModified
            }
        }
    }
}
#endregion

#region ---------- 16 Run Scripts ----------
$A = 'Run Scripts'
Invoke-Section -Area $A -Name '16_RunScripts' -RequiredCmdlets 'Get-CMScript' -ScriptBlock {
    Get-CMScript | ForEach-Object {
        $body = $null
        if ($_.Script) {
            try { $body = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($_.Script)).TrimStart([char]0xFEFF) }
            catch { $body = "$($_.Script)" }
        }
        $file = $null
        if ($body) {
            $rawFile = 'RunScript_{0}_{1}.ps1' -f $_.ScriptGuid, (Get-SafeName $_.ScriptName)
            if (Save-RawText $RawScripts $rawFile $body) { $file = $rawFile }
            Add-Corpus 'RunScript' $_.ScriptName 'Body' $body
        }
        [pscustomobject]@{
            Name          = $_.ScriptName
            ScriptGuid    = $_.ScriptGuid
            Author        = $_.Author
            ApprovalState = $ScriptApproval[[int]$_.ApprovalState]
            Approver      = $_.Approver
            LastUpdate    = Format-Value $_.LastUpdateTime
            File          = $(if ($file) { "Raw\Scripts\$file" })
        }
    }
}
#endregion

#region ---------- 17 Local administrators ----------
$A = 'Local admins'
Invoke-Section -Area $A -Name '17_LocalAdmin_Traces' -ScriptBlock {
    $hits = foreach ($c in $script:TextCorpus) {
        foreach ($m in [regex]::Matches($c.Text, $LocalAdminPattern)) {
            $start = [math]::Max(0, $m.Index - 80)
            $len   = [math]::Min($c.Text.Length - $start, 200)
            [pscustomobject]@{
                Source  = $c.Source
                Object  = $c.Object
                Field   = $c.Field
                Match   = $m.Value
                Context = $(if ($IncludeSensitiveData) { $c.Text.Substring($start, $len) -replace '\s+', ' ' })
            }
        }
    }
    $hits = @($hits | Sort-Object Source, Object, Field, Match -Unique | Select-Object @sampleLimit)
    $script:Kpi['Local admin/LAPS traces in CM content'] = $hits.Count
    if ($SkipDetails) { Write-Log '17_LocalAdmin_Traces: -SkipDetails reduces coverage (no DT/CI/TS step text).' 'WARN' }
    $hits
}
Invoke-Section -Area $A -Name '17_HardwareInventoryClasses' -RequiresCim -ScriptBlock {
    $pattern = '(?i)ADMIN|LOCALGROUP|LOCAL_GROUP|GROUPMEMBER|GROUP_MEMBER|LAPS'
    # Candidate classes first, so a QuickTest sample still covers them.
    $classes = @(Get-CimClass -CimSession $script:Cim -Namespace $script:Namespace -ClassName 'SMS_G_System_*' -ErrorAction Stop |
        Sort-Object @{ Expression = { $_.CimClassName -match $pattern }; Descending = $true }, CimClassName | Select-Object @sampleLimit)
    foreach ($cl in $classes) {
        $isAdmin = $cl.CimClassName -match $pattern
        $count = $null
        if ($isAdmin -and $IncludeSensitiveData -and -not $SkipDeviceList) {
            try {
                $rows = @(Get-SmsInstance -ClassName $cl.CimClassName | ForEach-Object {
                    $r = $_ | ConvertTo-FlatObject
                    $r | Add-Member -NotePropertyName Device -NotePropertyValue (Get-DeviceName $_.ResourceID) -Force
                    $r
                })
                $count = Export-Data -Name ('17_LocalAdminData_{0}' -f $cl.CimClassName) -Data $rows
                $script:Kpi["Inventory rows in $($cl.CimClassName)"] = $count
            }
            catch { Add-SectionIssue ('{0}: {1}' -f $cl.CimClassName, (Get-ReportError $_)) }
        }
        [pscustomobject]@{ ClassName = $cl.CimClassName; PossibleLocalAdminData = $isAdmin; RowsExported = $count }
    }
}
#endregion
}
finally {
    try {
        if ($changedQueryLimit) {
            try { Set-CMQueryResultMaximum -Maximum $originalQueryLimit; Write-Log ('Query limit restored to {0}' -f $originalQueryLimit) }
            catch { Write-Log ('Could not restore the query limit to {0}: {1}' -f $originalQueryLimit, (Get-ReportError $_)) 'WARN' }
        }
        if ($changedLocation) { Set-Location -LiteralPath $OriginalLocation.Path }
    }
    finally {
        if ($script:Cim) { Remove-CimSession $script:Cim -ErrorAction SilentlyContinue }
        if ($createdDrive) { Remove-PSDrive -Name $SiteCode -PSProvider CMSite -Scope Script -ErrorAction SilentlyContinue }
    }
}

#region ---------- Summary and ZIP ----------
$summaryRows = if ($QuickTest) {
    $script:Summary | Select-Object -Property *, @{Name = 'SampleLimit'; Expression = { $sampleLimit.First } }
} else { $script:Summary }
$summaryRows | Export-Csv -LiteralPath (Join-Path $RunFolder '00_Summary.csv') -NoTypeInformation -Delimiter $Delimiter -Encoding $CsvEncoding

$kpiHtml = ($script:Kpi.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Metric = $_.Key; Value = $_.Value } } | ConvertTo-Html -Fragment) -join "`n"
$areaHtml = ConvertTo-InventoryAreaHtml $script:Summary
$css = @'
body{font-family:Segoe UI,Arial,sans-serif;max-width:76rem;margin:24px auto;padding:0 16px;color:#222}
h1{font-size:24px}h2{font-size:18px;margin-top:28px}h3{font-size:15px;margin:0 0 6px}
a{color:#175cad}.muted{color:#535d68;font-size:14px}.inventory-area{border:1px solid #ccd3db;border-radius:6px;margin:8px 0}
.inventory-area>summary{cursor:pointer;padding:12px 14px;background:#f4f6f9}.inventory-area>summary .muted{margin-left:8px}
.inventory-section{border-top:1px solid #e1e5ea;padding:12px 14px}.inventory-section p{margin:4px 0 10px}
.status{display:inline-block;margin-left:6px;padding:2px 6px;border-radius:4px;background:#edf0f4;color:#344054;font-weight:600;font-size:12px}
.status.ok{background:#def4e5;color:#165332}.status.partial{background:#fff1ce;color:#674100}.status.failed{background:#fde4e4;color:#831717}
.table-scroll{overflow-x:auto}table{border-collapse:collapse}th,td{border:1px solid #ccd3db;padding:5px 9px;font-size:13px;text-align:left;vertical-align:top}
th{background:#f0f3f6}td{overflow-wrap:anywhere}tbody tr:nth-child(even){background:#f8fafc}
'@
$htmlTag = [Net.WebUtility]::HtmlEncode($CustomerTag)
$htmlSite = [Net.WebUtility]::HtmlEncode($SiteCode)
$htmlProvider = if ($ProviderMachineName) { [Net.WebUtility]::HtmlEncode($ProviderMachineName) } else { 'Unverified' }
$exportNote = if ($IncludeSensitiveData) { 'Sensitive export is enabled. Raw XML masking is best effort. Script bodies and detailed text can contain credentials.' }
              else { 'The default export contains selected inventory fields. Review customer-specific details before sharing.' }
$sampleBanner = if ($QuickTest) {
    '<p class="status partial"><strong>Quick test sample.</strong> Up to {0} rows per section. The counts and matches reflect sampled data.</p>' -f $sampleLimit.First
}
$html = @"
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>CM inventory $htmlTag</title><style>$css</style></head>
<body>
<h1>Configuration Manager inventory - $htmlTag</h1>
$sampleBanner
<p>Site $htmlSite, SMS Provider $htmlProvider, run $(Get-Date -Format 'yyyy-MM-dd HH:mm'). Module version $($cmModule.Version).</p>
<p>Counts reflect records returned to the caller. Compare coverage against the intended site scope before relying on totals.</p>
<p><a href="#inventory-areas">Jump to inventory areas</a> &middot; <a href="00_Summary.csv">Section summary CSV</a> &middot; <a href="00_Log.txt">Run log</a></p>
<h2>Key metrics</h2>
$kpiHtml
<h2 id="inventory-areas">Inventory areas</h2>
<p>Expand an area to see collection status, total rows, and up to $HtmlPreviewLimit rows of selected fields per CSV. Open the linked CSV for the full results.</p>
$areaHtml
<p>$exportNote</p>
</body></html>
"@
Set-Content -LiteralPath (Join-Path $RunFolder '00_Summary.html') -Value $html -Encoding UTF8

$failed = @($script:Summary | Where-Object Status -eq 'Failed').Count
$partial = @($script:Summary | Where-Object Status -eq 'Partial').Count
$unavailable = @($script:Summary | Where-Object Status -eq 'Unavailable').Count
$summaryLevel = if ($failed -or $partial -or $unavailable) { 'WARN' } else { 'OK' }
Write-Log ('Done: {0} sections, {1} failed, {2} partial, {3} unavailable. Output: {4}' -f $script:Summary.Count, $failed, $partial, $unavailable, $RunFolder) $summaryLevel

if (-not $NoZip) {
    $zip = "$RunFolder.zip"
    $files = @(Get-ChildItem -LiteralPath $RunFolder | Select-Object -ExpandProperty FullName)
    Compress-Archive -LiteralPath $files -DestinationPath $zip
    Write-Log ('ZIP: {0}' -f $zip) 'OK'
}
#endregion
