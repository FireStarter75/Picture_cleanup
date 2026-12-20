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
        DirectoryReportPath = ''
        DirectoryAudit = @()
        ScannedDirectories = 0
        SkippedDirectories = 0
        IncludeOneDrive = $false
    })
}

function New-TestDirectoryLink {
    param([string]$Path, [string]$Target)
    if ($env:OS -eq 'Windows_NT') {
        $null = & cmd.exe /d /c "mklink /J `"$Path`" `"$Target`""
        if ($LASTEXITCODE -ne 0) {
            throw "Kan geen testjunction maken: $Path"
        }
    }
    else {
        $null = New-Item -ItemType SymbolicLink -Path $Path -Target $Target
    }
}

$temp = Join-Path ([IO.Path]::GetTempPath()) ('picture-onedrive-tests-' + [guid]::NewGuid().ToString('N'))
$oneDrive = Join-Path $temp 'OneDrive'
$source = Join-Path $oneDrive 'Source'
$external = Join-Path $oneDrive 'External'
$review = Join-Path $temp 'Review'
$null = New-Item -ItemType Directory -Path $source, $external, $review
[IO.File]::WriteAllText((Join-Path $source 'root.jpg'), 'root')
[IO.File]::WriteAllText((Join-Path $external 'linked.jpg'), 'linked')
$link = Join-Path $source 'LinkedFolder'
New-TestDirectoryLink -Path $link -Target $external
$previous = [Environment]::GetEnvironmentVariable('OneDrive')
[Environment]::SetEnvironmentVariable('OneDrive', $oneDrive)
$expectedOff = 1
$expectedOn = 2
$directLink = $null
if ($env:OS -ne 'Windows_NT') {
    $directLink = Join-Path $source 'direct.jpg'
    $null = New-Item -ItemType SymbolicLink -Path $directLink -Target (Join-Path $external 'linked.jpg')
    $expectedOff = 2
    $expectedOn = 3
}

$backgroundPs = $null
$backgroundRunspace = $null
try {
    $off = New-TestState
    Start-PictureCleanupScan -State $off -SourcePath @($source) -ReviewPath $review -BlurThreshold 100 -MinResolution 400
    Assert-True ($off.Files.Count -eq $expectedOff) "Opt-out file count failed: $($off.Files.Count)"
    Assert-True ($off.SkippedDirectories -eq 1) 'Opt-out did not skip the directory link'
    if ($null -ne $directLink) {
        $skippedFile = @($off.Files | Where-Object { $_.Name -eq 'direct.jpg' })[0]
        Assert-True ($skippedFile.Status -eq 'Overgeslagen') 'Opt-out did not skip the file link'
    }

    $on = New-TestState
    Start-PictureCleanupScan -State $on -SourcePath @($source) -ReviewPath $review -BlurThreshold 100 -MinResolution 400 -IncludeOneDrive
    Assert-True ($on.Files.Count -eq $expectedOn) "Opt-in file count failed: $($on.Files.Count)"
    Assert-True ($on.SkippedDirectories -eq 0) 'Opt-in unexpectedly skipped the directory link'
    $audit = Get-Content -LiteralPath $on.DirectoryReportPath -Raw
    Assert-True ($audit.Contains('LinkedFolder') -and $audit.Contains('OneDrive-reparse point meegenomen')) 'Directory inclusion missing from map report'
    if ($null -ne $directLink) {
        $includedFile = @($on.Files | Where-Object { $_.Name -eq 'direct.jpg' })[0]
        Assert-True ($includedFile.Status -ne 'Overgeslagen') 'Opt-in left the file link skipped'
        Assert-True (@($includedFile.Reasons | Where-Object { $_.Contains('meegenomen') }).Count -eq 1) 'File inclusion reason missing'
    }

    $cycleSource = Join-Path $oneDrive 'CycleSource'
    $null = New-Item -ItemType Directory -Path $cycleSource
    [IO.File]::WriteAllText((Join-Path $cycleSource 'root.jpg'), 'cycle')
    New-TestDirectoryLink -Path (Join-Path $cycleSource 'Loop') -Target $cycleSource
    $cycle = New-TestState
    Start-PictureCleanupScan -State $cycle -SourcePath @($cycleSource) -ReviewPath $review -BlurThreshold 100 -MinResolution 400 -IncludeOneDrive
    Assert-True ($cycle.Files.Count -eq 1) 'Cycle scan returned unexpected files'
    Assert-True ($cycle.SkippedDirectories -eq 1) 'Cycle was not stopped exactly once'
    Assert-True (@($cycle.Errors | Where-Object { $_.Contains('lus') }).Count -gt 0) 'Cycle warning missing'
    $cycleReport = Get-Content -LiteralPath $cycle.DirectoryReportPath -Raw
    Assert-True ($cycleReport.Contains('reparse-lus')) 'Cycle missing from directory report'

    $background = New-TestState
    $backgroundRunspace = [runspacefactory]::CreateRunspace()
    $backgroundPs = [powershell]::Create()
    $backgroundRunspace.ApartmentState = [Threading.ApartmentState]::MTA
    $backgroundRunspace.Open()
    $backgroundPs.Runspace = $backgroundRunspace
    $operation = {
        param($ScriptPath, $State, $Sources, $Review, $OneDriveOptIn)
        . $ScriptPath
        try {
            Start-PictureCleanupScan -State $State -SourcePath $Sources -ReviewPath $Review -BlurThreshold 100 -MinResolution 400 -IncludeOneDrive:$OneDriveOptIn
        }
        catch {
            $State.Error = $_.Exception.ToString()
        }
        finally {
            $State.Done = $true
        }
    }
    [void]$backgroundPs.AddScript($operation.ToString())
    [void]$backgroundPs.AddArgument($script:PictureCleanupScriptPath)
    [void]$backgroundPs.AddArgument($background)
    [void]$backgroundPs.AddArgument([string[]]@($source))
    [void]$backgroundPs.AddArgument($review)
    [void]$backgroundPs.AddArgument($true)
    $async = $backgroundPs.BeginInvoke()
    while (-not $async.IsCompleted) {
        Start-Sleep -Milliseconds 20
    }
    $null = $backgroundPs.EndInvoke($async)
    Assert-True ([string]::IsNullOrEmpty([string]$background.Error)) 'Background OneDrive scan failed'
    Assert-True ($background.IncludeOneDrive) 'IncludeOneDrive was lost in the background runspace'
    Assert-True ($background.Files.Count -eq $expectedOn) 'Background OneDrive file count failed'
    'OneDrive tests: OK'
}
finally {
    if ($null -ne $backgroundPs) {
        $backgroundPs.Dispose()
    }
    if ($null -ne $backgroundRunspace) {
        $backgroundRunspace.Dispose()
    }
    [Environment]::SetEnvironmentVariable('OneDrive', $previous)
    if (Test-Path $temp) {
        Remove-Item -LiteralPath $temp -Recurse -Force
    }
}
