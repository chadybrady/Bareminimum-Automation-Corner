# Export Conditional Access documentation

[Export-ConditionalAccessDocumentation.ps1](Export-ConditionalAccessDocumentation.ps1) reads Conditional Access policies, the groups named in policy inclusions and exclusions, and the authentication methods policy. It writes reports locally and makes no changes in Entra ID.

## Requirements

- PowerShell 7 or later and the `Microsoft.Graph.Authentication` module.
- Interactive Graph sign-in with `Policy.Read.All`, `Group.Read.All`, and `Directory.Read.All`. The account also needs access to the tenant data being exported.
- The script uses Microsoft Graph beta for policies and v1.0 for groups.

```powershell
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
```

## Run the export

```powershell
./Export-ConditionalAccessDocumentation.ps1 -Verbose
./Export-ConditionalAccessDocumentation.ps1 -OutputPath ./ca-export -IncludeGroupMembers
```

| Parameter | Effect |
|---|---|
| `-OutputPath` | Sets the report directory. By default the script creates `Entra-CA-Export-<timestamp>` next to the script. |
| `-IncludeAllGroups` | Exports all Entra groups. The default includes only groups referenced directly by the policies. |
| `-IncludeGroupMembers` | Exports direct members of the included groups. The report can contain names and user principal names. |

The export writes `conditional-access-documentation.md`, `conditional-access-policies.csv`, and `groups.csv`. Membership export adds `group-members.csv`. Store these files with restricted access.

[Back to Conditional Access](../README.md)
