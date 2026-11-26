#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'PnP.PowerShell'; ModuleVersion = '3.2.0' }

<#
.SYNOPSIS
    Inventerar filer och tilldelade SharePoint-behörigheter från flera sajter.

.DESCRIPTION
    Läser aktiverade sajter från en CSV-fil och ansluter skrivskyddat till varje
    SharePoint-sajt med PnP.PowerShell. Alla dokumentbibliotek, inklusive dolda
    bibliotek, inventeras som standard. Rapporten innehåller aktuell filversion,
    inte versionshistorik eller papperskorgsinnehåll.

    En tidsstämplad sharepoint-inventory-mapp skapas under OutputPath. Standardformatet
    är Power BI-optimerade CSV-filer per sajt; en samlad XLSX-arbetsbok kan
    väljas separat. Skriptet gör inga ändringar i SharePoint. Certifikatets
    Base64-värde läses enbart från en miljövariabel.

.PARAMETER SitesCsvPath
    CSV med kolumnerna SiteName, SiteUrl och Enabled.

.PARAMETER Tenant
    Entra-tenant, exempelvis contoso.onmicrosoft.com.

.PARAMETER ClientId
    Klient-id för Entra-appregistreringen som har SharePoint-läsbehörighet.

.PARAMETER CertificateEnvironmentVariable
    Namnet på miljövariabeln som innehåller Base64-kodat PFX-certifikat.

.PARAMETER CertificatePasswordEnvironmentVariable
    Valfritt namn på miljövariabeln med PFX-lösenord. Utelämnas lösenordet när
    certifikatet saknar lösenord.

.PARAMETER OutputPath
    Baskatalog för rapportmappar. En ny sharepoint-inventory-<timestamp>-mapp skapas vid
    varje körning.

.PARAMETER OutputFormat
    Rapportformat. Csv skapar Power BI-optimerade CSV-filer per sajt, Xlsx
    skapar den samlade arbetsboken och Both skapar båda. Standard är Csv.

.PARAMETER PageSize
    Initialt antal listelement per SharePoint-sida vid filinventering. Standard
    är 2 000; värdet minskas automatiskt vid temporära fel.

.PARAMETER RetryCount
    Antal återförsök efter timeout eller tillfälliga SharePoint-fel.

.PARAMETER RetryDelaySeconds
    Grundfördröjning i sekunder före ett återförsök. Fördröjningen fördubblas per
    försök.

.PARAMETER MinimumPageSize
    Minsta sidstorlek efter timeout. Sista tillåtna återförsöket använder detta
    värde; med standardinställningar blir följden 2 000, 1 000, 500 och 100.

.PARAMETER PermissionWorkers
    Antal separata lokala pwsh-processer för unika fil- och mappbehörigheter.
    Standard är 4. Värdet 0 läser behörigheterna seriellt i huvudprocessen.

.PARAMETER PermissionBatchSize
    Antal unika behörighetsscopes per workerbatch. Standard är 25.

.PARAMETER NoProgress
    Stänger av den uppdaterande terminaldashboarden för CI- eller loggkörningar.

.PARAMETER SiteWorkers
    Antal parallella pwsh-processer på sajtnivå. Standard är 0, vilket behåller
    seriell sajtbearbetning.

.PARAMETER IncludeSubsites
    Inventera subsajter rekursivt. Standard är true.

.PARAMETER ExcludeHiddenLibraries
    Exkludera dolda dokumentbibliotek. Standard är att inkludera dem.

.EXAMPLE
    $env:SPO_INVENTORY_CERT_BASE64 = '<certificate-from-secret-store>'
    ./Invoke-SpoInventory.ps1 -Tenant 'contoso.onmicrosoft.com' -ClientId '<app-id>' -Verbose

    Kör den aktiverade konfigurationen i sites.csv och skapar en ny rapportmapp.

.NOTES
    Requires: PowerShell 7.4+ och PnP.PowerShell 3.2.0+.
    Idempotent: Ja för SharePoint. Varje körning skapar en separat lokal rapportmapp.
#>
[CmdletBinding()]
param(
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string] $SitesCsvPath = (Join-Path -Path $PSScriptRoot -ChildPath 'sites.csv'),

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $Tenant,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [ValidatePattern('^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')]
    [string] $ClientId,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $CertificateEnvironmentVariable = 'SPO_INVENTORY_CERT_BASE64',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $CertificatePasswordEnvironmentVariable = 'SPO_INVENTORY_CERT_PASSWORD',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $OutputPath = (Join-Path -Path $PSScriptRoot -ChildPath 'reports'),

    [Parameter()]
    [ValidateSet('Csv', 'Xlsx', 'Both')]
    [string] $OutputFormat = 'Csv',

    [Parameter()]
    [ValidateRange(100, 5000)]
    [int] $PageSize = 2000,

    [Parameter()]
    [ValidateRange(0, 10)]
    [int] $RetryCount = 3,

    [Parameter()]
    [ValidateRange(1, 3600)]
    [int] $RetryDelaySeconds = 5,

    [Parameter()]
    [ValidateRange(25, 5000)]
    [int] $MinimumPageSize = 100,

    [Parameter()]
    [ValidateRange(0, 8)]
    [int] $PermissionWorkers = 4,

    [Parameter()]
    [ValidateRange(1, 100)]
    [int] $PermissionBatchSize = 25,

    [Parameter()]
    [bool] $IncludeSubsites = $true,

    [Parameter()]
    [switch] $ExcludeHiddenLibraries,

    [Parameter()]
    [switch] $NoProgress,

    [Parameter()]
    [ValidateRange(0, 16)]
    [int] $SiteWorkers = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module -Name PnP.PowerShell -MinimumVersion '3.2.0' -Force -ErrorAction Stop
Import-Module (Join-Path -Path $PSScriptRoot -ChildPath 'SharePointInventoryInventory.psm1') -Force -ErrorAction Stop
Import-Module (Join-Path -Path $PSScriptRoot -ChildPath 'SharePointInventoryWorkbook.psm1') -Force -ErrorAction Stop
[void] (Initialize-InventoryCsomLoadHelper)

if ($MinimumPageSize -gt $PageSize) {
    throw 'MinimumPageSize cannot be greater than PageSize.'
}

function ConvertFrom-InventoryIsoDate {
    <#
    .SYNOPSIS
        Konverterar journalens ISO-datum till en riktig Excel-kompatibel DateTime.

    .PARAMETER Value
        ISO 8601-värdet eller null.
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [AllowNull()] [object] $Value
    )

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string] $Value)) {
        return $null
    }
    return [datetime]::Parse([string] $Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
}

function Export-InventoryObjectsCsv {
    <#
    .SYNOPSIS
        Strömmar rapportobjekt med fast schema till en UTF-8 CSV-fil.

    .PARAMETER Path
        CSV-filens målsökväg.

    .PARAMETER Rows
        Objekt som ska exporteras.

    .PARAMETER SchemaName
        Schema från Get-InventoryReportSchema.

    .EXAMPLE
        Export-InventoryObjectsCsv -Path './failures.csv' -Rows $failures -SchemaName Failures

        Skapar den globala felrapporten.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IEnumerable] $Rows,
        [Parameter(Mandatory)] [ValidateSet('Failures', 'Sites', 'Libraries')] [string] $SchemaName
    )

    $headers = @(Get-InventoryReportSchema -Name $SchemaName)
    $writer = $null
    $rowCount = 0
    try {
        $writer = [System.IO.StreamWriter]::new($Path, $false, [System.Text.UTF8Encoding]::new($true))
        Write-InventoryCsvRow -Writer $writer -Values $headers
        foreach ($row in $Rows) {
            Write-InventoryCsvRow -Writer $writer -Values @($headers | ForEach-Object { $row.$_ })
            $rowCount++
        }
    }
    finally {
        if ($null -ne $writer) { $writer.Dispose() }
    }
    return $rowCount
}

function Export-SharePointInventoryWorkbook {
    <#
    .SYNOPSIS
        Exporterar inventeringen som en enda flikindelad XLSX-arbetsbok.

    .PARAMETER Path
        Målfil för arbetsboken.

    .PARAMETER FileJournalPaths
        Tillfälliga, färdiga JSONL-journaler som skrivs till Filer_*-flikar.

    .PARAMETER PermissionJournalPaths
        JSONL-journaler med tilldelade roller.

    .PARAMETER ScopeJournalPaths
        JSONL-journaler med unika behörighetsscopes.

    .PARAMETER Failures
        Felraderna som ska skrivas till Fel.

    .PARAMETER Summary
        Körningssammanfattningen som ska skrivas till Översikt.

    .PARAMETER SiteSummaries
        Sammanfattningar per konfigurerad sajt.

    .PARAMETER LibrarySummaries
        Sammanfattningar per dokumentbibliotek.

    .PARAMETER MaximumDataRowsPerSheet
        Maximal mängd datarader per flik. Standard lämnar marginal till Excels
        absoluta radgräns och kan sänkas i regressionstester.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IEnumerable] $FileJournalPaths,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IEnumerable] $PermissionJournalPaths,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IEnumerable] $ScopeJournalPaths,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IEnumerable] $Failures,
        [Parameter(Mandatory)] [hashtable] $Summary,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IEnumerable] $SiteSummaries,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IEnumerable] $LibrarySummaries,
        [Parameter()] [ValidateRange(1, 900000)] [int] $MaximumDataRowsPerSheet = 900000
    )

    $workbook = New-SharePointInventoryWorkbook -Path $Path
    try {
        $overview = Add-SharePointInventoryWorksheet -Workbook $workbook -Name 'Översikt' -Headers @('Mått', 'Värde')
        foreach ($key in $Summary.Keys) {
            Write-SharePointInventoryWorkbookRow -Sheet $overview -Values @($key, $Summary[$key])
        }

        $fileHeaders = @(Get-InventoryReportSchema -Name Files)
        $fileSheet = $null
        $fileSheetIndex = 0
        foreach ($journalPath in $FileJournalPaths) {
            foreach ($line in [System.IO.File]::ReadLines($journalPath)) {
                if ([string]::IsNullOrWhiteSpace($line)) {
                    continue
                }
                $row = $line | ConvertFrom-Json
                if ($null -eq $fileSheet -or ($fileSheet.Rows - 1) -ge $MaximumDataRowsPerSheet) {
                    $fileSheetIndex++
                    $fileSheet = Add-SharePointInventoryWorksheet -Workbook $workbook -Name ('Filer_{0:d3}' -f $fileSheetIndex) -Headers $fileHeaders
                }
                $fileValues = @($fileHeaders | ForEach-Object {
                    if ($_ -eq 'CreatedUtc' -or $_ -eq 'ModifiedUtc') { ConvertFrom-InventoryIsoDate -Value $row.$_ }
                    else { $row.$_ }
                })
                Write-SharePointInventoryWorkbookRow -Sheet $fileSheet -Values $fileValues
            }
        }
        if ($null -eq $fileSheet) {
            $fileSheet = Add-SharePointInventoryWorksheet -Workbook $workbook -Name 'Filer_001' -Headers $fileHeaders
        }

        $permissionHeaders = @(Get-InventoryReportSchema -Name Permissions)
        $permissionSheet = $null
        $permissionSheetIndex = 0
        foreach ($journalPath in $PermissionJournalPaths) {
            foreach ($line in [System.IO.File]::ReadLines($journalPath)) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $row = $line | ConvertFrom-Json
                if ($null -eq $permissionSheet -or ($permissionSheet.Rows - 1) -ge $MaximumDataRowsPerSheet) {
                    $permissionSheetIndex++
                    $permissionSheet = Add-SharePointInventoryWorksheet -Workbook $workbook -Name ('Behörigheter_{0:d3}' -f $permissionSheetIndex) -Headers $permissionHeaders
                }
                Write-SharePointInventoryWorkbookRow -Sheet $permissionSheet -Values @($permissionHeaders | ForEach-Object { $row.$_ })
            }
        }
        if ($null -eq $permissionSheet) { $permissionSheet = Add-SharePointInventoryWorksheet -Workbook $workbook -Name 'Behörigheter_001' -Headers $permissionHeaders }

        $scopeHeaders = @(Get-InventoryReportSchema -Name Scopes)
        $scopeSheet = $null
        $scopeSheetIndex = 0
        $seenScopes = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($journalPath in $ScopeJournalPaths) {
            foreach ($line in [System.IO.File]::ReadLines($journalPath)) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $row = $line | ConvertFrom-Json
                if ($seenScopes.Add($row.Key)) {
                    if ($null -eq $scopeSheet -or ($scopeSheet.Rows - 1) -ge $MaximumDataRowsPerSheet) {
                        $scopeSheetIndex++
                        $scopeSheet = Add-SharePointInventoryWorksheet -Workbook $workbook -Name ('Scopes_{0:d3}' -f $scopeSheetIndex) -Headers $scopeHeaders
                    }
                    Write-SharePointInventoryWorkbookRow -Sheet $scopeSheet -Values @($row.Key, $row.Path, $row.Type, $row.SiteUrl, $row.WebUrl, $row.IsUnique, $row.AssignmentType)
                }
            }
        }
        if ($null -eq $scopeSheet) { $scopeSheet = Add-SharePointInventoryWorksheet -Workbook $workbook -Name 'Scopes_001' -Headers $scopeHeaders }

        $failureHeaders = @(Get-InventoryReportSchema -Name Failures)
        $failureSheet = $null
        $failureSheetIndex = 0
        foreach ($row in $Failures) {
            if ($null -eq $failureSheet -or ($failureSheet.Rows - 1) -ge $MaximumDataRowsPerSheet) {
                $failureSheetIndex++
                $failureSheet = Add-SharePointInventoryWorksheet -Workbook $workbook -Name ('Fel_{0:d3}' -f $failureSheetIndex) -Headers $failureHeaders
            }
            Write-SharePointInventoryWorkbookRow -Sheet $failureSheet -Values @($failureHeaders | ForEach-Object { $row.$_ })
        }
        if ($null -eq $failureSheet) { $failureSheet = Add-SharePointInventoryWorksheet -Workbook $workbook -Name 'Fel_001' -Headers $failureHeaders }

        $siteHeaders = @(Get-InventoryReportSchema -Name Sites)
        $siteSheet = Add-SharePointInventoryWorksheet -Workbook $workbook -Name 'Sajter' -Headers $siteHeaders
        foreach ($row in $SiteSummaries) {
            $values = @($siteHeaders | ForEach-Object {
                if ($_ -eq 'StartedUtc' -or $_ -eq 'CompletedUtc') { ConvertFrom-InventoryIsoDate -Value $row.$_ }
                else { $row.$_ }
            })
            Write-SharePointInventoryWorkbookRow -Sheet $siteSheet -Values $values
        }

        $libraryHeaders = @(Get-InventoryReportSchema -Name Libraries)
        $librarySheet = Add-SharePointInventoryWorksheet -Workbook $workbook -Name 'Bibliotek' -Headers $libraryHeaders
        foreach ($row in $LibrarySummaries) {
            Write-SharePointInventoryWorkbookRow -Sheet $librarySheet -Values @($libraryHeaders | ForEach-Object { $row.$_ })
        }

        $about = Add-SharePointInventoryWorksheet -Workbook $workbook -Name 'Om rapporten' -Headers @('Ämne', 'Beskrivning')
        Write-SharePointInventoryWorkbookRow -Sheet $about -Values @('Filer', 'En rad per aktuell SharePoint-fil. PermissionScopeKey länkar till tilldelade roller.')
        Write-SharePointInventoryWorkbookRow -Sheet $about -Values @('Behörigheter', 'Tilldelade användare och grupper per SharePoint-behörighetsscope. Gruppmedlemmar och delningslänkars mottagare expanderas inte.')
        Write-SharePointInventoryWorkbookRow -Sheet $about -Values @('Arv', 'AssignmentType skiljer direkta scopes från effektiva roller vid en konfigurerad rotwebb som själv ärver.')
        Write-SharePointInventoryWorkbookRow -Sheet $about -Values @('Stora data', 'Filer, behörigheter, scopes och fel delas automatiskt över numrerade flikar innan Excels radgräns nås.')
    }
    finally {
        Complete-SharePointInventoryWorkbook -Workbook $workbook
    }
}

function Update-WorkerPoolDashboard {
    <#
    .SYNOPSIS
        Visar aggregerad status under parallell sajtkörning.

    .PARAMETER StatusFiles
        Hashtable med SiteName -> StatusPath per site worker.

    .PARAMETER JobMap
        Hashtable med SiteName -> Job.

    .PARAMETER TotalSites
        Totalt antal sajter i körningen.

    .PARAMETER CompletedCount
        Antal färdiga sajter.

    .PARAMETER RunStartedAt
        Tidsstämpel för körningens start.

    .PARAMETER NoProgress
        Stänger av statusutskriften.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $StatusFiles,
        [Parameter(Mandatory)] [hashtable] $JobMap,
        [Parameter(Mandatory)] [int] $TotalSites,
        [Parameter(Mandatory)] [int] $CompletedCount,
        [Parameter(Mandatory)] [datetime] $RunStartedAt,
        [Parameter(Mandatory)] [bool] $NoProgress
    )

    if ($NoProgress) { return }

    $elapsed = (Get-Date) - $RunStartedAt
    $elapsedText = '{0:00}:{1:00}:{2:00}' -f [int] $elapsed.TotalHours, $elapsed.Minutes, $elapsed.Seconds

    $running = @()
    $totalFiles = 0
    $totalScopes = 0
    $siteDetails = [System.Collections.Generic.List[string]]::new()
    foreach ($siteName in $StatusFiles.Keys) {
        $statusPath = $StatusFiles[$siteName]
        $job = $JobMap[$siteName]
        $isRunning = $job.State -in @('NotStarted', 'Running')
        if ($isRunning) { $running += $siteName }
        $parsedStatus = $null
        if (Test-Path -LiteralPath $statusPath -PathType Leaf) {
            try {
                $parsedStatus = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json
                $totalFiles += [int64] $parsedStatus.Files
                $totalScopes += [int] $parsedStatus.Scopes
            }
            catch { }
        }
        if ($isRunning) {
            $detail = $siteName
            if ($null -ne $parsedStatus) {
                try {
                    $libraryTitle = [string] $parsedStatus.PSObject.Properties['LibraryTitle']?.Value
                    $phase        = [string] $parsedStatus.PSObject.Properties['Phase']?.Value
                    if (-not [string]::IsNullOrWhiteSpace($libraryTitle)) {
                        $detail += ": $libraryTitle"
                        $itemsFetched    = [int64] ($parsedStatus.PSObject.Properties['ItemsFetched']?.Value)
                        $libraryItemCount = [int64] ($parsedStatus.PSObject.Properties['LibraryItemCount']?.Value)
                        $etaSeconds      = [double] ($parsedStatus.PSObject.Properties['MetadataEtaSeconds']?.Value)
                        if ($libraryItemCount -gt 0) {
                            $pct = [int] [math]::Min(100, [math]::Floor($itemsFetched / $libraryItemCount * 100))
                            $detail += " ($pct%)"
                        }
                        elseif ($itemsFetched -gt 0) {
                            $detail += " ($itemsFetched obj)"
                        }
                        if ($etaSeconds -gt 0) {
                            $eta = [timespan]::FromSeconds($etaSeconds)
                            $detail += " ETA $($eta.ToString('mm\:ss'))"
                        }
                    }
                    elseif (-not [string]::IsNullOrWhiteSpace($phase)) {
                        $detail += ": $phase"
                    }
                }
                catch {
                    # Status file format mismatch; show site name only.
                }
            }
            else {
                $detail += ': startar'
            }
            [void] $siteDetails.Add($detail)
        }
    }

    $runningText = if ($siteDetails.Count -gt 0) { $siteDetails -join ' | ' } else { 'ingen' }
    $percent = if ($TotalSites -gt 0) { [int] [math]::Min(100, [math]::Floor($CompletedCount / $TotalSites * 100)) } else { 0 }
    Write-Progress -Id 1 -Activity 'SharePoint-inventering (parallell)' `
        -Status ("$CompletedCount/$TotalSites klara | filer: $totalFiles | scopes: $totalScopes | tid: $elapsedText") `
        -PercentComplete $percent
    Write-Progress -Id 2 -ParentId 1 -Activity 'Aktiva workers' -Status $runningText
}

function Invoke-SiteWorkerPool {
    <#
    .SYNOPSIS
        Kör per-sajt pwsh-workers parallellt och sammanfogar deras journaler.

    .DESCRIPTION
        Startar upp till MaxConcurrent bakgrundsprocesser. Varje worker hanterar
        komplett webb-/metadatainventering och behörighetsworkers för en sajt.
        Journallistorna byggs upp i takt med att workers slutförs. Körningen
        väntar tills alla workers är klara eller har misslyckats.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateRange(1, 16)] [int] $MaxConcurrent,
        [Parameter(Mandatory)] [psobject[]] $Sites,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $SiteWorkerPath,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $PermissionWorkerPath,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $StagingPath,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $RunPath,
        [Parameter(Mandatory)] [ValidateSet('Csv', 'Xlsx', 'Both')] [string] $OutputFormat,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Tenant,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $ClientId,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CertificateEnvironmentVariable,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CertificatePasswordEnvironmentVariable,
        [Parameter(Mandatory)] [ValidateRange(100, 5000)] [int] $PageSize,
        [Parameter(Mandatory)] [ValidateRange(0, 10)] [int] $RetryCount,
        [Parameter(Mandatory)] [ValidateRange(1, 3600)] [int] $RetryDelaySeconds,
        [Parameter(Mandatory)] [ValidateRange(25, 5000)] [int] $MinimumPageSize,
        [Parameter(Mandatory)] [ValidateRange(0, 8)] [int] $PermissionWorkers,
        [Parameter(Mandatory)] [ValidateRange(1, 100)] [int] $PermissionBatchSize,
        [Parameter(Mandatory)] [bool] $IncludeSubsites,
        [Parameter(Mandatory)] [bool] $ScanHiddenLibraries,
        [Parameter(Mandatory)] [bool] $NoProgress,
        [Parameter(Mandatory)] [datetime] $RunStartedAt
    )

    $fileJournalPaths         = [System.Collections.Generic.List[string]]::new()
    $permissionJournalPaths   = [System.Collections.Generic.List[string]]::new()
    $scopeJournalPaths        = [System.Collections.Generic.List[string]]::new()
    $failures                 = [System.Collections.Generic.List[object]]::new()
    $siteSummaries            = [System.Collections.Generic.List[object]]::new()
    $librarySummaries         = [System.Collections.Generic.List[object]]::new()

    $totalFiles                      = 0
    $totalPermissionRows             = 0
    $totalPermissionScopes           = 0
    $totalRetryEvents                = 0
    $totalPermissionBatches          = 0
    $totalPermissionWorkerRetries    = 0
    $totalPermissionThrottleEvents   = 0
    $totalPermissionFallbackScopes   = 0
    $totalPermissionDurationSeconds  = 0.0
    $totalMetadataRequests           = 0
    $totalMetadataItemsProcessed     = 0
    $totalMetadataDurationSeconds    = 0.0
    $totalCsvExportDurationSeconds   = 0.0

    $siteWorkerDirs   = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $siteStatusPaths  = @{}
    $jobMap           = @{}
    $siteQueue        = [System.Collections.Generic.Queue[psobject]]::new()
    $siteIndexMap     = @{}
    foreach ($idx in 0..($Sites.Count - 1)) {
        $siteQueue.Enqueue($Sites[$idx])
        $siteIndexMap[$Sites[$idx].SiteUrl] = $idx + 1
    }
    $jobs              = [System.Collections.Generic.List[object]]::new()
    $completedSiteUrls = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $completedCount    = 0

    try {
        while ($siteQueue.Count -gt 0 -or @($jobs | Where-Object State -in @('NotStarted', 'Running')).Count -gt 0) {
            while ($siteQueue.Count -gt 0 -and @($jobs | Where-Object State -in @('NotStarted', 'Running')).Count -lt $MaxConcurrent) {
                $site      = $siteQueue.Dequeue()
                $siteIndex = $siteIndexMap[$site.SiteUrl]
                $siteDir   = Join-Path -Path $StagingPath -ChildPath ('site-{0:d3}' -f $siteIndex)
                $null      = New-Item -ItemType Directory -Path $siteDir -Force
                $siteWorkerDirs[$site.SiteUrl] = $siteDir
                $statusPath  = Join-Path $siteDir 'site-status.json'
                $summaryPath = Join-Path $siteDir 'site-summary.json'
                $siteStatusPaths[$site.SiteName] = $statusPath
                $argList = @(
                    $site.SiteName, $site.SiteUrl, $siteIndex,
                    $Tenant, $ClientId,
                    $CertificateEnvironmentVariable, $CertificatePasswordEnvironmentVariable,
                    $siteDir, $statusPath, $summaryPath,
                    $RunPath, $OutputFormat,
                    $PageSize, $RetryCount, $RetryDelaySeconds, $MinimumPageSize,
                    $PermissionWorkers, $PermissionBatchSize, $PermissionWorkerPath,
                    $IncludeSubsites, $ScanHiddenLibraries
                )
                $job = Start-Job -Name ("SPO-Site-$siteIndex-$($site.SiteName)") -FilePath $SiteWorkerPath -ArgumentList $argList -WorkingDirectory $PSScriptRoot
                $jobMap[$site.SiteName] = $job
                [void] $jobs.Add($job)
                Write-Information -MessageData "[Site workers] Started worker for '$($site.SiteName)'." -InformationAction Continue
            }

            $null = Wait-Job -Job @($jobs | Where-Object State -in @('NotStarted', 'Running')) -Any -Timeout 1 -ErrorAction SilentlyContinue
            Update-WorkerPoolDashboard -StatusFiles $siteStatusPaths -JobMap $jobMap -TotalSites $Sites.Count -CompletedCount $completedCount -RunStartedAt $RunStartedAt -NoProgress $NoProgress

            foreach ($site in $Sites) {
                if ($completedSiteUrls.Contains($site.SiteUrl)) { continue }
                $job = $jobMap[$site.SiteName]
                if ($null -eq $job) { continue }
                if ($job.State -in @('NotStarted', 'Running')) { continue }

                if ($job.State -eq 'Failed') {
                    $jobReason = $null
                    try {
                        if ($job.ChildJobs.Count -gt 0 -and $null -ne $job.ChildJobs[0].JobStateInfo.Reason) {
                            $jobReason = $job.ChildJobs[0].JobStateInfo.Reason.Message
                        }
                        if ([string]::IsNullOrWhiteSpace($jobReason)) {
                            $errors = @(Receive-Job -Job $job -ErrorAction SilentlyContinue 2>&1 |
                                Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
                            if ($errors.Count -gt 0) { $jobReason = $errors[0].Exception.Message }
                        }
                    }
                    catch { }
                    $reasonText = if ([string]::IsNullOrWhiteSpace($jobReason)) { '(no reason available)' } else { $jobReason }
                    Write-Warning "[$($MyInvocation.MyCommand)] Site worker for '$($site.SiteName)' crashed. Reason: $reasonText"
                }

                $siteDir     = $siteWorkerDirs[$site.SiteUrl]
                $summaryPath = Join-Path $siteDir 'site-summary.json'
                if (Test-Path -LiteralPath $summaryPath -PathType Leaf) {
                    try {
                        $summary = Get-Content -LiteralPath $summaryPath -Raw | ConvertFrom-Json
                        foreach ($p in $summary.FileJournalPaths)       { if (Test-Path -LiteralPath $p -PathType Leaf) { [void] $fileJournalPaths.Add($p) } }
                        foreach ($p in $summary.PermissionJournalPaths) { if (Test-Path -LiteralPath $p -PathType Leaf) { [void] $permissionJournalPaths.Add($p) } }
                        foreach ($p in $summary.ScopeJournalPaths)      { if (Test-Path -LiteralPath $p -PathType Leaf) { [void] $scopeJournalPaths.Add($p) } }
                        foreach ($f in $summary.Failures) { [void] $failures.Add($f) }
                        $totalFiles                     += [int64] $summary.Files
                        $totalPermissionRows            += [int64] $summary.PermissionRows
                        $totalPermissionScopes          += [int64] $summary.PermissionScopes
                        $totalRetryEvents               += [int] $summary.RetryEvents
                        $totalPermissionBatches         += [int] $summary.PermissionBatches
                        $totalPermissionWorkerRetries   += [int] $summary.PermissionWorkerRetries
                        $totalPermissionThrottleEvents  += [int] $summary.PermissionThrottleEvents
                        $totalPermissionFallbackScopes  += [int] $summary.PermissionFallbackScopes
                        $totalPermissionDurationSeconds += [double] $summary.PermissionDurationSeconds
                        $totalMetadataRequests          += [int] $summary.MetadataRequests
                        $totalMetadataItemsProcessed    += [int64] $summary.MetadataItemsProcessed
                        $totalMetadataDurationSeconds   += [double] $summary.MetadataDurationSeconds
                        $totalCsvExportDurationSeconds  += [double] $summary.CsvExportDurationSeconds
                        [void] $siteSummaries.Add([pscustomobject] [ordered] @{
                            SiteName         = $summary.SiteName
                            SiteUrl          = $summary.SiteUrl
                            ReportFolder     = $summary.ReportFolder
                            Success          = [bool] $summary.Success
                            FileCount        = [int64] $summary.Files
                            PermissionRows   = [int64] $summary.PermissionRows
                            PermissionScopes = [int64] $summary.PermissionScopes
                            FailureCount     = [int] $summary.FailureCount
                            RetryEvents      = [int] $summary.RetryEvents
                            StartedUtc       = $summary.StartedUtc
                            CompletedUtc     = $summary.CompletedUtc
                            DurationSeconds  = [double] $summary.DurationSeconds
                        })
                        foreach ($lib in $summary.LibrarySummaries) { [void] $librarySummaries.Add($lib) }
                    }
                    catch {
                        Write-Warning "[$($MyInvocation.MyCommand)] Could not read site-summary.json for '$($site.SiteName)': $($_.Exception.Message)"
                        [void] $failures.Add([pscustomobject] [ordered] @{
                            TimestampUtc  = (Get-Date).ToUniversalTime().ToString('o')
                            SiteName      = $site.SiteName
                            SiteUrl       = $site.SiteUrl
                            WebUrl        = $null
                            LibraryTitle  = $null
                            Operation     = 'SiteWorkerResult'
                            Target        = $site.SiteUrl
                            RetryAttempts = $null
                            PageSize      = $null
                            Error         = $_.Exception.Message
                        })
                        [void] $siteSummaries.Add([pscustomobject] [ordered] @{
                            SiteName         = $site.SiteName
                            SiteUrl          = $site.SiteUrl
                            ReportFolder     = ('site-{0:d3}' -f $siteIndexMap[$site.SiteUrl])
                            Success          = $false
                            FileCount        = 0
                            PermissionRows   = 0
                            PermissionScopes = 0
                            FailureCount     = 1
                            RetryEvents      = 0
                            StartedUtc       = $null
                            CompletedUtc     = $null
                            DurationSeconds  = 0.0
                        })
                    }
                }
                else {
                    Write-Warning "[$($MyInvocation.MyCommand)] No site-summary.json found for '$($site.SiteName)'."
                    [void] $failures.Add([pscustomobject] [ordered] @{
                        TimestampUtc  = (Get-Date).ToUniversalTime().ToString('o')
                        SiteName      = $site.SiteName
                        SiteUrl       = $site.SiteUrl
                        WebUrl        = $null
                        LibraryTitle  = $null
                        Operation     = 'SiteWorkerMissingSummary'
                        Target        = $site.SiteUrl
                        RetryAttempts = $null
                        PageSize      = $null
                        Error         = 'site-summary.json was not produced by the worker.'
                    })
                }

                [void] $completedSiteUrls.Add($site.SiteUrl)
                $completedCount++
                Write-Information -MessageData ("[Site workers] '$($site.SiteName)' completed ($completedCount/$($Sites.Count)).") -InformationAction Continue
            }
        }
    }
    finally {
        foreach ($job in $jobs) {
            if ($job.State -in @('NotStarted', 'Running')) { Stop-Job -Job $job -ErrorAction SilentlyContinue }
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        }
        if (-not $NoProgress) {
            Write-Progress -Id 2 -Activity 'Aktiva workers' -Completed
            Write-Progress -Id 1 -Activity 'SharePoint-inventering (parallell)' -Completed
        }
    }

    return [pscustomobject] [ordered] @{
        FileJournalPaths              = @($fileJournalPaths)
        PermissionJournalPaths        = @($permissionJournalPaths)
        ScopeJournalPaths             = @($scopeJournalPaths)
        Failures                      = $failures
        SiteSummaries                 = $siteSummaries
        LibrarySummaries              = $librarySummaries
        Files                         = $totalFiles
        PermissionRows                = $totalPermissionRows
        PermissionScopes              = $totalPermissionScopes
        RetryEvents                   = $totalRetryEvents
        PermissionBatches             = $totalPermissionBatches
        PermissionWorkerRetries       = $totalPermissionWorkerRetries
        PermissionThrottleEvents      = $totalPermissionThrottleEvents
        PermissionFallbackScopes      = $totalPermissionFallbackScopes
        PermissionDurationSeconds     = [math]::Round($totalPermissionDurationSeconds, 2)
        MetadataRequests              = $totalMetadataRequests
        MetadataItemsProcessed        = $totalMetadataItemsProcessed
        MetadataDurationSeconds       = [math]::Round($totalMetadataDurationSeconds, 2)
        CsvExportDurationSeconds      = [math]::Round($totalCsvExportDurationSeconds, 2)
    }
}

$progressState = $null
try {
    $permissionWorkerScriptPath = Join-Path -Path $PSScriptRoot -ChildPath 'Invoke-SpoPermissionWorker.ps1'
    if ($PermissionWorkers -gt 0 -and -not (Test-Path -LiteralPath $permissionWorkerScriptPath -PathType Leaf)) {
        throw "Permission worker script '$permissionWorkerScriptPath' is missing."
    }

    $certificateBase64 = [Environment]::GetEnvironmentVariable($CertificateEnvironmentVariable)
    if ([string]::IsNullOrWhiteSpace($certificateBase64)) {
        throw "Environment variable '$CertificateEnvironmentVariable' is missing or empty. Store the rotated PFX Base64 value there before running the script."
    }

    $certificatePasswordValue = [Environment]::GetEnvironmentVariable($CertificatePasswordEnvironmentVariable)
    $certificatePassword = if ([string]::IsNullOrWhiteSpace($certificatePasswordValue)) {
        $null
    }
    else {
        ConvertTo-SecureString -String $certificatePasswordValue -AsPlainText -Force
    }
    Remove-Variable -Name certificatePasswordValue -ErrorAction SilentlyContinue

    $sites = @(Import-Csv -LiteralPath $SitesCsvPath | Where-Object {
            $_.Enabled -match '^(?i:true|1|yes|ja)$'
        })
    if ($sites.Count -eq 0) {
        throw "No enabled sites were found in '$SitesCsvPath'. Set Enabled to true for at least one row."
    }

    $configuredSiteUrls = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($site in $sites) {
        if ([string]::IsNullOrWhiteSpace($site.SiteName) -or [string]::IsNullOrWhiteSpace($site.SiteUrl)) {
            throw "Every enabled row in '$SitesCsvPath' must contain SiteName and SiteUrl."
        }
        if ($site.SiteUrl -match '/REPLACE-') {
            throw "Replace the placeholder SiteUrl for '$($site.SiteName)' in '$SitesCsvPath'."
        }
        $siteUri = $null
        if (-not [uri]::TryCreate($site.SiteUrl, [System.UriKind]::Absolute, [ref] $siteUri) -or $siteUri.Scheme -ne 'https') {
            throw "SiteUrl '$($site.SiteUrl)' for '$($site.SiteName)' must be an absolute HTTPS URL."
        }
        $normalizedSiteUrl = $site.SiteUrl.TrimEnd('/')
        if (-not $configuredSiteUrls.Add($normalizedSiteUrl)) {
            throw "Duplicate enabled SiteUrl '$normalizedSiteUrl' was found in '$SitesCsvPath'."
        }
    }

    $null = New-Item -ItemType Directory -Path $OutputPath -Force
    $runId = 'sharepoint-inventory-{0}' -f (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssfffZ')
    $runPath = Join-Path -Path $OutputPath -ChildPath $runId
    $null = New-Item -ItemType Directory -Path $runPath -ErrorAction Stop
    $stagingPath = Join-Path -Path $runPath -ChildPath '.staging'
    $null = New-Item -ItemType Directory -Path $stagingPath -ErrorAction Stop
    $runStarted = Get-Date

    $fileJournalPaths = [System.Collections.Generic.List[string]]::new()
    $permissionJournalPaths = [System.Collections.Generic.List[string]]::new()
    $scopeJournalPaths = [System.Collections.Generic.List[string]]::new()
    $totalFiles = 0
    $totalPermissionRows = 0
    $totalPermissionScopes = 0
    $failures = [System.Collections.Generic.List[object]]::new()
    $siteSummaries = [System.Collections.Generic.List[object]]::new()
    $librarySummaries = [System.Collections.Generic.List[object]]::new()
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

$progressState = @{
    Enabled                = -not $NoProgress
    RunStartedAt           = $runStarted
    SiteIndex              = 0
    SiteCount              = $sites.Count
    SiteName               = ''
    WebUrl                 = ''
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
    LastProgressAt         = $null
    LibraryRetryEvents     = 0
    MetadataActive         = $false
    MetadataStartedAt      = $null
    MetadataRequests       = 0
    MetadataItemsPerSecond = 0.0
    MetadataEtaSeconds     = 0.0
    LastMetadataPageSeconds = 0.0
    MetadataDurationSeconds = 0.0
}

if ($SiteWorkers -gt 0) {
    $siteWorkerScriptPath = Join-Path -Path $PSScriptRoot -ChildPath 'Invoke-SpoSiteWorker.ps1'
    if (-not (Test-Path -LiteralPath $siteWorkerScriptPath -PathType Leaf)) {
        throw "Site worker script '$siteWorkerScriptPath' is missing."
    }

    Write-Information -MessageData "Starting $SiteWorkers parallel site worker(s) for $($sites.Count) site(s)." -InformationAction Continue

    $poolResult = Invoke-SiteWorkerPool `
        -MaxConcurrent $SiteWorkers `
        -Sites $sites `
        -SiteWorkerPath $siteWorkerScriptPath `
        -PermissionWorkerPath $permissionWorkerScriptPath `
        -StagingPath $stagingPath `
        -RunPath $runPath `
        -OutputFormat $OutputFormat `
        -Tenant $Tenant `
        -ClientId $ClientId `
        -CertificateEnvironmentVariable $CertificateEnvironmentVariable `
        -CertificatePasswordEnvironmentVariable $CertificatePasswordEnvironmentVariable `
        -PageSize $PageSize `
        -RetryCount $RetryCount `
        -RetryDelaySeconds $RetryDelaySeconds `
        -MinimumPageSize $MinimumPageSize `
        -PermissionWorkers $PermissionWorkers `
        -PermissionBatchSize $PermissionBatchSize `
        -IncludeSubsites $IncludeSubsites `
        -ScanHiddenLibraries (-not $ExcludeHiddenLibraries) `
        -NoProgress $NoProgress.IsPresent `
        -RunStartedAt $runStarted

    foreach ($p in $poolResult.FileJournalPaths)       { [void] $fileJournalPaths.Add($p) }
    foreach ($p in $poolResult.PermissionJournalPaths) { [void] $permissionJournalPaths.Add($p) }
    foreach ($p in $poolResult.ScopeJournalPaths)      { [void] $scopeJournalPaths.Add($p) }
    foreach ($f in $poolResult.Failures)               { [void] $failures.Add($f) }
    foreach ($s in $poolResult.SiteSummaries)          { [void] $siteSummaries.Add($s) }
    foreach ($l in $poolResult.LibrarySummaries)       { [void] $librarySummaries.Add($l) }
    $totalFiles                     += $poolResult.Files
    $totalPermissionRows            += $poolResult.PermissionRows
    $totalPermissionScopes          += $poolResult.PermissionScopes
    $totalRetryEvents               += $poolResult.RetryEvents
    $totalPermissionBatches         += $poolResult.PermissionBatches
    $totalPermissionWorkerRetries   += $poolResult.PermissionWorkerRetries
    $totalPermissionThrottleEvents  += $poolResult.PermissionThrottleEvents
    $totalPermissionFallbackScopes  += $poolResult.PermissionFallbackScopes
    $totalPermissionDurationSeconds += $poolResult.PermissionDurationSeconds
    $totalMetadataRequests          += $poolResult.MetadataRequests
    $totalMetadataItemsProcessed    += $poolResult.MetadataItemsProcessed
    $totalMetadataDurationSeconds   += $poolResult.MetadataDurationSeconds
    $totalCsvExportSeconds          += $poolResult.CsvExportDurationSeconds
}
else {
                    for ($siteIndex = 0; $siteIndex -lt $sites.Count; $siteIndex++) {
                        $site = $sites[$siteIndex]
                        $siteReportFolderName = Get-SafeInventorySiteFolderName -SiteIndex ($siteIndex + 1) -SiteName $site.SiteName
                        $siteFileJournalIndex = $fileJournalPaths.Count
                        $sitePermissionJournalIndex = $permissionJournalPaths.Count
                        $siteScopeJournalIndex = $scopeJournalPaths.Count
                        $siteStart = Get-Date
                        $siteFileStart = $totalFiles
                        $sitePermissionStart = $totalPermissionRows
                        $siteScopeStart = $totalPermissionScopes
                        $siteRetryStart = $totalRetryEvents
                        $siteFailureStart = $failures.Count
                        $webSummaries = [System.Collections.Generic.List[object]]::new()
                        $progressState.SiteIndex = $siteIndex + 1
                        $progressState.SiteName = $site.SiteName
                        $progressState.WebUrl = $site.SiteUrl
                        $progressState.LibraryIndex = 0
                        $progressState.LibraryCount = 0
                        $progressState.LibraryTitle = ''
                        $progressState.LibraryItemCount = 0
                        $progressState.ItemsFetched = 0
                        $progressState.ItemsProcessed = 0
                        $progressState.Attempt = 0
                        $progressState.LibraryRetryEvents = 0
                        $progressState.MetadataActive = $false
                        $progressState.MetadataStartedAt = $null
                        $progressState.MetadataRequests = 0
                        $progressState.MetadataItemsPerSecond = 0.0
                        $progressState.MetadataEtaSeconds = 0.0
                        $progressState.LastMetadataPageSeconds = 0.0
                        $progressState.MetadataDurationSeconds = 0.0
                        $progressState.Phase = 'Identifierar webbar'
                        Update-InventoryDashboard -State $progressState -Force

                        try {
                            Write-Verbose "[$($MyInvocation.MyCommand)] Discovering webs for '$($site.SiteName)'."
                            $rootConnectionParameters = @{
                                Url                      = $site.SiteUrl
                                ClientId                 = $ClientId
                                Tenant                   = $Tenant
                                CertificateBase64Encoded = $certificateBase64
                                ReturnConnection         = $true
                            }
                            if ($null -ne $certificatePassword) {
                                $rootConnectionParameters.CertificatePassword = $certificatePassword
                            }
                            $rootConnection = Connect-PnPOnline @rootConnectionParameters -Verbose:$false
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
                            $knownWebScopes = [System.Collections.Generic.List[psobject]]::new()
                            foreach ($webToScan in $orderedWebs) {
                                $inheritedWebScope = $null
                                foreach ($knownScope in $knownWebScopes | Sort-Object { $_.Path.Length } -Descending) {
                                    $isSameWeb = $webToScan.ServerRelativeUrl.Equals($knownScope.Path, [System.StringComparison]::OrdinalIgnoreCase)
                                    $isChildWeb = $webToScan.ServerRelativeUrl.StartsWith(($knownScope.Path.TrimEnd('/') + '/'), [System.StringComparison]::OrdinalIgnoreCase)
                                    if ($isSameWeb -or $isChildWeb) {
                                        $inheritedWebScope = $knownScope
                                        break
                                    }
                                }

                                try {
                                    $isConfiguredRootWeb = $webToScan.Url.TrimEnd('/').Equals($site.SiteUrl.TrimEnd('/'), [System.StringComparison]::OrdinalIgnoreCase)
                                    $webSummary = Invoke-WebInventory -Site $site -WebUrl $webToScan.Url -InheritedWebScope $inheritedWebScope -IsConfiguredRootWeb $isConfiguredRootWeb -TenantName $Tenant -AppClientId $ClientId -CertificateBase64 $certificateBase64 -CertificatePassword $certificatePassword -CertificateEnvironmentVariableName $CertificateEnvironmentVariable -CertificatePasswordEnvironmentVariableName $CertificatePasswordEnvironmentVariable -InventoryPageSize $PageSize -MaximumRetryCount $RetryCount -BaseRetryDelaySeconds $RetryDelaySeconds -InventoryMinimumPageSize $MinimumPageSize -PermissionWorkerCount $PermissionWorkers -PermissionBatchSize $PermissionBatchSize -PermissionWorkerPath $permissionWorkerScriptPath -ScanHiddenLibraries (-not $ExcludeHiddenLibraries) -ProgressState $progressState -StagingPath $stagingPath -FileJournalPaths $fileJournalPaths -PermissionJournalPaths $permissionJournalPaths -ScopeJournalPaths $scopeJournalPaths -FailureRows $failures
                                }
                                catch {
                                    [void] $failures.Add((New-InventoryFailure -SiteName $site.SiteName -SiteUrl $site.SiteUrl -WebUrl $webToScan.Url -LibraryTitle $null -Operation 'InventoryWeb' -Target $webToScan.Url -RetryAttempts 0 -PageSize $null -ErrorMessage $_.Exception.Message))
                                    Write-Warning "[$($MyInvocation.MyCommand)] Could not inventory web '$($webToScan.Url)': $($_.Exception.Message)"
                                    continue
                                }
                                [void] $webSummaries.Add($webSummary)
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
                                foreach ($libraryResult in $webSummary.LibrariesDetail) {
                                    [void] $librarySummaries.Add([pscustomobject] [ordered] @{
                                        SiteName         = $site.SiteName
                                        SiteUrl          = $site.SiteUrl
                                        WebUrl           = $webSummary.WebUrl
                                        LibraryTitle     = $libraryResult.LibraryTitle
                                        LibraryUrl       = $libraryResult.LibraryUrl
                                        Success          = $libraryResult.Success
                                        Files            = $libraryResult.Files
                                        PermissionRows   = $libraryResult.PermissionRows
                                        PermissionScopes = $libraryResult.PermissionScopes
                                        Failures          = $libraryResult.Failures
                                        RetryEvents       = $libraryResult.RetryEvents
                                        InitialPageSize   = $libraryResult.InitialPageSize
                                        FinalPageSize     = $libraryResult.FinalPageSize
                                        MetadataRequests = $libraryResult.MetadataRequests
                                        MetadataDurationSeconds = $libraryResult.MetadataDurationSeconds
                                        MetadataItemsPerSecond = $libraryResult.MetadataItemsPerSecond
                                        PermissionWorkers = $libraryResult.PermissionWorkers
                                        PermissionBatches = $libraryResult.PermissionBatches
                                        PermissionWorkerRetries = $libraryResult.PermissionWorkerRetries
                                        PermissionThrottleEvents = $libraryResult.PermissionThrottleEvents
                                        PermissionFallbackScopes = $libraryResult.PermissionFallbackScopes
                                        PermissionDurationSeconds = $libraryResult.PermissionDurationSeconds
                                        DurationSeconds   = $libraryResult.DurationSeconds
                                    })
                                }
                            }

                            $siteCompleted = Get-Date
                            $siteFailureCount = $failures.Count - $siteFailureStart
                            [void] $siteSummaries.Add([pscustomobject] [ordered] @{
                                SiteName          = $site.SiteName
                                SiteUrl           = $site.SiteUrl
                                ReportFolder      = $siteReportFolderName
                                Success           = ($siteFailureCount -eq 0)
                                FileCount         = $totalFiles - $siteFileStart
                                PermissionRows    = $totalPermissionRows - $sitePermissionStart
                                PermissionScopes  = $totalPermissionScopes - $siteScopeStart
                                FailureCount      = $siteFailureCount
                                RetryEvents       = $totalRetryEvents - $siteRetryStart
                                StartedUtc        = $siteStart.ToUniversalTime().ToString('o')
                                CompletedUtc      = $siteCompleted.ToUniversalTime().ToString('o')
                                DurationSeconds   = [math]::Round(($siteCompleted - $siteStart).TotalSeconds, 2)
                            })
                        }
                        catch {
                            [void] $failures.Add((New-InventoryFailure -SiteName $site.SiteName -SiteUrl $site.SiteUrl -WebUrl $null -LibraryTitle $null -Operation 'InventorySite' -Target $site.SiteUrl -RetryAttempts 0 -PageSize $null -ErrorMessage $_.Exception.Message))
                            $siteCompleted = Get-Date
                            [void] $siteSummaries.Add([pscustomobject] [ordered] @{
                                SiteName          = $site.SiteName
                                SiteUrl           = $site.SiteUrl
                                ReportFolder      = $siteReportFolderName
                                Success           = $false
                                FileCount         = $totalFiles - $siteFileStart
                                PermissionRows    = $totalPermissionRows - $sitePermissionStart
                                PermissionScopes  = $totalPermissionScopes - $siteScopeStart
                                FailureCount      = $failures.Count - $siteFailureStart
                                RetryEvents       = $totalRetryEvents - $siteRetryStart
                                StartedUtc        = $siteStart.ToUniversalTime().ToString('o')
                                CompletedUtc      = $siteCompleted.ToUniversalTime().ToString('o')
                                DurationSeconds   = [math]::Round(($siteCompleted - $siteStart).TotalSeconds, 2)
                            })
                            Write-Warning "[$($MyInvocation.MyCommand)] Could not inventory site '$($site.SiteName)': $($_.Exception.Message)"
                        }

                        if ($OutputFormat -in @('Csv', 'Both')) {
                            $siteCsvStarted = Get-Date
                            $siteFileJournals = [System.Collections.Generic.List[string]]::new()
                            for ($journalIndex = $siteFileJournalIndex; $journalIndex -lt $fileJournalPaths.Count; $journalIndex++) {
                                [void] $siteFileJournals.Add($fileJournalPaths[$journalIndex])
                            }
                            $sitePermissionJournals = [System.Collections.Generic.List[string]]::new()
                            for ($journalIndex = $sitePermissionJournalIndex; $journalIndex -lt $permissionJournalPaths.Count; $journalIndex++) {
                                [void] $sitePermissionJournals.Add($permissionJournalPaths[$journalIndex])
                            }
                            $siteScopeJournals = [System.Collections.Generic.List[string]]::new()
                            for ($journalIndex = $siteScopeJournalIndex; $journalIndex -lt $scopeJournalPaths.Count; $journalIndex++) {
                                [void] $siteScopeJournals.Add($scopeJournalPaths[$journalIndex])
                            }

                            $progressState.Phase = 'Exporterar sajtens CSV-filer'
                            Update-InventoryDashboard -State $progressState -Force
                            $siteCsvResult = Export-SiteInventoryCsv -RunPath $runPath -SiteFolderName $siteReportFolderName -FileJournalPaths @($siteFileJournals) -PermissionJournalPaths @($sitePermissionJournals) -ScopeJournalPaths @($siteScopeJournals)
                            $siteCsvDuration = ((Get-Date) - $siteCsvStarted).TotalSeconds
                            $totalCsvExportSeconds += $siteCsvDuration
                            Write-Information -MessageData ("[CSV] {0}: {1} filer, {2} behörighetsrader på {3:N1} s." -f $site.SiteName, $siteCsvResult.Files, $siteCsvResult.PermissionRows, $siteCsvDuration) -InformationAction Continue
                        }
                    }
    }

    $runCompleted = Get-Date
    $summary = [ordered] @{
        RunId                    = $runId
        OutputFormat             = $OutputFormat
        StartedUtc                = $runStarted.ToUniversalTime().ToString('o')
        CompletedUtc              = $runCompleted.ToUniversalTime().ToString('o')
        DurationSeconds           = [math]::Round(($runCompleted - $runStarted).TotalSeconds, 2)
        ConfiguredSites           = $sites.Count
        Files                     = $totalFiles
        PermissionRows            = $totalPermissionRows
        PermissionScopes          = $totalPermissionScopes
        Failures                  = $failures.Count
        RetryEvents               = $totalRetryEvents
        PermissionWorkers         = $PermissionWorkers
        SiteWorkers               = $SiteWorkers
        PermissionBatchSize       = $PermissionBatchSize
        PermissionBatches         = $totalPermissionBatches
        PermissionWorkerRetries   = $totalPermissionWorkerRetries
        PermissionThrottleEvents  = $totalPermissionThrottleEvents
        PermissionFallbackScopes  = $totalPermissionFallbackScopes
        PermissionDurationSeconds = [math]::Round($totalPermissionDurationSeconds, 2)
        InitialPageSize           = $PageSize
        MetadataRequests          = $totalMetadataRequests
        MetadataItemsProcessed    = $totalMetadataItemsProcessed
        MetadataDurationSeconds   = [math]::Round($totalMetadataDurationSeconds, 2)
        MetadataItemsPerSecond    = if ($totalMetadataDurationSeconds -gt 0) { [math]::Round(($totalMetadataItemsProcessed / $totalMetadataDurationSeconds), 2) } else { 0.0 }
        PageSize                  = $PageSize
        MinimumPageSize           = $MinimumPageSize
        RetryCount                = $RetryCount
        RetryDelaySeconds         = $RetryDelaySeconds
        IncludeSubsites           = $IncludeSubsites
        HiddenLibrariesScanned    = -not $ExcludeHiddenLibraries
        TerminalDashboard         = -not $NoProgress
        CsvExportDurationSeconds  = [math]::Round($totalCsvExportSeconds, 2)
        PowerShellVersion          = $PSVersionTable.PSVersion.ToString()
        PnPPowerShellVersion       = (Get-Module -Name PnP.PowerShell).Version.ToString()
    }

    if ($OutputFormat -in @('Csv', 'Both')) {
        $globalCsvStarted = Get-Date
        $null = Export-InventoryObjectsCsv -Path (Join-Path $runPath 'failures.csv') -Rows $failures -SchemaName Failures
        $null = Export-InventoryObjectsCsv -Path (Join-Path $runPath 'sites.csv') -Rows $siteSummaries -SchemaName Sites
        $null = Export-InventoryObjectsCsv -Path (Join-Path $runPath 'libraries.csv') -Rows $librarySummaries -SchemaName Libraries
        $totalCsvExportSeconds += ((Get-Date) - $globalCsvStarted).TotalSeconds
        $summary.CsvExportDurationSeconds = [math]::Round($totalCsvExportSeconds, 2)
        $summaryJsonPath = Join-Path $runPath 'summary.json'
        [System.IO.File]::WriteAllText($summaryJsonPath, ($summary | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
    }

    $workbookPath = $null
    if ($OutputFormat -in @('Xlsx', 'Both')) {
        $workbookPath = Join-Path -Path $runPath -ChildPath 'sharepoint-inventory.xlsx'
        Export-SharePointInventoryWorkbook -Path $workbookPath -FileJournalPaths $fileJournalPaths -PermissionJournalPaths $permissionJournalPaths -ScopeJournalPaths $scopeJournalPaths -Failures $failures -Summary $summary -SiteSummaries $siteSummaries -LibrarySummaries $librarySummaries
    }
    Remove-Item -LiteralPath $stagingPath -Recurse -Force

    [pscustomobject] [ordered] @{
        Success        = ($failures.Count -eq 0)
        OutputFormat   = $OutputFormat
        ReportPath     = $runPath
        WorkbookPath   = $workbookPath
        Files          = $totalFiles
        PermissionRows = $totalPermissionRows
        Failures       = $failures.Count
        RetryEvents    = $totalRetryEvents
    }
}
catch {
    Write-Error "[$($MyInvocation.MyCommand)] Inventory failed before reports could be completed: $($_.Exception.Message)"
    throw
}
finally {
    if ($null -ne $progressState) {
        Complete-InventoryDashboard -State $progressState
    }
}
