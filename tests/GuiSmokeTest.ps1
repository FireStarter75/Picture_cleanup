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
        'BrowseReviewButton', 'BlurThresholdTextBox', 'MinResolutionTextBox', 'ScanButton', 'ResetButton',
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
    "WPF XAML smoke test: OK ($($names.Count) controles)"
}
catch {
    throw ("WPF XAML smoke test mislukt." + [Environment]::NewLine + (Get-ExceptionDetail -Exception $_.Exception))
}
