# Excel utilities

[ConvertCSVToExcel.ps1](ConvertCSVToExcel.ps1) converts each CSV file in one directory to an XLSX workbook with the same base name. It prompts for a source directory and a destination directory and creates the destination if needed.

```powershell
./ConvertCSVToExcel.ps1
```

The script calls `Install-Module ImportExcel -Force` before collecting paths. Run it in a PowerShell session that can install modules from its configured repository.

[Back to the toolkit](../README.md)
