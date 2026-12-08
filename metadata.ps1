# Windows PowerShell 5.1. Source files are updated through an existing, exclusive handle.
. (Join-Path $PSScriptRoot 'fast-metadata.ps1')
$script:LastFileErrors = @{}
$script:LastFileWarnings = @{}
$script:StorageRootCache = @{}
$script:ForceStorageCategory = ''

function Initialize-SafeIoTypes {
    if (-not ('SynthTag.SafeIo' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace SynthTag {
    public static class SafeIo {
        const uint GENERIC_READ = 0x80000000;
        const uint GENERIC_WRITE = 0x40000000;
        const uint FILE_SHARE_NONE = 0x00000000;
        const uint FILE_SHARE_READ = 0x00000001;
        const uint FILE_SHARE_WRITE = 0x00000002;
        const uint FILE_SHARE_DELETE = 0x00000004;
        const uint CREATE_NEW = 1;
        const uint OPEN_EXISTING = 3;
        const uint FILE_ATTRIBUTE_NORMAL = 0x00000080;
        const uint FILE_FLAG_SEQUENTIAL_SCAN = 0x08000000;
        const uint FILE_FLAG_WRITE_THROUGH = 0x80000000;
        const uint INVALID_FILE_ATTRIBUTES = 0xffffffff;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFileW(
            string lpFileName,
            uint dwDesiredAccess,
            uint dwShareMode,
            IntPtr lpSecurityAttributes,
            uint dwCreationDisposition,
            uint dwFlagsAndAttributes,
            IntPtr hTemplateFile);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern uint GetFileAttributesW(string lpFileName);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        static extern bool DeleteFileW(string lpFileName);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern uint QueryDosDeviceW(string lpDeviceName, StringBuilder lpTargetPath, int ucchMax);

        public static string ToExtendedPath(string path) {
            if (String.IsNullOrWhiteSpace(path)) return path;
            string clean = path.Replace('/', '\\');
            if (clean.StartsWith(@"\\?\") || clean.StartsWith(@"\\.\")) return clean;
            if (clean.Length < 245) return clean;
            if (clean.StartsWith(@"\\")) return @"\\?\UNC\" + clean.Substring(2);
            return @"\\?\" + clean;
        }

        public static bool Exists(string path) {
            uint attr = GetFileAttributesW(ToExtendedPath(path));
            return attr != INVALID_FILE_ATTRIBUTES && (attr & 0x10) == 0;
        }

        public static bool DirectoryExists(string path) {
            uint attr = GetFileAttributesW(ToExtendedPath(path));
            return attr != INVALID_FILE_ATTRIBUTES && (attr & 0x10) != 0;
        }

        public static uint GetRawAttributes(string path) {
            uint attr = GetFileAttributesW(ToExtendedPath(path));
            if (attr == INVALID_FILE_ATTRIBUTES) {
                int err = Marshal.GetLastWin32Error();
                throw new Win32Exception(err, FormatWin32Error(err, path));
            }
            return attr;
        }

        public static void DeleteIfExists(string path) {
            string ext = ToExtendedPath(path);
            uint attr = GetFileAttributesW(ext);
            if (attr == INVALID_FILE_ATTRIBUTES) return;
            if (!DeleteFileW(ext)) {
                int err = Marshal.GetLastWin32Error();
                if (err != 2 && err != 3) throw new Win32Exception(err, FormatWin32Error(err, path));
            }
        }

        static bool IsTransientReadCode(int code) {
            // 32=SHARING_VIOLATION, 33=LOCK_VIOLATION, 59=UNEXP_NET_ERR, 121=SEM_TIMEOUT
            return code == 32 || code == 33 || code == 59 || code == 121;
        }

        static string FormatWin32Error(int code, string path) {
            string baseMsg = (new Win32Exception(code)).Message;
            switch (code) {
                case 2:
                case 3:
                    return "找不到文件或所在目录不可达（Win32=" + code + "）：" + baseMsg;
                case 5:
                    return "拒绝访问，权限不足或文件只读（Win32=5）：" + baseMsg;
                case 32:
                case 33:
                    return "文件正被其他程序或网盘同步进程占用（Win32=" + code + "）：" + baseMsg;
                case 53:
                case 59:
                case 64:
                case 121:
                    return "网络共享或挂载盘连接异常/超时（Win32=" + code + "）：" + baseMsg;
                case 389:
                case 4350:
                    return "云盘文件尚未同步到本地或处于离线状态（Win32=" + code + "）：" + baseMsg;
                default:
                    return baseMsg + " (Win32=" + code + ")";
            }
        }

        public static FileStream OpenReadShared(string path, int maxAttempts = 4) {
            string ext = ToExtendedPath(path);
            int[] delays = new int[] { 100, 220, 450, 800 };
            int lastErr = 0;
            for (int attempt = 0; attempt < Math.Max(1, maxAttempts); attempt++) {
                SafeFileHandle handle = CreateFileW(
                    ext,
                    GENERIC_READ,
                    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                    IntPtr.Zero,
                    OPEN_EXISTING,
                    FILE_FLAG_SEQUENTIAL_SCAN,
                    IntPtr.Zero);
                if (!handle.IsInvalid) {
                    return new FileStream(handle, FileAccess.Read, 65536, false);
                }
                lastErr = Marshal.GetLastWin32Error();
                handle.Dispose();
                if (attempt + 1 < maxAttempts && IsTransientReadCode(lastErr)) {
                    Thread.Sleep(delays[Math.Min(attempt, delays.Length - 1)]);
                    continue;
                }
                break;
            }
            throw new Win32Exception(lastErr, FormatWin32Error(lastErr, path));
        }

        public static FileStream OpenCreateNewWriteThrough(string path) {
            string ext = ToExtendedPath(path);
            SafeFileHandle handle = CreateFileW(
                ext,
                GENERIC_WRITE,
                FILE_SHARE_NONE,
                IntPtr.Zero,
                CREATE_NEW,
                FILE_ATTRIBUTE_NORMAL | FILE_FLAG_WRITE_THROUGH,
                IntPtr.Zero);
            if (handle.IsInvalid) {
                int err = Marshal.GetLastWin32Error();
                handle.Dispose();
                throw new Win32Exception(err, FormatWin32Error(err, path));
            }
            return new FileStream(handle, FileAccess.Write, 1048576, false);
        }

        public static FileStream OpenExclusiveReadWrite(string path, int maxAttempts = 4) {
            string ext = ToExtendedPath(path);
            int[] delays = new int[] { 120, 260, 500, 900 };
            int lastErr = 0;
            for (int attempt = 0; attempt < Math.Max(1, maxAttempts); attempt++) {
                SafeFileHandle handle = CreateFileW(
                    ext,
                    GENERIC_READ | GENERIC_WRITE,
                    FILE_SHARE_NONE,
                    IntPtr.Zero,
                    OPEN_EXISTING,
                    FILE_ATTRIBUTE_NORMAL | FILE_FLAG_WRITE_THROUGH,
                    IntPtr.Zero);
                if (!handle.IsInvalid) {
                    return new FileStream(handle, FileAccess.ReadWrite, 1048576, false);
                }
                lastErr = Marshal.GetLastWin32Error();
                handle.Dispose();
                if (attempt + 1 < maxAttempts && IsTransientReadCode(lastErr)) {
                    Thread.Sleep(delays[Math.Min(attempt, delays.Length - 1)]);
                    continue;
                }
                break;
            }
            throw new Win32Exception(lastErr, FormatWin32Error(lastErr, path));
        }
    }

    public static class PngIntegrity {
        static readonly uint[] Table = MakeTable();
        static uint[] MakeTable() {
            var t = new uint[256];
            for (uint i = 0; i < 256; i++) {
                uint c = i;
                for (int n = 0; n < 8; n++) c = (c & 1) != 0 ? 0xedb88320U ^ (c >> 1) : c >> 1;
                t[i] = c;
            }
            return t;
        }
        static uint Update(uint c, byte[] b, int n) {
            for (int i = 0; i < n; i++) c = Table[(c ^ b[i]) & 255] ^ (c >> 8);
            return c;
        }
        static void Read(Stream f, byte[] b, int n) {
            int p = 0;
            while (p < n) { int got = f.Read(b, p, n - p); if (got == 0) throw new InvalidDataException("Truncated PNG"); p += got; }
        }
        static uint U32(byte[] b) { return ((uint)b[0] << 24) | ((uint)b[1] << 16) | ((uint)b[2] << 8) | b[3]; }
        public static void Validate(string path) {
            using (var f = SafeIo.OpenReadShared(path, 3)) {
                byte[] h = new byte[8], type = new byte[4], size = new byte[4], buf = new byte[65536];
                Read(f, h, 8);
                byte[] sig = { 137, 80, 78, 71, 13, 10, 26, 10 };
                for (int i = 0; i < 8; i++) if (h[i] != sig[i]) throw new InvalidDataException("Invalid PNG signature");
                bool first = true, data = false;
                while (true) {
                    Read(f, size, 4); uint len = U32(size); Read(f, type, 4);
                    string name = Encoding.ASCII.GetString(type);
                    if (first && (name != "IHDR" || len != 13)) throw new InvalidDataException("Missing PNG IHDR");
                    first = false;
                    if (len > 0x7fffffff || len + 4L > f.Length - f.Position) throw new InvalidDataException("Truncated PNG chunk: " + name);
                    uint crc = Update(0xffffffffU, type, 4), left = len;
                    while (left > 0) { int n = (int)Math.Min((uint)buf.Length, left); Read(f, buf, n); crc = Update(crc, buf, n); left -= (uint)n; }
                    Read(f, size, 4);
                    if ((crc ^ 0xffffffffU) != U32(size)) throw new InvalidDataException("Bad PNG CRC: " + name);
                    if (name == "IDAT") data = true;
                    if (name == "IEND") {
                        if (len != 0 || !data || f.Position != f.Length) throw new InvalidDataException("Invalid PNG ending");
                        return;
                    }
                }
            }
        }
    }
}
'@
    }
}
Initialize-SafeIoTypes

function Format-NormalizedPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $clean = $Path.Replace('/', '\')
    if ($clean.StartsWith('\\?\UNC\')) { $clean = '\\' + $clean.Substring(8) }
    elseif ($clean.StartsWith('\\?\')) { $clean = $clean.Substring(4) }
    if ($clean.Length -lt 248) {
        try { return [IO.Path]::GetFullPath($clean) } catch { }
    }
    return $clean
}

function Get-NormalizedPathKey([string]$Path) {
    return (Format-NormalizedPath $Path).ToLowerInvariant()
}

function Get-SynthTagAppRoot {
    if ($script:RuntimeRoot) { return $script:RuntimeRoot }
    $local = [Environment]::GetFolderPath('LocalApplicationData')
    if ($env:LOCALAPPDATA) { $local = $env:LOCALAPPDATA }
    return (Join-Path $local 'SynthTag')
}

function ConvertFrom-ExifRecord($Record) {
    $properties = @{}; $warnings = @(); $errors = @()
    foreach ($property in $Record.PSObject.Properties) {
        $name = $property.Name -replace '^.*:', ''
        if ($name -eq 'Warning') { $warnings += @($property.Value) }
        elseif ($name -eq 'Error') { $errors += @($property.Value) }
        else { $properties[$name] = $property.Value }
    }
    $properties.Warnings = @($warnings)
    $properties.Warning = $warnings -join '; '
    $properties.Error = $errors -join '; '
    return [pscustomobject]$properties
}

function Test-BlockingMediaWarnings([string[]]$Warnings) {
    # Block genuine media stream, container, checksum or truncation damage.
    # Non-pixel EXIF/IPTC/XMP specification lint warnings (such as Photoshop XMP
    # boolean casing, IFD tag ordering, odd metadata offsets, or missing optional
    # EXIF fields) are logged separately and validated via PNG CRC + ImageDataHash.
    $corruptPatterns = @(
        '(?i)\btruncat',
        '(?i)\bcorrupt',
        '(?i)\bdamaged\b',
        '(?i)\bpremature\b',
        '(?i)\bunexpected\s+eof\b',
        '(?i)\bend\s+of\s+file\b',
        '(?i)\bcrc\b',
        '(?i)\bchecksum\b',
        '(?i)\bbad\s+(?:header|chunk|marker|huffman|image|video|stream|data|atom|box|riff|webp|png|jpeg|tiff|mdat|moov)\b',
        '(?i)\binvalid\s+(?:header|chunk|marker|huffman|image|video|stream|atom|box|riff|webp|png|jpeg|tiff|mdat|moov)\b',
        '(?i)\bmissing\s+(?:ihdr|idat|iend|soi|eoi|moov|mdat)\b',
        '(?i)\bunrecognized\b',
        '(?i)\bformat\s+error\b',
        '(?i)\bread\s+error\b',
        '(?i)\bdecode\s+error\b'
    )
    foreach ($warning in $Warnings) {
        if (-not $warning) { continue }
        foreach ($pattern in $corruptPatterns) {
            if ($warning -match $pattern) { return $true }
        }
    }
    return $false
}

function Invoke-ExifTool([string[]]$ExifArgs, [string[]]$Files) {
    $tmp = [IO.Path]::GetTempFileName()
    $p = $null
    try {
        $all = @('-charset', 'filename=utf8', '-charset', 'utf8') + $ExifArgs + $Files
        [IO.File]::WriteAllLines($tmp, $all, (New-Object Text.UTF8Encoding($false)))
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = $ExifTool
        $psi.Arguments = '-@ "' + $tmp + '"'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
        # Windows Perl cannot use the C.UTF-8 locale inherited from some shells.
        foreach ($name in @('LANG', 'LC_ALL', 'LC_CTYPE')) { $psi.EnvironmentVariables[$name] = 'C' }
        $p = [Diagnostics.Process]::Start($psi)
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while (-not $p.WaitForExit(100) -and $timer.ElapsedMilliseconds -lt 120000) {
            if ('System.Windows.Forms.Application' -as [type]) { [Windows.Forms.Application]::DoEvents() }
        }
        if (-not $p.HasExited) {
            $p.Kill(); $p.WaitForExit()
            throw 'ExifTool 超过120秒未完成，已停止。原文件未由ExifTool直接写入。'
        }
        $result = [pscustomobject]@{ StdOut = $outTask.Result; StdErr = $errTask.Result; ExitCode = $p.ExitCode }
        if ($result.ExitCode -ne 0 -or ($result.StdErr -and $result.StdErr -notmatch '^\s*\d+\s+image files? (?:read|updated)\s*$')) {
            $level = if ($result.ExitCode -ne 0) { 'ERROR' } else { 'WARNING' }
            Write-AppLog -Level $level -Message 'ExifTool process result' -Data @{ files = $Files; args = $ExifArgs; exitCode = $result.ExitCode; stderr = $result.StdErr }
        }
        return $result
    } finally {
        if ($p) { $p.Dispose() }
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Get-TargetStorageInfo([string]$File) {
    $norm = Format-NormalizedPath $File
    if ($script:ForceStorageCategory) {
        return @{ root = [IO.Path]::GetPathRoot($norm); category = $script:ForceStorageCategory; kind = ('forced:' + $script:ForceStorageCategory); fileSystem = 'forced' }
    }
    if ($norm.StartsWith('\\')) {
        $parts = $norm.TrimStart('\') -split '\\'
        $uncRoot = if ($parts.Count -ge 2) { '\\' + $parts[0] + '\' + $parts[1] + '\' } else { '\\' }
        return @{ root = $uncRoot; category = 'NetworkShare'; kind = 'UNC/SMB'; fileSystem = 'SMB' }
    }
    $driveLetter = if ($norm.Length -ge 2 -and $norm[1] -eq ':') { $norm.Substring(0, 2).ToUpperInvariant() } else { '' }
    $root = if ($driveLetter) { $driveLetter + '\' } else { [IO.Path]::GetPathRoot($norm) }
    if ($driveLetter -and $script:StorageRootCache.ContainsKey($driveLetter)) {
        $cached = $script:StorageRootCache[$driveLetter].Clone()
    } else {
        $category = 'LocalDisk'
        $kind = 'local-disk'
        $fs = 'unknown'
        $deviceTarget = ''
        if ($driveLetter) {
            try {
                $sb = New-Object Text.StringBuilder 1024
                if ([SynthTag.SafeIo]::QueryDosDeviceW($driveLetter, $sb, $sb.Capacity) -gt 0) {
                    $deviceTarget = $sb.ToString()
                }
            } catch { }
            $regNet = 'HKCU:\Network\' + $driveLetter.Substring(0, 1)
            if (Test-Path -LiteralPath $regNet -ErrorAction SilentlyContinue) {
                $category = 'NetworkShare'; $kind = 'mapped-network-drive'
            } elseif ($deviceTarget -match '(?i)LanmanRedirector|WebDavRedirector|\\Device\\Mup') {
                $category = 'NetworkShare'; $kind = 'network-redirector'
            } elseif ($deviceTarget -match '(?i)Dokan|WinFsp|Fuse|Rclone|RaiDrive') {
                $category = 'VirtualMount'; $kind = 'virtual-mount-device'
            }
            try {
                $di = New-Object IO.DriveInfo($root)
                $dt = [string]$di.DriveType
                if ($dt -eq 'Network') {
                    $category = 'NetworkShare'; $kind = 'network-drive'
                } elseif ($di.IsReady) {
                    $fs = [string]$di.DriveFormat
                    if ($category -eq 'LocalDisk') {
                        if ($fs -notin @('NTFS', 'ReFS', 'FAT32', 'FAT', 'exFAT')) {
                            # Covers Dokan / PDSDrive (dasfs), WinFsp, rclone, WebDAV, etc.
                            $category = 'VirtualMount'
                            $kind = 'virtual-filesystem (' + $fs + ')'
                        } elseif ($deviceTarget -and $deviceTarget -notmatch '(?i)^\\Device\\HarddiskVolume\d+' -and $deviceTarget -match '(?i)^\\Device\\Volume\{') {
                            $category = 'VirtualMount'
                            $kind = 'mounted-volume (' + $fs + ')'
                        }
                    }
                }
            } catch {
                if ($category -eq 'LocalDisk') { $category = 'VirtualMount'; $kind = 'unprobed-mount' }
            }
        }
        $cached = @{ root = $root; category = $category; kind = $kind; fileSystem = $fs; device = $deviceTarget }
        if ($driveLetter) { $script:StorageRootCache[$driveLetter] = $cached.Clone() }
    }
    # Check cloud placeholder / recall-on-access file attributes (OneDrive / iCloud / Dropbox Cloud Files API).
    try {
        if ([SynthTag.SafeIo]::Exists($norm)) {
            $rawAttr = [SynthTag.SafeIo]::GetRawAttributes($norm)
            # 0x1000=OFFLINE, 0x40000=RECALL_ON_OPEN, 0x80000=PINNED, 0x100000=UNPINNED, 0x400000=RECALL_ON_DATA_ACCESS
            if (($rawAttr -band 0x005C1000) -ne 0 -and $cached.category -eq 'LocalDisk') {
                $cached.category = 'VirtualMount'
                $cached.kind = 'cloud-synced-placeholder'
            }
        }
    } catch { }
    return $cached
}

function Copy-ToLocalSnapshot([string]$SourceFile, [string]$LocalDestination) {
    $inStream = [SynthTag.SafeIo]::OpenReadShared($SourceFile, 4)
    try {
        if ($inStream.Length -eq 0) {
            throw 'File is empty (0 bytes).'
        }
        $outStream = [IO.File]::Open($LocalDestination, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $inStream.CopyTo($outStream)
            $outStream.Flush()
        } finally { $outStream.Dispose() }
    } finally { $inStream.Dispose() }
}

function Assert-PngIntegrity([string]$File) {
    Initialize-SafeIoTypes
    [SynthTag.PngIntegrity]::Validate($File)
}

function Process-ExifSubjectItems($Items, [hashtable]$PathMap, [hashtable]$SubjectMap) {
    foreach ($raw in @($Items)) {
        if ($null -eq $raw) { continue }
        $it = ConvertFrom-ExifRecord $raw
        if (-not $it.SourceFile) { continue }
        $reportedKey = Get-NormalizedPathKey $it.SourceFile
        $sourcePath = if ($PathMap.ContainsKey($reportedKey)) { $PathMap[$reportedKey] } else { Format-NormalizedPath $it.SourceFile }
        $inspectPath = Format-NormalizedPath $it.SourceFile
        $key = Get-NormalizedPathKey $sourcePath
        if ($it.FileType -eq 'PNG' -and -not $it.Error) {
            try { Assert-PngIntegrity $inspectPath }
            catch {
                $script:LastFileErrors[$key] = $_.Exception.Message
                Write-AppLog -Level ERROR -Message 'PNG integrity check failed' -Data @{ file = $sourcePath; error = $_ }
                continue
            }
        }
        $validateFatal = ($it.Validate -match '(?i)\bError')
        if ($it.Error -or -not $it.FileType -or (Test-BlockingMediaWarnings $it.Warnings) -or $validateFatal) {
            $script:LastFileErrors[$key] = if ($it.Error) { [string]$it.Error } elseif ($it.Warning) { [string]$it.Warning } else { '无法识别或验证图片/视频格式。' }
            Write-AppLog -Level ERROR -Message 'File metadata unreadable' -Data @{ file = $sourcePath; error = $script:LastFileErrors[$key] }
            continue
        }
        $SubjectMap[$key] = @()
        if ($null -ne $it.Subject) { $SubjectMap[$key] = @($it.Subject | ForEach-Object { [string]$_ }) }
        if ($it.Warning) {
            $script:LastFileWarnings[$key] = $it.Warning
            Write-AppLog -Level INFO -Message 'Non-blocking metadata lint notice' -Data @{ file = $sourcePath; notice = $it.Warning }
        } else {
            $script:LastFileWarnings.Remove($key)
        }
    }
}

function Read-SubjectMetadata([string[]]$Targets, [string[]]$ExifArgs, [hashtable]$PathMap, [hashtable]$SubjectMap) {
    $result = Invoke-ExifTool $ExifArgs $Targets
    if (-not [string]::IsNullOrWhiteSpace($result.StdOut)) {
        $items = ConvertFrom-Json -InputObject $result.StdOut -ErrorAction Stop
        Process-ExifSubjectItems -Items $items -PathMap $PathMap -SubjectMap $SubjectMap
    }
    return $result.StdErr
}

function Get-Subjects([string[]]$Files, [scriptblock]$OnBatchComplete) {
    $map = @{}
    $exifInspectArgs = @('-j', '-G4', '-a', '-validate', '-FileType', '-Error', '-Warning', '-XMP-dc:Subject', '-api', 'largefilesupport=1')
    $maxFiles = 100
    $maxSnapshots = 32
    $maxSnapshotBytes = 256MB
    $index = 0
    while ($index -lt $Files.Count) {
        $batch = New-Object Collections.Generic.List[string]
        $inspectTargets = New-Object Collections.Generic.List[string]
        $pathMap = @{}
        $snapshots = @{}
        $snapshotCount = 0
        $stagedBytes = 0L
        $scanTemp = $null
        try {
            while ($index -lt $Files.Count -and $batch.Count -lt $maxFiles -and
                   $snapshotCount -lt $maxSnapshots -and $stagedBytes -lt $maxSnapshotBytes) {
                $file = Format-NormalizedPath $Files[$index]
                $key = Get-NormalizedPathKey $file
                $needsSnapshot = (Get-TargetStorageInfo $file).category -ne 'LocalDisk' -or $file.Length -ge 245
                if ($needsSnapshot) {
                    # Files at or above the byte limit, or whose size cannot be probed, get their own batch.
                    try { $length = [IO.FileInfo]::new([SynthTag.SafeIo]::ToExtendedPath($file)).Length }
                    catch { $length = $maxSnapshotBytes }
                    if ($batch.Count -gt 0 -and ($length -ge $maxSnapshotBytes -or
                        $stagedBytes + $length -gt $maxSnapshotBytes)) { break }
                }

                $batch.Add($file)
                $index++
                $script:LastFileErrors.Remove($key)
                $script:LastFileWarnings.Remove($key)
                $target = $file
                if ($needsSnapshot) {
                    $snapshotCount++
                    $snapshot = $null
                    try {
                        if (-not $scanTemp) {
                            $scanTemp = Join-Path (Join-Path (Get-SynthTagAppRoot) 'ScanTemp') ([guid]::NewGuid().ToString('N'))
                        }
                        $null = [IO.Directory]::CreateDirectory($scanTemp)
                        $snapshot = Join-Path $scanTemp ([string]$index + [IO.Path]::GetExtension($file))
                        Copy-ToLocalSnapshot -SourceFile $file -LocalDestination $snapshot
                        $stagedBytes += [IO.FileInfo]::new($snapshot).Length
                        $snapshots[$key] = $snapshot
                        $target = $snapshot
                    } catch {
                        $script:LastFileErrors[$key] = $_.Exception.Message
                        Write-AppLog -Level ERROR -Message 'Could not prepare scan snapshot' -Data @{ file = $file; error = $_ }
                        if ($snapshot) {
                            try { [SynthTag.SafeIo]::DeleteIfExists($snapshot) }
                            catch { Write-AppLog -Level WARNING -Message 'Scan snapshot cleanup failed' -Data @{ file = $snapshot; error = $_ } }
                        }
                    }
                }
                if (-not $script:LastFileErrors.ContainsKey($key)) {
                    $pathMap[(Get-NormalizedPathKey $target)] = $file
                    $inspectTargets.Add($target)
                }
                if ($needsSnapshot -and $length -ge $maxSnapshotBytes) { break }
            }

            if ($inspectTargets.Count -gt 0) {
                try { $null = Read-SubjectMetadata ($inspectTargets.ToArray()) $exifInspectArgs $pathMap $map }
                catch {
                    Write-AppLog -Level WARNING -Message 'Batch metadata read failed; retrying unresolved files' -Data @{ count = $inspectTargets.Count; error = $_ }
                }
            }

            foreach ($file in $batch) {
                $key = Get-NormalizedPathKey $file
                if ($map.ContainsKey($key) -or $script:LastFileErrors.ContainsKey($key)) { continue }
                $retryCopy = $null
                try {
                    $target = $snapshots[$key]
                    if (-not $target) {
                        if (-not $scanTemp) {
                            $scanTemp = Join-Path (Join-Path (Get-SynthTagAppRoot) 'ScanTemp') ([guid]::NewGuid().ToString('N'))
                        }
                        $null = [IO.Directory]::CreateDirectory($scanTemp)
                        $retryCopy = Join-Path $scanTemp ('retry-' + [guid]::NewGuid().ToString('N') + [IO.Path]::GetExtension($file))
                        Copy-ToLocalSnapshot -SourceFile $file -LocalDestination $retryCopy
                        $target = $retryCopy
                    }
                    $targetMap = @{ (Get-NormalizedPathKey $target) = $file }
                    $stderr = Read-SubjectMetadata @($target) $exifInspectArgs $targetMap $map
                    if (-not $map.ContainsKey($key) -and -not $script:LastFileErrors.ContainsKey($key)) {
                        throw ('ExifTool 未返回该文件的有效信息。' + $stderr)
                    }
                } catch {
                    $script:LastFileErrors[$key] = $_.Exception.Message
                    Write-AppLog -Level ERROR -Message 'Isolated file metadata read failed' -Data @{ file = $file; error = $_ }
                } finally {
                    if ($retryCopy) {
                        try { [SynthTag.SafeIo]::DeleteIfExists($retryCopy) }
                        catch { Write-AppLog -Level WARNING -Message 'Scan snapshot cleanup failed' -Data @{ file = $retryCopy; error = $_ } }
                    }
                }
            }
        } finally {
            if ($scanTemp -and [IO.Directory]::Exists($scanTemp)) {
                try { [IO.Directory]::Delete($scanTemp, $true) }
                catch { Write-AppLog -Level WARNING -Message 'Scan snapshot directory cleanup failed' -Data @{ directory = $scanTemp; error = $_ } }
            }
        }
        if ($OnBatchComplete) { $null = & $OnBatchComplete ($batch.ToArray()) $map }
    }
    return $map
}

function Get-FileState([string[]]$subjects) {
    if ($null -eq $subjects) { return 'unreadable' }
    $n = @($subjects | Where-Object { $_ -eq $TAG }).Count
    if ($n -eq 0) { return 'untagged' }
    if ($n -eq 1) { return 'tagged' }
    return 'duplicate'
}

function Get-StreamHash([IO.Stream]$Stream) {
    $hash = [Security.Cryptography.SHA256]::Create()
    try { $Stream.Position = 0; return ([BitConverter]::ToString($hash.ComputeHash($Stream))).Replace('-', '') }
    finally { $hash.Dispose() }
}

function Get-SafeFileHash([string]$Path) {
    $stream = [SynthTag.SafeIo]::OpenReadShared($Path, 4)
    try { return Get-StreamHash $stream } finally { $stream.Dispose() }
}

function Get-MediaIntegrity([string]$File) {
    $result = Invoke-ExifTool @('-j', '-G4', '-a', '-validate', '-warning', '-error', '-FileType', '-FileTypeExtension', '-ImageDataHash', '-api', 'ImageHashType=SHA256', '-api', 'largefilesupport=1', '-XMP-dc:Subject') @($File)
    if ($result.ExitCode -ne 0) { throw ('媒体校验失败：' + $result.StdErr) }
    $items = ConvertFrom-Json -InputObject $result.StdOut -ErrorAction Stop
    $items = @($items)
    if ($items.Count -ne 1) { throw 'ExifTool 未返回唯一媒体记录。' }
    $item = ConvertFrom-ExifRecord $items[0]
    if ($item.Error -or -not $item.FileType) { throw ('无法读取有效媒体：' + $item.Error) }
    if ($item.FileType -eq 'PNG') { Assert-PngIntegrity $File }
    if ((Test-BlockingMediaWarnings $item.Warnings) -or ($item.Validate -match '(?i)\bError')) {
        throw ('媒体结构校验有异常，已停止写入：' + $item.Warning + ' ' + $item.Validate)
    }
    if (-not $item.ImageDataHash) { throw '无法取得图像/视频内容摘要，已停止写入以保护原文件。' }
    return $item
}

function Write-NewJsonFile([string]$Path, $Data) {
    $text = $Data | ConvertTo-Json -Depth 6
    $bytes = [Text.Encoding]::UTF8.GetBytes($text)
    $output = [SynthTag.SafeIo]::OpenCreateNewWriteThrough($Path)
    try {
        $output.Write($bytes, 0, $bytes.Length)
        $output.Flush($true)
    } finally { $output.Dispose() }
}

function Save-VerifiedBackup([string]$SourceFile, [string]$LocalOriginal, [string]$OriginalHash, [string]$WorkId) {
    $backupRoot = Join-Path (Get-SynthTagAppRoot) 'SafetyBackups'
    $dayDir = Join-Path $backupRoot ((Get-Date).ToString('yyyy-MM-dd'))
    $backupDir = Join-Path $dayDir $WorkId
    $destination = Join-Path $backupDir ('original' + [IO.Path]::GetExtension($SourceFile))
    $createdDirectory = $false
    try {
        if ([IO.Directory]::Exists($backupDir)) { throw '本次备份目录已存在。' }
        $null = [IO.Directory]::CreateDirectory($backupDir)
        $createdDirectory = $true
        $inputStream = [IO.File]::OpenRead($LocalOriginal)
        try {
            $output = [SynthTag.SafeIo]::OpenCreateNewWriteThrough($destination)
            try { $inputStream.CopyTo($output); $output.Flush($true) } finally { $output.Dispose() }
        } finally { $inputStream.Dispose() }
        if ((Get-SafeFileHash $destination) -ne $OriginalHash) {
            throw '备份 SHA-256 与处理前的原图不一致。'
        }
        Write-NewJsonFile -Path (Join-Path $backupDir 'backup.json') -Data ([ordered]@{
            timestamp = [DateTimeOffset]::Now.ToString('o')
            source = $SourceFile
            originalHash = $OriginalHash
            backup = $destination
        })
        return $destination
    } catch {
        if ($createdDirectory) {
            try { [IO.Directory]::Delete($backupDir, $true) } catch { }
        }
        throw [IO.IOException]::new('本机原图备份未能完成，源文件未写入。' + $_.Exception.Message, $_.Exception)
    }
}

function Open-SourceWriteStream([string]$Path) {
    try {
        return [SynthTag.SafeIo]::OpenExclusiveReadWrite($Path, 4)
    } catch {
        throw [IO.IOException]::new('无法独占打开原文件，已停止写入。' + $_.Exception.Message, $_.Exception)
    }
}

function Assert-SourceWriteIsExclusive([string]$Path) {
    try {
        $probe = [SynthTag.SafeIo]::OpenReadShared($Path, 1)
    } catch {
        $cause = $_.Exception.GetBaseException()
        if ($cause -is [ComponentModel.Win32Exception] -and $cause.NativeErrorCode -in @(32, 33)) { return }
        throw [IO.IOException]::new('无法验证共享目录或挂载盘的独占保护，已停止写入。' + $_.Exception.Message, $_.Exception)
    }
    $probe.Dispose()
    throw '该共享目录或挂载盘允许在独占期间另行打开源文件，已停止写入。'
}

function Write-SourceContent([IO.FileStream]$Target, [IO.FileStream]$Content, $Patch = $null) {
    if ($Patch) {
        $buffer = New-Object byte[] ([int]$Patch.Length)
        $Content.Position = [long]$Patch.Offset
        $used = 0
        while ($used -lt $buffer.Length) {
            $count = $Content.Read($buffer, $used, $buffer.Length - $used)
            if ($count -eq 0) { throw '暂存文件元数据读取不完整。' }
            $used += $count
        }
        $Target.Position = [long]$Patch.Offset
        $Target.Write($buffer, 0, $buffer.Length)
    } else {
        $Target.Position = 0
        $Content.Position = 0
        $Content.CopyTo($Target, 1048576)
        if ($Target.Length -ne $Content.Length) { $Target.SetLength($Content.Length) }
    }
    $Target.Flush($true)
}

function Restore-OriginalStream([IO.FileStream]$Target, [IO.FileStream]$Original, [string]$OriginalHash) {
    if (-not $Target.CanWrite) { throw '原独占句柄已不可用。' }
    $currentHash = Get-StreamHash $Target
    if ($currentHash -eq $OriginalHash) { return 'intact' }
    if ((Get-StreamHash $Original) -ne $OriginalHash) { throw '本机恢复副本的 SHA-256 校验未通过。' }
    Write-SourceContent -Target $Target -Content $Original
    if ((Get-StreamHash $Target) -ne $OriginalHash) { throw '原句柄恢复回读校验失败。' }
    return 'restored'
}

function Get-VerifiedStagedMedia([string]$Path, $OriginalMedia, [int]$WantedTagCount) {
    $stagedMedia = Get-MediaIntegrity $Path
    if ($OriginalMedia.FileTypeExtension -ne $stagedMedia.FileTypeExtension -or $OriginalMedia.ImageDataHash -ne $stagedMedia.ImageDataHash) {
        throw '写入前后图像/视频内容摘要不同，已停止写回。'
    }
    if (@($stagedMedia.Subject | Where-Object { $_ -eq $TAG }).Count -ne $WantedTagCount) {
        throw '标签回读验证失败，已停止写回。'
    }
    $beforeSubjects = @($OriginalMedia.Subject | Where-Object { $null -ne $_ -and $_ -ne $TAG })
    $afterSubjects = @($stagedMedia.Subject | Where-Object { $null -ne $_ -and $_ -ne $TAG })
    if ($beforeSubjects.Count -ne $afterSubjects.Count) { throw '其他标签数量发生变化，已停止写回。' }
    for ($i = 0; $i -lt $beforeSubjects.Count; $i++) {
        if ($beforeSubjects[$i] -cne $afterSubjects[$i]) { throw '其他标签内容或顺序发生变化，已停止写回。' }
    }
    return $stagedMedia
}

function Set-SafeFileTag {
    param(
        [string]$File,
        [ValidateSet('add', 'remove', 'normalize')][string]$Mode,
        [bool]$KeepBackup = $false
    )
    $work = $null
    $originalReader = $null
    $stagedReader = $null
    $writeStarted = $false
    $rollbackNote = ''
    $phase = 'inspect'
    $operationTimer = [Diagnostics.Stopwatch]::StartNew()
    $result = [pscustomobject]@{ Success = $false; Skipped = $false; Warning = ''; MetadataNotice = ''; Error = ''; RecoveryPath = ''; SafetyBackupPath = '' }
    try {
        $File = Format-NormalizedPath $File
        $key = Get-NormalizedPathKey $File
        $storage = Get-TargetStorageInfo $File
        Write-AppLog -Level INFO -Message 'File operation started' -Data @{ file = $File; mode = $Mode; backup = $KeepBackup; storage = $storage }

        $rawAttributes = [SynthTag.SafeIo]::GetRawAttributes($File)
        if (($rawAttributes -band [uint32][IO.FileAttributes]::ReadOnly) -ne 0) {
            throw '文件为只读，请检查本地、共享目录或网盘的编辑权限。'
        }

        $id = [guid]::NewGuid().ToString('N')
        $work = Join-Path (Join-Path (Get-SynthTagAppRoot) 'Work') $id
        $null = [IO.Directory]::CreateDirectory($work)
        $ext = [IO.Path]::GetExtension($File)
        $original = Join-Path $work ('original' + $ext)
        $staged = Join-Path $work ('staged' + $ext)

        $phase = 'local-snapshot'
        $inputStream = [SynthTag.SafeIo]::OpenReadShared($File, 4)
        try {
            if ($inputStream.Length -eq 0) { throw 'File is empty (0 bytes).' }
            $output = [SynthTag.SafeIo]::OpenCreateNewWriteThrough($original)
            try { $inputStream.CopyTo($output); $output.Flush($true) } finally { $output.Dispose() }
        } finally { $inputStream.Dispose() }
        $originalReader = [IO.File]::OpenRead($original)
        $originalHash = Get-StreamHash $originalReader

        $phase = 'local-media-validation'
        $before = Get-MediaIntegrity $original
        $after = $before
        $wantedTagCount = if ($Mode -eq 'remove') { 0 } else { 1 }
        $needWrite = @($before.Subject | Where-Object { $_ -eq $TAG }).Count -ne $wantedTagCount
        $patch = $null
        $strategy = 'skip'
        if ($needWrite) {
            try {
                $patch = Get-FastMetadataPatch -OriginalPath $original -StagedPath $staged -Mode $Mode -Tag $TAG
                if ($patch) {
                    $stagedReader = [IO.File]::OpenRead($staged)
                    if ($stagedReader.Length -ne $originalReader.Length -or $patch.Offset -lt 0 -or $patch.Length -le 0 -or $patch.Length -gt ($stagedReader.Length - $patch.Offset)) {
                        throw '快速写入的元数据区间无效。'
                    }
                    $after = Get-VerifiedStagedMedia -Path $staged -OriginalMedia $before -WantedTagCount $wantedTagCount
                }
            } catch {
                if ($stagedReader) { $stagedReader.Dispose(); $stagedReader = $null }
                [IO.File]::Delete($staged)
                $patch = $null
                Write-AppLog -Level INFO -Message 'Fast metadata candidate rejected' -Data @{ file = $File; error = $_ }
            }
            $strategy = if ($patch) { 'xmp-patch' } else { 'stream-copy' }
            if (-not $patch) {
                $exifArgs = @('-o', $staged, '-api', 'largefilesupport=1', "-XMP-dc:Subject-=$TAG")
                if ($Mode -ne 'remove') { $exifArgs += "-XMP-dc:Subject+=$TAG" }
                $stagedWrite = Invoke-ExifTool $exifArgs @($original)
                if ($stagedWrite.ExitCode -ne 0) { throw ('ExifTool 写入失败：' + $stagedWrite.StdErr) }
                if ($stagedWrite.StdErr -and $stagedWrite.StdErr -notmatch '^\s*\d+\s+image files? (?:updated|created)\s*$') {
                    $result.Warning = $stagedWrite.StdErr.Trim()
                }
                $stagedReader = [IO.File]::OpenRead($staged)
                $after = Get-VerifiedStagedMedia -Path $staged -OriginalMedia $before -WantedTagCount $wantedTagCount
            }
            $expectedHash = Get-StreamHash $stagedReader
        }

        if ($before.Warning -or $after.Warning) {
            $metadataWarnings = @(@($before.Warnings) + @($after.Warnings) | Where-Object { $_ } | Select-Object -Unique)
            $result.MetadataNotice = ($metadataWarnings -join '; ')
            Write-AppLog -Level INFO -Message 'Non-pixel metadata specification warnings tolerated' -Data @{ file = $File; warnings = $metadataWarnings }
        }

        $phase = 'open-exclusive'
        $target = Open-SourceWriteStream $File
        try {
            $phase = 'validate-source-under-lock'
            if ($storage.category -ne 'LocalDisk') { Assert-SourceWriteIsExclusive $File }
            if ((Get-StreamHash $target) -ne $originalHash) {
                throw '处理期间源文件已被其他程序或同事修改，本次未写入。请重新检查文件。'
            }

            if ($needWrite) {
                if ($KeepBackup) {
                    $phase = 'optional-local-backup'
                    $result.SafetyBackupPath = Save-VerifiedBackup -SourceFile $File -LocalOriginal $original -OriginalHash $originalHash -WorkId $id
                }
                $phase = 'prepare-recovery'
                Write-NewJsonFile -Path (Join-Path $work 'recovery.json') -Data ([ordered]@{
                    file = $File
                    original = $original
                    originalHash = $originalHash
                    expectedHash = $expectedHash
                    staged = $staged
                    safetyBackup = $result.SafetyBackupPath
                    storage = $storage.category
                    strategy = $strategy
                    patch = $patch
                    started = [DateTimeOffset]::Now.ToString('o')
                })

                $phase = 'target-inplace-write'
                Write-AppLog -Level INFO -Message 'Target in-place write started' -Data @{ file = $File; recovery = $work; strategy = $strategy; storage = $storage }
                $writeStarted = $true
                try {
                    Write-SourceContent -Target $target -Content $stagedReader -Patch $patch
                    $phase = 'verify-target-under-lock'
                    if ((Get-StreamHash $target) -ne $expectedHash) { throw '源文件写入后的 SHA-256 校验未通过。' }
                } catch {
                    try {
                        $rollback = Restore-OriginalStream -Target $target -Original $originalReader -OriginalHash $originalHash
                        if ($rollback -eq 'restored') { $rollbackNote = '已通过同一个独占句柄恢复原图，并回读验证。' }
                        else { $rollbackNote = '独占回读确认源文件仍与处理前的原图一致。' }
                        Write-AppLog -Level WARNING -Message 'Original verified after failed source write' -Data @{ file = $File; rollback = $rollback }
                    } catch {
                        $rollbackNote = '未能通过原独占句柄确认或恢复原图，请核对源文件及本机恢复副本。'
                        Write-AppLog -Level ERROR -Message 'Original could not be verified through the original handle' -Data @{ file = $File; error = $_; recovery = $work }
                    }
                    throw
                }
            }
            $phase = 'close-source'
        } finally { $target.Dispose() }

        if ($needWrite -and $storage.category -ne 'LocalDisk') {
            $phase = 'verify-remote-after-close'
            if ((Get-SafeFileHash $File) -ne $expectedHash) {
                throw '释放独占句柄后重新读取到的文件内容已变化，请核对共享目录或挂载盘的当前版本。'
            }
        }

        $result.Skipped = -not $needWrite
        $result.Success = $true
        $script:LastFileErrors.Remove($key)
        $script:LastFileWarnings.Remove($key)
        $level = if ($result.Warning) { 'WARNING' } else { 'INFO' }
        Write-AppLog -Level $level -Message 'File operation verified' -Data @{ file = $File; mode = $Mode; strategy = $strategy; mediaHash = $after.ImageDataHash; warning = $result.Warning; safetyBackup = $result.SafetyBackupPath; elapsedMilliseconds = $operationTimer.ElapsedMilliseconds }
    } catch {
        $result.Error = $_.Exception.Message
        if ($rollbackNote) { $result.Error += [Environment]::NewLine + $rollbackNote }
        if ($writeStarted) {
            $result.RecoveryPath = $work
            $result.Error += [Environment]::NewLine + '本机恢复副本和记录（请保留）：' + $work
        }
        if ($File) { $script:LastFileErrors[(Get-NormalizedPathKey $File)] = $result.Error }
        $baseError = $_.Exception.GetBaseException()
        $nativeCode = $null
        if ($baseError -is [ComponentModel.Win32Exception]) { $nativeCode = $baseError.NativeErrorCode }
        elseif ($baseError -is [IO.IOException] -or $baseError -is [UnauthorizedAccessException]) { $nativeCode = $baseError.HResult -band 0xffff }
        Write-AppLog -Level ERROR -Message 'File operation failed' -Data @{ file = $File; mode = $Mode; error = $_; phase = $phase; hresult = $baseError.HResult; nativeErrorCode = $nativeCode; recovery = $result.RecoveryPath; safetyBackup = $result.SafetyBackupPath; writeStarted = $writeStarted; elapsedMilliseconds = $operationTimer.ElapsedMilliseconds }
    } finally {
        if ($stagedReader) { $stagedReader.Dispose() }
        if ($originalReader) { $originalReader.Dispose() }
        if ($work -and (-not $writeStarted -or $result.Success)) {
            try { [IO.Directory]::Delete($work, $true) }
            catch {
                if ($result.Success) {
                    $result.Warning = ($result.Warning + ' 本机临时目录未能清理：' + $work).Trim()
                }
                Write-AppLog -Level WARNING -Message 'Local work cleanup failed' -Data @{ directory = $work; error = $_ }
            }
        }
    }
    return $result
}
