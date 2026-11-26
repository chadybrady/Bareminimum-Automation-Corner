#Requires -Version 7.4

<#
.SYNOPSIS
    Installerar PnP.PowerShell för SharePoint-inventeringen.

.DESCRIPTION
    Kontrollerar om PnP.PowerShell redan finns tillgängligt för den aktuella
    användaren. Om modulen saknas installeras den från PowerShell Gallery i
    CurrentUser-scope, vilket inte kräver administratörsrättigheter. Med
    -ForceInstall installeras den nyaste tillgängliga versionen som uppfyller
    -MinimumPnPVersion även när en kompatibel version redan finns.

    Skriptet ändrar endast den lokala PowerShell-modulcachen. Det ansluter inte
    till SharePoint och hanterar inga autentiseringshemligheter.

.PARAMETER ForceInstall
    Installerar eller uppdaterar PnP.PowerShell även om en kompatibel version
    redan finns.

.PARAMETER MinimumPnPVersion
    Lägsta PnP.PowerShell-version som inventeringsskriptet stöder.

.EXAMPLE
    ./Install-Dependencies.ps1 -Verbose

    Accepterar en installerad PnP.PowerShell-version från 3.2.0 och uppåt, eller
    installerar en kompatibel version för den aktuella användaren.

.EXAMPLE
    ./Install-Dependencies.ps1 -WhatIf

    Visar om en installation skulle behövas utan att ändra den lokala datorn.

.NOTES
    Requires: PowerShell 7.4+ och nätverksåtkomst till PowerShell Gallery.
    Idempotent: Ja. En befintlig modul lämnas orörd om -ForceInstall inte anges.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
param(
    [Parameter()]
    [switch] $ForceInstall,

    [Parameter()]
    [Alias('PnPVersion')]
    [ValidatePattern('^\d+\.\d+\.\d+(?:\.\d+)?$')]
    [string] $MinimumPnPVersion = '3.2.0'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    # PowerShellGet creates compatibility aliases when it autoloads. Temporarily
    # suppress WhatIf while importing it so a dependency dry-run stays readable;
    # the actual Install-Module call still honours the caller's -WhatIf choice.
    $callerWhatIfPreference = $WhatIfPreference
    if ($callerWhatIfPreference) {
        $WhatIfPreference = $false
    }
    try {
        Import-Module -Name PowerShellGet -ErrorAction Stop
    }
    finally {
        $WhatIfPreference = $callerWhatIfPreference
    }

    $moduleName = 'PnP.PowerShell'
    $minimumVersion = [version] $MinimumPnPVersion
    $installedModule = Get-Module -ListAvailable -Name $moduleName |
        Where-Object Version -ge $minimumVersion |
        Sort-Object -Property Version -Descending |
        Select-Object -First 1

    if ($null -ne $installedModule -and -not $ForceInstall) {
        Write-Verbose "[$($MyInvocation.MyCommand)] '$moduleName' version $($installedModule.Version) is already available."
        [pscustomobject] [ordered] @{
            Module  = $moduleName
            Version = $installedModule.Version.ToString()
            Status  = 'AlreadyInstalled'
            Scope   = 'CurrentUserOrAllUsers'
        }
        return
    }

    $repository = Get-PSRepository -Name 'PSGallery' -ErrorAction Stop
    if ($repository.InstallationPolicy -ne 'Trusted') {
        Write-Verbose "[$($MyInvocation.MyCommand)] PSGallery is '$($repository.InstallationPolicy)'; Install-Module may ask for confirmation."
    }

    $action = if ($null -ne $installedModule) { 'install or update' } else { 'install' }
    if ($PSCmdlet.ShouldProcess("$moduleName from PSGallery for CurrentUser", $action)) {
        Write-Verbose "[$($MyInvocation.MyCommand)] Installing '$moduleName' in CurrentUser scope."
        Install-Module -Name $moduleName -MinimumVersion $MinimumPnPVersion -Repository PSGallery -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
    }

    $resultModule = Get-Module -ListAvailable -Name $moduleName |
        Where-Object Version -ge $minimumVersion |
        Sort-Object -Property Version -Descending |
        Select-Object -First 1

    if ($null -eq $resultModule -and -not $WhatIfPreference) {
        throw "'$moduleName' version '$MinimumPnPVersion' or newer was not available after installation."
    }

    [pscustomobject] [ordered] @{
        Module  = $moduleName
        Version = if ($null -ne $resultModule) { $resultModule.Version.ToString() } else { $null }
        Status  = if ($WhatIfPreference) { 'Planned' } else { 'InstalledOrUpdated' }
        Scope   = 'CurrentUser'
    }
}
catch {
    Write-Error "[$($MyInvocation.MyCommand)] Could not install PnP.PowerShell: $($_.Exception.Message)"
    throw
}
