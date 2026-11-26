#Requires -Version 7.4

<#
.SYNOPSIS
    Repairs the welcome page of a SharePoint Online site.

.DESCRIPTION
    Connects interactively to SharePoint Online, checks whether the requested modern
    page exists, restores that exact page from the recycle bin when possible, or
    creates and publishes a new blank home page. It then assigns the page as the
    site's welcome page and verifies the result.

    Missing values are requested interactively. The ClientId is the Application
    (client) ID of an Entra app registration used by PnP PowerShell; it is not a
    client secret or the tenant ID. Supports -WhatIf and asks for confirmation before
    changing SharePoint unless -Force is supplied.

.PARAMETER SiteUrl
    Full HTTPS URL of the SharePoint site to repair, for example
    https://contoso.sharepoint.com/sites/Communication.

.PARAMETER ClientId
    Application (client) ID of an Entra app registration configured for interactive
    PnP PowerShell sign-in. This is the GUID shown on the app registration Overview
    page in the Entra admin center. It is not the Directory (tenant) ID and no secret
    is required. When omitted, ENTRAID_APP_ID or ENTRAID_CLIENT_ID is used before
    prompting.

.PARAMETER HomePageName
    File name of the modern page in the site's Site Pages library. The default is
    Home.aspx. Enter only a file name, not SitePages/Home.aspx.

.PARAMETER Force
    Skips the script's final yes/no confirmation. PowerShell -WhatIf and -Confirm
    behavior remains available.

.EXAMPLE
    ./Repair-SharePointWelcomePage.ps1

    Prompts for the site URL and Entra application client ID, uses Home.aspx, shows
    the planned repair, and asks for confirmation.

.EXAMPLE
    ./Repair-SharePointWelcomePage.ps1 -SiteUrl 'https://contoso.sharepoint.com/sites/Communication' `
        -ClientId '11111111-2222-3333-4444-555555555555' -WhatIf

    Inspects the site and previews the repair without restoring, creating, or
    assigning a page.

.NOTES
    Requires: PowerShell 7.4+ and PnP.PowerShell.
    Permissions: The signed-in account and Entra app must be allowed to update the
    target site. A SharePoint Administrator or site collection administrator is
    normally required for recycle-bin recovery.
    Idempotent: Yes. An existing page is reused, and the welcome page is changed only
    when it does not already point to the requested page.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter()]
    [string] $SiteUrl,

    [Parameter()]
    [string] $ClientId,

    [Parameter()]
    [string] $HomePageName = 'Home.aspx',

    [Parameter()]
    [switch] $Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ─── UI Helpers ──────────────────────────────────────────────────────────────

function Write-Step {
    <#
    .SYNOPSIS
        Writes a section heading.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $Message)

    Write-Host "  ▶ $Message" -ForegroundColor Yellow
}

function Write-Ok {
    <#
    .SYNOPSIS
        Writes a successful operation message.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $Message)

    Write-Host "  ✓ $Message" -ForegroundColor Green
}

function Write-Info {
    <#
    .SYNOPSIS
        Writes neutral operator information.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $Message)

    Write-Host "  · $Message" -ForegroundColor Gray
}

function Write-WarnMessage {
    <#
    .SYNOPSIS
        Writes an operator warning.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $Message)

    Write-Host "  ⚠ $Message" -ForegroundColor DarkYellow
}

function Show-Banner {
    <#
    .SYNOPSIS
        Displays the script banner.
    #>
    [CmdletBinding()]
    param()

    Write-Host ''
    Write-Host '  ╔══════════════════════════════════════════════════════════════╗' -ForegroundColor Cyan
    Write-Host '  ║   Repair SharePoint welcome page                             ║' -ForegroundColor Cyan
    Write-Host '  ╚══════════════════════════════════════════════════════════════╝' -ForegroundColor Cyan
    Write-Host ''
}

# ─── Input Helpers ───────────────────────────────────────────────────────────

function Read-YesNo {
    <#
    .SYNOPSIS
        Reads a yes/no answer with a default.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Prompt,

        [Parameter()]
        [bool] $DefaultYes = $true
    )

    $suffix = if ($DefaultYes) { '[Y/n]' } else { '[y/N]' }
    do {
        $response = (Read-Host "  $Prompt $suffix").Trim()
        if ([string]::IsNullOrWhiteSpace($response)) {
            return $DefaultYes
        }

        switch ($response.ToLowerInvariant()) {
            'y'   { return $true }
            'yes' { return $true }
            'n'   { return $false }
            'no'  { return $false }
            default { Write-WarnMessage 'Please answer y or n.' }
        }
    } while ($true)
}

function Read-SharePointSiteUrl {
    <#
    .SYNOPSIS
        Reads and validates a SharePoint site URL.
    #>
    [CmdletBinding()]
    param([Parameter()][AllowEmptyString()][string] $Value)

    do {
        if ([string]::IsNullOrWhiteSpace($Value)) {
            $Value = (Read-Host '  SharePoint site URL (for example https://contoso.sharepoint.com/sites/Communication)').Trim()
        }

        $parsedUri = $null
        if (
            [uri]::TryCreate($Value, [System.UriKind]::Absolute, [ref] $parsedUri) -and
            $parsedUri.Scheme -eq 'https' -and
            $parsedUri.Host -match '\.sharepoint\.'
        ) {
            return $Value.TrimEnd('/')
        }

        Write-WarnMessage 'Enter the full HTTPS URL of a SharePoint Online site.'
        $Value = ''
    } while ($true)
}

function Read-ClientId {
    <#
    .SYNOPSIS
        Reads and validates an Entra application client ID.
    #>
    [CmdletBinding()]
    param([Parameter()][AllowEmptyString()][string] $Value)

    $clientIdPattern = '^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$'

    if ([string]::IsNullOrWhiteSpace($Value)) {
        $Value = $env:ENTRAID_APP_ID
    }
    if ([string]::IsNullOrWhiteSpace($Value)) {
        $Value = $env:ENTRAID_CLIENT_ID
    }

    if ([string]::IsNullOrWhiteSpace($Value)) {
        Write-Host ''
        Write-Step 'About the Client ID'
        Write-Info 'PnP PowerShell must sign in through an app registration in Microsoft Entra ID.'
        Write-Info 'Enter its Application (client) ID: a GUID from the app Overview page.'
        Write-Info 'This is not the Directory (tenant) ID, and this script does not need a secret.'
        Write-Info 'If no app exists, an Entra administrator can create one with:'
        Write-Host "    Register-PnPEntraIDAppForInteractiveLogin -ApplicationName 'PnP.PowerShell Interactive' ``" -ForegroundColor Cyan
        Write-Host "        -Tenant 'contoso.onmicrosoft.com' -SharePointDelegatePermissions 'AllSites.Manage'" -ForegroundColor Cyan
        Write-Host ''
    }

    do {
        if ([string]::IsNullOrWhiteSpace($Value)) {
            $Value = (Read-Host '  Application (client) ID').Trim()
        }

        if ($Value -match $clientIdPattern) {
            return $Value
        }

        Write-WarnMessage 'The Client ID must be a GUID such as 11111111-2222-3333-4444-555555555555.'
        $Value = ''
    } while ($true)
}

function Get-NormalizedPageName {
    <#
    .SYNOPSIS
        Validates and normalizes a Site Pages file name.
    #>
    [CmdletBinding()]
    param([Parameter()][AllowEmptyString()][string] $Value)

    do {
        if ([string]::IsNullOrWhiteSpace($Value)) {
            $Value = (Read-Host '  Home page file name [Home.aspx]').Trim()
            if ([string]::IsNullOrWhiteSpace($Value)) {
                $Value = 'Home.aspx'
            }
        }

        if ($Value -match '[/\\]' -or $Value.IndexOfAny([System.IO.Path]::GetInvalidFileNameChars()) -ge 0) {
            Write-WarnMessage 'Enter only a file name, for example Home.aspx, without a folder path.'
            $Value = ''
            continue
        }

        if (-not $Value.EndsWith('.aspx', [System.StringComparison]::OrdinalIgnoreCase)) {
            $Value = "$Value.aspx"
        }
        return $Value
    } while ($true)
}

# ─── Module Management ───────────────────────────────────────────────────────

function Import-RequiredModule {
    <#
    .SYNOPSIS
        Ensures that PnP.PowerShell is installed and imported.
    #>
    [CmdletBinding()]
    param([Parameter()][switch] $InstallWithoutPrompt)

    if (-not (Get-Module -ListAvailable -Name 'PnP.PowerShell' -ErrorAction SilentlyContinue)) {
        Write-WarnMessage "Required module 'PnP.PowerShell' is not installed."
        if (
            -not $InstallWithoutPrompt -and
            -not (Read-YesNo -Prompt "Install 'PnP.PowerShell' for the current user now?" -DefaultYes $true)
        ) {
            throw "PnP.PowerShell is required. Install it with: Install-Module PnP.PowerShell -Scope CurrentUser"
        }

        Write-Step "Installing module 'PnP.PowerShell'..."
        Install-Module -Name 'PnP.PowerShell' -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
        Write-Ok "Module 'PnP.PowerShell' installed."
    }

    Import-Module -Name 'PnP.PowerShell' -ErrorAction Stop
}

function Wait-PnPPageAvailable {
    <#
    .SYNOPSIS
        Waits for a SharePoint page to become available after a change.

    .DESCRIPTION
        Retries Get-PnPPage because a restored or newly created page may not be
        immediately visible through every SharePoint endpoint.

    .PARAMETER Name
        Page file name to retrieve.

    .PARAMETER Connection
        Active PnP.PowerShell connection.

    .PARAMETER Attempts
        Maximum number of retrieval attempts.

    .PARAMETER DelaySeconds
        Delay between retrieval attempts.

    .EXAMPLE
        Wait-PnPPageAvailable -Name 'Home.aspx' -Connection $connection
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Name,

        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [object] $Connection,

        [Parameter()]
        [ValidateRange(1, 20)]
        [int] $Attempts = 5,

        [Parameter()]
        [ValidateRange(1, 30)]
        [int] $DelaySeconds = 2
    )

    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $page = Get-PnPPage -Identity $Name -Connection $Connection -ErrorAction SilentlyContinue
        if ($null -ne $page) {
            return $page
        }

        if ($attempt -lt $Attempts) {
            Write-Verbose "[$($MyInvocation.MyCommand)] Page '$Name' is not available yet. Attempt $attempt of $Attempts."
            Start-Sleep -Seconds $DelaySeconds
        }
    }

    throw "SharePoint completed the operation, but '$Name' was not available after $Attempts attempts."
}

function Assert-PnPRepairPermission {
    <#
    .SYNOPSIS
        Checks whether the connection can perform the SharePoint repair.

    .DESCRIPTION
        Uses PnP.PowerShell permission metadata when available to verify that the
        access token contains the delegated SharePoint permission needed by the
        most privileged command in this script. Site-level user permissions are
        checked later by the actual SharePoint request.

    .PARAMETER Connection
        Active PnP.PowerShell connection.

    .PARAMETER ApplicationClientId
        Application (client) ID used for the connection.

    .EXAMPLE
        Assert-PnPRepairPermission -Connection $connection -ApplicationClientId $ClientId
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNull()]
        [object] $Connection,

        [Parameter(Mandatory)]
        [ValidatePattern('^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')]
        [string] $ApplicationClientId
    )

    if (-not (Get-Command -Name 'Test-PnPConnectionPermission' -ErrorAction SilentlyContinue)) {
        Write-Verbose "[$($MyInvocation.MyCommand)] This PnP.PowerShell version cannot test token permissions. Continuing with a live SharePoint request."
        return
    }

    $permissionResult = Test-PnPConnectionPermission `
        -CommandName 'Set-PnPHomePage' `
        -Connection $Connection `
        -ErrorAction SilentlyContinue

    if ($permissionResult -eq $false) {
        throw @"
Sign-in succeeded, but the access token does not contain the delegated SharePoint permission required to repair a welcome page.

Application (client) ID: $ApplicationClientId
Required app permission: SharePoint > Delegated permissions > AllSites.Manage

In the Microsoft Entra admin center:
1. Open App registrations and select the app using the Application (client) ID above.
2. Open API permissions, then add SharePoint / Delegated / AllSites.Manage.
3. Select Grant admin consent for the organization.
4. Run this script again and sign in.

AllSites.Manage is the least privileged tenant-wide delegated scope reported by
PnP.PowerShell for Set-PnPHomePage. Do not create or enter a client secret.
"@
    }

    if ($permissionResult -eq $true) {
        Write-Ok 'The connection contains the required delegated SharePoint permission.'
    }
    else {
        Write-WarnMessage 'PnP.PowerShell could not determine the token permissions; continuing with a live site check.'
    }
}

# ═════════════════════════════════════════════════════════════════════════════

try {
    Show-Banner

    # ─── Input ───────────────────────────────────────────────────────────────

    $SiteUrl = Read-SharePointSiteUrl -Value $SiteUrl
    $ClientId = Read-ClientId -Value $ClientId
    $HomePageName = Get-NormalizedPageName -Value $HomePageName
    $pageRelativeUrl = "SitePages/$HomePageName"
    $pageCreationName = [System.IO.Path]::GetFileNameWithoutExtension($HomePageName)

    # ─── Module and Authentication ──────────────────────────────────────────

    Write-Step 'Checking required module...'
    Import-RequiredModule -InstallWithoutPrompt:$Force
    Write-Ok "Module 'PnP.PowerShell' is ready."

    Write-Host ''
    Write-Step "Connecting to $SiteUrl..."
    $connectionParameters = @{
        Url              = $SiteUrl
        Interactive      = $true
        ClientId         = $ClientId
        ReturnConnection = $true
        ErrorAction      = 'Stop'
    }
    $connection = Connect-PnPOnline @connectionParameters
    Write-Ok 'Connected successfully.'
    Assert-PnPRepairPermission -Connection $connection -ApplicationClientId $ClientId

    # ─── Assessment ─────────────────────────────────────────────────────────

    Write-Host ''
    Write-Step 'Assessing the current welcome page...'
    try {
        $web = Get-PnPWeb -Includes WelcomePage, ServerRelativeUrl, Title -Connection $connection -ErrorAction Stop
    }
    catch [System.UnauthorizedAccessException] {
        throw @"
Sign-in and the app permission check succeeded, but SharePoint denied access to this site:
$SiteUrl

Delegated authentication uses the intersection of:
- permissions allowed by the Entra app registration; and
- permissions held by the user who signed in.

Ask a site owner or SharePoint administrator to give the signed-in user Design or
Full Control permission on this site, then run the script again. PnP.PowerShell
reports Design as the minimum site role for Set-PnPHomePage.

Original SharePoint error: $($_.Exception.Message)
"@
    }
    catch {
        if ($_.Exception.Message -match 'unauthorized|access.+denied|403') {
            throw @"
SharePoint denied access to this site after sign-in:
$SiteUrl

Verify both requirements:
1. Entra app $ClientId has SharePoint delegated AllSites.Manage with admin consent.
2. The signed-in user has Design or Full Control permission on this SharePoint site.

Do not add a client secret; this script uses delegated interactive authentication.

Original SharePoint error: $($_.Exception.Message)
"@
        }
        throw
    }
    $page = Get-PnPPage -Identity $HomePageName -Connection $connection -ErrorAction SilentlyContinue

    Write-Info "Site title           : $($web.Title)"
    Write-Info "Current welcome page : $($web.WelcomePage)"
    Write-Info "Requested page       : $pageRelativeUrl"

    $plannedPageAction = if ($null -ne $page) { 'Reuse the existing page' } else { 'Restore the page or create a new blank page' }
    $currentWelcomePage = ([string] $web.WelcomePage).TrimStart('/')
    $welcomePageNeedsUpdate = $currentWelcomePage -ine $pageRelativeUrl

    Write-Host ''
    Write-Host '  ── Planned repair ──────────────────────────────────────────────' -ForegroundColor Cyan
    Write-Info "Page action          : $plannedPageAction"
    Write-Info "Welcome page action  : $(if ($welcomePageNeedsUpdate) { "Assign $pageRelativeUrl" } else { 'No change required' })"

    if (-not $Force -and -not $WhatIfPreference) {
        Write-Host ''
        if (-not (Read-YesNo -Prompt 'Apply this repair now?' -DefaultYes $true)) {
            Write-WarnMessage 'Repair cancelled. No changes were made.'
            return
        }
    }

    # ─── Restore or Create Page ─────────────────────────────────────────────

    $pageAction = 'Existing'
    if ($null -eq $page) {
        Write-Host ''
        Write-Step "Looking for the exact page '$HomePageName' in the recycle bin..."
        $deletedPage = Get-PnPRecycleBinItem -Connection $connection -ErrorAction Stop |
            Where-Object {
                $_.LeafName -ieq $HomePageName -and
                ($_.DirName -replace '\\', '/') -match '/SitePages/?$'
            } |
            Sort-Object -Property DeletedDate -Descending |
            Select-Object -First 1

        if ($null -ne $deletedPage) {
            Write-Info "Found '$($deletedPage.LeafName)', deleted on $($deletedPage.DeletedDate)."
            $pageAction = 'Would restore'
            if ($PSCmdlet.ShouldProcess("$SiteUrl/$pageRelativeUrl", 'Restore page from the SharePoint recycle bin')) {
                Restore-PnPRecycleBinItem -Identity $deletedPage.Id -Force -Connection $connection -ErrorAction Stop
                Write-Ok 'Page restored from the recycle bin.'
                $pageAction = 'Restored'
            }
            elseif (-not $WhatIfPreference) {
                Write-WarnMessage 'Page restoration was not approved. No further changes were made.'
                return
            }
        }
        else {
            Write-Info "The exact page was not found in the recycle bin."
            $pageAction = 'Would create'
            if ($PSCmdlet.ShouldProcess("$SiteUrl/$pageRelativeUrl", 'Create and publish a new blank modern home page')) {
                $addPageParameters = @{
                    Name        = $pageCreationName
                    LayoutType  = 'Home'
                    Publish     = $true
                    Connection  = $connection
                    ErrorAction = 'Stop'
                }
                Add-PnPPage @addPageParameters | Out-Null
                Write-Ok "Created and published '$HomePageName'."
                $pageAction = 'Created'
            }
            elseif (-not $WhatIfPreference) {
                Write-WarnMessage 'Page creation was not approved. No further changes were made.'
                return
            }
        }

        if (-not $WhatIfPreference) {
            $page = Wait-PnPPageAvailable -Name $HomePageName -Connection $connection
        }
    }
    else {
        Write-Ok "'$HomePageName' already exists."
    }

    # ─── Assign and Verify Welcome Page ─────────────────────────────────────

    $homePageChanged = $false
    if ($welcomePageNeedsUpdate) {
        Write-Host ''
        if ($PSCmdlet.ShouldProcess($SiteUrl, "Set the welcome page to '$pageRelativeUrl'")) {
            Set-PnPHomePage -RootFolderRelativeUrl $pageRelativeUrl -Connection $connection -ErrorAction Stop
            Write-Ok "Welcome page updated to '$pageRelativeUrl'."
            $homePageChanged = $true
        }
    }
    else {
        Write-Ok "The welcome page already points to '$pageRelativeUrl'."
    }

    if (-not $WhatIfPreference) {
        Write-Host ''
        Write-Step 'Verifying the repair...'
        $updatedWeb = Get-PnPWeb -Includes WelcomePage -Connection $connection -ErrorAction Stop
        if (([string] $updatedWeb.WelcomePage).TrimStart('/') -ine $pageRelativeUrl) {
            throw "Verification failed. SharePoint reports '$($updatedWeb.WelcomePage)' instead of '$pageRelativeUrl'."
        }
        Write-Ok "Verified welcome page: $($updatedWeb.WelcomePage)"
    }

    Write-Host ''
    [PSCustomObject]@{
        SiteUrl             = $SiteUrl
        SiteTitle           = $web.Title
        PreviousWelcomePage = $web.WelcomePage
        RequestedPage       = $pageRelativeUrl
        PageAction          = $pageAction
        HomePageChanged     = $homePageChanged
        Success             = $true
    }
}
catch {
    Write-Error "Repair failed: $($_.Exception.Message)"
    throw
}
