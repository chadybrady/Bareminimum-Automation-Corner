<#
.SYNOPSIS
  Azure Configuration Drift Management Tool – snapshot, baseline, and drift detection
  across Entra ID, Intune, SharePoint, OneDrive, Microsoft 365 Groups, Teams, and
  Microsoft security posture. It captures tenant governance settings instead of
  enumerating every group, Team, SharePoint site, or OneDrive personal site.

.COVERAGE
  Entra ID : Conditional Access · Directory roles + PIM · Enterprise apps + OAuth2 grants
             · Named locations + auth methods policy + authorization policy
  Intune   : Device configuration · Compliance · App protection · Scripts + health scripts
             · Enrollment configurations · App assignments · Security baselines
             · Feature update profiles · Quality update profiles
  M365     : SharePoint / OneDrive tenant settings · Microsoft 365 Group governance
             · Teams tenant policies · Microsoft Secure Score controls
  Exchange : Organization · Mail flow · Client access · Defender for Office 365 policies

.MODES
  Snapshot      – Collect current state from all selected endpoints and export to JSON
  SetBaseline   – Approve a reviewed local or Blob snapshot as an immutable version
  CheckDrift    – Compare current state against a baseline and produce a drift report
  ListBaselines – List available baselines (local + Azure Blob if configured)

.RUNBOOK USAGE
  The script auto-detects Azure Automation context ($PSPrivateMetadata.JobId) and:
    · Authenticates via Managed Identity (system-assigned by default)
    · Skips interactive prompts / menus
    · Reports collection issues on the warning stream

  Required Automation Account modules:
    Microsoft.Graph.Authentication, Az.Accounts, Az.Storage

  Required Graph API app roles on the Managed Identity:
    Policy.Read.All, RoleManagement.Read.Directory, Application.Read.All,
    Directory.Read.All, DeviceManagementConfiguration.Read.All,
    DeviceManagementApps.Read.All, DeviceManagementServiceConfig.Read.All,
    DeviceManagementScripts.Read.All,
    SharePointTenantSettings.Read.All, SecurityEvents.Read.All

  Teams tenant policies use the MicrosoftTeams module and delegated interactive or
  device-code authentication. They are not collected by an Automation Account or
  Graph client-secret authentication.

  Exchange tenant policies use the ExchangeOnlineManagement module and delegated
  interactive or device-code authentication. They are not collected by an Automation
  Account or Graph client-secret authentication.

  Azure RBAC can be scoped to the run and approved baseline containers.
  See the README for the separate collection, comparison and approval roles.

.LOCAL USAGE
  Run interactively – opens a browser for user sign-in:
    ./AzureConfigDrift.ps1

  Run with device code (SSH / headless terminal, no browser available):
    ./AzureConfigDrift.ps1 -AuthMethod DeviceCode

  Run as an Enterprise Application (app-only, client secret):
    ./AzureConfigDrift.ps1 -AuthMethod ClientCredentials \
        -TenantId '00000000-0000-0000-0000-000000000000' \
        -ClientId  '11111111-0000-0000-0000-000000000000' \
        -ClientSecret $env:APP_SECRET -Mode Snapshot -Unattended

  Target a specific tenant:
    ./AzureConfigDrift.ps1 -TenantId '00000000-0000-0000-0000-000000000000'

.NOTES
  Requires PowerShell 7.0+
  Modules: Microsoft.Graph.Authentication, Az.Accounts (for MI/SP), Az.Storage (for blob)
#>

#Requires -Version 7.0

[CmdletBinding()]
param(
  # Operating mode. Omit for interactive menu.
  [ValidateSet('Snapshot', 'SetBaseline', 'CheckDrift', 'ListBaselines', 'ListEndpoints')]
  [string]$Mode,

  # Root folder for all run output and local baselines.
  [string]$OutputPath = '.\AzureConfigDrift',

  # Endpoints to collect. Defaults to all. Valid values:
  # EntraCA, EntraDirectoryRoles, EntraEnterpriseApps, EntraAuthMethods,
  # IntuneDeviceConfig, IntuneCompliance, IntuneAppProtection,
  # IntuneScripts, IntuneEnrollment, IntuneAppAssignments,
  # IntuneSecurityBaselines, IntuneFeatureUpdateProfiles, IntuneQualityUpdateProfiles,
  # SharePointOneDriveTenantSettings, M365GroupGovernance, TeamsTenantPolicies,
  # DefenderSecurityPosture, ExchangeOrganization, ExchangeMailFlow,
  # ExchangeClientAccess, ExchangeDefenderForOffice
  [string[]]$Endpoints,

  # Comma-separated endpoint keys for hosts with string-only runbook parameters.
  [string]$EndpointList,

  # Baseline name for SetBaseline (save) or CheckDrift (load).
  [string]$BaselineName,

  # Immutable version. Required for unattended CheckDrift.
  [string]$BaselineVersion,

  # Reviewed local snapshot folder or the ID under runs/ in Blob (SetBaseline).
  [string]$SnapshotPath,
  [string]$SnapshotRunId,

  # Baseline description (SetBaseline mode).
  [string]$BaselineDescription = '',

  # Upload the current run / baseline to Azure Blob Storage.
  [switch]$UploadToBlob,

  # Azure Storage account name (required when -UploadToBlob).
  [string]$StorageAccountName,

  # Blob container name (default: drift-management).
  [string]$ContainerName = 'drift-management',

  # Optional separate private container for approved baseline versions.
  [string]$BaselineContainerName,

  # Suppress all interactive prompts; fail on missing required params.
  [switch]$Unattended,

  # Client ID of a user-assigned Managed Identity (optional; omit for system-assigned).
  [string]$ManagedIdentityClientId,

  # Graph / Azure authentication method when running locally.
  # Interactive        – opens a browser pop-up (default).
  # DeviceCode         – prints a code to enter at aka.ms/devicelogin; use this on headless
  #                      terminals, SSH sessions, or when a browser is unavailable.
  # ClientCredentials  – app-only sign-in via an Entra App Registration client secret.
  #                      Requires -TenantId, -ClientId, and -ClientSecret.
  # Managed Identity is used automatically when the script is running as a Runbook.
  [ValidateSet('Interactive', 'DeviceCode', 'ClientCredentials')]
  [string]$AuthMethod = 'Interactive',

  # Entra tenant ID to authenticate against. Required for ClientCredentials auth.
  [string]$TenantId,

  # App Registration Application (client) ID. Required when -AuthMethod ClientCredentials.
  [string]$ClientId,

  # App Registration client secret. Required when -AuthMethod ClientCredentials.
  # Pass as a SecureString, e.g.: -ClientSecret (ConvertTo-SecureString $env:APP_SECRET -AsPlainText -Force)
  [SecureString]$ClientSecret,

  # When specified with CheckDrift, fetches Intune and Entra audit logs to populate
  # the ModifiedBy field in drift rows. Requires AuditLog.Read.All consent.
  [switch]$IncludeAuditData,

  # Internal use only. Prevents Exchange collection child processes from spawning
  # another child process.
  [switch]$IsolatedExchangeProcess,

  # Internal use only. JSON-serialized Exchange endpoint names for the child
  # PowerShell process, where command-line argument binding cannot preserve an
  # array parameter.
  [string]$IsolatedExchangeEndpointsJson
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ─── Constants ───────────────────────────────────────────────────────────────

$script:ToolVersion = '1.9'
$script:ToolName    = 'Azure Config Drift'

$script:AllEndpoints = @(
  'EntraCA', 'EntraDirectoryRoles', 'EntraEnterpriseApps', 'EntraAuthMethods',
  'IntuneDeviceConfig', 'IntuneCompliance', 'IntuneAppProtection',
  'IntuneScripts', 'IntuneEnrollment', 'IntuneAppAssignments', 'IntuneSecurityBaselines',
  'IntuneFeatureUpdateProfiles', 'IntuneQualityUpdateProfiles',
  'SharePointOneDriveTenantSettings', 'M365GroupGovernance', 'TeamsTenantPolicies',
  'DefenderSecurityPosture', 'ExchangeOrganization', 'ExchangeMailFlow',
  'ExchangeClientAccess', 'ExchangeDefenderForOffice'
)

$script:DelegatedOnlyEndpoints = @(
  'TeamsTenantPolicies',
  'ExchangeOrganization', 'ExchangeMailFlow', 'ExchangeClientAccess', 'ExchangeDefenderForOffice'
)
$script:ExchangeEndpoints = @(
  'ExchangeOrganization', 'ExchangeMailFlow', 'ExchangeClientAccess', 'ExchangeDefenderForOffice'
)

$script:EndpointLabels = @{
  EntraCA              = 'Entra – Conditional Access'
  EntraDirectoryRoles  = 'Entra – Directory Roles + PIM'
  EntraEnterpriseApps  = 'Entra – Enterprise Apps + OAuth2'
  EntraAuthMethods     = 'Entra – Auth Methods + Named Locations'
  IntuneDeviceConfig   = 'Intune – Device Configurations'
  IntuneCompliance     = 'Intune – Compliance Policies'
  IntuneAppProtection  = 'Intune – App Protection Policies'
  IntuneScripts        = 'Intune – Scripts + Health Scripts'
  IntuneEnrollment     = 'Intune – Enrollment Configurations'
  IntuneAppAssignments = 'Intune – App Assignments'
  IntuneSecurityBaselines      = 'Intune – Security Baselines'
  IntuneFeatureUpdateProfiles  = 'Intune – Feature Update Profiles'
  IntuneQualityUpdateProfiles  = 'Intune – Quality Update Profiles'
  SharePointOneDriveTenantSettings = 'SharePoint / OneDrive – Tenant Settings'
  M365GroupGovernance         = 'Microsoft 365 – Group Governance'
  TeamsTenantPolicies         = 'Microsoft Teams – Tenant Policies'
  DefenderSecurityPosture     = 'Microsoft Defender – Secure Score Controls'
  ExchangeOrganization         = 'Exchange Online – Organization'
  ExchangeMailFlow             = 'Exchange Online – Mail Flow'
  ExchangeClientAccess         = 'Exchange Online – Client Access'
  ExchangeDefenderForOffice    = 'Defender for Office 365 – Policies'
}

$script:EndpointScopes = @{
  EntraCA = @('Policy.Read.All')
  EntraDirectoryRoles = @('RoleManagement.Read.Directory')
  EntraEnterpriseApps = @('Application.Read.All', 'Directory.Read.All')
  EntraAuthMethods = @('Policy.Read.All')
  IntuneDeviceConfig = @('DeviceManagementConfiguration.Read.All')
  IntuneCompliance = @('DeviceManagementConfiguration.Read.All')
  IntuneAppProtection = @('DeviceManagementApps.Read.All')
  IntuneScripts = @('DeviceManagementScripts.Read.All')
  IntuneEnrollment = @('DeviceManagementServiceConfig.Read.All')
  IntuneAppAssignments = @('DeviceManagementApps.Read.All')
  IntuneSecurityBaselines = @('DeviceManagementConfiguration.Read.All')
  IntuneFeatureUpdateProfiles = @('DeviceManagementConfiguration.Read.All')
  IntuneQualityUpdateProfiles = @('DeviceManagementConfiguration.Read.All')
  SharePointOneDriveTenantSettings = @('SharePointTenantSettings.Read.All')
  M365GroupGovernance = @('Directory.Read.All')
  DefenderSecurityPosture = @('SecurityEvents.Read.All')
}

$script:TeamsConnected = $false
$script:ExchangeConnected = $false
$script:ExchangeConnectionId = $null
$script:GraphConnected = $false
$script:SnapshotTenantId = $null
$script:ExpectedTenantId = $TenantId
$script:LastSnapshotEndpointStatus = @{}

# Detect Azure Automation Runbook context
$script:IsRunbook = $false
try {
  if ($PSPrivateMetadata.JobId.Guid) { $script:IsRunbook = $true }
} catch {}

# In runbook context, unattended is always true
if ($script:IsRunbook) {
  $Unattended = $true
  if (-not $PSBoundParameters.ContainsKey('OutputPath')) {
    $OutputPath = Join-Path ([IO.Path]::GetTempPath()) 'AzureConfigDrift'
  }
}

# ─── UI / Output Helpers ─────────────────────────────────────────────────────

function Write-Out {
  param([string]$Message, [string]$Color = '')
  if ($script:IsRunbook) {
    # Keep human-readable messages off the success stream used by collectors.
    if ($Color -in @('DarkYellow', 'Red')) {
      Write-Warning $Message -WarningAction Continue
    } else {
      Write-Verbose $Message -Verbose
    }
  } else {
    if ($Color) {
      Write-Host $Message -ForegroundColor $Color
    } else {
      Write-Host $Message
    }
  }
}

function Write-Step  { param([string]$m) Write-Out "  ▶ $m" -Color Yellow     }
function Write-Ok    { param([string]$m) Write-Out "  ✓ $m" -Color Green      }
function Write-Info  { param([string]$m) Write-Out "  · $m" -Color Gray       }
function Write-Warn  { param([string]$m) Write-Out "  ⚠ $m" -Color DarkYellow }
function Write-Fail  { param([string]$m) Write-Out "  ✗ $m" -Color Red        }

function Show-Banner {
  if ($Unattended) { return }
  Write-Host ''
  Write-Host '  ╔══════════════════════════════════════════════════════════════╗' -ForegroundColor Cyan
  Write-Host '  ║                                                              ║' -ForegroundColor Cyan
  Write-Host "  ║   Azure Config Drift · v$($script:ToolVersion)                               ║" -ForegroundColor Cyan
  Write-Host '  ║   Bareminimum Automation                                     ║' -ForegroundColor DarkCyan
  Write-Host '  ║                                                              ║' -ForegroundColor Cyan
  Write-Host '  ╚══════════════════════════════════════════════════════════════╝' -ForegroundColor Cyan
  Write-Host ''
}

# ─── Filesystem Helpers ──────────────────────────────────────────────────────

function Ensure-Folder {
  param([Parameter(Mandatory)][string]$Path)
  if (-not (Test-Path $Path)) {
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
  }
}

function Write-JsonFile {
  param(
    [Parameter(Mandatory)][AllowNull()]$Object,
    [Parameter(Mandatory)][string]$Path
  )
  ConvertTo-Json -InputObject $Object -Depth 100 -WarningAction Stop | Set-Content -LiteralPath $Path -Encoding UTF8
}

function ConvertFrom-DriftJson {
  param([Parameter(Mandatory)][string]$Json)

  $params = @{ AsHashtable = $true }
  if ($PSVersionTable.PSVersion -ge [version]'7.5') { $params.DateKind = 'String' }
  ConvertFrom-Json -InputObject $Json @params
}

function Read-DriftJson {
  param([Parameter(Mandatory)][string]$Path)

  ConvertFrom-DriftJson -Json (Get-Content -LiteralPath $Path -Raw)
}

# ─── Module Helper ───────────────────────────────────────────────────────────

function Ensure-Module {
  param([Parameter(Mandatory)][string]$Name)
  if ($script:IsRunbook) { return }  # modules pre-loaded in Automation Account
  if (-not (Get-Module -ListAvailable -Name $Name -ErrorAction SilentlyContinue)) {
    Write-Step "Installing module $Name..."
    Install-Module -Name $Name -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
  }
  Import-Module -Name $Name -ErrorAction Stop
}

function Ensure-ExchangeOnlineManagementModule {
  [CmdletBinding()]
  param()

  $minimumSupportedVersion = [version]'7.4.0'
  if ($PSVersionTable.PSVersion -lt $minimumSupportedVersion) {
    throw "Exchange endpoints require PowerShell 7.4 or later. Current version: $($PSVersionTable.PSVersion)."
  }

  # Exchange collection normally runs in an isolated child process because
  # Exchange, Microsoft Graph, and Microsoft Teams ship incompatible MSAL
  # versions. This version is loaded only in that clean child process.
  $compatibleVersion = [version]'3.9.2'
  $loadedModule = Get-Module -Name 'ExchangeOnlineManagement'
  if ($loadedModule -and $loadedModule.Version -eq $compatibleVersion) {
    return
  }
  if ($loadedModule -and $loadedModule.Version -ne $compatibleVersion) {
    throw "ExchangeOnlineManagement $($loadedModule.Version) is already loaded in this PowerShell session. Start a new PowerShell session and run the tool again; it requires ExchangeOnlineManagement $compatibleVersion to avoid an MSAL assembly conflict."
  }

  $module = Get-Module -ListAvailable -Name 'ExchangeOnlineManagement' |
    Where-Object { $_.Version -eq $compatibleVersion } |
    Select-Object -First 1
  if (-not $module) {
    Write-Step "Installing ExchangeOnlineManagement $compatibleVersion for PowerShell $($PSVersionTable.PSVersion)..."
    Install-Module -Name 'ExchangeOnlineManagement' -RequiredVersion $compatibleVersion -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
    $module = Get-Module -ListAvailable -Name 'ExchangeOnlineManagement' |
      Where-Object { $_.Version -eq $compatibleVersion } |
      Select-Object -First 1
  }
  if (-not $module) {
    throw "ExchangeOnlineManagement $compatibleVersion could not be installed for PowerShell $($PSVersionTable.PSVersion). Upgrade to PowerShell 7.6 or install the compatible module version manually."
  }
  Assert-CompatibleExchangeAssemblyState -CompatibleModuleBase $module.ModuleBase
  Import-Module -Name $module.Path -Force -ErrorAction Stop
}

function Assert-CompatibleExchangeAssemblyState {
  <#
  .SYNOPSIS
    Stops execution when an incompatible Exchange client assembly is already loaded.

  .DESCRIPTION
    .NET assemblies cannot be unloaded by Remove-Module. A previously loaded
    Exchange REST client can make Microsoft Graph authentication fail with a
    misleading Microsoft.Identity.Client method-not-found error. The client
    assembly from the required ExchangeOnlineManagement version is safe.
  #>
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$CompatibleModuleBase)

  $exchangeAssembly = [AppDomain]::CurrentDomain.GetAssemblies() |
    Where-Object { $_.GetName().Name -eq 'Microsoft.Exchange.Management.RestApiClient' } |
    Select-Object -First 1
  if (-not $exchangeAssembly) { return }

  $assemblyPath = $exchangeAssembly.Location
  $compatibleAssemblyPath = Join-Path $CompatibleModuleBase 'netCore/Microsoft.Exchange.Management.RestApiClient.dll'
  if ($assemblyPath -and ([string]::Equals(
    [IO.Path]::GetFullPath($assemblyPath),
    [IO.Path]::GetFullPath($compatibleAssemblyPath),
    [StringComparison]::OrdinalIgnoreCase
  ))) {
    return
  }

  $reportedAssemblyPath = if ($assemblyPath) { $assemblyPath } else { 'an unknown location' }
  throw "An incompatible Exchange REST API client assembly is already loaded from '$reportedAssemblyPath'. Close this PowerShell terminal (or restart VS Code), open a new terminal, and run the tool again. Remove-Module cannot unload .NET assemblies."
}

# ─── Graph Helpers ───────────────────────────────────────────────────────────

function Normalize-GraphUri {
  param([string]$Uri)
  if ($Uri.StartsWith('/')) {
    if ($Uri.StartsWith('/v1.0/') -or $Uri.StartsWith('/beta/')) { return $Uri }
    return "/v1.0$Uri"
  }
  if ($Uri -match '^https://graph\.microsoft\.com/(v1\.0|beta)/') { return $Uri }
  if ($Uri -match '^https://graph\.microsoft\.com/') {
    return $Uri -replace '^https://graph\.microsoft\.com/', 'https://graph.microsoft.com/v1.0/'
  }
  return $Uri
}

function Get-GraphPropValue {
  param(
    [Parameter(Mandatory)][object]$Obj,
    [Parameter(Mandatory)][string]$Name
  )
  if ($null -eq $Obj) { return $null }
  if ($Obj -is [System.Collections.IDictionary]) {
    if ($Obj.Contains($Name)) { return $Obj[$Name] }
    return $null
  }
  $p = $Obj.PSObject.Properties[$Name]
  if ($p) { return $p.Value }
  return $null
}

function Get-GraphPaged {
  param(
    [Parameter(Mandatory)][string]$Uri,
    [int]$MaxRetries = 5
  )
  $all  = [System.Collections.Generic.List[object]]::new()
  $next = Normalize-GraphUri -Uri $Uri

  while ($null -ne $next) {
    $resp    = $null
    $attempt = 0
    while ($attempt -le $MaxRetries) {
      try {
        $resp = Invoke-MgGraphRequest -Method GET -Uri $next
        break
      } catch {
        $statusCode = $null
        try { $statusCode = $_.Exception.Response.StatusCode.value__ } catch {}
        if ($statusCode -eq 429 -and $attempt -lt $MaxRetries) {
          $retryAfter = $null
          try { $retryAfter = [int]$_.Exception.Response.Headers.RetryAfter.Delta.TotalSeconds } catch {}
          $wait = if ($retryAfter -and $retryAfter -gt 0) { $retryAfter } else { [int][math]::Pow(2, $attempt + 1) }
          Write-Warn "Graph throttled (429) – waiting ${wait}s (retry $($attempt+1)/$MaxRetries)..."
          Start-Sleep -Seconds $wait
          $attempt++
        } else { throw }
      }
    }

    # Preserve an empty array as a valid response and reject missing or malformed pages.
    $items = if ($resp -is [System.Collections.IDictionary]) {
      ,$resp['value']
    } elseif ($null -ne $resp) {
      $valueProperty = $resp.PSObject.Properties['value']
      if ($valueProperty) { ,$valueProperty.Value }
    }
    if ($items -isnot [System.Collections.IList]) {
      throw 'Microsoft Graph returned an invalid collection response. Expected an array in value.'
    }
    foreach ($item in $items) {
      if ($null -eq $item) { throw 'Microsoft Graph returned a null collection item.' }
      [void]$all.Add($item)
    }

    $nl = Get-GraphPropValue -Obj $resp -Name '@odata.nextLink'
    if (-not $nl) { $nl = Get-GraphPropValue -Obj $resp -Name 'odata.nextLink' }
    $next = if ($nl) { Normalize-GraphUri -Uri $nl } else { $null }
  }
  return $all
}

function Invoke-GraphSingle {
  param([Parameter(Mandatory)][string]$Uri)
  Invoke-MgGraphRequest -Method GET -Uri (Normalize-GraphUri $Uri)
}

function Get-RequiredScopesForEndpoints {
  param([string[]]$SelectedEndpoints, [switch]$IncludeAudit)

  $scopes = @(foreach ($endpoint in $SelectedEndpoints) { $script:EndpointScopes[$endpoint] })
  if ($IncludeAudit) {
    $scopes += 'AuditLog.Read.All'
    if ($SelectedEndpoints -like 'Intune*') { $scopes += 'DeviceManagementConfiguration.Read.All' }
  }
  $scopes | Sort-Object -Unique
}

function Get-EndpointRequirements {
  param([string[]]$SelectedEndpoints)

  $unknown = @($SelectedEndpoints | Where-Object { $_ -notin $script:AllEndpoints })
  if ($unknown.Count) { throw "Invalid endpoint name(s): $($unknown -join ', ')." }
  foreach ($name in $script:AllEndpoints) {
    if ($SelectedEndpoints -and $name -notin $SelectedEndpoints) { continue }
    $delegatedOnly = $name -in $script:DelegatedOnlyEndpoints
    [pscustomobject]@{
      Endpoint = $name
      SupportsManagedIdentity = -not $delegatedOnly
      GraphPermissions = @(if (-not $delegatedOnly) { $script:EndpointScopes[$name] })
    }
  }
}

function ConvertFrom-EndpointList {
  param([string]$List)

  $names = @($List -split ',' | ForEach-Object { $_.Trim() })
  if ('' -in $names) { throw '-EndpointList must contain comma-separated endpoint keys without empty entries.' }
  $names
}

function Assert-TenantMatch {
  param([string]$ActualTenantId, [string]$ExpectedTenantId, [string]$Source)

  $parsed = [guid]::Empty
  if (-not [guid]::TryParseExact($ActualTenantId, 'D', [ref]$parsed) -or $parsed -eq [guid]::Empty) {
    throw "$Source did not supply a valid tenant ID."
  }
  if ($ExpectedTenantId -and $ActualTenantId -ne $ExpectedTenantId) {
    throw "$Source tenant '$ActualTenantId' does not match expected tenant '$ExpectedTenantId'."
  }
}

function Confirm-SnapshotTenant {
  param([string]$ActualTenantId, [string]$Source)

  $expected = $script:SnapshotTenantId ?? $script:ExpectedTenantId
  Assert-TenantMatch -ActualTenantId $ActualTenantId -ExpectedTenantId $expected -Source $Source
  $script:SnapshotTenantId = $ActualTenantId
}

function Connect-TeamsForSnapshot {
  <#
  .SYNOPSIS
    Connects to Microsoft Teams PowerShell for tenant-policy collection.

  .DESCRIPTION
    Establishes a separate delegated Teams session because tenant policy cmdlets
    aren't exposed through the Microsoft Graph connection used by this tool.

  .NOTES
    Read-only. Requires the MicrosoftTeams module and an account permitted to
    read Teams tenant policies.
  #>
  [CmdletBinding()]
  param()

  if ($script:TeamsConnected) { return }
  if ($script:IsRunbook -or $AuthMethod -eq 'ClientCredentials') {
    throw 'TeamsTenantPolicies requires delegated Interactive or DeviceCode authentication. MicrosoftTeams certificate authentication is not configured by this tool.'
  }

  Write-Step 'Authenticating to Microsoft Teams PowerShell...'
  $teamsParams = @{ ErrorAction = 'Stop' }
  $targetTenant = $script:SnapshotTenantId ?? $script:ExpectedTenantId
  if ($targetTenant) { $teamsParams['TenantId'] = $targetTenant }
  if ($AuthMethod -eq 'DeviceCode') { $teamsParams['UseDeviceAuthentication'] = $true }
  $teamsContext = Connect-MicrosoftTeams @teamsParams
  $script:TeamsConnected = $true
  Confirm-SnapshotTenant -ActualTenantId (Get-GraphPropValue -Obj $teamsContext -Name 'TenantId') -Source 'Teams'
  Write-Ok 'Connected to Microsoft Teams PowerShell.'
}

function Test-IsTeamsFeatureNotEnabled {
  <#
  .SYNOPSIS
    Identifies a Teams cmdlet unavailable because its feature isn't enabled.

  .DESCRIPTION
    Some MicrosoftTeams module commands are exposed before their backing service
    type is enabled for a tenant. The service reports this as error 40003.
  #>
  [CmdletBinding()]
  param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

  $message = $ErrorRecord.Exception.Message
  return $message -match '(?i)not currently enabled in flighting' -or
    $message -match '"errorCode"\s*:\s*"?40003"?'
}

function Connect-ExchangeForSnapshot {
  <#
  .SYNOPSIS
    Connects to Exchange Online PowerShell for tenant-policy collection.

  .DESCRIPTION
    Establishes a separate delegated Exchange Online session because Exchange
    policy cmdlets aren't exposed through the Microsoft Graph connection.

  .NOTES
    Read-only. Requires ExchangeOnlineManagement and Exchange RBAC access to
    the selected tenant policy surfaces.
  #>
  [CmdletBinding()]
  param()

  if ($script:ExchangeConnected) { return }
  if ($script:IsRunbook -or $AuthMethod -eq 'ClientCredentials') {
    throw 'Exchange endpoints require delegated Interactive or DeviceCode authentication. Exchange certificate or managed-identity authentication is not configured by this tool.'
  }

  Write-Step 'Authenticating to Exchange Online PowerShell...'
  $existingConnectionIds = @(
    Get-ConnectionInformation -ErrorAction Stop |
      ForEach-Object { [string]$_.ConnectionId }
  )
  $exchangeParams = @{
    ShowBanner = $false
    ErrorAction = 'Stop'
  }
  if ($AuthMethod -eq 'DeviceCode') { $exchangeParams['Device'] = $true }
  Connect-ExchangeOnline @exchangeParams | Out-Null

  $newConnections = @(
    Get-ConnectionInformation -ErrorAction Stop |
      Where-Object { $_.State -eq 'Connected' -and $_.ConnectionId -notin $existingConnectionIds }
  )
  if ($newConnections.Count -ne 1) {
    foreach ($connection in $newConnections) {
      try {
        Disconnect-ExchangeOnline -ConnectionId $connection.ConnectionId -Confirm:$false | Out-Null
      } catch {
        Write-Warn "Could not disconnect an untracked Exchange Online session: $_"
      }
    }
    throw "Exchange Online connection tracking failed: expected one new connection but found $($newConnections.Count)."
  }

  $script:ExchangeConnectionId = [string]$newConnections[0].ConnectionId
  try {
    Confirm-SnapshotTenant -ActualTenantId ([string]$newConnections[0].TenantID) -Source 'Exchange Online'
  } catch {
    try {
      Disconnect-ExchangeOnline -ConnectionId $script:ExchangeConnectionId -Confirm:$false | Out-Null
    } catch {
      Write-Warn "Could not disconnect the Exchange Online session: $_"
    }
    $script:ExchangeConnectionId = $null
    throw
  }

  $script:ExchangeConnected = $true
  Write-Ok 'Connected to Exchange Online PowerShell.'
}

function Test-IsExchangeCapabilityUnavailable {
  <#
  .SYNOPSIS
    Identifies confirmed license or feature availability failures.

  .DESCRIPTION
    Defender for Office 365 cmdlets can be present in the module while their
    service feature isn't available in a tenant. Permission and transport errors
    aren't classified as capability failures.
  #>
  [CmdletBinding()]
  param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

  $message = $ErrorRecord.Exception.Message
  return $message -match '(?i)(feature|capability).{0,80}(not|isn''t).{0,40}(enabled|available)' -or
    $message -match '(?i)(requires|does not have).{0,80}(license|licence)' -or
    $message -match '(?i)(not licensed|license is required)'
}

function Invoke-ExchangeSnapshotCommand {
  <#
  .SYNOPSIS
    Invokes one reviewed Exchange policy cmdlet and records its collection state.

  .DESCRIPTION
    Ensures every collection is complete when the cmdlet supports ResultSize.
    Only explicitly optional Defender capability failures become visible skipped
    records; other failures propagate to the containing Exchange endpoint.
  #>
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Name,
    [hashtable]$AdditionalParameters = @{},
    [switch]$CapabilityOptional
  )

  $command = Get-Command -Name $Name -ErrorAction SilentlyContinue
  if (-not $command) {
    throw "Exchange command '$Name' isn't available in the connected session. Verify the ExchangeOnlineManagement module version and the account's Exchange RBAC permissions."
  }

  $parameters = @{ ErrorAction = 'Stop' }
  if ($command.Parameters.ContainsKey('ResultSize')) {
    $parameters['ResultSize'] = 'Unlimited'
  }
  foreach ($key in $AdditionalParameters.Keys) {
    $parameters[$key] = $AdditionalParameters[$key]
  }

  try {
    return [pscustomobject]@{
      status = 'Collected'
      reason = ''
      data   = @(& $command @parameters | ForEach-Object { ConvertTo-ExchangeSnapshotValue -Value $_ })
    }
  } catch {
    if ($CapabilityOptional -and (Test-IsExchangeCapabilityUnavailable -ErrorRecord $_)) {
      Write-Warn "  Skipping ${Name}: Exchange reports that the required Defender feature or license is unavailable."
      return [pscustomobject]@{
        status = 'Skipped'
        reason = 'The required Defender for Office 365 feature or license is unavailable in this tenant.'
        data   = @()
      }
    }
    throw
  }
}

function ConvertTo-ExchangeSnapshotValue {
  <#
  .SYNOPSIS
    Removes volatile Exchange remoting metadata from a policy result.

  .DESCRIPTION
    Exchange cmdlets return server and remoting metadata that can change without
    a configuration change. Recursively removing those fields prevents false
    positives while retaining the returned policy configuration.
  #>
  [CmdletBinding()]
  param([AllowNull()]$Value)

  if ($null -eq $Value -or
      $Value -is [string] -or
      $Value -is [char] -or
      $Value -is [bool] -or
      $Value -is [byte] -or
      $Value -is [sbyte] -or
      $Value -is [int16] -or
      $Value -is [uint16] -or
      $Value -is [int32] -or
      $Value -is [uint32] -or
      $Value -is [int64] -or
      $Value -is [uint64] -or
      $Value -is [single] -or
      $Value -is [double] -or
      $Value -is [decimal] -or
      $Value -is [datetime] -or
      $Value -is [datetimeoffset] -or
      $Value -is [timespan] -or
      $Value -is [guid] -or
      $Value -is [System.Enum]) {
    return $Value
  }

  $volatileProperties = @(
    'WhenChanged', 'WhenChangedUTC', 'WhenCreated', 'WhenCreatedUTC',
    'ExchangeVersion', 'AdminDisplayVersion', 'ObjectState',
    'RunspaceId', 'PSComputerName', 'PSShowComputerName', 'PSSourceJobInstanceId'
  )

  if ($Value -is [System.Collections.IDictionary]) {
    $snapshot = [ordered]@{}
    foreach ($key in $Value.Keys) {
      if ($key -notin $volatileProperties) {
        $snapshot[$key] = ConvertTo-ExchangeSnapshotValue -Value $Value[$key]
      }
    }
    return [pscustomobject]$snapshot
  }

  if ($Value -is [System.Collections.IEnumerable]) {
    return @($Value | ForEach-Object { ConvertTo-ExchangeSnapshotValue -Value $_ })
  }

  $properties = @($Value.PSObject.Properties | Where-Object { $_.Name -notin $volatileProperties })
  if ($properties.Count -eq 0) { return $Value }

  $snapshot = [ordered]@{}
  foreach ($property in $properties) {
    $snapshot[$property.Name] = ConvertTo-ExchangeSnapshotValue -Value $property.Value
  }
  return [pscustomobject]$snapshot
}

function Get-ExchangeSnapshotItemIdentity {
  <#
  .SYNOPSIS
    Returns a stable identifier for an Exchange policy object.
  #>
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Value,
    [Parameter(Mandatory)][int]$Index
  )

  foreach ($property in @('ExternalDirectoryObjectId', 'Guid', 'Identity', 'Id', 'Name', 'DomainName', 'PrimarySmtpAddress')) {
    $candidate = Get-GraphPropValue -Obj $Value -Name $property
    if ($null -ne $candidate -and -not [string]::IsNullOrWhiteSpace([string]$candidate)) {
      return [string]$candidate
    }
  }
  return "index-$Index"
}

function Get-ExchangeEndpointSnapshot {
  <#
  .SYNOPSIS
    Collects a reviewed set of Exchange Online tenant policy commands.

  .DESCRIPTION
    Emits one snapshot record per command, enabling drift reports to identify
    the Exchange configuration surface that changed without collecting mailbox
    or recipient data.
  #>
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Endpoint,
    [Parameter(Mandatory)][object[]]$Definitions
  )

  Connect-ExchangeForSnapshot
  $records = [System.Collections.Generic.List[object]]::new()

  foreach ($definition in $Definitions) {
    $name = [string]$definition.Name
    Write-Info "  Reading $name..."
    $invokeParams = @{
      Name = $name
      CapabilityOptional = ($definition.ContainsKey('CapabilityOptional') -and [bool]$definition.CapabilityOptional)
    }
    if ($definition.ContainsKey('AdditionalParameters')) {
      $invokeParams['AdditionalParameters'] = $definition.AdditionalParameters
    }
    $result = Invoke-ExchangeSnapshotCommand @invokeParams
    $recordKey = if ($definition.ContainsKey('Key')) { [string]$definition.Key } else { $name }

    if ($result.status -eq 'Collected') {
      if ($result.data.Count -eq 0) { continue }

      $index = 0
      foreach ($item in $result.data) {
        $index++
        $itemId = Get-ExchangeSnapshotItemIdentity -Value $item -Index $index
        $itemName = Get-GraphPropValue -Obj $item -Name 'DisplayName'
        if (-not $itemName) { $itemName = Get-GraphPropValue -Obj $item -Name 'Name' }
        if (-not $itemName) { $itemName = $itemId }

        [void]$records.Add([pscustomobject]@{
          id               = "$Endpoint/$recordKey/$itemId"
          displayName      = "$($definition.DisplayName) – $itemName"
          command          = $name
          collectionStatus = $result.status
          collectionReason = $result.reason
          settings         = $item
        })
      }
      continue
    }

    [void]$records.Add([pscustomobject]@{
      id               = "$Endpoint/$recordKey"
      displayName      = [string]$definition.DisplayName
      command          = $name
      collectionStatus = $result.status
      collectionReason = $result.reason
      settings         = $result.data
    })
  }

  return $records
}

function Add-CollectionIssue {
  param([Parameter(Mandatory)][string]$Message)

  $script:CollectionIssues.Add($Message)
  Write-Warn $Message
}

function Get-IntuneAssignments {
  param(
    [Parameter(Mandatory)][string]$Uri,
    [Parameter(Mandatory)][string]$ResourceName
  )

  try {
    return @(Get-GraphPaged -Uri $Uri)
  } catch {
    Add-CollectionIssue "  Assignments for '$ResourceName': $_"
    return @()
  }
}

# ─── Endpoint Collectors ─────────────────────────────────────────────────────

function Get-EntraCASnapshot {
  Write-Info 'Collecting Conditional Access policies...'
  $policies = Get-GraphPaged -Uri '/v1.0/identity/conditionalAccess/policies'
  return $policies | ForEach-Object {
    [pscustomobject]@{
      id          = $_.id
      displayName = $_.displayName
      state       = $_.state
      conditions  = $_.conditions
      grantControls  = $_.grantControls
      sessionControls = $_.sessionControls
      createdDateTime  = $_.createdDateTime
      modifiedDateTime = $_.modifiedDateTime
    }
  }
}

function Get-EntraDirectoryRolesSnapshot {
  Write-Info 'Collecting directory roles, assignments, and PIM eligibility...'

  $roleDefs    = Get-GraphPaged -Uri '/v1.0/roleManagement/directory/roleDefinitions?$select=id,displayName,isBuiltIn,isEnabled'
  $assignments = Get-GraphPaged -Uri '/v1.0/roleManagement/directory/roleAssignments?$expand=principal'

  $pimEligible = @()
  try {
    $pimEligible = Get-GraphPaged -Uri '/v1.0/roleManagement/directory/roleEligibilityScheduleInstances'
  } catch {
    Add-CollectionIssue "PIM eligible assignments: $_"
  }

  return [pscustomobject]@{
    id          = 'EntraDirectoryRoles'
    roleDefinitions = $roleDefs
    roleAssignments = $assignments
    pimEligible     = $pimEligible
  }
}

function Get-EntraEnterpriseAppsSnapshot {
  Write-Info 'Collecting enterprise apps, app role assignments, and OAuth2 grants...'

  # Service principals that are applications (not managed identities / legacy)
  $sps = Get-GraphPaged -Uri "/v1.0/servicePrincipals?`$filter=servicePrincipalType eq 'Application'&`$select=id,displayName,appId,publisherName,signInAudience"

  $appRoleAssignedTo = [System.Collections.Generic.List[object]]::new()
  foreach ($sp in $sps) {
    try {
      $assigned = Get-GraphPaged -Uri "/v1.0/servicePrincipals/$($sp.id)/appRoleAssignedTo"
      foreach ($a in $assigned) { [void]$appRoleAssignedTo.Add($a) }
    } catch { Add-CollectionIssue "  appRoleAssignedTo failed for $($sp.displayName): $_" }
  }

  $oauth2Grants = Get-GraphPaged -Uri '/v1.0/oauth2PermissionGrants'

  return [pscustomobject]@{
    id                 = 'EntraEnterpriseApps'
    servicePrincipals  = $sps
    appRoleAssignedTo  = $appRoleAssignedTo
    oauth2Grants       = $oauth2Grants
  }
}

function Get-EntraAuthMethodsSnapshot {
  Write-Info 'Collecting auth methods, named locations, and authorization policy...'

  $authMethodsPolicy = $null
  try { $authMethodsPolicy = Invoke-GraphSingle '/v1.0/policies/authenticationMethodsPolicy' } catch { Add-CollectionIssue "Auth methods policy: $_" }

  $namedLocations = Get-GraphPaged -Uri '/v1.0/identity/conditionalAccess/namedLocations'

  $authzPolicy = $null
  try { $authzPolicy = Invoke-GraphSingle '/v1.0/policies/authorizationPolicy' } catch { Add-CollectionIssue "Authorization policy: $_" }

  return [pscustomobject]@{
    id                    = 'EntraAuthMethods'
    authenticationMethodsPolicy = $authMethodsPolicy
    namedLocations              = $namedLocations
    authorizationPolicy         = $authzPolicy
  }
}

function Get-IntuneDeviceConfigSnapshot {
  Write-Info 'Collecting Intune device configurations (legacy profiles + Settings Catalog)...'
  $result = [System.Collections.Generic.List[object]]::new()

  # ── Legacy profiles (/deviceConfigurations) ───────────────────────────────
  try {
    $legacyConfigs = Get-GraphPaged -Uri '/beta/deviceManagement/deviceConfigurations'
    foreach ($cfg in $legacyConfigs) {
      [void]$result.Add([pscustomobject]@{
        id                   = $cfg.id
        displayName          = $cfg.displayName
        policyType           = 'LegacyProfile'
        '@odata.type'        = $cfg.'@odata.type'
        createdDateTime      = $cfg.createdDateTime
        lastModifiedDateTime = $cfg.lastModifiedDateTime
        settings             = $cfg
        assignments          = Get-IntuneAssignments -Uri "/beta/deviceManagement/deviceConfigurations/$($cfg.id)/assignments" -ResourceName $cfg.displayName
      })
    }
  } catch { Add-CollectionIssue "Legacy device configurations: $_" }

  # ── Settings Catalog (/configurationPolicies) ─────────────────────────────
  try {
    $scPolicies = Get-GraphPaged -Uri '/beta/deviceManagement/configurationPolicies?$select=id,name,description,platforms,technologies,settingCount,createdDateTime,lastModifiedDateTime'
    foreach ($policy in $scPolicies) {
      $settingInstances = @()
      try {
        $settingInstances = Get-GraphPaged -Uri "/beta/deviceManagement/configurationPolicies/$($policy.id)/settings"
      } catch { Add-CollectionIssue "  Settings Catalog settings for '$($policy.name)': $_" }

      [void]$result.Add([pscustomobject]@{
        id                   = $policy.id
        displayName          = $policy.name
        policyType           = 'SettingsCatalog'
        '@odata.type'        = '#microsoft.graph.deviceManagementConfigurationPolicy'
        platforms            = (Get-GraphPropValue -Obj $policy -Name 'platforms')
        technologies         = (Get-GraphPropValue -Obj $policy -Name 'technologies')
        settingCount         = (Get-GraphPropValue -Obj $policy -Name 'settingCount')
        createdDateTime      = $policy.createdDateTime
        lastModifiedDateTime = $policy.lastModifiedDateTime
        settings             = $settingInstances
        assignments          = Get-IntuneAssignments -Uri "/beta/deviceManagement/configurationPolicies/$($policy.id)/assignments" -ResourceName $policy.name
      })
    }
  } catch { Add-CollectionIssue "Settings Catalog policies: $_" }

  return $result
}

function Get-IntuneComplianceSnapshot {
  Write-Info 'Collecting Intune compliance policies...'
  $policies = Get-GraphPaged -Uri '/v1.0/deviceManagement/deviceCompliancePolicies'
  return $policies | ForEach-Object {
    [pscustomobject]@{
      id          = $_.id
      displayName = $_.displayName
      '@odata.type' = $_.'@odata.type'
      createdDateTime      = $_.createdDateTime
      lastModifiedDateTime = $_.lastModifiedDateTime
      settings             = $_
      assignments          = Get-IntuneAssignments -Uri "/v1.0/deviceManagement/deviceCompliancePolicies/$($_.id)/assignments" -ResourceName $_.displayName
    }
  }
}

function Get-IntuneAppProtectionSnapshot {
  Write-Info 'Collecting Intune app protection policies...'
  $policies = Get-GraphPaged -Uri '/beta/deviceAppManagement/managedAppPolicies'
  return $policies | ForEach-Object {
    [pscustomobject]@{
      id          = $_.id
      displayName = $_.displayName
      '@odata.type' = $_.'@odata.type'
      createdDateTime      = $_.createdDateTime
      lastModifiedDateTime = $_.lastModifiedDateTime
      settings             = $_
      assignments          = Get-IntuneAssignments -Uri "/beta/deviceAppManagement/managedAppPolicies/$($_.id)/assignments" -ResourceName $_.displayName
    }
  }
}

function Get-IntuneScriptsSnapshot {
  Write-Info 'Collecting Intune scripts and health scripts...'
  $scripts = [System.Collections.Generic.List[object]]::new()

  try {
    $deviceScripts = Get-GraphPaged -Uri '/beta/deviceManagement/deviceManagementScripts'
    foreach ($s in $deviceScripts) {
      [void]$scripts.Add([pscustomobject]@{
        id          = $s.id
        displayName = $s.displayName
        scriptType  = 'deviceManagementScript'
        createdDateTime      = $s.createdDateTime
        lastModifiedDateTime = $s.lastModifiedDateTime
        settings             = $s
        assignments          = Get-IntuneAssignments -Uri "/beta/deviceManagement/deviceManagementScripts/$($s.id)/assignments" -ResourceName $s.displayName
      })
    }
  } catch { Add-CollectionIssue "Device management scripts: $_" }

  try {
    $healthScripts = Get-GraphPaged -Uri '/beta/deviceManagement/deviceHealthScripts'
    foreach ($s in $healthScripts) {
      [void]$scripts.Add([pscustomobject]@{
        id          = $s.id
        displayName = $s.displayName
        scriptType  = 'deviceHealthScript'
        createdDateTime      = $s.createdDateTime
        lastModifiedDateTime = $s.lastModifiedDateTime
        settings             = $s
        assignments          = Get-IntuneAssignments -Uri "/beta/deviceManagement/deviceHealthScripts/$($s.id)/assignments" -ResourceName $s.displayName
      })
    }
  } catch { Add-CollectionIssue "Device health scripts: $_" }

  return $scripts
}

function Get-IntuneEnrollmentSnapshot {
  Write-Info 'Collecting Intune enrollment configurations...'
  $configs = Get-GraphPaged -Uri '/v1.0/deviceManagement/deviceEnrollmentConfigurations'
  return $configs | ForEach-Object {
    [pscustomobject]@{
      id          = $_.id
      displayName = $_.displayName
      '@odata.type' = (Get-GraphPropValue -Obj $_ -Name '@odata.type')
      priority     = (Get-GraphPropValue -Obj $_ -Name 'priority')
      createdDateTime      = (Get-GraphPropValue -Obj $_ -Name 'createdDateTime')
      lastModifiedDateTime = (Get-GraphPropValue -Obj $_ -Name 'lastModifiedDateTime')
      settings             = $_
      assignments          = Get-IntuneAssignments -Uri "/v1.0/deviceManagement/deviceEnrollmentConfigurations/$($_.id)/assignments" -ResourceName $_.displayName
    }
  }
}

function Get-IntuneSecurityBaselinesSnapshot {
  Write-Info 'Collecting Intune security baselines...'
  $result = [System.Collections.Generic.List[object]]::new()

  $intents = @()
  try {
    $intents = Get-GraphPaged -Uri '/beta/deviceManagement/intents?$select=id,displayName,description,templateId,isAssigned,roleScopeTagIds,lastModifiedDateTime'
  } catch { Add-CollectionIssue "Security baselines list: $_" }

  foreach ($intent in $intents) {
    $settings = @()
    try {
      $settings = Get-GraphPaged -Uri "/beta/deviceManagement/intents/$($intent.id)/settings"
    } catch { Add-CollectionIssue "  Settings for baseline '$($intent.displayName)': $_" }

    [void]$result.Add([pscustomobject]@{
      id                   = $intent.id
      displayName          = $intent.displayName
      description          = (Get-GraphPropValue -Obj $intent -Name 'description')
      templateId           = (Get-GraphPropValue -Obj $intent -Name 'templateId')
      isAssigned           = (Get-GraphPropValue -Obj $intent -Name 'isAssigned')
      lastModifiedDateTime = $intent.lastModifiedDateTime
      settings             = $settings
      assignments          = Get-IntuneAssignments -Uri "/beta/deviceManagement/intents/$($intent.id)/assignments" -ResourceName $intent.displayName
    })
  }
  return $result
}

function Get-IntuneAppAssignmentsSnapshot {
  Write-Info 'Collecting Intune app assignments...'
  # @odata.type is invalid in $select – omit it; the API includes it in the response body regardless
  $apps = Get-GraphPaged -Uri '/v1.0/deviceAppManagement/mobileApps?$select=id,displayName,publisher'
  $result = [System.Collections.Generic.List[object]]::new()

  foreach ($app in $apps) {
    $assignments = @()
    try {
      $assignments = Get-GraphPaged -Uri "/v1.0/deviceAppManagement/mobileApps/$($app.id)/assignments"
    } catch { Add-CollectionIssue "  Assignments for app $($app.displayName): $_" }

    [void]$result.Add([pscustomobject]@{
      id          = $app.id
      displayName = $app.displayName
      publisher   = (Get-GraphPropValue -Obj $app -Name 'publisher')
      '@odata.type' = (Get-GraphPropValue -Obj $app -Name '@odata.type')
      assignments = $assignments
    })
  }
  return $result
}

function Get-IntuneFeatureUpdateProfilesSnapshot {
  Write-Info 'Collecting Intune Windows Feature Update profiles...'
  $result = [System.Collections.Generic.List[object]]::new()

  $profiles = @()
  try {
    $profiles = Get-GraphPaged -Uri '/beta/deviceManagement/windowsFeatureUpdateProfiles'
  } catch { Add-CollectionIssue "Feature update profiles: $_" }

  foreach ($profile in $profiles) {
    $assignments = @()
    try {
      $assignments = Get-GraphPaged -Uri "/beta/deviceManagement/windowsFeatureUpdateProfiles/$($profile.id)/assignments"
    } catch { Add-CollectionIssue "  Assignments for feature update profile '$($profile.displayName)': $_" }

    [void]$result.Add([pscustomobject]@{
      id                         = $profile.id
      displayName                = $profile.displayName
      description                = (Get-GraphPropValue -Obj $profile -Name 'description')
      featureUpdateVersion       = (Get-GraphPropValue -Obj $profile -Name 'featureUpdateVersion')
      installLatestWindows10OnWindows11IneligibleDevice = (Get-GraphPropValue -Obj $profile -Name 'installLatestWindows10OnWindows11IneligibleDevice')
      rolloutSettings            = (Get-GraphPropValue -Obj $profile -Name 'rolloutSettings')
      deployableContentDisplayName = (Get-GraphPropValue -Obj $profile -Name 'deployableContentDisplayName')
      endOfSupportDate           = (Get-GraphPropValue -Obj $profile -Name 'endOfSupportDate')
      createdDateTime            = $profile.createdDateTime
      lastModifiedDateTime       = $profile.lastModifiedDateTime
      assignments                = $assignments
    })
  }
  return $result
}

function Get-IntuneQualityUpdateProfilesSnapshot {
  Write-Info 'Collecting Intune Windows Quality Update profiles...'
  $result = [System.Collections.Generic.List[object]]::new()

  $profiles = @()
  try {
    $profiles = Get-GraphPaged -Uri '/beta/deviceManagement/windowsQualityUpdateProfiles'
  } catch { Add-CollectionIssue "Quality update profiles: $_" }

  foreach ($profile in $profiles) {
    $assignments = @()
    try {
      $assignments = Get-GraphPaged -Uri "/beta/deviceManagement/windowsQualityUpdateProfiles/$($profile.id)/assignments"
    } catch { Add-CollectionIssue "  Assignments for quality update profile '$($profile.displayName)': $_" }

    [void]$result.Add([pscustomobject]@{
      id                   = $profile.id
      displayName          = $profile.displayName
      description          = (Get-GraphPropValue -Obj $profile -Name 'description')
      expeditedUpdateSettings = (Get-GraphPropValue -Obj $profile -Name 'expeditedUpdateSettings')
      releaseDateDisplayName  = (Get-GraphPropValue -Obj $profile -Name 'releaseDateDisplayName')
      deployableContentDisplayName = (Get-GraphPropValue -Obj $profile -Name 'deployableContentDisplayName')
      createdDateTime      = $profile.createdDateTime
      lastModifiedDateTime = $profile.lastModifiedDateTime
      assignments          = $assignments
    })
  }
  return $result
}

function Get-SharePointOneDriveTenantSettingsSnapshot {
  Write-Info 'Collecting SharePoint and OneDrive tenant settings...'
  return [pscustomobject]@{
    id       = 'SharePointOneDriveTenantSettings'
    settings = Invoke-GraphSingle -Uri '/v1.0/admin/sharepoint/settings'
  }
}

function Get-M365GroupGovernanceSnapshot {
  <#
  .SYNOPSIS
    Captures tenant-wide Microsoft 365 Group governance settings.

  .DESCRIPTION
    Captures only Group.Unified directory settings and group lifecycle policies.
    It intentionally doesn't enumerate individual Microsoft 365 Groups.

  .NOTES
    Read-only. Requires Directory.Read.All.
  #>
  [CmdletBinding()]
  param()

  Write-Info 'Collecting Microsoft 365 Group governance settings...'
  # Group.Unified tenant settings are currently available only in Microsoft Graph beta.
  $directorySettings = Get-GraphPaged -Uri '/beta/settings'
  $groupSettings = @($directorySettings | Where-Object {
    [string](Get-GraphPropValue -Obj $_ -Name 'displayName') -like 'Group.Unified*'
  })
  $lifecyclePolicies = Get-GraphPaged -Uri '/v1.0/groupLifecyclePolicies'

  return [pscustomobject]@{
    id                = 'M365GroupGovernance'
    directorySettings = $groupSettings
    lifecyclePolicies = $lifecyclePolicies
  }
}

function Get-TeamsTenantPoliciesSnapshot {
  <#
  .SYNOPSIS
    Captures Microsoft Teams tenant configuration and policy objects.

  .DESCRIPTION
    Invokes Teams PowerShell cmdlets that expose tenant configuration and policy
    objects. It doesn't enumerate individual Teams, channels, users, or members.

  .NOTES
    Read-only. Requires the MicrosoftTeams module and delegated Teams administration.
  #>
  [CmdletBinding()]
  param()

  Connect-TeamsForSnapshot
  Write-Info 'Collecting Microsoft Teams tenant policies...'

  $coreCommands = @(
    'Get-CsTenant',
    'Get-CsExternalAccessPolicy',
    'Get-CsTeamsCustomBannerText',
    'Get-CsTeamsSettingsCustomApp',
    'Get-CsTeamsTranslationRule',
    'Get-CsTeamsUnassignedNumberTreatment'
  )
  $policyCommands = @(
    Get-Command -Module MicrosoftTeams -CommandType Cmdlet,Function -ErrorAction Stop |
      Where-Object {
        $_.Name -match '^Get-CsTeams.+(Policy|Configuration)$' -or
        $_.Name -match '^Get-Cs(Online|Tenant).+(Policy|Configuration)$' -or
        $_.Name -in $coreCommands
      } |
      Sort-Object -Property Name
  )
  if ($policyCommands.Count -eq 0) {
    throw 'No supported Teams tenant policy cmdlets were found in the MicrosoftTeams module.'
  }

  $policies = [ordered]@{}
  foreach ($command in $policyCommands) {
    Write-Info "  Reading $($command.Name)..."
    try {
      $policies[$command.Name] = @(& $command -ErrorAction Stop)
    } catch {
      if (Test-IsTeamsFeatureNotEnabled -ErrorRecord $_) {
        Add-CollectionIssue "  Skipping $($command.Name): its Teams feature isn't enabled for this tenant."
        continue
      }
      throw "Teams tenant policy collection failed for $($command.Name): $($_.Exception.Message)"
    }
  }

  return [pscustomobject]@{
    id       = 'TeamsTenantPolicies'
    policies = $policies
  }
}

function Get-DefenderSecurityPostureSnapshot {
  Write-Info 'Collecting Microsoft Secure Score control profiles...'
  $profiles = Get-GraphPaged -Uri '/v1.0/security/secureScoreControlProfiles'
  return $profiles | ForEach-Object {
    [pscustomobject]@{
      id                   = $_.id
      displayName          = $_.title
      lastModifiedDateTime = $_.lastModifiedDateTime
      control              = $_
    }
  }
}

function Get-ExchangeOrganizationSnapshot {
  Write-Info 'Collecting Exchange Online organization configuration...'
  $definitions = @(
    @{ Name = 'Get-OrganizationConfig'; DisplayName = 'Organization configuration' },
    @{ Name = 'Get-AcceptedDomain'; DisplayName = 'Accepted domains' },
    @{ Name = 'Get-RemoteDomain'; DisplayName = 'Remote domains' },
    @{ Name = 'Get-EmailAddressPolicy'; DisplayName = 'Email address policies' },
    @{ Name = 'Get-FederatedOrganizationIdentifier'; DisplayName = 'Federated organization identifier' },
    @{ Name = 'Get-FederationTrust'; DisplayName = 'Federation trusts' },
    @{ Name = 'Get-IntraOrganizationConnector'; DisplayName = 'Intra-organization connectors' },
    @{ Name = 'Get-OrganizationRelationship'; DisplayName = 'Organization relationships' },
    @{ Name = 'Get-SharingPolicy'; DisplayName = 'Sharing policies' },
    @{ Name = 'Get-RoleAssignmentPolicy'; DisplayName = 'Role assignment policies' },
    @{ Name = 'Get-ManagementScope'; DisplayName = 'Management scopes' }
  )
  return Get-ExchangeEndpointSnapshot -Endpoint 'ExchangeOrganization' -Definitions $definitions
}

function Get-ExchangeMailFlowSnapshot {
  Write-Info 'Collecting Exchange Online mail flow configuration...'
  $definitions = @(
    @{ Name = 'Get-TransportConfig'; DisplayName = 'Global transport configuration' },
    @{ Name = 'Get-TransportRule'; DisplayName = 'Mail flow rules' },
    @{ Name = 'Get-InboundConnector'; DisplayName = 'Inbound connectors' },
    @{ Name = 'Get-OutboundConnector'; DisplayName = 'Outbound connectors' },
    @{ Name = 'Get-JournalRule'; DisplayName = 'Journaling rules' }
  )
  return Get-ExchangeEndpointSnapshot -Endpoint 'ExchangeMailFlow' -Definitions $definitions
}

function Get-ExchangeClientAccessSnapshot {
  Write-Info 'Collecting Exchange Online client access configuration...'
  $definitions = @(
    @{ Name = 'Get-OwaMailboxPolicy'; DisplayName = 'Outlook on the web mailbox policies' },
    @{ Name = 'Get-MobileDeviceMailboxPolicy'; DisplayName = 'Mobile device mailbox policies' },
    @{ Name = 'Get-ActiveSyncOrganizationSettings'; DisplayName = 'ActiveSync organization settings' },
    @{ Name = 'Get-ActiveSyncDeviceAccessRule'; DisplayName = 'ActiveSync device access rules' },
    @{ Name = 'Get-AuthenticationPolicy'; DisplayName = 'Authentication policies' }
  )
  return Get-ExchangeEndpointSnapshot -Endpoint 'ExchangeClientAccess' -Definitions $definitions
}

function Get-ExchangeDefenderForOfficeSnapshot {
  Write-Info 'Collecting Defender for Office 365 policy configuration...'
  $definitions = @(
    @{ Name = 'Get-HostedContentFilterPolicy'; DisplayName = 'Anti-spam policies'; CapabilityOptional = $true },
    @{ Name = 'Get-HostedContentFilterRule'; DisplayName = 'Anti-spam policy rules'; CapabilityOptional = $true },
    @{ Name = 'Get-HostedConnectionFilterPolicy'; DisplayName = 'Connection filter policies'; CapabilityOptional = $true },
    @{ Name = 'Get-HostedOutboundSpamFilterPolicy'; DisplayName = 'Outbound spam policies'; CapabilityOptional = $true },
    @{ Name = 'Get-HostedOutboundSpamFilterRule'; DisplayName = 'Outbound spam policy rules'; CapabilityOptional = $true },
    @{ Name = 'Get-MalwareFilterPolicy'; DisplayName = 'Anti-malware policies'; CapabilityOptional = $true },
    @{ Name = 'Get-MalwareFilterRule'; DisplayName = 'Anti-malware policy rules'; CapabilityOptional = $true },
    @{ Name = 'Get-AntiPhishPolicy'; DisplayName = 'Anti-phishing policies'; CapabilityOptional = $true },
    @{ Name = 'Get-AntiPhishRule'; DisplayName = 'Anti-phishing policy rules'; CapabilityOptional = $true },
    @{ Name = 'Get-SafeAttachmentPolicy'; DisplayName = 'Safe Attachments policies'; CapabilityOptional = $true },
    @{ Name = 'Get-SafeAttachmentRule'; DisplayName = 'Safe Attachments policy rules'; CapabilityOptional = $true },
    @{ Name = 'Get-SafeLinksPolicy'; DisplayName = 'Safe Links policies'; CapabilityOptional = $true },
    @{ Name = 'Get-SafeLinksRule'; DisplayName = 'Safe Links policy rules'; CapabilityOptional = $true },
    @{ Name = 'Get-AtpPolicyForO365'; DisplayName = 'Microsoft 365 app protection policies'; CapabilityOptional = $true },
    @{ Name = 'Get-DkimSigningConfig'; DisplayName = 'DKIM signing configuration'; CapabilityOptional = $true },
    @{ Name = 'Get-QuarantinePolicy'; DisplayName = 'Quarantine policies'; CapabilityOptional = $true },
    @{ Name = 'Get-EOPProtectionPolicyRule'; DisplayName = 'Preset security policy EOP protection rules'; CapabilityOptional = $true },
    @{ Name = 'Get-ATPProtectionPolicyRule'; DisplayName = 'Preset security policy Defender protection rules'; CapabilityOptional = $true },
    @{ Name = 'Get-ATPBuiltInProtectionRule'; DisplayName = 'Built-in protection rule'; CapabilityOptional = $true },
    @{ Name = 'Get-ReportSubmissionPolicy'; DisplayName = 'User report submission policy'; CapabilityOptional = $true },
    @{ Name = 'Get-ReportSubmissionRule'; DisplayName = 'User report submission rule'; CapabilityOptional = $true },
    @{ Name = 'Get-TenantAllowBlockListSpoofItems'; DisplayName = 'Tenant Allow/Block List spoof entries'; CapabilityOptional = $true },
    @{ Name = 'Get-TenantAllowBlockListItems'; Key = 'Get-TenantAllowBlockListItems-Sender'; DisplayName = 'Tenant Allow/Block List sender entries with expiration'; AdditionalParameters = @{ ListType = 'Sender' }; CapabilityOptional = $true },
    @{ Name = 'Get-TenantAllowBlockListItems'; Key = 'Get-TenantAllowBlockListItems-Sender-NoExpiration'; DisplayName = 'Tenant Allow/Block List permanent sender entries'; AdditionalParameters = @{ ListType = 'Sender'; NoExpiration = $true }; CapabilityOptional = $true },
    @{ Name = 'Get-TenantAllowBlockListItems'; Key = 'Get-TenantAllowBlockListItems-Url'; DisplayName = 'Tenant Allow/Block List URL entries with expiration'; AdditionalParameters = @{ ListType = 'Url' }; CapabilityOptional = $true },
    @{ Name = 'Get-TenantAllowBlockListItems'; Key = 'Get-TenantAllowBlockListItems-Url-NoExpiration'; DisplayName = 'Tenant Allow/Block List permanent URL entries'; AdditionalParameters = @{ ListType = 'Url'; NoExpiration = $true }; CapabilityOptional = $true },
    @{ Name = 'Get-TenantAllowBlockListItems'; Key = 'Get-TenantAllowBlockListItems-FileHash'; DisplayName = 'Tenant Allow/Block List file hash entries with expiration'; AdditionalParameters = @{ ListType = 'FileHash' }; CapabilityOptional = $true },
    @{ Name = 'Get-TenantAllowBlockListItems'; Key = 'Get-TenantAllowBlockListItems-FileHash-NoExpiration'; DisplayName = 'Tenant Allow/Block List permanent file hash entries'; AdditionalParameters = @{ ListType = 'FileHash'; NoExpiration = $true }; CapabilityOptional = $true },
    @{ Name = 'Get-TenantAllowBlockListItems'; Key = 'Get-TenantAllowBlockListItems-IP'; DisplayName = 'Tenant Allow/Block List IP entries with expiration'; AdditionalParameters = @{ ListType = 'IP' }; CapabilityOptional = $true },
    @{ Name = 'Get-TenantAllowBlockListItems'; Key = 'Get-TenantAllowBlockListItems-IP-NoExpiration'; DisplayName = 'Tenant Allow/Block List permanent IP entries'; AdditionalParameters = @{ ListType = 'IP'; NoExpiration = $true }; CapabilityOptional = $true },
    @{ Name = 'Get-SecOpsOverridePolicy'; DisplayName = 'Advanced Delivery SecOps override policy'; CapabilityOptional = $true },
    @{ Name = 'Get-ExoSecOpsOverrideRule'; DisplayName = 'Advanced Delivery SecOps override rules'; CapabilityOptional = $true },
    @{ Name = 'Get-PhishSimOverridePolicy'; DisplayName = 'Advanced Delivery phishing simulation override policy'; CapabilityOptional = $true },
    @{ Name = 'Get-ExoPhishSimOverrideRule'; DisplayName = 'Advanced Delivery phishing simulation override rules'; CapabilityOptional = $true },
    @{ Name = 'Get-TenantAllowBlockListItems'; Key = 'Get-TenantAllowBlockListItems-AdvancedDelivery-Url'; DisplayName = 'Advanced Delivery phishing simulation URL entries with expiration'; AdditionalParameters = @{ ListType = 'Url'; ListSubType = 'AdvancedDelivery' }; CapabilityOptional = $true },
    @{ Name = 'Get-TenantAllowBlockListItems'; Key = 'Get-TenantAllowBlockListItems-AdvancedDelivery-Url-NoExpiration'; DisplayName = 'Advanced Delivery permanent phishing simulation URL entries'; AdditionalParameters = @{ ListType = 'Url'; ListSubType = 'AdvancedDelivery'; NoExpiration = $true }; CapabilityOptional = $true }
  )
  return Get-ExchangeEndpointSnapshot -Endpoint 'ExchangeDefenderForOffice' -Definitions $definitions
}

# Endpoint dispatch table
$script:Collectors = [ordered]@{
  EntraCA              = { Get-EntraCASnapshot }
  EntraDirectoryRoles  = { Get-EntraDirectoryRolesSnapshot }
  EntraEnterpriseApps  = { Get-EntraEnterpriseAppsSnapshot }
  EntraAuthMethods     = { Get-EntraAuthMethodsSnapshot }
  IntuneDeviceConfig   = { Get-IntuneDeviceConfigSnapshot }
  IntuneCompliance     = { Get-IntuneComplianceSnapshot }
  IntuneAppProtection  = { Get-IntuneAppProtectionSnapshot }
  IntuneScripts        = { Get-IntuneScriptsSnapshot }
  IntuneEnrollment     = { Get-IntuneEnrollmentSnapshot }
  IntuneAppAssignments        = { Get-IntuneAppAssignmentsSnapshot }
  IntuneSecurityBaselines     = { Get-IntuneSecurityBaselinesSnapshot }
  IntuneFeatureUpdateProfiles = { Get-IntuneFeatureUpdateProfilesSnapshot }
  IntuneQualityUpdateProfiles = { Get-IntuneQualityUpdateProfilesSnapshot }
  SharePointOneDriveTenantSettings = { Get-SharePointOneDriveTenantSettingsSnapshot }
  M365GroupGovernance         = { Get-M365GroupGovernanceSnapshot }
  TeamsTenantPolicies         = { Get-TeamsTenantPoliciesSnapshot }
  DefenderSecurityPosture     = { Get-DefenderSecurityPostureSnapshot }
  ExchangeOrganization         = { Get-ExchangeOrganizationSnapshot }
  ExchangeMailFlow             = { Get-ExchangeMailFlowSnapshot }
  ExchangeClientAccess         = { Get-ExchangeClientAccessSnapshot }
  ExchangeDefenderForOffice    = { Get-ExchangeDefenderForOfficeSnapshot }
}

# ─── Snapshot Orchestrator ───────────────────────────────────────────────────

function Invoke-IsolatedExchangeSnapshot {
  <#
  .SYNOPSIS
    Collects Exchange endpoints in a fresh PowerShell process.

  .DESCRIPTION
    Exchange Online, Microsoft Graph, and Microsoft Teams currently ship
    incompatible Microsoft.Identity.Client assembly versions. .NET cannot
    unload or side-load the conflicting assemblies in one PowerShell process.
  #>
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string[]]$SelectedEndpoints,
    [Parameter(Mandatory)][string]$RunFolder
  )

  $childOutputPath = Join-Path $RunFolder 'ExchangeIsolated'
  Ensure-Folder -Path $childOutputPath
  $childArguments = @(
    '-NoProfile', '-File', $PSCommandPath,
    '-Mode', 'Snapshot',
    '-OutputPath', $childOutputPath,
    '-AuthMethod', $AuthMethod,
    '-Unattended',
    '-IsolatedExchangeProcess',
    '-IsolatedExchangeEndpointsJson', ($SelectedEndpoints | ConvertTo-Json -Compress)
  )
  $targetTenant = $script:SnapshotTenantId ?? $script:ExpectedTenantId
  if ($targetTenant) { $childArguments += @('-TenantId', $targetTenant) }

  Write-Step 'Starting isolated Exchange Online collection process...'
  $childOutput = @(& pwsh @childArguments)
  if ($LASTEXITCODE -ne 0) {
    $details = @($childOutput | Select-Object -Last 10) -join [Environment]::NewLine
    throw "The isolated Exchange Online collection process failed with exit code $LASTEXITCODE. Details: $details"
  }

  $childRun = Get-ChildItem -Path $childOutputPath -Directory -Filter 'Run-*' |
    Sort-Object -Property CreationTimeUtc -Descending |
    Select-Object -First 1
  if (-not $childRun) {
    throw 'The isolated Exchange Online collection process did not create a run folder.'
  }

  return @{
    Snapshot = Read-DriftJson -Path (Join-Path $childRun.FullName 'Snapshot.json')
    Status   = Read-DriftJson -Path (Join-Path $childRun.FullName 'CollectionStatus.json')
    TenantId = (Read-DriftJson -Path (Join-Path $childRun.FullName 'SnapshotMeta.json')).tenantId
  }
}

function Invoke-Snapshot {
  param(
    [Parameter(Mandatory)][string[]]$SelectedEndpoints,
    [Parameter(Mandatory)][string]$RunFolder
  )

  $combined = [ordered]@{}
  $script:LastSnapshotEndpointStatus = @{}
  $isolatedExchange = $null
  $isolationError = $null

  $exchangeEndpoints = @($SelectedEndpoints | Where-Object { $_ -in $script:ExchangeEndpoints })
  if ($exchangeEndpoints.Count -gt 0 -and -not $IsolatedExchangeProcess) {
    try {
      $isolatedExchange = Invoke-IsolatedExchangeSnapshot -SelectedEndpoints $exchangeEndpoints -RunFolder $RunFolder
      if ($isolatedExchange.TenantId) {
        Confirm-SnapshotTenant -ActualTenantId $isolatedExchange.TenantId -Source 'Isolated Exchange Online'
      } elseif (@($exchangeEndpoints | Where-Object { $isolatedExchange.Status[$_] -eq 'OK' }).Count) {
        throw 'The isolated Exchange collector reported success without a tenant ID.'
      }
    } catch {
      $isolationError = $_
    }
  }

  foreach ($ep in $SelectedEndpoints) {
    $label = $script:EndpointLabels[$ep]
    Write-Step "Collecting $label..."
    $status = 'OK'
    $data = $null
    $itemCount = 0
    $script:CollectionIssues = [System.Collections.Generic.List[string]]::new()

    try {
      if ($ep -in $exchangeEndpoints -and -not $IsolatedExchangeProcess) {
        if ($isolationError) { throw $isolationError }
        if (-not $isolatedExchange.Snapshot.Contains($ep) -or -not $isolatedExchange.Status[$ep]) {
          throw "The isolated Exchange collection did not return data and status for '$ep'."
        }
        $data = $isolatedExchange.Snapshot[$ep]
        $status = $isolatedExchange.Status[$ep]
      } else {
        $data = (& $script:Collectors[$ep]) ?? @()
        $skipped = @($data | Where-Object {
          (Get-GraphPropValue -Obj $_ -Name 'collectionStatus') -eq 'Skipped'
        })
        foreach ($component in $skipped) {
          $script:CollectionIssues.Add("$($component.command): $($component.collectionReason)")
        }
        if ($script:CollectionIssues.Count -gt 0) {
          $status = "INCOMPLETE: $($script:CollectionIssues -join '; ')"
        }
      }

      $itemCount = if ($null -eq $data) { 0 } else { @($data).Count }
      Write-JsonFile -Object $data -Path (Join-Path $RunFolder "$ep.json")
    } catch {
      $status = "ERROR: $($_.Exception.Message)"
      $data = $null
    }

    $combined[$ep] = $data
    $script:LastSnapshotEndpointStatus[$ep] = $status
    if ($status -eq 'OK') {
      Write-Ok "$label – $itemCount item(s) collected"
    } elseif ($status -like 'INCOMPLETE:*') {
      Write-Warn "$label – $itemCount item(s) collected. $status"
    } else {
      Write-Fail "$label – $status"
    }
  }

  Write-JsonFile -Object $combined -Path (Join-Path $RunFolder 'Snapshot.json')
  Write-JsonFile -Object $script:LastSnapshotEndpointStatus -Path (Join-Path $RunFolder 'CollectionStatus.json')
  $snapshotMeta = [ordered]@{
    schemaVersion = 1
    tenantId      = $script:SnapshotTenantId
    toolVersion   = $script:ToolVersion
    capturedAt    = [DateTimeOffset]::UtcNow.ToString('o')
    runId         = (Split-Path $RunFolder -Leaf) -replace '^Run-', ''
    endpoints     = @($SelectedEndpoints)
    snapshotHash  = Get-DriftFileHash (Join-Path $RunFolder 'Snapshot.json')
    statusHash    = Get-DriftFileHash (Join-Path $RunFolder 'CollectionStatus.json')
  }
  Write-JsonFile -Object $snapshotMeta -Path (Join-Path $RunFolder 'SnapshotMeta.json')
  return $combined
}

# ─── Baseline Manager ────────────────────────────────────────────────────────

function Assert-SafeBaselineName {
  param([string]$Name)

  if ($Name -notmatch '\A[a-z0-9][a-z0-9_-]{0,79}\z' -or $Name -match '\A(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])\z') {
    throw 'Use 1–80 ASCII letters, digits, hyphens or underscores for a baseline name or version. Start with a letter or digit.'
  }
}

function Get-DriftTextHash {
  param([Parameter(Mandatory)][string]$Text)

  $stream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($Text))
  try { (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash }
  finally { $stream.Dispose() }
}

function Get-DriftFileHash {
  param([Parameter(Mandatory)][string]$Path)

  Get-DriftTextHash -Text (Get-Content -LiteralPath $Path -Raw)
}

function Assert-CompleteSnapshot {
  param([System.Collections.IDictionary]$Metadata, [string]$SnapshotJson, [string]$StatusJson)

  if ($Metadata['schemaVersion'] -ne 1) { throw 'Unsupported snapshot schema.' }
  Assert-TenantMatch -ActualTenantId $Metadata['tenantId'] -Source 'Snapshot'
  if ($Metadata['runId'] -notmatch '\A[0-9]{8}-[0-9]{6}-[a-f0-9]{8}\z') {
    throw 'Invalid snapshot run ID.'
  }
  if ((Get-DriftTextHash $SnapshotJson) -ne $Metadata['snapshotHash'] -or
      (Get-DriftTextHash $StatusJson) -ne $Metadata['statusHash']) {
    throw 'Snapshot integrity check failed. The data or collection status differs from its manifest.'
  }

  $snapshot = ConvertFrom-DriftJson $SnapshotJson
  $status = ConvertFrom-DriftJson $StatusJson
  $selected = @($Metadata['endpoints'])
  if ($snapshot -isnot [System.Collections.IDictionary] -or $status -isnot [System.Collections.IDictionary] -or
      $selected.Count -eq 0 -or $snapshot.Count -ne $selected.Count -or $status.Count -ne $selected.Count) {
    throw 'Snapshot data and collection status must cover the endpoints recorded in the manifest.'
  }
  $invalid = @($selected | Where-Object {
    -not $snapshot.Contains($_) -or $null -eq $snapshot[$_] -or $status[$_] -ne 'OK' -or
      @($snapshot[$_] | Where-Object { (Get-GraphPropValue -Obj $_ -Name 'collectionStatus') -eq 'Skipped' }).Count -gt 0
  })
  if ($invalid.Count) {
    throw "Snapshot incomplete for: $($invalid -join ', '). See CollectionStatus.json."
  }
  return ,$snapshot
}

function Read-ApprovedBaseline {
  param([string]$Path, [string]$Name, [string]$Version)

  $record = Read-DriftJson $Path
  if ($record['schemaVersion'] -ne 1 -or $record['name'] -cne $Name -or $record['version'] -cne $Version) {
    throw "Invalid baseline record for '$Name/$Version'."
  }
  $snapshot = Assert-CompleteSnapshot -Metadata $record['source'] -SnapshotJson $record['snapshotJson'] -StatusJson $record['statusJson']
  return @{ Record = $record; Snapshot = $snapshot }
}

function Assert-SameBaselineSource {
  param([System.Collections.IDictionary]$Existing, [System.Collections.IDictionary]$Proposed)

  foreach ($field in @('tenantId', 'runId', 'snapshotHash', 'statusHash')) {
    if ($Existing['source'][$field] -ne $Proposed['source'][$field]) {
      throw "Baseline '$($Proposed['name'])/$($Proposed['version'])' already exists with different data. Choose a new version."
    }
  }
}

function Receive-DriftBlobFile {
  param([string]$Blob, [string]$Destination, $StorageCtx, [string]$SaContainerName)

  Get-AzStorageBlobContent -Container $SaContainerName -Blob $Blob -Destination $Destination `
    -Context $StorageCtx -Force -ErrorAction Stop | Out-Null
}

function Publish-BaselineBlob {
  param([string]$Path, [System.Collections.IDictionary]$Record, $StorageCtx, [string]$SaContainerName)

  $name = $Record['name']
  $version = $Record['version']
  $blobName = "baselines/$name/versions/$version.json"
  $container = Get-AzStorageContainer -Name $SaContainerName -Context $StorageCtx -ErrorAction Stop
  $blob = $container.BlobContainerClient.GetBlobClient($blobName)
  try {
    # One conditional block-blob upload publishes the entire version.
    $null = $blob.Upload($Path, $false, [Threading.CancellationToken]::None)
    return $Record
  } catch {
    $cause = $_.Exception
    while ($cause.InnerException) {
      if ($cause -is [Azure.RequestFailedException]) { break }
      $cause = $cause.InnerException
    }
    if ($cause -isnot [Azure.RequestFailedException] -or $cause.Status -notin @(409, 412)) { throw }

    $existingPath = "$Path.existing"
    try {
      Receive-DriftBlobFile -Blob $blobName -Destination $existingPath -StorageCtx $StorageCtx -SaContainerName $SaContainerName
      $existing = (Read-ApprovedBaseline -Path $existingPath -Name $name -Version $version).Record
      Assert-SameBaselineSource -Existing $existing -Proposed $Record
      return $existing
    } finally {
      Remove-Item -LiteralPath $existingPath -Force -ErrorAction SilentlyContinue
    }
  }
}

function Save-Baseline {
  param(
    [Parameter(Mandatory)][string]$SnapshotFolder,
    [Parameter(Mandatory)][string]$BaselinesRoot,
    [Parameter(Mandatory)][string]$Name,
    [string]$Version,
    [string]$Description = '',
    [string]$ExpectedTenantId,
    $StorageCtx,
    [string]$SaContainerName
  )

  Assert-SafeBaselineName $Name
  $name = $Name.ToLowerInvariant()
  $metaPath = Join-Path $SnapshotFolder 'SnapshotMeta.json'
  if (-not (Test-Path -LiteralPath $metaPath -PathType Leaf)) {
    throw 'SnapshotMeta.json is missing. Capture and review a new snapshot before promoting it.'
  }
  $metadata = Read-DriftJson $metaPath
  $snapshotJson = Get-Content -LiteralPath (Join-Path $SnapshotFolder 'Snapshot.json') -Raw
  $statusJson = Get-Content -LiteralPath (Join-Path $SnapshotFolder 'CollectionStatus.json') -Raw
  $null = Assert-CompleteSnapshot -Metadata $metadata -SnapshotJson $snapshotJson -StatusJson $statusJson
  Assert-TenantMatch -ActualTenantId $metadata['tenantId'] -ExpectedTenantId $ExpectedTenantId -Source 'Reviewed snapshot'

  if (-not $Version) { $Version = "v-$($metadata['runId'])" }
  Assert-SafeBaselineName $Version
  $version = $Version.ToLowerInvariant()
  $destFolder = Join-Path $BaselinesRoot $name 'versions'
  Ensure-Folder $destFolder
  $destination = Join-Path $destFolder "$version.json"
  $record = [ordered]@{
    schemaVersion = 1
    name          = $name
    version       = $version
    description   = $Description
    approvedAt    = [DateTimeOffset]::UtcNow.ToString('o')
    approvedBy    = $env:USERNAME ?? $env:USER ?? 'unknown'
    approvalJobId = if ($script:IsRunbook) { [string]$PSPrivateMetadata.JobId.Guid }
    source        = $metadata
    snapshotJson  = $snapshotJson
    statusJson    = $statusJson
  }
  if (Test-Path -LiteralPath $destination -PathType Leaf) {
    $existing = (Read-ApprovedBaseline -Path $destination -Name $name -Version $version).Record
    Assert-SameBaselineSource -Existing $existing -Proposed $record
    $record = $existing
    if (-not $StorageCtx) {
      Write-Ok "Baseline '$name/$version' already approved."
      if ($script:IsRunbook) { Write-Output "Approved baseline: $name/$version" }
      return
    }
  }

  $stagingPath = Join-Path $destFolder ".$([guid]::NewGuid().ToString('N')).tmp"
  try {
    Write-JsonFile -Object $record -Path $stagingPath
    if ($StorageCtx) {
      $record = Publish-BaselineBlob -Path $stagingPath -Record $record -StorageCtx $StorageCtx -SaContainerName $SaContainerName
      Write-JsonFile -Object $record -Path $stagingPath
    }
    try {
      [IO.File]::Move($stagingPath, $destination)
    } catch [IO.IOException] {
      if (-not (Test-Path -LiteralPath $destination -PathType Leaf)) { throw }
      $existing = (Read-ApprovedBaseline -Path $destination -Name $name -Version $version).Record
      Assert-SameBaselineSource -Existing $existing -Proposed $record
    }
    Write-Ok "Baseline '$name/$version' approved."
    if ($script:IsRunbook) { Write-Output "Approved baseline: $name/$version" }
  } finally {
    Remove-Item -LiteralPath $stagingPath -Force -ErrorAction SilentlyContinue
  }
}

function Get-AvailableBaselines {
  param([string]$BaselinesRoot, $StorageCtx, [string]$SaContainerName, [switch]$BlobOnly)

  $versions = @{}
  $families = if (-not $BlobOnly) { Get-ChildItem -LiteralPath $BaselinesRoot -Directory }
  foreach ($family in $families) {
    $directory = Join-Path $family.FullName 'versions'
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
    foreach ($file in Get-ChildItem -LiteralPath $directory -File -Filter '*.json') {
      $versions["$($family.Name)/$($file.BaseName)"] = [pscustomobject]@{
        Name = $family.Name; Version = $file.BaseName; Source = 'Local'
      }
    }
  }
  if ($StorageCtx) {
    $blobs = Get-AzStorageBlob -Container $SaContainerName -Context $StorageCtx -Prefix 'baselines/' -ErrorAction Stop
    foreach ($blob in $blobs) {
      if ($blob.Name -cmatch '\Abaselines/([a-z0-9][a-z0-9_-]{0,79})/versions/([a-z0-9][a-z0-9_-]{0,79})\.json\z') {
        $name, $version = $Matches[1], $Matches[2]
        $key = "$name/$version"
        $source = if ($versions.ContainsKey($key)) { 'Local + Blob' } else { 'Blob' }
        $versions[$key] = [pscustomobject]@{ Name = $name; Version = $version; Source = $source }
      }
    }
  }
  $versions.Values | Sort-Object Name, Version
}

# ─── Audit Actor Lookup ──────────────────────────────────────────────────────

function Update-AuditActor {
  param([hashtable]$Lookup, [string]$ResourceId, [string]$Actor, $Time)

  if (-not $ResourceId -or -not $Time) { return }
  $timestamp = [DateTimeOffset]$Time
  if (-not $Lookup.ContainsKey($ResourceId) -or $timestamp -gt $Lookup[$ResourceId].DateTime) {
    $Lookup[$ResourceId] = @{ Actor = $Actor; DateTime = $timestamp }
  }
}

function Get-AuditActorLookup {
  param([switch]$IncludeIntune = $true)

  # Returns hashtable keyed by resource ID → @{ Actor = '...'; DateTime = '...' }
  # Compare timestamps across pages and across both audit sources.
  $lookup = @{}
  $since  = (Get-Date).AddDays(-30).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

  # ── Intune audit events ──────────────────────────────────────────────────
  if ($IncludeIntune) {
    try {
      $events = Get-GraphPaged -Uri "/beta/deviceManagement/auditEvents?`$filter=activityDateTime ge $since&`$select=activityDateTime,actor,resources"
      foreach ($evt in $events) {
        $actor    = Get-GraphPropValue -Obj $evt -Name 'actor'
        $actorUpn = ''
        if ($actor) {
          $actorUpn  = Get-GraphPropValue -Obj $actor -Name 'userPrincipalName'
          if (-not $actorUpn) { $actorUpn = Get-GraphPropValue -Obj $actor -Name 'applicationDisplayName' }
          if (-not $actorUpn) { $actorUpn = Get-GraphPropValue -Obj $actor -Name 'userId' }
        }
        $resources = Get-GraphPropValue -Obj $evt -Name 'resources'
        if ($resources) {
          foreach ($res in $resources) {
            $rid = Get-GraphPropValue -Obj $res -Name 'resourceId'
            Update-AuditActor -Lookup $lookup -ResourceId $rid -Actor $actorUpn `
              -Time (Get-GraphPropValue -Obj $evt -Name 'activityDateTime')
          }
        }
      }
      Write-Info "  Indexed $($lookup.Count) resource(s) from Intune audit events."
    } catch { Write-Warn "Intune audit events: $_" }
  }

  # ── Entra audit logs ─────────────────────────────────────────────────────
  $intuneCount = $lookup.Count
  try {
    $events = Get-GraphPaged -Uri "/v1.0/auditLogs/directoryAudits?`$filter=activityDateTime ge $since&`$select=activityDateTime,initiatedBy,targetResources"
    foreach ($evt in $events) {
      $initiatedBy = Get-GraphPropValue -Obj $evt -Name 'initiatedBy'
      $actorUpn    = ''
      if ($initiatedBy) {
        $user = Get-GraphPropValue -Obj $initiatedBy -Name 'user'
        $app  = Get-GraphPropValue -Obj $initiatedBy -Name 'app'
        if ($user) { $actorUpn = Get-GraphPropValue -Obj $user -Name 'userPrincipalName' }
        if (-not $actorUpn -and $app) { $actorUpn = Get-GraphPropValue -Obj $app -Name 'displayName' }
      }
      $targetResources = Get-GraphPropValue -Obj $evt -Name 'targetResources'
      if ($targetResources) {
        foreach ($res in $targetResources) {
          $rid = Get-GraphPropValue -Obj $res -Name 'id'
          Update-AuditActor -Lookup $lookup -ResourceId $rid -Actor $actorUpn `
            -Time (Get-GraphPropValue -Obj $evt -Name 'activityDateTime')
        }
      }
    }
    Write-Info "  Indexed $($lookup.Count - $intuneCount) more resource(s) from Entra audit logs."
  } catch { Write-Warn "Entra audit logs: $_" }

  return $lookup
}

# ─── Drift Engine ────────────────────────────────────────────────────────────

function New-DriftRow {
  param(
    [string]$Endpoint,
    [string]$ChangeType,
    [string]$ResourceId,
    [string]$ResourceName,
    [string]$ChangedProperties,
    [string]$BaselineValue,
    [string]$CurrentValue,
    [string]$LastModified = '',
    [string]$ModifiedBy   = ''
  )
  [pscustomobject]@{
    Endpoint           = $Endpoint
    ChangeType         = $ChangeType
    ResourceId         = $ResourceId
    ResourceName       = $ResourceName
    ChangedProperties  = $ChangedProperties
    BaselineValue      = $BaselineValue
    CurrentValue       = $CurrentValue
    LastModified       = $LastModified
    ModifiedBy         = $ModifiedBy
  }
}

function Test-IsExchangeComparableSnapshotItem {
  param([Parameter(Mandatory)]$Item)

  # Version 1.4 emitted a command-level record when its result was empty.
  $id = [string](Get-GraphPropValue -Obj $Item -Name 'id')
  $status = Get-GraphPropValue -Obj $Item -Name 'collectionStatus'
  $settings = Get-GraphPropValue -Obj $Item -Name 'settings'
  $isEmpty = $null -eq $settings -or (
    $settings -is [System.Collections.ICollection] -and $settings.Count -eq 0
  )
  return -not ($status -eq 'Collected' -and $id -match '^Exchange[^/]+/[^/]+$' -and $isEmpty)
}

function ConvertTo-ComparableDriftValue {
  param(
    $Value,
    [string[]]$UnorderedPaths = @(),
    [string]$Path = '',
    [switch]$IgnoreSettingsTimestamps
  )

  if ($Value -is [System.Collections.IDictionary]) {
    $result = [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    [string[]]$keys = @($Value.Keys)
    [array]::Sort($keys, [StringComparer]::Ordinal)
    foreach ($key in $keys) {
      if (($Path -eq '' -or ($Path -ceq 'settings' -and $IgnoreSettingsTimestamps)) -and
          $key -cin @('createdDateTime', 'lastModifiedDateTime', 'modifiedDateTime')) { continue }
      if ($Path -eq '' -and $key -ceq 'version') { continue }
      $childPath = if ($Path) { "$Path.$key" } else { $key }
      $result.Add($key, (ConvertTo-ComparableDriftValue -Value $Value[$key] -UnorderedPaths $UnorderedPaths `
        -Path $childPath -IgnoreSettingsTimestamps:$IgnoreSettingsTimestamps))
    }
    return ,$result
  }

  if ($Value -is [System.Collections.IList]) {
    $items = @(foreach ($item in $Value) {
      ConvertTo-ComparableDriftValue -Value $item -UnorderedPaths $UnorderedPaths -Path "$Path[]"
    })
    if ($Path -cin $UnorderedPaths) {
      # Compare sets by their canonical JSON. Preserve duplicates and value types.
      [string[]]$itemKeys = @(foreach ($item in $items) {
        ConvertTo-Json -InputObject $item -Depth 100 -Compress -WarningAction Stop
      })
      [array]::Sort([array]$itemKeys, [array]$items, [System.Collections.IComparer][StringComparer]::Ordinal)
    }
    return ,$items
  }
  return ,$Value
}

function Get-ChangedDriftProperties {
  param($BaselineItem, $CurrentItem, [string]$Endpoint)

  $unorderedPaths = @()
  if ($Endpoint -eq 'EntraCA') {
    # These CA properties express membership. Other sequences remain ordered.
    $unorderedPaths = @(
      'conditions.applications.includeApplications', 'conditions.applications.excludeApplications',
      'conditions.applications.includeUserActions', 'conditions.applications.includeAuthenticationContextClassReferences',
      'conditions.users.includeUsers', 'conditions.users.excludeUsers',
      'conditions.users.includeGroups', 'conditions.users.excludeGroups',
      'conditions.users.includeRoles', 'conditions.users.excludeRoles',
      'conditions.locations.includeLocations', 'conditions.locations.excludeLocations',
      'conditions.platforms.includePlatforms', 'conditions.platforms.excludePlatforms',
      'conditions.clientAppTypes', 'conditions.signInRiskLevels', 'conditions.userRiskLevels',
      'conditions.servicePrincipalRiskLevels', 'conditions.insiderRiskLevels',
      'grantControls.builtInControls', 'grantControls.customAuthenticationFactors', 'grantControls.termsOfUse'
    )
  } elseif ($Endpoint -like 'Intune*') {
    $unorderedPaths = @('assignments')
  }

  # Round-trip both inputs through the same JSON representation. Current items
  # may be typed PowerShell objects while baseline items are deserialized maps.
  $jsonParams = @{ AsHashtable = $true }
  if ($PSVersionTable.PSVersion -ge [version]'7.5') { $jsonParams.DateKind = 'String' }
  $baselineJson = ConvertTo-Json -InputObject $BaselineItem -Depth 100 -Compress -WarningAction Stop
  $currentJson = ConvertTo-Json -InputObject $CurrentItem -Depth 100 -Compress -WarningAction Stop
  if ($baselineJson -ceq $currentJson) { return }
  $baselineMap = $baselineJson | ConvertFrom-Json @jsonParams
  $currentMap = $currentJson | ConvertFrom-Json @jsonParams
  $intuneSettings = $Endpoint -in @('IntuneDeviceConfig', 'IntuneCompliance', 'IntuneAppProtection', 'IntuneScripts', 'IntuneEnrollment')
  $baselineValue = ConvertTo-ComparableDriftValue -Value $baselineMap -UnorderedPaths $unorderedPaths -IgnoreSettingsTimestamps:$intuneSettings
  $currentValue = ConvertTo-ComparableDriftValue -Value $currentMap -UnorderedPaths $unorderedPaths -IgnoreSettingsTimestamps:$intuneSettings

  $keys = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
  foreach ($key in $baselineValue.Keys) { [void]$keys.Add($key) }
  foreach ($key in $currentValue.Keys) { [void]$keys.Add($key) }
  foreach ($key in $keys) {
    if (-not $baselineValue.Contains($key) -or -not $currentValue.Contains($key)) {
      $key
      continue
    }
    $before = ConvertTo-Json -InputObject $baselineValue[$key] -Depth 100 -Compress -WarningAction Stop
    $after = ConvertTo-Json -InputObject $currentValue[$key] -Depth 100 -Compress -WarningAction Stop
    if ($before -cne $after) { $key }
  }
}

function Get-DriftLastModified {
  param($Item)

  foreach ($name in @('lastModifiedDateTime', 'modifiedDateTime')) {
    $value = Get-GraphPropValue -Obj $Item -Name $name
    if ($value -is [datetime] -or $value -is [datetimeoffset]) { return $value.ToString('o') }
    if ($value) { return [string]$value }
  }
  return ''
}

function Compare-Snapshots {
  param(
    [Parameter(Mandatory)][hashtable]$Baseline,
    [Parameter(Mandatory)][hashtable]$Current,
    [Parameter(Mandatory)][string[]]$SelectedEndpoints,
    [hashtable]$AuditLookup = @{},
    [hashtable]$CurrentCollectionStatus = @{},
    [string[]]$MissingBaselineEndpoints = @()
  )

  $rows = [System.Collections.Generic.List[pscustomobject]]::new()

  foreach ($ep in $SelectedEndpoints) {
    if ($ep -in $MissingBaselineEndpoints) {
      Write-Warn "Skipping drift comparison for $($script:EndpointLabels[$ep]): the baseline does not contain this endpoint."
      continue
    }
    if ($CurrentCollectionStatus.ContainsKey($ep) -and $CurrentCollectionStatus[$ep] -ne 'OK') {
      Write-Warn "Skipping drift comparison for $($script:EndpointLabels[$ep]): current collection is incomplete or failed."
      continue
    }

    $baseItems    = $Baseline[$ep]
    $currentItems = $Current[$ep]

    # Normalise to arrays
    if ($null -eq $baseItems)    { $baseItems    = @() }
    if ($null -eq $currentItems) { $currentItems = @() }

    # For complex single-object endpoints (e.g. EntraDirectoryRoles), wrap in array
    if ($baseItems -isnot [array] -and $baseItems -isnot [System.Collections.IList]) {
      $baseItems = @($baseItems)
    }
    if ($currentItems -isnot [array] -and $currentItems -isnot [System.Collections.IList]) {
      $currentItems = @($currentItems)
    }
    if ($ep -in $script:ExchangeEndpoints) {
      $baseItems = @($baseItems | Where-Object { Test-IsExchangeComparableSnapshotItem -Item $_ })
      $currentItems = @($currentItems | Where-Object { Test-IsExchangeComparableSnapshotItem -Item $_ })
    }

    # Build id-keyed dictionaries
    $baseDict    = @{}
    $currentDict = @{}

    foreach ($item in $baseItems) {
      $itemId = (Get-GraphPropValue -Obj $item -Name 'id') ?? (ConvertTo-Json -InputObject $item -Depth 100 -Compress -WarningAction Stop)
      $baseDict[$itemId] = $item
    }
    foreach ($item in $currentItems) {
      $itemId = (Get-GraphPropValue -Obj $item -Name 'id') ?? (ConvertTo-Json -InputObject $item -Depth 100 -Compress -WarningAction Stop)
      $currentDict[$itemId] = $item
    }

    # Added
    foreach ($key in $currentDict.Keys) {
      if (-not $baseDict.ContainsKey($key)) {
        $item     = $currentDict[$key]
        $lastMod  = Get-DriftLastModified -Item $item
        $modBy    = if ($AuditLookup.ContainsKey($key)) { $AuditLookup[$key].Actor } else { '' }
        [void]$rows.Add((New-DriftRow -Endpoint $ep -ChangeType 'Added' -ResourceId $key `
          -ResourceName ((Get-GraphPropValue -Obj $item -Name 'displayName') ?? $key) `
          -ChangedProperties '' -BaselineValue '' `
          -CurrentValue (ConvertTo-Json -InputObject $item -Depth 100 -Compress -WarningAction Stop | ForEach-Object { if ($_.Length -gt 500) { $_.Substring(0, 500) + '...' } else { $_ } }) `
          -LastModified $lastMod -ModifiedBy $modBy
        ))
      }
    }

    # Removed
    foreach ($key in $baseDict.Keys) {
      if (-not $currentDict.ContainsKey($key)) {
        $item    = $baseDict[$key]
        $lastMod = Get-DriftLastModified -Item $item
        $modBy   = if ($AuditLookup.ContainsKey($key)) { $AuditLookup[$key].Actor } else { '' }
        [void]$rows.Add((New-DriftRow -Endpoint $ep -ChangeType 'Removed' -ResourceId $key `
          -ResourceName ((Get-GraphPropValue -Obj $item -Name 'displayName') ?? $key) `
          -ChangedProperties '' `
          -BaselineValue (ConvertTo-Json -InputObject $item -Depth 100 -Compress -WarningAction Stop | ForEach-Object { if ($_.Length -gt 500) { $_.Substring(0, 500) + '...' } else { $_ } }) `
          -CurrentValue '' -LastModified $lastMod -ModifiedBy $modBy
        ))
      }
    }

    # Modified
    foreach ($key in $baseDict.Keys) {
      if (-not $currentDict.ContainsKey($key)) { continue }
      $item = $currentDict[$key]
      $changedProps = @(Get-ChangedDriftProperties -BaselineItem $baseDict[$key] -CurrentItem $item -Endpoint $ep)
      if ($changedProps.Count -eq 0) { continue }

      $baseJson = ConvertTo-Json -InputObject $baseDict[$key] -Depth 100 -Compress -WarningAction Stop
      $currentJson = ConvertTo-Json -InputObject $item -Depth 100 -Compress -WarningAction Stop
      $lastMod = Get-DriftLastModified -Item $item
      $modBy = if ($AuditLookup.ContainsKey($key)) { $AuditLookup[$key].Actor } else { '' }
      [void]$rows.Add((New-DriftRow -Endpoint $ep -ChangeType 'Modified' -ResourceId $key `
        -ResourceName ((Get-GraphPropValue -Obj $item -Name 'displayName') ?? $key) `
        -ChangedProperties ($changedProps -join ', ') `
        -BaselineValue ($baseJson | ForEach-Object { if ($_.Length -gt 500) { $_.Substring(0, 500) + '...' } else { $_ } }) `
        -CurrentValue ($currentJson | ForEach-Object { if ($_.Length -gt 500) { $_.Substring(0, 500) + '...' } else { $_ } }) `
        -LastModified $lastMod -ModifiedBy $modBy
      ))
    }
  }

  return , $rows
}

function Export-DriftReport {
  param(
    [System.Collections.Generic.List[pscustomobject]]$Rows,
    [Parameter(Mandatory)][string]$RunFolder,
    [Parameter(Mandatory)][string[]]$SelectedEndpoints,
    [hashtable]$BaselineReference,
    [hashtable]$CurrentCollectionStatus = @{},
    [string[]]$MissingBaselineEndpoints = @()
  )

  $reportRows = [System.Collections.Generic.List[pscustomobject]]::new()
  if ($Rows) { $reportRows.AddRange($Rows) }
  $driftCount = $reportRows.Count

  foreach ($endpoint in $SelectedEndpoints) {
    $label = $script:EndpointLabels[$endpoint]
    $status = $CurrentCollectionStatus[$endpoint]
    if ($status -and $status -ne 'OK') {
      $type = if ($status -like 'INCOMPLETE:*') { 'CollectionIncomplete' } else { 'CollectionFailed' }
      $reportRows.Add((New-DriftRow -Endpoint $endpoint -ChangeType $type -ResourceId "$endpoint/Collection" `
        -ResourceName $label -ChangedProperties 'Collection incomplete or failed' -CurrentValue $status))
    }
    if ($endpoint -in $MissingBaselineEndpoints) {
      $reportRows.Add((New-DriftRow -Endpoint $endpoint -ChangeType 'BaselineMissing' -ResourceId "$endpoint/Baseline" `
        -ResourceName $label -ChangedProperties 'Baseline endpoint missing' `
        -CurrentValue 'Create a new baseline that includes this endpoint.'))
    }
  }

  $issueCount = $reportRows.Count - $driftCount
  $status = if ($issueCount -gt 0) { 'Inconclusive' } elseif ($driftCount -gt 0) { 'DriftDetected' } else { 'NoDrift' }
  $driftDetected = if ($driftCount -gt 0) { $true } elseif ($issueCount -gt 0) { $null } else { $false }
  $report = [ordered]@{
    schemaVersion = 1
    generatedAt   = [DateTimeOffset]::UtcNow.ToString('o')
    status        = $status
    driftDetected = $driftDetected
    driftCount    = $driftCount
    issueCount    = $issueCount
    baseline      = $BaselineReference
    endpoints     = @($SelectedEndpoints)
    rows          = $reportRows.ToArray()
  }
  Write-JsonFile -Object $report -Path (Join-Path $RunFolder 'DriftReport.json')

  $csvPath = Join-Path $RunFolder 'DriftReport.csv'
  if ($reportRows.Count -eq 0) {
    (New-DriftRow | ConvertTo-Csv -NoTypeInformation | Select-Object -First 1) |
      Set-Content -LiteralPath $csvPath -Encoding UTF8
  } else {
    $reportRows | Export-Csv -NoTypeInformation -Encoding UTF8 -LiteralPath $csvPath
  }

  if ($status -eq 'Inconclusive') {
    Write-Warn "Drift check is inconclusive ($issueCount collection or baseline issue(s), $driftCount confirmed change(s)). See DriftReport.csv / DriftReport.json."
  } elseif ($status -eq 'DriftDetected') {
    Write-Warn "Detected $driftCount change(s). See DriftReport.csv / DriftReport.json."
  } else {
    Write-Ok 'No drift detected – current state matches the baseline.'
  }
}

function Format-DriftRunResult {
  param(
    [Parameter(Mandatory)][string]$RunId,
    [Parameter(Mandatory)][System.Collections.IDictionary]$Report
  )

  # Azure Monitor receives this summary through the runbook output stream.
  [ordered]@{
    event         = 'AzureConfigDriftResult'
    schemaVersion = 1
    runId         = $RunId
    status        = $Report['status']
    driftCount    = $Report['driftCount']
    issueCount    = $Report['issueCount']
  } | ConvertTo-Json -Compress
}

# ─── Azure Blob Storage ──────────────────────────────────────────────────────

function Get-StorageContext {
  param([Parameter(Mandatory)][string]$SaName)

  if ($script:IsRunbook) {
    Disable-AzContextAutosave -Scope Process -ErrorAction Stop | Out-Null
    $azParams = @{ Identity = $true; Scope = 'Process'; SkipContextPopulation = $true; ErrorAction = 'Stop' }
    if ($ManagedIdentityClientId) { $azParams['AccountId'] = $ManagedIdentityClientId }
    Connect-AzAccount @azParams | Out-Null
  } elseif ($AuthMethod -eq 'ClientCredentials') {
    $credential = [pscredential]::new($ClientId, $ClientSecret)
    Connect-AzAccount -ServicePrincipal -Tenant $TenantId -Credential $credential -Scope Process `
      -SkipContextPopulation -ErrorAction Stop | Out-Null
  } else {
    if (-not $Unattended) {
      Write-Out '  Storage authentication: 1. SAS token  2. Account key  3. Az session (default)' -Color Yellow
      switch ((Read-Host '  Choice [1/2/3]').Trim()) {
        '1' {
          $secret = Read-Host '  SAS token' -AsSecureString
          return New-AzStorageContext -StorageAccountName $SaName -SasToken ([pscredential]::new('sas', $secret).GetNetworkCredential().Password) -ErrorAction Stop
        }
        '2' {
          $secret = Read-Host '  Storage account key' -AsSecureString
          return New-AzStorageContext -StorageAccountName $SaName -StorageAccountKey ([pscredential]::new('key', $secret).GetNetworkCredential().Password) -ErrorAction Stop
        }
      }
    }
    if (-not (Get-AzContext -ErrorAction SilentlyContinue)) {
      if ($Unattended) { throw 'No Az session is available for unattended storage access.' }
      $azParams = @{ Scope = 'Process'; ErrorAction = 'Stop' }
      if ($AuthMethod -eq 'DeviceCode') { $azParams['UseDeviceAuthentication'] = $true }
      if ($TenantId) { $azParams['Tenant'] = $TenantId }
      Connect-AzAccount @azParams | Out-Null
    }
  }

  New-AzStorageContext -StorageAccountName $SaName -UseConnectedAccount -ErrorAction Stop
}

function Upload-ToBlob {
  param(
    [Parameter(Mandatory)][string]$LocalFolder,
    [Parameter(Mandatory)][string]$BlobPrefix,
    [Parameter(Mandatory)]$StorageCtx,
    [Parameter(Mandatory)][string]$SaContainerName
  )

  Write-Step "Uploading to blob: $SaContainerName/$BlobPrefix"
  $root = (Resolve-Path -LiteralPath $LocalFolder).Path
  # Publish the snapshot manifest after its data and status files.
  $files = @(Get-ChildItem -LiteralPath $root -Recurse -File | Sort-Object { $_.Name -eq 'SnapshotMeta.json' })
  foreach ($file in $files) {
    $relativePath = [IO.Path]::GetRelativePath($root, $file.FullName) -replace '\\', '/'
    Set-AzStorageBlobContent -File $file.FullName -Container $SaContainerName -Blob "$BlobPrefix/$relativePath" `
      -Context $StorageCtx -Force -ErrorAction Stop | Out-Null
  }
  Write-Ok "Uploaded $($files.Count) file(s) to blob prefix '$BlobPrefix'."
}

function Connect-DriftGraph {
  param([string[]]$SelectedEndpoints, [switch]$IncludeAudit)

  $params = @{ NoWelcome = $true; ContextScope = 'Process'; ErrorAction = 'Stop' }
  if ($script:IsRunbook) {
    $params.Identity = $true
    if ($ManagedIdentityClientId) { $params.ClientId = $ManagedIdentityClientId }
  } elseif ($AuthMethod -eq 'ClientCredentials') {
    $params.TenantId = $TenantId
    $params.ClientSecretCredential = [pscredential]::new($ClientId, $ClientSecret)
  } else {
    $params.Scopes = @(Get-RequiredScopesForEndpoints -SelectedEndpoints $SelectedEndpoints -IncludeAudit:$IncludeAudit)
    if ($script:ExpectedTenantId) { $params.TenantId = $script:ExpectedTenantId }
    if ($AuthMethod -eq 'DeviceCode') { $params.UseDeviceAuthentication = $true }
  }

  Connect-MgGraph @params | Out-Null
  $script:GraphConnected = $true
  $context = Get-MgContext
  Confirm-SnapshotTenant -ActualTenantId $context.TenantId -Source 'Microsoft Graph'
  Write-Ok "Connected to Microsoft Graph for tenant $($script:SnapshotTenantId)."
}

# ─── Interactive Menus ───────────────────────────────────────────────────────

function Select-Mode {
  do {
    Write-Out ''
    Write-Out '  What would you like to do?' -Color Yellow
    Write-Out '    1. Take snapshot & export'
    Write-Out '    2. Approve a reviewed snapshot as a baseline version'
    Write-Out '    3. Check drift against a baseline'
    Write-Out '    4. List available baselines'
    Write-Out '    5. Exit'
    Write-Out ''
    $choice = Read-Host '  Choice [1-5]'
    switch ($choice.Trim()) {
      '1' { return @{ Mode = 'Snapshot';      IncludeAudit = $false } }
      '2' { return @{ Mode = 'SetBaseline';   IncludeAudit = $false } }
      '3' {
        Write-Out ''
        $auditChoice = Read-Host '  Include who made each change? Requires AuditLog.Read.All consent. [y/N]'
        return @{ Mode = 'CheckDrift'; IncludeAudit = ($auditChoice.Trim().ToUpper() -eq 'Y') }
      }
      '4' { return @{ Mode = 'ListBaselines'; IncludeAudit = $false } }
      '5' { return @{ Mode = 'Exit';          IncludeAudit = $false } }
      default {
        Write-Warn "Invalid choice '$choice'. Please enter 1-5."
      }
    }
  } while ($true)
}

function Select-Endpoints {
  Write-Out ''
  Write-Out '  Select endpoints to include (comma-separated numbers, or Enter for all):' -Color Yellow
  $i = 1
  foreach ($ep in $script:AllEndpoints) {
    Write-Out ("    {0,2}. {1}" -f $i, $script:EndpointLabels[$ep])
    $i++
  }
  Write-Out ''
  $userSelection = Read-Host '  Endpoints [default: all supported by the selected authentication method]'
  if ([string]::IsNullOrWhiteSpace($userSelection)) {
    if ($script:IsRunbook -or $AuthMethod -eq 'ClientCredentials') {
      return @($script:AllEndpoints | Where-Object { $_ -notin $script:DelegatedOnlyEndpoints })
    }
    return $script:AllEndpoints
  }

  $selected = [System.Collections.Generic.List[string]]::new()
  foreach ($part in ($userSelection -split ',')) {
    $idx = [int]($part.Trim()) - 1
    if ($idx -ge 0 -and $idx -lt $script:AllEndpoints.Count) {
      [void]$selected.Add($script:AllEndpoints[$idx])
    } else {
      Write-Warn "  Invalid endpoint number: $($part.Trim())"
    }
  }
  if ($selected.Count -eq 0) { return $script:AllEndpoints }
  return $selected
}

function Close-DriftConnections {
  if ($transcriptStarted) {
    try { Stop-Transcript | Out-Null } catch { Write-Warn "Could not stop transcript: $_" }
  }
  if ($script:GraphConnected) {
    try { Disconnect-MgGraph | Out-Null } catch { Write-Warn "Could not disconnect Microsoft Graph: $_" }
  }
  if ($script:TeamsConnected) {
    try { Disconnect-MicrosoftTeams | Out-Null } catch { Write-Warn "Could not disconnect Microsoft Teams: $_" }
  }
  if ($script:ExchangeConnected) {
    try { Disconnect-ExchangeOnline -ConnectionId $script:ExchangeConnectionId -Confirm:$false | Out-Null } catch { Write-Warn "Could not disconnect Exchange Online: $_" }
  }
}

# ─── Main Flow ───────────────────────────────────────────────────────────────

if ($PSBoundParameters.ContainsKey('EndpointList')) {
  if ($PSBoundParameters.ContainsKey('Endpoints')) { throw 'Use either -Endpoints or -EndpointList.' }
  $Endpoints = @(ConvertFrom-EndpointList -List $EndpointList)
}

if ($Mode -eq 'ListEndpoints') {
  Get-EndpointRequirements -SelectedEndpoints $Endpoints
  return
}

Show-Banner

# Resolve output paths
Ensure-Folder -Path $OutputPath
$baselinesRoot = Join-Path $OutputPath 'Baselines'
Ensure-Folder -Path $baselinesRoot

$timestamp = '{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), [guid]::NewGuid().ToString('N').Substring(0, 8)
$runFolder  = Join-Path $OutputPath "Run-$timestamp"
Ensure-Folder -Path $runFolder
$runFolder = (Resolve-Path $runFolder).Path

# Start transcript
$transcriptStarted = $false
try {
  Start-Transcript -Path (Join-Path $runFolder 'audit.log') | Out-Null
  $transcriptStarted = $true
} catch { Write-Warn "Could not start transcript: $_" }

try {
  Write-Info "Run folder: $runFolder"

if ($IsolatedExchangeEndpointsJson) {
  try {
    $Endpoints = @($IsolatedExchangeEndpointsJson | ConvertFrom-Json)
  } catch {
    throw "Could not parse the isolated Exchange endpoint list: $_"
  }
}

# Resolve mode
if (-not $Mode) {
  if ($Unattended) {
    throw '-Mode is required in unattended/runbook mode. Valid: Snapshot, SetBaseline, CheckDrift, ListBaselines, ListEndpoints'
  }
  $menuResult     = Select-Mode
  $Mode           = $menuResult.Mode
  if (-not $IncludeAuditData) { $IncludeAuditData = $menuResult.IncludeAudit }
}
if ($Mode -eq 'Exit') {
  Write-Info 'Exiting.'
  return
}

if ($TenantId) { Assert-TenantMatch -ActualTenantId $TenantId -Source '-TenantId' }
if ($BaselineName) { Assert-SafeBaselineName $BaselineName }
if ($BaselineVersion) { Assert-SafeBaselineName $BaselineVersion }
if ($SnapshotPath -and $SnapshotRunId) { throw 'Use either -SnapshotPath or -SnapshotRunId.' }
if (($SnapshotPath -or $SnapshotRunId) -and $Mode -ne 'SetBaseline') {
  throw 'Snapshot source parameters are only valid with SetBaseline.'
}
if ($SnapshotRunId -and $SnapshotRunId -notmatch '\A[0-9]{8}-[0-9]{6}-[a-f0-9]{8}\z') {
  throw 'Invalid -SnapshotRunId. Use the ID under the runs/ prefix.'
}
if ($Mode -eq 'SetBaseline') {
  if (-not $BaselineName -and -not $Unattended) { $BaselineName = Read-Host '  Baseline name' }
  Assert-SafeBaselineName $BaselineName
  if (-not $SnapshotRunId -and -not $SnapshotPath -and -not $Unattended) {
    $SnapshotPath = Read-Host '  Path to the reviewed snapshot folder'
  }
  if (-not $SnapshotRunId -and -not $SnapshotPath) {
    throw 'SetBaseline requires -SnapshotPath or -SnapshotRunId for the reviewed snapshot.'
  }
  if ($Endpoints) { throw 'The reviewed snapshot defines its endpoints. Omit -Endpoints with SetBaseline.' }
}
if ($Mode -eq 'CheckDrift' -and $Unattended -and (-not $BaselineName -or -not $BaselineVersion)) {
  throw 'Unattended CheckDrift requires both -BaselineName and -BaselineVersion.'
}
if ($Mode -eq 'ListBaselines' -and $UploadToBlob) { throw 'ListBaselines does not upload files.' }
if (($UploadToBlob -or $SnapshotRunId) -and -not $StorageAccountName) {
  if ($Unattended) { throw '-StorageAccountName is required for the requested Blob operation.' }
  $StorageAccountName = Read-Host '  Storage account name'
  if (-not $StorageAccountName) { throw '-StorageAccountName is required for the requested Blob operation.' }
}

if (-not $BaselineContainerName) { $BaselineContainerName = $ContainerName }

$usesBlob = $UploadToBlob -or $SnapshotRunId -or ($StorageAccountName -and $Mode -in @('ListBaselines', 'CheckDrift'))
$usesAppCredentials = -not $script:IsRunbook -and $AuthMethod -eq 'ClientCredentials' -and (
  $usesBlob -or $Mode -in @('Snapshot', 'CheckDrift')
)
if ($usesAppCredentials -and (-not $TenantId -or -not $ClientId -or -not $ClientSecret)) {
  throw 'ClientCredentials requires -TenantId, -ClientId and -ClientSecret.'
}

$storageCtx = $null
if ($usesBlob) {
  Ensure-Module -Name 'Az.Accounts'
  Ensure-Module -Name 'Az.Storage'
  Write-Step "Connecting to storage account '$StorageAccountName'..."
  $storageCtx = Get-StorageContext -SaName $StorageAccountName
  if (-not $storageCtx) { throw "Could not create a storage context for '$StorageAccountName'." }
}

if ($Mode -eq 'ListBaselines') {
  $available = @(Get-AvailableBaselines -BaselinesRoot $baselinesRoot -StorageCtx $storageCtx -SaContainerName $BaselineContainerName)
  if ($available.Count -eq 0) { Write-Info 'No approved baseline versions found.' }
  $available
  return
}

if ($Mode -eq 'SetBaseline') {
  if ($SnapshotRunId) {
    $SnapshotPath = Join-Path $runFolder 'ReviewedSnapshot'
    Ensure-Folder $SnapshotPath
    foreach ($file in @('SnapshotMeta.json', 'Snapshot.json', 'CollectionStatus.json')) {
      Receive-DriftBlobFile -Blob "runs/$SnapshotRunId/$file" -Destination (Join-Path $SnapshotPath $file) `
        -StorageCtx $storageCtx -SaContainerName $ContainerName
    }
    if ((Read-DriftJson (Join-Path $SnapshotPath 'SnapshotMeta.json')).runId -cne $SnapshotRunId) {
      throw 'The downloaded snapshot manifest does not match the requested run ID.'
    }
  }
  $baselineStorage = if ($UploadToBlob) { $storageCtx }
  Save-Baseline -SnapshotFolder $SnapshotPath -BaselinesRoot $baselinesRoot -Name $BaselineName `
    -Version $BaselineVersion -Description $BaselineDescription -ExpectedTenantId $TenantId `
    -StorageCtx $baselineStorage -SaContainerName $BaselineContainerName
  return
}

$baselineSnapshot = $null
if ($Mode -eq 'CheckDrift') {
  if (-not $BaselineName -or -not $BaselineVersion) {
    $available = @(Get-AvailableBaselines -BaselinesRoot $baselinesRoot -StorageCtx $storageCtx -SaContainerName $BaselineContainerName -BlobOnly:([bool]$storageCtx) |
      Where-Object { (-not $BaselineName -or $_.Name -eq $BaselineName) -and (-not $BaselineVersion -or $_.Version -eq $BaselineVersion) })
    if (-not $available.Count) { throw 'No approved baseline versions found. Capture and approve a new snapshot first.' }
    for ($i = 0; $i -lt $available.Count; $i++) {
      $candidate = $available[$i]
      Write-Out "  $($i + 1). $($candidate.Name)/$($candidate.Version) [$($candidate.Source)]"
    }
    $choice = 0
    if (-not [int]::TryParse((Read-Host '  Select baseline version'), [ref]$choice) -or $choice -lt 1 -or $choice -gt $available.Count) {
      throw 'Invalid baseline selection.'
    }
    $BaselineName = $available[$choice - 1].Name
    $BaselineVersion = $available[$choice - 1].Version
  }
  $BaselineName = $BaselineName.ToLowerInvariant()
  $BaselineVersion = $BaselineVersion.ToLowerInvariant()
  $baselinePath = Join-Path $baselinesRoot $BaselineName 'versions' "$BaselineVersion.json"
  if ($storageCtx) {
    $baselinePath = Join-Path $runFolder ".baseline-$BaselineVersion.json"
    try {
      Receive-DriftBlobFile -Blob "baselines/$BaselineName/versions/$BaselineVersion.json" -Destination $baselinePath `
        -StorageCtx $storageCtx -SaContainerName $BaselineContainerName
      $approved = Read-ApprovedBaseline -Path $baselinePath -Name $BaselineName -Version $BaselineVersion
    } finally {
      Remove-Item -LiteralPath $baselinePath -Force -ErrorAction SilentlyContinue
    }
  } else {
    if (-not (Test-Path -LiteralPath $baselinePath -PathType Leaf)) {
      throw "Approved baseline '$BaselineName/$BaselineVersion' not found. Capture and approve a new snapshot if using a legacy baseline."
    }
    $approved = Read-ApprovedBaseline -Path $baselinePath -Name $BaselineName -Version $BaselineVersion
  }

  $approvedTenant = $approved.Record.source.tenantId
  Assert-TenantMatch -ActualTenantId $approvedTenant -ExpectedTenantId $TenantId -Source 'Approved baseline'
  $script:ExpectedTenantId = $approvedTenant
  $baselineSnapshot = $approved.Snapshot
  if (-not $Endpoints) { $Endpoints = @($approved.Record.source.endpoints) }
}

if (-not $Endpoints) {
  if ($Unattended) {
    $Endpoints = @($script:AllEndpoints | Where-Object {
      -not (($script:IsRunbook -or $AuthMethod -eq 'ClientCredentials') -and $_ -in $script:DelegatedOnlyEndpoints)
    })
  } else {
    $Endpoints = @(Select-Endpoints)
  }
}
$invalid = @($Endpoints | Where-Object { $_ -notin $script:AllEndpoints })
if ($invalid.Count) { throw "Invalid endpoint name(s): $($invalid -join ', ')." }
$Endpoints = @($script:AllEndpoints | Where-Object { $_ -in $Endpoints })
$delegatedOnly = @($Endpoints | Where-Object { $_ -in $script:DelegatedOnlyEndpoints })
if ($delegatedOnly.Count -and ($script:IsRunbook -or $AuthMethod -eq 'ClientCredentials')) {
  throw "Endpoint(s) $($delegatedOnly -join ', ') require delegated Interactive or DeviceCode authentication."
}

$collectAudit = $Mode -eq 'CheckDrift' -and $IncludeAuditData
$graphScopes = @(Get-RequiredScopesForEndpoints -SelectedEndpoints $Endpoints -IncludeAudit:$collectAudit)
if ($graphScopes.Count) {
  Ensure-Module -Name 'Microsoft.Graph.Authentication'
  Write-Step 'Authenticating to Microsoft Graph...'
  Connect-DriftGraph -SelectedEndpoints $Endpoints -IncludeAudit:$collectAudit
}
if ($Endpoints -contains 'TeamsTenantPolicies') { Ensure-Module -Name 'MicrosoftTeams' }
if ($IsolatedExchangeProcess -and @($Endpoints | Where-Object { $_ -in $script:ExchangeEndpoints }).Count) {
  Ensure-ExchangeOnlineManagementModule
}

Write-Step "Taking snapshot of $($Endpoints.Count) endpoint(s)..."
$currentSnapshot = Invoke-Snapshot -SelectedEndpoints $Endpoints -RunFolder $runFolder
Write-Ok "Snapshot written to $runFolder"

if ($Mode -eq 'CheckDrift') {
  # Collector-level tenant checks prevent mismatched workloads from contributing data.
  Write-Step "Comparing current state against baseline '$BaselineName/$BaselineVersion'..."
  $auditLookup = @{}
  if ($collectAudit) {
    try { $auditLookup = Get-AuditActorLookup -IncludeIntune:([bool]($Endpoints -like 'Intune*')) } catch { Write-Warn "Audit lookup failed – ModifiedBy will be empty: $_" }
  }
  $missingBaselineEndpoints = @($Endpoints | Where-Object { -not $baselineSnapshot.Contains($_) })
  $driftRows = Compare-Snapshots -Baseline $baselineSnapshot -Current $currentSnapshot -SelectedEndpoints $Endpoints `
    -AuditLookup $auditLookup -CurrentCollectionStatus $script:LastSnapshotEndpointStatus -MissingBaselineEndpoints $missingBaselineEndpoints
  $baselineReference = @{ name = $BaselineName; version = $BaselineVersion; tenantId = $script:ExpectedTenantId }
  Export-DriftReport -Rows $driftRows -RunFolder $runFolder -SelectedEndpoints $Endpoints -BaselineReference $baselineReference `
    -CurrentCollectionStatus $script:LastSnapshotEndpointStatus -MissingBaselineEndpoints $missingBaselineEndpoints
}

if ($UploadToBlob) {
  if ($transcriptStarted) {
    Stop-Transcript | Out-Null
    $transcriptStarted = $false
  }
  Upload-ToBlob -LocalFolder $runFolder -BlobPrefix "runs/$timestamp" -StorageCtx $storageCtx -SaContainerName $ContainerName
}

# ── Final summary ─────────────────────────────────────────────────────────────

Write-Out ''
if ($script:IsRunbook) {
  if ($Mode -eq 'CheckDrift' -and $UploadToBlob) {
    $uploadedReport = Read-DriftJson -Path (Join-Path $runFolder 'DriftReport.json')
    Format-DriftRunResult -RunId $timestamp -Report $uploadedReport
  }
  Write-Output "RunId: $timestamp"
  Write-Output "Done. Mode: $Mode. Run folder: $runFolder"
} else {
  Write-Ok "Done. Mode: $Mode"
}
Write-Info "Run folder : $runFolder"
if ($UploadToBlob -and $storageCtx) {
  Write-Info "Blob prefix: $ContainerName/runs/$timestamp"
}
Write-Out ''

} finally {
  Close-DriftConnections
}
