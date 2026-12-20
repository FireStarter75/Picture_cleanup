# Picture Cleanup

Picture Cleanup is een lokale foto-opruimtool voor Windows 11. Het project bestaat uit één PowerShell-script met een moderne WPF-interface. De tool gebruikt Windows PowerShell 5.1 en standaard .NET-onderdelen; er zijn geen externe modules of packages nodig.

## Functies

- Droge recursieve scan van zelf gekozen bronmappen en alle gewone submappen, met standaarddetectie van Afbeeldingen en OneDrive-fotomappen.
- Een `Maprapport.csv` met elk bezocht, overgeslagen of mislukt mappad en de reden.
- Opt-in voor OneDrive-reparse points met een downloadwaarschuwing en canonieke lusbeveiliging; standaard uitgeschakeld.
- Exacte duplicaten op basis van streaming SHA-256, niet op bestandsnaam.
- Automatische bewaarderkeuze op oudste `LastWriteTime`, daarna `CreationTime` en volledige padnaam.
- Duplicaatgroepen met preview, alternatieve bewaarderkeuze en goedkeuring per groep of in bulk.
- Scherpte-analyse met de variantie van de Laplaciaan en een instelbare drempel.
- Signalering van screenshots, kleine afbeeldingen en andere te beoordelen bestanden, altijd met reden.
- Voorstellen om foto's te ordenen in `Jaar\MM - maand`, op basis van EXIF of `LastWriteTime`.
- Afzonderlijk goedkeuringsscherm voor elke voorgestelde verplaatsing, met filters en bulkselectie.
- Uitvoering op de achtergrond met voortgang, annuleren en een laatste bevestigingsdialoog.
- UTF-8 CSV-rapporten met puntkomma's voor Nederlandse Excel.

## Vereisten

- Windows 11 of een recente Windows-versie met Windows PowerShell 5.1.
- .NET-onderdelen WPF, Windows Forms en System.Drawing die standaard bij Windows horen.
- Schrijfrechten op de gekozen reviewmap en rechten om geselecteerde bronbestanden te verplaatsen.

## Starten

Open Windows PowerShell in de projectmap en voer uit:

```powershell
powershell.exe -STA -NoProfile -File .\PictureCleanup.ps1
```

De STA-modus is vereist voor WPF. Optionele parameters:

```powershell
powershell.exe -STA -NoProfile -File .\PictureCleanup.ps1 `
  -SourcePath 'D:\Foto' `
  -ReviewPath 'D:\PictureCleanupReview' `
  -BlurThreshold 100 `
  -MinResolution 400
```

Zonder `-SourcePath` kiest de tool de beschikbare standaardfotomappen. Extra mappen kunnen ook in de GUI worden toegevoegd. Kies bij **Map toevoegen** of **Bladeren** de bovenliggende map en klik op **Openen**; je hoeft geen bestand te selecteren. Gewone submappen worden recursief meegenomen.

## Lokaal een exe bouwen

Je kunt op je eigen Windows-pc een single-file `PictureCleanup.exe` bouwen zonder GitHub Actions en zonder PS2EXE. De build gebruikt de standaard `.NET Framework`-compiler `csc.exe` en Windows PowerShell 5.1.

1. Download en pak de nieuwste bronbestanden uit.
2. Sluit een eventuele geopende `PictureCleanup.exe` voordat je opnieuw bouwt.
3. Open PowerShell in de uitgepakte map en voer uit:

```powershell
Unblock-File -LiteralPath '.\tools\Build-LocalExe.ps1'
powershell.exe -STA -NoProfile -ExecutionPolicy RemoteSigned -File '.\tools\Build-LocalExe.ps1' -CreateShortcut
```

De build maakt `PictureCleanup.exe` in de projectmap en, met `-CreateShortcut`, ook **Picture Cleanup.lnk** op je bureaublad. Een ander uitvoerpad kan met `-OutputFile` worden opgegeven.

De exe bevat het PowerShell-script als ingebedde resource. Bij iedere start pakt hij een actuele kopie uit naar `%LOCALAPPDATA%\PictureCleanup\PictureCleanup.ps1` en start hij Windows PowerShell verborgen met `RemoteSigned`. Daardoor blijven het scriptpad en de achtergrond-runspaces werken zoals bij de gewone PowerShell-start. Windows PowerShell 5.1 blijft dus vereist.

De exe is **unsigned**. Windows SmartScreen of antivirus kan een waarschuwing tonen; start alleen een exe die je zelf uit deze bronbestanden hebt gebouwd.

## Werkwijze

1. **Start droge scan**
   De scan verplaatst geen foto's. Hij maakt alleen een runmap met `Scanrapport.csv` en `Maprapport.csv` in de reviewmap. De reviewmap mag niet binnen een bronmap liggen en geen bronmap omsluiten. Vink **OneDrive meenemen** alleen aan als je wilt dat OneDrive-placeholders worden gedownload voor hashing en analyse; elke inschakeling vraagt opnieuw om bevestiging.

2. **Beoordeel duplicaten**
   Selecteer een groep en bekijk de bestanden en preview. Het oudste bestand is standaard de bewaarder. Kies eventueel een ander bestand met **Behoud geselecteerd bestand** en keur de groep daarna goed. Een groep goedkeuren selecteert alleen de overige kopieën, nooit de gekozen bewaarder.

3. **Beoordeel wijzigingen**
   Op het tabblad **Wijzigingen** staat elke voorgestelde actie met bron, bestemming en reden. Gebruik de selectievakjes, categoriefilter, zoekfilter of bulkselectie. Ook ordeningsvoorstellen zijn standaard niet geselecteerd.

4. **Voer selectie uit**
   Het tabblad **Uitvoeren** toont aantallen en MB per categorie. Na de expliciete bevestigingsdialoog worden alleen geselecteerde acties uitgevoerd.

## Veiligheid

- De tool verwijdert nooit zelf foto's en gebruikt geen prullenbak.
- Reviewacties verplaatsen naar `Reviewmap\RunId\Duplicaten`, `TeBeoordelen` of `Wazig`.
- Ordenen verplaatst alleen binnen de eigen bronroot.
- Bestaande bestanden worden nooit overschreven; bij een conflict komt een numeriek suffix.
- Vóór verplaatsing wordt het bestand opnieuw gehasht. Bij duplicaten moet de hash nog overeenkomen met de scan.
- Voor bestanden zonder scanhash worden bestandsgrootte en `LastWriteTime` gecontroleerd op wijzigingen sinds de scan.
- Na verplaatsing wordt de hash opnieuw gecontroleerd.
- `Uitvoeringsrapport.csv` bevat de werkelijke bron, bestemming, hash, status en eventuele fout van elke verwerkte actie.
- OneDrive-placeholders en andere reparse points worden standaard overgeslagen om onverwachte downloads en maplussen te voorkomen. Met **OneDrive meenemen** worden alleen paden onder de gedetecteerde OneDrive-roots opgenomen; andere junctions blijven overgeslagen. Canonieke doelpaden voorkomen dat een map via een link opnieuw of in een lus wordt gelezen. Ook meegenomen en overgeslagen submappen en mapfouten worden gemeld.

`Scanrapport.csv` is een momentopname van de droge scan. `Maprapport.csv` toont welke bron- en submappen zijn verwerkt, overgeslagen of mislukt, inclusief de reden. `Uitvoeringsrapport.csv` is het gezaghebbende rapport voor daadwerkelijk uitgevoerde acties.

## Formaten en beeldanalyse

De inventarisatie en duplicaatdetectie ondersteunen `.jpg`, `.jpeg`, `.png`, `.heic`, `.webp`, `.bmp`, `.tif`, `.tiff` en `.gif`.

De mogelijkheden voor resolutie, EXIF, scherpte en preview hangen af van de geïnstalleerde System.Drawing- en Windows-codecs. HEIC en WebP worden zonder geschikte codec gemarkeerd als `NietAnalyseerbaar`. Zo'n fout wordt nooit geïnterpreteerd als wazig of te klein. Niet-analyseerbare bestanden worden niet automatisch als ordeningsvoorstel aangeboden.

De blur-drempel is een instelbaar startpunt, geen universeel kwaliteitsoordeel. Controleer daarom altijd de score en de afbeelding voordat je een actie goedkeurt.

## Performance

- Afbeeldingen worden één voor één geopend en direct weer vrijgegeven.
- Hashes worden streaming berekend; alleen bestanden met een gelijke grootte zijn kandidaten voor duplicaatdetectie.
- De GUI gebruikt virtualisatie en voert scans en verplaatsingen in een achtergrond-runspace uit.
- Voor grote verzamelingen is metadata van de scan wel in geheugen nodig; afbeeldingsdata wordt niet vastgehouden.

## Tests

Voer de zelfstandige tests zonder extra modules uit:

```powershell
powershell.exe -NoProfile -File .\tests\CoreTests.ps1
powershell.exe -STA -NoProfile -File .\tests\GuiSmokeTest.ps1
powershell.exe -NoProfile -File .\tests\BuildSmokeTest.ps1
powershell.exe -NoProfile -File .\tests\OneDriveTests.ps1
```

De kerntests gebruiken uitsluitend tijdelijke bestanden en controleren onder meer duplicaten, bewaarderkeuze, CSV-escaping, botsingen, hash- en tijdstempelbeveiliging, rootvalidatie, recursieve submapscans, maprapportage, verplaatsing en ordeningsvoorstellen. Op Windows komen echte `System.Drawing`-afbeeldingstests bij. De GUI-smoketest laadt de volledige XAML via `XamlReader` zonder het venster te openen. De build-smoketest compileert de exe tijdelijk en vergelijkt de ingebedde script-resource met het bronbestand. De OneDrive-tests controleren opt-in/opt-out, map- en bestandslinks, rapportages, lusbeveiliging en doorgifte via achtergrond-runspaces met lokale testlinks; er wordt geen echte OneDrive-data gedownload. De interactieve interface en geïnstalleerde codecs moeten aanvullend op de doelmachine handmatig worden gecontroleerd.
