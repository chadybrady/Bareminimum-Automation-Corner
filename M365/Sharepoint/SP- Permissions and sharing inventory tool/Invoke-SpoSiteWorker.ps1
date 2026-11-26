#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'PnP.PowerShell'; ModuleVersion = '3.2.0' }

[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $SiteName,
    [Parameter(Mandatory)] [ValidatePattern('^https://')] [string] $SiteUrl,
    [Parameter(Mandatory)] [ValidateRange(1, 999999)] [int] $SiteIndex,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Tenant,
    [Parameter(Mandatory)] [ValidatePattern('^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')] [string] $ClientId,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CertificateEnvironmentVariable,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CertificatePasswordEnvironmentVariable,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $StagingPath,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $StatusPath,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $SummaryPath,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $RunPath,
    [Parameter(Mandatory)] [ValidateSet('Csv', 'Xlsx', 'Both')] [string] $OutputFormat,
    [Parameter(Mandatory)] [ValidateRange(100, 5000)] [int] $PageSize,
    [Parameter(Mandatory)] [ValidateRange(0, 10)] [int] $RetryCount,
    [Parameter(Mandatory)] [ValidateRange(1, 3600)] [int] $RetryDelaySeconds,
    [Parameter(Mandatory)] [ValidateRange(25, 5000)] [int] $MinimumPageSize,
    [Parameter(Mandatory)] [ValidateRange(0, 8)] [int] $PermissionWorkers,
    [Parameter(Mandatory)] [ValidateRange(1, 100)] [int] $PermissionBatchSize,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $PermissionWorkerPath,
    [Parameter(Mandatory)] [bool] $IncludeSubsites,
    [Parameter(Mandatory)] [bool] $ScanHiddenLibraries
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Wrap everything so site-summary.json is always written even on startup failures.
try {

# $PSScriptRoot may be empty in Start-Job -FilePath on some platforms.
# Fall back to $PSCommandPath directory, then to the working directory (which is
# set to the scripts folder via Start-Job -WorkingDirectory).
$workerScriptDir = if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) {
    $PSScriptRoot
}
elseif (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) {
    [System.IO.Path]::GetDirectoryName($PSCommandPath)
}
else {
    (Get-Location).Path
}

Import-Module -Name PnP.PowerShell -MinimumVersion '3.2.0' -Force -ErrorAction Stop
Import-Module (Join-Path -Path $workerScriptDir -ChildPath 'SharePointInventoryInventory.psm1') -Force -ErrorAction Stop
# Note: Initialize-InventoryCsomLoadHelper is called lazily inside Invoke-LibraryInventory,
# after a PnP connection has been established and CSOM types are guaranteed to be loaded.

function Write-SiteWorkerJsonFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [object] $Value
    )

    [System.IO.File]::WriteAllText($Path, ($Value | ConvertTo-Json -Depth 8), [System.Text.UTF8Encoding]::new($false))
}

function Write-SiteWorkerStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [int64] $Files,
        [Parameter(Mandatory)] [int64] $Scopes,
        [Parameter(Mandatory)] [int64] $PermissionRows,
        [Parameter(Mandatory)] [string] $Phase,
        [Parameter()] [AllowNull()] [string] $WebUrl,
        [Parameter()] [AllowNull()] [string] $ErrorMessage
    )

    $status = [ordered] @{
        SiteName        = $SiteName
        SiteUrl         = $SiteUrl
        SiteIndex       = $SiteIndex
        ProcessId       = $PID
        CurrentSite     = $SiteName
        WebUrl          = $WebUrl
        Phase           = $Phase
        Files           = $Files
        Scopes          = $Scopes
        PermissionRows  = $PermissionRows
        TimestampUtc    = (Get-Date).ToUniversalTime().ToString('o')
        Error           = $ErrorMessage
    }
    Write-SiteWorkerJsonFile -Path $StatusPath -Value $status
}

$startedAt = Get-Date
$site = [pscustomobject] [ordered] @{
    SiteName = $SiteName
    SiteUrl  = $SiteUrl
}
$siteReportFolderName = Get-SafeInventorySiteFolderName -SiteIndex $SiteIndex -SiteName $SiteName
$certificateBase64 = [Environment]::GetEnvironmentVariable($CertificateEnvironmentVariable, 'Process')
if ([string]::IsNullOrWhiteSpace($certificateBase64)) {
    throw "Environment variable '$CertificateEnvironmentVariable' is missing or empty in site worker for '$SiteName'."
}
$certificatePasswordValue = [Environment]::GetEnvironmentVariable($CertificatePasswordEnvironmentVariable, 'Process')
$certificatePassword = if ([string]::IsNullOrWhiteSpace($certificatePasswordValue)) {
    $null
}
else {
    ConvertTo-SecureString -String $certificatePasswordValue -AsPlainText -Force
}
Remove-Variable -Name certificatePasswordValue -ErrorAction SilentlyContinue

$fileJournalPaths = [System.Collections.Generic.List[string]]::new()
$permissionJournalPaths = [System.Collections.Generic.List[string]]::new()
$scopeJournalPaths = [System.Collections.Generic.List[string]]::new()
$failures = [System.Collections.Generic.List[object]]::new()
$librarySummaries = [System.Collections.Generic.List[object]]::new()
$totalFiles = 0
$totalPermissionRows = 0
$totalPermissionScopes = 0
$totalRetryEvents = 0
$totalPermissionBatches = 0
$totalPermissionWorkerRetries = 0
$totalPermissionThrottleEvents = 0
$totalPermissionFallbackScopes = 0
$totalPermissionDurationSeconds = 0.0
$totalMetadataRequests = 0
$totalMetadataItemsProcessed = 0
$totalMetadataDurationSeconds = 0.0
$totalCsvExportSeconds = 0.0
$success = $true

$progressState = @{
    Enabled                = $false
    RunStartedAt           = $startedAt
    SiteIndex              = 1
    SiteCount              = 1
    SiteName               = $SiteName
    WebUrl                 = $SiteUrl
    LibraryIndex           = 0
    LibraryCount           = 0
    LibraryTitle           = ''
    LibraryItemCount       = 0
    ItemsFetched           = 0
    ItemsProcessed         = 0
    Attempt                = 0
    MaxAttempts            = $RetryCount + 1
    CurrentPageSize        = $PageSize
    Phase                  = 'Förbereder'
    TotalFiles             = 0
    TotalScopes            = 0
    TotalPermissions       = 0
    LastProgressAt         = $null
    LastStatusWriteAt      = $null
    StatusPath             = $StatusPath
    LibraryRetryEvents     = 0
    MetadataActive         = $false
    MetadataStartedAt      = $null
    MetadataRequests       = 0
    MetadataItemsPerSecond = 0.0
    MetadataEtaSeconds     = 0.0
    LastMetadataPageSeconds = 0.0
    MetadataDurationSeconds = 0.0
}

Write-SiteWorkerStatus -Files 0 -Scopes 0 -PermissionRows 0 -Phase 'Identifierar webbar' -WebUrl $SiteUrl

try {
    Write-Verbose "[$($MyInvocation.MyCommand)] Discovering webs for '$SiteName'."
    Write-SiteWorkerStatus -Files 0 -Scopes 0 -PermissionRows 0 -Phase 'Ansluter till SharePoint' -WebUrl $SiteUrl
    $rootConnectionParameters = @{
        Url                      = $SiteUrl
        ClientId                 = $ClientId
        Tenant                   = $Tenant
        CertificateBase64Encoded = $certificateBase64
        ReturnConnection         = $true
    }
    if ($null -ne $certificatePassword) {
        $rootConnectionParameters.CertificatePassword = $certificatePassword
    }
    $rootConnection = Connect-PnPOnline @rootConnectionParameters -Verbose:$false
    Write-SiteWorkerStatus -Files 0 -Scopes 0 -PermissionRows 0 -Phase 'Hämtar webbstruktur' -WebUrl $SiteUrl
    try {
        $rootWeb = Get-PnPWeb -Includes Url, ServerRelativeUrl -Connection $rootConnection -Verbose:$false
        $webs = [System.Collections.Generic.List[object]]::new()
        [void] $webs.Add([pscustomobject] @{ Url = $rootWeb.Url; ServerRelativeUrl = $rootWeb.ServerRelativeUrl })
        if ($IncludeSubsites) {
            Get-PnPSubWeb -Recurse -Includes Url, ServerRelativeUrl -Connection $rootConnection -Verbose:$false |
                ForEach-Object { [void] $webs.Add([pscustomobject] @{ Url = $_.Url; ServerRelativeUrl = $_.ServerRelativeUrl }) }
        }
    }
    finally {
        $rootConnection = $null
    }

    $orderedWebs = $webs | Sort-Object { $_.ServerRelativeUrl.Length }
    Write-SiteWorkerStatus -Files $totalFiles -Scopes $totalPermissionScopes -PermissionRows $totalPermissionRows -Phase ("Inventerar {0} webb(ar)" -f $orderedWebs.Count) -WebUrl $SiteUrl
    $knownWebScopes = [System.Collections.Generic.List[psobject]]::new()
    foreach ($webIndex in 0..($orderedWebs.Count - 1)) {
        $webToScan = $orderedWebs[$webIndex]
        $inheritedWebScope = $null
        foreach ($knownScope in $knownWebScopes | Sort-Object { $_.Path.Length } -Descending) {
            $isSameWeb = $webToScan.ServerRelativeUrl.Equals($knownScope.Path, [System.StringComparison]::OrdinalIgnoreCase)
            $isChildWeb = $webToScan.ServerRelativeUrl.StartsWith(($knownScope.Path.TrimEnd('/') + '/'), [System.StringComparison]::OrdinalIgnoreCase)
            if ($isSameWeb -or $isChildWeb) {
                $inheritedWebScope = $knownScope
                break
            }
        }

        $progressState.WebUrl = $webToScan.Url
        $progressState.Phase = "Inventerar webb $($webIndex + 1)/$($orderedWebs.Count)"
        Write-SiteWorkerStatus -Files $totalFiles -Scopes $totalPermissionScopes -PermissionRows $totalPermissionRows -Phase $progressState.Phase -WebUrl $webToScan.Url

        try {
            $isConfiguredRootWeb = $webToScan.Url.TrimEnd('/').Equals($SiteUrl.TrimEnd('/'), [System.StringComparison]::OrdinalIgnoreCase)
            $webSummary = Invoke-WebInventory -Site $site -WebUrl $webToScan.Url -InheritedWebScope $inheritedWebScope -IsConfiguredRootWeb $isConfiguredRootWeb -TenantName $Tenant -AppClientId $ClientId -CertificateBase64 $certificateBase64 -CertificatePassword $certificatePassword -CertificateEnvironmentVariableName $CertificateEnvironmentVariable -CertificatePasswordEnvironmentVariableName $CertificatePasswordEnvironmentVariable -InventoryPageSize $PageSize -MaximumRetryCount $RetryCount -BaseRetryDelaySeconds $RetryDelaySeconds -InventoryMinimumPageSize $MinimumPageSize -PermissionWorkerCount $PermissionWorkers -PermissionBatchSize $PermissionBatchSize -PermissionWorkerPath $PermissionWorkerPath -ScanHiddenLibraries $ScanHiddenLibraries -ProgressState $progressState -StagingPath $StagingPath -FileJournalPaths $fileJournalPaths -PermissionJournalPaths $permissionJournalPaths -ScopeJournalPaths $scopeJournalPaths -FailureRows $failures
        }
        catch {
            [void] $failures.Add((New-InventoryFailure -SiteName $SiteName -SiteUrl $SiteUrl -WebUrl $webToScan.Url -LibraryTitle $null -Operation 'InventoryWeb' -Target $webToScan.Url -RetryAttempts 0 -PageSize $null -ErrorMessage $_.Exception.Message))
            Write-Warning "[$($MyInvocation.MyCommand)] Could not inventory web '$($webToScan.Url)': $($_.Exception.Message)"
            Write-SiteWorkerStatus -Files $totalFiles -Scopes $totalPermissionScopes -PermissionRows $totalPermissionRows -Phase 'Webbfel' -WebUrl $webToScan.Url -ErrorMessage $_.Exception.Message
            continue
        }

        if ($null -ne $webSummary.EffectiveWebScope) {
            [void] $knownWebScopes.Add($webSummary.EffectiveWebScope)
        }
        $totalRetryEvents += $webSummary.RetryEvents
        $totalPermissionBatches += $webSummary.PermissionBatches
        $totalPermissionWorkerRetries += $webSummary.PermissionWorkerRetries
        $totalPermissionThrottleEvents += $webSummary.PermissionThrottleEvents
        $totalPermissionFallbackScopes += $webSummary.PermissionFallbackScopes
        $totalPermissionDurationSeconds += $webSummary.PermissionDurationSeconds
        $totalMetadataRequests += $webSummary.MetadataRequests
        $totalMetadataItemsProcessed += $webSummary.MetadataItemsProcessed
        $totalMetadataDurationSeconds += $webSummary.MetadataDurationSeconds
        $totalFiles += $webSummary.Files
        $totalPermissionRows += $webSummary.PermissionRows
        $totalPermissionScopes += $webSummary.PermissionScopes
        # Keep progressState totals current so Update-InventoryDashboard writes accurate live counts.
        $progressState.TotalFiles       = $totalFiles
        $progressState.TotalScopes      = $totalPermissionScopes
        $progressState.TotalPermissions = $totalPermissionRows
        foreach ($libraryResult in $webSummary.LibrariesDetail) {
            [void] $librarySummaries.Add([pscustomobject] [ordered] @{
                SiteName                  = $SiteName
                SiteUrl                   = $SiteUrl
                WebUrl                    = $webSummary.WebUrl
                LibraryTitle              = $libraryResult.LibraryTitle
                LibraryUrl                = $libraryResult.LibraryUrl
                Success                   = $libraryResult.Success
                Files                     = $libraryResult.Files
                PermissionRows            = $libraryResult.PermissionRows
                PermissionScopes          = $libraryResult.PermissionScopes
                Failures                  = $libraryResult.Failures
                RetryEvents               = $libraryResult.RetryEvents
                InitialPageSize           = $libraryResult.InitialPageSize
                FinalPageSize             = $libraryResult.FinalPageSize
                MetadataRequests          = $libraryResult.MetadataRequests
                MetadataDurationSeconds   = $libraryResult.MetadataDurationSeconds
                MetadataItemsPerSecond    = $libraryResult.MetadataItemsPerSecond
                PermissionWorkers         = $libraryResult.PermissionWorkers
                PermissionBatches         = $libraryResult.PermissionBatches
                PermissionWorkerRetries   = $libraryResult.PermissionWorkerRetries
                PermissionThrottleEvents  = $libraryResult.PermissionThrottleEvents
                PermissionFallbackScopes  = $libraryResult.PermissionFallbackScopes
                PermissionDurationSeconds = $libraryResult.PermissionDurationSeconds
                DurationSeconds           = $libraryResult.DurationSeconds
            })
        }
        $progressState.TotalFiles = $totalFiles
        Write-SiteWorkerStatus -Files $totalFiles -Scopes $totalPermissionScopes -PermissionRows $totalPermissionRows -Phase ("Klar med webb $($webIndex + 1)/$($orderedWebs.Count)") -WebUrl $webToScan.Url
    }
}
catch {
    $success = $false
    [void] $failures.Add((New-InventoryFailure -SiteName $SiteName -SiteUrl $SiteUrl -WebUrl $null -LibraryTitle $null -Operation 'InventorySite' -Target $SiteUrl -RetryAttempts 0 -PageSize $null -ErrorMessage $_.Exception.Message))
    Write-Warning "[$($MyInvocation.MyCommand)] Could not inventory site '$SiteName': $($_.Exception.Message)"
    Write-SiteWorkerStatus -Files $totalFiles -Scopes $totalPermissionScopes -PermissionRows $totalPermissionRows -Phase 'Misslyckades' -WebUrl $SiteUrl -ErrorMessage $_.Exception.Message
}
finally {
    if ($OutputFormat -in @('Csv', 'Both')) {
        $siteCsvStarted = Get-Date
        try {
            $null = Export-SiteInventoryCsv -RunPath $RunPath -SiteFolderName $siteReportFolderName -FileJournalPaths @($fileJournalPaths) -PermissionJournalPaths @($permissionJournalPaths) -ScopeJournalPaths @($scopeJournalPaths)
            $totalCsvExportSeconds += ((Get-Date) - $siteCsvStarted).TotalSeconds
        }
        catch {
            $success = $false
            [void] $failures.Add((New-InventoryFailure -SiteName $SiteName -SiteUrl $SiteUrl -WebUrl $null -LibraryTitle $null -Operation 'ExportSiteCsv' -Target $siteReportFolderName -RetryAttempts 0 -PageSize $null -ErrorMessage $_.Exception.Message))
            Write-Warning "[$($MyInvocation.MyCommand)] Could not export CSV for '$SiteName': $($_.Exception.Message)"
        }
    }

    $completedAt = Get-Date
    $summary = [pscustomobject] [ordered] @{
        SiteName                  = $SiteName
        SiteUrl                   = $SiteUrl
        ReportFolder              = $siteReportFolderName
        Success                   = ($success -and $failures.Count -eq 0)
        FileJournalPaths          = @($fileJournalPaths)
        PermissionJournalPaths    = @($permissionJournalPaths)
        ScopeJournalPaths         = @($scopeJournalPaths)
        Failures                  = @($failures)
        LibrarySummaries          = @($librarySummaries)
        Files                     = $totalFiles
        PermissionRows            = $totalPermissionRows
        PermissionScopes          = $totalPermissionScopes
        FailureCount              = $failures.Count
        RetryEvents               = $totalRetryEvents
        PermissionBatches         = $totalPermissionBatches
        PermissionWorkerRetries   = $totalPermissionWorkerRetries
        PermissionThrottleEvents  = $totalPermissionThrottleEvents
        PermissionFallbackScopes  = $totalPermissionFallbackScopes
        PermissionDurationSeconds = [math]::Round($totalPermissionDurationSeconds, 2)
        MetadataRequests          = $totalMetadataRequests
        MetadataItemsProcessed    = $totalMetadataItemsProcessed
        MetadataDurationSeconds   = [math]::Round($totalMetadataDurationSeconds, 2)
        CsvExportDurationSeconds  = [math]::Round($totalCsvExportSeconds, 2)
        StartedUtc                = $startedAt.ToUniversalTime().ToString('o')
        CompletedUtc              = $completedAt.ToUniversalTime().ToString('o')
        DurationSeconds           = [math]::Round(($completedAt - $startedAt).TotalSeconds, 2)
    }
    Write-SiteWorkerJsonFile -Path $SummaryPath -Value $summary
    $completionPhase = if ($summary.Success) { 'Klar' } else { 'Klar med fel' }
    Write-SiteWorkerStatus -Files $totalFiles -Scopes $totalPermissionScopes -PermissionRows $totalPermissionRows -Phase $completionPhase -WebUrl $SiteUrl
}

}
catch {
    # Outer catch: handles failures during module import, CSOM initialisation, or any other
    # pre-startup error that prevented the inner try/finally from writing the summary file.
    try {
        $errorMessage = $_.Exception.Message
        $minimalSummary = [ordered] @{
            SiteName               = $SiteName
            SiteUrl                = $SiteUrl
            ReportFolder           = $null
            Success                = $false
            FileJournalPaths       = @()
            PermissionJournalPaths = @()
            ScopeJournalPaths      = @()
            Failures               = @([ordered] @{
                TimestampUtc  = (Get-Date).ToUniversalTime().ToString('o')
                SiteName      = $SiteName
                SiteUrl       = $SiteUrl
                WebUrl        = $null
                LibraryTitle  = $null
                Operation     = 'SiteWorkerStartup'
                Target        = $SiteUrl
                RetryAttempts = $null
                PageSize      = $null
                Error         = $errorMessage
            })
            LibrarySummaries          = @()
            Files                     = 0
            PermissionRows            = 0
            PermissionScopes          = 0
            FailureCount              = 1
            RetryEvents               = 0
            PermissionBatches         = 0
            PermissionWorkerRetries   = 0
            PermissionThrottleEvents  = 0
            PermissionFallbackScopes  = 0
            PermissionDurationSeconds = 0.0
            MetadataRequests          = 0
            MetadataItemsProcessed    = 0
            MetadataDurationSeconds   = 0.0
            CsvExportDurationSeconds  = 0.0
            StartedUtc                = (Get-Date).ToUniversalTime().ToString('o')
            CompletedUtc              = (Get-Date).ToUniversalTime().ToString('o')
            DurationSeconds           = 0.0
        }
        [System.IO.File]::WriteAllText(
            $SummaryPath,
            ($minimalSummary | ConvertTo-Json -Depth 8),
            [System.Text.UTF8Encoding]::new($false)
        )
    }
    catch {
        # Best-effort; if even the fallback write fails, swallow the error.
    }
    Write-Error "[$($MyInvocation.MyCommand)] Site worker for '$SiteName' failed during startup: $($_.Exception.Message)"
    throw
}
