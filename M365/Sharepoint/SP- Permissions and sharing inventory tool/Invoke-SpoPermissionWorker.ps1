#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'PnP.PowerShell'; ModuleVersion = '3.2.0' }

<#
.SYNOPSIS
    Läser unika SharePoint-behörighetsscopes i en separat lokal pwsh-process.

.DESCRIPTION
    Intern worker för Invoke-SpoInventory.ps1. Indata är en JSONL-kö med enkla
    scope-deskriptorer. PnP-anslutningar, CSOM-objekt och certifikat serialiseras
    aldrig. Certifikatet läses i workerprocessen från en ärvd miljövariabel.

    Skriptet är skrivskyddat mot SharePoint och skapar endast journalfiler under
    inventeringens lokala .staging-katalog.

.PARAMETER WorkerId
    Stabilt lokalt worker-id mellan 1 och 8.

.PARAMETER InputPath
    JSONL-fil med workerpartitionens scope-deskriptorer.

.PARAMETER PermissionPath
    Journal för färdiga rolltilldelningsrader.

.PARAMETER CompletionPath
    Journal med en completion-post per helt läst scope, även utan roller.

.PARAMETER FailurePath
    Diagnostisk journal för batcher som lämnas till seriell fallback.

.PARAMETER StatusPath
    Uppdaterande JSON-status som huvudprocessens dashboard läser.

.PARAMETER WebUrl
    SharePoint-webb som innehåller aktuellt bibliotek.

.PARAMETER Tenant
    Entra-tenant för workerprocessens app-only-anslutning.

.PARAMETER ClientId
    Klient-id för appregistreringen.

.PARAMETER CertificateEnvironmentVariable
    Namnet, inte värdet, på miljövariabeln med Base64-kodat PFX.

.PARAMETER CertificatePasswordEnvironmentVariable
    Namnet på den valfria miljövariabeln med PFX-lösenord.

.PARAMETER BatchSize
    Antal scopes per CSOM-batch.

.PARAMETER RetryCount
    Antal återförsök vid timeout, 429 eller temporära 5xx-fel.

.PARAMETER RetryDelaySeconds
    Grundfördröjning för exponentiell backoff.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateRange(1, 8)] [int] $WorkerId,
    [Parameter(Mandatory)] [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })] [string] $InputPath,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $PermissionPath,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CompletionPath,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $FailurePath,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $StatusPath,
    [Parameter(Mandatory)] [ValidatePattern('^https://')] [string] $WebUrl,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Tenant,
    [Parameter(Mandatory)] [ValidatePattern('^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')] [string] $ClientId,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CertificateEnvironmentVariable,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CertificatePasswordEnvironmentVariable,
    [Parameter(Mandatory)] [ValidateRange(1, 100)] [int] $BatchSize,
    [Parameter(Mandatory)] [ValidateRange(0, 10)] [int] $RetryCount,
    [Parameter(Mandatory)] [ValidateRange(1, 3600)] [int] $RetryDelaySeconds
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module PnP.PowerShell -MinimumVersion '3.2.0' -Force -ErrorAction Stop

function ConvertTo-WorkerPrincipalType {
    [CmdletBinding()]
    param([Parameter()] [AllowNull()] [object] $Value)

    switch -Regex ([string] $Value) {
        'SharePointGroup' { return 'SharePointGroup' }
        'SecurityGroup|DistributionList' { return 'EntraGroup' }
        'User' { return 'Person' }
        default { return [string] $Value }
    }
}

function Test-IsWorkerTransientError {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Management.Automation.ErrorRecord] $ErrorRecord)

    return $ErrorRecord.Exception.ToString() -match '(?i)HttpClient\.Timeout|request was canceled|timed out|timeout|too many requests|throttl|\b429\b|\b5\d\d\b|internal server error|service unavailable|bad gateway|gateway timeout|temporar'
}

function Test-IsWorkerThrottleError {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Management.Automation.ErrorRecord] $ErrorRecord)

    return $ErrorRecord.Exception.ToString() -match '(?i)too many requests|throttl|\b429\b'
}

function Connect-WorkerPnPOnline {
    [CmdletBinding()]
    param()

    $certificateBase64 = [Environment]::GetEnvironmentVariable($CertificateEnvironmentVariable, 'Process')
    if ([string]::IsNullOrWhiteSpace($certificateBase64)) {
        throw "Environment variable '$CertificateEnvironmentVariable' is missing or empty in worker $WorkerId."
    }

    $parameters = @{
        Url                      = $WebUrl
        Tenant                   = $Tenant
        ClientId                 = $ClientId
        CertificateBase64Encoded = $certificateBase64
        ReturnConnection         = $true
    }
    $password = [Environment]::GetEnvironmentVariable($CertificatePasswordEnvironmentVariable, 'Process')
    if (-not [string]::IsNullOrEmpty($password)) {
        $parameters.CertificatePassword = ConvertTo-SecureString -String $password -AsPlainText -Force
    }
    return Connect-PnPOnline @parameters -Verbose:$false
}

function Write-WorkerStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Phase,
        [Parameter(Mandatory)] [int] $ScopesCompleted,
        [Parameter(Mandatory)] [int] $BatchesCompleted,
        [Parameter(Mandatory)] [int] $Retries,
        [Parameter(Mandatory)] [int] $ThrottleEvents,
        [Parameter()] [AllowNull()] [string] $ErrorMessage
    )

    $status = [ordered] @{
        WorkerId        = $WorkerId
        ProcessId       = $PID
        Phase           = $Phase
        ScopesCompleted = $ScopesCompleted
        BatchesCompleted = $BatchesCompleted
        Retries         = $Retries
        ThrottleEvents  = $ThrottleEvents
        TimestampUtc    = (Get-Date).ToUniversalTime().ToString('o')
        Error           = $ErrorMessage
    }
    [System.IO.File]::WriteAllText($StatusPath, ($status | ConvertTo-Json -Compress), [System.Text.UTF8Encoding]::new($false))
}

function Invoke-WorkerPermissionBatch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Descriptors,
        [Parameter(Mandatory)] [object] $Connection
    )

    $requests = [System.Collections.Generic.List[object]]::new()
    if ($Descriptors.Count -eq 0) { return @() }
    $listId = [guid] $Descriptors[0].ListId
    $list = $Connection.Context.Web.Lists.GetById($listId)
    foreach ($descriptor in $Descriptors) {
        if ([guid] $descriptor.ListId -ne $listId) {
            throw "Worker batch contains more than one ListId."
        }
        $item = $list.GetItemById([int] $descriptor.ItemId)
        $item.Retrieve('RoleAssignments')
        [void] $requests.Add([pscustomobject] @{ Descriptor = $descriptor; Item = $item })
    }
    $Connection.Context.ExecuteQuery()

    $assignmentCount = 0
    foreach ($request in $requests) {
        foreach ($assignment in $request.Item.RoleAssignments) {
            $assignment.Retrieve('Member', 'RoleDefinitionBindings')
            $assignmentCount++
        }
    }
    if ($assignmentCount -gt 0) {
        $Connection.Context.ExecuteQuery()
    }

    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($request in $requests) {
        $descriptor = $request.Descriptor
        foreach ($assignment in $request.Item.RoleAssignments) {
            [void] $rows.Add([pscustomobject] [ordered] @{
                SiteName             = $descriptor.SiteName
                SiteUrl              = $descriptor.SiteUrl
                WebUrl               = $descriptor.WebUrl
                WebServerRelativeUrl = $descriptor.WebServerRelativeUrl
                PermissionScopeKey   = $descriptor.PermissionScopeKey
                PermissionScopePath  = $descriptor.PermissionScopePath
                PermissionScopeType  = $descriptor.PermissionScopeType
                AssignmentType       = $descriptor.AssignmentType
                PrincipalName        = $assignment.Member.Title
                PrincipalLoginName   = $assignment.Member.LoginName
                PrincipalType        = ConvertTo-WorkerPrincipalType -Value $assignment.Member.PrincipalType
                Roles                = @($assignment.RoleDefinitionBindings | ForEach-Object { $_.Name }) -join '; '
            })
        }
    }
    return @($rows)
}

$startedAt = Get-Date
$permissionWriter = $null
$completionWriter = $null
$failureWriter = $null
$connection = $null
$scopeCount = 0
$batchCount = 0
$retryEvents = 0
$throttleEvents = 0
$failedScopes = 0
$batch = [System.Collections.Generic.List[object]]::new()

try {
    $permissionWriter = [System.IO.StreamWriter]::new($PermissionPath, $false, [System.Text.UTF8Encoding]::new($false))
    $completionWriter = [System.IO.StreamWriter]::new($CompletionPath, $false, [System.Text.UTF8Encoding]::new($false))
    $failureWriter = [System.IO.StreamWriter]::new($FailurePath, $false, [System.Text.UTF8Encoding]::new($false))
    Write-WorkerStatus -Phase 'Ansluter' -ScopesCompleted 0 -BatchesCompleted 0 -Retries 0 -ThrottleEvents 0
    $connection = Connect-WorkerPnPOnline

    foreach ($line in [System.IO.File]::ReadLines($InputPath)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        [void] $batch.Add(($line | ConvertFrom-Json))
        if ($batch.Count -lt $BatchSize) { continue }

        $descriptors = @($batch)
        $batch.Clear()
        $batchSucceeded = $false
        for ($attempt = 1; $attempt -le ($RetryCount + 1); $attempt++) {
            try {
                Write-WorkerStatus -Phase "Batch $($batchCount + 1), försök $attempt/$($RetryCount + 1)" -ScopesCompleted $scopeCount -BatchesCompleted $batchCount -Retries $retryEvents -ThrottleEvents $throttleEvents
                $rows = @(Invoke-WorkerPermissionBatch -Descriptors $descriptors -Connection $connection)
                foreach ($row in $rows) { $permissionWriter.WriteLine(($row | ConvertTo-Json -Compress -Depth 4)) }
                $permissionWriter.Flush()
                foreach ($descriptor in $descriptors) {
                    $completionWriter.WriteLine(([ordered] @{ PermissionScopeKey = $descriptor.PermissionScopeKey } | ConvertTo-Json -Compress))
                }
                $completionWriter.Flush()
                $scopeCount += $descriptors.Count
                $batchCount++
                $batchSucceeded = $true
                break
            }
            catch {
                $isTransient = Test-IsWorkerTransientError -ErrorRecord $_
                if (Test-IsWorkerThrottleError -ErrorRecord $_) { $throttleEvents++ }
                if ($isTransient -and $attempt -le $RetryCount) {
                    $retryEvents++
                    $delay = [int] ($RetryDelaySeconds * [math]::Pow(2, $attempt - 1))
                    Write-WorkerStatus -Phase "Väntar $delay s före återförsök" -ScopesCompleted $scopeCount -BatchesCompleted $batchCount -Retries $retryEvents -ThrottleEvents $throttleEvents -ErrorMessage $_.Exception.Message
                    Start-Sleep -Seconds $delay
                    $connection = $null
                    $connection = Connect-WorkerPnPOnline
                    continue
                }
                foreach ($descriptor in $descriptors) {
                    $failureWriter.WriteLine(([ordered] @{ PermissionScopeKey=$descriptor.PermissionScopeKey; PermissionScopePath=$descriptor.PermissionScopePath; Error=$_.Exception.Message; Attempts=$attempt } | ConvertTo-Json -Compress))
                }
                $failureWriter.Flush()
                $failedScopes += $descriptors.Count
                break
            }
        }
        if (-not $batchSucceeded) {
            Write-WorkerStatus -Phase 'Fortsätter efter misslyckad batch' -ScopesCompleted $scopeCount -BatchesCompleted $batchCount -Retries $retryEvents -ThrottleEvents $throttleEvents
        }
    }

    if ($batch.Count -gt 0) {
        $descriptors = @($batch)
        $batchSucceeded = $false
        for ($attempt = 1; $attempt -le ($RetryCount + 1); $attempt++) {
            try {
                Write-WorkerStatus -Phase "Sista batchen, försök $attempt/$($RetryCount + 1)" -ScopesCompleted $scopeCount -BatchesCompleted $batchCount -Retries $retryEvents -ThrottleEvents $throttleEvents
                $rows = @(Invoke-WorkerPermissionBatch -Descriptors $descriptors -Connection $connection)
                foreach ($row in $rows) { $permissionWriter.WriteLine(($row | ConvertTo-Json -Compress -Depth 4)) }
                $permissionWriter.Flush()
                foreach ($descriptor in $descriptors) {
                    $completionWriter.WriteLine(([ordered] @{ PermissionScopeKey = $descriptor.PermissionScopeKey } | ConvertTo-Json -Compress))
                }
                $completionWriter.Flush()
                $scopeCount += $descriptors.Count
                $batchCount++
                $batchSucceeded = $true
                break
            }
            catch {
                $isTransient = Test-IsWorkerTransientError -ErrorRecord $_
                if (Test-IsWorkerThrottleError -ErrorRecord $_) { $throttleEvents++ }
                if ($isTransient -and $attempt -le $RetryCount) {
                    $retryEvents++
                    $delay = [int] ($RetryDelaySeconds * [math]::Pow(2, $attempt - 1))
                    Write-WorkerStatus -Phase "Väntar $delay s före återförsök" -ScopesCompleted $scopeCount -BatchesCompleted $batchCount -Retries $retryEvents -ThrottleEvents $throttleEvents -ErrorMessage $_.Exception.Message
                    Start-Sleep -Seconds $delay
                    $connection = $null
                    $connection = Connect-WorkerPnPOnline
                    continue
                }
                foreach ($descriptor in $descriptors) {
                    $failureWriter.WriteLine(([ordered] @{ PermissionScopeKey=$descriptor.PermissionScopeKey; PermissionScopePath=$descriptor.PermissionScopePath; Error=$_.Exception.Message; Attempts=$attempt } | ConvertTo-Json -Compress))
                }
                $failureWriter.Flush()
                $failedScopes += $descriptors.Count
                break
            }
        }
    }

    Write-WorkerStatus -Phase 'Klar' -ScopesCompleted $scopeCount -BatchesCompleted $batchCount -Retries $retryEvents -ThrottleEvents $throttleEvents
    [pscustomobject] [ordered] @{
        WorkerId        = $WorkerId
        ProcessId       = $PID
        ScopesCompleted = $scopeCount
        FailedScopes    = $failedScopes
        Batches         = $batchCount
        RetryEvents     = $retryEvents
        ThrottleEvents  = $throttleEvents
        DurationSeconds = [math]::Round(((Get-Date) - $startedAt).TotalSeconds, 2)
    }
}
catch {
    try { Write-WorkerStatus -Phase 'Kraschad' -ScopesCompleted $scopeCount -BatchesCompleted $batchCount -Retries $retryEvents -ThrottleEvents $throttleEvents -ErrorMessage $_.Exception.Message }
    catch { }
    throw
}
finally {
    foreach ($writer in @($permissionWriter, $completionWriter, $failureWriter)) {
        if ($null -ne $writer) { $writer.Dispose() }
    }
    $connection = $null
}
