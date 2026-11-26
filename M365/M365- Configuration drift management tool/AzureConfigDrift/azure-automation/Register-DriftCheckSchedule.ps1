#Requires -Version 7.0

<#
.SYNOPSIS
Registers a daily Azure Automation schedule for a published AzureConfigDrift.ps1 runbook.
.DESCRIPTION
Use a dedicated runbook and schedule per set of endpoints. Reruns leave an equivalent
registration in place. Use a new schedule name when changing the baseline or parameters.
The script uses the current Az context and checks it against the requested subscription.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
  [Parameter(Mandatory)][guid]$SubscriptionId,
  [Parameter(Mandatory)][string]$ResourceGroupName,
  [Parameter(Mandatory)][string]$AutomationAccountName,
  [Parameter(Mandatory)][string]$RunbookName,
  [Parameter(Mandatory)][string]$ScheduleName,
  [Parameter(Mandatory)][DateTimeOffset]$StartTime,
  [Parameter(Mandatory)][guid]$TenantId,
  [Parameter(Mandatory)][ValidatePattern('^[a-z0-9]{3,24}$')][string]$StorageAccountName,
  [Parameter(Mandatory)][string]$ContainerName,
  [Parameter(Mandatory)][string]$BaselineContainerName,
  [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_-]{0,79}$')][string]$BaselineName,
  [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_-]{0,79}$')][string]$BaselineVersion,
  [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string[]]$Endpoints
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($SubscriptionId -eq [guid]::Empty -or $TenantId -eq [guid]::Empty) {
  throw 'Specify non-empty subscription and tenant IDs.'
}
if ($ContainerName -eq $BaselineContainerName) {
  throw 'Use separate containers for run output and approved baselines.'
}
$tool = Join-Path (Split-Path $PSScriptRoot) 'AzureConfigDrift.ps1'
$selection = @(& $tool -Mode ListEndpoints -Endpoints $Endpoints)
if (@($selection | Where-Object { -not $_.SupportsManagedIdentity }).Count) {
  throw 'The selected endpoints include a delegated-only collector. Choose endpoints that support Managed Identity.'
}
$endpointList = $selection.Endpoint -join ','
$parameters = @{
  Mode                  = 'CheckDrift'
  TenantId              = $TenantId.ToString()
  StorageAccountName    = $StorageAccountName
  ContainerName         = $ContainerName
  BaselineContainerName = $BaselineContainerName
  BaselineName          = $BaselineName.ToLowerInvariant()
  BaselineVersion       = $BaselineVersion.ToLowerInvariant()
  EndpointList          = $endpointList
  UploadToBlob          = $true
}
$account = @{
  ResourceGroupName     = $ResourceGroupName
  AutomationAccountName = $AutomationAccountName
}
$context = Get-AzContext
if ($null -eq $context -or $context.Subscription.Id -ne $SubscriptionId.ToString() -or
    $context.Tenant.Id -ne $TenantId.ToString()) {
  throw 'Select the requested subscription and tenant in your Az PowerShell context first.'
}
$runbook = Get-AzAutomationRunbook @account -Name $RunbookName
if ($runbook.State -ne 'Published') { throw "Publish '$RunbookName' before linking a schedule." }

$links = @(Get-AzAutomationScheduledRunbook @account -RunbookName $RunbookName)
if ($links.Count) {
  if ($links.Count -ne 1 -or $links[0].ScheduleName -ne $ScheduleName) {
    throw "Runbook '$RunbookName' already has another schedule. Use a dedicated runbook or detach its existing schedule."
  }
  $existing = $links[0].Parameters
  $same = $existing.Count -eq $parameters.Count -and @($parameters.Keys | Where-Object {
    [string]$existing[$_] -ine [string]$parameters[$_]
  }).Count -eq 0
  if (-not $same) {
    throw "Schedule '$ScheduleName' is linked with different parameters. Use a new schedule after retiring the previous link."
  }
}
$schedule = Get-AzAutomationSchedule @account | Where-Object Name -eq $ScheduleName | Select-Object -First 1
if ($schedule) {
  if ($schedule.Frequency -ne 'Day' -or $schedule.Interval -ne 1 -or $schedule.TimeZone -notin @('UTC', 'Etc/UTC') -or
      ([DateTimeOffset]$schedule.StartTime).ToUniversalTime() -ne $StartTime.ToUniversalTime() -or -not $schedule.IsEnabled) {
    throw "The existing schedule '$ScheduleName' has different settings or is disabled. Use a new name."
  }
} elseif ($StartTime.ToUniversalTime() -lt [DateTimeOffset]::UtcNow.AddMinutes(5)) {
  throw 'Choose a start time at least five minutes in the future.'
}

if ($links.Count) {
  $links[0]
  return
}

if ($PSCmdlet.ShouldProcess("$AutomationAccountName/$RunbookName", "Register daily UTC schedule $ScheduleName")) {
  if (-not $schedule) {
    New-AzAutomationSchedule @account -Name $ScheduleName -StartTime ($StartTime.ToUniversalTime()) -TimeZone UTC -DayInterval 1 |
      Out-Null
  }
  Register-AzAutomationScheduledRunbook @account -RunbookName $RunbookName -ScheduleName $ScheduleName -Parameters $parameters
}
