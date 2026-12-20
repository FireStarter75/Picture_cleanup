$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'PictureCleanup.ps1')

if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne [Threading.ApartmentState]::STA) {
    throw 'Start deze test met powershell.exe -STA -NoProfile -File .\tests\GuiSmokeTest.ps1'
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Xaml

try {
    $window = [Windows.Markup.XamlReader]::Parse((Get-GuiXaml))
    $names = @('SourceListBox', 'AddSourceButton', 'RemoveSourceButton', 'ReviewPathTextBox',
        'BrowseReviewButton', 'BlurThresholdTextBox', 'MinResolutionTextBox', 'IncludeOneDriveCheckBox', 'ScanButton', 'ResetButton',
        'CancelButton', 'MainTabs', 'DuplicateGroupsGrid', 'DuplicateFilesGrid', 'DuplicateDetailTitle',
        'DuplicatePreview', 'DuplicatePreviewStatus', 'SetKeeperButton', 'RejectGroupButton', 'ApproveGroupButton',
        'ApproveAllGroupsButton', 'ChangesGrid', 'SelectVisibleButton', 'SelectNoneButton', 'CategoryFilter',
        'ChangeSearchBox', 'FilterButton', 'SummaryTextBlock', 'ExecuteButton', 'OpenReportButton',
        'OpenReviewButton', 'ProgressBar', 'StatusTextBlock')
    foreach ($name in $names) {
        if ($null -eq $window.FindName($name)) {
            throw "GUI-controle ontbreekt: $name"
        }
    }
    Initialize-GuiDataGridStyle -Window $window
    if ($window.FindName('IncludeOneDriveCheckBox').IsChecked -eq $true) {
        throw 'De OneDrive-optie moet standaard uitgeschakeld zijn.'
    }
    $picker = New-FolderPickerDialog -InitialPath $HOME
    if ($picker.CheckFileExists -or -not $picker.CheckPathExists -or $picker.ValidateNames -or $picker.AddExtension) {
        throw 'De WPF-mapkiezer heeft een onveilige configuratie.'
    }
    "WPF XAML smoke test: OK ($($names.Count) controles en mapkiezer)"
}
catch {
    throw ("WPF XAML smoke test mislukt." + [Environment]::NewLine + (Get-ExceptionDetail -Exception $_.Exception))
}
