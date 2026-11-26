# SharePoint-prinsesstårta

Det här paketet inventerar filer och tilldelade SharePoint-behörigheter i flera
sajter utan att ändra något i SharePoint.

## Förberedelser

Krav: PowerShell 7.4 eller senare och PnP.PowerShell 3.2.0 eller senare.
Inventeringsskriptet använder den nyaste kompatibla version som finns
installerad; installationsskriptet gör inget om kravet redan är uppfyllt.

1. Rotera certifikatet som tidigare delades i chatten. Lägg det nya Base64-kodade
   PFX-värdet i en hemlighetsbutik eller i processens miljövariabel – aldrig i
   skriptet eller i `sites.csv`.
2. Fyll i de exakta HTTPS-URL:erna i `sites.csv`. Behåll `Enabled=true` för sajter
   som ska köras och lägg till nya rader för nästa 20 sajter.
3. Installera PnP.PowerShell för din användare och kontrollera att
   appregistreringen har läsbehörighet till alla valda sajter:

   ```powershell
   ./Install-Dependencies.ps1 -Verbose
   ```

   Kör `./Install-Dependencies.ps1 -WhatIf` för att se vad som skulle installeras
   utan att ändra den lokala datorn.

4. Kör de lokala regressionstesterna innan första livekörningen:

   ```powershell
   ./Test-SharePointInventory.ps1
   ```

   Testerna ansluter inte till SharePoint och behöver därför inget certifikat.

## Körning

```powershell
$env:SPO_INVENTORY_CERT_BASE64 = '<hämta-från-din-hemlighetsbutik>'
./Invoke-SpoInventory.ps1 `
  -Tenant 'eltelgroup.onmicrosoft.com' `
  -ClientId '<app-registration-client-id>' `
  -Verbose
```

CSV är standardformatet. Använd `-OutputFormat Xlsx` för enbart den samlade
arbetsboken eller `-OutputFormat Both` för både CSV och XLSX.

Körningen visar som standard en uppdaterande statusvy i terminalen med aktuell
sajt, webb, bibliotek, sidstorlek, hämtade/bearbetade objekt, förlopp och
återförsök. Metadatafasen visar dessutom antal SharePoint-anrop, senaste
sidtiden, objekt per sekund och uppskattad återstående tid. Under
behörighetsfasen visas även aktiva/slutförda workers,
behandlade scopes, batcher, retries, throttling och seriell fallback. Stäng av
statusvyn för CI eller rena loggkörningar med `-NoProgress`.

Som standard läses unika fil- och mappbehörigheter av fyra separata lokala
`pwsh`-processer, 25 scopes per batch. Filmetadata, SharePoint-paging samt webb-
och biblioteksbehörigheter förblir sekventiella. Varje worker skapar en egen
PnP-anslutning och ärver certifikatets miljövariabel från huvudprocessen;
certifikatvärdet, PnP-anslutningar och CSOM-objekt skrivs aldrig till en kö,
kommandorad eller rapport.

```powershell
./Invoke-SpoInventory.ps1 -Tenant 'eltelgroup.onmicrosoft.com' -ClientId '<app-registration-client-id>' `
  -PermissionWorkers 4 -PermissionBatchSize 25
```

`-PermissionWorkers` tillåter 0–8. Värdet `0` kör alla behörigheter seriellt i
huvudprocessen och `1` använder en separat worker. Tomma workerpartitioner
startar ingen process. Om en worker kraschar, throttlas slutgiltigt eller lämnar
en partiell journal läser huvudprocessen endast dess inkompletta scopes en sista
gång seriellt. Filmetadata behålls även om ett enskilt behörighetsscope därefter
fortfarande misslyckas.

`-SiteWorkers` tillåter 0–16 och styr parallell körning på sajtnivå. Standardvärdet
`0` behåller den tidigare seriella sajtloopen. Varje sajtworker kör sin egen
webb-/metadatafas och startar därefter sina lokala permission-workers. Den
parallella dashboarden visar klara/körande sajter samt summerade filer och
behörighetsscopes.

```powershell
./Invoke-SpoInventory.ps1 -Tenant 'eltelgroup.onmicrosoft.com' -ClientId '<app-registration-client-id>' `
  -SiteWorkers 4 -PermissionWorkers 4 -PermissionBatchSize 25
```

Vid timeout eller tillfälliga SharePoint-fel gör skriptet som standard tre
återförsök. Det väntar 5, 10 och 20 sekunder och använder normalt sidföljden
2 000, 1 000, 500 och slutligen 100 objekt. Metadatafälten och
`HasUniqueRoleAssignments` och den nativa pagingpositionen laddas i samma CSOM-
request, så varje lyckad sida kräver endast en SharePoint-rundresa före lokal
bearbetning. Stora bibliotek läses med en ofiltrerad `RecursiveAll`-vy och
SharePoints inbyggda pagingtoken, vilket undviker listvytröskeln som kan utlösas
av CAML-filter och sortering. Varje sida använder dessutom CSOM-samlingens egen
kontext, så lokala permission-workers kan inte lämna efter sig en felaktig
kontextreferens till nästa bibliotek. Varje token sparas först när hela sidan är
färdigjournalförd. Ett återförsök fortsätter därför från senast färdiga sida
och en ofärdig sida skrivs aldrig till slutrapporten. Om SharePoint returnerar
en full sida utan pagingtoken samtidigt som fler objekt rapporteras stoppar
skriptet biblioteket i stället för att skapa en tyst avhuggen rapport. Dessa
värden kan ändras vid körning:

```powershell
./Invoke-SpoInventory.ps1 -Tenant 'eltelgroup.onmicrosoft.com' -ClientId '<app-registration-client-id>' `
  -PageSize 2000 -MinimumPageSize 100 -RetryCount 3 -RetryDelaySeconds 5
```

Ett lösenordsskyddat PFX stöds genom att lägga lösenordet i
`SPO_INVENTORY_CERT_PASSWORD` före körningen. Efter körningen kan processens
miljövariabler rensas.

```powershell
Remove-Item Env:SPO_INVENTORY_CERT_BASE64 -ErrorAction SilentlyContinue
Remove-Item Env:SPO_INVENTORY_CERT_PASSWORD -ErrorAction SilentlyContinue
```

Ange `-IncludeSubsites:$false` om subsajter inte ska tas med och
`-ExcludeHiddenLibraries` om dolda bibliotek ska hoppas över.

## Rapport

Standardkörningen skapar en rapportmapp med tre CSV-filer per sajt:

```text
reports/sharepoint-inventory-<UTC-tid>/
├── 001-Team-Göteborg/
│   ├── files.csv
│   ├── permissions.csv
│   └── scopes.csv
├── 002-Distrikt-Nord/
│   ├── files.csv
│   ├── permissions.csv
│   └── scopes.csv
├── 003-Team-Uppsala/
│   ├── files.csv
│   ├── permissions.csv
│   └── scopes.csv
├── failures.csv
├── sites.csv
├── libraries.csv
└── summary.json
```

CSV-filerna skrivs strömmande som kommaseparerad UTF-8 med BOM. Text med
kommatecken, citattecken eller radbrytningar escapes enligt CSV-standarden och
datum lagras som ISO 8601 UTC. Även en tom eller otillgänglig sajt får tre filer
med korrekta kolumnrubriker.

`files.csv` innehåller en rad per aktuell fil med sökväg, storlek, skapad,
ändrad, skapad av, ändrad av och `PermissionScopeKey`. `permissions.csv`
innehåller tilldelade roller per scope och `scopes.csv` beskriver själva scopen,
brutet arv och tilldelningstyp.

De globala rapporterna innehåller fel, status per sajt, status per bibliotek och
körningsinställningar. `libraries.csv` och `summary.json` redovisar dessutom
initial/slutlig sidstorlek, metadataanrop, metadatatid, metadatahastighet,
workerantal, permission-batcher, worker-retries, throttlinghändelser,
fallback-scopes och separat behörighetstid. Ett biblioteksfel stoppar inte
exporten av redan färdigställda bibliotek eller efterföljande sajter.

### Power BI

Använd Power BI:s mappanslutning mot den tidsstämplade rapportmappen. Skapa tre
frågor genom att filtrera filnamnet till `files.csv`, `permissions.csv`
respektive `scopes.csv` och kombinera filerna i varje fråga. Alla filer av samma
typ har identiskt schema och innehåller `SiteName` och `SiteUrl`.

Bygg relationerna via `PermissionScopeKey`:

- `scopes` 1 → många `files`
- `scopes` 1 → många `permissions`

Det undviker att filmetadata dupliceras för varje användare, grupp eller roll.

### Valfri XLSX

Med `-OutputFormat Xlsx` eller `Both` skapas även
`sharepoint-inventory.xlsx`. Arbetsboken innehåller:

Arbetsboken innehåller följande flikar:

- `Översikt` – körningstid, inställningar, totalsiffror, återförsök och fel.
- `Filer_001` – en rad per aktuell fil: sökväg, storlek, skapad, ändrad, skapad
  av, ändrad av samt `PermissionScopeKey`. Datum skrivs som riktiga
  Excel-datumceller.
- `Behörigheter_001` – rolltilldelningar på webb-, bibliotek-, mapp- och
  filscopes. Koppla mot `Filer_*` via `PermissionScopeKey`.
- `Scopes_001` – en unik rad per scope, även när scopen saknar tilldelningar som
  kan läsas. `IsUnique` visar brutet arv och `AssignmentType` skiljer direkta
  tilldelningar från den konfigurerade rotwebbens ärvda utgångsläge.
- `Fel_001` – fel som inte hindrade inventeringen av övriga sajter eller
  bibliotek.
- `Sajter` och `Bibliotek` – resultat, volym, varaktighet, sidstorlek,
  återförsök och fel per körd enhet.
- `Om rapporten` – definitioner och avgränsningar.

Alla volymflikar (`Filer_*`, `Behörigheter_*`, `Scopes_*` och `Fel_*`) delas
automatiskt vid 900 000 datarader per flik, under Excels hårda radgräns.

Under körningen används en intern journal i rapportmappen för att kunna läsa
mycket stora bibliotek sida för sida. Den tas bort efter att `sharepoint-inventory.xlsx`
eller CSV-rapporterna har skrivits utan fel. Om exporten avbryts lämnas journalen
kvar för felsökning; den innehåller samma filmetadata som rapporten och ska
hanteras som känslig. Worker-köer, completion-markörer och statusjournaler ligger
också enbart under `.staging`; de innehåller scope- och principaldata men inga
certifikatvärden eller lösenord.

Tilldelade grupper redovisas som grupper; deras medlemmar och mottagare av
delningslänkar expanderas inte. Principaltypen normaliseras till `Person`,
`SharePointGroup` eller `EntraGroup` när SharePoint kan avgöra typen.
