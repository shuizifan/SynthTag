# -*- coding: utf-8-bom -*-
# AI 人物标签批量工具（开箱即用版）
# Windows 自带 PowerShell + 内置 ExifTool，无需安装任何软件。
# 功能：批量写入/体检/移除 XMP dc:subject 中的 contains-synthetic-performer

param([switch]$NoUI)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ---------------- 显示缩放与任务栏身份 ----------------
# 宿主进程是 powershell.exe，若不显式声明 AppUserModelID，
# 任务栏会沿用 PowerShell 的图标。必须在创建任何窗口之前调用。
try {
    Add-Type -Namespace SynthTag -Name Native -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern bool SetProcessDPIAware();
[System.Runtime.InteropServices.DllImport("shell32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
public static extern int SetCurrentProcessExplicitAppUserModelID(string AppID);

[System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Auto)]
public static extern System.IntPtr SendMessage(System.IntPtr hWnd, int Msg, System.IntPtr wParam, System.IntPtr lParam);
'@ -ErrorAction Stop
    $null = [SynthTag.Native]::SetProcessDPIAware()
    $null = [SynthTag.Native]::SetCurrentProcessExplicitAppUserModelID('SynthTag.Desktop')
    $script:HasNative = $true
} catch {
    $script:HasNative = $false   # 无 C# 编译器时降级，不影响功能
}
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------------- 常量 ----------------
$TAG  = 'contains-synthetic-performer'
$EXTS = @('.jpg','.jpeg','.png','.tif','.tiff','.webp','.mp4','.mov','.m4v','.3gp')
$VIDEO_EXTS = @('.mp4','.mov','.m4v','.3gp')
# 分块大小固定为 100（写死在循环里，避免与 $slice 等变量名冲突）

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ExifTool  = Join-Path $ScriptDir 'exiftool_bin\exiftool.exe'
$AppVersion = ([IO.File]::ReadAllText((Join-Path $ScriptDir 'VERSION'))).Trim()
. (Join-Path $ScriptDir 'runtime.ps1')
Initialize-SynthTagRuntime -Version $AppVersion -ExifTool $ExifTool
[Windows.Forms.Application]::SetUnhandledExceptionMode([Windows.Forms.UnhandledExceptionMode]::CatchException)
[Windows.Forms.Application]::add_ThreadException({
    param($sender,$eventArgs)
    Write-AppLog -Level ERROR -Message 'Unhandled UI exception' -Data $eventArgs.Exception
    [Windows.Forms.MessageBox]::Show('发生未处理异常：'+$eventArgs.Exception.Message+"`n请在设置中导出诊断包。",'SynthTag','OK','Error') | Out-Null
})
if (-not (Test-Path $ExifTool)) {
    [System.Windows.Forms.MessageBox]::Show(
        "未找到 exiftool_bin\exiftool.exe`n请确保 exiftool_bin 文件夹与本程序在同一目录。",
        '缺少组件', 'OK', 'Error') | Out-Null
    exit 1
}

$STATUS_TEXT = @{
    pending='待检查'; tagged='已有标签'; untagged='待添加'
    duplicate='标签重复'; unreadable='文件检查异常'; added='添加成功'
    warning='已完成 · 有警告'; fixed_duplicate='已去重'; skipped='已跳过'; removed='已移除'; failed='处理失败'
}
$PROBLEM = @('untagged','duplicate','unreadable','failed','warning')

# 独立的日志与安全文件处理模块（单文件版也随包解压）
. (Join-Path $ScriptDir 'metadata.ps1')
. (Join-Path $ScriptDir 'updater.ps1')

# ---------------- 界面 ----------------
. (Join-Path $ScriptDir 'ui.ps1')
$ui = New-SynthTagWindow -Version $AppVersion
$form=$ui.Form; $list=$ui.List; $bar=$ui.Bar; $lblStatus=$ui.Status
$btnFiles=$ui.Files; $btnFolder=$ui.Folder; $btnPaste=$ui.Paste; $btnClear=$ui.Clear
$btnSettings=$ui.Settings; $chkBackup=$ui.Backup
$btnAdd=$ui.Add; $btnScan=$ui.Scan; $btnRemove=$ui.Remove; $btnExport=$ui.Export
$menu=$ui.Menu; $miOpenFolder=$ui.OpenFolder; $miCopyPath=$ui.CopyPath
$miRemoveSel=$ui.RemoveSelected; $miKeepSel=$ui.KeepSelected; $miPaste=$ui.PasteMenu; $miSelectAll=$ui.SelectAll
$thumbnailLogTimer=New-Object Windows.Forms.Timer
$thumbnailLogTimer.Interval=500
$thumbnailLogTimer.Add_Tick({
    foreach ($warning in $list.DrainThumbnailWarnings()) {
        Write-AppLog -Level WARNING -Message 'Thumbnail unavailable' -Data @{ file=$warning[0]; reason=$warning[1] }
        $key=(Get-NormalizedPathKey $warning[0])
        if ($script:Items -and $script:Items.ContainsKey($key) -and $script:Items[$key].Selected) { Update-FileDetails }
    }
})
$thumbnailLogTimer.Start()
$form.Add_Disposed({ $thumbnailLogTimer.Stop(); $thumbnailLogTimer.Dispose() })
# 窗口/任务栏图标（单文件版解压到同目录，文件夹版在 assets\ 下）
$script:AppIcon = $null
foreach ($p in @((Join-Path $ScriptDir 'SynthTag.ico'), (Join-Path $ScriptDir 'assets\SynthTag.ico'))) {
    if (Test-Path -LiteralPath $p) {
        try {
            $script:AppIcon = New-Object Drawing.Icon($p)
            $form.Icon = $script:AppIcon
        } catch { }
        break
    }
}
# 窗口句柄创建后再显式发一次 WM_SETICON，确保任务栏拿到大小两种图标
$form.Add_Shown({
    if ($script:HasNative -and $script:AppIcon) {
        try {
            $h = $script:AppIcon.Handle
            $null = [SynthTag.Native]::SendMessage($form.Handle, 0x0080, [IntPtr]1, $h)  # ICON_BIG
            $null = [SynthTag.Native]::SendMessage($form.Handle, 0x0080, [IntPtr]0, $h)  # ICON_SMALL
        } catch { }
    }
})


# ---------------- 列表管理 ----------------
$script:Items = @{}   # 小写规范化全路径 -> ListViewItem
$script:FileOutcomes = @{}
$script:Busy = $false
$script:OpDone = $false
$script:CountSummary = ''
# 共享字体对象（避免每行新建 Font 占用 GDI 资源）
$script:FontNormal = $list.Font

# Windows exposes the actual reparse tag and the UNC behind a mapped drive.
if (-not ('SynthTag.ImportPath' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace SynthTag {
    public static class ImportPath {
        [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
        private struct FindData {
            public uint Attributes, CreatedLow, CreatedHigh, AccessedLow, AccessedHigh,
                WrittenLow, WrittenHigh, SizeHigh, SizeLow, ReparseTag, Reserved;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst=260)] public string Name;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst=14)] public string AlternateName;
        }

        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern IntPtr FindFirstFile(string path, out FindData data);
        [DllImport("kernel32.dll")] private static extern bool FindClose(IntPtr handle);
        [DllImport("mpr.dll", CharSet=CharSet.Unicode)]
        private static extern int WNetGetConnection(string localName, StringBuilder remoteName, ref int length);

        public static bool IsRedirect(string path) {
            FindData data;
            IntPtr handle = FindFirstFile(path, out data);
            if (handle == new IntPtr(-1)) throw new Win32Exception(Marshal.GetLastWin32Error());
            try {
                const uint nameSurrogate = 0x20000000u;
                return (data.ReparseTag & nameSurrogate) != 0 || data.ReparseTag == 0;
            } finally { FindClose(handle); }
        }

        public static string GetRemoteRoot(string drive) {
            int length = 32768;
            var name = new StringBuilder(length);
            return WNetGetConnection(drive, name, ref length) == 0 ? name.ToString() : null;
        }
    }
}
'@
}

function Test-ImportPath([string]$Path) {
    $attributes = [SynthTag.SafeIo]::GetRawAttributes($Path)
    if (($attributes -band [uint32][IO.FileAttributes]::ReparsePoint) -eq 0) { return $true }
    # A cloud placeholder is a reparse point but does not redirect to another name.
    return -not [SynthTag.ImportPath]::IsRedirect([SynthTag.SafeIo]::ToExtendedPath($Path))
}

function Get-ImportKey([string]$Path, [hashtable]$MappedRoots) {
    $first = [IO.Path]::GetPathRoot($Path)
    if ($first -match '^[A-Za-z]:\\$') {
        if (-not $MappedRoots.ContainsKey($first)) {
            $MappedRoots[$first] = [SynthTag.ImportPath]::GetRemoteRoot($first.Substring(0,2))
        }
        if ($MappedRoots[$first]) {
            $Path = $MappedRoots[$first].TrimEnd('\') + '\' + $Path.Substring($first.Length)
        }
    }
    return Get-NormalizedPathKey $Path
}

function Get-SupportedMediaFiles([string]$DirectoryPath, [Collections.Generic.List[string]]$Issues) {
    $queue = New-Object Collections.Generic.Queue[string]
    $queue.Enqueue((Format-NormalizedPath $DirectoryPath))
    while ($queue.Count -gt 0) {
        $current = $queue.Dequeue()
        try {
            if (-not (Test-ImportPath $current)) {
                $Issues.Add("已跳过目录链接 $current")
                continue
            }
            foreach ($entry in [IO.Directory]::EnumerateFileSystemEntries([SynthTag.SafeIo]::ToExtendedPath($current))) {
                $path = Format-NormalizedPath $entry
                try {
                    $attributes = [SynthTag.SafeIo]::GetRawAttributes($path)
                    if (($attributes -band [uint32][IO.FileAttributes]::Directory) -ne 0) {
                        if (-not [IO.Path]::GetFileName($path).StartsWith('.')) { $queue.Enqueue($path) }
                    } elseif ($EXTS -contains ([IO.Path]::GetExtension($path).ToLowerInvariant())) {
                        if (Test-ImportPath $path) { $path }
                        else { $Issues.Add("已跳过文件链接 $path") }
                    }
                } catch {
                    $Issues.Add("无法读取 $path")
                    Write-AppLog -Level WARNING -Message 'Could not read import entry' -Data @{ path=$path; error=$_ }
                }
            }
        } catch {
            $Issues.Add("无法扫描目录 $current")
            Write-AppLog -Level WARNING -Message 'Could not scan import directory' -Data @{ path=$current; error=$_ }
        }
    }
}

function Add-Paths([string[]]$paths) {
    if ($script:Busy) { return }
    # 新文件追加到当前列表，处理结果只在用户主动清空时移除。
    $script:OpDone = $false
    $files = New-Object Collections.Generic.List[string]
    $issues = New-Object Collections.Generic.List[string]
    foreach ($p in $paths) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $norm = Format-NormalizedPath $p
        if ([SynthTag.SafeIo]::DirectoryExists($norm)) {
            foreach ($discovered in (Get-SupportedMediaFiles $norm $issues)) {
                $files.Add($discovered)
            }
        } elseif ([SynthTag.SafeIo]::Exists($norm)) {
            if ($EXTS -contains ([IO.Path]::GetExtension($norm).ToLowerInvariant())) {
                try {
                    if (Test-ImportPath $norm) { $files.Add($norm) }
                    else { $issues.Add("已跳过文件链接 $norm") }
                } catch { $issues.Add("无法读取 $norm") }
            }
        } else { $issues.Add("找不到或无法访问 $norm") }
    }
    $mappedRoots = @{}
    $importKeys = @{}
    foreach ($entry in $script:Items.Values) {
        $importKeys[(Get-ImportKey ([string]$entry.Tag) $mappedRoots)] = $true
    }
    $added = 0
    $newFiles = New-Object Collections.Generic.List[string]
    $hasRemoteOrMounted = $false
    $list.BeginUpdate()
    foreach ($f in $files) {
        $key = Get-NormalizedPathKey $f
        $importKey = Get-ImportKey $f $mappedRoots
        if (-not $importKeys.ContainsKey($importKey)) {
            $importKeys[$importKey] = $true
            $ext = [IO.Path]::GetExtension($f).ToLowerInvariant()
            $type = if ($VIDEO_EXTS -contains $ext) { '视频' } else { '图片' }
            $it = New-Object Windows.Forms.ListViewItem([IO.Path]::GetFileName($f))
            $null = $it.SubItems.Add($type)
            $null = $it.SubItems.Add($STATUS_TEXT.pending)
            $it.SubItems[2].Tag='pending'
            $null = $it.SubItems.Add([IO.Path]::GetDirectoryName($f))
            $it.Tag = $f
            $it.ToolTipText = $f
            $null = $list.Items.Add($it)
            $script:Items[$key] = $it
            $newFiles.Add($f)
            if (-not $hasRemoteOrMounted -and (Get-TargetStorageInfo $f).category -ne 'LocalDisk') {
                $hasRemoteOrMounted = $true
            }
            $added++
        }
    }
    $list.EndUpdate()
    Update-Counts
    # 加入后立即回读一次，期间自动暂停缩略图并发读取，避免挂载盘按需下载锁争用
    if ($newFiles.Count -gt 0) {
        Update-TagStatus ($newFiles.ToArray()) $issues.Count
        $lblStatus.Text = "已加入 $added 个 · " + $lblStatus.Text
        if ($hasRemoteOrMounted) {
            $lblStatus.Text += ' · 共享或挂载盘'
        }
    }
    else {
        if ($issues.Count) { Set-TaskState 'failed' } else { Set-TaskState 'idle' }
        $lblStatus.Text=if ($files.Count -gt 0) { '所选文件已在列表中，无需重复添加。' } else { '没有找到可添加的图片或视频文件。' }
    }
    if ($issues.Count) {
        Write-AppLog -Level WARNING -Message 'Import finished with unreadable or redirected paths' -Data @{ issues=@($issues.ToArray()) }
        $lblStatus.Text += " 有 $($issues.Count) 个路径未导入。"
        if (-not $NoUI) {
            $summary = "有 $($issues.Count) 个路径未导入。"
            $summary += [Environment]::NewLine + (($issues | Select-Object -First 8) -join [Environment]::NewLine)
            if ($issues.Count -gt 8) { $summary += [Environment]::NewLine + '完整路径可在设置中导出诊断日志。' }
            $null = [Windows.Forms.MessageBox]::Show($form,$summary,'导入提示','OK','Warning')
        }
    }
}

function Refresh-FileList {
    if ($script:Busy) { return }
    if (-not $list.PauseThumbnailLoading()) { $lblStatus.Text='缩略图读取尚未停止，请稍后重试。'; return }
    try { $list.ClearThumbnails(); Update-TagStatus (Get-AllFiles) }
    finally { $list.ResumeThumbnailLoading() }
}

function Set-TaskState([string]$State) {
    $caption,$accent,$color = switch ($State) {
        'check'   { '检查中';       'info';    [Drawing.Color]::FromArgb(29,78,216) }
        'running' { '处理中';       'info';    [Drawing.Color]::FromArgb(29,78,216) }
        'done'    { '全部完成';     'success'; [Drawing.Color]::FromArgb(4,120,87) }
        'warning' { '完成 · 有警告'; 'warning'; [Drawing.Color]::FromArgb(146,64,14) }
        'partial' { '部分失败';     'warning'; [Drawing.Color]::FromArgb(146,64,14) }
        'failed'  { '全部失败';     'error';   [Drawing.Color]::FromArgb(185,28,28) }
        default   { '等待操作';     'neutral'; [Drawing.Color]::FromArgb(71,85,105) }
    }
    $ui.TaskCard.AccentKind=$accent
    $ui.TaskState.PillBackColor=$color
    $ui.TaskState.PillBorderColor=$color
    $ui.TaskState.ForeColor=[Drawing.Color]::White
    $ui.TaskState.Text=$caption
    $ui.TaskState.Invalidate()
}

function Set-TaskResult([int]$Total,[int]$Failures,[int]$Warnings=0) {
    if ($Failures -ge $Total) { Set-TaskState 'failed' }
    elseif ($Failures) { Set-TaskState 'partial' }
    elseif ($Warnings) { Set-TaskState 'warning' }
    else { Set-TaskState 'done' }
}

function Get-CheckedFileStates([string[]]$Files) {
    $states = @{}
    Set-TaskState 'check'
    $lblStatus.Text = '正在读取标签并检查文件完整性。'
    $bar.Value = 0
    $bar.Maximum = [Math]::Max($Files.Count, 1)
    $ui.ProgressText.Text = "0 / $($Files.Count)"
    [Windows.Forms.Application]::DoEvents()
    $null = Get-Subjects -Files $Files -OnBatchComplete {
        param($batch, $subjects)
        $list.BeginUpdate()
        try {
            foreach ($file in $batch) {
                $key = Get-NormalizedPathKey $file
                $state = Get-FileState $subjects[$key]
                $states[$file] = $state
                Set-ItemStatus $file $state
            }
        } finally { $list.EndUpdate() }
        $bar.Value = [Math]::Min($bar.Value + $batch.Count, $bar.Maximum)
        [Windows.Forms.Application]::DoEvents()
    }
    return $states
}

function Update-TagStatus([string[]]$files,[int]$ImportIssues=0) {
    # 只读不改: 标出 已打标签 / 未打标签 / 重复 / 文件检查异常
    if ($script:Busy -or $files.Count -eq 0) { return }
    $wasThumbPaused = $list.IsThumbnailLoadingPaused
    $pausedByUs = $false
    if (-not $wasThumbPaused) {
        $pausedByUs = $list.PauseThumbnailLoading()
        if (-not $pausedByUs) { Set-TaskState 'failed'; $lblStatus.Text='缩略图读取尚未停止，请稍后重试。'; return }
    }
    $script:Busy = $true; Set-Buttons $false
    try {
        $states = Get-CheckedFileStates $files
    } catch {
        Write-AppLog -Level ERROR -Message 'Tag status check failed' -Data $_
        Set-TaskState 'failed'
        $lblStatus.Text = "标签状态检查失败。$($_.Exception.Message)"
        return
    } finally {
        $script:Busy = $false; Set-Buttons $true
        if ($pausedByUs -and -not $wasThumbPaused) { $list.ResumeThumbnailLoading() }
    }
    Update-Counts
    $failures=@($states.Values | Where-Object { $_ -eq 'unreadable' }).Count
    Set-TaskResult ($files.Count + $ImportIssues) ($failures + $ImportIssues)
    $lblStatus.Text = "已检查 $($files.Count) 个 · 读取异常 $failures · 列表共 $($list.Items.Count) 个"
}

function Set-ItemStatus([string]$file, [string]$state) {
    $key=Get-NormalizedPathKey $file
    $it=$script:Items[$key]
    if (-not $it) { return }
    $it.SubItems[2].Tag=$state
    if ($state -ne 'warning') { $script:FileOutcomes[$key]=$state }
    $text=$STATUS_TEXT[$state]
    if ($state -eq 'warning') {
        $text=switch ($script:FileOutcomes[$key]) { 'removed' { '已移除 · 有警告' } 'fixed_duplicate' { '已去重 · 有警告' } default { '已添加 · 有警告' } }
    }
    $it.SubItems[2].Text=$text
    $it.Font=$script:FontNormal
    $reason=$script:LastFileErrors[$key]
    if (-not $reason) { $reason=$script:LastFileWarnings[$key] }
    $it.ToolTipText=$file+$(if ($reason) { "`n"+$reason } else { '' })
    if ($it.Selected) { Update-FileDetails }
}

function Get-ItemState($it) {
    if ($it -and $it.SubItems.Count -gt 2 -and $it.SubItems[2].Tag) { return [string]$it.SubItems[2].Tag }
    return 'pending'
}

function Get-LogicalState($it) {
    $state=Get-ItemState $it
    if ($state -eq 'warning' -and $it -and $script:FileOutcomes.ContainsKey((Get-NormalizedPathKey ([string]$it.Tag)))) {
        return $script:FileOutcomes[(Get-NormalizedPathKey ([string]$it.Tag))]
    }
    return $state
}

function Get-FriendlyFileDetail($item,[string]$reason) {
    $state=Get-ItemState $item
    $logical=Get-LogicalState $item
    if ($state -in @('unreadable','failed')) {
        if ($reason -match '源文件已被其他程序或同事修改') {
            $text="处理期间文件被改动。本次未写入，请检查当前文件后重试。"
        } elseif ($reason -match '本机原图备份未能完成|备份 SHA-256') {
            $text="本机原图备份失败，本次未写入。请检查本机磁盘空间和备份目录权限。"
        } elseif ($reason -match '无法确认.*独占|不支持.*独占') {
            $text="此存储位置未能确认独占访问，本次未写入。请联系维护人员检查共享盘或网盘驱动。"
        } elseif ($reason -match '\bFile (?:is )?empty\b|0 bytes|空文件|文件为空|没有内容') {
            $text="文件没有内容（0 字节），本次已跳过。`r`n请重新复制或导出这张图片；若在网盘/共享盘，也可从网盘历史版本或设置中的自动备份目录找回原图。"
        } elseif ($reason -match '尚未同步到本地|离线状态|Win32=(?:389|4350)|offline|cloud') {
            $text="网盘文件尚未同步到本地，暂时无法读取。`r`n请先在网盘客户端将该文件夹下载到本地，再重试。"
        } elseif ($reason -match 'truncat|corrupt|checksum|CRC|截断|损坏|完整性') {
            $text="文件内容可能不完整，本次未完成。`r`n请保留原文件，重新复制一份后再试。"
        } elseif ($reason -match 'sharing violation|being used|占用|另一.*进程|Win32=3[23]\b') {
            $text="文件正被其他程序或同步进程使用，本次未完成。`r`n请等同步结束，关闭占用该文件的图片编辑器或预览窗口，再重试。"
        } elseif ($reason -match 'access.*denied|permission|read.only|拒绝访问|权限|只读|Win32=5\b') {
            $text="权限不足，无法直接修改这个文件。`r`n请检查文件的只读属性和共享目录的写入权限。"
        } elseif ($reason -match '找不到文件|不可达|File not found|Win32=[23]\b') {
            $text="找不到该文件或所在挂载/共享目录当前不可达。`r`n请确认挂载盘或共享连接正常后再按 F5 刷新。"
        } elseif ($reason -match 'network|connection|timed? ?out|网络|断开|超时|连接|Win32=(?:53|59|64|121)\b') {
            $text="文件读取超时，或所在网络/挂载位置连接不稳定。`r`n请确认挂载盘或共享连接正常，并能打开该文件。"
        } elseif ($state -eq 'unreadable' -and $reason -match 'Non-standard IFD|Entries in IFD|out of sequence|Missing required JPEG|Odd offset for|not allowed in JPEG|Multiple IPTC|元数据') {
            $text="图片附带信息不规范，本次已跳过打标签。`r`n可用图片编辑软件另存一份副本后再试。"
        } else {
            $text="这个文件暂时无法完成检查或处理。`r`n请确认文件能正常打开；仍有问题可在设置中导出诊断包。"
        }
    } elseif ($state -eq 'warning') {
        $action=switch ($logical) { 'removed' { '标签已移除' } 'fixed_duplicate' { '重复标签已整理' } default { '标签已添加' } }
        $text=$action+"，但处理过程中有提醒。`r`n如需排查，请在设置中导出诊断包。"
        if ($reason -match '清理|未能删除|cleanup|delete.*backup') { $text=$action+'，但备份副本未能清理，请先保留副本。' }
    } else {
        $text = switch ($state) {
            'added' { '标签已添加，并通过写入后检查。' }
            'fixed_duplicate' { '重复标签已整理，并通过写入后检查。' }
            'removed' { '标签已移除，并通过写入后检查。' }
            'duplicate' { '标签有重复，点击“开始添加标签”即可整理。' }
            { $_ -in @('tagged','skipped') } { '这个文件已有标签，无需重复添加。' }
            'untagged' { '这个文件还没有标签，可以点击“开始添加标签”。' }
            'pending' { '正在检查这个文件的标签，请稍候。' }
            default { '请在设置中导出诊断包，交给维护人员排查。' }
        }
    }
    if ($reason -match '已自动将源文件恢复为处理前的完整原图|已通过同一个独占句柄恢复原图') {
        $text += "`r`n已自动回滚保护：源文件已恢复为处理前的完整原图，未受损。"
    }
    if ($reason -match '(?:恢复副本（请勿删除）|本机恢复副本和记录（请保留）)：([^\r\n]+)') {
        if ($reason -match '已自动将源文件恢复为处理前的完整原图|已通过同一个独占句柄恢复原图') {
            $text="本次写入未完成，源文件已自动恢复为完整原图。同时保留了本地备份供核对：`r`n恢复副本："+$Matches[1]
        } else {
            $text="本次处理未完成，已保留恢复副本。请先联系维护人员核对，不要删除副本或重复处理。`r`n恢复副本："+$Matches[1]
        }
    }
    return $text
}

function Update-FileDetails {
    if ($list.SelectedItems.Count -eq 0) {
        if ($ui.DetailCard) { $ui.DetailCard.AccentKind='neutral' }
        $ui.DetailTitle.ForeColor=[Drawing.Color]::FromArgb(15,23,42)
        $ui.DetailTitle.Text='文件详情'
        $ui.DetailBody.Text=if ($list.Items.Count) { '选中列表中的任意一行，即可查看完整路径、标签状态与处理建议。' } else { '添加文件后，选中一行即可查看完整路径、标签状态与处理结果。' }
        $ui.CopyDetails.Enabled=$false
        return
    }
    if ($list.SelectedItems.Count -gt 1) {
        if ($ui.DetailCard) { $ui.DetailCard.AccentKind='info' }
        $ui.DetailTitle.ForeColor=[Drawing.Color]::FromArgb(29,78,216)
        $ui.DetailTitle.Text="已选中 $($list.SelectedItems.Count) 个文件"
        $ui.DetailBody.Text='选择单个文件查看详细处理结果；按 Delete 可从列表移出选中项，右键可批量复制完整路径。'
        $ui.CopyDetails.Enabled=$false
        return
    }
    $item=$list.SelectedItems[0]; $key=Get-NormalizedPathKey ([string]$item.Tag)
    $state=Get-ItemState $item
    if ($ui.DetailCard) {
        $ui.DetailCard.AccentKind = switch ($state) {
            { $_ -in @('failed','unreadable') } { 'error' }
            { $_ -in @('warning','duplicate') } { 'warning' }
            { $_ -in @('added','fixed_duplicate','tagged','skipped','removed') } { 'success' }
            default { 'info' }
        }
    }
    $ui.DetailTitle.ForeColor = switch ($state) {
        { $_ -in @('failed','unreadable') } { [Drawing.Color]::FromArgb(185,28,28) }
        { $_ -in @('warning','duplicate') } { [Drawing.Color]::FromArgb(180,83,9) }
        default { [Drawing.Color]::FromArgb(15,23,42) }
    }
    $reason=$script:LastFileErrors[$key]
    if (-not $reason -and $state -in @('unreadable','failed','warning')) { $reason=$script:LastFileWarnings[$key] }
    $ui.DetailTitle.Text=$item.Text+'  ·  '+$item.SubItems[2].Text
    $explanation=Get-FriendlyFileDetail $item $reason
    if ($list.GetThumbnailState([string]$item.Tag) -eq 'failed') {
        $explanation += "`r`n预览暂时无法显示。"
    }
    $ui.DetailBody.Text=$explanation+"`r`n文件位置："+[string]$item.Tag
    $ui.CopyDetails.Enabled=$true
}

function Update-Counts {
    $total=$list.Items.Count; $todo=0; $tagged=0; $bad=0
    foreach ($it in $list.Items) {
        $state=Get-ItemState $it
        if ($state -in @('duplicate','unreadable','failed','warning')) { $bad++ }
        switch (Get-LogicalState $it) {
            'untagged' { $todo++ } 'duplicate' { $todo++ } 'pending' { $todo++ } 'removed' { $todo++ }
            'tagged' { $tagged++ } 'added' { $tagged++ } 'fixed_duplicate' { $tagged++ } 'skipped' { $tagged++ }
        }
    }
    $btnAdd.Text=if ($todo) { "开始添加标签 · $todo" } else { '开始添加标签' }
    $ui.TotalCount.Text="全部  $total"; $ui.PendingCount.Text="待添加  $todo"
    $ui.TaggedCount.Text="已有标签  $tagged"; $ui.IssueCount.Text="需关注  $bad"
    $ui.EmptyPanel.Visible=($total -eq 0)
    $list.Visible=($total -gt 0)
    if ($total -eq 0) { $ui.EmptyPanel.BringToFront() }
    $script:CountSummary="共 $total 个 — 待打标签 $todo，已有标签 $tagged"+$(if ($bad) { "，异常 $bad" } else { '' })
    Set-Buttons (-not $script:Busy)
    Update-FileDetails
}

$list.Add_SelectedIndexChanged({ Update-FileDetails })
$ui.CopyDetails.Add_Click({
    if ($list.SelectedItems.Count -eq 1) {
        [Windows.Forms.Clipboard]::SetText($ui.DetailTitle.Text+"`r`n"+$ui.DetailBody.Text)
        $form.Tag.ToolTip.Show('已复制详情',$ui.CopyDetails,0,-23,1300)
    }
})
$bar.Add_ValueChanged({ $ui.ProgressText.Text=if ($script:Busy) { "$($bar.Value) / $($bar.Maximum)" } else { '' } })

function Add-FromClipboard {
    # 支持两种粘贴: 1) 在资源管理器里 Ctrl+C 复制的文件/文件夹  2) 纯文本路径(可多行)
    if ($script:Busy) { return }
    $paths = @()
    try {
        if ([Windows.Forms.Clipboard]::ContainsFileDropList()) {
            $paths = @([Windows.Forms.Clipboard]::GetFileDropList())
        } elseif ([Windows.Forms.Clipboard]::ContainsText()) {
            $paths = @([Windows.Forms.Clipboard]::GetText() -split "`r?`n" |
                       ForEach-Object { $_.Trim().Trim('"') } |
                       Where-Object { $_ -and ([SynthTag.SafeIo]::Exists($_) -or [SynthTag.SafeIo]::DirectoryExists($_)) })
        }
    } catch { }
    if ($paths.Count -gt 0) { Add-Paths $paths }
    else { $lblStatus.Text = '剪贴板里没有可用的文件或文件夹路径。' }
}

function Remove-Selected {
    if ($script:Busy -or $list.SelectedItems.Count -eq 0) { return }
    $n = $list.SelectedItems.Count
    $list.BeginUpdate()
    foreach ($it in @($list.SelectedItems)) {
        $k = Get-NormalizedPathKey ([string]$it.Tag)
        $script:Items.Remove($k); $script:FileOutcomes.Remove($k)
        $list.Items.Remove($it)
    }
    $list.EndUpdate()
    Update-Counts
    $lblStatus.Text = "已从列表移除 $n 个（文件本身未改动）。$script:CountSummary"
}

# ---------------- 拖拽 ----------------
$dragEnter = { param($s,$e) if (-not $script:Busy -and $e.Data.GetDataPresent([Windows.Forms.DataFormats]::FileDrop)) { $e.Effect = 'Copy' } else { $e.Effect='None' } }
$dragDrop  = { param($s,$e) Add-Paths ($e.Data.GetData([Windows.Forms.DataFormats]::FileDrop)) }
$form.Add_DragEnter($dragEnter); $form.Add_DragDrop($dragDrop)
$list.Add_DragEnter($dragEnter); $list.Add_DragDrop($dragDrop)
$ui.EmptyPanel.Add_DragEnter($dragEnter); $ui.EmptyPanel.Add_DragDrop($dragDrop)
$ui.EmptyText.Add_DragEnter($dragEnter); $ui.EmptyText.Add_DragDrop($dragDrop)
$form.KeyPreview=$true
$form.Add_KeyDown({
    param($sender,$eventArgs)
    if ($eventArgs.Control -and $eventArgs.KeyCode -eq 'V') { Add-FromClipboard; $eventArgs.Handled=$true; $eventArgs.SuppressKeyPress=$true }
    elseif ($eventArgs.KeyCode -eq 'F5') { Refresh-FileList; $eventArgs.Handled=$true; $eventArgs.SuppressKeyPress=$true }
})

# ---------------- 键盘快捷键 ----------------
$list.Add_KeyDown({
    param($s,$e)
    if ($e.KeyCode -eq 'Delete' -or $e.KeyCode -eq 'Back') {
        Remove-Selected
        $e.Handled = $true; $e.SuppressKeyPress = $true    # 屏蔽退格键的系统提示音
    } elseif ($e.Control -and $e.KeyCode -eq 'A') {
        foreach ($it in $list.Items) { $it.Selected = $true }
        $e.Handled = $true; $e.SuppressKeyPress = $true
    } elseif ($e.Control -and $e.KeyCode -eq 'V') {
        Add-FromClipboard
        $e.Handled = $true; $e.SuppressKeyPress = $true
    } elseif ($e.KeyCode -eq 'F5') {
        Refresh-FileList
        $e.Handled = $true; $e.SuppressKeyPress = $true
    }
})

# 双击打开所在文件夹并选中该文件
function Open-InExplorer($it) {
    if ($it) { Start-Process explorer.exe -ArgumentList "/select,`"$($it.Tag)`"" }
}
$list.Add_DoubleClick({ Open-InExplorer $list.FocusedItem })

# ---------------- 右键菜单 ----------------
$miOpenFolder.Add_Click({ Open-InExplorer $list.FocusedItem })
$miCopyPath.Add_Click({
    if ($list.SelectedItems.Count -gt 0) {
        $txt = (@($list.SelectedItems | ForEach-Object { $_.Tag }) -join "`r`n")
        [Windows.Forms.Clipboard]::SetText($txt)
        $lblStatus.Text = "已复制 $($list.SelectedItems.Count) 个路径到剪贴板。"
    }
})
$miRemoveSel.Add_Click({ Remove-Selected })
$miKeepSel.Add_Click({
    if ($script:Busy -or $list.SelectedItems.Count -eq 0) { return }
    $keep = @{}
    foreach ($it in $list.SelectedItems) { $keep[(Get-NormalizedPathKey ([string]$it.Tag))] = $true }
    $list.BeginUpdate()
    foreach ($it in @($list.Items)) {
        $k = Get-NormalizedPathKey ([string]$it.Tag)
        if (-not $keep.ContainsKey($k)) {
            $script:Items.Remove($k); $script:FileOutcomes.Remove($k)
            $list.Items.Remove($it)
        }
    }
    $list.EndUpdate()
    Update-Counts
    $lblStatus.Text = "已保留选中的 $($list.Items.Count) 个。$script:CountSummary"
})
$miPaste.Add_Click({ Add-FromClipboard })
$miSelectAll.Add_Click({ foreach ($it in $list.Items) { $it.Selected = $true } })
$menu.Add_Opening({
    $has = $list.SelectedItems.Count -gt 0
    $miOpenFolder.Enabled = $has; $miCopyPath.Enabled = $has
    $miRemoveSel.Enabled = $has -and (-not $script:Busy)
    $miKeepSel.Enabled = $has -and (-not $script:Busy)
    $miPaste.Enabled = -not $script:Busy
    $miSelectAll.Enabled = $list.Items.Count -gt 0
})

# ---------------- 点列头排序 ----------------
$script:SortCol = -1
$script:SortAsc = $true
$list.Add_ColumnClick({
    param($s,$e)
    if ($script:Busy) { return }
    if ($script:SortCol -eq $e.Column) { $script:SortAsc = -not $script:SortAsc }
    else { $script:SortCol = $e.Column; $script:SortAsc = $true }
    $col = $e.Column; $asc = $script:SortAsc
    $list.SortColumn=$col; $list.SortAscending=$asc
    $rows = @($list.Items) | Sort-Object -Property @{Expression={ $_.SubItems[$col].Text }} -Descending:(-not $asc)
    $list.BeginUpdate()
    $list.Items.Clear()
    foreach ($r in $rows) { $null = $list.Items.Add($r) }
    $list.EndUpdate(); $list.Invalidate(); Update-FileDetails
})

# ---------------- 文件夹选择与输出映射 ----------------
function Select-FolderDialog([string]$Title) {
    $dlg = New-Object Windows.Forms.OpenFileDialog
    try {
        $dlg.Title = $Title
        $dlg.ValidateNames = $false
        $dlg.CheckFileExists = $false
        $dlg.CheckPathExists = $true
        $dlg.FileName = '选择此文件夹'
        $dlg.Filter = '文件夹|*.__folder__'
        if ($dlg.ShowDialog() -ne 'OK') { return '' }
        $p = Format-NormalizedPath $dlg.FileName
        if ([SynthTag.SafeIo]::DirectoryExists($p)) { return $p }
        $dir = [IO.Path]::GetDirectoryName($p)
        if ($dir -and [SynthTag.SafeIo]::DirectoryExists($dir)) { return (Format-NormalizedPath $dir) }
        return ''
    } finally { $dlg.Dispose() }
}

# ---------------- 按钮：加文件 ----------------
$btnFiles.Add_Click({
    $dlg = New-Object Windows.Forms.OpenFileDialog
    try {
        $dlg.Multiselect = $true
        $pat = ($EXTS | ForEach-Object { "*$_" }) -join ';'
        $dlg.Filter = "图片/视频 ($pat)|$pat|所有文件 (*.*)|*.*"
        if ($dlg.ShowDialog() -eq 'OK') { Add-Paths $dlg.FileNames }
    } finally { $dlg.Dispose() }
})
$btnFolder.Add_Click({
    $selected = Select-FolderDialog '进入目标文件夹后点「打开」即可（可在地址栏或文件名框直接粘贴路径）'
    if ($selected) { Add-Paths @($selected) }
})
$btnPaste.Add_Click({ Add-FromClipboard })
$btnClear.Add_Click({
    if (-not $script:Busy) {
        $list.ClearThumbnails()
        $list.Items.Clear()
        $script:Items = @{}; $script:FileOutcomes = @{}
        Update-Counts
        $lblStatus.Text = '列表已清空。'
        Set-TaskState 'idle'
    }
})

# ---------------- 核心操作 ----------------
function Set-Buttons([bool]$enabled) {
    foreach ($button in @($btnFiles,$btnFolder,$btnPaste,$chkBackup,$btnSettings)) { $button.Enabled=$enabled }
    $hasFiles=$list.Items.Count -gt 0
    $hasProblems=@($list.Items | Where-Object { (Get-ItemState $_) -in $PROBLEM }).Count -gt 0
    $btnClear.Enabled=$enabled -and $hasFiles
    $btnAdd.Enabled=$enabled -and $hasFiles
    $btnScan.Enabled=$enabled -and $hasFiles; $btnRemove.Enabled=$enabled -and $hasFiles
    $btnExport.Enabled=$enabled -and $hasProblems
    $bar.Visible=-not $enabled
    $ui.ProgressText.Visible=-not $enabled
    if ($enabled) { $ui.ProgressText.Text='' }
}

function Get-AllFiles { @($list.Items | ForEach-Object { [string]$_.Tag }) }

function Invoke-Chunked([string[]]$files, [string]$mode, [string]$successState, [ref]$counts) {
    $wasPaused = $list.IsThumbnailLoadingPaused
    if (-not $wasPaused -and -not $list.PauseThumbnailLoading()) { throw '缩略图读取尚未停止，请稍后重试。' }
    try {
        foreach ($f in $files) {
            $key = Get-NormalizedPathKey $f
            $lblStatus.Text = '正在处理：' + [IO.Path]::GetFileName($f)
            [Windows.Forms.Application]::DoEvents()
            $result = Set-SafeFileTag -File $f -Mode $mode -KeepBackup $chkBackup.Checked
            $state = if (-not $result.Success) { 'failed' } elseif ($result.Skipped) {
                if ($mode -eq 'remove') { 'untagged' } else { 'skipped' }
            } else { $successState }
            if ($result.Success -and $result.Warning) {
                $script:FileOutcomes[$key] = $state
                $counts.Value[$state] = 1 + $(if ($counts.Value.ContainsKey($state)) { $counts.Value[$state] } else { 0 })
                $state = 'warning'
                $script:LastFileErrors[$key] = $result.Warning
            }
            $counts.Value[$state] = 1 + $(if ($counts.Value.ContainsKey($state)) { $counts.Value[$state] } else { 0 })
            Set-ItemStatus $f $state
            $bar.Value = [Math]::Min($bar.Value + 1, $bar.Maximum)
        }
    } finally {
        if (-not $script:Busy -and -not $wasPaused) { $list.ResumeThumbnailLoading() }
    }
}

function Run-Action([string]$action) {
    if ($script:Busy) { return }
    $files = Get-AllFiles
    if ($files.Count -eq 0) {
        [Windows.Forms.MessageBox]::Show('请先拖入或添加文件/文件夹。','提示','OK','Information') | Out-Null
        return
    }

    if ($action -eq 'add' -and -not $NoUI) {
        $r = [Windows.Forms.MessageBox]::Show(
            "将重新检查 $($files.Count) 个文件，只为需要的文件添加标签。处理结果直接写回原路径。是否继续？",
            '确认','OKCancel','Question')
        if ($r -ne 'OK') { return }
    }
    if ($action -eq 'remove' -and -not $NoUI) {
        $r = [Windows.Forms.MessageBox]::Show(
            "将从 $($files.Count) 个文件移除标签 $TAG。是否继续？",'确认','OKCancel','Question')
        if ($r -ne 'OK') { return }
    }

    if (-not $list.PauseThumbnailLoading()) {
        Write-AppLog -Level ERROR -Message 'Could not stop thumbnail reader before batch'
        Set-TaskState 'failed'
        $lblStatus.Text='缩略图读取尚未停止，请稍后重试。'
        return
    }
    Write-AppLog -Level INFO -Message 'Batch started' -Data @{ action=$action; count=$files.Count; backup=$chkBackup.Checked }
    $script:Busy = $true; Set-Buttons $false
    $batchError = $null

    try {
        if ($action -eq 'scan') { $list.ClearThumbnails() }
        $states = Get-CheckedFileStates $files
        if ($action -ne 'scan') {
            Set-TaskState 'running'
            $bar.Value = 0
            $lblStatus.Text = '检查完成，正在处理标签…'
        }

        if ($action -eq 'scan') {
            $c = @{ tagged=0; untagged=0; duplicate=0; unreadable=0 }
            foreach ($f in $files) { $c[$states[$f]]++ }
            $bar.Value = $bar.Maximum
            $lblStatus.Text = "检查 $($files.Count) 个 · 已有标签 $($c.tagged) · 待添加 $($c.untagged) · 重复 $($c.duplicate) · 读取异常 $($c.unreadable)"
        }
        elseif ($action -eq 'add') {
            $counts = @{}
            $bad = @($files | Where-Object { $states[$_] -eq 'unreadable' })
            foreach ($f in $bad) { Set-ItemStatus $f 'failed'; $bar.Value++ }
            $counts['failed'] = $bad.Count

            $refC = [ref]$counts
            $skipped = @($files | Where-Object { $states[$_] -eq 'tagged' })
            foreach ($f in $skipped) { Set-ItemStatus $f 'skipped'; $bar.Value++ }
            $counts['skipped'] = $skipped.Count

            $todo = @($files | Where-Object { $states[$_] -eq 'untagged' })
            $dups = @($files | Where-Object { $states[$_] -eq 'duplicate' })
            if ($todo.Count) {
                Invoke-Chunked $todo 'add' 'added' $refC
            }
            if ($dups.Count) {
                Invoke-Chunked $dups 'normalize' 'fixed_duplicate' $refC
            }
            $bar.Value = $bar.Maximum
            $nAdd  = $(if ($counts.ContainsKey('added')) { $counts['added'] } else { 0 })
            $nFix  = $(if ($counts.ContainsKey('fixed_duplicate')) { $counts['fixed_duplicate'] } else { 0 })
            $nSkip = $(if ($counts.ContainsKey('skipped')) { $counts['skipped'] } else { 0 })
            $nFail = $(if ($counts.ContainsKey('failed')) { $counts['failed'] } else { 0 })
            $lblStatus.Text = "添加 $nAdd 个 · 去重 $nFix 个 · 已有标签 $nSkip 个 · 失败 $nFail 个"
        }
        elseif ($action -eq 'remove') {
            $counts = @{}
            $skipped = @($files | Where-Object { $states[$_] -eq 'untagged' })
            foreach ($f in $skipped) { Set-ItemStatus $f 'untagged'; $bar.Value++ }
            $counts['skipped'] = $skipped.Count
            $bad = @($files | Where-Object { $states[$_] -eq 'unreadable' })
            foreach ($f in $bad) { Set-ItemStatus $f 'failed'; $bar.Value++ }
            $counts['failed'] = $bad.Count

            $todo = @($files | Where-Object { $states[$_] -in @('tagged','duplicate') })
            $refC = [ref]$counts
            if ($todo.Count) {
                Invoke-Chunked $todo 'remove' 'removed' $refC
            }
            $bar.Value = $bar.Maximum
            $nRem  = $(if ($counts.ContainsKey('removed')) { $counts['removed'] } else { 0 })
            $nFail = $(if ($counts.ContainsKey('failed')) { $counts['failed'] } else { 0 })
            $withoutTag = $counts['skipped'] + $counts['untagged']
            $lblStatus.Text = "移除 $nRem 个 · 本无标签 $withoutTag 个 · 失败 $nFail 个"
        }
    } catch {
        $batchError = "处理出错(行 $($_.InvocationInfo.ScriptLineNumber)): $($_.Exception.Message)"
        Write-AppLog -Level ERROR -Message 'Batch exception' -Data $_
        foreach ($f in $files) {
            $k = Get-NormalizedPathKey $f
            if ((Get-ItemState $script:Items[$k]) -in @('pending','untagged','duplicate','tagged')) {
                $script:LastFileErrors[$k] = $batchError; Set-ItemStatus $f 'failed'
            }
        }
        $lblStatus.Text = $batchError
    } finally {
        $warnings = @($list.Items | Where-Object { (Get-ItemState $_) -eq 'warning' }).Count
        $failures = @($list.Items | Where-Object { (Get-ItemState $_) -in @('failed','unreadable') }).Count
        if ($warnings) { $lblStatus.Text += " · 警告 $warnings 个" }
        if ($batchError -and -not $failures) { Set-TaskState 'warning' }
        else { Set-TaskResult $files.Count $failures $warnings }
        Write-AppLog -Level $(if ($failures) { 'ERROR' } elseif ($warnings) { 'WARNING' } else { 'INFO' }) -Message 'Batch finished' -Data @{ action=$action; summary=$lblStatus.Text; failures=$failures; warnings=$warnings }
        $script:Busy = $false; Set-Buttons $true
        $list.ResumeThumbnailLoading()
        Update-Counts
        if ($batchError -and -not $NoUI) {
            [Windows.Forms.MessageBox]::Show($form,$batchError,'出错','OK','Error') | Out-Null
        } elseif (($failures -or $warnings) -and -not $NoUI) {
            [Windows.Forms.MessageBox]::Show("失败/读取异常 $failures 个，警告 $warnings 个。`n选中异常行查看原因；可导出问题清单，或在设置中打包诊断日志。`n如提示恢复副本，请保留该目录。",'处理存在异常','OK','Warning') | Out-Null
        }
        if (-not $script:RuntimeLogHealthy) { $lblStatus.Text += ' 日志无法写入，请查看设置。' }
        $script:OpDone = $true   # 保留结果，后续添加继续追加
    }
}

$btnAdd.Add_Click({ Run-Action 'add' })
$btnScan.Add_Click({ Run-Action 'scan' })
$btnRemove.Add_Click({ Run-Action 'remove' })

# ---------------- 导出问题清单 ----------------
$btnExport.Add_Click({
    $rows = @($list.Items | Where-Object { (Get-ItemState $_) -in $PROBLEM })
    if ($rows.Count -eq 0) {
        [Windows.Forms.MessageBox]::Show('当前没有未打标签/重复/失败的文件。','提示','OK','Information') | Out-Null
        return
    }
    $dlg = New-Object Windows.Forms.SaveFileDialog
    try {
        $dlg.FileName = '问题文件清单.csv'
        $dlg.Filter = 'CSV 文件 (*.csv)|*.csv'
        if ($dlg.ShowDialog() -eq 'OK') {
            try {
                $records = @($rows | ForEach-Object {
                    $k = Get-NormalizedPathKey ([string]$_.Tag)
                    [pscustomobject]@{ '文件路径'=[string]$_.Tag; '状态'=$_.SubItems[2].Text; '原因'=$script:LastFileErrors[$k] }
                })
                $records | Export-Csv -LiteralPath $dlg.FileName -NoTypeInformation -Encoding UTF8
                Write-AppLog -Level INFO -Message 'Problem list exported' -Data @{ count=$rows.Count }
            } catch {
                Write-AppLog -Level ERROR -Message 'Problem list export failed' -Data $_
                [Windows.Forms.MessageBox]::Show($_.Exception.Message,'导出失败','OK','Error') | Out-Null
                return
            }
            $lblStatus.Text = "已导出 $($rows.Count) 条到 $($dlg.FileName)"
        }
    } finally { $dlg.Dispose() }
})

# ---------------- 在线更新 ----------------
$script:UpdateJob = $null
$script:UpdateOffer = $null
$script:DownloadedUpdate = ''
$script:UpdateStatus = ''
$script:UpdateView = $null
$script:SettingsDialog = $null
$script:StartupUpdateNoticePending = $false
$script:LauncherPath = $env:SYNTHTAG_LAUNCHER_PATH
[Environment]::SetEnvironmentVariable('SYNTHTAG_LAUNCHER_PATH', $null)
$updateTimer = New-Object Windows.Forms.Timer
$updateTimer.Interval = 200

function Update-VersionControls {
    $view = $script:UpdateView
    if (-not $view -or $view.Form.IsDisposed) { return }
    $view.VersionLabel.Text = if ($script:UpdateOffer) {
        "当前版本 v$AppVersion   ·   新版本 v$($script:UpdateOffer.Version)"
    } else { "当前版本 v$AppVersion" }
    $view.Status.Text = $script:UpdateStatus
    if ($script:UpdateJob) {
        $view.PrimaryAction.Text = if ($script:UpdateJob.Action -eq 'Download') { '正在下载…' } else { '正在检查…' }
    } elseif ($script:DownloadedUpdate) {
        $view.PrimaryAction.Text = if ($script:LauncherPath) { '重启并安装' } else { '打开新版' }
    } elseif ($script:UpdateOffer) {
        $view.PrimaryAction.Text = '下载新版'
    } else {
        $view.PrimaryAction.Text = '检查更新'
    }
    $view.PrimaryAction.Enabled = -not $script:UpdateJob
    $view.CloseButton.Text = if ($script:UpdateOffer) { '稍后' } else { '关闭' }
    $view.Progress.Visible = [bool]$script:UpdateJob
    $view.Progress.MarqueeAnimationSpeed = if ($script:UpdateJob) { 30 } else { 0 }
    $view.RestartNote.Visible = [bool]($script:DownloadedUpdate -and $script:LauncherPath -and $list.Items.Count)
}

function Start-UpdateRequest([ValidateSet('Check','Download')][string]$Action, [switch]$NotifyOnUpdate) {
    if ($script:UpdateJob) { return }
    $pipeline = [PowerShell]::Create()
    try {
        $module = Join-Path $ScriptDir 'updater.ps1'
        if ($Action -eq 'Check') {
            $script:UpdateStatus = '正在检查更新…'
            $null = $pipeline.AddScript('$ErrorActionPreference = "Stop"; . $args[0]; Get-SynthTagUpdate -CurrentVersion $args[1]').AddArgument($module).AddArgument($AppVersion)
        } else {
            $script:UpdateStatus = '正在下载并校验新版…'
            $destination = Join-Path (Get-SynthTagAppRoot) 'Updates'
            $null = $pipeline.AddScript('$ErrorActionPreference = "Stop"; . $args[0]; Save-SynthTagUpdate -Update $args[1] -DestinationDirectory $args[2]').AddArgument($module).AddArgument($script:UpdateOffer).AddArgument($destination)
        }
        $script:UpdateJob = @{
            Pipeline = $pipeline
            Pending = $pipeline.BeginInvoke()
            Action = $Action
            NotifyOnUpdate = $NotifyOnUpdate.IsPresent
        }
        $updateTimer.Start()
    } catch {
        $pipeline.Dispose()
        $script:UpdateStatus = if ($Action -eq 'Download') { '无法开始下载，请重试。' } else { '无法开始检查更新，请重试。' }
        Write-AppLog -Level WARNING -Message 'Could not start update task' -Data $_
    }
    Update-VersionControls
}

function Complete-UpdateRequest($job) {
    $script:UpdateJob = $null
    try {
        $result = $job.Pipeline.EndInvoke($job.Pending)
        if ($job.Pipeline.HadErrors -or $result.Count -ne 1) { throw '更新服务返回了无效的结果。' }
        if ($job.Action -eq 'Download') {
            $script:DownloadedUpdate = [string]$result[0]
            $script:UpdateStatus = if ($script:LauncherPath) { '下载完成并通过校验。点击「重启并安装」完成更新。' }
                else { "新版已通过校验。$([IO.Path]::GetFileName($script:DownloadedUpdate))" }
        } else {
            $offer = $result[0]
            switch ($offer.Status) {
                'Available' {
                    if (-not $script:UpdateOffer -or $script:UpdateOffer.Version -ne $offer.Version -or
                        $script:UpdateOffer.Sha256 -ne $offer.Sha256) {
                        $script:DownloadedUpdate = ''
                    }
                    $script:UpdateOffer = $offer
                    $script:UpdateStatus = if ($script:DownloadedUpdate) { '新版已下载并通过校验。' } else { '发现新版本，可以下载更新。' }
                    if ($job.NotifyOnUpdate -and -not $script:UpdateView) { $script:StartupUpdateNoticePending = $true }
                }
                'Current' {
                    $script:UpdateOffer = $null
                    $script:DownloadedUpdate = ''
                    $script:UpdateStatus = "当前已是最新版本 v$AppVersion。"
                }
                'NoRelease' {
                    $script:UpdateOffer = $null
                    $script:DownloadedUpdate = ''
                    $script:UpdateStatus = '更新渠道暂时没有已发布版本。'
                }
                default { throw '更新服务返回了未知的状态。' }
            }
        }
    } catch {
        if ($job.Action -eq 'Check') {
            $script:UpdateOffer = $null
            $script:DownloadedUpdate = ''
            $script:UpdateStatus = '检查更新失败。请确认网络连接后重试。'
        } else {
            $script:UpdateStatus = '下载或校验失败。请重新下载。'
        }
        Write-AppLog -Level WARNING -Message 'Online update task failed' -Data $_
    } finally {
        $job.Pipeline.Dispose()
        Update-VersionControls
    }
}

function Invoke-UpdateDialogAction([Windows.Forms.Form]$Window) {
    if ($script:UpdateJob) { return }
    if (-not $script:UpdateOffer) { Start-UpdateRequest 'Check'; return }
    if (-not $script:DownloadedUpdate) { Start-UpdateRequest 'Download'; return }
    if (-not [IO.File]::Exists($script:DownloadedUpdate)) {
        $script:DownloadedUpdate = ''
        $script:UpdateStatus = '已下载的文件找不到，请重新下载。'
        Update-VersionControls
        return
    }
    if ($script:LauncherPath) {
        if ($script:Busy) {
            $script:UpdateStatus = '文件处理中，请在处理完成后重启并安装。'
            Update-VersionControls
            return
        }
        try {
            $installArgs = @{
                Executable = $script:LauncherPath
                DownloadedPackage = $script:DownloadedUpdate
                CurrentVersion = $AppVersion
                Update = $script:UpdateOffer
            }
            Start-SynthTagUpdateInstaller @installArgs
            $Window.DialogResult = 'OK'
        } catch {
            $script:UpdateStatus = '无法启动安装程序，请重试。'
            Write-AppLog -Level WARNING -Message 'Could not start update installer' -Data $_
            Update-VersionControls
        }
        return
    }
    try {
        if ((Get-SafeFileHash $script:DownloadedUpdate) -ne $script:UpdateOffer.Sha256) {
            $script:DownloadedUpdate = ''
            $script:UpdateStatus = '已下载文件的校验值发生变化，请重新下载。'
            Update-VersionControls
            return
        }
        $process = [Diagnostics.Process]::Start($script:DownloadedUpdate)
        if ($process) { $process.Dispose() }
    } catch {
        $script:UpdateStatus = '无法打开新版，请重试。'
        Write-AppLog -Level WARNING -Message 'Could not open downloaded update' -Data $_
        Update-VersionControls
    }
}

function Show-UpdateDialog([Windows.Forms.Form]$Owner, [switch]$Check) {
    if ($script:UpdateView) { return }
    $view = New-SynthTagUpdateWindow
    $script:UpdateView = $view
    $script:StartupUpdateNoticePending = $false
    try {
        $view.Form.Icon = $form.Icon
        $view.PrimaryAction.Add_Click({
            param($sender,$eventArgs)
            Invoke-UpdateDialogAction $sender.FindForm()
        })
        if ($Check) { Start-UpdateRequest 'Check' }
        Update-VersionControls
        $choice = $view.Form.ShowDialog($Owner)
    } finally {
        $view.Form.Dispose()
        $script:UpdateView = $null
    }
    if ($choice -eq 'OK') {
        if ($Owner -ne $form) { $Owner.Close() }
        $form.Close()
    }
}

$updateTimer.Add_Tick({
    $job = $script:UpdateJob
    if ($job) {
        if (-not $job.Pending.IsCompleted) { return }
        Complete-UpdateRequest $job
    }
    if ($script:StartupUpdateNoticePending -and $script:UpdateOffer -and
        ($script:Busy -or $script:SettingsDialog -or $form.WindowState -eq 'Minimized')) { return }
    $updateTimer.Stop()
    if (-not $script:StartupUpdateNoticePending) { return }
    $script:StartupUpdateNoticePending = $false
    if ($script:UpdateOffer) { Show-UpdateDialog $form }
})

$form.Add_Disposed({
    $updateTimer.Dispose()
    if ($script:UpdateJob) {
        $worker = $script:UpdateJob.Pipeline
        $script:UpdateJob = $null
        try { $null = $worker.BeginStop($null, $null) } catch { }
    }
})

# ---------------- 设置与诊断 ----------------
function New-SettingsDialog {
    $view=New-SynthTagSettingsWindow -Version $AppVersion -EngineVersion $script:RuntimeExifToolVersion -LogDirectory $script:LogDirectory -Healthy $script:RuntimeLogHealthy -LogError $script:LastLogError
    $settings=$view.Form; $settings.Icon=$form.Icon
    $view.CheckUpdate.Add_Click({
        param($sender,$eventArgs)
        Show-UpdateDialog $sender.FindForm() -Check
    })
    $openLogs=$view.OpenLogs
    $openLogs.Add_Click({
        try { $null=[IO.Directory]::CreateDirectory($script:LogDirectory); Start-Process explorer.exe -ArgumentList ('"'+$script:LogDirectory+'"') }
        catch { [Windows.Forms.MessageBox]::Show($_.Exception.Message,'无法打开','OK','Error') | Out-Null }
    })
    $view.OpenBackups.Tag = 'SafetyBackups'
    $view.OpenRecovery.Tag = 'Work'
    foreach ($button in @($view.OpenBackups, $view.OpenRecovery)) {
        $button.Add_Click({
            param($sender, $eventArgs)
            try {
                $targetDir = Join-Path (Get-SynthTagAppRoot) ([string]$sender.Tag)
                $null = [IO.Directory]::CreateDirectory($targetDir)
                Start-Process explorer.exe -ArgumentList ('"'+$targetDir+'"')
            } catch { [Windows.Forms.MessageBox]::Show($_.Exception.Message,'无法打开','OK','Error') | Out-Null }
        })
    }
    $export=$view.Export
    $export.Add_Click({
        $dialog = New-Object Windows.Forms.SaveFileDialog
        $dialog.Filter = 'ZIP 诊断压缩包 (*.zip)|*.zip'
        $dialog.FileName = 'SynthTag-diagnostics-'+(Get-Date -Format 'yyyyMMdd-HHmmss')+'.zip'
        if ($dialog.ShowDialog() -ne 'OK') { $dialog.Dispose(); return }
        try {
            $issues = @($list.Items | Where-Object { (Get-ItemState $_) -in $PROBLEM } | ForEach-Object {
                $k = Get-NormalizedPathKey ([string]$_.Tag)
                @{ file=[string]$_.Tag; state=$_.SubItems[2].Text; reason=$script:LastFileErrors[$k] }
            })
            $bundle = Export-DiagnosticBundle -Destination $dialog.FileName -Context @{ fileCount=$list.Items.Count; summary=$lblStatus.Text; issues=$issues; keepBackup=$chkBackup.Checked }
            [Windows.Forms.MessageBox]::Show("已保存诊断包：`n$bundle",'导出完成','OK','Information') | Out-Null
        } catch {
            Write-AppLog -Level ERROR -Message 'Diagnostic export UI failure' -Data $_
            [Windows.Forms.MessageBox]::Show($_.Exception.Message,'诊断包导出失败','OK','Error') | Out-Null
        } finally { $dialog.Dispose() }
    })
    return $settings
}

function Show-Settings {
    $settings = New-SettingsDialog
    $script:SettingsDialog = $settings
    try { $null=$settings.ShowDialog($form) } finally {
        $settings.Dispose()
        $script:SettingsDialog = $null
    }
}
$btnSettings.Add_Click({ Show-Settings })
$form.Add_FormClosing({
    param($sender,$eventArgs)
    if ($script:Busy) { $eventArgs.Cancel=$true; $lblStatus.Text='正在处理文件，请等待本次处理完成后再关闭。'; return }
    Write-AppLog -Level INFO -Message 'Application closed'
})
$form.Add_Shown({
    if ($NoUI) { return }
    Start-UpdateRequest 'Check' -NotifyOnUpdate
    if (-not $script:RuntimeLogHealthy) { $lblStatus.Text='日志无法写入，请在设置中查看原因。' }
    $workRoot = Join-Path (Get-SynthTagAppRoot) 'Work'
    if ([IO.Directory]::Exists($workRoot)) {
        $journals = @(Get-ChildItem -LiteralPath $workRoot -Filter recovery.json -Recurse -File -ErrorAction SilentlyContinue)
        if ($journals.Count) {
            Write-AppLog -Level WARNING -Message 'Unresolved file recovery journals found' -Data @{ count=$journals.Count; directory=$workRoot }
            [Windows.Forms.MessageBox]::Show("发现 $($journals.Count) 个上次异常写入留下的原图恢复记录：`n$workRoot`n可在「设置与诊断 → 打开异常恢复」中查看原图。",'存在待核对的恢复副本','OK','Warning') | Out-Null
        }
    }
})
Set-TaskState 'idle'
Update-Counts
if (-not $NoUI) { $null = $form.ShowDialog() }
