#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$subject = Join-Path $PSScriptRoot '..\Invoke-CMInventory.ps1'
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$work = Join-Path $tempRoot ('CMInventoryTests-' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($work)
$originalLocation = Microsoft.PowerShell.Management\Get-Location
$clock = [datetime]'2026-12-04T10:00:00'
$commandMarker = 'CM_TEST_COMMAND_LINE_4721'
$rawMarker = 'CM_TEST_RAW_SCRIPT_6382'
$xmlMarker = 'CM_TEST_XML_CREDENTIAL_0362'
$firstProgramName = 'Test program 01 <QA & Pilot>'
$largeInventoryCount = 24
$drive = [pscustomobject]@{
    Name = 'P01'
    Root = 'site-server.invalid'
    Provider = [pscustomobject]@{ Name = 'CMSite' }
}
$testState = @{
    Provider = 'sms-provider.invalid'
    ConnectedSiteCode = 'P01'
    AtSiteDrive = $false
    RestorePath = $null
    DeviceFailure = $false
    DeviceQueries = 0
    LargeInventory = $false
    DeviceRowsProduced = 0
    ProgramRowsProduced = 0
    ClientSettingRowsProduced = 0
    ClientSettingLookups = 0
    DriveChanges = 0
    QueryLimit = 1000
    QueryLimitDuringRun = $null
    QueryLimitSets = 0
    SessionsRemoved = 0
    CimComputers = [Collections.Generic.List[string]]::new()
    CimNamespaces = [Collections.Generic.List[string]]::new()
}

function Assert($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

# Only fixture commands are discoverable, including in an existing ConfigMgr console.
function Get-Command {
    [CmdletBinding()]
    param([string[]]$Name)
    foreach ($commandName in $Name) {
        if ($commandName -in 'Get-CMProgram', 'Get-CMScript', 'Get-CMDevice', 'Get-CMConnectionManager',
            'Get-CMWindowsFirewallPolicy', 'Get-CMCollection', 'Get-CMMaintenanceWindow', 'Get-CMDeployment',
            'Get-CMConfigurationItem', 'Get-CMConfigurationItemXMLDefinition', 'Get-CMConfigurationPolicy', 'Get-CMClientSetting',
            'Get-CMQueryResultMaximum', 'Set-CMQueryResultMaximum') {
            Microsoft.PowerShell.Core\Get-Command -Name $commandName -CommandType Function -ErrorAction Stop
        }
    }
}

function Get-Module {
    param([string]$Name)
    if ($Name -eq 'ConfigurationManager') { [pscustomobject]@{ Version = '5.0.9999.1' } }
}

function Import-Module { throw 'The offline test refused to import a real module.' }

function Get-Date {
    param([string]$Format)
    $clock.ToString($Format, [Globalization.CultureInfo]::InvariantCulture)
}

function Get-PSDrive {
    [CmdletBinding()]
    param([string]$Name, [string]$PSProvider)
    if ($PSProvider -eq 'CMSite' -and (-not $Name -or $Name -eq $drive.Name)) { $drive }
}

function New-PSDrive {
    $testState.DriveChanges++
    throw 'The fixture CMSite drive already exists.'
}

function Remove-PSDrive {
    $testState.DriveChanges++
    throw 'The script must preserve the fixture CMSite drive.'
}

function Set-Location {
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    param(
        [Parameter(ParameterSetName = 'Path', Position = 0)]$Path,
        [Parameter(ParameterSetName = 'LiteralPath')][string]$LiteralPath
    )
    $destination = if ($PSCmdlet.ParameterSetName -eq 'LiteralPath') { $LiteralPath } else { [string]$Path }
    if ($destination -eq ($drive.Name + ':\')) {
        $testState.AtSiteDrive = $true
    } elseif ($destination -eq $testState.RestorePath) {
        $testState.AtSiteDrive = $false
    } else {
        throw "Unexpected location requested by the script: $destination"
    }
}

function Get-CMConnectionManager {
    [CmdletBinding()]
    param()
    Assert $testState.AtSiteDrive 'The CM connection must be resolved from the selected site drive.'
    [pscustomobject]@{
        NamedValueDictionary = @{
            ProviderMachineName = '\\' + $testState.Provider + '.'
            ConnectedSiteCode = $testState.ConnectedSiteCode
        }
    }
}

function New-CimSessionOption { param([string]$Protocol) $Protocol }

function New-CimSession {
    [CmdletBinding()]
    param([string]$ComputerName, $SessionOption)
    $testState.CimComputers.Add($ComputerName)
    Assert ($ComputerName -eq $testState.Provider -and $SessionOption -eq 'Dcom') 'CIM must use DCOM on the verified provider.'
    [pscustomobject]@{ MockSession = $true }
}

function Remove-CimSession {
    [CmdletBinding()]
    param([Parameter(Position = 0)]$CimSession)
    Assert $CimSession.MockSession 'Only the synthetic CIM session may be removed.'
    $testState.SessionsRemoved++
}

function Get-CimClass {
    [CmdletBinding()]
    param($CimSession, [string]$Namespace, [string]$ClassName)
    Assert $CimSession.MockSession 'Only the synthetic CIM session may be queried.'
    $testState.CimNamespaces.Add($Namespace)
    [pscustomobject]@{ CimClassName = 'SMS_G_System_LocalGroupMember' }
}

function Get-CimInstance {
    [CmdletBinding()]
    param($CimSession, [string]$Namespace, [string]$ClassName, [string]$Filter, [string[]]$Property)
    Assert $CimSession.MockSession 'Only the synthetic CIM session may be queried.'
    $testState.CimNamespaces.Add($Namespace)
    if ($ClassName -eq 'SMS_G_System_OPERATING_SYSTEM') {
        [pscustomobject]@{ ResourceID = 101; BuildNumber = '26100' }
    } elseif ($ClassName -eq 'SMS_Client_ComanagementState') {
        [pscustomobject]@{ ResourceID = 101; MDMEnrolled = 1; ComgmtPolicyPresent = 1; ComgmtWorkloads = 129 }
        [pscustomobject]@{ ResourceID = 101; MDMEnrolled = 1; ComgmtPolicyPresent = 1; ComgmtWorkloads = 129 }
        [pscustomobject]@{ ResourceID = 102; MDMEnrolled = 1; ComgmtPolicyPresent = 0 }
        [pscustomobject]@{ ResourceID = 103; MDMEnrolled = 1 }
    } elseif ($ClassName -eq 'SMS_G_System_ENCRYPTABLE_VOLUME') {
        [pscustomobject]@{ ResourceID = 101; DriveLetter = 'C:'; ProtectionStatus = 1 }
        [pscustomobject]@{ ResourceID = 101; DriveLetter = 'C:'; ProtectionStatus = 1 }
        [pscustomobject]@{ ResourceID = 102; DriveLetter = 'C:'; ProtectionStatus = 0 }
        [pscustomobject]@{ ResourceID = 103; DriveLetter = 'C:'; ProtectionStatus = $null }
    } elseif ($ClassName -eq 'SMS_G_System_LocalGroupMember') {
        [pscustomobject]@{ ResourceID = 101; MemberName = 'Test member' }
    }
}

function Get-CMQueryResultMaximum { $testState.QueryLimit }

function Set-CMQueryResultMaximum {
    param([int]$Maximum)
    Assert $testState.AtSiteDrive 'The query limit must be changed from the site drive.'
    $testState.QueryLimitSets++
    $testState.QueryLimit = $Maximum
}

function Get-CMDevice {
    param([switch]$Fast)
    $testState.DeviceQueries++
    $testState.QueryLimitDuringRun = $testState.QueryLimit
    if ($testState.DeviceFailure) { throw [UnauthorizedAccessException]::new('Synthetic device query failure') }
    if ($testState.LargeInventory) {
        foreach ($number in 1..$largeInventoryCount) {
            $testState.DeviceRowsProduced++
            [pscustomobject]@{ ResourceID = 100 + $number; Name = "Sample endpoint $number"; IsClient = $true; DeviceOS = 'Windows'; ClientVersion = '5.0' }
        }
        return
    }
    [pscustomobject]@{ ResourceID = 101; Name = 'Test endpoint'; IsClient = $true; DeviceOS = 'Windows'; ClientVersion = '5.0' }
    [pscustomobject]@{ ResourceID = 102; Name = 'Second endpoint'; IsClient = $true; DeviceOS = 'Windows'; ClientVersion = '5.0' }
    [pscustomobject]@{ ResourceID = 103; Name = 'Third endpoint'; IsClient = $true; DeviceOS = 'Windows'; ClientVersion = '5.0' }
}

function Get-CMProgram {
    $count = if ($testState.LargeInventory) { $largeInventoryCount } else { 10 }
    foreach ($number in 1..$count) {
        if ($testState.LargeInventory) { $testState.ProgramRowsProduced++ }
        [pscustomobject]@{
            PackageName = 'Test package'
            PackageID = 'P0100001'
            ProgramName = if ($number -eq 1) { $firstProgramName } else { 'Test program {0:00}' -f $number }
            CommandLine = if ($number -eq 1) { 'net.exe localgroup Administrators ' + $commandMarker } else { 'install.exe /quiet' }
            Duration = 15
        }
    }
}

function Get-CMClientSetting {
    [CmdletBinding()]
    param([int]$Id, [DayOfWeek]$Setting)
    if (-not $testState.LargeInventory) { return }
    if ($PSBoundParameters.ContainsKey('Setting')) {
        $testState.ClientSettingLookups++
        # Empty queries must consume part of the detail lookup budget too.
        if ([int]$Setting % 2 -eq 1) { @{ OptionA = 'Enabled'; OptionB = 'Disabled' } }
        return
    }
    foreach ($number in 1..$largeInventoryCount) {
        $testState.ClientSettingRowsProduced++
        [pscustomobject]@{ SettingsID = $number; Name = "Sample setting $number"; Priority = $number; Type = 1 }
    }
}

function Get-CMDeployment {
    foreach ($number in 0..9) {
        [pscustomobject]@{
            SoftwareName = 'Test deployment {0:00}' -f $number
            CollectionName = 'Test collection'
            FeatureType = 1
            DeploymentIntent = 1
            NumberTargeted = 20
            NumberErrors = $number
            NumberUnknown = 0
        }
    }
}

function Get-CMScript {
    [pscustomobject]@{
        ScriptName = 'Test script'
        ScriptGuid = '3ea5d885-c9f6-483c-a46a-dd75176630d1'
        ApprovalState = 3
        Script = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes("Write-Output '$rawMarker'"))
    }
}

function Get-CMWindowsFirewallPolicy {
    [pscustomobject]@{
        CI_ID = 123
        LocalizedDisplayName = 'Test policy'
        Description = $xmlMarker
        SDMPackageXML = "<root xmlns:n='urn:test' password='$xmlMarker'><n:password>$xmlMarker</n:password>&lt;row secret=&quot;$xmlMarker&quot;/&gt;</root>"
    }
}

function Get-CMCollection {
    [pscustomobject]@{
        CollectionID = 'P0100001'
        Name = 'First collection'
        ServiceWindowsCount = 1
        CollectionRules = @(
            [pscustomobject]@{ ObjectClass = 'SMS_CollectionRuleDirect'; RuleName = 'Test endpoint'; ResourceID = 101 }
            [pscustomobject]@{ ObjectClass = 'SMS_CollectionRuleQuery'; RuleName = 'Windows endpoints' }
        )
    }
    [pscustomobject]@{ CollectionID = 'P0100002'; Name = 'Second collection'; ServiceWindowsCount = 1 }
}

function Get-CMMaintenanceWindow {
    param([string]$CollectionId)
    if ($CollectionId -eq 'P0100002') { throw [UnauthorizedAccessException]::new('Synthetic restriction') }
    [pscustomobject]@{ Name = 'Test window'; IsEnabled = $true; ServiceWindowType = 1 }
}

function Get-CMConfigurationItem {
    param([switch]$Fast)
    Assert $Fast 'The inventory should use the dedicated XML getter for CI details.'
    [pscustomobject]@{ CI_ID = 401; LocalizedDisplayName = 'Malformed CI'; IsUserDefined = $true }
    [pscustomobject]@{ CI_ID = 402; LocalizedDisplayName = 'Valid CI'; IsUserDefined = $true }
}

function Get-CMConfigurationItemXMLDefinition {
    param([int]$Id)
    if ($Id -eq 401) { return '<DesiredConfigurationDigest><General>' }
    @'
<DesiredConfigurationDigest xmlns="http://schemas.microsoft.com/SystemsCenterConfigurationManager/2006/03/24/DesiredConfiguration">
  <General><Settings><ScriptSetting DataType="String"><Annotation><DisplayName Text="Test CI setting" /></Annotation>
    <DiscoveryScriptBody ScriptType="PowerShell">Write-Output 'CM_TEST_CI_SCRIPT_9453'</DiscoveryScriptBody>
  </ScriptSetting></Settings><Rules><Rule /></Rules></General>
</DesiredConfigurationDigest>
'@
}

function Get-CMConfigurationPolicy {
    param([switch]$Fast, [int]$Id)
    if ($Id) { return [pscustomobject]@{ CI_ID = $Id; SDMPackageXML = '<DesiredConfigurationDigest />' } }
    [pscustomobject]@{ CI_ID = 501; LocalizedDisplayName = 'Controlled folders'; ModelName = 'cfg1'; CategoryInstance_UniqueIDs = 'SettingsAndPolicy:WindowsDefenderExploitGuard' }
    [pscustomobject]@{ CI_ID = 502; LocalizedDisplayName = 'Enterprise protection'; ModelName = 'cfg2' }
    [pscustomobject]@{ CI_ID = 503; LocalizedDisplayName = 'Unrelated policy'; ModelName = 'cfg3' }
}

function Invoke-TestInventory {
    param([string]$Tag = 'Fixture', [switch]$IncludeSensitiveData, [switch]$NoZip, [switch]$IncludeDetails, [switch]$SkipDeviceList, [switch]$QuickTest)
    $output = Join-Path $work 'inventory'
    $before = @(Get-ChildItem -LiteralPath $output -Directory -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName)
    & $subject -SiteCode $drive.Name -OutputPath '.\inventory' -CustomerTag $Tag `
        -SkipDetails:(-not $IncludeDetails) -IncludeSensitiveData:$IncludeSensitiveData -NoZip:$NoZip `
        -SkipDeviceList:$SkipDeviceList -QuickTest:$QuickTest -ExploitGuardPolicyName 'Enterprise protection' 6>$null
    Assert (-not $testState.AtSiteDrive) 'The original location must be restored.'
    $after = @(Get-ChildItem -LiteralPath $output -Directory | Where-Object FullName -NotIn $before)
    Assert ($after.Count -eq 1) 'Each invocation must create a unique directory beneath the relative output path.'
    $after[0].FullName
}

try {
    Microsoft.PowerShell.Management\Set-Location -LiteralPath $work
    $testState.RestorePath = (Microsoft.PowerShell.Management\Get-Location).Path
    $safeRun = Invoke-TestInventory -IncludeDetails
    $safePrograms = @(Import-Csv -LiteralPath (Join-Path $safeRun '08_Programs.csv') -Delimiter ';')
    $safeScript = Import-Csv -LiteralPath (Join-Path $safeRun '16_RunScripts.csv') -Delimiter ';'
    Assert ($safePrograms.Count -eq 10 -and $safePrograms[0].Program -eq $firstProgramName -and $safeScript.Name -eq 'Test script') 'Default inventory should retain safe program and script metadata.'
    Assert ($safePrograms[0].CommandLine -like "*$commandMarker*") 'Default inventory must include program command lines for migration planning.'
    $safeFiles = Get-ChildItem -LiteralPath $safeRun -File -Recurse
    Assert (-not ($safeFiles | Select-String -Pattern $rawMarker, $xmlMarker -SimpleMatch)) 'Default inventory exposed raw content.'
    Assert (-not ($safeFiles | Where-Object Name -ne '08_Programs.csv' | Select-String -Pattern $commandMarker -SimpleMatch)) 'Command lines must only appear in the programs CSV by default.'
    Assert ($testState.QueryLimitDuringRun -eq 100000 -and $testState.QueryLimit -eq 1000) 'The query limit must be raised during the run and restored afterwards.'
    Assert (-not (Test-Path -LiteralPath (Join-Path $safeRun 'Raw'))) 'Default inventory must omit raw files.'
    $safeSummary = Import-Csv -LiteralPath (Join-Path $safeRun '00_Summary.csv') -Delimiter ';'
    Assert (($safeSummary | Where-Object Section -eq '16_RunScripts').Status -eq 'OK') 'A single successfully exported row must count as OK.'
    Assert (($safeSummary | Where-Object Section -eq '01_SiteSystemStatus').Status -eq 'No results') 'An empty successful query must be distinguishable from a failure.'
    $partial = $safeSummary | Where-Object Section -eq '05_MaintenanceWindows'
    Assert ($partial.Status -eq 'Partial' -and $partial.Rows -eq '1' -and $partial.Issues -eq '1') 'A failed item must produce a partial summary and preserve successful rows.'
    $ciSection = $safeSummary | Where-Object Section -eq '11_ConfigurationItemSettings'
    $ciRow = Import-Csv -LiteralPath (Join-Path $safeRun '11_ConfigurationItemSettings.csv') -Delimiter ';'
    Assert ($ciSection.Status -eq 'Partial' -and $ciSection.Detail -match 'Configuration item 401 XML.*line [0-9]+' -and $ciRow.Setting -eq 'Test CI setting' -and $ciRow.HasDiscoveryScript -eq 'True') 'Malformed CI XML must preserve other CI settings and identify the failing item and line.'
    $guardRows = @(Import-Csv -LiteralPath (Join-Path $safeRun '12_ExploitGuardPolicies.csv') -Delimiter ';')
    Assert ($guardRows.Count -eq 2 -and ($guardRows | Where-Object CI_ID -eq '501').MatchEvidence -like '*category*' -and
        ($guardRows | Where-Object CI_ID -eq '502').MatchEvidence -eq 'Name supplied from console') 'Exploit Guard must use supported policy inventory and label both explicit and metadata matches.'
    $coState = Import-Csv -LiteralPath (Join-Path $safeRun '14_CoManagementDeviceState.csv') -Delimiter ';'
    Assert ($coState[0].WorkloadsDecoded -eq 'Co-management enabled, Office Click-to-Run apps') 'Workload bits must select the correct names.'
    Assert ($coState[2].CoManagementStatus -eq 'Not co-managed' -and $coState[3].CoManagementStatus -eq 'Unknown') 'Missing co-management state must be distinguishable from a confirmed negative.'
    $bitLocker = Import-Csv -LiteralPath (Join-Path $safeRun '13_BitLockerVolumeStatus.csv') -Delimiter ';'
    Assert (($bitLocker | Where-Object ResourceID -eq '103').ProtectionStatus -eq 'Unknown') 'Missing BitLocker data must be reported as Unknown.'
    $safeHtml = Get-Content -LiteralPath (Join-Path $safeRun '00_Summary.html') -Raw
    Assert ($safeHtml -match 'BitLocker C: protection \(devices with known status\)</td>\s*<td>1 of 2 \(') 'BitLocker must count distinct devices with known status.'
    Assert ($safeHtml -match 'BitLocker C: known status coverage \(visible All Systems records\)</td>\s*<td>2 of 3</td>') 'BitLocker coverage must be distinct from the protection rate.'
    Assert ($safeHtml -match 'Co-managed devices \(reported state\)</td>\s*<td>1</td>') 'The co-management count must use provider status and deduplicate devices.'
    Assert ($safeHtml -match '<h[1-6]\b[^>]*>\s*Inventory areas\s*</h[1-6]>' -and
        $safeHtml -match '<details\b[^>]*\bid="area-') 'The report must group sections under expandable inventory areas.'
    $areaIds = @([regex]::Matches($safeHtml, '<details id="area-(\d{2})"') | ForEach-Object { $_.Groups[1].Value })
    Assert (($areaIds -join ',') -eq ((1..17 | ForEach-Object { '{0:00}' -f $_ }) -join ',')) 'All 17 areas must appear in inventory order.'
    foreach ($section in $safeSummary) {
        Assert ($safeHtml.Contains($section.Section)) ('The HTML report omitted section {0}.' -f $section.Section)
        $csvName = $section.Section + '.csv'
        if (Test-Path -LiteralPath (Join-Path $safeRun $csvName) -PathType Leaf) {
            Assert ($safeHtml.Contains(('href="{0}"' -f $csvName))) ('The HTML report omitted its link to {0}.' -f $csvName)
        }
    }
    Assert ($safeHtml.Contains('Test program 01 &lt;QA &amp; Pilot&gt;') -and -not $safeHtml.Contains($firstProgramName)) 'The preview must HTML-encode cell text.'
    foreach ($number in 2..8) {
        Assert ($safeHtml.Contains(('Test program {0:00}' -f $number))) 'The preview must include each of the first eight program rows.'
    }
    Assert ($safeHtml -match '(?:showing\s+(?:the\s+)?(?:first\s+)?|first\s+)8\s+of\s+10\b' -and
        $safeHtml -notmatch 'Test program (?:09|10)') 'The program preview must show eight rows and disclose that the CSV contains ten.'
    Assert ($safeHtml -match '9 deployments with errors' -and $safeHtml.Contains('Test deployment 09') -and
        $safeHtml -notmatch 'Test deployment (?:00|01)') 'The deployment section must summarize all rows and prioritize errors in its preview.'
    $safeZip = $safeRun + '.zip'
    Assert (Test-Path -LiteralPath $safeZip -PathType Leaf) 'The default inventory archive is missing.'
    $initialZipHash = (Get-FileHash -LiteralPath $safeZip).Hash

    $testState.LargeInventory = $true
    $detailedRun = Invoke-TestInventory -IncludeSensitiveData -IncludeDetails
    $detailedPrograms = @(Import-Csv -LiteralPath (Join-Path $detailedRun '08_Programs.csv') -Delimiter ';')
    Assert ($detailedPrograms[0].CommandLine -like "*$commandMarker*") 'The opted-in program command line was not exported.'
    Assert ($detailedPrograms.Count -eq $largeInventoryCount -and $testState.ProgramRowsProduced -eq $largeInventoryCount -and
        $testState.DeviceRowsProduced -eq $largeInventoryCount -and $testState.ClientSettingRowsProduced -eq $largeInventoryCount -and
        $testState.ClientSettingLookups -eq ($largeInventoryCount * 7)) 'Full inventory must retain all rows and perform all detail lookups.'
    foreach ($csv in '03_Devices.csv', '04_ClientSettings.csv', '04_ClientSettingValues.csv') {
        $fullRows = @(Import-Csv -LiteralPath (Join-Path $detailedRun $csv) -Delimiter ';')
        Assert ($fullRows.Count -gt 20) "Full inventory must retain more than 20 rows in $csv."
    }
    $fullSummary = Import-Csv -LiteralPath (Join-Path $detailedRun '00_Summary.csv') -Delimiter ';'
    Assert (-not ($fullSummary | Where-Object { $_.SampleLimit })) 'The full run must not report a sample limit.'
    $rawFiles = Get-ChildItem -LiteralPath (Join-Path $detailedRun 'Raw\Scripts') -Filter '*.ps1' -File
    Assert ($rawFiles | Select-String -Pattern $rawMarker -SimpleMatch) 'The opted-in script body was not exported.'
    $rawXml = Get-ChildItem -LiteralPath (Join-Path $detailedRun 'Raw\Xml') -Filter 'Firewall_*.xml' -File
    Assert (@($rawXml).Count -eq 1 -and -not ($rawXml | Select-String -Pattern $xmlMarker -SimpleMatch)) 'Raw XML masking must handle password elements and both literal and encoded attributes.'
    $detailedHtml = Get-Content -LiteralPath (Join-Path $detailedRun '00_Summary.html') -Raw
    Assert ($detailedHtml.Contains('Test program 01 &lt;QA &amp; Pilot&gt;')) 'Safe previews must remain visible when sensitive export is enabled.'
    Assert (-not $detailedHtml.Contains('CM_TEST_CI_SCRIPT_9453')) 'CI discovery scripts must stay out of HTML.'
    foreach ($marker in $commandMarker, $rawMarker, $xmlMarker) {
        Assert (-not $detailedHtml.Contains($marker)) 'The HTML report exposed sensitive data when the detailed export was enabled.'
    }
    Assert (Test-Path -LiteralPath ($detailedRun + '.zip') -PathType Leaf) 'The opted-in inventory archive is missing.'
    Assert ((Get-FileHash -LiteralPath $safeZip).Hash -eq $initialZipHash) 'A second run at the same time changed the first archive.'

    $testState.DeviceRowsProduced = 0
    $testState.ProgramRowsProduced = 0
    $testState.ClientSettingRowsProduced = 0
    $testState.ClientSettingLookups = 0
    $quickRun = Invoke-TestInventory -Tag 'Sample' -QuickTest -IncludeDetails -IncludeSensitiveData -NoZip
    $testState.LargeInventory = $false
    Assert ($testState.DeviceRowsProduced -eq 20 -and $testState.ProgramRowsProduced -eq 20 -and
        $testState.ClientSettingRowsProduced -eq 20) 'QuickTest must stop the streaming mocks at 20 rows before buffering or exporting.'
    Assert ($testState.ClientSettingLookups -gt 0 -and $testState.ClientSettingLookups -le 20) 'QuickTest must cap detail lookups even when some calls return no rows.'
    $quickSettings = @(Import-Csv -LiteralPath (Join-Path $quickRun '04_ClientSettingValues.csv') -Delimiter ';')
    Assert ($quickSettings.Count -gt 0) 'QuickTest must retain client settings from successful detail lookups.'
    foreach ($csv in '03_Devices.csv', '04_ClientSettings.csv', '08_Programs.csv') {
        $quickRows = @(Import-Csv -LiteralPath (Join-Path $quickRun $csv) -Delimiter ';')
        Assert ($quickRows.Count -eq 20) "QuickTest must retain exactly 20 sample rows in $csv."
    }
    foreach ($file in (Get-ChildItem -LiteralPath $quickRun -Filter '*.csv' -File | Where-Object Name -ne '00_Summary.csv')) {
        $quickRows = @(Import-Csv -LiteralPath $file.FullName -Delimiter ';')
        Assert ($quickRows.Count -le 20) "QuickTest must cap section CSV $($file.Name) at 20 rows."
    }
    $quickSummary = @(Import-Csv -LiteralPath (Join-Path $quickRun '00_Summary.csv') -Delimiter ';')
    Assert ($quickSummary.Count -gt 20 -and -not ($quickSummary | Where-Object { $_.SampleLimit -ne '20' })) 'QuickTest must label all summary rows without capping the section list.'
    $quickHtml = Get-Content -LiteralPath (Join-Path $quickRun '00_Summary.html') -Raw
    Assert ((Split-Path -Path $quickRun -Leaf) -match 'Quick[ -]?Test' -and $quickHtml -match 'Quick[ -]?Test') 'QuickTest must be clear in the run folder name and HTML.'

    $aggregateRun = Invoke-TestInventory -Tag 'Aggregate' -SkipDeviceList -IncludeSensitiveData -NoZip
    foreach ($csv in '03_Devices.csv', '13_BitLockerVolumeStatus.csv', '14_CoManagementDeviceState.csv', '17_LocalAdminData_SMS_G_System_LocalGroupMember.csv') {
        Assert (-not (Test-Path -LiteralPath (Join-Path $aggregateRun $csv))) "SkipDeviceList must suppress $csv."
    }
    $aggregateHtml = Get-Content -LiteralPath (Join-Path $aggregateRun '00_Summary.html') -Raw
    Assert ($aggregateHtml -match 'Co-managed devices \(reported state\)</td>\s*<td>1</td>' -and
        $aggregateHtml -match 'BitLocker C: protection \(devices with known status\)</td>\s*<td>1 of 2' -and
        -not $aggregateHtml.Contains('Test endpoint')) 'SkipDeviceList must retain counts and omit device names from the suppressed previews.'
    $aggregateRules = @(Import-Csv -LiteralPath (Join-Path $aggregateRun '05_CollectionRules.csv') -Delimiter ';')
    Assert ($aggregateRules.Count -eq 1 -and $aggregateRules[0].RuleType -eq 'Query') 'SkipDeviceList must omit direct device membership rules.'

    $testState.DeviceFailure = $true
    $failedRun = Invoke-TestInventory -Tag 'Failure' -NoZip
    $summary = Import-Csv -LiteralPath (Join-Path $failedRun '00_Summary.csv') -Delimiter ';'
    Assert (($summary | Where-Object Section -eq '03_Devices').Status -eq 'Failed') 'The failed device query must appear as Failed.'
    $html = Get-Content -LiteralPath (Join-Path $failedRun '00_Summary.html') -Raw
    Assert ($html -match 'Devices \(visible All Systems records\)</td>\s*<td>Unknown</td>') 'A failed device query must display an unknown inventory count.'

    $providerRejected = $false
    try {
        & $subject -SiteCode $drive.Name -ProviderMachineName 'other-provider.invalid' -OutputPath '.\inventory' `
            -CustomerTag 'Mismatch' -NoZip 6>$null
    } catch {
        $providerRejected = $_.Exception.Message -like '*could not be verified*'
    }
    Assert $providerRejected 'An explicit provider different from the connected provider must be rejected.'
    Assert (-not $testState.AtSiteDrive) 'A provider mismatch must restore the original location.'
    $testState.ConnectedSiteCode = 'P02'
    $siteRejected = $false
    try {
        & $subject -SiteCode $drive.Name -OutputPath '.\inventory' -CustomerTag 'WrongSite' -NoZip 6>$null
    } catch {
        $siteRejected = $_.Exception.Message -like '*reports site P02 but P01 was requested*'
    }
    Assert $siteRejected 'An existing drive that reports a different site must be rejected.'
    Assert (-not $testState.AtSiteDrive) 'A site mismatch must restore the original location.'
    Assert ($testState.DeviceQueries -eq 5) 'A provider or site mismatch must stop before any inventory queries.'
    Assert ($testState.DriveChanges -eq 0) 'The script changed an existing CMSite drive.'
    Assert ($testState.QueryLimit -eq 1000 -and $testState.QueryLimitSets -eq 10) 'Each inventory run must raise and restore the query limit; runs stopped by validation must not change it.'
    Assert ($testState.CimComputers.Count -eq 5 -and @($testState.CimComputers | Where-Object { $_ -ne $testState.Provider }).Count -eq 0) 'CIM must use only the verified provider.'
    Assert ($testState.CimNamespaces.Count -gt 0 -and @($testState.CimNamespaces | Where-Object { $_ -ne 'root\SMS\site_P01' }).Count -eq 0) 'CIM queries must use only the selected site namespace.'
    Assert ($testState.SessionsRemoved -eq 5) 'The script must remove each synthetic CIM session it opened.'
    Write-Output 'PASS: CM inventory QuickTest, HTML, CI settings, Exploit Guard, device output controls, redaction, rerun isolation and provider validation.'
} finally {
    Microsoft.PowerShell.Management\Set-Location -LiteralPath $originalLocation.Path
    $resolvedTemp = (Resolve-Path -LiteralPath $tempRoot).ProviderPath.TrimEnd('\')
    $resolved = (Resolve-Path -LiteralPath $work).ProviderPath
    $expected = Join-Path $resolvedTemp (Split-Path -Path $work -Leaf)
    if ($resolved -eq $expected -and $resolved.StartsWith($resolvedTemp + '\CMInventoryTests-', [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
