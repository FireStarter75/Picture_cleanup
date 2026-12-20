[CmdletBinding()]
param(
    [string]$InputScript = '',
    [string]$OutputFile = '',
    [switch]$CreateShortcut
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$toolsDirectory = $PSScriptRoot
if ([string]::IsNullOrEmpty($toolsDirectory)) {
    $toolsDirectory = Split-Path -Parent $PSCommandPath
}
$projectRoot = Split-Path -Parent $toolsDirectory
if ([string]::IsNullOrWhiteSpace($InputScript)) {
    $InputScript = Join-Path $projectRoot 'PictureCleanup.ps1'
}
if ([string]::IsNullOrWhiteSpace($OutputFile)) {
    $OutputFile = Join-Path $projectRoot 'PictureCleanup.exe'
}

$InputScript = [IO.Path]::GetFullPath($InputScript)
$OutputFile = [IO.Path]::GetFullPath($OutputFile)
$launcherSource = Join-Path $toolsDirectory 'Launcher.cs'

if (-not (Test-Path -LiteralPath $InputScript -PathType Leaf)) {
    throw "PowerShell-script niet gevonden: $InputScript"
}
if (-not (Test-Path -LiteralPath $launcherSource -PathType Leaf)) {
    throw "Launcher-bronbestand niet gevonden: $launcherSource"
}

$frameworkDirectory = [Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()
$compiler = Join-Path $frameworkDirectory 'csc.exe'
if (-not (Test-Path -LiteralPath $compiler -PathType Leaf)) {
    throw "De .NET Framework C#-compiler is niet gevonden: $compiler"
}

$outputDirectory = Split-Path -Parent $OutputFile
if (-not [string]::IsNullOrEmpty($outputDirectory)) {
    $null = New-Item -ItemType Directory -Path $outputDirectory -Force
}

$arguments = @(
    '-nologo',
    '-target:winexe',
    '-reference:System.Windows.Forms.dll',
    ('-out:"{0}"' -f $OutputFile),
    ('-resource:"{0}",PictureCleanup.ps1' -f $InputScript),
    ('"{0}"' -f $launcherSource)
)

$compilerOutput = @(& $compiler @arguments 2>&1)
$compilerExitCode = $LASTEXITCODE
if ($compilerOutput.Count -gt 0) {
    $compilerOutput | ForEach-Object { Write-Host ("{0}" -f $_) }
}
if ($compilerExitCode -ne 0) {
    $details = ($compilerOutput | Out-String -Width 4096).Trim()
    if ([string]::IsNullOrWhiteSpace($details)) {
        $details = 'De compiler gaf geen aanvullende foutinformatie.'
    }
    throw "De C#-compilatie is mislukt met exitcode $compilerExitCode.`n$details"
}

$executable = Get-Item -LiteralPath $OutputFile
if ($executable.Length -eq 0) {
    throw 'De build heeft een leeg uitvoerbestand gemaakt.'
}

if ($CreateShortcut) {
    $desktop = [Environment]::GetFolderPath([Environment+SpecialFolder]::Desktop)
    $shortcutPath = Join-Path $desktop 'Picture Cleanup.lnk'
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $null
    try {
        $shortcut = $shell.CreateShortcut($shortcutPath)
        $shortcut.TargetPath = $executable.FullName
        $shortcut.WorkingDirectory = $executable.DirectoryName
        $shortcut.Description = 'Picture Cleanup'
        $shortcut.Save()
    }
    finally {
        if ($null -ne $shortcut) {
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shortcut)
        }
        [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell)
    }
    Write-Host "Snelkoppeling gemaakt: $shortcutPath"
}

Write-Host "EXE gemaakt: $($executable.FullName) ($([Math]::Round($executable.Length / 1KB, 1)) KB)"
