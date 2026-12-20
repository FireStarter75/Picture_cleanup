$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if ($env:OS -ne 'Windows_NT') {
    Write-Host 'Build smoke test: SKIPPED (alleen Windows)'
    exit 0
}

$root = Split-Path -Parent $PSScriptRoot
$inputScript = Join-Path $root 'PictureCleanup.ps1'
$buildScript = Join-Path $root 'tools/Build-LocalExe.ps1'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('picture-build-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $temp
$outputFile = Join-Path $temp 'PictureCleanup.exe'

try {
    & $buildScript -InputScript $inputScript -OutputFile $outputFile
    if (-not (Test-Path -LiteralPath $outputFile -PathType Leaf)) {
        throw 'De build heeft geen exe gemaakt.'
    }
    $bytes = [IO.File]::ReadAllBytes($outputFile)
    if ($bytes.Length -eq 0) {
        throw 'De gebouwde exe is leeg.'
    }
    $assembly = [Reflection.Assembly]::Load($bytes)
    $resourceNames = @($assembly.GetManifestResourceNames())
    if ($resourceNames -notcontains 'PictureCleanup.ps1') {
        throw 'De exe bevat geen PictureCleanup.ps1-resource.'
    }
    $stream = $assembly.GetManifestResourceStream('PictureCleanup.ps1')
    $reader = New-Object System.IO.StreamReader -ArgumentList $stream
    try {
        $embedded = $reader.ReadToEnd()
    }
    finally {
        $reader.Dispose()
        $stream.Dispose()
    }
    $source = [IO.File]::ReadAllText($inputScript)
    if ($embedded -ne $source) {
        throw 'Het ingebedde script wijkt af van de bron.'
    }
    'Build smoke test: OK'
}
finally {
    if (Test-Path $temp) {
        Remove-Item -LiteralPath $temp -Recurse -Force
    }
}
