# 🚫 Viva — Disable Apps and Features

> Disable selected Microsoft Viva and Copilot features across a tenant with Exchange Online and Teams administration.


---

## 📂 Contents

| Item | Description |
|---|---|
| [`disableVivaFeatures.ps1`](./disableVivaFeatures.ps1) | Disables selected Viva modules and feature surfaces in Microsoft 365. |

## 📄 Script

### `disableVivaFeatures.ps1`

Connects to Exchange Online and disables a curated list of Viva and Copilot feature IDs tenant-wide. Useful for organisations that want to control which Viva capabilities are available to users.

**Features disabled by default:**

| Feature ID | Description |
|---|---|
| `CustomizationControl` | Custom Viva configuration controls |
| `PulseConversation` | Viva Pulse conversation features |
| `CopilotInVivaPulse` | Copilot integration in Viva Pulse |
| `PulseExpWithM365Copilot` | Pulse experience with M365 Copilot |
| `PulseDelegation` | Pulse delegation capabilities |
| `CopilotInVivaGoals` | Copilot in Viva Goals |
| `CopilotInVivaGlint` | Copilot in Viva Glint |
| `AISummarization` | AI summarisation features |
| `CopilotInVivaEngage` | Copilot in Viva Engage |
| `Reflection` | Viva Insights Reflection |
| `CopilotDashboard` | Copilot usage dashboard |
| `DigestWelcomeEmail` | Viva Insights digest welcome email |
| `AutoCxoIdentification` | Automated leader/CxO identification |
| `MeetingCostAndQuality` | Meeting cost and quality insights |
| `CopilotDashboardDelegation` | Copilot dashboard delegation |
| `AnalystReportPublish` | Analyst report publishing |
| `CopilotInVivaInsights` | Copilot in Viva Insights |
| `AdvancedInsights` | Advanced Viva Insights |
| `CopilotChatInVivaInsights` | Copilot chat within Viva Insights |

---

## ⚙️ Prerequisites

- PowerShell 5.1 or later
- `ExchangeOnlineManagement` module (auto-installed if missing)
- `MicrosoftTeams` module (auto-installed if missing)
- Administrative access for Viva feature policies in Exchange Online and app management in Teams.

---

## 🚀 Usage

```powershell
.\disableVivaFeatures.ps1
```

The script will:
1. Prompt whether to install required modules
2. Connect to Exchange Online
3. Remove existing Viva policies for feature IDs in `$FeatureIDs` and create tenant-wide disabled policies using the explicit `Add-VivaModuleFeaturePolicy` calls.
4. Connect to Teams PowerShell and block the app IDs listed in `$VivaApps` and `$CopilotApps`.

Review the removal list, policy creation calls, and app IDs together before running.

---

## 🛡️ Notes

- Changes apply **tenant-wide** — all users will be affected.
- Some features may require additional licences (e.g., Viva Insights P1/P2) to be present before they can be disabled.
- Record current policy settings and app availability if you will need to restore them. Rerunning with a shorter feature list does not restore removed policies.

---

## 🔗 Related Links

- [Manage Viva Feature Access Management](https://learn.microsoft.com/en-us/viva/feature-access-management)
- [ExchangeOnlineManagement Module](https://learn.microsoft.com/en-us/powershell/exchange/exchange-online-powershell-v2)

## 🛡️ Security Notes

The script removes and creates Viva policies and blocks Teams apps during execution. Validate the predefined changes in a separate tenant.
