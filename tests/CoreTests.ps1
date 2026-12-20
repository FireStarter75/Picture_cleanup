$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'PictureCleanup.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw $Message
    }
}

function New-TestState {
    return [hashtable]::Synchronized(@{
        Phase = ''
        Processed = 0
        Total = 0
        Current = ''
        Cancel = $false
        Cancelled = $false
        Done = $false
        Error = $null
        Files = @()
        Groups = @()
        Actions = @()
        Errors = @()
        Results = @()
        RunId = ''
        ReviewRunPath = ''
        ReportPath = ''
    })
}

function New-TestBitmap {
    param([string]$Path, [bool]$Flat)
    $bitmap = New-Object Drawing.Bitmap -ArgumentList 64, 64, [Drawing.Imaging.PixelFormat]::Format24bppRgb
    $graphics = $null
    try {
        $graphics = [Drawing.Graphics]::FromImage($bitmap)
        if ($Flat) {
            $graphics.Clear([Drawing.Color]::Gray)
        }
        else {
            $graphics.Clear([Drawing.Color]::White)
            $graphics.DrawLine([Drawing.Pens]::Black, 0, 0, 63, 63)
            $graphics.DrawLine([Drawing.Pens]::Black, 0, 63, 63, 0)
            $graphics.DrawRectangle([Drawing.Pens]::Black, 8, 8, 47, 47)
        }
        $bitmap.Save($Path, [Drawing.Imaging.ImageFormat]::Png)
    }
    finally {
        if ($null -ne $graphics) {
            $graphics.Dispose()
        }
        $bitmap.Dispose()
    }
}

$temp = Join-Path ([IO.Path]::GetTempPath()) ('picture-cleanup-' + [guid]::NewGuid().ToString('N'))
$source = Join-Path $temp 'Source'
$review = Join-Path $temp 'Review'
$null = New-Item -ItemType Directory -Path $source, $review
try {
    Assert-True (Test-PathWithin -Path (Join-Path $source 'a.jpg') -Root $source) 'Path containment failed'
    Assert-True (-not (Test-PathWithin -Path (Join-Path $temp 'Source2/a.jpg') -Root $source)) 'Path prefix boundary failed'
    Assert-True ((ConvertTo-CsvField -Value 'a;b"c') -eq '"a;b""c"') 'CSV escaping failed'

    $a = Join-Path $source 'a.jpg'
    $b = Join-Path $source 'b.jpg'
    $c = Join-Path $source 'c.jpg'
    [IO.File]::WriteAllText($a, 'same-image-bytes')
    [IO.File]::WriteAllText($b, 'same-image-bytes')
    [IO.File]::WriteAllText($c, 'different-image-bytes')
    (Get-Item $a).LastWriteTime = [DateTime]::Now.AddDays(-2)
    (Get-Item $b).LastWriteTime = [DateTime]::Now.AddDays(-1)

    $scan = New-TestState
    Start-PictureCleanupScan -State $scan -SourcePath @($source) -ReviewPath $review -BlurThreshold 100 -MinResolution 400
    Assert-True ($scan.Files.Count -eq 3) "Expected 3 files, got $($scan.Files.Count)"
    Assert-True ($scan.Groups.Count -eq 1) "Expected 1 duplicate group, got $($scan.Groups.Count)"
    Assert-True ($scan.Groups[0].Files.Count -eq 2) 'Duplicate group size failed'
    $keeper = @($scan.Groups[0].Files | Where-Object IsKeeper)[0]
    Assert-True ($keeper.Source -eq $a) 'Oldest file was not selected as keeper'
    Assert-True ($scan.Actions.Count -eq 1) "Expected one proposed action, got $($scan.Actions.Count)"
    Assert-True ($scan.Actions[0].Category -eq 'Duplicaten') 'Duplicate action category failed'
    Assert-True (Test-Path $scan.ReportPath) 'Scan report missing'
    Assert-True ((Get-Content -LiteralPath $scan.ReportPath -Raw).Contains('D0001')) 'Duplicate group missing from report'

    $planned = $scan.Actions[0].Destination
    $null = New-Item -ItemType Directory -Path (Split-Path $planned) -Force
    [IO.File]::WriteAllText($planned, 'existing-content')
    $execute = New-TestState
    Start-PictureCleanupExecution -State $execute -Actions @($scan.Actions[0]) -ReviewRunPath $scan.ReviewRunPath -RunId $scan.RunId
    Assert-True ($execute.Results.Count -eq 1) 'Execution result count failed'
    Assert-True ($execute.Results[0].Status -eq 'Verplaatst') "Execution failed: $($execute.Results[0].Error)"
    Assert-True (-not (Test-Path $b)) 'Duplicate source still exists'
    Assert-True (Test-Path $a) 'Keeper was moved unexpectedly'
    Assert-True ($execute.Results[0].Destination -ne $planned) 'Destination collision did not receive a suffix'
    Assert-True (([IO.File]::ReadAllText($planned)) -eq 'existing-content') 'Existing destination was overwritten'
    Assert-True ((Get-FileSha256 -Path $execute.Results[0].Destination) -eq (Get-FileSha256 -Path $a)) 'Moved hash differs from keeper'
    Assert-True (Test-Path $execute.ReportPath) 'Execution report missing'

    $changed = Join-Path $source 'changed.jpg'
    [IO.File]::WriteAllText($changed, 'before')
    $oldHash = Get-FileSha256 -Path $changed
    [IO.File]::WriteAllText($changed, 'after')
    $action = [pscustomobject]@{
        ActionId = 90
        FileId = 90
        Category = 'Duplicaten'
        Source = $changed
        Root = $source
        Destination = (Join-Path $scan.ReviewRunPath 'Duplicaten/changed.jpg')
        SizeBytes = 5
        ExpectedHash = $oldHash
        ExpectedLastWriteTime = (Get-Item $changed).LastWriteTime
    }
    $hashState = New-TestState
    Start-PictureCleanupExecution -State $hashState -Actions @($action) -ReviewRunPath $scan.ReviewRunPath -RunId $scan.RunId
    Assert-True ($hashState.Results[0].Status -eq 'Mislukt') 'Changed source was not rejected'
    Assert-True (Test-Path $changed) 'Changed source was moved unexpectedly'

    $unique = Join-Path $source 'unique.jpg'
    [IO.File]::WriteAllText($unique, 'unique')
    $oldTimestamp = (Get-Item $unique).LastWriteTime
    (Get-Item $unique).LastWriteTime = $oldTimestamp.AddSeconds(-10)
    $timestampAction = [pscustomobject]@{
        ActionId = 91
        FileId = 91
        Category = 'TeBeoordelen'
        Source = $unique
        Root = $source
        Destination = (Join-Path $scan.ReviewRunPath 'TeBeoordelen/unique.jpg')
        SizeBytes = 6
        ExpectedHash = ''
        ExpectedLastWriteTime = $oldTimestamp
    }
    $timestampState = New-TestState
    Start-PictureCleanupExecution -State $timestampState -Actions @($timestampAction) -ReviewRunPath $scan.ReviewRunPath -RunId $scan.RunId
    Assert-True ($timestampState.Results[0].Status -eq 'Mislukt') 'Changed timestamp was not rejected'
    Assert-True (Test-Path $unique) 'File with changed timestamp was moved unexpectedly'

    $outsideAction = [pscustomobject]@{
        ActionId = 92
        FileId = 92
        Category = 'Ordenen'
        Source = $a
        Root = $source
        Destination = (Join-Path $temp 'Outside/a.jpg')
        SizeBytes = (Get-Item $a).Length
        ExpectedHash = (Get-FileSha256 -Path $a)
        ExpectedLastWriteTime = (Get-Item $a).LastWriteTime
    }
    $outsideState = New-TestState
    Start-PictureCleanupExecution -State $outsideState -Actions @($outsideAction) -ReviewRunPath $scan.ReviewRunPath -RunId $scan.RunId
    Assert-True ($outsideState.Results[0].Status -eq 'Mislukt') 'Out-of-root organize action was not rejected'
    Assert-True (Test-Path $a) 'Out-of-root organize action moved the source'

    $blockedReview = Join-Path $temp 'BlockedReview'
    [IO.File]::WriteAllText($blockedReview, 'not-a-directory')
    $blockedAction = [pscustomobject]@{
        ActionId = 93
        FileId = 93
        Category = 'Duplicaten'
        Source = $a
        Root = $source
        Destination = (Join-Path $blockedReview 'Duplicaten/a.jpg')
        SizeBytes = (Get-Item $a).Length
        ExpectedHash = (Get-FileSha256 -Path $a)
        ExpectedLastWriteTime = (Get-Item $a).LastWriteTime
    }
    $blockedState = New-TestState
    $blockedFailed = $false
    try {
        Start-PictureCleanupExecution -State $blockedState -Actions @($blockedAction) -ReviewRunPath $blockedReview -RunId $scan.RunId
    }
    catch {
        $blockedFailed = $true
    }
    Assert-True $blockedFailed 'Invalid report location did not stop execution'
    Assert-True (Test-Path $a) 'Invalid report location allowed a move before the preflight completed'

    $record = New-FileRecord -File (Get-Item $a) -Root $source -Id 100
    $record.AnalysisStatus = 'Geanalyseerd'
    $record.Category = 'Foto'
    $record.EffectiveDate = [DateTime]'2025-03-15 12:00:00'
    $record.DateSource = 'Test'
    $proposals = @(New-ChangeProposals -Files @($record) -ReviewRunPath $scan.ReviewRunPath -RunId $scan.RunId -Reserved @{})
    Assert-True ($proposals.Count -eq 1 -and $proposals[0].Category -eq 'Ordenen') 'Organize proposal missing'
    Assert-True ($proposals[0].Destination.Contains('2025/03 - maart') -or $proposals[0].Destination.Contains('2025\03 - maart')) 'Dutch year/month destination failed'

    $nestedSource = Join-Path $temp 'NestedSource'
    $nestedReview = Join-Path $temp 'NestedReview'
    $deepDirectory = Join-Path $nestedSource 'Level1/Level2/Level3'
    $null = New-Item -ItemType Directory -Path $deepDirectory, $nestedReview -Force
    $deepFile = Join-Path $deepDirectory 'deep.jpg'
    [IO.File]::WriteAllText($deepFile, 'deep')
    $nestedScan = New-TestState
    Start-PictureCleanupScan -State $nestedScan -SourcePath @($nestedSource) -ReviewPath $nestedReview -BlurThreshold 100 -MinResolution 400
    Assert-True ($nestedScan.Files.Count -eq 1) 'Recursive scan did not find exactly one deep file'
    Assert-True ($nestedScan.Files[0].Source -eq $deepFile) 'Recursive scan found the wrong file'
    Assert-True ($nestedScan.ScannedDirectories -ge 4) 'Recursive scan did not visit all directory levels'
    Assert-True ($nestedScan.SkippedDirectories -eq 0) 'Recursive scan unexpectedly skipped a directory'
    Assert-True (Test-Path $nestedScan.DirectoryReportPath) 'Directory report missing'
    $directoryReport = Get-Content -LiteralPath $nestedScan.DirectoryReportPath -Raw
    Assert-True ($directoryReport.Contains('Level3') -and $directoryReport.Contains('Verwerkt')) 'Directory report lacks visited deep directory'

    if ($env:OS -eq 'Windows_NT') {
        $imageSource = Join-Path $temp 'ImageSource'
        $imageReview = Join-Path $temp 'ImageReview'
        $null = New-Item -ItemType Directory -Path $imageSource, $imageReview
        New-TestBitmap -Path (Join-Path $imageSource 'sharp.png') -Flat $false
        New-TestBitmap -Path (Join-Path $imageSource 'flat.png') -Flat $true
        $imageScan = New-TestState
        Start-PictureCleanupScan -State $imageScan -SourcePath @($imageSource) -ReviewPath $imageReview -BlurThreshold 0 -MinResolution 32
        Assert-True ($imageScan.Files.Count -eq 2) 'Windows image scan count failed'
        foreach ($file in $imageScan.Files) {
            Assert-True ($file.AnalysisStatus -eq 'Geanalyseerd') "Image analysis failed for $($file.Name): $($file.Error)"
            Assert-True ($file.Width -eq 64 -and $file.Height -eq 64) 'Image dimensions failed'
            Assert-True ($null -ne $file.BlurScore) 'Blur score missing'
            Assert-True ($file.DateSource -eq 'LastWriteTime') 'File-date fallback failed'
        }
        Assert-True (@($imageScan.Actions | Where-Object Category -eq 'Ordenen').Count -eq 2) 'Image organize proposals failed'
        'Windows System.Drawing tests: OK'
    }
    else {
        'Windows System.Drawing tests: SKIPPED'
    }
    'Core integration tests: OK'
}
finally {
    if (Test-Path $temp) {
        Remove-Item -LiteralPath $temp -Recurse -Force
    }
}
