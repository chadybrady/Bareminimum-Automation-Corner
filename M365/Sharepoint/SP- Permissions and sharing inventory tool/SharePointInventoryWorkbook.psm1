<#
.SYNOPSIS
    Skriver stora SharePoint-inventeringar som en strömmande XLSX-arbetsbok.

.DESCRIPTION
    Modulen skapar en standardsenlig Open XML-arbetsbok med .NET:s inbyggda
    ZIP- och XML-stöd. Rader skrivs direkt till respektive kalkylblad och hålls
    därför inte i minnet. Modulen kräver ingen Excel-installation eller extra
    PowerShell-modul.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function ConvertTo-ExcelColumnName {
    <#
    .SYNOPSIS
        Returnerar Excels kolumnnamn för ett positivt kolumnindex.

    .PARAMETER ColumnNumber
        Ettbaserat kolumnindex.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateRange(1, 16384)]
        [int] $ColumnNumber
    )

    $result = ''
    $remaining = $ColumnNumber
    while ($remaining -gt 0) {
        $remaining--
        $result = [char](65 + ($remaining % 26)) + $result
        $remaining = [math]::Floor($remaining / 26)
    }
    return $result
}

function ConvertTo-OpenXmlText {
    <#
    .SYNOPSIS
        XML-escapar ett cell- eller attributvärde.

    .PARAMETER Value
        Värdet som ska XML-escapas.
    #>
    [CmdletBinding()]
    param(
        [Parameter()]
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return ''
    }

    $text = [string] $Value
    $sanitized = [System.Text.StringBuilder]::new($text.Length)
    for ($index = 0; $index -lt $text.Length; $index++) {
        $character = $text[$index]
        if ([char]::IsHighSurrogate($character) -and ($index + 1) -lt $text.Length -and [char]::IsLowSurrogate($text[$index + 1])) {
            [void] $sanitized.Append($character)
            [void] $sanitized.Append($text[$index + 1])
            $index++
            continue
        }
        if ([System.Xml.XmlConvert]::IsXmlChar($character)) {
            [void] $sanitized.Append($character)
        }
    }
    return [System.Security.SecurityElement]::Escape($sanitized.ToString())
}

function New-OpenXmlEntryWriter {
    <#
    .SYNOPSIS
        Skapar en UTF-8 XML-skrivare för en post i XLSX-arkivet.

    .PARAMETER Archive
        Det öppna ZIP-arkivet.

    .PARAMETER EntryName
        Sökvägen till posten i arkivet.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [System.IO.Compression.ZipArchive] $Archive,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $EntryName
    )

    $entry = $Archive.CreateEntry($EntryName, [System.IO.Compression.CompressionLevel]::Fastest)
    $encoding = [System.Text.UTF8Encoding]::new($false)
    return [System.IO.StreamWriter]::new($entry.Open(), $encoding)
}

function Close-SharePointInventoryWorksheet {
    <#
    .SYNOPSIS
        Slutför och stänger det aktiva kalkylbladets ZIP-post.

    .DESCRIPTION
        ZipArchive kan bara skapa en ny post när föregående post är stängd.
        Ett kalkylblad stängs därför när nästa kalkylblad påbörjas och igen
        defensivt när arbetsboken slutförs.

    .PARAMETER Sheet
        Kalkylbladet som ska slutföras.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [psobject] $Sheet
    )

    if ($Sheet.Closed) {
        return
    }

    $lastColumn = ConvertTo-ExcelColumnName -ColumnNumber $Sheet.Headers.Count
    $Sheet.Writer.Write(('</sheetData><autoFilter ref="A1:{0}{1}"/></worksheet>' -f $lastColumn, $Sheet.Rows))
    $Sheet.Writer.Flush()
    $Sheet.Writer.Dispose()
    $Sheet.Closed = $true
}

function Add-SharePointInventoryWorksheet {
    <#
    .SYNOPSIS
        Lägger till ett nytt strömmande kalkylblad i arbetsboken.

    .PARAMETER Workbook
        Arbetsboksobjekt från New-SharePointInventoryWorkbook.

    .PARAMETER Name
        Kalkylbladets namn.

    .PARAMETER Headers
        Kolumnrubriker i önskad ordning.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Workbook,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Name,
        [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string[]] $Headers
    )

    if ($Name.Length -gt 31 -or $Name -match '[\\/:*?\[\]]') {
        throw "'$Name' is not a valid Excel worksheet name."
    }
    if (@($Workbook.Sheets | ForEach-Object { $_.Name }) -contains $Name) {
        throw "Worksheet '$Name' already exists."
    }

    if ($null -ne $Workbook.ActiveSheet) {
        Close-SharePointInventoryWorksheet -Sheet $Workbook.ActiveSheet
    }

    $sheetId = $Workbook.Sheets.Count + 1
    $writer = New-OpenXmlEntryWriter -Archive $Workbook.Archive -EntryName "xl/worksheets/sheet$sheetId.xml"
    $writer.Write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
    $writer.Write('<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">')
    $writer.Write('<sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>')
    $writer.Write('<sheetFormatPr defaultRowHeight="15"/><sheetData>')

    $sheet = [pscustomobject] [ordered] @{
        Name    = $Name
        Id      = $sheetId
        Headers = $Headers
        Rows    = 0
        Writer  = $writer
        Closed  = $false
    }
    [void] $Workbook.Sheets.Add($sheet)
    $Workbook.ActiveSheet = $sheet
    Write-SharePointInventoryWorkbookRow -Sheet $sheet -Values $Headers -Header
    return $sheet
}

function Write-SharePointInventoryWorkbookRow {
    <#
    .SYNOPSIS
        Skriver en rad direkt till ett öppet kalkylblad.

    .PARAMETER Sheet
        Kalkylbladet som ska ta emot raden.

    .PARAMETER Values
        Värden i exakt samma ordning som kalkylbladets rubriker.

    .PARAMETER Header
        Markerar raden som rubrikrad.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [psobject] $Sheet,
        [Parameter(Mandatory)] [AllowNull()] [object[]] $Values,
        [Parameter()] [switch] $Header
    )

    if ($Values.Count -ne $Sheet.Headers.Count) {
        throw "Worksheet '$($Sheet.Name)' expects $($Sheet.Headers.Count) values, received $($Values.Count)."
    }
    if ($Sheet.Closed) {
        throw "Worksheet '$($Sheet.Name)' is already closed."
    }
    if ($Sheet.Rows -ge 1048576) {
        throw "Worksheet '$($Sheet.Name)' has reached Excel's limit of 1,048,576 rows."
    }

    $Sheet.Rows++
    $rowNumber = $Sheet.Rows
    $Sheet.Writer.Write(('<row r="{0}">' -f $rowNumber))
    for ($index = 0; $index -lt $Values.Count; $index++) {
        $value = $Values[$index]
        $columnIndex = $index + 1
        $columnName = ConvertTo-ExcelColumnName -ColumnNumber $columnIndex
        $cellReference = "$columnName$rowNumber"
        if ($Header) {
            $Sheet.Writer.Write(('<c r="{0}" s="1" t="inlineStr"><is><t>{1}</t></is></c>' -f $cellReference, (ConvertTo-OpenXmlText -Value $value)))
            continue
        }
        if ($null -eq $value) {
            continue
        }
        if ($value -is [datetime]) {
            $serial = $value.ToUniversalTime().Subtract([datetime]'1899-12-30').TotalDays.ToString([System.Globalization.CultureInfo]::InvariantCulture)
            $Sheet.Writer.Write(('<c r="{0}" s="2"><v>{1}</v></c>' -f $cellReference, $serial))
            continue
        }
        if ($value -is [int] -or $value -is [long] -or $value -is [double] -or $value -is [decimal]) {
            $numericValue = [System.Convert]::ToString($value, [System.Globalization.CultureInfo]::InvariantCulture)
            $Sheet.Writer.Write(('<c r="{0}"><v>{1}</v></c>' -f $cellReference, $numericValue))
            continue
        }
        if ($value -is [bool]) {
            $booleanValue = if ($value) { '1' } else { '0' }
            $Sheet.Writer.Write(('<c r="{0}" t="b"><v>{1}</v></c>' -f $cellReference, $booleanValue))
            continue
        }
        $Sheet.Writer.Write(('<c r="{0}" t="inlineStr"><is><t>{1}</t></is></c>' -f $cellReference, (ConvertTo-OpenXmlText -Value $value)))
    }
    $Sheet.Writer.Write('</row>')
}

function New-SharePointInventoryWorkbook {
    <#
    .SYNOPSIS
        Skapar en ny XLSX-arbetsbok för strömmande rapportskrivning.

    .PARAMETER Path
        Sökvägen till den tillfälliga XLSX-filen som ska skapas.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Path
    )

    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    $archive = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Create, $false)
    return @{
        Path    = $Path
        Stream  = $stream
        Archive = $archive
        Sheets  = [System.Collections.Generic.List[object]]::new()
        ActiveSheet = $null
    }
}

function Complete-SharePointInventoryWorkbook {
    <#
    .SYNOPSIS
        Slutför Open XML-paketet och stänger den strömmande arbetsboken.

    .PARAMETER Workbook
        Arbetsboksobjektet som ska stängas.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [hashtable] $Workbook
    )

    try {
        foreach ($sheet in $Workbook.Sheets) {
            Close-SharePointInventoryWorksheet -Sheet $sheet
        }

    $contentTypes = New-OpenXmlEntryWriter -Archive $Workbook.Archive -EntryName '[Content_Types].xml'
    $contentTypes.Write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/><Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/><Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>')
    foreach ($sheet in $Workbook.Sheets) { $contentTypes.Write(('<Override PartName="/xl/worksheets/sheet{0}.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>' -f $sheet.Id)) }
    $contentTypes.Write('</Types>')
    $contentTypes.Dispose()

    $rootRelationships = New-OpenXmlEntryWriter -Archive $Workbook.Archive -EntryName '_rels/.rels'
    $rootRelationships.Write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/><Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/></Relationships>')
    $rootRelationships.Dispose()

    $workbookWriter = New-OpenXmlEntryWriter -Archive $Workbook.Archive -EntryName 'xl/workbook.xml'
    $workbookWriter.Write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><bookViews><workbookView/></bookViews><sheets>')
    foreach ($sheet in $Workbook.Sheets) { $workbookWriter.Write(('<sheet name="{0}" sheetId="{1}" r:id="rId{1}"/>' -f (ConvertTo-OpenXmlText -Value $sheet.Name), $sheet.Id)) }
    $workbookWriter.Write('</sheets></workbook>')
    $workbookWriter.Dispose()

    $workbookRelationships = New-OpenXmlEntryWriter -Archive $Workbook.Archive -EntryName 'xl/_rels/workbook.xml.rels'
    $workbookRelationships.Write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">')
    foreach ($sheet in $Workbook.Sheets) { $workbookRelationships.Write(('<Relationship Id="rId{0}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet{0}.xml"/>' -f $sheet.Id)) }
    $workbookRelationships.Write(('<Relationship Id="rId{0}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>' -f ($Workbook.Sheets.Count + 1)))
    $workbookRelationships.Dispose()

    $styles = New-OpenXmlEntryWriter -Archive $Workbook.Archive -EntryName 'xl/styles.xml'
    $styles.Write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><numFmts count="1"><numFmt numFmtId="164" formatCode="yyyy-mm-dd hh:mm:ss"/></numFmts><fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><color rgb="FFFFFFFF"/><name val="Calibri"/></font></fonts><fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill><fill><patternFill patternType="solid"><fgColor rgb="FF1F4E78"/><bgColor indexed="64"/></patternFill></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="3"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/><xf numFmtId="0" fontId="1" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1"/><xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/></cellXfs></styleSheet>')
    $styles.Dispose()

    $created = (Get-Date).ToUniversalTime().ToString('s') + 'Z'
    $core = New-OpenXmlEntryWriter -Archive $Workbook.Archive -EntryName 'docProps/core.xml'
    $core.Write(('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"><dc:title>SharePoint prinsesstårta</dc:title><dc:creator>Codex</dc:creator><dcterms:created xsi:type="dcterms:W3CDTF">{0}</dcterms:created></cp:coreProperties>' -f $created))
    $core.Dispose()

    $app = New-OpenXmlEntryWriter -Archive $Workbook.Archive -EntryName 'docProps/app.xml'
    $app.Write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties" xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes"><Application>SharePointInventory</Application></Properties>')
    $app.Dispose()

    }
    finally {
        $Workbook.Archive.Dispose()
        $Workbook.Stream.Dispose()
    }
}

Export-ModuleMember -Function Add-SharePointInventoryWorksheet, Complete-SharePointInventoryWorkbook, New-SharePointInventoryWorkbook, Write-SharePointInventoryWorkbookRow
