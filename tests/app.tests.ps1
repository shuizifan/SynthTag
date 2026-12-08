param([string]$RenderDirectory)
$ErrorActionPreference='Stop'
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('SynthTag-app-test-'+[guid]::NewGuid().ToString('N'))
$oldCulture=[Threading.Thread]::CurrentThread.CurrentCulture
$oldUICulture=[Threading.Thread]::CurrentThread.CurrentUICulture
$oldLocalAppData=$env:LOCALAPPDATA
function Assert([bool]$Value,[string]$Message) { if (-not $Value) { throw $Message } }
function Get-ControlTree($Root) {
    $Root
    foreach ($child in $Root.Controls) { Get-ControlTree $child }
}
function New-FixtureImage([string]$Name) {
    $file=Join-Path $fixtureRoot $Name
    $bmp=New-Object Drawing.Bitmap(8,8)
    try { $bmp.Save($file,[Drawing.Imaging.ImageFormat]::Png) } finally { $bmp.Dispose() }
    return $file
}
function Assert-CountChip($Control,[int]$Expected,[string]$Message) {
    Assert ($Control.Text -match ('(^|\D)'+$Expected+'(\D|$)')) ($Message+' Actual: '+$Control.Text)
}
function Assert-MainLayout($View) {
    $windowBounds = $View.Form.RectangleToScreen($View.Form.ClientRectangle)
    foreach ($control in @($View.Files,$View.Folder,$View.Paste,$View.Clear,$View.Settings,$View.Backup,
                          $View.Scan,$View.Remove,$View.Export,$View.Add,$View.TaskState,$View.Status,$View.CopyDetails)) {
        $bounds = $control.RectangleToScreen($control.ClientRectangle)
        Assert ($windowBounds.Contains($bounds) -and $control.Width -gt 0 -and $control.Height -gt 0) ('Control is clipped after resizing: '+$control.Text)
    }
    $actions = @($View.Backup,$View.Scan,$View.Remove,$View.Export,$View.Add)
    for ($i=1; $i -lt $actions.Count; $i++) {
        $previous = $actions[$i-1].RectangleToScreen($actions[$i-1].ClientRectangle)
        $current = $actions[$i].RectangleToScreen($actions[$i].ClientRectangle)
        Assert ($previous.Right -le $current.Left) 'Action controls overlap after resizing.'
    }
    $pasteBounds = $View.Paste.RectangleToScreen($View.Paste.ClientRectangle)
    $clearBounds = $View.Clear.RectangleToScreen($View.Clear.ClientRectangle)
    Assert ($pasteBounds.Right -le $clearBounds.Left) 'Import and clear buttons overlap after resizing.'
    if ($View.ShortcutHint.Visible) {
        $lastChip = $View.IssueCount.RectangleToScreen($View.IssueCount.ClientRectangle)
        $hint = $View.ShortcutHint.RectangleToScreen($View.ShortcutHint.ClientRectangle)
        Assert ($lastChip.Right -le $hint.Left -and $hint.Width -ge $View.ShortcutHint.PreferredWidth) 'Shortcut text overlaps or is clipped.'
    }
}
function Assert-ScaledMainLayout([float]$Factor,[string]$Version) {
    $scaled = New-SynthTagWindow $Version
    $window = $scaled.Form
    try {
        $window.StartPosition='Manual'
        $window.ShowInTaskbar=$false
        $window.Location=[Drawing.Point]::new(-5000,-5000)
        $window.Show()
        $minimum = $window.MinimumSize
        $clearWidth = $scaled.Clear.Width
        $window.MinimumSize=[Drawing.Size]::Empty
        $window.SuspendLayout()
        $designDpi=[float]($window.CurrentAutoScaleDimensions.Width / $Factor)
        $window.AutoScaleDimensions=[Drawing.SizeF]::new($designDpi,$designDpi)
        $window.PerformAutoScale()
        $controls = @(Get-ControlTree $window | Where-Object { $_ -is [Windows.Forms.Label] -or $_ -is [Windows.Forms.Button] -or $_ -is [Windows.Forms.CheckBox] })
        foreach ($control in $controls) {
            $font=$control.Font
            $control.Font=[Drawing.Font]::new($font.FontFamily,($font.Size*$Factor),$font.Style)
        }
        $window.ResumeLayout($true)
        Assert ([Math]::Abs($scaled.Clear.Width - $clearWidth*$Factor) -le 2) 'Simulated DPI did not scale controls by the requested factor.'
        $window.MinimumSize=[Drawing.Size]::new([int][Math]::Round($minimum.Width*$Factor),[int][Math]::Round($minimum.Height*$Factor))
        $window.Size=$window.MinimumSize
        $window.PerformLayout()
        Assert-MainLayout $scaled
    } finally { $window.Dispose() }
}
function Wait-UpdateUi([scriptblock]$Condition,[string]$Message) {
    $elapsed = [Diagnostics.Stopwatch]::StartNew()
    while (-not (& $Condition)) {
        if ($elapsed.Elapsed.TotalSeconds -ge 10) { throw $Message }
        [Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 20
    }
}
try {
    [Threading.Thread]::CurrentThread.CurrentCulture=New-Object Globalization.CultureInfo('zh-CN')
    [Threading.Thread]::CurrentThread.CurrentUICulture=New-Object Globalization.CultureInfo('zh-CN')
    $null=[IO.Directory]::CreateDirectory($fixtureRoot)
    $env:LOCALAPPDATA=$fixtureRoot
    . (Join-Path $PSScriptRoot '..\app.ps1') -NoUI
    $script:RuntimeRoot=Join-Path $fixtureRoot 'runtime'
    $expectedVersion=([IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\VERSION'))).Trim()
    Assert ($form.Text -match [regex]::Escape($expectedVersion)) 'Current software version is missing from window title.'
    Assert ($form.Text -match 'SynthTag.*打AI标签') 'Software name is missing from window title.'
    foreach ($controlName in @('Form','List','Add','Scan','Remove','Files','Folder','Paste','Clear','Settings','Export','Backup','Bar','Status','TaskCard','TaskState','DetailTitle','DetailBody','CopyDetails','EmptyPanel','TotalCount','PendingCount','TaggedCount','IssueCount','ProgressText')) {
        Assert ($null -ne $ui.$controlName) ('Main interface is missing '+$controlName+'.')
    }
    Assert ($btnSettings.Enabled -and [bool]$btnSettings.Text) 'Settings entry is unavailable.'
    Assert (-not $list.ShowItemToolTips) 'Long row tooltips must stay disabled so they do not obscure the file list.'
    $form.ShowInTaskbar=$false
    $realScriptDir = $ScriptDir
    $ScriptDir = Join-Path $fixtureRoot 'update-fixture'
    $null = [IO.Directory]::CreateDirectory($ScriptDir)
    $resultPath = Join-Path $ScriptDir 'result.txt'
    $downloadMode = Join-Path $ScriptDir 'download-mode.txt'
    [IO.File]::WriteAllText($resultPath,'Available')
    [IO.File]::WriteAllText($downloadMode,'Fail')
    Set-Content -LiteralPath (Join-Path $ScriptDir 'updater.ps1') -Value @'
function Get-SynthTagUpdate([string]$CurrentVersion) {
    [pscustomobject]@{ Status = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'result.txt')); Version = '99.0.0' }
}
function Save-SynthTagUpdate($Update,[string]$DestinationDirectory) {
    Start-Sleep -Milliseconds 350
    if ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'download-mode.txt')) -eq 'Fail') { throw 'Simulated download failure.' }
    $null = [IO.Directory]::CreateDirectory($DestinationDirectory)
    $fixture = Join-Path $DestinationDirectory 'download-fixture.txt'
    [IO.File]::WriteAllText($fixture,$Update.Version)
    $fixture
}
'@
    $script:LauncherPath = Join-Path $fixtureRoot 'shortcut target.exe'
    $script:UpdateTestStage = 'Dismiss'
    $script:UpdateTestObserved = @{}
    $noticeDriver = New-Object Windows.Forms.Timer
    $noticeDriver.Interval = 30
    $noticeDriver.Add_Tick({
        $view = $script:UpdateView
        if (-not $view -or -not $view.Form.Visible) { return }
        $observed = $script:UpdateTestObserved
        switch ($script:UpdateTestStage) {
            'Dismiss' {
                $observed.Offer = @($view.VersionLabel.Text,$view.PrimaryAction.Text,$view.CloseButton.Text) -join ' '
                $script:UpdateTestStage = 'Dismissed'
                $view.CloseButton.PerformClick()
            }
            'DownloadOffer' {
                $observed.DownloadWindow = $view.Form
                $script:UpdateTestStage = 'Downloading'
                $view.PrimaryAction.PerformClick()
            }
            'Downloading' {
                if ($script:UpdateJob.Action -eq 'Download' -and $view.Progress.Visible -and -not $view.PrimaryAction.Enabled) {
                    $observed.Progress = [object]::ReferenceEquals($view.Form,$observed.DownloadWindow)
                }
                if (-not $script:UpdateJob -and $view.Status.Text -match '下载或校验失败') {
                    $observed.Retry = [object]::ReferenceEquals($view.Form,$observed.DownloadWindow) -and $view.PrimaryAction.Text -eq '下载新版'
                    [IO.File]::WriteAllText($downloadMode,'Ready')
                    $script:UpdateTestStage = 'Retrying'
                    $view.PrimaryAction.PerformClick()
                }
            }
            'Retrying' {
                if (-not $script:UpdateJob -and $script:DownloadedUpdate) {
                    $observed.Ready = [object]::ReferenceEquals($view.Form,$observed.DownloadWindow) -and
                        $view.PrimaryAction.Text -eq '重启并安装' -and $view.PrimaryAction.Enabled -and -not $view.Progress.Visible
                    $observed.NoSettings = -not @([Windows.Forms.Application]::OpenForms | Where-Object Text -match '设置与诊断').Count
                    $script:UpdateTestStage = 'Downloaded'
                    $view.CloseButton.PerformClick()
                }
            }
            'ManualCheck' {
                if (-not $script:UpdateJob) {
                    $observed.Manual = $view.Status.Text -match '已是最新版本' -and
                        [object]::ReferenceEquals($view.Form.Owner,$manualSettings)
                    $script:UpdateTestStage = 'ManualDone'
                    $view.CloseButton.PerformClick()
                }
            }
        }
    })
    $noticeDeadline = New-Object Windows.Forms.Timer
    $noticeDeadline.Interval = 9500
    $noticeDeadline.Add_Tick({
        if ($script:UpdateView) { $script:UpdateView.Form.Close() }
    })
    try {
        $script:Busy = $true
        $NoUI = $false
        $noticeDriver.Start()
        $noticeDeadline.Start()
        $form.Show()
        [Windows.Forms.Application]::DoEvents()
        Wait-UpdateUi { [bool]$script:UpdateOffer } 'The main window did not check for a new version on startup.'
        Assert (-not $script:UpdateTestObserved.Offer) 'The update popup interrupted an active file task.'
        $script:Busy = $false
        Wait-UpdateUi { $script:UpdateTestStage -eq 'Dismissed' } 'Startup check did not show the update popup when the app became idle.'
        $offerText = $script:UpdateTestObserved.Offer
        Assert ($offerText.Contains("v$expectedVersion") -and $offerText.Contains('v99.0.0') -and
            $offerText.Contains('稍后') -and $offerText.Contains('下载新版')) 'The popup omitted versions or download controls.'
        Assert (-not $script:UpdateJob -and -not $script:DownloadedUpdate) 'Choosing later unexpectedly downloaded the release.'
        Assert ($btnSettings.Text -eq '设置与诊断') 'An update offer relabeled the settings entry.'

        $script:UpdateTestStage = 'DownloadOffer'
        Start-UpdateRequest 'Check' -NotifyOnUpdate
        Wait-UpdateUi { $script:UpdateTestStage -eq 'Downloaded' } 'The startup dialog did not complete retry and download.'
        Assert $script:UpdateTestObserved.Progress 'Download progress did not remain in the original popup.'
        Assert $script:UpdateTestObserved.Retry 'A failed download did not offer a retry in the original popup.'
        Assert $script:UpdateTestObserved.Ready 'The verified package did not expose the restart action in the original popup.'
        Assert $script:UpdateTestObserved.NoSettings 'Downloading from the startup popup opened settings.'
        Assert ([IO.File]::ReadAllText($script:DownloadedUpdate) -eq '99.0.0') 'The popup did not download the version it displayed.'

        [IO.File]::WriteAllText($resultPath,'Current')
        $script:UpdateTestStage = 'ManualCheck'
        $manualSettings = New-SettingsDialog
        try {
            $manualSettings.Show($form)
            $checkForUpdate = Get-ControlTree $manualSettings | Where-Object { $_ -is [Windows.Forms.Button] -and $_.Text -eq '检查更新' }
            $checkForUpdate.PerformClick()
            Assert ($script:UpdateTestStage -eq 'ManualDone' -and $script:UpdateTestObserved.Manual) 'The settings entry did not show the check result in an owned update dialog.'
        } finally { $manualSettings.Dispose() }

        Start-UpdateRequest 'Check' -NotifyOnUpdate
        Wait-UpdateUi { -not $script:UpdateJob } 'The current-release check did not finish.'
        Assert (-not $script:UpdateView -and -not $script:UpdateOffer -and -not $script:StartupUpdateNoticePending) 'An up-to-date installation queued an update popup.'
    } finally {
        $noticeDeadline.Dispose()
        $noticeDriver.Dispose()
        $ScriptDir = $realScriptDir
        $NoUI = $true
    }
    $normalSize=$form.Size
    $summaryBar = $form.Controls[0].GetControlFromPosition(0,2)
    $summaryBar.ClientSize = [Drawing.Size]::new(801,$summaryBar.ClientSize.Height)
    for ($cycle=0; $cycle -lt 4; $cycle++) {
        foreach ($size in @($form.MinimumSize,[Drawing.Size]::new(940,675),$normalSize,[Drawing.Size]::new(1290,825))) {
            $form.Size=$size
            $form.PerformLayout()
            Assert-MainLayout $ui
        }
    }
    $form.Size=$form.MinimumSize
    $form.PerformLayout()
    Assert ($ui.TaskState.Width -lt $ui.TaskCard.Width -and $ui.Status.Width -ge 484) 'The result summary is clipped at minimum width.'
    $form.WindowState='Maximized'
    [Windows.Forms.Application]::DoEvents()
    Assert-MainLayout $ui
    Assert $ui.ShortcutHint.Visible 'Maximizing did not restore the shortcut hint.'
    $form.WindowState='Normal'
    $form.Size=$normalSize; $form.PerformLayout(); [Windows.Forms.Application]::DoEvents()
    Assert $ui.EmptyPanel.Visible 'Empty list must explain how to add images.'
    Assert-CountChip $ui.TotalCount 0 'Empty total count is incorrect.'
    $path=New-FixtureImage '中文[测试] 图.png'
    $badPath=Join-Path $fixtureRoot '损坏图片.png'
    [IO.File]::WriteAllBytes($badPath,[byte[]]@())
    Add-Paths @($path,$badPath)
    Assert ($ui.TaskState.Text -eq '部分失败' -and $ui.TaskCard.AccentKind -eq 'warning') 'A mixed import does not show a persistent partial failure state.'
    Assert ($lblStatus.Text -match '读取异常 1' -and -not $bar.Visible -and -not $ui.ProgressText.Visible) 'A finished import shows stale progress or omits the failure count.'
    Assert ($list.Items.Count -eq 2) 'Both fixture paths must appear.'
    Assert ((Get-ItemState $script:Items[$path.ToLowerInvariant()]) -eq 'untagged') 'Valid PNG must be pending tag.'
    Assert ((Get-ItemState $script:Items[$badPath.ToLowerInvariant()]) -eq 'unreadable') 'Broken PNG must show read failure.'
    Assert ($script:Items[$badPath.ToLowerInvariant()].SubItems[2].Text -eq '文件检查异常') 'File validation failure is mislabeled as a thumbnail read failure.'
    Assert ($script:Items[$badPath.ToLowerInvariant()].ToolTipText -match 'empty|空') 'Failure tooltip lacks actual reason.'
    Assert (-not $ui.EmptyPanel.Visible) 'Empty-state instructions obscure the populated list.'
    foreach ($size in @($form.MinimumSize,$normalSize,$form.MinimumSize,$normalSize)) {
        $form.Size=$size
        $form.PerformLayout()
        Assert-MainLayout $ui
        $columnWidth=($list.Columns | Measure-Object Width -Sum).Sum
        Assert ($columnWidth -le $list.ClientSize.Width -and $list.Columns[3].Width -gt 0) 'A populated list clips its folder column after resizing.'
    }
    Assert-CountChip $ui.TotalCount 2 'Total must count both fixtures.'
    Assert-CountChip $ui.PendingCount 1 'Only the healthy image is pending.'
    Assert-CountChip $ui.TaggedCount 0 'No image has been tagged yet.'
    Assert-CountChip $ui.IssueCount 1 'Broken image must remain visible in issue count.'
    $previewTimer=[Diagnostics.Stopwatch]::StartNew()
    do {
        $list.Refresh(); [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 30
        $previewState=$list.GetThumbnailState($path)
    } while ($previewState -in @('pending','missing') -and $previewTimer.Elapsed.TotalSeconds -lt 20)
    Assert ($previewState -eq 'ready') ('Healthy listed PNG lacks a real thumbnail: '+$previewState)
    Add-Paths @($path,$badPath)
    Assert ($list.Items.Count -eq 2 -and $lblStatus.Text -notmatch '正在' -and $lblStatus.Text -match '已在列表') 'Duplicate-only drop leaves a false processing indicator.'
    $brokenItem=$script:Items[$badPath.ToLowerInvariant()]
    foreach ($selected in @($list.SelectedItems)) { $selected.Selected=$false }
    $brokenItem.Selected=$true; $brokenItem.Focused=$true
    [Windows.Forms.Application]::DoEvents()
    $details=$ui.DetailTitle.Text+' '+$ui.DetailBody.Text
    Assert ($ui.DetailBody -is [Windows.Forms.Label] -and -not $ui.DetailBody.CanSelect -and $ui.DetailBody.Parent.AutoScroll) 'The detail text should stay scrollable without accepting a text caret.'
    Assert ($details -match [regex]::Escape([IO.Path]::GetFileName($badPath))) 'Selection details omit the affected filename.'
    Assert ($details -match '文件没有内容' -and $details -match '重新复制或导出') 'Selection details must explain the empty file and next step in plain Chinese.'
    $shortDetail = $ui.DetailBody.Text
    $detailScroll = $ui.DetailBody.Parent
    try {
        $ui.DetailBody.Text = ((1..15 | ForEach-Object { '诊断详情第 ' + $_ + ' 行' }) -join "`r`n")
        $detailScroll.PerformLayout()
        Assert ($detailScroll.VerticalScroll.Visible -and -not $detailScroll.HorizontalScroll.Visible) 'Long detail text is clipped instead of scrolling vertically.'
    } finally { $ui.DetailBody.Text = $shortDetail }
    $originalDiagnostic=$script:LastFileErrors[$badPath.ToLowerInvariant()]
    Assert (-not $details.Contains($originalDiagnostic) -and $script:LastFileErrors[$badPath.ToLowerInvariant()] -eq $originalDiagnostic) 'Raw diagnostics should be retained separately from user-facing details.'
    Assert $ui.CopyDetails.Enabled 'Detailed error cannot be copied.'
    # The enabled Copy Details action uses these same title/body values; leave
    # the user's global Windows clipboard untouched during automated tests.
    Assert ($ui.DetailTitle.Text.Contains('文件检查异常') -and $ui.DetailBody.Text.Contains('文件没有内容') -and $ui.DetailBody.Text.Contains($badPath)) 'Copy-ready details omit the friendly explanation or file location.'
    $friendly=Get-FriendlyFileDetail $brokenItem '[minor] Non-standard IFD0 tag 0xc6d2 PanasonicTitle; Entries in IFD0 are out of order'
    Assert ($friendly.Contains('图片附带信息不规范') -and $friendly.Contains('副本') -and $friendly -notmatch 'IFD|Panasonic|0xc6d2') 'EXIF details leak technical jargon or omit a practical next step.'
    Assert ((Get-FriendlyFileDetail $brokenItem 'Access is denied').Contains('权限不足')) 'Permission errors are mislabeled as damaged files.'
    Assert ((Get-FriendlyFileDetail $brokenItem 'ExifTool 未返回该文件的有效信息。') -notmatch '附带信息不规范') 'Unknown tool failures must not be diagnosed as EXIF format problems.'
    Assert ((Get-FriendlyFileDetail $brokenItem 'File is being used by another process').Contains('其他程序')) 'Locked-file guidance does not explain the next step.'
    $recovery=Get-FriendlyFileDetail $brokenItem "Access is denied`n恢复副本（请勿删除）：C:\Recovery\样本"
    Assert ($recovery.Contains('C:\Recovery\样本') -and $recovery.Contains('不要删除') -and $recovery -notmatch '重新复制|再试') 'Recovery guidance hides the saved copy or encourages retry before review.'
    # Display copy can change without changing the logical processing state.
    $displayText=$brokenItem.SubItems[2].Text
    $brokenItem.SubItems[2].Text='测试显示文本'
    Assert ((Get-ItemState $brokenItem) -eq 'unreadable') 'Logical state must not depend on translated status text.'
    $brokenItem.SubItems[2].Text=$displayText
    $script:Busy=$true
    Set-Buttons $false
    $bar.Value=0; $bar.Maximum=8
    Assert ($ui.ProgressText.Text -eq '0 / 8') 'Progress total is stale before the first completed file.'
    Update-Counts
    foreach ($control in @($ui.Add,$ui.Scan,$ui.Remove,$ui.Files,$ui.Folder,$ui.Paste,$ui.Clear,$ui.Backup)) {
        Assert (-not $control.Enabled) 'File-changing controls must be disabled while a batch is running.'
    }
    $duringBatch=New-FixtureImage '处理中不应插入.png'
    Add-Paths @($duringBatch)
    Assert ($list.Items.Count -eq 2) 'File-drop events must not mutate the list during a running batch.'
    $script:Busy=$false
    Set-Buttons $true
    Update-Counts
    $counts=@{}
    $bar.Maximum=2; $bar.Value=0
    Invoke-Chunked @($path) 'add' 'added' ([ref]$counts)
    Assert ($counts.added -eq 1) 'UI write action did not report a verified add.'
    $counts=@{}
    Invoke-Chunked @($path) 'remove' 'removed' ([ref]$counts)
    Assert ($counts.removed -eq 1) 'UI remove action failed.'
    Update-Counts
    Assert $btnAdd.Enabled 'Removed image cannot be tagged again.'
    Assert-CountChip $ui.PendingCount 1 'Removed image must return to pending count.'
    $counts=@{}
    Invoke-Chunked @($path) 'add' 'added' ([ref]$counts)
    Assert ($counts.added -eq 1) 'A removed image must actually support tagging again.'
    Update-Counts
    Assert (-not $script:Items[$path.ToLowerInvariant()].Font.Strikeout) 'Tagged filenames must remain readable without strikeout.'
    Assert-CountChip $ui.TaggedCount 1 'Tagged count does not reflect re-add.'
    $backupPath=New-FixtureImage '保留备份[测试].png'
    $beforeBackup=(Get-FileHash -LiteralPath $backupPath -Algorithm SHA256).Hash
    # Processing a new drop must append without discarding prior results/errors.
    $script:OpDone=$true
    Add-Paths @($backupPath)
    Assert ($list.Items.Count -eq 3) 'Adding after completion must append and preserve existing results.'
    Assert ($script:Items.ContainsKey($badPath.ToLowerInvariant())) 'New drop discarded the earlier error record.'
    $chkBackup.Checked=$true
    $counts=@{}
    $bar.Maximum=3
    Invoke-Chunked @($backupPath) 'add' 'added' ([ref]$counts)
    Assert ($counts.added -eq 1) 'Backup-enabled UI operation failed.'
    $backupDir = Join-Path $script:RuntimeRoot 'SafetyBackups'
    $savedOriginal = Get-ChildItem -LiteralPath $backupDir -File -Recurse | Where-Object {
        $_.Extension -eq '.png' -and (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash -eq $beforeBackup
    } | Select-Object -First 1
    Assert ([bool]$savedOriginal) 'UI backup option does not preserve exact original bytes.'
    Assert (-not [IO.File]::Exists($backupPath+'_original')) 'UI backup option wrote beside the original.'
    $chkBackup.Checked=$false
    Update-Counts
    # A completed removal with a cleanup warning must still be eligible for add.
    $warningPath=New-FixtureImage '已移除有警告.png'
    Add-Paths @($warningPath)
    $originalWriter=${function:Set-SafeFileTag}
    try {
        function Set-SafeFileTag { param($File,$Mode,$KeepBackup) [pscustomobject]@{ Success=$true; Warning='测试：清理备份失败，原始副本保留'; Error=''; RecoveryPath='' } }
        $counts=@{}; $bar.Maximum=4; $bar.Value=0
        Invoke-Chunked @($warningPath) 'remove' 'removed' ([ref]$counts)
        Assert ($counts.removed -eq 1 -and $counts.warning -eq 1) 'Warning must count as both completed action and warning, not hide a successful removal.'
    } finally { ${function:Set-SafeFileTag}=$originalWriter }
    Update-Counts
    $warningItem=$script:Items[$warningPath.ToLowerInvariant()]
    Assert ((Get-ItemState $warningItem) -eq 'warning' -and (Get-LogicalState $warningItem) -eq 'removed') 'Warning lost the actual removal outcome.'
    Assert ($warningItem.SubItems[2].Text -match '已移除') 'Warning text hides that tag removal completed.'
    Assert $ui.Add.Enabled 'A completed removal with a warning cannot be tagged again.'
    Assert-CountChip $ui.PendingCount 1 'Removal warning is missing from pending count.'
    Assert-CountChip $ui.IssueCount 2 'Warning is missing from issue count.'
    $list.SelectedItems.Clear(); [Windows.Forms.Application]::DoEvents()
    Assert (-not $ui.CopyDetails.Enabled -and $ui.DetailBody.Text -notmatch 'File is empty') 'Clearing selection leaves stale error details.'
    $brokenItem.Selected=$true; $warningItem.Selected=$true; [Windows.Forms.Application]::DoEvents()
    Assert ($ui.DetailTitle.Text -match '2' -and -not $ui.CopyDetails.Enabled) 'Multi-selection displays stale single-file details.'
    $warningItem.Selected=$false; [Windows.Forms.Application]::DoEvents()
    $settings=New-SettingsDialog
    try {
        $settingsControls=@(Get-ControlTree $settings)
        $settingsText=($settingsControls | ForEach-Object Text) -join ' '
        Assert ($settingsText -match [regex]::Escape($expectedVersion)) 'Settings omit the current software version.'
        Assert ($settingsText -match '30\s*天') 'Settings omit the log retention period.'
        Assert ($settingsText -match '(不包含|不含|不会包含|不会打包).*(图片|原图|文件内容)') 'Settings omit image privacy explanation.'
        $settingsButtons=@($settingsControls | Where-Object { $_ -is [Windows.Forms.Button] })
        Assert (@($settingsButtons | Where-Object { $_.Text -eq '检查更新' -and $_.Enabled }).Count -eq 1) 'Settings omit the manual update check.'
        Assert (@($settingsButtons | Where-Object { $_.Text -match '日志' -and $_.Enabled }).Count -gt 0) 'Settings omit an accessible log-directory action.'
        Assert (@($settingsButtons | Where-Object { $_.Text -match '备份|恢复' -and $_.Enabled }).Count -gt 0) 'Settings omit an accessible safety-backup/recovery directory action.'
        Assert (@($settingsButtons | Where-Object { $_.Text -match '诊断|压缩包' -and $_.Enabled }).Count -gt 0) 'Settings omit an accessible diagnostic-export action.'
        if ($RenderDirectory) {
            $null=[IO.Directory]::CreateDirectory($RenderDirectory)
            foreach ($view in @(@($form,'main.png'),@($settings,'settings.png'))) {
                $window=$view[0]
                $window.Show()
                [Windows.Forms.Application]::DoEvents()
                $render=New-Object Drawing.Bitmap($window.Width,$window.Height)
                try { $window.DrawToBitmap($render,(New-Object Drawing.Rectangle(0,0,$window.Width,$window.Height))); $render.Save((Join-Path $RenderDirectory $view[1]),[Drawing.Imaging.ImageFormat]::Png) }
                finally { $render.Dispose(); $window.Hide() }
            }
        }
    } finally { $settings.Dispose() }
    $form.Show()
    $ui.Clear.PerformClick()
    [Windows.Forms.Application]::DoEvents()
    Assert ($list.Items.Count -eq 0) 'Clear action leaves stale list entries.'
    Assert $ui.EmptyPanel.Visible 'Clear action does not restore empty-state instructions.'
    Assert-CountChip $ui.TotalCount 0 'Clear action leaves a stale total count.'
    Assert-CountChip $ui.IssueCount 0 'Clear action leaves a stale issue count.'
    Assert ($list.CachedThumbnailCount -eq 0) 'UI clear action retained thumbnail cache.'
    Assert ([IO.File]::Exists($path) -and [IO.File]::Exists($badPath) -and [IO.File]::Exists($savedOriginal.FullName)) 'Clearing the list must not delete source images or backups.'
    # Exercise nested folder import and in-place tagging together.
    $srcTree = Join-Path $fixtureRoot '模拟挂载盘\#测试分类\样品A'
    $null = [IO.Directory]::CreateDirectory((Join-Path $srcTree '主图'))
    $null = [IO.Directory]::CreateDirectory((Join-Path $srcTree 'PC端'))
    $srcUntagged = New-FixtureImage '模拟挂载盘\#测试分类\样品A\主图\对比.png'
    $srcTagged = New-FixtureImage '模拟挂载盘\#测试分类\样品A\主图\场景.png'
    $srcDup = New-FixtureImage '模拟挂载盘\#测试分类\样品A\PC端\底绒.png'
    $null = Invoke-ExifTool -ExifArgs @('-overwrite_original', "-XMP-dc:Subject+=$TAG") -Files @($srcTagged)
    $null = Invoke-ExifTool -ExifArgs @('-overwrite_original', "-XMP-dc:Subject+=$TAG", "-XMP-dc:Subject+=$TAG") -Files @($srcDup)
    $outside = Join-Path $fixtureRoot 'other-product'
    $null = [IO.Directory]::CreateDirectory($outside)
    $outsideImage = New-FixtureImage 'other-product\outside.png'
    $outsideHash = (Get-FileHash -LiteralPath $outsideImage).Hash
    $junction = Join-Path $srcTree '外部目录'
    $null = New-Item -ItemType Junction -Path $junction -Target $outside
    try {
        Add-Paths @($srcTree)
        Assert ($list.Items.Count -eq 3) 'Recursive import followed a directory junction or missed nested images.'
    } finally { [IO.Directory]::Delete($junction) }
    Assert ((Get-ItemState $script:Items[(Get-NormalizedPathKey $srcTagged)]) -eq 'tagged') 'Original tag state was not cached.'
    $null = Invoke-ExifTool -ExifArgs @('-overwrite_original', "-XMP-dc:Subject-=$TAG") -Files @($srcTagged)
    Run-Action 'add'
    Assert ($ui.TaskState.Text -eq '全部完成' -and $ui.TaskCard.AccentKind -eq 'success' -and -not $bar.Visible) 'A successful write leaves the app looking busy.'
    Assert ((Get-FileHash -LiteralPath $outsideImage).Hash -eq $outsideHash) 'Batch modified a file outside the imported directory.'
    $folderSubjects = Get-Subjects -Files @($srcUntagged, $srcTagged, $srcDup)
    foreach ($source in @($srcUntagged, $srcTagged, $srcDup)) {
        $subjects = $folderSubjects[(Get-NormalizedPathKey $source)]
        Assert (@($subjects | Where-Object { $_ -eq $TAG }).Count -eq 1) ('Source must have exactly one AI tag: ' + $source)
    }
    $ui.Clear.PerformClick()
    [Windows.Forms.Application]::DoEvents()
    $progressValues = New-Object Collections.Generic.List[int]
    $progressPhases = New-Object Collections.Generic.List[string]
    $progressHandler = [EventHandler]{
        if ($bar.Value -gt 0) {
            $progressValues.Add($bar.Value)
            $progressPhases.Add($ui.TaskState.Text)
        }
    }
    $batchFiles = @(foreach ($i in 1..34) {
        $file = Join-Path $fixtureRoot ('progress-{0}.png' -f $i)
        [IO.File]::Copy($srcUntagged, $file)
        $file
    })
    $bar.Add_ValueChanged($progressHandler)
    $script:ForceStorageCategory = 'NetworkShare'
    try {
        Add-Paths $batchFiles
        Assert (($progressValues -join ',') -eq '32,34') 'The real progress control advances once per completed scan batch.'
        Assert (($progressPhases -join ',') -eq '检查中,检查中' -and $ui.TaskState.Text -eq '全部完成') 'Batch checking shows an incorrect active or finished state.'
        Assert-CountChip $ui.TaggedCount 34 'Tag states are displayed after batched import.'
    } finally {
        $script:ForceStorageCategory = ''
        $bar.Remove_ValueChanged($progressHandler)
    }
    $ui.Clear.PerformClick()
    [Windows.Forms.Application]::DoEvents()
    Add-Paths @($badPath)
    Run-Action 'add'
    Assert ($ui.TaskState.Text -eq '全部失败' -and $ui.TaskCard.AccentKind -eq 'error' -and -not $bar.Visible) 'An all-failed write appears unfinished or successful.'
    Add-Paths @($path)
    Assert ($ui.TaskState.Text -eq '全部完成') 'A successful import inherited failures from an earlier import.'
    Run-Action 'add'
    Assert ($ui.TaskState.Text -eq '部分失败' -and $lblStatus.Text -match '失败 1 个') 'A mixed write does not show the correct outcome and failure count.'
    if ($RenderDirectory) {
        $badRow = $script:Items[(Get-NormalizedPathKey $badPath)]
        $badRow.Selected = $true
        $form.PerformLayout()
        $render = New-Object Drawing.Bitmap($form.Width,$form.Height)
        try { $form.DrawToBitmap($render,[Drawing.Rectangle]::new(0,0,$form.Width,$form.Height)); $render.Save((Join-Path $RenderDirectory 'partial.png'),[Drawing.Imaging.ImageFormat]::Png) }
        finally { $render.Dispose() }
    }
    $ui.Clear.PerformClick()
    $warnOnlyPath = New-FixtureImage '处理有警告.png'
    Add-Paths @($warnOnlyPath)
    $originalWriter=${function:Set-SafeFileTag}
    try {
        function Set-SafeFileTag {
            Assert ($ui.TaskState.Text -eq '处理中' -and $bar.Visible) 'A running write omitted its active progress state.'
            [pscustomobject]@{ Success=$true; Warning='测试警告' }
        }
        Run-Action 'add'
        Assert ($ui.TaskState.Text -eq '完成 · 有警告' -and $lblStatus.Text -match '警告 1 个' -and -not $bar.Visible) 'A completed write with a warning appears busy or failed.'
    } finally { ${function:Set-SafeFileTag}=$originalWriter }
    $ui.Clear.PerformClick()
    Assert ($ui.TaskState.Text -eq '等待操作' -and -not $ui.ProgressText.Visible) 'Clearing the list leaves a stale result or progress state.'
    [Windows.Forms.Application]::DoEvents()
    if ($RenderDirectory) {
        $render=New-Object Drawing.Bitmap($form.Width,$form.Height)
        try { $form.DrawToBitmap($render,(New-Object Drawing.Rectangle(0,0,$form.Width,$form.Height))); $render.Save((Join-Path $RenderDirectory 'empty.png'),[Drawing.Imaging.ImageFormat]::Png) }
        finally { $render.Dispose() }
    }
    $script:LauncherPath = Join-Path $fixtureRoot 'shortcut target.exe'
    $script:DownloadedUpdate = Join-Path $fixtureRoot 'verified update.exe'
    $script:UpdateStatus = '下载完成并通过校验。点击「重启并安装」完成更新。'
    [IO.File]::WriteAllText($script:DownloadedUpdate,'update fixture')
    $script:UpdateOffer = [pscustomobject]@{ Version = '99.0.0' }
    $script:installHandoff = $null
    function Start-SynthTagUpdateInstaller($Executable,$DownloadedPackage,$CurrentVersion,$Update) {
        $script:installHandoff = @($Executable,$DownloadedPackage,$CurrentVersion,$Update.Version)
    }
    $restartDriver = New-Object Windows.Forms.Timer
    $restartDriver.Interval = 40
    $restartDriver.Add_Tick({
        $restartDriver.Stop()
        $view = $script:UpdateView
        $restartButton = $view.PrimaryAction
        $script:RestartActionVisible = $restartButton.Enabled -and $restartButton.Text -eq '重启并安装'
        if ($RenderDirectory) {
            $render=New-Object Drawing.Bitmap($view.Form.Width,$view.Form.Height)
            try { $view.Form.DrawToBitmap($render,(New-Object Drawing.Rectangle(0,0,$view.Form.Width,$view.Form.Height))); $render.Save((Join-Path $RenderDirectory 'update.png'),[Drawing.Imaging.ImageFormat]::Png) }
            finally { $render.Dispose() }
        }
        $script:Busy = $true
        $restartButton.PerformClick()
        $script:RestartDeferred = -not $script:installHandoff -and -not $form.IsDisposed
        $script:Busy = $false
        $restartButton.PerformClick()
        if (-not $script:installHandoff) { $view.Form.Close() }
    })
    $settingsForRestart = New-SettingsDialog
    try {
        $settingsForRestart.Show($form)
        $restartDriver.Start()
        Show-UpdateDialog $settingsForRestart
        Assert $script:RestartActionVisible 'The portable app offers no restart-to-update action.'
        Assert $script:RestartDeferred 'Restart-to-update interrupted an active file task.'
        Assert (($script:installHandoff -join '|') -eq "$($script:LauncherPath)|$($script:DownloadedUpdate)|$expectedVersion|99.0.0" -and
            $settingsForRestart.IsDisposed -and $form.IsDisposed) 'Restart-to-update did not hand off the correct paths and version before closing both windows.'
    } finally {
        $restartDriver.Dispose()
        $settingsForRestart.Dispose()
    }
    foreach ($factor in @(1.25,1.5,2.0)) { Assert-ScaledMainLayout $factor $expectedVersion }
    Write-Output 'PASS: window resizing, maximizing and simulated display scaling, detail text, batch progress and results, file operations, and online update.'
} finally {
    [Threading.Thread]::CurrentThread.CurrentCulture=$oldCulture
    [Threading.Thread]::CurrentThread.CurrentUICulture=$oldUICulture
    $env:LOCALAPPDATA=$oldLocalAppData
    if ($form) { $form.Dispose() }
    $resolved=[IO.Path]::GetFullPath($fixtureRoot)
    $expected=[IO.Path]::GetTempPath().TrimEnd('\')+'\SynthTag-app-test-'
    if (-not $resolved.StartsWith($expected,[StringComparison]::OrdinalIgnoreCase)) { throw 'Unsafe test cleanup.' }
    if ([IO.Directory]::Exists($resolved)) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
