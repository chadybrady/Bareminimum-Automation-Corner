# 👥 M365 Groups

> Create Microsoft 365 groups with interactive controls for welcome email and SharePoint site provisioning behavior.

---

## 📂 Contents

| Script | Description |
|---|---|
| [`Create-M365Group-NoTeamNoSite.ps1`](./Create-M365Group-NoTeamNoSite.ps1) | Creates a Microsoft 365 group (Unified) and lets you choose options like `WelcomeEmailDisabled` and `ProvisionSiteOnDemand` interactively. |

---

## ✨ Features

- Signs in with `Microsoft.Entra` and creates the group through Microsoft Graph
- Prompts for group name, alias, visibility, and optional behavior flags
- Can disable welcome emails (`WelcomeEmailDisabled`)
- Can set SharePoint provisioning to on-demand (`ProvisionSiteOnDemand`)
- Optionally provisions a Teams team after group creation

---

## ⚙️ Prerequisites

- PowerShell 7+
- `Microsoft.Entra` PowerShell module
- Delegated Microsoft Graph permission: `Group.ReadWrite.All`
- An account permitted to create Microsoft 365 groups

---

## 🚀 Usage

```powershell
.\Create-M365Group-NoTeamNoSite.ps1
```

The script prompts for the display name, alias, visibility, and group behavior. The defaults create a private group, suppress the welcome email, and defer SharePoint site provisioning. Team creation is opt-in.

---

## ⚠️ SharePoint Provisioning

`ProvisionSiteOnDemand` defers site provisioning so a SharePoint site is not automatically created at group creation time. The site can still be created later when workloads require it.

---

## 🛡️ Security Notes

- Confirm the group name, alias, visibility, and provisioning choices before creation.
- Use least-privilege delegated permissions.
- The operation creates a tenant object even when SharePoint provisioning is deferred.

---

## 🔗 Related Links

- [Microsoft 365 Groups](https://learn.microsoft.com/en-us/microsoft-365/admin/create-groups/office-365-groups)
- [Microsoft Entra PowerShell](https://learn.microsoft.com/en-us/powershell/entra-powershell/)
