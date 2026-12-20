[CmdletBinding()]
param(
    [string[]]$SourcePath = @(),
    [string]$ReviewPath = (Join-Path $HOME 'PictureCleanup'),
    [ValidateRange(0, 1000000)]
    [double]$BlurThreshold = 100,
    [ValidateRange(1, 10000)]
    [int]$MinResolution = 400,
    [switch]$IncludeOneDrive
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$script:PictureCleanupScriptPath = $PSCommandPath
$script:PictureExtensions = @('.jpg', '.jpeg', '.png', '.heic', '.webp', '.bmp', '.tif', '.tiff', '.gif')
$script:Gui = @{
    Controls = @{}
    GroupsTable = $null
    DuplicateFilesTable = $null
    ChangesTable = $null
    Files = @()
    Groups = @()
    Actions = @()
    State = $null
    Runspace = $null
    PowerShell = $null
    Async = $null
    Timer = $null
    Operation = ''
    ReportPath = ''
    ReviewRunPath = ''
    RunId = ''
    Initializing = $false
}

function Test-PathWithin {
    param([string]$Path, [string]$Root)
    $fullPath = [IO.Path]::GetFullPath($Path)
    $fullRoot = [IO.Path]::GetFullPath($Root).TrimEnd([char[]]@('\', '/'))
    $rootWithSeparator = $fullRoot + [IO.Path]::DirectorySeparatorChar
    return $fullPath.Equals($fullRoot, [StringComparison]::OrdinalIgnoreCase) -or
        $fullPath.StartsWith($rootWithSeparator, [StringComparison]::OrdinalIgnoreCase)
}

function Get-UniqueDestinationPath {
    param([string]$Path, [hashtable]$Reserved)
    if ($null -eq $Reserved) {
        $Reserved = @{}
    }
    $directory = [IO.Path]::GetDirectoryName($Path)
    $name = [IO.Path]::GetFileNameWithoutExtension($Path)
    $extension = [IO.Path]::GetExtension($Path)
    $candidate = $Path
    $suffix = 1
    while ((Test-Path -LiteralPath $candidate) -or $Reserved.ContainsKey($candidate)) {
        $candidate = Join-Path $directory ('{0}_{1}{2}' -f $name, $suffix, $extension)
        $suffix++
    }
    $Reserved[$candidate] = $true
    return $candidate
}

function Get-FileSha256 {
    param([string]$Path)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    $stream = $null
    try {
        $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
        $hash = $algorithm.ComputeHash($stream)
        return [BitConverter]::ToString($hash).Replace('-', '')
    }
    finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
        $algorithm.Dispose()
    }
}

function Get-OneDriveRootPath {
    $unique = @{}
    foreach ($variable in @('OneDrive', 'OneDriveCommercial', 'OneDriveConsumer')) {
        $base = [Environment]::GetEnvironmentVariable($variable)
        if (-not [string]::IsNullOrWhiteSpace($base)) {
            try {
                $fullPath = [IO.Path]::GetFullPath($base)
                if (-not $unique.ContainsKey($fullPath)) {
                    $unique[$fullPath] = $true
                    Write-Output $fullPath
                }
            }
            catch {
            }
        }
    }
}

function Test-OneDrivePath {
    param([string]$Path, [string[]]$OneDriveRoots)
    foreach ($root in $OneDriveRoots) {
        if (-not [string]::IsNullOrWhiteSpace($root) -and (Test-PathWithin -Path $Path -Root $root)) {
            return $true
        }
    }
    return $false
}

function Get-CanonicalDirectoryPath {
    param([string]$Path)
    if ($env:OS -ne 'Windows_NT') {
        $item = Get-Item -LiteralPath $Path -Force
        if ($null -ne $item.PSObject.Methods['ResolveLinkTarget']) {
            $target = $item.ResolveLinkTarget($true)
            if ($null -ne $target) {
                return $target.FullName
            }
        }
        return [IO.Path]::GetFullPath($Path)
    }
    if ($null -eq ('PictureCleanup.NativeMethods' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
namespace PictureCleanup
{
    public static class NativeMethods
    {
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        public static extern IntPtr CreateFile(string fileName, uint desiredAccess, uint shareMode, IntPtr securityAttributes, uint creationDisposition, uint flagsAndAttributes, IntPtr templateFile);

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        public static extern uint GetFinalPathNameByHandle(IntPtr file, StringBuilder filePath, uint filePathLength, uint flags);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool CloseHandle(IntPtr handle);
    }
}
'@
    }
    $handle = [PictureCleanup.NativeMethods]::CreateFile($Path, 0, 7, [IntPtr]::Zero, 3, 0x02000000, [IntPtr]::Zero)
    if ($handle -eq [IntPtr]::Zero -or $handle.ToInt64() -eq -1) {
        return [IO.Path]::GetFullPath($Path)
    }
    try {
        $builder = New-Object System.Text.StringBuilder -ArgumentList 32768
        $length = [PictureCleanup.NativeMethods]::GetFinalPathNameByHandle($handle, $builder, 32768, 0)
        if ($length -gt 0 -and $length -lt 32768) {
            return $builder.ToString()
        }
        return [IO.Path]::GetFullPath($Path)
    }
    finally {
        [void][PictureCleanup.NativeMethods]::CloseHandle($handle)
    }
}

function Get-DefaultSourcePath {
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    $myPictures = [Environment]::GetFolderPath([Environment+SpecialFolder]::MyPictures)
    if (-not [string]::IsNullOrWhiteSpace($myPictures)) {
        [void]$candidates.Add($myPictures)
    }
    foreach ($variable in @('OneDrive', 'OneDriveCommercial', 'OneDriveConsumer')) {
        $base = [Environment]::GetEnvironmentVariable($variable)
        if (-not [string]::IsNullOrWhiteSpace($base)) {
            [void]$candidates.Add((Join-Path $base 'Pictures'))
            [void]$candidates.Add((Join-Path $base 'Afbeeldingen'))
        }
    }
    $unique = @{}
    foreach ($candidate in $candidates) {
        try {
            if (Test-Path -LiteralPath $candidate -PathType Container) {
                $fullPath = [IO.Path]::GetFullPath($candidate)
                if (-not $unique.ContainsKey($fullPath)) {
                    $unique[$fullPath] = $true
                    Write-Output $fullPath
                }
            }
        }
        catch {
        }
    }
}

function New-FileRecord {
    param([IO.FileInfo]$File, [string]$Root, [int]$Id)
    $reasons = New-Object 'System.Collections.Generic.List[string]'
    return [pscustomobject]@{
        Id = $Id
        Root = $Root
        Source = $File.FullName
        Name = $File.Name
        Extension = $File.Extension.ToLowerInvariant()
        SizeBytes = [long]$File.Length
        LastWriteTime = $File.LastWriteTime
        CreationTime = $File.CreationTime
        Width = 0
        Height = 0
        SHA256 = ''
        BlurScore = $null
        DuplicateGroup = ''
        IsKeeper = $false
        IsDuplicate = $false
        IsReview = $false
        IsBlurry = $false
        Reasons = $reasons
        Category = 'Foto'
        AnalysisStatus = 'NietGeanalyseerd'
        ExifDate = $null
        DateSource = ''
        EffectiveDate = $File.LastWriteTime
        Destination = ''
        ActionType = ''
        Status = 'Nieuw'
        Error = ''
    }
}

function Add-FileReason {
    param([object]$File, [string]$Reason)
    if (-not [string]::IsNullOrWhiteSpace($Reason) -and -not $File.Reasons.Contains($Reason)) {
        [void]$File.Reasons.Add($Reason)
    }
}

function Get-FileReasonText {
    param([object]$File)
    $reasons = @($File.Reasons)
    if ($File.IsDuplicate) {
        $reasons += ('Exact duplicaat in groep {0}; de geselecteerde bewaarder blijft buiten deze actie.' -f $File.DuplicateGroup)
    }
    if ($reasons.Count -eq 0) {
        return $File.Category
    }
    return $reasons -join ' | '
}

function Update-FileCategory {
    param([object]$File)
    if ($File.Status -eq 'Overgeslagen') {
        $File.Category = 'Overgeslagen'
    }
    elseif ($File.IsDuplicate) {
        $File.Category = 'Duplicaten'
    }
    elseif ($File.IsReview) {
        $File.Category = 'TeBeoordelen'
    }
    elseif ($File.IsBlurry) {
        $File.Category = 'Wazig'
    }
    else {
        $File.Category = 'Foto'
    }
}

function Get-ExifDate {
    param([Drawing.Image]$Image)
    try {
        $properties = $Image.PropertyItems
        foreach ($propertyId in @(0x9003, 0x9004, 0x0132)) {
            foreach ($property in $properties) {
                if ($property.Id -ne $propertyId) {
                    continue
                }
                $text = [Text.Encoding]::ASCII.GetString($property.Value).Replace("`0", '').Trim()
                $parsed = [DateTime]::MinValue
                $formats = @('yyyy:MM:dd HH:mm:ss', 'yyyy:MM:dd HH:mm', 'yyyy-MM-dd HH:mm:ss')
                $valid = [DateTime]::TryParseExact($text, $formats, [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::AllowWhiteSpaces, [ref]$parsed)
                if ($valid) {
                    $source = switch ($propertyId) {
                        0x9003 { 'EXIF DateTimeOriginal' }
                        0x9004 { 'EXIF DateTimeDigitized' }
                        default { 'EXIF DateTime' }
                    }
                    return [pscustomobject]@{ Date = $parsed; Source = $source }
                }
            }
        }
    }
    catch {
    }
    return $null
}

function Get-NormalizedBitmap {
    param([Drawing.Image]$Image, [int]$MaximumDimension = 1920)
    $scale = [Math]::Min(1.0, $MaximumDimension / [Math]::Max($Image.Width, $Image.Height))
    $width = [Math]::Max(1, [int][Math]::Round($Image.Width * $scale))
    $height = [Math]::Max(1, [int][Math]::Round($Image.Height * $scale))
    $bitmap = New-Object Drawing.Bitmap -ArgumentList $width, $height, [Drawing.Imaging.PixelFormat]::Format24bppRgb
    $graphics = $null
    try {
        $graphics = [Drawing.Graphics]::FromImage($bitmap)
        $graphics.InterpolationMode = [Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $graphics.PixelOffsetMode = [Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $graphics.CompositingQuality = [Drawing.Drawing2D.CompositingQuality]::HighQuality
        $graphics.DrawImage($Image, 0, 0, $width, $height)
        return $bitmap
    }
    catch {
        $bitmap.Dispose()
        throw
    }
    finally {
        if ($null -ne $graphics) {
            $graphics.Dispose()
        }
    }
}

function Get-LaplacianVariance {
    param([Drawing.Bitmap]$Bitmap)
    $width = $Bitmap.Width
    $height = $Bitmap.Height
    if ($width -lt 3 -or $height -lt 3) {
        return $null
    }
    $rectangle = New-Object Drawing.Rectangle -ArgumentList 0, 0, $width, $height
    $data = $Bitmap.LockBits($rectangle, [Drawing.Imaging.ImageLockMode]::ReadOnly, [Drawing.Imaging.PixelFormat]::Format24bppRgb)
    try {
        $stride = [Math]::Abs($data.Stride)
        $row = New-Object byte[] $stride
        $length = $width * $height
        $gray = New-Object byte[] $length
        for ($y = 0; $y -lt $height; $y++) {
            $source = [IntPtr]::Add($data.Scan0, $y * $data.Stride)
            [Runtime.InteropServices.Marshal]::Copy($source, $row, 0, $stride)
            $targetIndex = $y * $width
            for ($x = 0; $x -lt $width; $x++) {
                $offset = $x * 3
                $blue = [int]$row[$offset]
                $green = [int]$row[$offset + 1]
                $red = [int]$row[$offset + 2]
                $gray[$targetIndex + $x] = [int](($red * 299 + $green * 587 + $blue * 114) / 1000)
            }
        }
    }
    finally {
        $Bitmap.UnlockBits($data)
    }
    $count = 0
    $sum = 0.0
    $sumSquares = 0.0
    for ($y = 1; $y -lt $height - 1; $y++) {
        $rowIndex = $y * $width
        for ($x = 1; $x -lt $width - 1; $x++) {
            $index = $rowIndex + $x
            $laplacian = 4 * [int]$gray[$index] - [int]$gray[$index - 1] - [int]$gray[$index + 1] -
                [int]$gray[$index - $width] - [int]$gray[$index + $width]
            $sum += $laplacian
            $sumSquares += [double]$laplacian * [double]$laplacian
            $count++
        }
    }
    if ($count -eq 0) {
        return $null
    }
    $mean = $sum / $count
    return [Math]::Max(0.0, $sumSquares / $count - $mean * $mean)
}

function Get-ImageAnalysis {
    param([string]$Path)
    $result = [pscustomobject]@{
        Success = $false
        Width = 0
        Height = 0
        BlurScore = $null
        ExifDate = $null
        DateSource = ''
        Error = ''
    }
    $stream = $null
    $image = $null
    $bitmap = $null
    try {
        $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share)
        $image = [Drawing.Image]::FromStream($stream, $false, $false)
        $result.Width = $image.Width
        $result.Height = $image.Height
        $exif = Get-ExifDate -Image $image
        if ($null -ne $exif) {
            $result.ExifDate = $exif.Date
            $result.DateSource = $exif.Source
        }
        $bitmap = Get-NormalizedBitmap -Image $image
        $result.BlurScore = Get-LaplacianVariance -Bitmap $bitmap
        $result.Success = $true
    }
    catch {
        $result.Error = $_.Exception.Message
    }
    finally {
        if ($null -ne $bitmap) {
            $bitmap.Dispose()
        }
        if ($null -ne $image) {
            $image.Dispose()
        }
        if ($null -ne $stream) {
            $stream.Dispose()
        }
    }
    return $result
}

function Add-ReviewIndicators {
    param([object]$File, [int]$MinimumResolution)
    $directory = [IO.Path]::GetDirectoryName($File.Source)
    $segments = $directory -split '[\\/]+'
    foreach ($segment in $segments) {
        if ($segment -ieq 'Screenshots' -or $segment -ieq 'Downloads' -or $segment -ieq 'Schermopnamen') {
            $File.IsReview = $true
            Add-FileReason -File $File -Reason ('Locatie in map {0}' -f $segment)
            break
        }
    }
    if ($File.Name -match '(?i)screenshot|schermopname|img[_ -]?world') {
        $File.IsReview = $true
        Add-FileReason -File $File -Reason 'Bestandsnaam lijkt op een screenshot of schermopname'
    }
    if ($File.AnalysisStatus -eq 'Geanalyseerd' -and
        ($File.Width -lt $MinimumResolution -or $File.Height -lt $MinimumResolution)) {
        $File.IsReview = $true
        Add-FileReason -File $File -Reason ('Resolutie {0}x{1} is kleiner dan {2} pixels op minstens één zijde' -f $File.Width, $File.Height, $MinimumResolution)
    }
}

function New-ChangeProposals {
    param([object[]]$Files, [string]$ReviewRunPath, [string]$RunId, [hashtable]$Reserved)
    $actions = New-Object 'System.Collections.Generic.List[object]'
    $monthNames = @('januari', 'februari', 'maart', 'april', 'mei', 'juni', 'juli', 'augustus', 'september', 'oktober', 'november', 'december')
    $actionId = 0
    foreach ($file in $Files) {
        $file.Destination = ''
        $file.ActionType = ''
        if ($file.Status -eq 'Overgeslagen') {
            continue
        }
        $file.Status = 'Nieuw'
        $category = ''
        $destination = ''
        $reason = ''
        if ($file.Category -in @('Duplicaten', 'TeBeoordelen', 'Wazig')) {
            $category = $file.Category
            $destination = Join-Path (Join-Path $ReviewRunPath $category) $file.Name
            $reason = Get-FileReasonText -File $file
        }
        elseif ($file.Category -eq 'Foto' -and $file.AnalysisStatus -eq 'Geanalyseerd') {
            $date = $file.EffectiveDate
            if ($null -eq $date) {
                continue
            }
            $year = $date.Year.ToString()
            $month = '{0:D2} - {1}' -f $date.Month, $monthNames[$date.Month - 1]
            $destination = Join-Path (Join-Path (Join-Path $file.Root $year) $month) $file.Name
            if ([IO.Path]::GetFullPath($destination).Equals([IO.Path]::GetFullPath($file.Source), [StringComparison]::OrdinalIgnoreCase)) {
                $file.Status = 'ReedsGeordend'
                continue
            }
            $category = 'Ordenen'
            $reason = ('Ordenen op {0:yyyy-MM-dd}; datumbron: {1}' -f $date, $file.DateSource)
        }
        else {
            continue
        }
        $destination = Get-UniqueDestinationPath -Path $destination -Reserved $Reserved
        $file.Destination = $destination
        $file.ActionType = $category
        $file.Status = 'Voorgesteld'
        $actionId++
        [void]$actions.Add([pscustomobject]@{
            ActionId = $actionId
            FileId = $file.Id
            GroupId = $file.DuplicateGroup
            RunId = $RunId
            Category = $category
            Reason = $reason
            Source = $file.Source
            Root = $file.Root
            Destination = $destination
            SizeBytes = $file.SizeBytes
            ExpectedHash = $file.SHA256
            ExpectedLastWriteTime = $file.LastWriteTime
            Selected = $false
            Status = 'Voorgesteld'
            Error = ''
        })
    }
    return $actions.ToArray()
}

function ConvertTo-CsvField {
    param([object]$Value)
    if ($null -eq $Value) {
        return '""'
    }
    if ($Value -is [DateTime]) {
        $text = $Value.ToString('yyyy-MM-dd HH:mm:ss')
    }
    elseif ($Value -is [Array]) {
        $text = $Value -join ' | '
    }
    else {
        $text = [string]$Value
    }
    return '"' + $text.Replace('"', '""') + '"'
}

function Export-Report {
    param([object[]]$Rows, [string[]]$Properties, [string]$Path)
    $parent = [IO.Path]::GetDirectoryName($Path)
    if (-not [string]::IsNullOrEmpty($parent)) {
        $null = New-Item -ItemType Directory -Path $parent -Force
    }
    $encoding = New-Object System.Text.UTF8Encoding -ArgumentList $true
    $writer = New-Object System.IO.StreamWriter -ArgumentList $Path, $false, $encoding
    try {
        $header = @($Properties | ForEach-Object { ConvertTo-CsvField -Value $_ }) -join ';'
        $writer.WriteLine($header)
        foreach ($row in $Rows) {
            $values = @($Properties | ForEach-Object { ConvertTo-CsvField -Value $row.$_ })
            $writer.WriteLine($values -join ';')
        }
    }
    finally {
        $writer.Dispose()
    }
}

function ConvertTo-FileReportRow {
    param([object]$File, [string]$RunId)
    return [pscustomobject]@{
        RunId = $RunId
        FileId = $File.Id
        Source = $File.Source
        Destination = $File.Destination
        SizeBytes = $File.SizeBytes
        Width = $File.Width
        Height = $File.Height
        SHA256 = $File.SHA256
        DuplicateGroup = $File.DuplicateGroup
        IsKeeper = $File.IsKeeper
        BlurScore = $File.BlurScore
        Category = $File.Category
        Reasons = Get-FileReasonText -File $File
        AnalysisStatus = $File.AnalysisStatus
        ExifDate = $File.ExifDate
        EffectiveDate = $File.EffectiveDate
        DateSource = $File.DateSource
        Status = $File.Status
        Error = $File.Error
    }
}

function Add-DirectoryAuditRecord {
    param([object]$List, [string]$Status, [string]$Path, [string]$Reason)
    [void]$List.Add([pscustomobject]@{
        Status = $Status
        Path = $Path
        Reason = $Reason
    })
}

function Start-PictureCleanupScan {
    param([hashtable]$State, [string[]]$SourcePath, [string]$ReviewPath, [double]$BlurThreshold, [int]$MinResolution, [switch]$IncludeOneDrive)
    $runId = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $reviewRunPath = Join-Path $ReviewPath $runId
    $State.RunId = $runId
    $State.ReviewRunPath = $reviewRunPath
    $State.Phase = 'Inventariseren'
    $State.Processed = 0
    $State.Total = -1
    $records = New-Object 'System.Collections.Generic.List[object]'
    $errors = New-Object 'System.Collections.Generic.List[string]'
    $directoryAudit = New-Object 'System.Collections.Generic.List[object]'
    $scannedDirectoryCount = 0
    $skippedDirectoryCount = 0
    $oneDriveRoots = @(Get-OneDriveRootPath)
    $visitedDirectoryTargets = @{}
    $State.IncludeOneDrive = [bool]$IncludeOneDrive
    if ($IncludeOneDrive -and $oneDriveRoots.Count -eq 0) {
        [void]$errors.Add('OneDrive meenemen is actief, maar er is geen OneDrive-root gevonden. Reparse points blijven overgeslagen.')
    }
    $seen = @{}
    $nextId = 0

    foreach ($source in $SourcePath) {
        if ($State.Cancel) {
            $State.Cancelled = $true
            return
        }
        if (-not (Test-Path -LiteralPath $source -PathType Container)) {
            [void]$errors.Add("Bronmap ontbreekt: $source")
            Add-DirectoryAuditRecord -List $directoryAudit -Status 'Mislukt' -Path $source -Reason 'Bronmap ontbreekt'
            $skippedDirectoryCount++
            continue
        }
        $root = Get-Item -LiteralPath $source
        Add-DirectoryAuditRecord -List $directoryAudit -Status 'Bronmap' -Path $root.FullName -Reason ''
        $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
        $stack.Push($root)
        while ($stack.Count -gt 0) {
            if ($State.Cancel) {
                $State.Cancelled = $true
                return
            }
            $directory = $stack.Pop()
            if (Test-PathWithin -Path $directory.FullName -Root $ReviewPath) {
                Add-DirectoryAuditRecord -List $directoryAudit -Status 'Overgeslagen' -Path $directory.FullName -Reason 'Reviewmap uitgesloten'
                $skippedDirectoryCount++
                continue
            }
            if ($IncludeOneDrive) {
                $canonicalDirectory = Get-CanonicalDirectoryPath -Path $directory.FullName
                if ($visitedDirectoryTargets.ContainsKey($canonicalDirectory)) {
                    [void]$errors.Add("Map al bezocht of reparse-lus overgeslagen: $($directory.FullName)")
                    Add-DirectoryAuditRecord -List $directoryAudit -Status 'Overgeslagen' -Path $directory.FullName -Reason 'Dubbel doelpad of reparse-lus voorkomen'
                    $skippedDirectoryCount++
                    continue
                }
                $visitedDirectoryTargets[$canonicalDirectory] = $true
            }
            $scannedDirectoryCount++
            $directoryReason = ''
            if ($IncludeOneDrive -and (($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) -and
                (Test-OneDrivePath -Path $directory.FullName -OneDriveRoots $oneDriveRoots)) {
                $directoryReason = 'OneDrive-reparse point meegenomen'
            }
            Add-DirectoryAuditRecord -List $directoryAudit -Status 'Verwerkt' -Path $directory.FullName -Reason $directoryReason
            try {
                foreach ($file in $directory.EnumerateFiles()) {
                    if ($State.Cancel) {
                        $State.Cancelled = $true
                        return
                    }
                    if ($seen.ContainsKey($file.FullName)) {
                        continue
                    }
                    if ($script:PictureExtensions -notcontains $file.Extension.ToLowerInvariant()) {
                        continue
                    }
                    $seen[$file.FullName] = $true
                    $nextId++
                    $record = New-FileRecord -File $file -Root $root.FullName -Id $nextId
                    $isReparseFile = ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0
                    $includeReparseFile = $isReparseFile -and $IncludeOneDrive -and
                        (Test-OneDrivePath -Path $file.FullName -OneDriveRoots $oneDriveRoots)
                    if ($isReparseFile -and -not $includeReparseFile) {
                        $record.Status = 'Overgeslagen'
                        $record.AnalysisStatus = 'Overgeslagen'
                        Add-FileReason -File $record -Reason 'Reparse point of OneDrive-placeholder overgeslagen'
                        Update-FileCategory -File $record
                    }
                    elseif ($includeReparseFile) {
                        Add-FileReason -File $record -Reason 'OneDrive-placeholder meegenomen; inhoud kan worden gedownload'
                    }
                    [void]$records.Add($record)
                    $State.Processed = $records.Count
                    if ($records.Count % 100 -eq 0) {
                        $State.Current = $file.FullName
                    }
                }
                foreach ($child in $directory.EnumerateDirectories()) {
                    if (Test-PathWithin -Path $child.FullName -Root $ReviewPath) {
                        Add-DirectoryAuditRecord -List $directoryAudit -Status 'Overgeslagen' -Path $child.FullName -Reason 'Reviewmap uitgesloten'
                        $skippedDirectoryCount++
                        continue
                    }
                    if (($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                        $includeReparseDirectory = $IncludeOneDrive -and
                            (Test-OneDrivePath -Path $child.FullName -OneDriveRoots $oneDriveRoots)
                        if (-not $includeReparseDirectory) {
                            [void]$errors.Add("Submap overgeslagen vanwege reparse point: $($child.FullName)")
                            Add-DirectoryAuditRecord -List $directoryAudit -Status 'Overgeslagen' -Path $child.FullName -Reason 'Reparse point buiten OneDrive of optie uitgeschakeld'
                            $skippedDirectoryCount++
                            continue
                        }
                    }
                    $stack.Push($child)
                }
            }
            catch {
                [void]$errors.Add(('Fout in map {0}: {1}' -f $directory.FullName, $_.Exception.Message))
                Add-DirectoryAuditRecord -List $directoryAudit -Status 'Mislukt' -Path $directory.FullName -Reason $_.Exception.Message
                $skippedDirectoryCount++
            }
        }
    }

    $State.Total = $records.Count
    $State.Processed = 0
    $State.Phase = 'Hashen'
    $lengthGroups = @{}
    foreach ($record in $records) {
        if ($record.Status -eq 'Overgeslagen') {
            continue
        }
        $key = [long]$record.SizeBytes
        if (-not $lengthGroups.ContainsKey($key)) {
            $lengthGroups[$key] = New-Object 'System.Collections.Generic.List[object]'
        }
        [void]$lengthGroups[$key].Add($record)
    }
    $candidateCount = 0
    foreach ($entry in $lengthGroups.GetEnumerator()) {
        if ($entry.Value.Count -gt 1) {
            $candidateCount += $entry.Value.Count
        }
    }
    $State.Total = $candidateCount
    $hashGroups = @{}
    $processed = 0
    foreach ($entry in $lengthGroups.GetEnumerator()) {
        if ($entry.Value.Count -lt 2) {
            continue
        }
        foreach ($record in $entry.Value) {
            if ($State.Cancel) {
                $State.Cancelled = $true
                return
            }
            try {
                $record.SHA256 = Get-FileSha256 -Path $record.Source
                if (-not $hashGroups.ContainsKey($record.SHA256)) {
                    $hashGroups[$record.SHA256] = New-Object 'System.Collections.Generic.List[object]'
                }
                [void]$hashGroups[$record.SHA256].Add($record)
            }
            catch {
                $record.Error = $_.Exception.Message
                Add-FileReason -File $record -Reason ('Hash mislukt: {0}' -f $_.Exception.Message)
            }
            $processed++
            $State.Processed = $processed
            $State.Current = $record.Source
        }
    }

    $groups = New-Object 'System.Collections.Generic.List[object]'
    $groupNumber = 0
    foreach ($entry in $hashGroups.GetEnumerator()) {
        if ($entry.Value.Count -lt 2) {
            continue
        }
        $groupNumber++
        $groupId = 'D{0:D4}' -f $groupNumber
        $ordered = @($entry.Value | Sort-Object -Property LastWriteTime, CreationTime, Source -CaseSensitive)
        $keeper = $ordered[0]
        foreach ($record in $ordered) {
            $record.DuplicateGroup = $groupId
            $record.IsKeeper = $record.Id -eq $keeper.Id
            $record.IsDuplicate = -not $record.IsKeeper
        }
        [void]$groups.Add([pscustomobject]@{ Id = $groupId; KeeperId = $keeper.Id; Files = $ordered; Approved = $false })
    }

    $analysisRecords = @($records | Where-Object { $_.Status -ne 'Overgeslagen' -and -not $_.IsDuplicate })
    $State.Phase = 'Analyseren'
    $State.Processed = 0
    $State.Total = $analysisRecords.Count
    $processed = 0
    foreach ($record in $analysisRecords) {
        if ($State.Cancel) {
            $State.Cancelled = $true
            return
        }
        $analysis = Get-ImageAnalysis -Path $record.Source
        if ($analysis.Success) {
            $record.Width = $analysis.Width
            $record.Height = $analysis.Height
            $record.BlurScore = $analysis.BlurScore
            $record.ExifDate = $analysis.ExifDate
            $record.AnalysisStatus = 'Geanalyseerd'
            $record.DateSource = $analysis.DateSource
        }
        else {
            $record.AnalysisStatus = 'NietAnalyseerbaar'
            $record.Error = $analysis.Error
            Add-FileReason -File $record -Reason ('Beeldanalyse niet mogelijk: {0}' -f $analysis.Error)
        }
        $processed++
        $State.Processed = $processed
        $State.Current = $record.Source
    }

    foreach ($group in $groups) {
        $keeper = @($group.Files | Where-Object { $_.IsKeeper })[0]
        foreach ($record in $group.Files) {
            if ($record.IsKeeper) {
                continue
            }
            $record.Width = $keeper.Width
            $record.Height = $keeper.Height
            $record.BlurScore = $keeper.BlurScore
            $record.ExifDate = $keeper.ExifDate
            $record.AnalysisStatus = $keeper.AnalysisStatus
            $record.DateSource = $keeper.DateSource
            $record.Error = $keeper.Error
        }
    }

    foreach ($record in $records) {
        if ($record.Status -eq 'Overgeslagen') {
            continue
        }
        Add-ReviewIndicators -File $record -MinimumResolution $MinResolution
        if ($record.AnalysisStatus -eq 'Geanalyseerd' -and $null -ne $record.BlurScore -and $record.BlurScore -lt $BlurThreshold) {
            $record.IsBlurry = $true
            Add-FileReason -File $record -Reason ('Mogelijk wazig: score {0:N2} ligt onder {1:N2}' -f $record.BlurScore, $BlurThreshold)
        }
        if ($null -ne $record.ExifDate) {
            $record.EffectiveDate = $record.ExifDate
            if ([string]::IsNullOrEmpty($record.DateSource)) {
                $record.DateSource = 'EXIF'
            }
        }
        else {
            $record.EffectiveDate = $record.LastWriteTime
            $record.DateSource = 'LastWriteTime'
        }
        Update-FileCategory -File $record
    }

    $State.Phase = 'Voorstellen maken'
    $actions = @(New-ChangeProposals -Files $records.ToArray() -ReviewRunPath $reviewRunPath -RunId $runId -Reserved @{})
    $reportRows = @($records | ForEach-Object { ConvertTo-FileReportRow -File $_ -RunId $runId })
    $reportPath = Join-Path $reviewRunPath 'Scanrapport.csv'
    $properties = @('RunId', 'FileId', 'Source', 'Destination', 'SizeBytes', 'Width', 'Height', 'SHA256', 'DuplicateGroup', 'IsKeeper', 'BlurScore', 'Category', 'Reasons', 'AnalysisStatus', 'ExifDate', 'EffectiveDate', 'DateSource', 'Status', 'Error')
    $State.ReportPath = ''
    try {
        Export-Report -Rows $reportRows -Properties $properties -Path $reportPath
        $State.ReportPath = $reportPath
    }
    catch {
        [void]$errors.Add("Scanrapport kon niet worden geschreven: $($_.Exception.Message)")
    }
    $directoryReportPath = Join-Path $reviewRunPath 'Maprapport.csv'
    $directoryReportRows = @($directoryAudit | ForEach-Object {
        [pscustomobject]@{ RunId = $runId; Status = $_.Status; Path = $_.Path; Reason = $_.Reason }
    })
    $State.DirectoryReportPath = ''
    try {
        Export-Report -Rows $directoryReportRows -Properties @('RunId', 'Status', 'Path', 'Reason') -Path $directoryReportPath
        $State.DirectoryReportPath = $directoryReportPath
    }
    catch {
        [void]$errors.Add("Maprapport kon niet worden geschreven: $($_.Exception.Message)")
    }
    $State.Files = $records.ToArray()
    $State.Groups = $groups.ToArray()
    $State.Actions = $actions
    $State.ScannedDirectories = $scannedDirectoryCount
    $State.SkippedDirectories = $skippedDirectoryCount
    $State.DirectoryAudit = $directoryAudit.ToArray()
    $State.Errors = $errors.ToArray()
    $State.Phase = 'Gereed'
    $State.Processed = $records.Count
    $State.Total = $records.Count
}

function Start-PictureCleanupExecution {
    param([hashtable]$State, [object[]]$Actions, [string]$ReviewRunPath, [string]$RunId)
    $State.Phase = 'Uitvoeren'
    $State.Processed = 0
    $State.Total = $Actions.Count
    $reserved = @{}
    $results = New-Object 'System.Collections.Generic.List[object]'
    $State.Results = $results
    $State.ReportError = ''
    $null = New-Item -ItemType Directory -Path $ReviewRunPath -Force
    $reportPath = Join-Path $ReviewRunPath 'Uitvoeringsrapport.csv'
    $properties = @('ActionId', 'FileId', 'RunId', 'Category', 'Source', 'Destination', 'SizeBytes', 'SHA256', 'Status', 'Error')
    Export-Report -Rows @() -Properties $properties -Path $reportPath
    foreach ($action in $Actions) {
        if ($State.Cancel) {
            $State.Cancelled = $true
            break
        }
        $result = [pscustomobject]@{
            ActionId = $action.ActionId
            FileId = $action.FileId
            RunId = $RunId
            Category = $action.Category
            Source = $action.Source
            Destination = $action.Destination
            SizeBytes = $action.SizeBytes
            SHA256 = ''
            Status = 'Mislukt'
            Error = ''
        }
        $moved = $false
        try {
            if (-not (Test-Path -LiteralPath $action.Source -PathType Leaf)) {
                throw 'Bronbestand ontbreekt of is geen bestand.'
            }
            if ($action.Category -ne 'Ordenen' -and -not (Test-PathWithin -Path $action.Destination -Root $ReviewRunPath)) {
                throw 'De reviewbestemming ligt buiten de goedgekeurde reviewmap.'
            }
            if ($action.Category -eq 'Ordenen' -and -not (Test-PathWithin -Path $action.Destination -Root $action.Root)) {
                throw 'De ordeningsbestemming ligt buiten de eigen bronroot.'
            }
            if ([IO.Path]::GetFullPath($action.Source).Equals([IO.Path]::GetFullPath($action.Destination), [StringComparison]::OrdinalIgnoreCase)) {
                throw 'Bron en bestemming zijn gelijk.'
            }
            if ([string]::IsNullOrEmpty($action.ExpectedHash)) {
                $currentFile = Get-Item -LiteralPath $action.Source
                if ($currentFile.LastWriteTime -ne $action.ExpectedLastWriteTime -or $currentFile.Length -ne $action.SizeBytes) {
                    throw 'Het bestand is sinds de scan gewijzigd; de actie is overgeslagen.'
                }
            }
            $sourceHash = Get-FileSha256 -Path $action.Source
            $result.SHA256 = $sourceHash
            if (-not [string]::IsNullOrEmpty($action.ExpectedHash) -and
                -not $sourceHash.Equals($action.ExpectedHash, [StringComparison]::OrdinalIgnoreCase)) {
                throw 'Het bestand is sinds de scan gewijzigd; de actie is overgeslagen.'
            }
            $destination = Get-UniqueDestinationPath -Path $action.Destination -Reserved $reserved
            $parent = [IO.Path]::GetDirectoryName($destination)
            $null = New-Item -ItemType Directory -Path $parent -Force
            Move-Item -LiteralPath $action.Source -Destination $destination -ErrorAction Stop
            $moved = $true
            $result.Destination = $destination
            $destinationHash = Get-FileSha256 -Path $destination
            if (-not $sourceHash.Equals($destinationHash, [StringComparison]::OrdinalIgnoreCase)) {
                $result.Status = 'Controleren'
                throw 'De hash na verplaatsing wijkt af; controleer bron en bestemming handmatig.'
            }
            $result.Status = 'Verplaatst'
        }
        catch {
            $result.Error = $_.Exception.Message
            if ($moved -and $result.Status -eq 'Mislukt') {
                $result.Status = 'Controleren'
            }
        }
        [void]$results.Add($result)
        $State.Processed = $results.Count
        $State.Current = $action.Source
    }
    $State.Results = $results.ToArray()
    try {
        Export-Report -Rows $results.ToArray() -Properties $properties -Path $reportPath
        $State.ReportPath = $reportPath
    }
    catch {
        $State.ReportError = $_.Exception.Message
        $State.ReportPath = ''
    }
    $State.Phase = 'Gereed'
}

function Get-GuiXaml {
    return @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Picture Cleanup" Width="1280" Height="800" MinWidth="1000" MinHeight="700"
        WindowStartupLocation="CenterScreen" Background="#FF111827" Foreground="#FFF3F4F6"
        FontFamily="Segoe UI" FontSize="13">
    <Window.Resources>
        <Style TargetType="Button">
            <Setter Property="Background" Value="#FF2563EB" />
            <Setter Property="Foreground" Value="White" />
            <Setter Property="Padding" Value="14,8" />
            <Setter Property="Margin" Value="4" />
            <Setter Property="BorderThickness" Value="0" />
            <Setter Property="Cursor" Value="Hand" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border Background="{TemplateBinding Background}" CornerRadius="6" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" />
                        </Border>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
            <Style.Triggers>
                <Trigger Property="IsMouseOver" Value="True"><Setter Property="Background" Value="#FF3B82F6" /></Trigger>
                <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.35" /></Trigger>
            </Style.Triggers>
        </Style>
        <Style TargetType="TextBox">
            <Setter Property="Background" Value="#FF1F2937" />
            <Setter Property="Foreground" Value="#FFF3F4F6" />
            <Setter Property="CaretBrush" Value="White" />
            <Setter Property="BorderBrush" Value="#FF374151" />
            <Setter Property="Padding" Value="8,6" />
            <Setter Property="Margin" Value="4" />
        </Style>
        <Style TargetType="ListBox">
            <Setter Property="Background" Value="#FF1F2937" />
            <Setter Property="Foreground" Value="#FFF3F4F6" />
            <Setter Property="BorderBrush" Value="#FF374151" />
            <Setter Property="Padding" Value="6" />
        </Style>
        <Style TargetType="ComboBox">
            <Setter Property="Background" Value="#FF1F2937" />
            <Setter Property="Foreground" Value="#FFF3F4F6" />
            <Setter Property="Padding" Value="8,5" />
            <Setter Property="Margin" Value="4" />
        </Style>
        <Style TargetType="TabItem">
            <Setter Property="Foreground" Value="#FFF3F4F6" />
            <Setter Property="Background" Value="#FF1F2937" />
            <Setter Property="Padding" Value="18,10" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="TabItem">
                        <Border Background="{TemplateBinding Background}" CornerRadius="6,6,0,0" Padding="{TemplateBinding Padding}">
                            <ContentPresenter ContentSource="Header" />
                        </Border>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
            <Style.Triggers>
                <Trigger Property="IsSelected" Value="True"><Setter Property="Background" Value="#FF2563EB" /></Trigger>
            </Style.Triggers>
        </Style>
    </Window.Resources>
    <Grid Margin="20">
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto" />
            <RowDefinition Height="Auto" />
            <RowDefinition Height="*" />
            <RowDefinition Height="Auto" />
        </Grid.RowDefinitions>
        <StackPanel Grid.Row="0" Margin="0,0,0,14">
            <TextBlock Text="Picture Cleanup" FontSize="30" FontWeight="SemiBold" />
            <TextBlock Text="Scan droog, beoordeel duplicaten en keur alleen de gewenste wijzigingen goed." Foreground="#FF9CA3AF" Margin="0,4,0,0" />
        </StackPanel>
        <Border Grid.Row="1" Background="#FF1F2937" CornerRadius="8" Padding="10" Margin="0,0,0,14">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="2*" />
                    <ColumnDefinition Width="3*" />
                    <ColumnDefinition Width="Auto" />
                </Grid.ColumnDefinitions>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto" />
                    <RowDefinition Height="Auto" />
                    <RowDefinition Height="Auto" />
                </Grid.RowDefinitions>
                <StackPanel Grid.Row="0" Grid.Column="0" Margin="4">
                    <TextBlock Text="Bronmappen" FontWeight="SemiBold" />
                    <ListBox x:Name="SourceListBox" Height="68" Margin="0,4,0,0" />
                    <StackPanel Orientation="Horizontal">
                        <Button x:Name="AddSourceButton" Content="Map toevoegen" />
                        <Button x:Name="RemoveSourceButton" Content="Verwijderen" />
                    </StackPanel>
                </StackPanel>
                <StackPanel Grid.Row="0" Grid.Column="1" Margin="12,4,4,4">
                    <TextBlock Text="Reviewmap" FontWeight="SemiBold" />
                    <Grid Margin="0,4,0,0">
                        <Grid.ColumnDefinitions><ColumnDefinition Width="*" /><ColumnDefinition Width="Auto" /></Grid.ColumnDefinitions>
                        <TextBox x:Name="ReviewPathTextBox" Grid.Column="0" />
                        <Button x:Name="BrowseReviewButton" Grid.Column="1" Content="Bladeren" />
                    </Grid>
                    <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
                        <TextBlock Text="Blur-drempel" VerticalAlignment="Center" />
                        <TextBox x:Name="BlurThresholdTextBox" Width="90" />
                        <TextBlock Text="Min. resolutie" VerticalAlignment="Center" Margin="12,0,0,0" />
                        <TextBox x:Name="MinResolutionTextBox" Width="90" />
                    </StackPanel>
                </StackPanel>
                <StackPanel Grid.Row="0" Grid.Column="2" VerticalAlignment="Center" Margin="12,4,4,4">
                    <Button x:Name="ScanButton" Content="Start droge scan" Padding="20,12" />
                    <Button x:Name="ResetButton" Content="Nieuwe scan" />
                </StackPanel>
                <TextBlock Grid.Row="1" Grid.Column="0" Grid.ColumnSpan="3" Margin="6,8,6,0" Foreground="#FF9CA3AF"
                           Text="De scan wijzigt geen foto's. Standaard worden OneDrive-placeholders en reparse points overgeslagen." TextWrapping="Wrap" />
                <CheckBox x:Name="IncludeOneDriveCheckBox" Grid.Row="2" Grid.Column="0" Grid.ColumnSpan="3"
                          Content="OneDrive meenemen (kan grote downloads veroorzaken)"
                          Foreground="#FFFBBF24" Margin="6,8,6,0" />
            </Grid>
        </Border>
        <TabControl x:Name="MainTabs" Grid.Row="2" Background="#FF111827" BorderBrush="#FF374151">
            <TabItem Header="Duplicaten">
                <Grid Margin="8">
                    <Grid.ColumnDefinitions><ColumnDefinition Width="340" /><ColumnDefinition Width="*" /></Grid.ColumnDefinitions>
                    <DataGrid x:Name="DuplicateGroupsGrid" Grid.Column="0" IsReadOnly="True" SelectionMode="Single" Margin="0,0,8,0">
                        <DataGrid.Columns>
                            <DataGridTextColumn Header="Groep" Binding="{Binding Id}" Width="70" />
                            <DataGridTextColumn Header="Samenvatting" Binding="{Binding Summary}" Width="*" />
                            <DataGridTextColumn Header="Status" Binding="{Binding Status}" Width="90" />
                        </DataGrid.Columns>
                    </DataGrid>
                    <Grid Grid.Column="1">
                        <Grid.ColumnDefinitions><ColumnDefinition Width="*" /><ColumnDefinition Width="260" /></Grid.ColumnDefinitions>
                        <Grid.RowDefinitions><RowDefinition Height="Auto" /><RowDefinition Height="*" /><RowDefinition Height="Auto" /></Grid.RowDefinitions>
                        <TextBlock x:Name="DuplicateDetailTitle" Grid.Row="0" Grid.Column="0" Grid.ColumnSpan="2" Text="Selecteer een duplicaatgroep" FontSize="16" FontWeight="SemiBold" Margin="4,4,4,10" />
                        <DataGrid x:Name="DuplicateFilesGrid" Grid.Row="1" Grid.Column="0" IsReadOnly="True" SelectionMode="Single">
                            <DataGrid.Columns>
                                <DataGridTextColumn Header="Behouden" Binding="{Binding Keeper}" Width="75" />
                                <DataGridTextColumn Header="Bestand" Binding="{Binding Name}" Width="*" />
                                <DataGridTextColumn Header="Map" Binding="{Binding Folder}" Width="2*" />
                                <DataGridTextColumn Header="Resolutie" Binding="{Binding Resolution}" Width="100" />
                                <DataGridTextColumn Header="Gewijzigd" Binding="{Binding Modified}" Width="140" />
                                <DataGridTextColumn Header="MB" Binding="{Binding SizeMB}" Width="80" />
                            </DataGrid.Columns>
                        </DataGrid>
                        <Border Grid.Row="1" Grid.Column="1" Background="#FF1F2937" CornerRadius="6" Margin="8,0,0,0" Padding="8">
                            <StackPanel VerticalAlignment="Center">
                                <Image x:Name="DuplicatePreview" Height="190" Stretch="Uniform" />
                                <TextBlock x:Name="DuplicatePreviewStatus" Margin="0,8,0,0" Foreground="#FF9CA3AF" Text="Geen voorbeeld" TextWrapping="Wrap" TextAlignment="Center" />
                            </StackPanel>
                        </Border>
                        <StackPanel Grid.Row="2" Grid.Column="0" Grid.ColumnSpan="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,8,0,0">
                            <Button x:Name="SetKeeperButton" Content="Behoud geselecteerd bestand" />
                            <Button x:Name="RejectGroupButton" Content="Groep afwijzen" />
                            <Button x:Name="ApproveGroupButton" Content="Groep accorderen" />
                            <Button x:Name="ApproveAllGroupsButton" Content="Alle groepen accrediteren" />
                        </StackPanel>
                    </Grid>
                </Grid>
            </TabItem>
            <TabItem Header="Wijzigingen">
                <Grid Margin="8">
                    <Grid.RowDefinitions><RowDefinition Height="Auto" /><RowDefinition Height="*" /></Grid.RowDefinitions>
                    <StackPanel Grid.Row="0" Orientation="Horizontal" Margin="0,0,0,8">
                        <Button x:Name="SelectVisibleButton" Content="Selecteer zichtbare" />
                        <Button x:Name="SelectNoneButton" Content="Selecteer geen" />
                        <ComboBox x:Name="CategoryFilter" Width="160" Margin="12,4,4,4" />
                        <TextBox x:Name="ChangeSearchBox" Width="260" />
                        <Button x:Name="FilterButton" Content="Filter" />
                    </StackPanel>
                    <DataGrid x:Name="ChangesGrid" Grid.Row="1" SelectionMode="Extended">
                        <DataGrid.Columns>
                            <DataGridCheckBoxColumn Header="Accorderen" Binding="{Binding Selected, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}" Width="90" />
                            <DataGridTextColumn Header="Categorie" Binding="{Binding Category}" Width="110" IsReadOnly="True" />
                            <DataGridTextColumn Header="Reden" Binding="{Binding Reason}" Width="2*" IsReadOnly="True" />
                            <DataGridTextColumn Header="Bron" Binding="{Binding Source}" Width="2*" IsReadOnly="True" />
                            <DataGridTextColumn Header="Bestemming" Binding="{Binding Destination}" Width="2*" IsReadOnly="True" />
                            <DataGridTextColumn Header="MB" Binding="{Binding SizeMB}" Width="80" IsReadOnly="True" />
                            <DataGridTextColumn Header="Groep" Binding="{Binding GroupId}" Width="70" IsReadOnly="True" />
                            <DataGridTextColumn Header="Status" Binding="{Binding Status}" Width="100" IsReadOnly="True" />
                            <DataGridTextColumn Header="Fout" Binding="{Binding Error}" Width="*" IsReadOnly="True" />
                        </DataGrid.Columns>
                    </DataGrid>
                </Grid>
            </TabItem>
            <TabItem Header="Uitvoeren">
                <Grid Margin="20">
                    <Grid.RowDefinitions><RowDefinition Height="*" /><RowDefinition Height="Auto" /></Grid.RowDefinitions>
                    <StackPanel Grid.Row="0" VerticalAlignment="Center">
                        <TextBlock Text="Controleer de geselecteerde acties" FontSize="22" FontWeight="SemiBold" />
                        <TextBlock Margin="0,12,0,20" Foreground="#FF9CA3AF" TextWrapping="Wrap"
                                   Text="Alleen acties met een vinkje op het tabblad Wijzigingen worden uitgevoerd. Geaccordeerde duplicaten verhuizen naar Duplicaten, tenzij je een andere bewaarder kiest. Ordenen verplaatst foto's binnen de eigen bronroot." />
                        <TextBlock x:Name="SummaryTextBlock" FontSize="16" TextWrapping="Wrap" />
                    </StackPanel>
                    <StackPanel Grid.Row="1" Orientation="Horizontal" HorizontalAlignment="Right">
                        <Button x:Name="OpenReportButton" Content="Open rapport" />
                        <Button x:Name="OpenReviewButton" Content="Open reviewmap" />
                        <Button x:Name="ExecuteButton" Content="Geselecteerde acties uitvoeren" Padding="20,12" />
                    </StackPanel>
                </Grid>
            </TabItem>
        </TabControl>
        <Grid Grid.Row="3" Margin="0,14,0,0">
            <Grid.ColumnDefinitions><ColumnDefinition Width="*" /><ColumnDefinition Width="Auto" /></Grid.ColumnDefinitions>
            <StackPanel Grid.Column="0">
                <ProgressBar x:Name="ProgressBar" Height="8" Minimum="0" Maximum="100" Foreground="#FF3B82F6" />
                <TextBlock x:Name="StatusTextBlock" Margin="0,8,0,0" Foreground="#FF9CA3AF" TextWrapping="Wrap" />
            </StackPanel>
            <Button x:Name="CancelButton" Grid.Column="1" Content="Annuleer" VerticalAlignment="Center" />
        </Grid>
    </Grid>
</Window>
"@
}

function Get-GuiControl {
    param([string]$Name)
    return $script:Gui.Controls[$Name]
}

function New-FolderPickerDialog {
    param([string]$InitialPath)
    $dialog = New-Object Microsoft.Win32.OpenFileDialog
    $dialog.Title = 'Ga naar de gewenste map en klik op Openen'
    $dialog.CheckFileExists = $false
    $dialog.CheckPathExists = $true
    $dialog.ValidateNames = $false
    $dialog.AddExtension = $false
    $dialog.DereferenceLinks = $true
    $dialog.Multiselect = $false
    $dialog.RestoreDirectory = $false
    $dialog.FileName = 'Map selecteren'
    $dialog.Filter = 'Alle bestanden|*.*'
    if (Test-Path -LiteralPath $InitialPath -PathType Container) {
        $dialog.InitialDirectory = $InitialPath
    }
    return $dialog
}

function Show-FolderBrowser {
    param([string]$InitialPath, [System.Windows.Window]$Owner)
    $dialog = New-FolderPickerDialog -InitialPath $InitialPath
    if ($null -ne $Owner) {
        $result = $dialog.ShowDialog($Owner)
    }
    else {
        $result = $dialog.ShowDialog()
    }
    if ($result -eq $true) {
        $selectedPath = [IO.Path]::GetDirectoryName($dialog.FileName)
        if (Test-Path -LiteralPath $selectedPath -PathType Container) {
            return $selectedPath
        }
    }
    return $null
}

function Initialize-GuiDataGridStyle {
    param([System.Windows.Window]$Window)
    $converter = New-Object Windows.Media.BrushConverter
    $background = $converter.ConvertFromString('#FFF9FAFB')
    $foreground = $converter.ConvertFromString('#FF111827')
    $border = $converter.ConvertFromString('#FF374151')
    $row = $converter.ConvertFromString('#FFFFFFFF')
    $alternate = $converter.ConvertFromString('#FFF3F4F6')
    foreach ($name in @('DuplicateGroupsGrid', 'DuplicateFilesGrid', 'ChangesGrid')) {
        $grid = $Window.FindName($name)
        if ($null -eq $grid) {
            throw "GUI-controle ontbreekt: $name"
        }
        $grid.Background = $background
        $grid.Foreground = $foreground
        $grid.BorderBrush = $border
        $grid.RowBackground = $row
        $grid.AlternatingRowBackground = $alternate
        $grid.HeadersVisibility = [Windows.Controls.DataGridHeadersVisibility]::Column
        $grid.CanUserAddRows = $false
        $grid.CanUserDeleteRows = $false
        $grid.AutoGenerateColumns = $false
        $grid.EnableRowVirtualization = $true
        $grid.EnableColumnVirtualization = $true
        [Windows.Controls.VirtualizingPanel]::SetIsVirtualizing($grid, $true)
        [Windows.Controls.ScrollViewer]::SetCanContentScroll($grid, $true)
    }
}

function New-GuiTables {
    $groups = New-Object Data.DataTable
    [void]$groups.Columns.Add('Id', [string])
    [void]$groups.Columns.Add('Summary', [string])
    [void]$groups.Columns.Add('Status', [string])
    $script:Gui.GroupsTable = $groups

    $files = New-Object Data.DataTable
    [void]$files.Columns.Add('FileId', [int])
    [void]$files.Columns.Add('Keeper', [string])
    [void]$files.Columns.Add('Name', [string])
    [void]$files.Columns.Add('Folder', [string])
    [void]$files.Columns.Add('Resolution', [string])
    [void]$files.Columns.Add('Modified', [string])
    [void]$files.Columns.Add('SizeMB', [double])
    [void]$files.Columns.Add('FullName', [string])
    $script:Gui.DuplicateFilesTable = $files

    $changes = New-Object Data.DataTable
    [void]$changes.Columns.Add('ActionId', [int])
    [void]$changes.Columns.Add('Selected', [bool])
    [void]$changes.Columns.Add('FileId', [int])
    [void]$changes.Columns.Add('GroupId', [string])
    [void]$changes.Columns.Add('Category', [string])
    [void]$changes.Columns.Add('Reason', [string])
    [void]$changes.Columns.Add('Source', [string])
    [void]$changes.Columns.Add('Destination', [string])
    [void]$changes.Columns.Add('SizeMB', [double])
    [void]$changes.Columns.Add('Status', [string])
    [void]$changes.Columns.Add('Error', [string])
    [void]$changes.Columns.Add('ExpectedHash', [string])
    $script:Gui.ChangesTable = $changes

    (Get-GuiControl 'DuplicateGroupsGrid').ItemsSource = $groups.DefaultView
    (Get-GuiControl 'DuplicateFilesGrid').ItemsSource = $files.DefaultView
    (Get-GuiControl 'ChangesGrid').ItemsSource = $changes.DefaultView
}

function Initialize-GroupRows {
    $script:Gui.Initializing = $true
    try {
        $table = $script:Gui.GroupsTable
        $table.Rows.Clear()
        foreach ($group in $script:Gui.Groups) {
            $row = $table.NewRow()
            $row['Id'] = $group.Id
            $row['Summary'] = ('{0} bestanden' -f $group.Files.Count)
            $row['Status'] = 'Nieuw'
            [void]$table.Rows.Add($row)
        }
    }
    finally {
        $script:Gui.Initializing = $false
    }
}

function Initialize-ChangeRows {
    $script:Gui.Initializing = $true
    try {
        $table = $script:Gui.ChangesTable
        $table.Rows.Clear()
        foreach ($action in $script:Gui.Actions) {
            $row = $table.NewRow()
            $row['ActionId'] = $action.ActionId
            $row['Selected'] = [bool]$action.Selected
            $row['FileId'] = $action.FileId
            $row['GroupId'] = $action.GroupId
            $row['Category'] = $action.Category
            $row['Reason'] = $action.Reason
            $row['Source'] = $action.Source
            $row['Destination'] = $action.Destination
            $row['SizeMB'] = [Math]::Round($action.SizeBytes / 1MB, 2)
            $row['Status'] = $action.Status
            $row['Error'] = $action.Error
            $row['ExpectedHash'] = $action.ExpectedHash
            [void]$table.Rows.Add($row)
        }
    }
    finally {
        $script:Gui.Initializing = $false
    }
    Sync-DuplicateGroupStatuses
    Update-GuiSummary
}

function Clear-DuplicatePreview {
    (Get-GuiControl 'DuplicatePreview').Source = $null
    (Get-GuiControl 'DuplicatePreviewStatus').Text = 'Geen voorbeeld'
}

function Show-DuplicatePreview {
    $selected = (Get-GuiControl 'DuplicateFilesGrid').SelectedItem
    if ($null -eq $selected) {
        Clear-DuplicatePreview
        return
    }
    $path = [string]$selected['FullName']
    try {
        $bitmap = New-Object Windows.Media.Imaging.BitmapImage
        $bitmap.BeginInit()
        $bitmap.CacheOption = [Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bitmap.CreateOptions = [Windows.Media.Imaging.BitmapCreateOptions]::IgnoreImageCache
        $bitmap.DecodePixelWidth = 360
        $bitmap.UriSource = New-Object System.Uri -ArgumentList $path
        $bitmap.EndInit()
        $bitmap.Freeze()
        (Get-GuiControl 'DuplicatePreview').Source = $bitmap
        (Get-GuiControl 'DuplicatePreviewStatus').Text = [IO.Path]::GetFileName($path)
    }
    catch {
        (Get-GuiControl 'DuplicatePreview').Source = $null
        (Get-GuiControl 'DuplicatePreviewStatus').Text = 'Geen preview beschikbaar voor dit formaat'
    }
}

function Show-SelectedDuplicateGroup {
    $grid = Get-GuiControl 'DuplicateGroupsGrid'
    $selected = $grid.SelectedItem
    $table = $script:Gui.DuplicateFilesTable
    $table.Rows.Clear()
    Clear-DuplicatePreview
    if ($null -eq $selected) {
        (Get-GuiControl 'DuplicateDetailTitle').Text = 'Selecteer een duplicaatgroep'
        return
    }
    $groupId = [string]$selected['Id']
    $group = @($script:Gui.Groups | Where-Object { $_.Id -eq $groupId })[0]
    if ($null -eq $group) {
        return
    }
    (Get-GuiControl 'DuplicateDetailTitle').Text = ('{0}: kies de bewaarder en keur daarna de groep goed' -f $groupId)
    $orderedFiles = @($group.Files | Where-Object { $_.IsKeeper }) +
        @($group.Files | Where-Object { -not $_.IsKeeper } | Sort-Object -Property Name)
    foreach ($file in $orderedFiles) {
        $row = $table.NewRow()
        $row['FileId'] = $file.Id
        $row['Keeper'] = $(if ($file.IsKeeper) { 'Ja' } else { 'Nee' })
        $row['Name'] = $file.Name
        $row['Folder'] = [IO.Path]::GetDirectoryName($file.Source)
        $row['Resolution'] = $(if ($file.Width -gt 0) { '{0}x{1}' -f $file.Width, $file.Height } else { 'Onbekend' })
        $row['Modified'] = $file.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
        $row['SizeMB'] = [Math]::Round($file.SizeBytes / 1MB, 2)
        $row['FullName'] = $file.Source
        [void]$table.Rows.Add($row)
    }
}

function Set-DuplicateKeeper {
    $selected = (Get-GuiControl 'DuplicateFilesGrid').SelectedItem
    $groupSelection = (Get-GuiControl 'DuplicateGroupsGrid').SelectedItem
    if ($null -eq $selected -or $null -eq $groupSelection) {
        return
    }
    $groupId = [string]$groupSelection['Id']
    $fileId = [int]$selected['FileId']
    $group = @($script:Gui.Groups | Where-Object { $_.Id -eq $groupId })[0]
    if ($null -eq $group -or $group.KeeperId -eq $fileId) {
        return
    }
    foreach ($file in $group.Files) {
        $file.IsKeeper = $file.Id -eq $fileId
        $file.IsDuplicate = -not $file.IsKeeper
        Update-FileCategory -File $file
    }
    $group.KeeperId = $fileId
    $group.Approved = $false
    $selectedKeys = @($script:Gui.Actions | Where-Object { $_.Selected -and $_.GroupId -ne $groupId } |
        ForEach-Object { '{0}|{1}' -f $_.FileId, $_.Category })
    $script:Gui.Actions = @(New-ChangeProposals -Files $script:Gui.Files -ReviewRunPath $script:Gui.ReviewRunPath
        -RunId $script:Gui.RunId -Reserved @{})
    foreach ($action in $script:Gui.Actions) {
        $key = '{0}|{1}' -f $action.FileId, $action.Category
        if ($action.GroupId -ne $groupId -and $selectedKeys -contains $key) {
            $action.Selected = $true
        }
    }
    Initialize-GroupRows
    Initialize-ChangeRows
    $groupsGrid = Get-GuiControl 'DuplicateGroupsGrid'
    for ($index = 0; $index -lt $groupsGrid.Items.Count; $index++) {
        if ($groupsGrid.Items[$index]['Id'] -eq $groupId) {
            $groupsGrid.SelectedIndex = $index
            break
        }
    }
    Show-SelectedDuplicateGroup
}

function Sync-DuplicateGroupStatuses {
    if ($script:Gui.Initializing -or $null -eq $script:Gui.GroupsTable) {
        return
    }
    foreach ($group in $script:Gui.Groups) {
        $rows = @($script:Gui.ChangesTable.Rows | Where-Object { $_['GroupId'] -eq $group.Id -and $_['Category'] -eq 'Duplicaten' })
        $status = 'Nieuw'
        $group.Approved = $false
        if ($rows.Count -gt 0) {
            $selectedCount = @($rows | Where-Object { $_['Selected'] }).Count
            if ($selectedCount -eq $rows.Count) {
                $status = 'Goedgekeurd'
                $group.Approved = $true
            }
            elseif ($selectedCount -gt 0) {
                $status = 'Deels'
            }
        }
        foreach ($row in $script:Gui.GroupsTable.Rows) {
            if ($row['Id'] -eq $group.Id) {
                $row['Status'] = $status
            }
        }
    }
}

function Set-DuplicateGroupApproval {
    param([bool]$Approved)
    $selected = (Get-GuiControl 'DuplicateGroupsGrid').SelectedItem
    if ($null -eq $selected) {
        return
    }
    $groupId = [string]$selected['Id']
    $script:Gui.Initializing = $true
    try {
        foreach ($action in $script:Gui.Actions) {
            if ($action.GroupId -eq $groupId -and $action.Category -eq 'Duplicaten') {
                $action.Selected = $Approved
            }
        }
        foreach ($row in $script:Gui.ChangesTable.Rows) {
            if ($row['GroupId'] -eq $groupId -and $row['Category'] -eq 'Duplicaten') {
                $row['Selected'] = $Approved
            }
        }
    }
    finally {
        $script:Gui.Initializing = $false
    }
    Sync-DuplicateGroupStatuses
    Update-GuiSummary
}

function Set-AllDuplicateGroupsApproval {
    $script:Gui.Initializing = $true
    try {
        foreach ($action in $script:Gui.Actions) {
            if ($action.Category -eq 'Duplicaten') {
                $action.Selected = $true
            }
        }
        foreach ($row in $script:Gui.ChangesTable.Rows) {
            if ($row['Category'] -eq 'Duplicaten') {
                $row['Selected'] = $true
            }
        }
    }
    finally {
        $script:Gui.Initializing = $false
    }
    Sync-DuplicateGroupStatuses
    Update-GuiSummary
}

function Update-ChangeFilter {
    $view = $script:Gui.ChangesTable.DefaultView
    $category = [string](Get-GuiControl 'CategoryFilter').SelectedItem
    $search = (Get-GuiControl 'ChangeSearchBox').Text.Trim().Replace("'", "''")
    $filters = New-Object 'System.Collections.Generic.List[string]'
    if (-not [string]::IsNullOrEmpty($category) -and $category -ne 'Alle') {
        [void]$filters.Add("Category = '$category'")
    }
    if (-not [string]::IsNullOrEmpty($search)) {
        [void]$filters.Add("(Source LIKE '*$search*' OR Destination LIKE '*$search*' OR Reason LIKE '*$search*')")
    }
    $view.RowFilter = $filters -join ' AND '
}

function Set-VisibleChangesSelection {
    param([bool]$Selected)
    $script:Gui.Initializing = $true
    try {
        foreach ($rowView in $script:Gui.ChangesTable.DefaultView) {
            $rowView['Selected'] = $Selected
        }
    }
    finally {
        $script:Gui.Initializing = $false
    }
    Sync-DuplicateGroupStatuses
    Update-GuiSummary
}

function Update-GuiSummary {
    if ($null -eq $script:Gui.ChangesTable -or $script:Gui.Initializing) {
        return
    }
    $rows = @($script:Gui.ChangesTable.Rows | Where-Object { $_['Selected'] })
    $counts = @{}
    $megabytes = 0.0
    foreach ($row in $rows) {
        $category = [string]$row['Category']
        if (-not $counts.ContainsKey($category)) {
            $counts[$category] = 0
        }
        $counts[$category]++
        $megabytes += [double]$row['SizeMB']
    }
    $lines = @('Geselecteerd: {0} acties, {1:N2} MB' -f $rows.Count, $megabytes)
    foreach ($key in $counts.Keys | Sort-Object) {
        $lines += ('{0}: {1}' -f $key, $counts[$key])
    }
    (Get-GuiControl 'SummaryTextBlock').Text = $lines -join [Environment]::NewLine
    $busy = -not [string]::IsNullOrEmpty($script:Gui.Operation)
    (Get-GuiControl 'ExecuteButton').IsEnabled = $rows.Count -gt 0 -and -not $busy
}

function Set-GuiEditingEnabled {
    param([bool]$Enabled)
    foreach ($name in @('SourceListBox', 'AddSourceButton', 'RemoveSourceButton', 'ReviewPathTextBox',
        'BrowseReviewButton', 'BlurThresholdTextBox', 'MinResolutionTextBox', 'IncludeOneDriveCheckBox', 'ScanButton')) {
        (Get-GuiControl $name).IsEnabled = $Enabled
    }
    (Get-GuiControl 'ResetButton').IsEnabled = -not $Enabled
}

function Set-GuiResultControlsEnabled {
    param([bool]$Enabled)
    foreach ($name in @('DuplicateGroupsGrid', 'DuplicateFilesGrid', 'SetKeeperButton', 'RejectGroupButton',
        'ApproveGroupButton', 'ApproveAllGroupsButton', 'ChangesGrid', 'SelectVisibleButton', 'SelectNoneButton',
        'CategoryFilter', 'ChangeSearchBox', 'FilterButton')) {
        (Get-GuiControl $name).IsEnabled = $Enabled
    }
    if (-not $Enabled) {
        (Get-GuiControl 'ExecuteButton').IsEnabled = $false
    }
    else {
        Update-GuiSummary
    }
}

function Clear-GuiResults {
    $script:Gui.Files = @()
    $script:Gui.Groups = @()
    $script:Gui.Actions = @()
    $script:Gui.ReportPath = ''
    $script:Gui.ReviewRunPath = ''
    $script:Gui.RunId = ''
    $script:Gui.GroupsTable.Rows.Clear()
    $script:Gui.DuplicateFilesTable.Rows.Clear()
    $script:Gui.ChangesTable.Rows.Clear()
    (Get-GuiControl 'SummaryTextBlock').Text = ''
    (Get-GuiControl 'DuplicateDetailTitle').Text = 'Selecteer een duplicaatgroep'
    Clear-DuplicatePreview
    (Get-GuiControl 'OpenReportButton').IsEnabled = $false
    (Get-GuiControl 'OpenReviewButton').IsEnabled = $false
    (Get-GuiControl 'ExecuteButton').IsEnabled = $false
    (Get-GuiControl 'ProgressBar').Value = 0
    (Get-GuiControl 'ProgressBar').IsIndeterminate = $false
}

function Start-BackgroundOperation {
    param([scriptblock]$ScriptBlock, [object[]]$ArgumentList, [hashtable]$State, [string]$Operation)
    $runspace = [runspacefactory]::CreateRunspace()
    $powerShell = $null
    try {
        $runspace.ApartmentState = [Threading.ApartmentState]::MTA
        $runspace.Open()
        $powerShell = [powershell]::Create()
        $powerShell.Runspace = $runspace
        [void]$powerShell.AddScript($ScriptBlock.ToString())
        foreach ($argument in $ArgumentList) {
            [void]$powerShell.AddArgument($argument)
        }
        $script:Gui.Runspace = $runspace
        $script:Gui.PowerShell = $powerShell
        $script:Gui.State = $State
        $script:Gui.Operation = $Operation
        $script:Gui.Async = $powerShell.BeginInvoke()
        $timer = New-Object Windows.Threading.DispatcherTimer
        $timer.Interval = [TimeSpan]::FromMilliseconds(400)
        $timer.add_Tick({ Update-GuiOperation })
        $script:Gui.Timer = $timer
        $timer.Start()
    }
    catch {
        if ($null -ne $powerShell) {
            $powerShell.Dispose()
        }
        $runspace.Dispose()
        $script:Gui.Runspace = $null
        $script:Gui.PowerShell = $null
        $script:Gui.Async = $null
        $script:Gui.State = $null
        $script:Gui.Operation = ''
        throw
    }
}

function Invoke-GuiScan {
    if (-not [string]::IsNullOrEmpty($script:Gui.Operation)) {
        return
    }
    try {
        $sources = @((Get-GuiControl 'SourceListBox').Items | ForEach-Object { [string]$_ })
        if ($sources.Count -eq 0) {
            throw 'Voeg minstens één bronmap toe.'
        }
        foreach ($source in $sources) {
            if (-not (Test-Path -LiteralPath $source -PathType Container)) {
                throw "Bronmap ontbreekt: $source"
            }
        }
        $review = (Get-GuiControl 'ReviewPathTextBox').Text.Trim()
        if ([string]::IsNullOrWhiteSpace($review)) {
            throw 'Vul een reviewmap in.'
        }
        $review = [IO.Path]::GetFullPath($review)
        foreach ($source in $sources) {
            if ((Test-PathWithin -Path $review -Root $source) -or (Test-PathWithin -Path $source -Root $review)) {
                throw 'De reviewmap mag niet binnen een bronmap liggen en geen bronmap omsluiten.'
            }
        }
        $blur = [double]::Parse((Get-GuiControl 'BlurThresholdTextBox').Text, [Globalization.CultureInfo]::CurrentCulture)
        $minimum = [int]::Parse((Get-GuiControl 'MinResolutionTextBox').Text, [Globalization.CultureInfo]::CurrentCulture)
        if ($blur -lt 0 -or $minimum -lt 1) {
            throw 'Controleer de blur-drempel en minimale resolutie.'
        }
        $includeOneDrive = (Get-GuiControl 'IncludeOneDriveCheckBox').IsChecked -eq $true
        if ($includeOneDrive) {
            $warning = 'OneDrive-bestanden kunnen volledig worden gedownload voor hashing en beeldanalyse. Dit kan veel data, tijd en internetverkeer kosten. Ga alleen verder als je dit wilt.'
            $confirmation = [Windows.MessageBox]::Show((Get-GuiControl 'Window'), $warning,
                'OneDrive meenemen?', [Windows.MessageBoxButton]::OKCancel,
                [Windows.MessageBoxImage]::Warning, [Windows.MessageBoxResult]::Cancel)
            if ($confirmation -ne [Windows.MessageBoxResult]::OK) {
                (Get-GuiControl 'StatusTextBlock').Text = 'Scan geannuleerd; er zijn geen bestanden gedownload of verplaatst.'
                return
            }
        }

        Clear-GuiResults
        Set-GuiEditingEnabled -Enabled $false
        Set-GuiResultControlsEnabled -Enabled $false
        (Get-GuiControl 'ResetButton').IsEnabled = $false
        (Get-GuiControl 'CancelButton').IsEnabled = $true
        (Get-GuiControl 'ProgressBar').IsIndeterminate = $true
        (Get-GuiControl 'StatusTextBlock').Text = 'Scan starten...'
        $state = [hashtable]::Synchronized(@{
            Operation = 'Scan'
            Phase = 'Starten'
            Processed = 0
            Total = -1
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
            IncludeOneDrive = $includeOneDrive
        })
        $operation = {
            param($ScriptPath, $State, $Sources, $Review, $Blur, $Minimum, $OneDriveOptIn)
            . $ScriptPath
            try {
                Start-PictureCleanupScan -State $State -SourcePath $Sources -ReviewPath $Review -BlurThreshold $Blur -MinResolution $Minimum -IncludeOneDrive:$OneDriveOptIn
            }
            catch {
                $State.Error = $_.Exception.ToString()
            }
            finally {
                $State.Done = $true
            }
        }
        Start-BackgroundOperation -ScriptBlock $operation -ArgumentList @($script:PictureCleanupScriptPath, $state,
            $sources, $review, $blur, $minimum, $includeOneDrive) -State $state -Operation 'Scan'
    }
    catch {
        (Get-GuiControl 'StatusTextBlock').Text = $_.Exception.Message
        [Windows.MessageBox]::Show((Get-GuiControl 'Window'), $_.Exception.Message, 'Scan niet gestart',
            [Windows.MessageBoxButton]::OK, [Windows.MessageBoxImage]::Warning)
        Set-GuiEditingEnabled -Enabled $true
        (Get-GuiControl 'CancelButton').IsEnabled = $false
    }
}

function Complete-GuiScan {
    $state = $script:Gui.State
    (Get-GuiControl 'ProgressBar').IsIndeterminate = $false
    (Get-GuiControl 'CancelButton').IsEnabled = $false
    if ($state.Cancelled) {
        (Get-GuiControl 'StatusTextBlock').Text = 'Scan geannuleerd. Er zijn geen foto''s verplaatst.'
        Set-GuiEditingEnabled -Enabled $true
        return
    }
    if (-not [string]::IsNullOrEmpty([string]$state.Error)) {
        (Get-GuiControl 'StatusTextBlock').Text = 'De scan is mislukt.'
        [Windows.MessageBox]::Show((Get-GuiControl 'Window'), [string]$state.Error, 'Scan mislukt',
            [Windows.MessageBoxButton]::OK, [Windows.MessageBoxImage]::Error)
        Set-GuiEditingEnabled -Enabled $true
        return
    }
    $script:Gui.Files = @($state.Files)
    $script:Gui.Groups = @($state.Groups)
    $script:Gui.Actions = @($state.Actions)
    $script:Gui.RunId = [string]$state.RunId
    $script:Gui.ReviewRunPath = [string]$state.ReviewRunPath
    $script:Gui.ReportPath = [string]$state.ReportPath
    Initialize-GroupRows
    Initialize-ChangeRows
    Set-GuiResultControlsEnabled -Enabled $true
    Set-GuiEditingEnabled -Enabled $false
    (Get-GuiControl 'ResetButton').IsEnabled = $true
    (Get-GuiControl 'OpenReportButton').IsEnabled = -not [string]::IsNullOrEmpty($script:Gui.ReportPath)
    (Get-GuiControl 'OpenReviewButton').IsEnabled = (Test-Path -LiteralPath $script:Gui.ReviewRunPath)
    (Get-GuiControl 'ProgressBar').Value = 100
    $scanStatus = ('Scan gereed: {0} bestanden in {1} mappen; {2} mappen overgeslagen. {3} duplicaatgroepen en {4} voorgestelde acties.' -f
        $script:Gui.Files.Count, $state.ScannedDirectories, $state.SkippedDirectories, $script:Gui.Groups.Count, $script:Gui.Actions.Count)
    if ($state.IncludeOneDrive) {
        $scanStatus += [Environment]::NewLine + 'OneDrive is meegenomen; placeholder-inhoud kan zijn gedownload.'
    }
    if (-not [string]::IsNullOrEmpty($script:Gui.ReportPath)) {
        $scanStatus += [Environment]::NewLine + "Rapport: $($script:Gui.ReportPath)"
    }
    if (-not [string]::IsNullOrEmpty([string]$state.DirectoryReportPath)) {
        $scanStatus += [Environment]::NewLine + "Maprapport: $($state.DirectoryReportPath)"
    }
    (Get-GuiControl 'StatusTextBlock').Text = $scanStatus
    if ($script:Gui.Groups.Count -gt 0) {
        (Get-GuiControl 'DuplicateGroupsGrid').SelectedIndex = 0
    }
    if ($state.Errors.Count -gt 0) {
        $warningLines = @($state.Errors | Select-Object -First 20)
        if ($state.Errors.Count -gt 20) {
            $warningLines += ('... en {0} extra meldingen. Zie Maprapport.csv voor de mapdetails.' -f ($state.Errors.Count - 20))
        }
        [Windows.MessageBox]::Show((Get-GuiControl 'Window'), ($warningLines -join [Environment]::NewLine),
            'Scan waarschuwingen', [Windows.MessageBoxButton]::OK, [Windows.MessageBoxImage]::Warning)
    }
}

function Invoke-GuiExecution {
    if (-not [string]::IsNullOrEmpty($script:Gui.Operation)) {
        return
    }
    $actionMap = @{}
    foreach ($action in $script:Gui.Actions) {
        $actionMap[[int]$action.ActionId] = $action
        $action.Selected = $false
    }
    foreach ($row in $script:Gui.ChangesTable.Rows) {
        $action = $actionMap[[int]$row['ActionId']]
        $action.Selected = [bool]$row['Selected']
    }
    $selected = @($script:Gui.Actions | Where-Object { $_.Selected })
    if ($selected.Count -eq 0) {
        [Windows.MessageBox]::Show((Get-GuiControl 'Window'), 'Selecteer eerst minstens één actie.',
            'Geen acties geselecteerd', [Windows.MessageBoxButton]::OK, [Windows.MessageBoxImage]::Information)
        return
    }
    $counts = @{}
    $bytes = 0.0
    foreach ($action in $selected) {
        if (-not $counts.ContainsKey($action.Category)) {
            $counts[$action.Category] = 0
        }
        $counts[$action.Category]++
        $bytes += $action.SizeBytes
    }
    $lines = @('Geselecteerd: {0} acties, {1:N2} MB' -f $selected.Count, ($bytes / 1MB))
    foreach ($key in $counts.Keys | Sort-Object) {
        $lines += ('{0}: {1}' -f $key, $counts[$key])
    }
    $lines += ''
    $lines += 'Alleen deze acties worden verplaatst. Er wordt niets definitief verwijderd en niets overschreven.'
    $confirmation = [Windows.MessageBox]::Show(
        (Get-GuiControl 'Window'),
        ($lines -join [Environment]::NewLine),
        'Bevestig uitvoering',
        [Windows.MessageBoxButton]::OKCancel,
        [Windows.MessageBoxImage]::Warning,
        [Windows.MessageBoxResult]::Cancel
    )
    if ($confirmation -ne [Windows.MessageBoxResult]::OK) {
        return
    }

    Set-GuiResultControlsEnabled -Enabled $false
    Set-GuiEditingEnabled -Enabled $false
    (Get-GuiControl 'ResetButton').IsEnabled = $false
    (Get-GuiControl 'CancelButton').IsEnabled = $true
    (Get-GuiControl 'ProgressBar').Value = 0
    (Get-GuiControl 'ProgressBar').IsIndeterminate = $false
    (Get-GuiControl 'StatusTextBlock').Text = 'Uitvoering starten...'
    $state = [hashtable]::Synchronized(@{
        Operation = 'Execute'
        Phase = 'Starten'
        Processed = 0
        Total = $selected.Count
        Current = ''
        Cancel = $false
        Cancelled = $false
        Done = $false
        Error = $null
        Results = @()
        ReportPath = ''
    })
    $operation = {
        param($ScriptPath, $State, $Actions, $ReviewRunPath, $RunId)
        . $ScriptPath
        try {
            Start-PictureCleanupExecution -State $State -Actions $Actions -ReviewRunPath $ReviewRunPath -RunId $RunId
        }
        catch {
            $State.Error = $_.Exception.ToString()
        }
        finally {
            $State.Done = $true
        }
    }
    Start-BackgroundOperation -ScriptBlock $operation -ArgumentList @($script:PictureCleanupScriptPath, $state,
        $selected, $script:Gui.ReviewRunPath, $script:Gui.RunId) -State $state -Operation 'Execute'
}

function Complete-GuiExecution {
    $state = $script:Gui.State
    (Get-GuiControl 'CancelButton').IsEnabled = $false
    (Get-GuiControl 'ResetButton').IsEnabled = $true
    $operationError = [string]$state.Error
    if (-not [string]::IsNullOrEmpty($operationError) -and @($state.Results).Count -eq 0) {
        (Get-GuiControl 'StatusTextBlock').Text = 'De uitvoering is afgebroken.'
        [Windows.MessageBox]::Show((Get-GuiControl 'Window'), $operationError, 'Uitvoering mislukt',
            [Windows.MessageBoxButton]::OK, [Windows.MessageBoxImage]::Error)
        Set-GuiResultControlsEnabled -Enabled $true
        return
    }
    $resultMap = @{}
    foreach ($result in $state.Results) {
        $resultMap[[int]$result.ActionId] = $result
    }
    $actionMap = @{}
    foreach ($action in $script:Gui.Actions) {
        $actionMap[[int]$action.ActionId] = $action
    }
    $script:Gui.Initializing = $true
    try {
        foreach ($row in $script:Gui.ChangesTable.Rows) {
            $actionId = [int]$row['ActionId']
            if (-not $resultMap.ContainsKey($actionId)) {
                continue
            }
            $result = $resultMap[$actionId]
            $row['Selected'] = $false
            $row['Destination'] = $result.Destination
            $row['Status'] = $result.Status
            $row['Error'] = $result.Error
            $action = $actionMap[$actionId]
            $action.Selected = $false
            $action.Status = $result.Status
            $action.Destination = $result.Destination
            $action.Error = $result.Error
        }
    }
    finally {
        $script:Gui.Initializing = $false
    }
    $script:Gui.ReportPath = [string]$state.ReportPath
    (Get-GuiControl 'OpenReportButton').IsEnabled = -not [string]::IsNullOrEmpty($script:Gui.ReportPath)
    (Get-GuiControl 'ProgressBar').Value = 100
    (Get-GuiControl 'StatusTextBlock').Text = ('Uitvoering gereed. Rapport: {0}' -f $script:Gui.ReportPath)
    Set-GuiResultControlsEnabled -Enabled $true
    Sync-DuplicateGroupStatuses
    Update-GuiSummary
    $moved = @($state.Results | Where-Object { $_.Status -eq 'Verplaatst' }).Count
    $failed = @($state.Results | Where-Object { $_.Status -ne 'Verplaatst' }).Count
    $message = ('Verplaatst: {0}. Mislukt of te controleren: {1}.' -f $moved, $failed)
    if ($state.Cancelled) {
        $message = 'De uitvoering is geannuleerd. ' + $message
    }
    $warnings = New-Object 'System.Collections.Generic.List[string]'
    if (-not [string]::IsNullOrEmpty($operationError)) {
        [void]$warnings.Add($operationError)
    }
    if (-not [string]::IsNullOrEmpty([string]$state.ReportError)) {
        [void]$warnings.Add("Rapportfout: $($state.ReportError)")
    }
    $icon = [Windows.MessageBoxImage]::Information
    if ($warnings.Count -gt 0) {
        $message += [Environment]::NewLine + ($warnings -join [Environment]::NewLine)
        (Get-GuiControl 'StatusTextBlock').Text = 'Uitvoering afgerond met waarschuwingen. Controleer de resultaten en het rapport.'
        $icon = [Windows.MessageBoxImage]::Warning
    }
    [Windows.MessageBox]::Show((Get-GuiControl 'Window'), $message, 'Uitvoering afgerond',
        [Windows.MessageBoxButton]::OK, $icon)
}

function Update-GuiOperation {
    $state = $script:Gui.State
    if ($null -eq $state) {
        return
    }
    $total = [int]$state.Total
    $processed = [int]$state.Processed
    $progress = Get-GuiControl 'ProgressBar'
    if ($total -gt 0) {
        $progress.IsIndeterminate = $false
        $progress.Value = [Math]::Min(100, ($processed * 100.0 / $total))
    }
    else {
        $progress.IsIndeterminate = $true
    }
    $status = '{0}: {1}/{2}' -f $state.Phase, $processed, $total
    if (-not [string]::IsNullOrEmpty([string]$state.Current)) {
        $status += [Environment]::NewLine + [string]$state.Current
    }
    (Get-GuiControl 'StatusTextBlock').Text = $status
    if (-not $state.Done) {
        return
    }
    $operation = $script:Gui.Operation
    if ($null -ne $script:Gui.Timer) {
        $script:Gui.Timer.Stop()
        $script:Gui.Timer = $null
    }
    try {
        $null = $script:Gui.PowerShell.EndInvoke($script:Gui.Async)
    }
    catch {
        $state.Error = $_.Exception.ToString()
    }
    if ($null -ne $script:Gui.PowerShell) {
        $script:Gui.PowerShell.Dispose()
        $script:Gui.PowerShell = $null
    }
    if ($null -ne $script:Gui.Runspace) {
        $script:Gui.Runspace.Dispose()
        $script:Gui.Runspace = $null
    }
    $script:Gui.Async = $null
    $script:Gui.Operation = ''
    if ($operation -eq 'Scan') {
        Complete-GuiScan
    }
    else {
        Complete-GuiExecution
    }
}

function Reset-Gui {
    if (-not [string]::IsNullOrEmpty($script:Gui.Operation)) {
        $script:Gui.State.Cancel = $true
        return
    }
    Clear-GuiResults
    Set-GuiResultControlsEnabled -Enabled $false
    Set-GuiEditingEnabled -Enabled $true
    (Get-GuiControl 'ResetButton').IsEnabled = $false
    (Get-GuiControl 'StatusTextBlock').Text = 'Klaar voor een nieuwe droge scan.'
}

function Register-GuiEvents {
    $window = Get-GuiControl 'Window'
    (Get-GuiControl 'AddSourceButton').add_Click({
        $path = Show-FolderBrowser -InitialPath ([Environment]::GetFolderPath('MyPictures')) -Owner (Get-GuiControl 'Window')
        if (-not [string]::IsNullOrWhiteSpace($path)) {
            $list = Get-GuiControl 'SourceListBox'
            if (-not $list.Items.Contains($path)) {
                [void]$list.Items.Add($path)
            }
        }
    })
    (Get-GuiControl 'RemoveSourceButton').add_Click({
        $list = Get-GuiControl 'SourceListBox'
        if ($null -ne $list.SelectedItem) {
            [void]$list.Items.Remove($list.SelectedItem)
        }
    })
    (Get-GuiControl 'BrowseReviewButton').add_Click({
        $path = Show-FolderBrowser -InitialPath (Get-GuiControl 'ReviewPathTextBox').Text -Owner (Get-GuiControl 'Window')
        if (-not [string]::IsNullOrWhiteSpace($path)) {
            (Get-GuiControl 'ReviewPathTextBox').Text = $path
        }
    })
    (Get-GuiControl 'ScanButton').add_Click({ Invoke-GuiScan })
    (Get-GuiControl 'ResetButton').add_Click({ Reset-Gui })
    (Get-GuiControl 'CancelButton').add_Click({
        if ($null -ne $script:Gui.State) {
            $script:Gui.State.Cancel = $true
            (Get-GuiControl 'StatusTextBlock').Text = 'Annuleren aangevraagd...'
        }
    })
    (Get-GuiControl 'DuplicateGroupsGrid').add_SelectionChanged({ Show-SelectedDuplicateGroup })
    (Get-GuiControl 'DuplicateFilesGrid').add_SelectionChanged({ Show-DuplicatePreview })
    (Get-GuiControl 'DuplicateFilesGrid').add_MouseDoubleClick({ Set-DuplicateKeeper })
    (Get-GuiControl 'SetKeeperButton').add_Click({ Set-DuplicateKeeper })
    (Get-GuiControl 'ApproveGroupButton').add_Click({ Set-DuplicateGroupApproval -Approved $true })
    (Get-GuiControl 'RejectGroupButton').add_Click({ Set-DuplicateGroupApproval -Approved $false })
    (Get-GuiControl 'ApproveAllGroupsButton').add_Click({ Set-AllDuplicateGroupsApproval })
    (Get-GuiControl 'SelectVisibleButton').add_Click({ Set-VisibleChangesSelection -Selected $true })
    (Get-GuiControl 'SelectNoneButton').add_Click({ Set-VisibleChangesSelection -Selected $false })
    (Get-GuiControl 'FilterButton').add_Click({ Update-ChangeFilter })
    (Get-GuiControl 'CategoryFilter').add_SelectionChanged({ Update-ChangeFilter })
    (Get-GuiControl 'ExecuteButton').add_Click({ Invoke-GuiExecution })
    (Get-GuiControl 'OpenReportButton').add_Click({
        if (-not [string]::IsNullOrEmpty($script:Gui.ReportPath) -and (Test-Path -LiteralPath $script:Gui.ReportPath)) {
            $null = Start-Process -FilePath $script:Gui.ReportPath
        }
    })
    (Get-GuiControl 'OpenReviewButton').add_Click({
        if (-not [string]::IsNullOrEmpty($script:Gui.ReviewRunPath) -and (Test-Path -LiteralPath $script:Gui.ReviewRunPath)) {
            $null = Start-Process -FilePath 'explorer.exe' -ArgumentList $script:Gui.ReviewRunPath
        }
    })
    $script:Gui.ChangesTable.add_ColumnChanged({
        param($sender, $eventArgs)
        if ($eventArgs.Column.ColumnName -eq 'Selected') {
            Sync-DuplicateGroupStatuses
            Update-GuiSummary
        }
    })
    $window.add_Closing({
        if ($null -ne $script:Gui.State -and -not $script:Gui.State.Done) {
            $script:Gui.State.Cancel = $true
        }
        if ($null -ne $script:Gui.Timer) {
            $script:Gui.Timer.Stop()
        }
        if ($null -ne $script:Gui.PowerShell) {
            try { $script:Gui.PowerShell.Stop() } catch { }
            $script:Gui.PowerShell.Dispose()
        }
        if ($null -ne $script:Gui.Runspace) {
            $script:Gui.Runspace.Dispose()
        }
    })
}

function Get-ExceptionDetail {
    param([Exception]$Exception)
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $current = $Exception
    while ($null -ne $current) {
        [void]$lines.Add(('{0}: {1}' -f $current.GetType().FullName, $current.Message))
        $current = $current.InnerException
    }
    return $lines -join [Environment]::NewLine
}

function Start-PictureCleanupGui {
    param([string[]]$SourcePath, [string]$ReviewPath, [double]$BlurThreshold, [int]$MinResolution, [switch]$IncludeOneDrive)
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne [Threading.ApartmentState]::STA) {
        throw 'Start PictureCleanup.ps1 met Windows PowerShell in STA-modus: powershell.exe -STA -NoProfile -File .\PictureCleanup.ps1'
    }
    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase
    Add-Type -AssemblyName System.Xaml
    try {
        $window = [Windows.Markup.XamlReader]::Parse((Get-GuiXaml))
    }
    catch {
        throw ("XAML laden mislukt." + [Environment]::NewLine + (Get-ExceptionDetail -Exception $_.Exception))
    }
    $script:Gui.Controls = @{}
    $names = @('Window', 'SourceListBox', 'AddSourceButton', 'RemoveSourceButton', 'ReviewPathTextBox',
        'BrowseReviewButton', 'BlurThresholdTextBox', 'MinResolutionTextBox', 'IncludeOneDriveCheckBox', 'ScanButton', 'ResetButton',
        'CancelButton', 'MainTabs', 'DuplicateGroupsGrid', 'DuplicateFilesGrid', 'DuplicateDetailTitle',
        'DuplicatePreview', 'DuplicatePreviewStatus', 'SetKeeperButton', 'RejectGroupButton', 'ApproveGroupButton', 'ApproveAllGroupsButton', 'ChangesGrid',
        'SelectVisibleButton', 'SelectNoneButton', 'CategoryFilter', 'ChangeSearchBox', 'FilterButton',
        'SummaryTextBlock', 'ExecuteButton', 'OpenReportButton', 'OpenReviewButton', 'ProgressBar', 'StatusTextBlock')
    foreach ($name in $names) {
        if ($name -eq 'Window') {
            $script:Gui.Controls[$name] = $window
        }
        else {
            $control = $window.FindName($name)
            if ($null -eq $control) {
                throw "GUI-controle ontbreekt: $name"
            }
            $script:Gui.Controls[$name] = $control
        }
    }
    Initialize-GuiDataGridStyle -Window $window
    New-GuiTables
    $sources = @($SourcePath)
    if ($sources.Count -eq 0) {
        $sources = @(Get-DefaultSourcePath)
    }
    foreach ($source in $sources) {
        [void](Get-GuiControl 'SourceListBox').Items.Add($source)
    }
    (Get-GuiControl 'ReviewPathTextBox').Text = $ReviewPath
    (Get-GuiControl 'BlurThresholdTextBox').Text = $BlurThreshold.ToString([Globalization.CultureInfo]::CurrentCulture)
    (Get-GuiControl 'MinResolutionTextBox').Text = $MinResolution.ToString([Globalization.CultureInfo]::CurrentCulture)
    (Get-GuiControl 'IncludeOneDriveCheckBox').IsChecked = [bool]$IncludeOneDrive
    foreach ($category in @('Alle', 'Duplicaten', 'TeBeoordelen', 'Wazig', 'Ordenen')) {
        [void](Get-GuiControl 'CategoryFilter').Items.Add($category)
    }
    (Get-GuiControl 'CategoryFilter').SelectedIndex = 0
    (Get-GuiControl 'CancelButton').IsEnabled = $false
    (Get-GuiControl 'ResetButton').IsEnabled = $false
    (Get-GuiControl 'ExecuteButton').IsEnabled = $false
    (Get-GuiControl 'OpenReportButton').IsEnabled = $false
    (Get-GuiControl 'OpenReviewButton').IsEnabled = $false
    Set-GuiResultControlsEnabled -Enabled $false
    (Get-GuiControl 'StatusTextBlock').Text = 'Klaar voor een droge scan.'
    Register-GuiEvents
    $null = $window.ShowDialog()
}

if ($MyInvocation.InvocationName -ne '.') {
    Start-PictureCleanupGui -SourcePath $SourcePath -ReviewPath $ReviewPath -BlurThreshold $BlurThreshold -MinResolution $MinResolution -IncludeOneDrive:$IncludeOneDrive
}
