# CodeTwo standard setup

[CodeTwoFramworkSetup.ps1](CodeTwoFramworkSetup.ps1) contains an interactive setup for three Entra security groups used with CodeTwo Email Signatures. Review the group names before creating them.

| Group | Intended use |
|---|---|
| `AZ-MDM-User-CodeTwoSignatureAdmins` | Signature administrators. |
| `AZ-MDM-User-CodeTwoAdmins` | CodeTwo product administrators. |
| `AZ-MDM-User-CodeTwoAddInDeploy` | Outlook add-in deployment group. |

The script requests `Group.ReadWrite.All` and `Group.Create` through `Microsoft.Entra` and attempts an add-in assignment after connecting with `MicrosoftTeams`. The assignment passes the Office Store ID as a service principal ID. For the add-in deployment, use the wizard in **Integrated apps** in the Microsoft 365 admin center. [CodeTwo Outlook add-in deployment guide](https://www.codetwo.com/userguide/email-signatures-for-office-365/signatures-web-add-in-for-outlook-deployment.htm)

[Back to CodeTwo](../README.md)
