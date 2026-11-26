# Bareminimum Automation Corner

PowerShell tools for administering Microsoft Entra ID, Intune, Microsoft 365, and CodeTwo. The workload guides link to each tool and explain what it reads or changes.

## Browse by workload

| Workload | Tools |
|---|---|
| [Microsoft Entra ID](Entra/README.md) | User and admin account provisioning, emergency access, Conditional Access, domain changes, and enterprise app governance. |
| [Microsoft Intune](Intune/README.md) | Configuration assessment, Windows app management, Android device naming, Apple token monitoring, and DNS remediation. |
| [Microsoft 365](M365/README.md) | Configuration drift, permissions inventory, SharePoint, OneDrive, Microsoft 365 groups, and Viva. |
| [CodeTwo](CodeTwo/README.md) | Entra group setup and Outlook add-in deployment references. |
| [Excel](Excel/README.md) | Convert CSV files to Excel workbooks. |

## Get started

```shell
git clone https://github.com/chadybrady/Bareminimum-Automation-Corner.git
cd Bareminimum-Automation-Corner
```

1. Choose a tool from the workload guide and open its README for PowerShell, module, and permission requirements.
2. Confirm the target tenant or device group. Some scripts run interactively, some run on Windows endpoints, and others are Azure Automation runbooks.
3. For tools that make changes, start with the documented preview, test, or report-only mode where available. Keep reports and credential exports outside the repository.

## Contribute

Open a pull request with the changes and how you validated them. Put new tools under the relevant workload, link them from its README, and document the entry point, prerequisites, inputs, and effects. Use fictitious tenant data in examples and omit exports and credentials.
