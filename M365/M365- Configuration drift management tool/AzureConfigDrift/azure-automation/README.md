# Scheduled drift checks and alerting

This guide uses an existing Azure Automation account, an Azure Storage account with two private containers, a Log Analytics workspace and an Azure Monitor action group. Use PowerShell 7.4 for the runbook and import the required modules documented in the [tool README](../README.md). Publish the current `AzureConfigDrift.ps1` as a PowerShell runbook. Use one dedicated runbook and one daily schedule for each monitored endpoint set, so job failures and missing reports can be isolated by runbook name.

## Verify workloads before scheduling

Start with Entra Conditional Access. Onboard other endpoints in separate runs and add them to a schedule after a complete snapshot and a successful drift check against a reviewed baseline.

| Workload | Suggested starting endpoints |
|---|---|
| Entra policy and authentication | `EntraCA`, `EntraAuthMethods` |
| Entra privileged roles and apps | `EntraDirectoryRoles`, `EntraEnterpriseApps` |
| Intune policy | `IntuneDeviceConfig`, `IntuneCompliance` |
| SharePoint and OneDrive tenant settings | `SharePointOneDriveTenantSettings` |
| Teams, Exchange and Defender for Office 365 | Use a separate delegated deployment and validate each cmdlet and permission before use. These collectors require delegated authentication. |

List the actual required Graph app roles for each new endpoint set. Expand Intune, Microsoft 365 group governance and Secure Score coverage using the available endpoint keys. Grant the roles required by the selected set to the managed identity.

```powershell
./AzureConfigDrift.ps1 -Mode ListEndpoints -EndpointList 'EntraCA,EntraAuthMethods' |
    Format-Table -AutoSize
```

Run `Snapshot` with those endpoints, review `CollectionStatus.json` and approve the snapshot as a version using the operator workflow in the [tool README](../README.md). Run a manual `CheckDrift` with the same pinned name and version and Blob upload enabled. Verify the stored JSON and CSV reports. Resolve incomplete collections and any expected configuration changes before linking the schedule.

## Register a daily schedule

Use the Az PowerShell context for the intended subscription and tenant. Install `Az.Accounts` and `Az.Automation` for schedule registration and `Az.Resources` for alert deployment. Run this from the tool directory after creating a dedicated published runbook. Choose a UTC start at least five minutes in the future.

```powershell
$schedule = @{
    SubscriptionId        = '<subscription GUID>'
    TenantId              = '<tenant GUID>'
    ResourceGroupName     = '<resource group>'
    AutomationAccountName = '<automation account>'
    RunbookName           = '<published runbook>'
    ScheduleName          = 'daily-entra-policy-v1'
    StartTime             = [DateTimeOffset]::UtcNow.Date.AddDays(1).AddHours(6).ToString('yyyy-MM-ddTHH:mm:ssZ')
    StorageAccountName    = '<storage account>'
    ContainerName         = 'drift-runs'
    BaselineContainerName = 'drift-approved'
    BaselineName          = 'entra-policy'
    BaselineVersion       = 'v1'
    Endpoints             = 'EntraCA', 'EntraAuthMethods'
}
./azure-automation/Register-DriftCheckSchedule.ps1 @schedule -WhatIf
./azure-automation/Register-DriftCheckSchedule.ps1 @schedule
```

The [schedule helper](Register-DriftCheckSchedule.ps1) links only `CheckDrift` and enables Blob upload for every scheduled run. Repeat with the same parameters to verify the existing link. Approve new baseline versions separately. For a baseline change or rollback, detach the existing link, then register a new schedule name with the intended immutable version. Wait for an active job to finish before detaching its schedule. Use `Unregister-AzAutomationScheduledRunbook` or the Azure portal to detach the link. [Manage Azure Automation schedules](https://learn.microsoft.com/en-us/azure/automation/shared-resources/schedules)

## Enable monitoring

1. Send the Automation account's `JobLogs` and `JobStreams` categories to the Log Analytics workspace using a diagnostic setting. [Forward Azure Automation job data](https://learn.microsoft.com/en-us/azure/automation/automation-manage-send-joblogs-log-analytics)
2. After diagnostics is enabled, confirm a manual check uploaded its reports and emitted an output record with `event = AzureConfigDriftResult`. The record includes the run ID, result status and counts. It is emitted only after the Blob upload completes.
3. Verify that the record is visible in the workspace and deploy the [alert template](alerts.json) with the resource IDs of that workspace, Automation account and an existing action group. Use a unique alert prefix per runbook.

```powershell
$monitoring = @{
    ResourceGroupName           = '<resource group for the alert rules>'
    TemplateFile                = './azure-automation/alerts.json'
    alertNamePrefix             = 'entra-policy-drift'
    location                    = '<Log Analytics workspace region>'
    workspaceResourceId         = '<Log Analytics workspace resource ID>'
    automationAccountResourceId = '<Automation account resource ID>'
    runbookName                 = '<published runbook>'
    actionGroupResourceId       = '<Azure Monitor action group resource ID>'
}
New-AzResourceGroupDeployment @monitoring
```

| Alert suffix | Condition |
|---|---|
| `drift` | A published report in the last hour has status `DriftDetected` or `Inconclusive`. |
| `job-failed` | Azure Automation reports a failed, stopped or suspended job in the last hour. |
| `missing-report` | No published report appears in 26 hours. This window allows two extra hours for a daily UTC schedule to run and ingest its logs. |

Alerts evaluate every 15 minutes. Manual checks on the monitored runbook also count as published reports. Use a separate runbook for ad hoc checks if scheduled-run coverage must be measured without manual reports. Disable the missing-report rule during a planned pause and re-enable it after a published report is visible.

Find detailed reports in `runs/<run ID>/DriftReport.json` and `DriftReport.csv` in the run container. Use the Azure Automation job logs to diagnose missing baselines, authentication problems or Blob upload failures. Review the affected policy and the approved baseline before deciding whether the detected change is expected.
