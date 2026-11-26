# OneDrive for Business

| Script | Purpose |
|---|---|
| [Detect-OneDriveOldFolders.ps1](Detect-OneDriveOldFolders.ps1) | Reports local `OneDrive*.old` and `OneDrive*.old_*` folders under Windows user profiles. |
| [Remediate-OneDriveOldFolders.ps1](Remediate-OneDriveOldFolders.ps1) | Permanently deletes the matching local folders. |
| [Remove-OneDriveKFMCloudFolders.ps1](Remove-OneDriveKFMCloudFolders.ps1) | Removes selected Known Folder Move folders from users' OneDrive accounts in the cloud. |
| [O4BUnlockLockedPersonalSites.ps1](O4BUnlockLockedPersonalSites.ps1) | Unlocks OneDrive personal sites in the `NoAccess` state. |

## Clean up local OneDrive folders

Upload the detection and remediation scripts to the same Intune Remediations package and run in SYSTEM context. Run detection first and confirm that users no longer need the data in the matching folders before assigning remediation.

## Remove Known Folder Move folders in the cloud

Run `./Remove-OneDriveKFMCloudFolders.ps1` from an administrative PowerShell session. The script requires PowerShell 5.1 or later and the Microsoft Graph Users, Files, and Groups modules. It prompts for delegated or client-credentials sign-in, target users or groups, and test or live mode. See the script header for the requested Graph permissions.

Use test mode to confirm the target accounts and folder names. In live mode the script deletes the matching cloud folders through Graph. Confirm that any needed data has been migrated before live deletion.

## Unlock personal sites

Use the `Microsoft.Online.SharePoint.PowerShell` module and sign in as a SharePoint Administrator. The script targets all discovered personal sites with the `NoAccess` lock state. Review the list with `-WhatIf` before removing the lock.

```powershell
./O4BUnlockLockedPersonalSites.ps1 -TenantAdminUrl 'https://contoso-admin.sharepoint.com' -WhatIf
```

[Back to Microsoft 365](../README.md)
