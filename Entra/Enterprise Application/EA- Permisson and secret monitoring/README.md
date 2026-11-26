# 🔍 Enterprise App Permission & Secret Monitoring

> Monitor enterprise-application credentials from Azure Automation and alert Microsoft Teams before secrets expire.


---

## 📂 Contents

| Item | Description |
|---|---|
| [`enterpriseappmonitoringsecret.ps1`](./enterpriseappmonitoringsecret.ps1) | Audits enterprise app credentials and permissions, highlighting expiring secrets and high-risk grants. |

## 📄 Script

### `enterpriseappmonitoringsecret.ps1`

Designed to run on a **scheduled Azure Automation Runbook**, this script:

1. Connects to Microsoft Graph using a service principal (client credentials)
2. Checks all enterprise application **client secrets** for upcoming expiry
3. Sends **Teams channel alerts** (via webhook) for secrets that are expiring or have expired
4. Logs results to the Azure Automation job output

---

## ⚙️ Prerequisites

### Azure Automation Account Variables

The following variables **must** be configured in your Azure Automation Account:

| Variable Name | Description |
|---|---|
| `TenantID` | Directory (tenant) ID of the Entra tenant. |
| `msgraph-clientcred-appid` | App ID of the service principal used for authentication |
| `msgraph-clientcred-appsecret` | Client secret for the service principal |
| `TeamsChannelUri` | Incoming webhook URL for the Microsoft Teams channel. |
| `TimeZoneId` | Optional timezone identifier. Defaults to `Central Standard Time`. |

### Required App Permissions (Enterprise App / Service Principal)

| Permission | Type |
|---|---|
| `User.Read.All` | Application |
| `Directory.Read.All` | Application |
| `Application.Read.All` | Application |

### Required PowerShell Modules (Automation Account)

The runbook calls Microsoft Graph over HTTPS with `Invoke-RestMethod`. It reads configuration through Azure Automation variables.

---

## 🔧 Azure Automation Setup

1. Create an **Azure Automation Account**
2. Create a **Runbook** (PowerShell type) and paste the script content
3. Add all required **variables** to the Automation Account
4. Save the webhook URL in the encrypted `TeamsChannelUri` variable and start an on-demand test job.
5. After verifying the test job and notification, create a schedule and link it to the runbook.

---

## 🚀 Usage

Start the runbook in Azure Automation. The interactive test job and scheduled job both read credentials and configuration from Automation variables.

---

## 🔗 Related Links

- [Azure Automation Runbooks](https://learn.microsoft.com/en-us/azure/automation/automation-runbook-types)
- [Microsoft Teams Incoming Webhooks](https://learn.microsoft.com/en-us/microsoftteams/platform/webhooks-and-connectors/how-to/add-incoming-webhook)
- [Enterprise Application Credential Management](https://learn.microsoft.com/en-us/entra/identity-platform/howto-create-service-principal-portal)

## 🛡️ Security Notes

- Use least-privilege permissions and avoid storing credentials in plaintext.
- Validate results in test/report-only mode before production rollout.
- Treat exported reports as potentially sensitive tenant data.
