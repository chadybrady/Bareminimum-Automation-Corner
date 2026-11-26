#Requires -Version 7.4
#Requires -Modules @{ ModuleName = 'PnP.PowerShell'; ModuleVersion = '3.2.0' }

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Initialize-InventoryCsomLoadHelper {
    <#
    .SYNOPSIS
        Skapar den typade CSOM-hjälparen för metadata och unika behörighetsscope.

    .DESCRIPTION
        Kompilerar en processlokal C#-hjälpare som köar standardegenskaperna,
        ListItemCollectionPosition och HasUniqueRoleAssignments i samma CSOM-
        request. Samlingens egen CSOM-kontext används alltid, vilket förhindrar
        att objekt från en tidigare PnP-kontext blandas med den aktuella.
        Assemblysökvägar hämtas från redan laddade typer och är därför inte
        hårdkodade för Mac eller Windows.

    .EXAMPLE
        Initialize-InventoryCsomLoadHelper

        Returnerar den befintliga eller nykompilerade hjälpartypen.
    #>
    [CmdletBinding()]
    param()

    # V2 undviker att en äldre Add-Type-definition från en tidigare körning i
    # samma pwsh-session återanvänds med den gamla metodsignaturen.
    $existingType = 'SharePointInventory.CsomLoadV2' -as [type]
    if ($null -ne $existingType) {
        return $existingType
    }

    $netstandardAssembly = [AppDomain]::CurrentDomain.GetAssemblies() |
        Where-Object { $_.GetName().Name -eq 'netstandard' } |
        Select-Object -First 1
    if ($null -eq $netstandardAssembly) {
        $netstandardAssembly = [System.Reflection.Assembly]::Load('netstandard')
    }

    $referencePaths = @(
        [Microsoft.SharePoint.Client.ClientContext].Assembly.Location
        [Microsoft.SharePoint.Client.ClientObject].Assembly.Location
        [System.Linq.Enumerable].Assembly.Location
        [System.Linq.Expressions.Expression].Assembly.Location
        $netstandardAssembly.Location
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique

    $typeDefinition = @'
using System;
using System.Linq;
using Microsoft.SharePoint.Client;

namespace SharePointInventory
{
    public static class CsomLoadV2
    {
        public static ClientRuntimeContext QueueListItemsWithPermissions(ListItemCollection items)
        {
            if (items == null)
            {
                throw new ArgumentNullException(nameof(items));
            }

            ClientRuntimeContext context = items.Context;
            context.Load(
                items,
                collection => collection.ListItemCollectionPosition,
                collection => collection.IncludeWithDefaultProperties(
                    item => item.HasUniqueRoleAssignments));
            return context;
        }
    }
}
'@

    Write-Verbose "[$($MyInvocation.MyCommand)] Compiling cross-platform CSOM metadata helper."
    Add-Type -TypeDefinition $typeDefinition -ReferencedAssemblies $referencePaths -ErrorAction Stop
    return ('SharePointInventory.CsomLoadV2' -as [type])
}

function Get-NextInventoryPageSize {
    <#
    .SYNOPSIS
        Beräknar nästa sidstorlek för ett temporärt metadatafel.

    .DESCRIPTION
        Halverar normalt sidstorleken men använder MinimumPageSize på sista
        tillåtna återförsöket. Med standardvärden blir följden
        2000, 1000, 500 och 100.

    .PARAMETER CurrentPageSize
        Sidstorleken som nyss misslyckades.

    .PARAMETER MinimumPageSize
        Minsta tillåtna sidstorlek.

    .PARAMETER Attempt
        Ettbaserat nummer för försöket som nyss misslyckades.

    .PARAMETER MaximumRetryCount
        Totalt antal tillåtna återförsök.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateRange(25, 5000)] [int] $CurrentPageSize,
        [Parameter(Mandatory)] [ValidateRange(25, 5000)] [int] $MinimumPageSize,
        [Parameter(Mandatory)] [ValidateRange(1, 11)] [int] $Attempt,
        [Parameter(Mandatory)] [ValidateRange(0, 10)] [int] $MaximumRetryCount
    )

    if ($Attempt -ge $MaximumRetryCount) {
        return $MinimumPageSize
    }
    return [int] [math]::Max($MinimumPageSize, [math]::Floor($CurrentPageSize / 2))
}

function ConvertTo-Iso8601 {
    <#
    .SYNOPSIS
        Konverterar ett datumvärde till UTC i ISO 8601-format.

    .PARAMETER Value
        Datumvärde från SharePoint.
    #>
    [CmdletBinding()]
    param(
        [Parameter()]
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return $null
    }

    return ([datetime] $Value).ToUniversalTime().ToString('o')
}

function Get-ListItemFieldValue {
    <#
    .SYNOPSIS
        Läser ett fältvärde säkert från ett SharePoint-listelement.

    .PARAMETER ListItem
        Listelementet som innehåller fältet.

    .PARAMETER FieldName
        Fältets interna namn.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $ListItem,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $FieldName
    )

    if ($ListItem.FieldValues.ContainsKey($FieldName)) {
        return $ListItem.FieldValues[$FieldName]
    }

    return $null
}

function Get-PrincipalDisplayValue {
    <#
    .SYNOPSIS
        Formaterar ett person- eller gruppfält för rapportering.

    .PARAMETER Value
        SharePoint-fältvärdet.
    #>
    [CmdletBinding()]
    param(
        [Parameter()]
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return $null
    }

    if ($null -ne $Value.PSObject.Properties['LookupValue']) {
        return [string] $Value.LookupValue
    }

    return [string] $Value
}

function ConvertTo-InventoryPrincipalType {
    <#
    .SYNOPSIS
        Normaliserar SharePoints principaltyp till rapportens stabila begrepp.

    .PARAMETER Value
        PrincipalType-värdet från SharePoint CSOM.
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [AllowNull()] [object] $Value
    )

    switch ([string] $Value) {
        'User'             { return 'Person' }
        'SharePointGroup'  { return 'SharePointGroup' }
        'SecurityGroup'    { return 'EntraGroup' }
        'DistributionList' { return 'EntraGroup' }
        default            { return [string] $Value }
    }
}

function Get-FileSizeBytes {
    <#
    .SYNOPSIS
        Hämtar filstorlek från listelementets storleksfält eller filobjekt.

    .PARAMETER ListItem
        Listelementet som representerar filen.

    .PARAMETER Connection
        PnP-anslutningen som äger listelementet.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $ListItem,

        [Parameter(Mandatory)]
        [object] $Connection
    )

    $sizeValue = Get-ListItemFieldValue -ListItem $ListItem -FieldName 'File_x0020_Size'
    if ($null -ne $sizeValue -and -not [string]::IsNullOrWhiteSpace([string] $sizeValue)) {
        return [int64] $sizeValue
    }

    $null = Get-PnPProperty -ClientObject $ListItem -Property File -Connection $Connection -Verbose:$false
    return [int64] (Get-PnPProperty -ClientObject $ListItem.File -Property Length -Connection $Connection -Verbose:$false)
}

function New-PermissionScopeKey {
    <#
    .SYNOPSIS
        Skapar en stabil nyckel för att koppla filer till behörighetsrader.

    .PARAMETER WebUrl
        Absolut URL till webben.

    .PARAMETER ScopePath
        Serverrelativ sökväg till behörighetsscopen.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $WebUrl,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ScopePath
    )

    return ('{0}|{1}' -f $WebUrl.TrimEnd('/'), $ScopePath.TrimEnd('/'))
}

function Get-ParentServerRelativeUrl {
    <#
    .SYNOPSIS
        Returnerar överliggande serverrelativa mappsökväg.

    .PARAMETER Path
        Serverrelativ fil- eller mappsökväg.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Path
    )

    $lastSlashIndex = $Path.LastIndexOf('/')
    if ($lastSlashIndex -le 0) {
        return '/'
    }

    return $Path.Substring(0, $lastSlashIndex)
}

function New-InventoryFailure {
    <#
    .SYNOPSIS
        Skapar en felrad med ett konsekvent rapportschema.

    .DESCRIPTION
        Alla felposter skapas genom denna funktion så att XLSX-exporten kan läsa
        samma kolumner även när ett värde inte är relevant för felet.

    .PARAMETER SiteName
        Vänligt sajtnamn från konfigurationsfilen.

    .PARAMETER SiteUrl
        URL till den konfigurerade sajten.

    .PARAMETER WebUrl
        URL till aktuell webb, om känd.

    .PARAMETER LibraryTitle
        Aktuellt bibliotek, om känt.

    .PARAMETER Operation
        Namn på operationen som misslyckades.

    .PARAMETER Target
        Sökväg eller resurs som operationen avsåg.

    .PARAMETER RetryAttempts
        Antal genomförda återförsök.

    .PARAMETER PageSize
        Sidstorlek vid felet, om relevant.

    .PARAMETER ErrorMessage
        Felmeddelandet som ska rapporteras.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $SiteName,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $SiteUrl,
        [Parameter()] [AllowNull()] [string] $WebUrl,
        [Parameter()] [AllowNull()] [string] $LibraryTitle,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Operation,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Target,
        [Parameter()] [AllowNull()] [Nullable[int]] $RetryAttempts,
        [Parameter()] [AllowNull()] [Nullable[int]] $PageSize,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $ErrorMessage
    )

    return [pscustomobject] [ordered] @{
        TimestampUtc  = (Get-Date).ToUniversalTime().ToString('o')
        SiteName      = $SiteName
        SiteUrl       = $SiteUrl
        WebUrl        = $WebUrl
        LibraryTitle  = $LibraryTitle
        Operation     = $Operation
        Target        = $Target
        RetryAttempts = $RetryAttempts
        PageSize      = $PageSize
        Error         = $ErrorMessage
    }
}

function Get-PermissionAssignmentsBatch {
    <#
    .SYNOPSIS
        Batchläser rolltilldelningar för en eller flera behörighetsscopes.

    .DESCRIPTION
        Köar RoleAssignments för samtliga scopes och därefter Member samt
        RoleDefinitionBindings för samtliga tilldelningar. Normalt krävs därmed
        två CSOM-frågor per batch i stället för flera frågor per principal.

    .PARAMETER ScopeRequests
        Objekt med egenskaperna SecurableObject och Scope.

    .PARAMETER Connection
        PnP-anslutningen som äger samtliga CSOM-objekt i batchen.

    .PARAMETER SiteName
        Vänligt sajtnamn som skrivs till rapporten.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $ScopeRequests,
        [Parameter(Mandatory)] [object] $Connection,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $SiteName
    )

    $rows = [System.Collections.Generic.List[object]]::new()
    if ($ScopeRequests.Count -eq 0) {
        return $rows
    }

    foreach ($request in $ScopeRequests) {
        $request.SecurableObject.Retrieve('RoleAssignments')
    }
    $Connection.Context.ExecuteQuery()

    $roleAssignmentCount = 0
    foreach ($request in $ScopeRequests) {
        foreach ($roleAssignment in $request.SecurableObject.RoleAssignments) {
            $roleAssignment.Retrieve('Member', 'RoleDefinitionBindings')
            $roleAssignmentCount++
        }
    }
    if ($roleAssignmentCount -gt 0) {
        $Connection.Context.ExecuteQuery()
    }

    foreach ($request in $ScopeRequests) {
        $scope = $request.Scope
        foreach ($roleAssignment in $request.SecurableObject.RoleAssignments) {
            $member = $roleAssignment.Member
            $roleNames = @($roleAssignment.RoleDefinitionBindings | ForEach-Object { $_.Name }) -join '; '
            [void] $rows.Add([pscustomobject] [ordered] @{
                SiteName             = $SiteName
                SiteUrl              = $scope.SiteUrl
                WebUrl               = $scope.WebUrl
                WebServerRelativeUrl = $scope.WebServerRelativeUrl
                PermissionScopeKey   = $scope.Key
                PermissionScopePath  = $scope.Path
                PermissionScopeType  = $scope.Type
                AssignmentType       = $scope.AssignmentType
                PrincipalName        = $member.Title
                PrincipalLoginName   = $member.LoginName
                PrincipalType        = ConvertTo-InventoryPrincipalType -Value $member.PrincipalType
                Roles                = $roleNames
            })
        }
    }
    return $rows
}

function Get-PermissionAssignmentsIndividually {
    <#
    .SYNOPSIS
        Läser scopes individuellt när en batch inte kan slutföras.

    .DESCRIPTION
        Funktionen är en felisolerande reservväg. Den hämtar båda egenskaperna
        för varje rolltilldelning i samma PnP-anrop och returnerar både lyckade
        rader och scopes som misslyckades.

    .PARAMETER ScopeRequests
        Objekt med egenskaperna SecurableObject och Scope.

    .PARAMETER Connection
        PnP-anslutningen för scopen.

    .PARAMETER SiteName
        Vänligt sajtnamn som skrivs till rapporten.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $ScopeRequests,
        [Parameter(Mandatory)] [object] $Connection,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $SiteName
    )

    $rows = [System.Collections.Generic.List[object]]::new()
    $errors = [System.Collections.Generic.List[object]]::new()
    foreach ($request in $ScopeRequests) {
        try {
            $null = Get-PnPProperty -ClientObject $request.SecurableObject -Property RoleAssignments -Connection $Connection -Verbose:$false
            foreach ($roleAssignment in $request.SecurableObject.RoleAssignments) {
                $null = Get-PnPProperty -ClientObject $roleAssignment -Property Member, RoleDefinitionBindings -Connection $Connection -Verbose:$false
                $scope = $request.Scope
                [void] $rows.Add([pscustomobject] [ordered] @{
                    SiteName             = $SiteName
                    SiteUrl              = $scope.SiteUrl
                    WebUrl               = $scope.WebUrl
                    WebServerRelativeUrl = $scope.WebServerRelativeUrl
                    PermissionScopeKey   = $scope.Key
                    PermissionScopePath  = $scope.Path
                    PermissionScopeType  = $scope.Type
                    AssignmentType       = $scope.AssignmentType
                    PrincipalName        = $roleAssignment.Member.Title
                    PrincipalLoginName   = $roleAssignment.Member.LoginName
                    PrincipalType        = ConvertTo-InventoryPrincipalType -Value $roleAssignment.Member.PrincipalType
                    Roles                = @($roleAssignment.RoleDefinitionBindings | ForEach-Object { $_.Name }) -join '; '
                })
            }
        }
        catch {
            [void] $errors.Add([pscustomobject] @{
                Scope = $request.Scope
                Error = $_.Exception.Message
            })
        }
    }

    return [pscustomobject] [ordered] @{
        Rows   = $rows
        Errors = $errors
    }
}

function Invoke-PermissionAssignmentsWithRetry {
    <#
    .SYNOPSIS
        Läser en mindre scope-batch med kontrollerade återförsök.

    .DESCRIPTION
        Används för webb- och biblioteksnivå. Efter uttömda batchförsök används
        den individuella reservvägen så att ett fel kan rapporteras utan att
        metadata för hela webben eller biblioteket går förlorad.

    .PARAMETER ScopeRequests
        Scopes som ska läsas.

    .PARAMETER Connection
        Aktiv PnP-anslutning.

    .PARAMETER Site
        Aktuell sites.csv-rad.

    .PARAMETER LibraryTitle
        Bibliotekstitel eller null för webbscopes.

    .PARAMETER MaximumRetryCount
        Maximalt antal återförsök.

    .PARAMETER BaseRetryDelaySeconds
        Grundfördröjning för exponentiell backoff.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $ScopeRequests,
        [Parameter(Mandatory)] [object] $Connection,
        [Parameter(Mandatory)] [psobject] $Site,
        [Parameter()] [AllowNull()] [string] $LibraryTitle,
        [Parameter(Mandatory)] [ValidateRange(0, 10)] [int] $MaximumRetryCount,
        [Parameter(Mandatory)] [ValidateRange(1, 3600)] [int] $BaseRetryDelaySeconds
    )

    $retryEvents = 0
    for ($attempt = 1; $attempt -le ($MaximumRetryCount + 1); $attempt++) {
        try {
            return [pscustomobject] [ordered] @{
                Rows        = @(Get-PermissionAssignmentsBatch -ScopeRequests $ScopeRequests -Connection $Connection -SiteName $Site.SiteName)
                Failures    = @()
                RetryEvents = $retryEvents
            }
        }
        catch {
            if ((Test-IsTransientInventoryError -ErrorRecord $_) -and $attempt -le $MaximumRetryCount) {
                $retryEvents++
                $delaySeconds = [int] ($BaseRetryDelaySeconds * [math]::Pow(2, $attempt - 1))
                Write-Warning "[$($MyInvocation.MyCommand)] Temporary permission failure. Retrying in $delaySeconds second(s): $($_.Exception.Message)"
                Start-Sleep -Seconds $delaySeconds
                continue
            }

            $fallback = Get-PermissionAssignmentsIndividually -ScopeRequests $ScopeRequests -Connection $Connection -SiteName $Site.SiteName
            $failures = [System.Collections.Generic.List[object]]::new()
            foreach ($permissionError in $fallback.Errors) {
                [void] $failures.Add((New-InventoryFailure -SiteName $Site.SiteName -SiteUrl $Site.SiteUrl -WebUrl $permissionError.Scope.WebUrl -LibraryTitle $LibraryTitle -Operation 'ReadPermissionAssignments' -Target $permissionError.Scope.Path -RetryAttempts ($attempt - 1) -PageSize $null -ErrorMessage $permissionError.Error))
            }
            return [pscustomobject] [ordered] @{
                Rows        = @($fallback.Rows)
                Failures    = @($failures)
                RetryEvents = $retryEvents
            }
        }
    }
}

function Get-EffectivePermissionScope {
    <#
    .SYNOPSIS
        Hittar närmaste unika behörighetsscope för en fil.

    .PARAMETER FilePath
        Filens serverrelativa sökväg.

    .PARAMETER LibraryRootPath
        Dokumentbibliotekets serverrelativa rotsökväg.

    .PARAMETER UniqueItemScopes
        Uppslagstabell över mappar och filer med brutet arv.

    .PARAMETER FallbackScope
        Scopen att använda när biblioteket och dess objekt ärver behörigheter.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $FilePath,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $LibraryRootPath,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.Dictionary[string, object]] $UniqueItemScopes,

        [Parameter(Mandatory)]
        [psobject] $FallbackScope
    )

    $candidatePath = $FilePath
    while ($candidatePath.StartsWith($LibraryRootPath, [System.StringComparison]::OrdinalIgnoreCase)) {
        if ($UniqueItemScopes.ContainsKey($candidatePath)) {
            return $UniqueItemScopes[$candidatePath]
        }

        if ($candidatePath.Equals($LibraryRootPath, [System.StringComparison]::OrdinalIgnoreCase)) {
            break
        }

        $candidatePath = Get-ParentServerRelativeUrl -Path $candidatePath
    }

    return $FallbackScope
}

function New-PermissionScope {
    <#
    .SYNOPSIS
        Skapar standardiserad metadata för en SharePoint-behörighetsscope.

    .PARAMETER SiteUrl
        Rot-URL för den konfigurerade sajten.

    .PARAMETER WebUrl
        URL till webben som innehåller scopen.

    .PARAMETER WebServerRelativeUrl
        Webbens serverrelativa URL.

    .PARAMETER Path
        Scopens serverrelativa URL.

    .PARAMETER Type
        Typ av scope: Web, DocumentLibrary, Folder eller File.

    .PARAMETER IsUnique
        Anger om SharePoint-objektet faktiskt har brutet behörighetsarv.

    .PARAMETER AssignmentType
        Beskriver om rapporterade roller är direkta eller effektiva vid den
        konfigurerade rotwebben.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $SiteUrl,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $WebUrl,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $WebServerRelativeUrl,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Path,
        [Parameter(Mandatory)] [ValidateSet('Web', 'DocumentLibrary', 'Folder', 'File')] [string] $Type,
        [Parameter(Mandatory)] [bool] $IsUnique,
        [Parameter(Mandatory)] [ValidateSet('DirectAtScope', 'InheritedAtConfiguredRoot')] [string] $AssignmentType
    )

    return [pscustomobject] [ordered] @{
        SiteUrl              = $SiteUrl
        WebUrl               = $WebUrl
        WebServerRelativeUrl = $WebServerRelativeUrl
        Path                 = $Path
        Type                 = $Type
        Key                  = New-PermissionScopeKey -WebUrl $WebUrl -ScopePath $Path
        IsUnique             = $IsUnique
        AssignmentType       = $AssignmentType
    }
}

function Update-InventoryDashboard {
    <#
    .SYNOPSIS
        Uppdaterar inventeringens tredelade statusvy i terminalen.

    .PARAMETER State
        Delat tillstånd för den pågående inventeringen.

    .PARAMETER Force
        Uppdaterar omedelbart även om mindre än en sekund har gått.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable] $State,

        [Parameter()]
        [switch] $Force
    )

    if (-not $State.Enabled) {
        # In worker mode the terminal dashboard is disabled, but if a StatusPath is
        # provided we still write a lightweight JSON status file so the pool dashboard
        # can show live progress per site.
        if (-not [string]::IsNullOrWhiteSpace([string] $State.StatusPath)) {
            $now = Get-Date
            # Throttle file writes to once every 5 seconds to avoid excessive I/O.
            if ($Force -or $null -eq $State.LastStatusWriteAt -or ($now - $State.LastStatusWriteAt).TotalSeconds -ge 5) {
                $State.LastStatusWriteAt = $now
                try {
                    $liveFiles = [int64] $State.TotalFiles + [int64] $State.ItemsFetched
                    $statusObj = [ordered] @{
                        SiteName        = $State.SiteName
                        WebUrl          = $State.WebUrl
                        LibraryTitle    = $State.LibraryTitle
                        Phase           = $State.Phase
                        Files           = $liveFiles
                        Scopes          = [int] $State.TotalScopes
                        PermissionRows  = [int] $State.TotalPermissions
                        ItemsFetched    = [int64] $State.ItemsFetched
                        LibraryItemCount = [int64] $State.LibraryItemCount
                        MetadataItemsPerSecond = [double] $State.MetadataItemsPerSecond
                        MetadataEtaSeconds = [double] $State.MetadataEtaSeconds
                        TimestampUtc    = $now.ToUniversalTime().ToString('o')
                        Error           = $null
                    }
                    [System.IO.File]::WriteAllText(
                        [string] $State.StatusPath,
                        ($statusObj | ConvertTo-Json -Compress),
                        [System.Text.UTF8Encoding]::new($false)
                    )
                }
                catch {
                    # Best-effort; never let a status write break the inventory.
                }
            }
        }
        return
    }

    $now = Get-Date
    if (-not $Force -and $null -ne $State.LastProgressAt -and ($now - $State.LastProgressAt).TotalMilliseconds -lt 1000) {
        return
    }
    $State.LastProgressAt = $now

    $elapsed = $now - $State.RunStartedAt
    $elapsedText = '{0:00}:{1:00}:{2:00}' -f [int] $elapsed.TotalHours, $elapsed.Minutes, $elapsed.Seconds
    $sitePercent = if ($State.SiteCount -gt 0) { [math]::Floor((($State.SiteIndex - 1) / $State.SiteCount) * 100) } else { 0 }
    Write-Progress -Id 1 -Activity 'SharePoint-inventering' -Status ("Sajt {0}/{1}: {2} | Filer: {3} | Tid: {4}" -f $State.SiteIndex, $State.SiteCount, $State.SiteName, $State.TotalFiles, $elapsedText) -PercentComplete $sitePercent

    $libraryPercent = if ($State.LibraryCount -gt 0) { [math]::Floor((($State.LibraryIndex - 1) / $State.LibraryCount) * 100) } else { 0 }
    Write-Progress -Id 2 -ParentId 1 -Activity ("Webb: {0}" -f $State.WebUrl) -Status ("Bibliotek {0}/{1}: {2}" -f $State.LibraryIndex, $State.LibraryCount, $State.LibraryTitle) -PercentComplete $libraryPercent

    $itemStatus = "{0} | försök {1}/{2} | sida {3} | hämtade {4}, bearbetade {5}" -f $State.Phase, $State.Attempt, $State.MaxAttempts, $State.CurrentPageSize, $State.ItemsFetched, $State.ItemsProcessed
    if ($State.MetadataActive) {
        $itemStatus += " | metadataanrop $($State.MetadataRequests)"
        if ($State.LastMetadataPageSeconds -gt 0) {
            $itemStatus += (" | senaste {0:N1} s" -f $State.LastMetadataPageSeconds)
        }
        if ($State.MetadataItemsPerSecond -gt 0) {
            $itemStatus += (" | {0:N1} obj/s" -f $State.MetadataItemsPerSecond)
        }
        if ($State.MetadataEtaSeconds -gt 0) {
            $eta = [timespan]::FromSeconds([double] $State.MetadataEtaSeconds)
            $etaText = '{0:00}:{1:00}:{2:00}' -f [int] $eta.TotalHours, $eta.Minutes, $eta.Seconds
            $itemStatus += " | ETA $etaText"
        }
    }
    if ($State.LibraryItemCount -gt 0) {
        $itemPercent = [math]::Min(100, [math]::Floor(([math]::Max($State.ItemsFetched, $State.ItemsProcessed) / $State.LibraryItemCount) * 100))
        $itemStatus += " av ungefär $($State.LibraryItemCount)"
        Write-Progress -Id 3 -ParentId 2 -Activity 'Läser bibliotek' -Status $itemStatus -PercentComplete $itemPercent
    }
    else {
        Write-Progress -Id 3 -ParentId 2 -Activity 'Läser bibliotek' -Status $itemStatus
    }
}

function Complete-InventoryDashboard {
    <#
    .SYNOPSIS
        Tar bort inventeringens statusvy från terminalen.

    .PARAMETER State
        Delat tillstånd för den pågående inventeringen.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable] $State
    )

    if ($State.Enabled) {
        3, 2, 1 | ForEach-Object { Write-Progress -Id $_ -Activity 'SharePoint-inventering' -Completed }
    }
}

function Test-IsTransientInventoryError {
    <#
    .SYNOPSIS
        Avgör om ett fel normalt kan lösas med ett kontrollerat återförsök.

    .PARAMETER ErrorRecord
        Felposten från det misslyckade biblioteket.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    $errorText = $ErrorRecord.Exception.ToString()
    return $errorText -match '(?i)HttpClient\.Timeout|request was canceled|timed out|timeout|too many requests|throttl|\b429\b|\b5\d\d\b|internal server error|service unavailable|bad gateway|gateway timeout|temporar'
}

function Wait-InventoryRetry {
    <#
    .SYNOPSIS
        Väntar inför ett återförsök och uppdaterar dashboarden varje sekund.

    .PARAMETER Seconds
        Antal sekunder att vänta.

    .PARAMETER State
        Delat tillstånd för den pågående inventeringen.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateRange(1, 3600)]
        [int] $Seconds,

        [Parameter(Mandatory)]
        [hashtable] $State
    )

    for ($remaining = $Seconds; $remaining -gt 0; $remaining--) {
        $State.Phase = "Väntar $remaining s före återförsök"
        Update-InventoryDashboard -State $State
        Start-Sleep -Seconds 1
    }
}

function Write-InventoryJournalRecord {
    <#
    .SYNOPSIS
        Skriver en rad filmetadata till den tillfälliga, strömmande journalen.

    .DESCRIPTION
        Journalen används enbart under körningen. Den gör att fullständiga
        bibliotek inte behöver hållas i minnet innan behörighetsscopet för varje
        fil är fastställt.

    .PARAMETER Writer
        Öppen UTF-8-skrivare för journalfilen.

    .PARAMETER Record
        Filmetadata som kan JSON-serialiseras.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.IO.StreamWriter] $Writer,
        [Parameter(Mandatory)] [psobject] $Record
    )

    $Writer.WriteLine(($Record | ConvertTo-Json -Compress -Depth 4))
}

function Get-PermissionWorkerPartitionIndex {
    <#
    .SYNOPSIS
        Returnerar en stabil workerpartition för ett SharePoint-listelement.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateRange(1, [int]::MaxValue)] [int] $ItemId,
        [Parameter(Mandatory)] [ValidateRange(1, 8)] [int] $WorkerCount
    )

    return (($ItemId - 1) % $WorkerCount)
}

function Get-PermissionRowIdentity {
    <#
    .SYNOPSIS
        Skapar en stabil dedupliceringsnyckel för en rolltilldelningsrad.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [psobject] $Row)

    $principal = if (-not [string]::IsNullOrWhiteSpace([string] $Row.PrincipalLoginName)) { $Row.PrincipalLoginName } else { $Row.PrincipalName }
    return ('{0}|{1}|{2}' -f $Row.PermissionScopeKey, $principal, $Row.Roles).ToLowerInvariant()
}

function Get-IncompletePermissionScopeDescriptors {
    <#
    .SYNOPSIS
        Returnerar endast worker-deskriptorer som saknar completion-markör.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $DescriptorPaths,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.HashSet[string]] $CompletedKeys
    )

    $incomplete = [System.Collections.Generic.List[object]]::new()
    foreach ($descriptorPath in $DescriptorPaths) {
        if (-not (Test-Path -LiteralPath $descriptorPath -PathType Leaf)) { continue }
        foreach ($line in [System.IO.File]::ReadLines($descriptorPath)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $descriptor = $line | ConvertFrom-Json
            if (-not $CompletedKeys.Contains([string] $descriptor.PermissionScopeKey)) {
                [void] $incomplete.Add($descriptor)
            }
        }
    }
    return $incomplete
}

function Invoke-LocalPermissionWorkers {
    <#
    .SYNOPSIS
        Kör lokala pwsh-workers och sammanfogar fullständiga behörighetsscopes.

    .DESCRIPTION
        Scope-deskriptorerna partitioneras deterministiskt. Endast enkla JSON-
        värden skrivs till worker-köerna; anslutningar, CSOM-objekt och
        certifikatvärden lämnar aldrig huvudprocessen. Scopes utan completion-
        markör läses en sista gång seriellt i huvudprocessen.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })] [string] $DescriptorJournalPath,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $WorkerPath,
        [Parameter(Mandatory)] [ValidateRange(1, 8)] [int] $WorkerCount,
        [Parameter(Mandatory)] [ValidateRange(1, 100)] [int] $BatchSize,
        [Parameter(Mandatory)] [ValidateRange(0, 10)] [int] $MaximumRetryCount,
        [Parameter(Mandatory)] [ValidateRange(1, 3600)] [int] $BaseRetryDelaySeconds,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $TenantName,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $AppClientId,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CertificateEnvironmentVariableName,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CertificatePasswordEnvironmentVariableName,
        [Parameter(Mandatory)] [object] $Connection,
        [Parameter(Mandatory)] [object] $Library,
        [Parameter(Mandatory)] [psobject] $Site,
        [Parameter(Mandatory)] [object] $Web,
        [Parameter(Mandatory)] [System.IO.StreamWriter] $PermissionJournalWriter,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]] $FailureRows,
        [Parameter(Mandatory)] [hashtable] $ProgressState
    )

    if (-not (Test-Path -LiteralPath $WorkerPath -PathType Leaf)) {
        throw "Permission worker script '$WorkerPath' was not found."
    }

    $permissionStarted = Get-Date
    $workDirectory = "$DescriptorJournalPath.workers"
    $null = New-Item -ItemType Directory -Path $workDirectory -Force
    $partitionWriters = @()
    $partitionCounts = [int[]]::new($WorkerCount)
    $partitionPaths = [string[]]::new($WorkerCount)
    try {
        for ($index = 0; $index -lt $WorkerCount; $index++) {
            $partitionPaths[$index] = Join-Path $workDirectory ("worker-{0}.input.jsonl" -f ($index + 1))
            $partitionWriters += [System.IO.StreamWriter]::new($partitionPaths[$index], $false, [System.Text.UTF8Encoding]::new($false))
        }
        foreach ($line in [System.IO.File]::ReadLines($DescriptorJournalPath)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $descriptor = $line | ConvertFrom-Json
            $partitionIndex = Get-PermissionWorkerPartitionIndex -ItemId ([int] $descriptor.ItemId) -WorkerCount $WorkerCount
            $partitionWriters[$partitionIndex].WriteLine($line)
            $partitionCounts[$partitionIndex]++
        }
    }
    finally {
        foreach ($writer in $partitionWriters) { if ($null -ne $writer) { $writer.Dispose() } }
    }

    $totalScopes = ($partitionCounts | Measure-Object -Sum).Sum
    if ($null -eq $totalScopes) { $totalScopes = 0 }
    if ([int] $totalScopes -eq 0) {
        return [pscustomobject] [ordered] @{
            PermissionRows = 0; WorkersUsed = 0; PermissionBatches = 0
            PermissionWorkerRetries = 0; PermissionThrottleEvents = 0
            PermissionFallbackScopes = 0
            PermissionDurationSeconds = [math]::Round(((Get-Date) - $permissionStarted).TotalSeconds, 2)
        }
    }
    $jobs = [System.Collections.Generic.List[object]]::new()
    $workerFiles = [System.Collections.Generic.List[object]]::new()
    $workerSummaries = [System.Collections.Generic.List[object]]::new()
    $workerRetries = 0
    $throttleEvents = 0
    $permissionBatches = 0
    $workersUsed = 0

    try {
        for ($index = 0; $index -lt $WorkerCount; $index++) {
            if ($partitionCounts[$index] -eq 0) { continue }
            $workerId = $index + 1
            $paths = [pscustomobject] @{
                WorkerId      = $workerId
                Input         = $partitionPaths[$index]
                Permissions   = Join-Path $workDirectory ("worker-$workerId.permissions.jsonl")
                Completions   = Join-Path $workDirectory ("worker-$workerId.completed.jsonl")
                Failures      = Join-Path $workDirectory ("worker-$workerId.failures.jsonl")
                Status        = Join-Path $workDirectory ("worker-$workerId.status.json")
            }
            [void] $workerFiles.Add($paths)
            $argumentList = @(
                $workerId, $paths.Input, $paths.Permissions, $paths.Completions,
                $paths.Failures, $paths.Status, [string] $Web.Url, $TenantName,
                $AppClientId, $CertificateEnvironmentVariableName,
                $CertificatePasswordEnvironmentVariableName, $BatchSize,
                $MaximumRetryCount, $BaseRetryDelaySeconds
            )
            $job = Start-Job -Name ("SPO-Permissions-{0}-{1}" -f $Library.Id, $workerId) -FilePath $WorkerPath -ArgumentList $argumentList -WorkingDirectory $PSScriptRoot
            [void] $jobs.Add($job)
            $workersUsed++
        }

        while (@($jobs | Where-Object State -in @('NotStarted', 'Running')).Count -gt 0) {
            $null = Wait-Job -Job @($jobs) -Any -Timeout 1
            $completedScopes = 0
            $activeWorkers = 0
            $completedWorkers = 0
            $statusRetries = 0
            $statusThrottles = 0
            $statusBatches = 0
            foreach ($job in $jobs) {
                if ($job.State -in @('NotStarted', 'Running')) { $activeWorkers++ } else { $completedWorkers++ }
            }
            foreach ($paths in $workerFiles) {
                if (-not (Test-Path -LiteralPath $paths.Status -PathType Leaf)) { continue }
                try {
                    $status = Get-Content -LiteralPath $paths.Status -Raw | ConvertFrom-Json
                    $completedScopes += [int] $status.ScopesCompleted
                    $statusRetries += [int] $status.Retries
                    $statusThrottles += [int] $status.ThrottleEvents
                    $statusBatches += [int] $status.BatchesCompleted
                }
                catch { }
            }
            $ProgressState.Phase = "Behörigheter: workers $activeWorkers aktiva/$completedWorkers klara, scopes $completedScopes/$totalScopes, batcher $statusBatches, retries $statusRetries, throttling $statusThrottles"
            Update-InventoryDashboard -State $ProgressState -Force
        }

        foreach ($job in $jobs) {
            try {
                foreach ($result in @(Receive-Job -Job $job -ErrorAction SilentlyContinue)) {
                    if ($null -ne $result.PSObject.Properties['WorkerId']) { [void] $workerSummaries.Add($result) }
                }
            }
            catch { }
            if ($job.State -eq 'Failed') {
                Write-Warning "[$($MyInvocation.MyCommand)] Permission worker '$($job.Name)' crashed. Its incomplete scopes will use serial fallback."
            }
        }
    }
    finally {
        foreach ($job in $jobs) {
            if ($job.State -in @('NotStarted', 'Running')) { Stop-Job -Job $job -ErrorAction SilentlyContinue }
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        }
    }

    $summarizedWorkerIds = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($summary in $workerSummaries) {
        [void] $summarizedWorkerIds.Add([int] $summary.WorkerId)
        $workerRetries += [int] $summary.RetryEvents
        $throttleEvents += [int] $summary.ThrottleEvents
        $permissionBatches += [int] $summary.Batches
    }
    foreach ($paths in $workerFiles) {
        if ($summarizedWorkerIds.Contains([int] $paths.WorkerId) -or -not (Test-Path -LiteralPath $paths.Status -PathType Leaf)) { continue }
        try {
            $status = Get-Content -LiteralPath $paths.Status -Raw | ConvertFrom-Json
            $workerRetries += [int] $status.Retries
            $throttleEvents += [int] $status.ThrottleEvents
            $permissionBatches += [int] $status.BatchesCompleted
        }
        catch { }
    }

    $completedKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($paths in $workerFiles) {
        if (-not (Test-Path -LiteralPath $paths.Completions -PathType Leaf)) { continue }
        foreach ($line in [System.IO.File]::ReadLines($paths.Completions)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $completion = $line | ConvertFrom-Json
            [void] $completedKeys.Add([string] $completion.PermissionScopeKey)
        }
    }

    $rowKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $permissionRows = 0
    foreach ($paths in $workerFiles) {
        if (-not (Test-Path -LiteralPath $paths.Permissions -PathType Leaf)) { continue }
        foreach ($line in [System.IO.File]::ReadLines($paths.Permissions)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try { $row = $line | ConvertFrom-Json }
            catch { continue }
            if (-not $completedKeys.Contains([string] $row.PermissionScopeKey)) { continue }
            if ($rowKeys.Add((Get-PermissionRowIdentity -Row $row))) {
                Write-InventoryJournalRecord -Writer $PermissionJournalWriter -Record $row
                $permissionRows++
            }
        }
    }

    $incompleteDescriptors = @(Get-IncompletePermissionScopeDescriptors -DescriptorPaths $partitionPaths -CompletedKeys $completedKeys)

    $fallbackScopes = $incompleteDescriptors.Count
    if ($fallbackScopes -gt 0) {
        Write-Warning "[$($MyInvocation.MyCommand)] $fallbackScopes permission scope(s) were incomplete after workers in '$($Library.Title)'. Running serial fallback."
        $ProgressState.Phase = "Seriell fallback: 0/$fallbackScopes scopes"
        Update-InventoryDashboard -State $ProgressState -Force
    }
    for ($index = 0; $index -lt $incompleteDescriptors.Count; $index++) {
        $descriptor = $incompleteDescriptors[$index]
        $scope = [pscustomobject] @{
            SiteUrl              = $descriptor.SiteUrl
            WebUrl               = $descriptor.WebUrl
            WebServerRelativeUrl = $descriptor.WebServerRelativeUrl
            Path                 = $descriptor.PermissionScopePath
            Type                 = $descriptor.PermissionScopeType
            Key                  = $descriptor.PermissionScopeKey
            IsUnique             = $true
            AssignmentType       = $descriptor.AssignmentType
        }
        $item = $Library.GetItemById([int] $descriptor.ItemId)
        $fallback = Get-PermissionAssignmentsIndividually -ScopeRequests @([pscustomobject] @{ SecurableObject = $item; Scope = $scope }) -Connection $Connection -SiteName $Site.SiteName
        foreach ($row in $fallback.Rows) {
            if ($rowKeys.Add((Get-PermissionRowIdentity -Row $row))) {
                Write-InventoryJournalRecord -Writer $PermissionJournalWriter -Record $row
                $permissionRows++
            }
        }
        foreach ($permissionError in $fallback.Errors) {
            [void] $FailureRows.Add((New-InventoryFailure -SiteName $Site.SiteName -SiteUrl $Site.SiteUrl -WebUrl $Web.Url -LibraryTitle $Library.Title -Operation 'ReadPermissionAssignmentsAfterWorkerFallback' -Target $permissionError.Scope.Path -RetryAttempts $MaximumRetryCount -PageSize $BatchSize -ErrorMessage $permissionError.Error))
        }
        $ProgressState.Phase = "Seriell fallback: $($index + 1)/$fallbackScopes scopes"
        Update-InventoryDashboard -State $ProgressState
    }
    $PermissionJournalWriter.Flush()

    return [pscustomobject] [ordered] @{
        PermissionRows           = $permissionRows
        WorkersUsed              = $workersUsed
        PermissionBatches        = $permissionBatches
        PermissionWorkerRetries  = $workerRetries
        PermissionThrottleEvents = $throttleEvents
        PermissionFallbackScopes = $fallbackScopes
        PermissionDurationSeconds = [math]::Round(((Get-Date) - $permissionStarted).TotalSeconds, 2)
    }
}

function New-InventoryPageViewXml {
    <#
    .SYNOPSIS
        Skapar en tröskelsäker CAML-vy för en sida i ett stort bibliotek.

    .DESCRIPTION
        Vyn använder RecursiveAll och RowLimit men avsiktligt inget Where- eller
        OrderBy-villkor. Fortsättningspositionen hanteras separat med SharePoints
        ListItemCollectionPosition-token.

    .PARAMETER PageSize
        Maximalt antal listelement i sidan.

    .EXAMPLE
        New-InventoryPageViewXml -PageSize 2000

        Returnerar CAML för en ofiltrerad, rekursiv sida med 2 000 element.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateRange(25, 5000)]
        [int] $PageSize
    )

    return "<View Scope='RecursiveAll'><ViewFields><FieldRef Name='ID'/><FieldRef Name='FSObjType'/><FieldRef Name='FileRef'/><FieldRef Name='FileLeafRef'/><FieldRef Name='File_x0020_Size'/><FieldRef Name='Created'/><FieldRef Name='Modified'/><FieldRef Name='Author'/><FieldRef Name='Editor'/></ViewFields><RowLimit Paged='TRUE'>$PageSize</RowLimit></View>"
}

function Invoke-LibraryInventory {
    <#
    .SYNOPSIS
        Inventerar ett dokumentbibliotek till en lokal, tillfällig filjournal.

    .DESCRIPTION
        Metadata tas emot och journalförs sida för sida med SharePoints inbyggda
        pagingtoken. Efter ett temporärt fel fortsätter nästa fråga efter senast
        helt journalförda sida. Unika scope-deskriptorer journalförs samtidigt
        och läses därefter av lokala workers, eller direkt i huvudprocessen när
        PermissionWorkerCount är noll.

    .PARAMETER Site
        Aktuell rad från sites.csv.

    .PARAMETER Web
        SharePoint-webben som innehåller biblioteket.

    .PARAMETER Library
        Dokumentbiblioteket som ska inventeras.

    .PARAMETER FallbackScope
        Närmaste behörighetsscope när biblioteket ärver behörigheter.

    .PARAMETER Connection
        Aktiv PnP-anslutning till webben som innehåller biblioteket.

    .PARAMETER InventoryPageSize
        Initial sidstorlek för den checkpointade listläsningen.

    .PARAMETER ProgressState
        Delat tillstånd för terminaldashboarden.

    .PARAMETER MaximumRetryCount
        Maximalt antal återförsök för aktuell sida.

    .PARAMETER BaseRetryDelaySeconds
        Grundfördröjning för exponentiell backoff.

    .PARAMETER InventoryMinimumPageSize
        Minsta sidstorlek efter temporära fel.

    .PARAMETER JournalPath
        Basnamn för bibliotekets tillfälliga JSONL-journaler.

    .PARAMETER PermissionWorkerCount
        Antal separata lokala pwsh-processer. Noll använder huvudprocessen.

    .PARAMETER PermissionBatchSize
        Antal unika scopes per workerbatch.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [psobject] $Site,
        [Parameter(Mandatory)] [object] $Web,
        [Parameter(Mandatory)] [object] $Library,
        [Parameter(Mandatory)] [psobject] $FallbackScope,
        [Parameter(Mandatory)] [object] $Connection,
        [Parameter(Mandatory)] [ValidateRange(25, 5000)] [int] $InventoryPageSize,
        [Parameter(Mandatory)] [ValidateRange(0, 10)] [int] $MaximumRetryCount,
        [Parameter(Mandatory)] [ValidateRange(1, 3600)] [int] $BaseRetryDelaySeconds,
        [Parameter(Mandatory)] [ValidateRange(25, 5000)] [int] $InventoryMinimumPageSize,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $JournalPath,
        [Parameter(Mandatory)] [hashtable] $ProgressState,
        [Parameter(Mandatory)] [ValidateRange(0, 8)] [int] $PermissionWorkerCount,
        [Parameter(Mandatory)] [ValidateRange(1, 100)] [int] $PermissionBatchSize,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $TenantName,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $AppClientId,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CertificateEnvironmentVariableName,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CertificatePasswordEnvironmentVariableName,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $PermissionWorkerPath
    )

    # Lazy CSOM type compilation: guaranteed to run after a PnP connection exists.
    [void] (Initialize-InventoryCsomLoadHelper)

    $startedAt = Get-Date
    $failureRows = [System.Collections.Generic.List[object]]::new()
    $uniqueFolderScopes = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $counters = @{ Files = 0; Scopes = 0; Permissions = 0; Items = 0; RetryEvents = 0; MetadataRequests = 0 }
    $rawJournalPath = "$JournalPath.raw"
    $permissionJournalPath = "$JournalPath.permissions"
    $scopeJournalPath = "$JournalPath.scopes"
    $descriptorJournalPath = "$JournalPath.permission-work.jsonl"
    $rawJournalWriter = $null
    $permissionJournalWriter = $null
    $scopeJournalWriter = $null
    $descriptorJournalWriter = $null
    $mainPermissionDurationSeconds = 0.0
    $metadataStartedAt = $null
    $metadataDurationSeconds = 0.0
    $metadataItemsPerSecond = 0.0
    $permissionMetrics = [pscustomobject] [ordered] @{
        PermissionRows = 0; WorkersUsed = 0; PermissionBatches = 0
        PermissionWorkerRetries = 0; PermissionThrottleEvents = 0
        PermissionFallbackScopes = 0; PermissionDurationSeconds = 0.0
    }

    $null = Get-PnPProperty -ClientObject $Library -Property RootFolder -Connection $Connection -Verbose:$false
    $libraryRootPath = [string] $Library.RootFolder.ServerRelativeUrl
    if ([bool] $Library.HasUniqueRoleAssignments) {
        $libraryScope = New-PermissionScope -SiteUrl $Site.SiteUrl -WebUrl $Web.Url -WebServerRelativeUrl $Web.ServerRelativeUrl -Path $libraryRootPath -Type 'DocumentLibrary' -IsUnique $true -AssignmentType 'DirectAtScope'
    }
    else {
        $libraryScope = $FallbackScope
    }
    $ProgressState.Phase = 'Hämtar listelement'
    $ProgressState.ItemsFetched = 0
    $ProgressState.ItemsProcessed = 0
    $ProgressState.LibraryItemCount = [int] $Library.ItemCount
    $ProgressState.CurrentPageSize = $InventoryPageSize
    $ProgressState.MetadataActive = $false
    $ProgressState.MetadataStartedAt = $null
    $ProgressState.MetadataRequests = 0
    $ProgressState.MetadataItemsPerSecond = 0.0
    $ProgressState.MetadataEtaSeconds = 0.0
    $ProgressState.LastMetadataPageSeconds = 0.0
    $ProgressState.MetadataDurationSeconds = 0.0
    Update-InventoryDashboard -State $ProgressState -Force

    try {
        $rawJournalWriter = [System.IO.StreamWriter]::new($rawJournalPath, $false, [System.Text.UTF8Encoding]::new($false))
        $permissionJournalWriter = [System.IO.StreamWriter]::new($permissionJournalPath, $false, [System.Text.UTF8Encoding]::new($false))
        $scopeJournalWriter = [System.IO.StreamWriter]::new($scopeJournalPath, $false, [System.Text.UTF8Encoding]::new($false))
        if ($PermissionWorkerCount -gt 0) {
            $descriptorJournalWriter = [System.IO.StreamWriter]::new($descriptorJournalPath, $false, [System.Text.UTF8Encoding]::new($false))
        }

        if ([bool] $Library.HasUniqueRoleAssignments) {
            Write-InventoryJournalRecord -Writer $scopeJournalWriter -Record $libraryScope
            $counters.Scopes++
            $permissionOperationStarted = Get-Date
            $libraryPermissionResult = Invoke-PermissionAssignmentsWithRetry -ScopeRequests @([pscustomobject] @{ SecurableObject = $Library; Scope = $libraryScope }) -Connection $Connection -Site $Site -LibraryTitle $Library.Title -MaximumRetryCount $MaximumRetryCount -BaseRetryDelaySeconds $BaseRetryDelaySeconds
            $mainPermissionDurationSeconds += ((Get-Date) - $permissionOperationStarted).TotalSeconds
            foreach ($row in $libraryPermissionResult.Rows) {
                Write-InventoryJournalRecord -Writer $permissionJournalWriter -Record $row
                $counters.Permissions++
            }
            foreach ($failure in $libraryPermissionResult.Failures) { [void] $failureRows.Add($failure) }
            $counters.RetryEvents += $libraryPermissionResult.RetryEvents
            $ProgressState.LibraryRetryEvents = $counters.RetryEvents
        }

        $checkpointState = @{ LastCommittedId = 0; PagingInfo = $null }
        $currentPageSize = $InventoryPageSize
        $retryState = @{ Attempt = 0; UseIndividualPermissions = $false; PermissionRetryAttempts = 0; FailurePhase = 'ListPage' }
        $metadataStartedAt = Get-Date
        $ProgressState.MetadataActive = $true
        $ProgressState.MetadataStartedAt = $metadataStartedAt
        $inventoryCompleted = $false
        while (-not $inventoryCompleted) {
            $retryState.Attempt++
            $ProgressState.Attempt = $retryState.Attempt
            $ProgressState.CurrentPageSize = $currentPageSize
            $ProgressState.Phase = if ([string]::IsNullOrWhiteSpace([string] $checkpointState.PagingInfo)) { 'Hämtar första sidan' } else { "Fortsätter efter färdig sida (senaste ID $($checkpointState.LastCommittedId))" }
            Update-InventoryDashboard -State $ProgressState -Force

            try {
                $retryState.FailurePhase = 'ListPage'
                $camlQuery = [Microsoft.SharePoint.Client.CamlQuery]::new()
                $camlQuery.ViewXml = New-InventoryPageViewXml -PageSize $currentPageSize
                if (-not [string]::IsNullOrWhiteSpace([string] $checkpointState.PagingInfo)) {
                    $pagingPosition = [Microsoft.SharePoint.Client.ListItemCollectionPosition]::new()
                    $pagingPosition.PagingInfo = [string] $checkpointState.PagingInfo
                    $camlQuery.ListItemCollectionPosition = $pagingPosition
                }

                $pageRequestStartedAt = Get-Date
                $pageItems = $Library.GetItems($camlQuery)
                # ClientObject-instansen äger sin CSOM-kontext. Efter lokala
                # permission-workers kan PnP-anslutningens Context-referens vara en
                # annan wrapper än den som biblioteket/samlingen skapades med.
                $pageContext = [SharePointInventory.CsomLoadV2]::QueueListItemsWithPermissions($pageItems)
                $counters.MetadataRequests++
                $ProgressState.MetadataRequests = $counters.MetadataRequests
                $pageContext.ExecuteQuery()
                $ProgressState.LastMetadataPageSeconds = [math]::Round(((Get-Date) - $pageRequestStartedAt).TotalSeconds, 2)
                if ($pageItems.Count -eq 0) {
                    $inventoryCompleted = $true
                    continue
                }

                $nextPagingInfo = if ($null -ne $pageItems.ListItemCollectionPosition) { [string] $pageItems.ListItemCollectionPosition.PagingInfo } else { $null }
                $projectedItemCount = [int64] $counters.Items + [int64] $pageItems.Count
                if (
                    [string]::IsNullOrWhiteSpace([string] $nextPagingInfo) -and
                    $pageItems.Count -ge $currentPageSize -and
                    [int64] $Library.ItemCount -gt $projectedItemCount
                ) {
                    throw "SharePoint returned a full page of $($pageItems.Count) items without a paging token although the library reports $($Library.ItemCount) items. Refusing to export a truncated inventory."
                }
                $pageFiles = [System.Collections.Generic.List[object]]::new()
                $pageScopes = [System.Collections.Generic.List[object]]::new()
                $pageFolderScopes = [System.Collections.Generic.List[object]]::new()
                $pagePermissionDescriptors = [System.Collections.Generic.List[object]]::new()
                $scopeRequests = [System.Collections.Generic.List[object]]::new()

                $ProgressState.ItemsFetched = $counters.Items + $pageItems.Count
                $ProgressState.Phase = if ($PermissionWorkerCount -gt 0) {
                    "Analyserar metadata: $($pageItems.Count) objekt (workers startar efter sista sidan)"
                }
                else {
                    "Analyserar sida med $($pageItems.Count) objekt"
                }
                Update-InventoryDashboard -State $ProgressState

                foreach ($item in $pageItems) {
                    $objectType = [int] (Get-ListItemFieldValue -ListItem $item -FieldName 'FSObjType')
                    $itemPath = [string] (Get-ListItemFieldValue -ListItem $item -FieldName 'FileRef')
                    if ([string]::IsNullOrWhiteSpace($itemPath)) { continue }

                    $directScope = $null
                    if ([bool] $item.HasUniqueRoleAssignments) {
                        $itemScopeType = if ($objectType -eq 0) { 'File' } else { 'Folder' }
                        $directScope = New-PermissionScope -SiteUrl $Site.SiteUrl -WebUrl $Web.Url -WebServerRelativeUrl $Web.ServerRelativeUrl -Path $itemPath -Type $itemScopeType -IsUnique $true -AssignmentType 'DirectAtScope'
                        [void] $pageScopes.Add($directScope)
                        if ($itemScopeType -eq 'Folder') { [void] $pageFolderScopes.Add($directScope) }
                        if ($PermissionWorkerCount -gt 0) {
                            [void] $pagePermissionDescriptors.Add([pscustomobject] [ordered] @{
                                SiteName                 = $Site.SiteName
                                SiteUrl                  = $Site.SiteUrl
                                WebUrl                   = $Web.Url
                                WebServerRelativeUrl     = $Web.ServerRelativeUrl
                                ListId                   = [string] $Library.Id
                                LibraryTitle             = $Library.Title
                                ItemId                   = [int] $item.Id
                                PermissionScopeKey       = $directScope.Key
                                PermissionScopePath      = $directScope.Path
                                PermissionScopeType      = $directScope.Type
                                AssignmentType           = $directScope.AssignmentType
                            })
                        }
                        else {
                            [void] $scopeRequests.Add([pscustomobject] @{ SecurableObject = $item; Scope = $directScope })
                        }
                    }

                    if ($objectType -eq 0) {
                        [void] $pageFiles.Add([pscustomobject] [ordered] @{
                            FileName        = [string] (Get-ListItemFieldValue -ListItem $item -FieldName 'FileLeafRef')
                            Path            = $itemPath
                            CreatedUtc      = ConvertTo-Iso8601 -Value (Get-ListItemFieldValue -ListItem $item -FieldName 'Created')
                            ModifiedUtc     = ConvertTo-Iso8601 -Value (Get-ListItemFieldValue -ListItem $item -FieldName 'Modified')
                            CreatedBy       = Get-PrincipalDisplayValue -Value (Get-ListItemFieldValue -ListItem $item -FieldName 'Author')
                            ModifiedBy      = Get-PrincipalDisplayValue -Value (Get-ListItemFieldValue -ListItem $item -FieldName 'Editor')
                            SizeBytes       = Get-FileSizeBytes -ListItem $item -Connection $Connection
                            DirectScopeKey  = if ($null -ne $directScope) { $directScope.Key } else { $null }
                            DirectScopePath = if ($null -ne $directScope) { $directScope.Path } else { $null }
                            DirectScopeType = if ($null -ne $directScope) { $directScope.Type } else { $null }
                        })
                    }
                }

                $pagePermissionRows = @()
                if ($scopeRequests.Count -gt 0) {
                    $permissionOperationStarted = Get-Date
                    $ProgressState.Phase = if ($retryState.UseIndividualPermissions) { "Läser $($scopeRequests.Count) behörighetsscopes individuellt" } else { "Batchläser $($scopeRequests.Count) unika behörighetsscopes" }
                    Update-InventoryDashboard -State $ProgressState -Force
                    $retryState.FailurePhase = 'PermissionBatch'
                    if ($retryState.UseIndividualPermissions) {
                        $fallback = Get-PermissionAssignmentsIndividually -ScopeRequests @($scopeRequests) -Connection $Connection -SiteName $Site.SiteName
                        $pagePermissionRows = @($fallback.Rows)
                        foreach ($permissionError in $fallback.Errors) {
                            [void] $failureRows.Add((New-InventoryFailure -SiteName $Site.SiteName -SiteUrl $Site.SiteUrl -WebUrl $Web.Url -LibraryTitle $Library.Title -Operation 'ReadPermissionAssignments' -Target $permissionError.Scope.Path -RetryAttempts $retryState.PermissionRetryAttempts -PageSize $currentPageSize -ErrorMessage $permissionError.Error))
                        }
                    }
                    else {
                        $pagePermissionRows = @(Get-PermissionAssignmentsBatch -ScopeRequests @($scopeRequests) -Connection $Connection -SiteName $Site.SiteName)
                    }
                    $mainPermissionDurationSeconds += ((Get-Date) - $permissionOperationStarted).TotalSeconds
                }

                foreach ($file in $pageFiles) { Write-InventoryJournalRecord -Writer $rawJournalWriter -Record $file }
                foreach ($scope in $pageScopes) { Write-InventoryJournalRecord -Writer $scopeJournalWriter -Record $scope }
                foreach ($descriptor in $pagePermissionDescriptors) { Write-InventoryJournalRecord -Writer $descriptorJournalWriter -Record $descriptor }
                foreach ($row in $pagePermissionRows) { Write-InventoryJournalRecord -Writer $permissionJournalWriter -Record $row }
                foreach ($folderScope in $pageFolderScopes) { $uniqueFolderScopes[$folderScope.Path] = $folderScope }

                $pageLastId = ($pageItems | ForEach-Object { [int] (Get-ListItemFieldValue -ListItem $_ -FieldName 'ID') } | Measure-Object -Maximum).Maximum
                if ($null -ne $pageLastId) { $checkpointState.LastCommittedId = [int] $pageLastId }
                $checkpointState.PagingInfo = $nextPagingInfo
                $counters.Files += $pageFiles.Count
                $counters.Scopes += $pageScopes.Count
                $counters.Permissions += $pagePermissionRows.Count
                $counters.Items += $pageItems.Count
                $metadataElapsedSeconds = [math]::Max(0.001, ((Get-Date) - $metadataStartedAt).TotalSeconds)
                $metadataItemsPerSecond = $counters.Items / $metadataElapsedSeconds
                $remainingItems = [math]::Max(0, ([int64] $Library.ItemCount - [int64] $counters.Items))
                $ProgressState.ItemsFetched = $counters.Items
                $ProgressState.ItemsProcessed = $counters.Items
                $ProgressState.MetadataItemsPerSecond = [math]::Round($metadataItemsPerSecond, 2)
                $ProgressState.MetadataEtaSeconds = if ($metadataItemsPerSecond -gt 0) { [math]::Round(($remainingItems / $metadataItemsPerSecond), 0) } else { 0 }
                $ProgressState.Phase = "Sida klar till ID $($checkpointState.LastCommittedId)"
                Update-InventoryDashboard -State $ProgressState -Force
                $inventoryCompleted = [string]::IsNullOrWhiteSpace([string] $nextPagingInfo)
                $retryState.Attempt = 0
                $retryState.PermissionRetryAttempts = 0
                $retryState.FailurePhase = 'ListPage'
            }
            catch {
                $isTransient = Test-IsTransientInventoryError -ErrorRecord $_
                if ($isTransient -and $retryState.Attempt -le $MaximumRetryCount) {
                    $counters.RetryEvents++
                    $ProgressState.LibraryRetryEvents = $counters.RetryEvents
                    if ($retryState.FailurePhase -eq 'PermissionBatch') {
                        $retryState.PermissionRetryAttempts++
                    }
                    $nextPageSize = Get-NextInventoryPageSize -CurrentPageSize $currentPageSize -MinimumPageSize $InventoryMinimumPageSize -Attempt $retryState.Attempt -MaximumRetryCount $MaximumRetryCount
                    $delaySeconds = [int] ($BaseRetryDelaySeconds * [math]::Pow(2, $retryState.Attempt - 1))
                    Write-Warning "[$($MyInvocation.MyCommand)] Temporary $($retryState.FailurePhase) failure in '$($Library.Title)'. Continuing from the last committed paging token (latest ID $($checkpointState.LastCommittedId)) in $delaySeconds second(s), page size $nextPageSize. Error: $($_.Exception.Message)"
                    $currentPageSize = $nextPageSize
                    $ProgressState.CurrentPageSize = $nextPageSize
                    Wait-InventoryRetry -Seconds $delaySeconds -State $ProgressState
                    continue
                }

                if ($retryState.FailurePhase -eq 'PermissionBatch' -and -not $retryState.UseIndividualPermissions) {
                    Write-Warning "[$($MyInvocation.MyCommand)] Permission batch failed in '$($Library.Title)'. Using individual scope reads for the remainder of this library."
                    $retryState.UseIndividualPermissions = $true
                    $retryState.Attempt = 0
                    continue
                }
                throw
            }
        }

        $metadataDurationSeconds = [math]::Round(((Get-Date) - $metadataStartedAt).TotalSeconds, 2)
        $metadataItemsPerSecond = if ($metadataDurationSeconds -gt 0) { [math]::Round(($counters.Items / $metadataDurationSeconds), 2) } else { 0.0 }
        $ProgressState.MetadataActive = $false
        $ProgressState.MetadataEtaSeconds = 0
        $ProgressState.MetadataDurationSeconds = $metadataDurationSeconds

        if ($PermissionWorkerCount -gt 0) {
            $descriptorJournalWriter.Flush()
            $descriptorJournalWriter.Dispose()
            $descriptorJournalWriter = $null
            $ProgressState.Phase = 'Startar lokala behörighetsworkers'
            Update-InventoryDashboard -State $ProgressState -Force
            $permissionMetrics = Invoke-LocalPermissionWorkers -DescriptorJournalPath $descriptorJournalPath -WorkerPath $PermissionWorkerPath -WorkerCount $PermissionWorkerCount -BatchSize $PermissionBatchSize -MaximumRetryCount $MaximumRetryCount -BaseRetryDelaySeconds $BaseRetryDelaySeconds -TenantName $TenantName -AppClientId $AppClientId -CertificateEnvironmentVariableName $CertificateEnvironmentVariableName -CertificatePasswordEnvironmentVariableName $CertificatePasswordEnvironmentVariableName -Connection $Connection -Library $Library -Site $Site -Web $Web -PermissionJournalWriter $permissionJournalWriter -FailureRows $failureRows -ProgressState $ProgressState
            $counters.Permissions += $permissionMetrics.PermissionRows
            $counters.RetryEvents += $permissionMetrics.PermissionWorkerRetries
            $ProgressState.LibraryRetryEvents = $counters.RetryEvents
        }
    }
    finally {
        foreach ($writer in @($rawJournalWriter, $permissionJournalWriter, $scopeJournalWriter, $descriptorJournalWriter)) {
            if ($null -ne $writer) { $writer.Dispose() }
        }
    }

    $finalJournalWriter = $null
    try {
        $finalJournalWriter = [System.IO.StreamWriter]::new($JournalPath, $false, [System.Text.UTF8Encoding]::new($false))
        foreach ($line in [System.IO.File]::ReadLines($rawJournalPath)) {
            if ([string]::IsNullOrWhiteSpace($line)) {
                continue
            }
            $file = $line | ConvertFrom-Json
            if (-not [string]::IsNullOrWhiteSpace([string] $file.DirectScopeKey)) {
                $effectiveScope = [pscustomobject] @{
                    Key = $file.DirectScopeKey; Path = $file.DirectScopePath; Type = $file.DirectScopeType
                }
            }
            else {
                $effectiveScope = Get-EffectivePermissionScope -FilePath $file.Path -LibraryRootPath $libraryRootPath -UniqueItemScopes $uniqueFolderScopes -FallbackScope $libraryScope
            }
            $isDirectAtFile = $effectiveScope.Type -eq 'File'
            Write-InventoryJournalRecord -Writer $finalJournalWriter -Record ([pscustomobject] [ordered] @{
                SiteName                 = $Site.SiteName
                SiteUrl                  = $Site.SiteUrl
                WebUrl                   = $Web.Url
                WebServerRelativeUrl     = $Web.ServerRelativeUrl
                LibraryTitle             = $Library.Title
                LibraryServerRelativeUrl = $libraryRootPath
                FileName                 = $file.FileName
                ServerRelativeUrl        = $file.Path
                SizeBytes                = [int64] $file.SizeBytes
                SizeMiB                  = [math]::Round(([int64] $file.SizeBytes / 1MB), 2)
                CreatedUtc               = $file.CreatedUtc
                ModifiedUtc              = $file.ModifiedUtc
                CreatedBy                = $file.CreatedBy
                ModifiedBy               = $file.ModifiedBy
                PermissionScopeKey       = $effectiveScope.Key
                PermissionScopePath      = $effectiveScope.Path
                PermissionScopeType      = $effectiveScope.Type
                PermissionSource         = if ($isDirectAtFile) { 'DirectOnFile' } else { "InheritedFrom$($effectiveScope.Type)" }
            })
        }
    }
    finally {
        if ($null -ne $finalJournalWriter) {
            $finalJournalWriter.Dispose()
        }
        if (Test-Path -LiteralPath $rawJournalPath) {
            Remove-Item -LiteralPath $rawJournalPath -Force
        }
    }

    return [pscustomobject] [ordered] @{
        LibraryTitle    = $Library.Title
        LibraryUrl      = $libraryRootPath
        FileJournalPath = $JournalPath
        PermissionJournalPath = $permissionJournalPath
        ScopeJournalPath = $scopeJournalPath
        Failures        = $failureRows
        FileCount       = $counters.Files
        PermissionCount = $counters.Permissions
        FailureCount    = $failureRows.Count
        PermissionScopes = $counters.Scopes
        ItemsProcessed  = $ProgressState.ItemsProcessed
        RetryEvents     = $counters.RetryEvents
        InitialPageSize = $InventoryPageSize
        FinalPageSize   = $currentPageSize
        MetadataRequests = $counters.MetadataRequests
        MetadataDurationSeconds = $metadataDurationSeconds
        MetadataItemsPerSecond = $metadataItemsPerSecond
        PermissionWorkers = $permissionMetrics.WorkersUsed
        PermissionBatches = $permissionMetrics.PermissionBatches
        PermissionWorkerRetries = $permissionMetrics.PermissionWorkerRetries
        PermissionThrottleEvents = $permissionMetrics.PermissionThrottleEvents
        PermissionFallbackScopes = $permissionMetrics.PermissionFallbackScopes
        PermissionDurationSeconds = [math]::Round(($mainPermissionDurationSeconds + $permissionMetrics.PermissionDurationSeconds), 2)
        DurationSeconds = [math]::Round(((Get-Date) - $startedAt).TotalSeconds, 2)
    }
}

function Invoke-WebInventory {
    <#
    .SYNOPSIS
        Inventerar en webb, dess dokumentbibliotek och unika behörighetsscopes.

    .PARAMETER Site
        Aktuell rad från sites.csv.

    .PARAMETER WebUrl
        URL till webben som ska inventeras.

    .PARAMETER InheritedWebScope
        Närmaste behörighetsscope från en överliggande webb.

    .PARAMETER IsConfiguredRootWeb
        Anger om WebUrl är den uttryckligen konfigurerade sajtroten.

    .PARAMETER CertificateBase64
        Base64-kodat PFX-certifikat, hämtat från processens miljövariabel.

    .PARAMETER TenantName
        Entra-tenant som används för PnP-anslutningen.

    .PARAMETER AppClientId
        Klient-id för appregistreringen.

    .PARAMETER CertificatePassword
        Valfritt lösenord till PFX-certifikatet som SecureString.

    .PARAMETER InventoryPageSize
        Initial sidstorlek för dokumentbibliotek.

    .PARAMETER MaximumRetryCount
        Maximalt antal återförsök per checkpointad sida.

    .PARAMETER BaseRetryDelaySeconds
        Grundfördröjning för exponentiell backoff.

    .PARAMETER InventoryMinimumPageSize
        Minsta sidstorlek efter ett temporärt fel.

    .PARAMETER ScanHiddenLibraries
        Anger om dolda dokumentbibliotek ska inventeras.

    .PARAMETER ProgressState
        Delat tillstånd för terminaldashboarden.

    .PARAMETER StagingPath
        Katalog för tillfälliga JSONL-journaler.

    .PARAMETER FileJournalPaths
        Delad lista som tar emot färdiga filjournaler.

    .PARAMETER PermissionJournalPaths
        Delad lista som tar emot färdiga behörighetsjournaler.

    .PARAMETER ScopeJournalPaths
        Delad lista som tar emot färdiga scopejournaler.

    .PARAMETER FailureRows
        Delad lista som tar emot enhetligt formaterade felrader.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [psobject] $Site,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $WebUrl,
        [Parameter()] [AllowNull()] [psobject] $InheritedWebScope,
        [Parameter(Mandatory)] [bool] $IsConfiguredRootWeb,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $TenantName,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $AppClientId,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CertificateBase64,
        [Parameter()] [AllowNull()] [securestring] $CertificatePassword,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CertificateEnvironmentVariableName,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $CertificatePasswordEnvironmentVariableName,
        [Parameter(Mandatory)] [ValidateRange(25, 5000)] [int] $InventoryPageSize,
        [Parameter(Mandatory)] [ValidateRange(0, 10)] [int] $MaximumRetryCount,
        [Parameter(Mandatory)] [ValidateRange(1, 3600)] [int] $BaseRetryDelaySeconds,
        [Parameter(Mandatory)] [ValidateRange(25, 5000)] [int] $InventoryMinimumPageSize,
        [Parameter(Mandatory)] [ValidateRange(0, 8)] [int] $PermissionWorkerCount,
        [Parameter(Mandatory)] [ValidateRange(1, 100)] [int] $PermissionBatchSize,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $PermissionWorkerPath,
        [Parameter(Mandatory)] [bool] $ScanHiddenLibraries,
        [Parameter(Mandatory)] [hashtable] $ProgressState,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $StagingPath,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[string]] $FileJournalPaths,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[string]] $PermissionJournalPaths,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[string]] $ScopeJournalPaths,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]] $FailureRows
    )

    $connection = $null
    $webStart = Get-Date
    $fileCount = 0
    $libraryCount = 0
    $scopeCount = 0
    $permissionCount = 0
    $retryEventCount = 0
    $permissionBatchCount = 0
    $permissionWorkerRetryCount = 0
    $permissionThrottleEventCount = 0
    $permissionFallbackScopeCount = 0
    $permissionDurationSeconds = 0.0
    $metadataRequestCount = 0
    $metadataDurationSeconds = 0.0
    $metadataItemCount = 0
    $libraryResults = [System.Collections.Generic.List[object]]::new()

    try {
        Write-Verbose "[$($MyInvocation.MyCommand)] Connecting to '$WebUrl'."
        $ProgressState.Phase = "Ansluter till $WebUrl"
        Update-InventoryDashboard -State $ProgressState -Force
        $connectionParameters = @{
            Url                      = $WebUrl
            ClientId                 = $AppClientId
            Tenant                   = $TenantName
            CertificateBase64Encoded = $CertificateBase64
            ReturnConnection         = $true
        }
        if ($null -ne $CertificatePassword) {
            $connectionParameters.CertificatePassword = $CertificatePassword
        }
        $connection = Connect-PnPOnline @connectionParameters -Verbose:$false

        $ProgressState.Phase = 'Läser webbegenskaper'
        Update-InventoryDashboard -State $ProgressState -Force
        $web = Get-PnPWeb -Includes Url, ServerRelativeUrl, HasUniqueRoleAssignments -Connection $connection -Verbose:$false
        $webHasUniquePermissions = [bool] $web.HasUniqueRoleAssignments
        if ($IsConfiguredRootWeb -or $webHasUniquePermissions) {
            $assignmentType = if ($webHasUniquePermissions) { 'DirectAtScope' } else { 'InheritedAtConfiguredRoot' }
            $webScope = New-PermissionScope -SiteUrl $Site.SiteUrl -WebUrl $web.Url -WebServerRelativeUrl $web.ServerRelativeUrl -Path $web.ServerRelativeUrl -Type 'Web' -IsUnique $webHasUniquePermissions -AssignmentType $assignmentType
            $webJournalBase = Join-Path -Path $StagingPath -ChildPath ('web-{0}' -f ([guid]::NewGuid().ToString('N')))
            $webScopeJournalPath = "$webJournalBase.scopes"
            $webPermissionJournalPath = "$webJournalBase.permissions"
            $scopeWriter = $null
            $permissionWriter = $null
            try {
                $ProgressState.Phase = 'Läser webbscope'
                Update-InventoryDashboard -State $ProgressState -Force
                $scopeWriter = [System.IO.StreamWriter]::new($webScopeJournalPath, $false, [System.Text.UTF8Encoding]::new($false))
                Write-InventoryJournalRecord -Writer $scopeWriter -Record $webScope
                $permissionResult = Invoke-PermissionAssignmentsWithRetry -ScopeRequests @([pscustomobject] @{ SecurableObject = $web; Scope = $webScope }) -Connection $connection -Site $Site -LibraryTitle $null -MaximumRetryCount $MaximumRetryCount -BaseRetryDelaySeconds $BaseRetryDelaySeconds
                $permissionWriter = [System.IO.StreamWriter]::new($webPermissionJournalPath, $false, [System.Text.UTF8Encoding]::new($false))
                foreach ($row in $permissionResult.Rows) { Write-InventoryJournalRecord -Writer $permissionWriter -Record $row }
                foreach ($failure in $permissionResult.Failures) { [void] $FailureRows.Add($failure) }
                $retryEventCount += $permissionResult.RetryEvents
                $permissionCount += $permissionResult.Rows.Count
            }
            finally {
                if ($null -ne $scopeWriter) { $scopeWriter.Dispose() }
                if ($null -ne $permissionWriter) { $permissionWriter.Dispose() }
            }
            $scopeCount++
        }
        else {
            if ($null -eq $InheritedWebScope) {
                throw "Cannot determine inherited permission scope for '$WebUrl' because no successfully inventoried parent scope is available."
            }
            $webScope = $InheritedWebScope
        }

        $ProgressState.Phase = 'Läser bibliotekslista'
        Update-InventoryDashboard -State $ProgressState -Force
        $libraries = @(Get-PnPList -Includes RootFolder, Hidden, BaseType, HasUniqueRoleAssignments, ItemCount -Connection $connection -Verbose:$false |
            Where-Object {
                $_.BaseType.ToString() -eq 'DocumentLibrary' -and ($ScanHiddenLibraries -or -not $_.Hidden)
            })

        # Commit web-scope journals only after the web and its list collection
        # have both been read successfully. This keeps exported row counts and
        # journal lists consistent if list enumeration is denied or fails.
        if ($IsConfiguredRootWeb -or $webHasUniquePermissions) {
            [void] $ScopeJournalPaths.Add($webScopeJournalPath)
            [void] $PermissionJournalPaths.Add($webPermissionJournalPath)
        }

        for ($libraryIndex = 0; $libraryIndex -lt $libraries.Count; $libraryIndex++) {
            $library = $libraries[$libraryIndex]
            $libraryCount++
            $libraryStart = Get-Date
            $journalPath = Join-Path -Path $StagingPath -ChildPath ('{0}.jsonl' -f $library.Id)
            $ProgressState.WebUrl = $web.Url
            $ProgressState.LibraryIndex = $libraryIndex + 1
            $ProgressState.LibraryCount = $libraries.Count
            $ProgressState.LibraryTitle = $library.Title
            $ProgressState.Attempt = 1
            $ProgressState.MaxAttempts = $MaximumRetryCount + 1
            $ProgressState.CurrentPageSize = $InventoryPageSize
            $ProgressState.LibraryRetryEvents = 0
            $ProgressState.MetadataActive = $false
            $ProgressState.MetadataStartedAt = $null
            $ProgressState.MetadataRequests = 0
            $ProgressState.MetadataItemsPerSecond = 0.0
            $ProgressState.MetadataEtaSeconds = 0.0
            $ProgressState.LastMetadataPageSeconds = 0.0
            $ProgressState.MetadataDurationSeconds = 0.0
            $ProgressState.ItemsFetched = 0
            $ProgressState.ItemsProcessed = 0
            $ProgressState.Phase = 'Startar bibliotek'
            Update-InventoryDashboard -State $ProgressState -Force

            try {
                Write-Verbose "[$($MyInvocation.MyCommand)] Reading library '$($library.Title)' in '$($web.Url)' with checkpointed pages of $InventoryPageSize item(s)."
                $libraryResult = Invoke-LibraryInventory -Site $Site -Web $web -Library $library -FallbackScope $webScope -Connection $connection -InventoryPageSize $InventoryPageSize -MaximumRetryCount $MaximumRetryCount -BaseRetryDelaySeconds $BaseRetryDelaySeconds -InventoryMinimumPageSize $InventoryMinimumPageSize -JournalPath $journalPath -ProgressState $ProgressState -PermissionWorkerCount $PermissionWorkerCount -PermissionBatchSize $PermissionBatchSize -TenantName $TenantName -AppClientId $AppClientId -CertificateEnvironmentVariableName $CertificateEnvironmentVariableName -CertificatePasswordEnvironmentVariableName $CertificatePasswordEnvironmentVariableName -PermissionWorkerPath $PermissionWorkerPath
                [void] $FileJournalPaths.Add($libraryResult.FileJournalPath)
                [void] $PermissionJournalPaths.Add($libraryResult.PermissionJournalPath)
                [void] $ScopeJournalPaths.Add($libraryResult.ScopeJournalPath)
                foreach ($row in $libraryResult.Failures) { [void] $FailureRows.Add($row) }

                $fileCount += $libraryResult.FileCount
                $permissionCount += $libraryResult.PermissionCount
                $scopeCount += $libraryResult.PermissionScopes
                $retryEventCount += $libraryResult.RetryEvents
                $permissionBatchCount += $libraryResult.PermissionBatches
                $permissionWorkerRetryCount += $libraryResult.PermissionWorkerRetries
                $permissionThrottleEventCount += $libraryResult.PermissionThrottleEvents
                $permissionFallbackScopeCount += $libraryResult.PermissionFallbackScopes
                $permissionDurationSeconds += $libraryResult.PermissionDurationSeconds
                $metadataRequestCount += $libraryResult.MetadataRequests
                $metadataDurationSeconds += $libraryResult.MetadataDurationSeconds
                $metadataItemCount += $libraryResult.ItemsProcessed
                [void] $libraryResults.Add([pscustomobject] [ordered] @{
                    LibraryTitle     = $libraryResult.LibraryTitle
                    LibraryUrl       = $libraryResult.LibraryUrl
                    Success          = $true
                    Files            = $libraryResult.FileCount
                    PermissionRows   = $libraryResult.PermissionCount
                    Failures         = $libraryResult.FailureCount
                    PermissionScopes = $libraryResult.PermissionScopes
                    RetryEvents      = $libraryResult.RetryEvents
                    InitialPageSize  = $libraryResult.InitialPageSize
                    FinalPageSize    = $libraryResult.FinalPageSize
                    MetadataRequests = $libraryResult.MetadataRequests
                    MetadataDurationSeconds = $libraryResult.MetadataDurationSeconds
                    MetadataItemsPerSecond = $libraryResult.MetadataItemsPerSecond
                    PermissionWorkers = $libraryResult.PermissionWorkers
                    PermissionBatches = $libraryResult.PermissionBatches
                    PermissionWorkerRetries = $libraryResult.PermissionWorkerRetries
                    PermissionThrottleEvents = $libraryResult.PermissionThrottleEvents
                    PermissionFallbackScopes = $libraryResult.PermissionFallbackScopes
                    PermissionDurationSeconds = $libraryResult.PermissionDurationSeconds
                    DurationSeconds  = $libraryResult.DurationSeconds
                })
                $ProgressState.TotalFiles += $libraryResult.FileCount
                $ProgressState.Phase = "Klar: $($libraryResult.FileCount) filer"
                Update-InventoryDashboard -State $ProgressState -Force
                Write-Information -MessageData ("[DONE] {0}: {1} filer på {2:N1} s (metadata {3:N1} s, {4:N1} obj/s, anrop {5}, sida {6}->{7}, workers {8}, permission {9:N1} s, fallback {10})." -f $library.Title, $libraryResult.FileCount, $libraryResult.DurationSeconds, $libraryResult.MetadataDurationSeconds, $libraryResult.MetadataItemsPerSecond, $libraryResult.MetadataRequests, $libraryResult.InitialPageSize, $libraryResult.FinalPageSize, $libraryResult.PermissionWorkers, $libraryResult.PermissionDurationSeconds, $libraryResult.PermissionFallbackScopes) -InformationAction Continue
            }
            catch {
                foreach ($temporaryJournalPath in @($journalPath, "$journalPath.raw", "$journalPath.permissions", "$journalPath.scopes")) {
                    if (Test-Path -LiteralPath $temporaryJournalPath) { Remove-Item -LiteralPath $temporaryJournalPath -Force }
                }
                $retryAttemptsUsed = [math]::Max(0, [int] $ProgressState.Attempt - 1)
                $failedMetadataDurationSeconds = if ($ProgressState.MetadataActive -and $null -ne $ProgressState.MetadataStartedAt) { [math]::Round(((Get-Date) - $ProgressState.MetadataStartedAt).TotalSeconds, 2) } else { [double] $ProgressState.MetadataDurationSeconds }
                $failedMetadataItemsPerSecond = if ($failedMetadataDurationSeconds -gt 0) { [math]::Round(([int] $ProgressState.ItemsProcessed / $failedMetadataDurationSeconds), 2) } else { 0.0 }
                $metadataRequestCount += [int] $ProgressState.MetadataRequests
                $metadataDurationSeconds += $failedMetadataDurationSeconds
                $metadataItemCount += [int] $ProgressState.ItemsProcessed
                [void] $FailureRows.Add((New-InventoryFailure -SiteName $Site.SiteName -SiteUrl $Site.SiteUrl -WebUrl $web.Url -LibraryTitle $library.Title -Operation 'InventoryLibrary' -Target $library.Title -RetryAttempts $retryAttemptsUsed -PageSize $ProgressState.CurrentPageSize -ErrorMessage $_.Exception.Message))
                [void] $libraryResults.Add([pscustomobject] [ordered] @{
                    LibraryTitle     = $library.Title
                    LibraryUrl       = if ($null -ne $library.RootFolder) { $library.RootFolder.ServerRelativeUrl } else { $null }
                    Success          = $false
                    Files            = 0
                    PermissionRows   = 0
                    Failures         = 1
                    PermissionScopes = 0
                    RetryEvents      = [int] $ProgressState.LibraryRetryEvents
                    InitialPageSize  = $InventoryPageSize
                    FinalPageSize    = $ProgressState.CurrentPageSize
                    MetadataRequests = [int] $ProgressState.MetadataRequests
                    MetadataDurationSeconds = $failedMetadataDurationSeconds
                    MetadataItemsPerSecond = $failedMetadataItemsPerSecond
                    PermissionWorkers = 0
                    PermissionBatches = 0
                    PermissionWorkerRetries = 0
                    PermissionThrottleEvents = 0
                    PermissionFallbackScopes = 0
                    PermissionDurationSeconds = 0
                    DurationSeconds  = [math]::Round(((Get-Date) - $libraryStart).TotalSeconds, 2)
                })
                Write-Warning "[$($MyInvocation.MyCommand)] Could not inventory library '$($library.Title)': $($_.Exception.Message)"
            }
        }
    }
    finally {
        if ($null -ne $connection) {
            # ReturnConnection does not alter the process-wide PnP connection. The
            # cmdlet cannot disconnect a supplied connection; release this reference.
            $connection = $null
        }
    }

    return [pscustomobject] [ordered] @{
        WebUrl           = $WebUrl
        Files             = $fileCount
        Libraries         = $libraryCount
        PermissionScopes  = $scopeCount
        PermissionRows    = $permissionCount
        RetryEvents       = $retryEventCount
        PermissionBatches = $permissionBatchCount
        PermissionWorkerRetries = $permissionWorkerRetryCount
        PermissionThrottleEvents = $permissionThrottleEventCount
        PermissionFallbackScopes = $permissionFallbackScopeCount
        PermissionDurationSeconds = [math]::Round($permissionDurationSeconds, 2)
        MetadataRequests = $metadataRequestCount
        MetadataItemsProcessed = $metadataItemCount
        MetadataDurationSeconds = [math]::Round($metadataDurationSeconds, 2)
        MetadataItemsPerSecond = if ($metadataDurationSeconds -gt 0) { [math]::Round(($metadataItemCount / $metadataDurationSeconds), 2) } else { 0.0 }
        LibrariesDetail   = @($libraryResults)
        StartedUtc        = $webStart.ToUniversalTime().ToString('o')
        CompletedUtc      = (Get-Date).ToUniversalTime().ToString('o')
        EffectiveWebScope = $webScope
    }
}

function Get-InventoryReportSchema {
    <#
    .SYNOPSIS
        Returnerar den stabila kolumnordningen för en rapporttabell.

    .PARAMETER Name
        Rapporttabellens namn.

    .EXAMPLE
        Get-InventoryReportSchema -Name Files

        Returnerar kolumnerna för filrapporten.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Files', 'Permissions', 'Scopes', 'Failures', 'Sites', 'Libraries')]
        [string] $Name
    )

    switch ($Name) {
        'Files'       { return @('SiteName', 'SiteUrl', 'WebUrl', 'WebServerRelativeUrl', 'LibraryTitle', 'LibraryServerRelativeUrl', 'FileName', 'ServerRelativeUrl', 'SizeBytes', 'SizeMiB', 'CreatedUtc', 'ModifiedUtc', 'CreatedBy', 'ModifiedBy', 'PermissionScopeKey', 'PermissionScopePath', 'PermissionScopeType', 'PermissionSource') }
        'Permissions' { return @('SiteName', 'SiteUrl', 'WebUrl', 'WebServerRelativeUrl', 'PermissionScopeKey', 'PermissionScopePath', 'PermissionScopeType', 'AssignmentType', 'PrincipalName', 'PrincipalLoginName', 'PrincipalType', 'Roles') }
        'Scopes'      { return @('PermissionScopeKey', 'PermissionScopePath', 'PermissionScopeType', 'SiteUrl', 'WebUrl', 'IsUnique', 'AssignmentType') }
        'Failures'    { return @('TimestampUtc', 'SiteName', 'SiteUrl', 'WebUrl', 'LibraryTitle', 'Operation', 'Target', 'RetryAttempts', 'PageSize', 'Error') }
        'Sites'       { return @('SiteName', 'SiteUrl', 'ReportFolder', 'Success', 'FileCount', 'PermissionRows', 'PermissionScopes', 'FailureCount', 'RetryEvents', 'StartedUtc', 'CompletedUtc', 'DurationSeconds') }
        'Libraries'   { return @('SiteName', 'SiteUrl', 'WebUrl', 'LibraryTitle', 'LibraryUrl', 'Success', 'Files', 'PermissionRows', 'PermissionScopes', 'Failures', 'RetryEvents', 'InitialPageSize', 'FinalPageSize', 'MetadataRequests', 'MetadataDurationSeconds', 'MetadataItemsPerSecond', 'PermissionWorkers', 'PermissionBatches', 'PermissionWorkerRetries', 'PermissionThrottleEvents', 'PermissionFallbackScopes', 'PermissionDurationSeconds', 'DurationSeconds') }
    }
}

function ConvertTo-InventoryCsvField {
    <#
    .SYNOPSIS
        Formaterar och RFC 4180-escapar ett värde för kommaseparerad CSV.

    .PARAMETER Value
        Cellvärdet som ska formateras.

    .EXAMPLE
        ConvertTo-InventoryCsvField -Value 'Göteborg, Nord'

        Returnerar ett citerat CSV-fält.
    #>
    [CmdletBinding()]
    param(
        [Parameter()] [AllowNull()] [object] $Value
    )

    if ($null -eq $Value) {
        return ''
    }

    if ($Value -is [bool]) {
        $text = if ($Value) { 'true' } else { 'false' }
    }
    elseif ($Value -is [datetime]) {
        $text = $Value.ToUniversalTime().ToString('o')
    }
    elseif ($Value -is [byte] -or $Value -is [sbyte] -or $Value -is [int16] -or $Value -is [uint16] -or $Value -is [int32] -or $Value -is [uint32] -or $Value -is [int64] -or $Value -is [uint64] -or $Value -is [single] -or $Value -is [double] -or $Value -is [decimal]) {
        $text = [System.Convert]::ToString($Value, [System.Globalization.CultureInfo]::InvariantCulture)
    }
    else {
        $text = [string] $Value
    }

    if ($text.IndexOfAny([char[]] @(',', '"', "`r", "`n")) -ge 0 -or $text -ne $text.Trim()) {
        return '"{0}"' -f $text.Replace('"', '""')
    }
    return $text
}

function Write-InventoryCsvRow {
    <#
    .SYNOPSIS
        Skriver en CSV-rad till en öppen UTF-8-skrivare.

    .PARAMETER Writer
        Öppen skrivare för målfilen.

    .PARAMETER Values
        Cellvärden i rapportens kolumnordning.

    .EXAMPLE
        Write-InventoryCsvRow -Writer $writer -Values @('A', 1)

        Skriver en kommaseparerad rad.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.IO.StreamWriter] $Writer,
        [Parameter(Mandatory)] [AllowNull()] [object[]] $Values
    )

    $Writer.WriteLine((@($Values | ForEach-Object { ConvertTo-InventoryCsvField -Value $_ }) -join ','))
}

function Get-SafeInventorySiteFolderName {
    <#
    .SYNOPSIS
        Skapar ett stabilt och kollisionsfritt mappnamn för en sajt.

    .PARAMETER SiteIndex
        Sajtens ettbaserade position i körningen.

    .PARAMETER SiteName
        Sajtens visningsnamn.

    .EXAMPLE
        Get-SafeInventorySiteFolderName -SiteIndex 1 -SiteName 'Team Göteborg'

        Returnerar ett namn i stil med 001-Team-Göteborg.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateRange(1, 999999)] [int] $SiteIndex,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $SiteName
    )

    $safeName = ($SiteName.Trim() -replace '[^\p{L}\p{Nd}._-]+', '-').Trim('-', '.', '_')
    if ([string]::IsNullOrWhiteSpace($safeName)) {
        $safeName = 'Site'
    }
    if ($safeName.Length -gt 80) {
        $safeName = $safeName.Substring(0, 80).TrimEnd('-', '.', '_')
    }
    return '{0:d3}-{1}' -f $SiteIndex, $safeName
}

function Export-InventoryJournalCsv {
    <#
    .SYNOPSIS
        Strömmar JSONL-journaler till en Power BI-vänlig CSV-fil.

    .PARAMETER Path
        CSV-filens målsökväg.

    .PARAMETER JournalPaths
        Journaler som ska kombineras i angiven ordning.

    .PARAMETER RecordType
        Journaltyp och därmed kolumnschema.

    .EXAMPLE
        Export-InventoryJournalCsv -Path './files.csv' -JournalPaths $paths -RecordType Files

        Kombinerar filjournaler till en CSV-fil.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $JournalPaths,
        [Parameter(Mandatory)] [ValidateSet('Files', 'Permissions', 'Scopes')] [string] $RecordType
    )

    $headers = @(Get-InventoryReportSchema -Name $RecordType)
    $writer = $null
    $rowCount = 0
    [System.Collections.Generic.HashSet[string]] $seenScopes = $null
    if ($RecordType -eq 'Scopes') {
        $seenScopes = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    }
    try {
        $writer = [System.IO.StreamWriter]::new($Path, $false, [System.Text.UTF8Encoding]::new($true))
        Write-InventoryCsvRow -Writer $writer -Values $headers
        foreach ($journalPath in $JournalPaths) {
            foreach ($line in [System.IO.File]::ReadLines($journalPath)) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $row = $line | ConvertFrom-Json
                if ($RecordType -eq 'Scopes') {
                    if (-not $seenScopes.Add([string] $row.Key)) { continue }
                    $values = @($row.Key, $row.Path, $row.Type, $row.SiteUrl, $row.WebUrl, $row.IsUnique, $row.AssignmentType)
                }
                else {
                    $values = @($headers | ForEach-Object { $row.$_ })
                }
                Write-InventoryCsvRow -Writer $writer -Values $values
                $rowCount++
            }
        }
    }
    finally {
        if ($null -ne $writer) { $writer.Dispose() }
    }
    return $rowCount
}

function Export-SiteInventoryCsv {
    <#
    .SYNOPSIS
        Skapar en sajtmapp med filer, behörigheter och scopes som CSV.

    .PARAMETER RunPath
        Den aktuella körningens rapportmapp.

    .PARAMETER SiteFolderName
        Säkert, unikt mappnamn för sajten.

    .PARAMETER FileJournalPaths
        Sajtens färdiga filjournaler.

    .PARAMETER PermissionJournalPaths
        Sajtens färdiga behörighetsjournaler.

    .PARAMETER ScopeJournalPaths
        Sajtens färdiga scopejournaler.

    .EXAMPLE
        Export-SiteInventoryCsv -RunPath $runPath -SiteFolderName '001-Demo' -FileJournalPaths $files -PermissionJournalPaths $permissions -ScopeJournalPaths $scopes

        Skapar tre CSV-filer i sajtens rapportmapp.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $RunPath,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $SiteFolderName,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $FileJournalPaths,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $PermissionJournalPaths,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $ScopeJournalPaths
    )

    $sitePath = Join-Path -Path $RunPath -ChildPath $SiteFolderName
    $null = New-Item -ItemType Directory -Path $sitePath -ErrorAction Stop
    $fileCount = Export-InventoryJournalCsv -Path (Join-Path $sitePath 'files.csv') -JournalPaths $FileJournalPaths -RecordType Files
    $permissionCount = Export-InventoryJournalCsv -Path (Join-Path $sitePath 'permissions.csv') -JournalPaths $PermissionJournalPaths -RecordType Permissions
    $scopeCount = Export-InventoryJournalCsv -Path (Join-Path $sitePath 'scopes.csv') -JournalPaths $ScopeJournalPaths -RecordType Scopes

    return [pscustomobject] [ordered] @{
        SiteFolder      = $SiteFolderName
        Path            = $sitePath
        Files           = $fileCount
        PermissionRows  = $permissionCount
        PermissionScopes = $scopeCount
    }
}

Export-ModuleMember -Function @(
    'Initialize-InventoryCsomLoadHelper',
    'Get-NextInventoryPageSize',
    'ConvertTo-Iso8601',
    'Get-ListItemFieldValue',
    'Get-PrincipalDisplayValue',
    'ConvertTo-InventoryPrincipalType',
    'Get-FileSizeBytes',
    'New-PermissionScopeKey',
    'Get-ParentServerRelativeUrl',
    'New-InventoryFailure',
    'Get-PermissionAssignmentsBatch',
    'Get-PermissionAssignmentsIndividually',
    'Invoke-PermissionAssignmentsWithRetry',
    'Get-EffectivePermissionScope',
    'New-PermissionScope',
    'Update-InventoryDashboard',
    'Complete-InventoryDashboard',
    'Test-IsTransientInventoryError',
    'Wait-InventoryRetry',
    'Write-InventoryJournalRecord',
    'Get-PermissionWorkerPartitionIndex',
    'Get-PermissionRowIdentity',
    'Get-IncompletePermissionScopeDescriptors',
    'Invoke-LocalPermissionWorkers',
    'New-InventoryPageViewXml',
    'Invoke-LibraryInventory',
    'Invoke-WebInventory',
    'Get-InventoryReportSchema',
    'ConvertTo-InventoryCsvField',
    'Write-InventoryCsvRow',
    'Get-SafeInventorySiteFolderName',
    'Export-InventoryJournalCsv',
    'Export-SiteInventoryCsv'
)
