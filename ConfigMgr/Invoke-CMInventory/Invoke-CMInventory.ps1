<#
.SYNOPSIS
    Read-only inventory of a Configuration Manager (MECM/SCCM) environment using the ConfigurationManager module.

.DESCRIPTION
    Exports one CSV per area (semicolon-delimited, UTF-8 with BOM for Excel), raw data for deeper
    analysis (sanitized XML, detection/CI/Run Scripts bodies), an HTML summary and a ZIP of everything.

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

    The script only reads. Nothing is changed in the environment.
    Passwords, Wi-Fi keys and BitLocker recovery keys are not exported. Script bodies are exported as-is:
    review Raw\Scripts before sharing the ZIP outside the team.

.PARAMETER SiteCode
    Site code. Auto-detected from an existing CMSite drive if omitted.

.PARAMETER ProviderMachineName
    SMS Provider server. Auto-detected from the CMSite drive if omitted.

.PARAMETER OutputPath
    Root folder for the output. A timestamped subfolder is created per run.

.PARAMETER CustomerTag
    Prefix for the output folder and ZIP, e.g. a customer short code.

.PARAMETER SkipDetails
    Skips the slow per-object parsing (deployment types, CI settings, TS steps, client setting values).

.PARAMETER SkipDeviceList
    Does not write the full device list CSV (summaries are still produced).

.PARAMETER NoZip
    Does not create a ZIP of the output folder.

.EXAMPLE
    .\Invoke-CMInventory.ps1

.EXAMPLE
    .\Invoke-CMInventory.ps1 -SiteCode P01 -ProviderMachineName cm01.contoso.local -CustomerTag k-xyz

.EXAMPLE
    .\Invoke-CMInventory.ps1 -SkipDetails -SkipDeviceList

.NOTES
    Run on a machine with the Configuration Manager console installed, in Windows PowerShell 5.1 (x64)
    or PowerShell 7. Requires at least read access (e.g. Read-only Analyst) with all security scopes,
    plus WMI/DCOM access to the SMS Provider for the status and inventory sections.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$SiteCode,
    [string]$ProviderMachineName,
    [string]$OutputPath = (Join-Path -Path ([Environment]::GetFolderPath('Desktop')) -ChildPath 'CMInventory'),
    [string]$CustomerTag = 'CM',
    [string]$Delimiter = ';',
    [switch]$SkipDetails,
    [switch]$SkipDeviceList,
    [switch]$NoZip
)

$ErrorActionPreference = 'Stop'
$global:CMPSSuppressFastNotUsedCheck = $true

#region ---------- Output setup ----------
$stamp      = Get-Date -Format 'yyyyMMdd-HHmm'
$RunFolder  = Join-Path $OutputPath ('{0}-CMInventory-{1}' -f $CustomerTag, $stamp)
$RawXml     = Join-Path $RunFolder 'Raw\Xml'
$RawScripts = Join-Path $RunFolder 'Raw\Scripts'
foreach ($d in @($RunFolder, $RawXml, $RawScripts)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }

$LogFile     = Join-Path $RunFolder '00_Log.txt'
$CsvEncoding = if ($PSVersionTable.PSVersion.Major -ge 6) { 'utf8BOM' } else { 'UTF8' }

$script:Summary    = New-Object System.Collections.Generic.List[object]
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
    $t = $Text -replace '(?is)(<keyMaterial>).*?(</keyMaterial>)', '$1***$2'
    $t = $t -replace '(?is)(&lt;keyMaterial&gt;).*?(&lt;/keyMaterial&gt;)', '$1***$2'
    $t = $t -replace '(?i)((?:password|pwd|secret)\w*\s*=\s*")[^"]*(")', '$1***$2'
    $t
}

function Save-RawText {
    param([string]$Folder, [string]$FileName, [string]$Content)
    if (-not $Content) { return }
    Set-Content -LiteralPath (Join-Path $Folder $FileName) -Value $Content -Encoding UTF8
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
        $rows | Export-Csv -LiteralPath (Join-Path $RunFolder "$Name.csv") -NoTypeInformation -Delimiter $Delimiter -Encoding $CsvEncoding
    }
    $rows.Count
}

function Invoke-Section {
    param(
        [Parameter(Mandatory)][string]$Area,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [string[]]$RequiredCmdlets = @(),
        [switch]$RequiresCim,
        [switch]$Detail
    )
    $skipReason = $null
    if ($Detail -and $SkipDetails) { $skipReason = 'Skipped (-SkipDetails)' }
    elseif ($RequiresCim -and -not $script:Cim) { $skipReason = 'Skipped (no WMI session to SMS Provider)' }
    else {
        $missing = @($RequiredCmdlets | Where-Object { -not (Get-Command -Name $_ -ErrorAction SilentlyContinue) })
        if ($missing.Count -gt 0) { $skipReason = 'Not in this CM version ({0})' -f ($missing -join ', ') }
    }
    if ($skipReason) {
        Write-Log ('{0}: {1}' -f $Name, $skipReason) 'WARN'
        $script:Summary.Add([pscustomobject]@{ Area = $Area; Section = $Name; Rows = $null; Status = $skipReason; Seconds = 0 })
        return
    }

    Write-Log ('{0} ...' -f $Name)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $data   = & $ScriptBlock
        $count  = Export-Data -Name $Name -Data $data
        $status = 'OK'
        Write-Log ('{0}: {1} rows ({2} s)' -f $Name, $count, [int]$sw.Elapsed.TotalSeconds) 'OK'
    }
    catch {
        $count  = $null
        $status = 'Error: ' + $_.Exception.Message
        Write-Log ('{0}: {1}' -f $Name, $_.Exception.Message) 'ERROR'
    }
    $script:Summary.Add([pscustomobject]@{ Area = $Area; Section = $Name; Rows = $count; Status = $status; Seconds = [int]$sw.Elapsed.TotalSeconds })
}

function Get-SmsInstance {
    param([Parameter(Mandatory)][string]$ClassName, [string]$Filter)
    $p = @{ CimSession = $script:Cim; Namespace = $script:Namespace; ClassName = $ClassName; ErrorAction = 'Stop' }
    if ($Filter) { $p.Filter = $Filter }
    Get-CimInstance @p
}

function Get-IfCmdlet {
    # Runs a parameterless Get-CM* cmdlet if it exists in this CM version, otherwise returns nothing.
    param([string]$Cmdlet, [hashtable]$Params = @{})
    if (Get-Command -Name $Cmdlet -ErrorAction SilentlyContinue) {
        try { & $Cmdlet @Params } catch { Write-Log ('{0}: {1}' -f $Cmdlet, $_.Exception.Message) 'WARN' }
    }
}

function Get-XmlText {
    param($Node, [string]$XPath)
    if (-not $Node) { return $null }
    $n = $Node.SelectSingleNode($XPath)
    if ($n) { $n.InnerText.Trim() }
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
    if ($null -ne $ResourceId -and $script:DeviceMap.ContainsKey([int]$ResourceId)) { $script:DeviceMap[[int]$ResourceId] } else { $null }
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
    if ($null -eq $Value -or "$Value" -notmatch '^\d+$') { return $null }
    $v = [int64]$Value
    (@($CoMgmtWorkloads.Keys | Where-Object { ($v -band $_) -eq $_ } | ForEach-Object { $CoMgmtWorkloads[$_] }) -join ', ')
}

$LocalAdminPattern = '(?i)(net(\.exe)?\s+localgroup|(Add|Remove|Get)-LocalGroupMember|\bAdministrators\b|Administrat\u00f6rer|S-1-5-32-544|\bLAPS\b|AdmPwd|LocalAdmin|Local\s+Admin|Restricted\s*Groups)'
#endregion

#region ---------- Connect ----------
Write-Log ('Output folder: {0}' -f $RunFolder)

if (-not (Get-Module -Name ConfigurationManager)) {
    $modulePath = $null
    if ($env:SMS_ADMIN_UI_PATH) { $modulePath = Join-Path (Split-Path $env:SMS_ADMIN_UI_PATH -Parent) 'ConfigurationManager.psd1' }
    if ($modulePath -and (Test-Path -LiteralPath $modulePath)) { Import-Module $modulePath -ErrorAction Stop }
    else { Import-Module ConfigurationManager -ErrorAction Stop }
}
$cmModule = Get-Module -Name ConfigurationManager
Write-Log ('ConfigurationManager module {0} loaded' -f $cmModule.Version)

if (-not $SiteCode) {
    $drv = Get-PSDrive -PSProvider CMSite -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($drv) { $SiteCode = $drv.Name }
}
if (-not $SiteCode) { throw 'No site code found. Run with -SiteCode and -ProviderMachineName.' }

if (-not (Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue)) {
    if (-not $ProviderMachineName) { throw "No CMSite drive for $SiteCode. Run with -ProviderMachineName." }
    New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $ProviderMachineName -Scope Global | Out-Null
}
if (-not $ProviderMachineName) { $ProviderMachineName = (Get-PSDrive -Name $SiteCode).Root }
$script:Namespace = "root\SMS\site_$SiteCode"

try {
    $script:Cim = New-CimSession -ComputerName $ProviderMachineName -SessionOption (New-CimSessionOption -Protocol Dcom) -ErrorAction Stop
    Write-Log ('WMI session to SMS Provider {0} ({1})' -f $ProviderMachineName, $script:Namespace) 'OK'
}
catch {
    Write-Log ('No WMI session to {0}: {1}. Status/inventory sections will be skipped.' -f $ProviderMachineName, $_.Exception.Message) 'WARN'
}

$OriginalLocation = Get-Location
Set-Location ('{0}:\' -f $SiteCode)
Set-CMQueryResultMaximum -Maximum 100000
#endregion

try {
#region ---------- 01 Site infrastructure ----------
$A = 'Site'
Invoke-Section -Area $A -Name '01_Sites' -RequiredCmdlets 'Get-CMSite' -ScriptBlock {
    $sites = @(Get-CMSite)
    $script:Kpi['Site version'] = (@($sites | ForEach-Object { '{0} {1} (build {2})' -f $_.SiteCode, $_.Version, $_.BuildNumber }) -join '; ')
    $sites | ConvertTo-FlatObject
}
Invoke-Section -Area $A -Name '01_SiteUpdates' -RequiredCmdlets 'Get-CMSiteUpdate' -ScriptBlock {
    Get-CMSiteUpdate -Fast | Select-Object Name, FullVersion, State, DateReleased, Description, PackageGuid
}
Invoke-Section -Area $A -Name '01_SiteSystemRoles' -RequiredCmdlets 'Get-CMSiteRole' -ScriptBlock {
    Get-CMSiteRole | ForEach-Object {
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
        Select-Object SiteCode, @{n = 'Server'; e = { ($_.SiteSystem -replace '^\["Display=\\\\', '' -replace '\\"\].*$', '') } }, Role, Status, PercentFree, BytesTotal, BytesFree, DownSince
}
Invoke-Section -Area $A -Name '01_ComponentStatus' -RequiresCim -ScriptBlock {
    Get-SmsInstance -ClassName 'SMS_ComponentSummarizer' -Filter "TallyInterval='0001128000100008'" |
        Select-Object SiteCode, MachineName, ComponentName, Status, State, Errors, Warnings, Infos, LastContacted
}
Invoke-Section -Area $A -Name '01_SiteMaintenanceTasks' -RequiredCmdlets 'Get-CMSiteMaintenanceTask' -ScriptBlock {
    Get-CMSiteMaintenanceTask -SiteCode $SiteCode | ConvertTo-FlatObject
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
    foreach ($dm in @(Get-CMDiscoveryMethod)) {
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
Write-Log '03_Devices: reading device list (used by later sections) ...'
$script:Devices = @()
try {
    $script:Devices = @(Get-CMDevice -Fast)
    foreach ($d in $script:Devices) { if ($null -ne $d.ResourceID) { $script:DeviceMap[[int]$d.ResourceID] = $d.Name } }
}
catch { Write-Log ('Get-CMDevice: {0}' -f $_.Exception.Message) 'ERROR' }

$clients = @($script:Devices | Where-Object { $_.IsClient })
$script:Kpi['Devices (all records)'] = $script:Devices.Count
$script:Kpi['Devices with client']   = $clients.Count
$script:Kpi['Active clients']        = @($clients | Where-Object { $_.ClientActiveStatus -eq 1 -or $_.IsActive }).Count
$script:Kpi['Co-managed devices']    = @($script:Devices | Where-Object { $_.CoManaged }).Count

if (-not $SkipDeviceList) {
    Invoke-Section -Area $A -Name '03_Devices' -ScriptBlock {
        $script:Devices | Select-Object Name, ResourceID, IsClient, IsActive, ClientActiveStatus, ClientVersion, DeviceOS, DeviceOSBuild,
            Domain, ADSiteName, SiteCode, CoManaged, IsVirtualMachine, PrimaryUser, UserName, DeviceOwner,
            @{n = 'LastActiveTime'; e = { Format-Value $_.LastActiveTime } }, @{n = 'LastPolicyRequest'; e = { Format-Value $_.LastPolicyRequest } },
            @{n = 'LastDDR'; e = { Format-Value $_.LastDDR } }, @{n = 'LastHardwareScan'; e = { Format-Value $_.LastHardwareScan } },
            IsObsolete, IsBlocked, IsApproved, ClientCertType
    }
}
Invoke-Section -Area $A -Name '03_ClientVersionSummary' -ScriptBlock {
    $clients | Group-Object ClientVersion | Sort-Object Count -Descending | Select-Object @{n = 'ClientVersion'; e = { $_.Name } }, Count
}
Invoke-Section -Area $A -Name '03_OSBuildSummary' -ScriptBlock {
    $script:Devices | Group-Object DeviceOS, DeviceOSBuild | Sort-Object Count -Descending | Select-Object @{n = 'OS / Build'; e = { $_.Name } }, Count
}
#endregion

#region ---------- 04 Client settings ----------
$A = 'Client settings'
$script:ClientSettings = @()
Invoke-Section -Area $A -Name '04_ClientSettings' -RequiredCmdlets 'Get-CMClientSetting' -ScriptBlock {
    $script:ClientSettings = @(Get-CMClientSetting)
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
Invoke-Section -Area $A -Name '04_ClientSettingAssignments' -RequiresCim -ScriptBlock {
    $names = @{}
    foreach ($cs in $script:ClientSettings) { $names["$($cs.SettingsID)"] = $cs.Name }
    Get-SmsInstance -ClassName 'SMS_ClientSettingsAssignment' | ForEach-Object {
        [pscustomobject]@{
            ClientSetting  = $names["$($_.ClientSettingsID)"]
            CollectionID   = $_.CollectionID
            CollectionName = $_.CollectionName
            AssignmentID   = $_.AssignmentID
        }
    }
}
Invoke-Section -Area $A -Name '04_ClientSettingValues' -Detail -RequiredCmdlets 'Get-CMClientSetting' -ScriptBlock {
    $pType = (Get-Command Get-CMClientSetting).Parameters['Setting'].ParameterType
    if ($pType.IsGenericType) { $pType = $pType.GetGenericArguments()[0] }
    $types = @([Enum]::GetNames($pType) | Where-Object { $_ -ne 'All' })
    foreach ($cs in $script:ClientSettings) {
        foreach ($t in $types) {
            try { $r = Get-CMClientSetting -Name $cs.Name -Setting $t -ErrorAction Stop } catch { continue }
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
    $script:Collections = @(Get-CMCollection)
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
Invoke-Section -Area $A -Name '05_CollectionRules' -ScriptBlock {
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
Invoke-Section -Area $A -Name '05_MaintenanceWindows' -RequiredCmdlets 'Get-CMMaintenanceWindow' -ScriptBlock {
    foreach ($c in @($script:Collections | Where-Object { $_.ServiceWindowsCount -gt 0 })) {
        foreach ($mw in @(Get-CMMaintenanceWindow -CollectionId $c.CollectionID)) {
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
Invoke-Section -Area $A -Name '05_CollectionVariables' -RequiredCmdlets 'Get-CMDeviceCollectionVariable' -ScriptBlock {
    foreach ($c in @($script:Collections | Where-Object { $_.CollectionVariablesCount -gt 0 })) {
        foreach ($v in @(Get-CMDeviceCollectionVariable -CollectionId $c.CollectionID)) {
            [pscustomobject]@{
                Collection = $c.Name
                Name       = $v.Name
                Value      = $(if ($v.IsMasked) { '***' } else { $v.Value })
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
    $script:Apps = @(Get-CMApplication -Fast | Where-Object { $_.IsLatest -ne $false })
    $rows = $script:Apps | ForEach-Object {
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
            Unused           = (-not $_.IsDeployed -and [int]$_.NumberOfDependentTS -eq 0 -and [int]$_.NumberOfDependentDTs -eq 0)
            Categories       = Format-Value $_.LocalizedCategoryInstanceNames
            FolderPath       = $_.ObjectPath
            CreatedBy        = $_.CreatedBy
            DateCreated      = Format-Value $_.DateCreated
            DateLastModified = Format-Value $_.DateLastModified
        }
    }
    $script:Kpi['Applications'] = @($rows).Count
    $script:Kpi['Applications unused (not deployed, no TS/DT dependency)'] = @($rows | Where-Object Unused).Count
    $rows
}
Invoke-Section -Area $A -Name '06_DeploymentTypes' -Detail -RequiredCmdlets 'Get-CMDeploymentType' -ScriptBlock {
    $i = 0
    foreach ($app in $script:Apps) {
        $i++
        Write-Progress -Activity 'Deployment types' -Status $app.LocalizedDisplayName -PercentComplete (100 * $i / [math]::Max(1, $script:Apps.Count))
        try { $dts = @(Get-CMDeploymentType -InputObject $app) }
        catch {
            try { $dts = @(Get-CMDeploymentType -ApplicationName $app.LocalizedDisplayName) }
            catch { Write-Log ('DT for {0}: {1}' -f $app.LocalizedDisplayName, $_.Exception.Message) 'WARN'; continue }
        }
        foreach ($dt in $dts) {
            $obj = '{0} / {1}' -f $app.LocalizedDisplayName, $dt.LocalizedDisplayName
            $x = $null
            try { $x = [xml]$dt.SDMPackageXML } catch { }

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
                catch { $detection = 'Could not parse detection method (see raw XML)' }
            }
            if ($detScript) {
                $ext = Get-ScriptExtension $detType
                $file = 'Detection_{0}_{1}{2}' -f (Get-SafeName $app.LocalizedDisplayName 60), (Get-SafeName $dt.LocalizedDisplayName 40), $ext
                Save-RawText $RawScripts $file $detScript
                $detection = 'Script: Raw\Scripts\' + $file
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
                Detection           = $detection
                DetectionRule       = $detValues
                Requirements        = Get-XmlTexts $x "//*[local-name()='DeploymentType']/*[local-name()='Requirements']//*[local-name()='Annotation']/*[local-name()='DisplayName']/@Text"
                Dependencies        = Get-XmlTexts $x "//*[local-name()='Dependencies']//*[local-name()='Annotation']/*[local-name()='DisplayName']/@Text"
                SupersedesCount     = $(if ($x) { @($x.SelectNodes("//*[local-name()='Supersedes']//*[local-name()='DeploymentTypeReference']")).Count } else { $null })
            }
        }
    }
    Write-Progress -Activity 'Deployment types' -Completed
}
#endregion

#region ---------- 07 Deployments ----------
$A = 'Deployments'
Invoke-Section -Area $A -Name '07_Deployments' -RequiredCmdlets 'Get-CMDeployment' -ScriptBlock {
    $rows = Get-CMDeployment | ForEach-Object {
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
    }
    $script:Kpi['Deployments'] = @($rows).Count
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
    $script:TaskSequences = @(Get-CMTaskSequence -Fast)
    $script:TaskSequences | Select-Object Name, PackageID, Description, BootImageID, TsEnabled, ReferencesCount,
        @{n = 'LastRefresh'; e = { Format-Value $_.LastRefreshTime } }, ObjectPath
}
Invoke-Section -Area $A -Name '09_TaskSequenceSteps' -Detail -RequiredCmdlets 'Get-CMTaskSequenceStep' -ScriptBlock {
    foreach ($ts in $script:TaskSequences) {
        try {
            $full  = Get-CMTaskSequence -TaskSequencePackageId $ts.PackageID
            $steps = @(Get-CMTaskSequenceStep -InputObject $full)
        }
        catch { Write-Log ('TS steps {0}: {1}' -f $ts.Name, $_.Exception.Message) 'WARN'; continue }
        $n = 0
        foreach ($s in $steps) {
            $n++
            $type = "$($s.SmsProviderObjectPath)"; if (-not $type) { $type = "$($s.ObjectClass)" }
            $cmd = $null
            try { $cmd = $s.CommandLine } catch { }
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
Invoke-Section -Area $A -Name '09_OSUpgradePackages' -ScriptBlock {
    $data = Get-IfCmdlet 'Get-CMOperatingSystemUpgradePackage'
    if (-not $data) { $data = Get-IfCmdlet 'Get-CMOperatingSystemInstaller' }
    $data | Select-Object Name, PackageID, Version, ImageOSVersion, PkgSourcePath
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
            Updates      = @($_.Updates).Count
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
        $base = Get-SafeName $_.Name 80
        Save-RawText $RawXml ("ADR_{0}_Rule.xml" -f $base) $_.UpdateRuleXML
        Save-RawText $RawXml ("ADR_{0}_DeploymentTemplate.xml" -f $base) $_.DeploymentTemplate
        Save-RawText $RawXml ("ADR_{0}_Properties.xml" -f $base) $_.AutoDeploymentProperties
        [pscustomobject]@{
            Name           = $_.Name
            Enabled        = $_.AutoDeploymentEnabled
            CollectionID   = $_.CollectionID
            LastRunTime    = Format-Value $_.LastRunTime
            LastErrorCode  = $_.LastErrorCode
            LastErrorTime  = Format-Value $_.LastErrorTime
            Schedule       = $_.Schedule
            Description    = $_.Description
            RawXml         = "Raw\Xml\ADR_$base*.xml"
        }
    }
}
Invoke-Section -Area $A -Name '10_SUDeploymentPackages' -RequiredCmdlets 'Get-CMSoftwareUpdateDeploymentPackage' -ScriptBlock {
    Get-CMSoftwareUpdateDeploymentPackage | Select-Object Name, PackageID, PkgSourcePath, PackageSize, @{n = 'LastRefresh'; e = { Format-Value $_.LastRefreshTime } }
}
Invoke-Section -Area $A -Name '10_SubscribedProductsAndClassifications' -RequiredCmdlets 'Get-CMSoftwareUpdateCategory' -ScriptBlock {
    Get-CMSoftwareUpdateCategory | Where-Object { $_.IsSubscribed } |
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
    $script:CIs = @(Get-CMConfigurationItem -Fast)
    $script:CIs | Select-Object @{n = 'Name'; e = { $_.LocalizedDisplayName } }, CI_ID, ModelName, CIType_ID, CIVersion, IsUserDefined,
        IsAssigned, IsEnabled, IsExpired, LocalizedDescription, ObjectPath, CreatedBy, LastModifiedBy,
        @{n = 'DateCreated'; e = { Format-Value $_.DateCreated } }, @{n = 'DateLastModified'; e = { Format-Value $_.DateLastModified } }
}
Invoke-Section -Area $A -Name '11_ConfigurationItemSettings' -Detail -RequiredCmdlets 'Get-CMConfigurationItem' -ScriptBlock {
    foreach ($ci in @($script:CIs | Where-Object { $_.IsUserDefined -ne $false })) {
        try { $full = Get-CMConfigurationItem -Id $ci.CI_ID; $x = [xml]$full.SDMPackageXML } catch { continue }
        $ciName = $ci.LocalizedDisplayName
        Save-RawText $RawXml ('CI_{0}.xml' -f (Get-SafeName $ciName)) (Protect-Secret $full.SDMPackageXML)
        $ruleCount = @($x.SelectNodes("//*[local-name()='Rules']/*[local-name()='Rule']")).Count
        foreach ($s in @($x.SelectNodes("//*[local-name()='Settings']//*[*[local-name()='Annotation']]"))) {
            $sName = Get-XmlText $s "./*[local-name()='Annotation']/*[local-name()='DisplayName']/@Text"
            if (-not $sName) { $sName = Get-XmlText $s "./*[local-name()='Annotation']/*[local-name()='DisplayName']" }
            $disc = Get-XmlText $s ".//*[local-name()='DiscoveryScriptBody']"
            $rem  = Get-XmlText $s ".//*[local-name()='RemediationScriptBody']"
            $sType = $s.SelectSingleNode(".//*[local-name()='DiscoveryScriptBody']/@ScriptType")
            $ext = Get-ScriptExtension $(if ($sType) { $sType.Value } else { 'PowerShell' })
            $files = @()
            if ($disc) {
                $f = 'CI_{0}_{1}_Discovery{2}' -f (Get-SafeName $ciName 50), (Get-SafeName $sName 40), $ext
                Save-RawText $RawScripts $f $disc; $files += $f
                Add-Corpus 'ConfigurationItem' "$ciName / $sName" 'DiscoveryScript' $disc
            }
            if ($rem) {
                $f = 'CI_{0}_{1}_Remediation{2}' -f (Get-SafeName $ciName 50), (Get-SafeName $sName 40), $ext
                Save-RawText $RawScripts $f $rem; $files += $f
                Add-Corpus 'ConfigurationItem' "$ciName / $sName" 'RemediationScript' $rem
            }
            Add-Corpus 'ConfigurationItem' $ciName 'Setting' ('{0} {1}' -f $sName, $s.InnerText)
            [pscustomobject]@{
                ConfigurationItem = $ciName
                CI_ID             = $ci.CI_ID
                Setting           = $sName
                SettingType       = $s.LocalName
                DataType          = $s.GetAttribute('DataType')
                Location          = Get-XmlTexts $s ".//*[local-name()='Key' or local-name()='ValueName' or local-name()='Path' or local-name()='Filter' or local-name()='Query' or local-name()='Namespace' or local-name()='Class' or local-name()='Property']" ' \ '
                Scripts           = ($files -join ' | ')
                RulesInCI         = $ruleCount
            }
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
        Save-RawText $RawXml ('Firewall_{0}.xml' -f (Get-SafeName $_.LocalizedDisplayName)) $_.SDMPackageXML
        $_ | ConvertTo-FlatObject
    }
}
Invoke-Section -Area $A -Name '12_ExploitGuardPolicies' -RequiredCmdlets 'Get-CMWindowsDefenderExploitGuardPolicy' -ScriptBlock {
    Get-CMWindowsDefenderExploitGuardPolicy | ForEach-Object {
        Save-RawText $RawXml ('ExploitGuard_{0}.xml' -f (Get-SafeName $_.LocalizedDisplayName)) $_.SDMPackageXML
        $_ | ConvertTo-FlatObject
    }
}
Invoke-Section -Area $A -Name '12_AllConfigurationPolicies' -RequiresCim -ScriptBlock {
    # Catch-all for policy-type objects (BitLocker, firewall, ASR, WDAC, Defender ATP, co-management, etc.)
    Get-SmsInstance -ClassName 'SMS_ConfigurationPolicy' -Filter 'IsLatest=1' |
        Select-Object @{n = 'Name'; e = { $_.LocalizedDisplayName } }, CI_ID, ModelName, @{n = 'Categories'; e = { Format-Value $_.LocalizedCategoryInstanceNames } },
            IsAssigned, IsEnabled, IsExpired, CreatedBy, LastModifiedBy, DateCreated, DateLastModified
}
#endregion

#region ---------- 13 BitLocker ----------
$A = 'BitLocker'
Invoke-Section -Area $A -Name '13_BitLockerPolicies' -RequiredCmdlets 'Get-CMBlmSetting' -ScriptBlock {
    Get-CMBlmSetting | ForEach-Object {
        $name = $_.LocalizedDisplayName
        Save-RawText $RawXml ('BitLocker_{0}.xml' -f (Get-SafeName $name)) (Protect-Secret $_.SDMPackageXML)
        [pscustomobject]@{
            Name        = $name
            CI_ID       = $_.CI_ID
            IsAssigned  = $_.IsAssigned
            Description = $_.LocalizedDescription
            ModifiedBy  = $_.LastModifiedBy
            Modified    = Format-Value $_.DateLastModified
            RawXml      = 'Raw\Xml\BitLocker_{0}.xml' -f (Get-SafeName $name)
        }
    }
}
Invoke-Section -Area $A -Name '13_BitLockerVolumeStatus' -RequiresCim -ScriptBlock {
    $vols = @(Get-SmsInstance -ClassName 'SMS_G_System_ENCRYPTABLE_VOLUME' | ForEach-Object {
        [pscustomobject]@{
            Device           = Get-DeviceName $_.ResourceID
            ResourceID       = $_.ResourceID
            DriveLetter      = $_.DriveLetter
            ProtectionStatus = $BitLockerStatus[[int]$_.ProtectionStatus]
            PersistentVolumeID = $_.PersistentVolumeID
        }
    })
    $osVols = @($vols | Where-Object { $_.DriveLetter -eq 'C:' })
    if ($osVols.Count -gt 0) {
        $on = @($osVols | Where-Object { $_.ProtectionStatus -eq 'Protection on' }).Count
        $script:Kpi['BitLocker C: protected (inventoried devices)'] = '{0} of {1} ({2:N0} %)' -f $on, $osVols.Count, (100 * $on / $osVols.Count)
    }
    $vols
}
#endregion

#region ---------- 14 Co-management and cloud ----------
$A = 'Co-management'
Invoke-Section -Area $A -Name '14_CoManagementPolicy' -RequiredCmdlets 'Get-CMCoManagementPolicy' -ScriptBlock {
    Get-CMCoManagementPolicy | ForEach-Object {
        $xmlText = "$($_.SDMPackageXML)"
        $name = $_.LocalizedDisplayName
        Save-RawText $RawXml ('CoManagement_{0}.xml' -f (Get-SafeName $name)) (Protect-Secret $xmlText)
        # Best-effort read of the workload value from the policy XML (setting containing "Capabilit").
        $flag = $null
        $m = [regex]::Match($xmlText, '(?is)Capabilit[^<]{0,200}?<[^>]*ConstantValue[^>]*Value="(\d+)"')
        if (-not $m.Success) { $m = [regex]::Match($xmlText, '(?is)Capabilit\w*"?[^>]*?Value="(\d+)"') }
        if ($m.Success) { $flag = $m.Groups[1].Value }
        [pscustomobject]@{
            Name                 = $name
            CI_ID                = $_.CI_ID
            IsAssigned           = $_.IsAssigned
            WorkloadValue        = $flag
            WorkloadsToIntune    = ConvertFrom-WorkloadFlag $flag
            Note                 = 'Workloads are read best-effort from the policy XML. Verify in the console (Cloud Attach > Workloads).'
            Modified             = Format-Value $_.DateLastModified
            RawXml               = 'Raw\Xml\CoManagement_{0}.xml' -f (Get-SafeName $name)
        }
    }
}
Invoke-Section -Area $A -Name '14_CoManagementDeviceState' -RequiresCim -ScriptBlock {
    Get-SmsInstance -ClassName 'SMS_Client_ComanagementState' | ForEach-Object {
        $row = $_ | ConvertTo-FlatObject
        $row | Add-Member -NotePropertyName Device -NotePropertyValue (Get-DeviceName $_.ResourceId) -Force
        if ($_.PSObject.Properties['ComgmtWorkloads']) {
            $row | Add-Member -NotePropertyName WorkloadsDecoded -NotePropertyValue (ConvertFrom-WorkloadFlag $_.ComgmtWorkloads) -Force
        }
        $row
    }
}
#endregion

#region ---------- 15 Company resource access (removed from CM 2203 onwards) ----------
$A = 'Resource access'
Invoke-Section -Area $A -Name '15_WiFiProfiles' -RequiredCmdlets 'Get-CMWirelessProfileConfigurationItem' -ScriptBlock {
    Get-CMWirelessProfileConfigurationItem | ForEach-Object {
        $raw  = [System.Net.WebUtility]::HtmlDecode("$($_.SDMPackageXML)")
        $name = $_.LocalizedDisplayName
        Save-RawText $RawXml ('WiFi_{0}.xml' -f (Get-SafeName $name)) (Protect-Secret $raw)
        $get = { param($tag) (@([regex]::Matches($raw, "(?is)<$tag>(.*?)</$tag>") | ForEach-Object { $_.Groups[1].Value.Trim() } | Select-Object -Unique) -join ' | ') }
        [pscustomobject]@{
            Name           = $name
            CI_ID          = $_.CI_ID
            IsAssigned     = $_.IsAssigned
            SSID           = & $get 'name'
            Authentication = & $get 'authentication'
            Encryption     = & $get 'encryption'
            UseOneX        = & $get 'useOneX'
            ConnectionMode = & $get 'connectionMode'
            Note           = 'Pre-shared keys are masked in the raw XML.'
        }
    }
}
Invoke-Section -Area $A -Name '15_VpnProfiles' -RequiredCmdlets 'Get-CMVpnProfileConfigurationItem' -ScriptBlock {
    Get-CMVpnProfileConfigurationItem | ForEach-Object {
        Save-RawText $RawXml ('VPN_{0}.xml' -f (Get-SafeName $_.LocalizedDisplayName)) (Protect-Secret $_.SDMPackageXML)
        $_ | Select-Object @{n = 'Name'; e = { $_.LocalizedDisplayName } }, CI_ID, IsAssigned, LocalizedDescription, @{n = 'Modified'; e = { Format-Value $_.DateLastModified } }
    }
}
Invoke-Section -Area $A -Name '15_CertificateAndOtherProfiles' -ScriptBlock {
    $map = [ordered]@{
        'Get-CMCertificateProfileScep'                     = 'SCEP certificate'
        'Get-CMCertificateProfilePfx'                      = 'PFX certificate'
        'Get-CMCertificateProfileTrustedRootCA'            = 'Trusted root CA'
        'Get-CMRemoteConnectionProfileConfigurationItem'   = 'Remote connection'
        'Get-CMUserDataAndProfileConfigurationItem'        = 'User data and profiles'
        'Get-CMEmailProfile'                               = 'Email profile'
    }
    foreach ($cmd in $map.Keys) {
        foreach ($o in @(Get-IfCmdlet $cmd)) {
            if ($null -eq $o) { continue }
            [pscustomobject]@{
                ProfileType = $map[$cmd]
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
            $file = 'RunScript_{0}.ps1' -f (Get-SafeName $_.ScriptName)
            Save-RawText $RawScripts $file $body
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
                Context = ($c.Text.Substring($start, $len) -replace '\s+', ' ')
            }
        }
    }
    $hits = @($hits | Sort-Object Source, Object, Field, Match -Unique)
    $script:Kpi['Local admin/LAPS traces in CM content'] = $hits.Count
    if ($SkipDetails) { Write-Log '17_LocalAdmin_Traces: -SkipDetails reduces coverage (no DT/CI/TS step text).' 'WARN' }
    $hits
}
Invoke-Section -Area $A -Name '17_HardwareInventoryClasses' -RequiresCim -ScriptBlock {
    $classes = @(Get-CimClass -CimSession $script:Cim -Namespace $script:Namespace -ClassName 'SMS_G_System_*' -ErrorAction Stop | Sort-Object CimClassName)
    $pattern = '(?i)ADMIN|LOCALGROUP|LOCAL_GROUP|GROUPMEMBER|GROUP_MEMBER|LAPS'
    foreach ($cl in $classes) {
        $isAdmin = $cl.CimClassName -match $pattern
        $count = $null
        if ($isAdmin) {
            try {
                $rows = @(Get-SmsInstance -ClassName $cl.CimClassName | ForEach-Object {
                    $r = $_ | ConvertTo-FlatObject
                    $r | Add-Member -NotePropertyName Device -NotePropertyValue (Get-DeviceName $_.ResourceID) -Force
                    $r
                })
                $count = Export-Data -Name ('17_LocalAdminData_{0}' -f $cl.CimClassName) -Data $rows
                $script:Kpi["Inventory rows in $($cl.CimClassName)"] = $count
            }
            catch { Write-Log ('{0}: {1}' -f $cl.CimClassName, $_.Exception.Message) 'WARN' }
        }
        [pscustomobject]@{ ClassName = $cl.CimClassName; PossibleLocalAdminData = $isAdmin; RowsExported = $count }
    }
}
#endregion
}
finally {
    Set-Location $OriginalLocation
    if ($script:Cim) { Remove-CimSession $script:Cim -ErrorAction SilentlyContinue }
}

#region ---------- Summary and ZIP ----------
$script:Summary | Export-Csv -LiteralPath (Join-Path $RunFolder '00_Summary.csv') -NoTypeInformation -Delimiter $Delimiter -Encoding $CsvEncoding

$kpiHtml = ($script:Kpi.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Metric = $_.Key; Value = $_.Value } } | ConvertTo-Html -Fragment) -join "`n"
$secHtml = ($script:Summary | ConvertTo-Html -Fragment) -join "`n"
$css = 'body{font-family:Segoe UI,Arial,sans-serif;margin:24px;color:#222}h1{font-size:22px}h2{font-size:17px;margin-top:28px}' +
       'table{border-collapse:collapse}th,td{border:1px solid #ccc;padding:4px 10px;font-size:13px;text-align:left;vertical-align:top}th{background:#f0f0f0}'
$html = @"
<!DOCTYPE html>
<html><head><meta charset="utf-8"><title>CM inventory $CustomerTag</title><style>$css</style></head>
<body>
<h1>Configuration Manager inventory - $CustomerTag</h1>
<p>Site $SiteCode, SMS Provider $ProviderMachineName, run $(Get-Date -Format 'yyyy-MM-dd HH:mm') by $env:USERDOMAIN\$env:USERNAME. Module version $($cmModule.Version).</p>
<h2>Key metrics</h2>
$kpiHtml
<h2>Sections</h2>
$secHtml
<p>Raw\Xml holds policy/ADR/CI XML (secrets masked). Raw\Scripts holds detection, CI and Run Scripts bodies exported as-is: review before sharing.</p>
</body></html>
"@
Set-Content -LiteralPath (Join-Path $RunFolder '00_Summary.html') -Value $html -Encoding UTF8

$errors = @($script:Summary | Where-Object { $_.Status -like 'Error*' }).Count
Write-Log ('Done: {0} sections, {1} with errors. Output: {2}' -f $script:Summary.Count, $errors, $RunFolder) $(if ($errors) { 'WARN' } else { 'OK' })

if (-not $NoZip) {
    $zip = "$RunFolder.zip"
    Compress-Archive -Path (Join-Path $RunFolder '*') -DestinationPath $zip -Force
    Write-Log ('ZIP: {0}' -f $zip) 'OK'
}
#endregion
