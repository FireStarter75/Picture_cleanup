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

& $compiler @arguments
if ($LASTEXITCODE -ne 0) {
    throw "De C#-compilatie is mislukt met exitcode $LASTEXITCODE."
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
