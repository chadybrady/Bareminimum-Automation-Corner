# SharePoint file and permissions inventory

[Invoke-SpoInventory.ps1](Invoke-SpoInventory.ps1) inventories current files and SharePoint role assignments across a configured list of sites. It reads SharePoint and writes CSV and Excel reports locally.

## Requirements

- PowerShell 7.4 or later and PnP.PowerShell 3.2.0 or later.
- An Entra app registration configured for certificate-based SharePoint access, with permission to read the configured sites, libraries, and role assignments. [PnP PowerShell certificate authentication](https://pnp.github.io/powershell/cmdlets/Connect-PnPOnline.html#example-7)
- A Base64-encoded PFX loaded from a secret store into the current process's `SPO_INVENTORY_CERT_BASE64` environment variable. Set `SPO_INVENTORY_CERT_PASSWORD` when the PFX is password-protected.

[Install-Dependencies.ps1](Install-Dependencies.ps1) installs PnP.PowerShell for the current user if a compatible version is missing.

```powershell
./Install-Dependencies.ps1 -WhatIf
./Install-Dependencies.ps1
```

## Run an inventory

Copy [sites.example.csv](sites.example.csv) to `sites.csv`. Replace the placeholder with the full HTTPS site URL, set `Enabled` to `true`, and add one row per site. To use a site list stored elsewhere, pass its path with `-SitesCsvPath`.

After loading the certificate into the environment, start with one site and review the report before adding the rest.

```powershell
./Invoke-SpoInventory.ps1 `
    -Tenant 'contoso.onmicrosoft.com' `
    -ClientId '11111111-2222-3333-4444-555555555555' `
    -OutputFormat Csv
```

| Parameter | Effect |
|---|---|
| `-OutputPath` | Sets the base directory for timestamped runs. Defaults to `reports` alongside the script. |
| `-OutputFormat` | Writes CSV (`Csv`, the default), a consolidated workbook (`Xlsx`), or both (`Both`). |
| `-IncludeSubsites:$false` | Limits scanning to the configured sites. Subsites are included by default. |
| `-ExcludeHiddenLibraries` | Skips hidden document libraries. |
| `-NoProgress` | Disables the live terminal status view. |
| `-SiteWorkers` | Runs sites in parallel in up to 16 processes. The default of 0 scans sites sequentially. |
| `-PermissionWorkers` | Sets the count of permission worker processes per active site, from 0 to 8. Defaults to 4. A value of 0 reads permissions in the site process. |
| `-PermissionBatchSize` | Sets the number of permission scopes in a worker batch. Defaults to 25. |
| `-PageSize`, `-MinimumPageSize` | Set the starting and smallest page sizes for file metadata. Defaults are 2,000 and 100. |
| `-RetryCount`, `-RetryDelaySeconds` | Set retries and the initial backoff after transient failures. Defaults are three retries starting after five seconds. |

Increasing site workers and permission workers together increases simultaneous SharePoint requests. If a permission worker leaves incomplete scopes, the site process retries those scopes serially. Review `failures.csv` or the workbook's error sheets before relying on the report.

Clear the process environment variables after the run.

```powershell
Remove-Item Env:SPO_INVENTORY_CERT_BASE64 -ErrorAction SilentlyContinue
Remove-Item Env:SPO_INVENTORY_CERT_PASSWORD -ErrorAction SilentlyContinue
```

## Reports

Each site's CSV directory contains the following files. CSV uses comma-separated UTF-8 with BOM, and timestamps are written in UTC.

| File | Contents |
|---|---|
| `files.csv` | One row per file with path, size, creator, modification data, and its effective `PermissionScopeKey`. |
| `permissions.csv` | Role assignments for each scanned permission scope. |
| `scopes.csv` | Unique scopes and their inheritance status. |
| `failures.csv` | Collection errors across the run. This file is in the run's root. |
| `sites.csv`, `libraries.csv`, `summary.json` | Site and library status, run settings, metrics, and totals. These files are in the run's root. |

The inventory covers current file metadata and SharePoint role assignments. Group membership, individual sharing-link recipients, version history, and recycle bin items are outside its coverage.

### Power BI

Connect Power BI to the timestamped report directory. Combine the per-site CSV files with the same filename into three tables. Relate `scopes` to both `files` and `permissions` with one-to-many relationships on `PermissionScopeKey`.

### Excel

`-OutputFormat Xlsx` and `Both` write `sharepoint-inventory.xlsx`. The workbook uses Swedish sheet names, including `Översikt` (overview), `Filer_001` (files), `Behörigheter_001` (permissions), `Scopes_001` (scopes), `Fel_001` (errors), `Sajter` (sites), and `Bibliotek` (libraries). High-volume sheets split at 900,000 data rows.

Reports and any `.staging` journals retained after a failed export may contain names, permissions, and file metadata. Store them with restricted access.

[Back to SharePoint Online](../README.md)
