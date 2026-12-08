# Windows PowerShell 5.1 compatible. Set the repository before packaging if the release channel moves.
param(
    [int]$WaitForProcessId,
    [string]$InstalledExecutable,
    [string]$UpdatePackage,
    [string]$InstalledVersion,
    [string]$PackageVersion,
    [long]$PackageSize,
    [string]$PackageSha256
)

function Get-SynthTagReleaseRepository {
    'shuizifan/SynthTag'
}

function ConvertTo-SynthTagReleaseVersion([string]$Text) {
    $version = $null
    if ($Text -cnotmatch '\Av?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\z' -or
        -not [Version]::TryParse($Text.TrimStart('v'), [ref]$version)) {
        throw '无效的 SynthTag 版本号，应为主版本.次版本.修订版本。'
    }
    $version
}

function New-SynthTagUpdateHttpClient {
    Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    [Net.Http.HttpClient]::new($handler)
}

function Copy-SynthTagUpdateResponse {
    param(
        [Uri]$Uri,
        [IO.Stream]$Destination,
        [long]$MaximumBytes,
        [long]$ExpectedBytes = -1,
        [int]$TimeoutSeconds = 12,
        [switch]$AllowNotFound,
        [switch]$AllowAssetRedirect
    )

    $client = New-SynthTagUpdateHttpClient
    $timeout = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds($TimeoutSeconds))
    try {
        for ($redirects = 0; $redirects -le 4; $redirects++) {
            $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Get, $Uri)
            $response = $null
            try {
                $request.Headers.UserAgent.ParseAdd('SynthTag/1.0')
                if (-not $AllowAssetRedirect) {
                    $request.Headers.Accept.ParseAdd('application/vnd.github+json')
                    [void]$request.Headers.TryAddWithoutValidation('X-GitHub-Api-Version', '2022-11-28')
                }
                try {
                    $response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $timeout.Token).GetAwaiter().GetResult()
                } catch {
                    if ($timeout.IsCancellationRequested) { throw '连接 SynthTag 更新服务超时，请稍后重试。' }
                    throw '无法连接 SynthTag 更新服务，请检查网络后重试。'
                }

                $status = [int]$response.StatusCode
                if ($status -eq 404 -and $AllowNotFound) { return $status }
                if ($AllowAssetRedirect -and $status -in 301, 302, 303, 307, 308) {
                    $next = $response.Headers.Location
                    if ($null -eq $next -or -not $next.IsAbsoluteUri -or $next.Scheme -ne 'https' -or
                        -not $next.IsDefaultPort -or $next.UserInfo -or $next.Fragment -or
                        $next.Host -notin 'release-assets.githubusercontent.com', 'objects.githubusercontent.com') {
                        throw '下载地址跳转到未经验证的位置。'
                    }
                    $Uri = $next
                    continue
                }
                if ($status -ne 200) { throw "SynthTag 更新服务返回 HTTP $status。请稍后重试。" }

                # An availability check needs only the status and has no body destination.
                if ($null -eq $Destination) { return $status }
                if ($null -eq $response.Content) { throw 'SynthTag 更新服务返回了空响应。' }
                $length = $response.Content.Headers.ContentLength
                if ($null -ne $length -and ($length -gt $MaximumBytes -or ($ExpectedBytes -ge 0 -and $length -ne $ExpectedBytes))) {
                    throw '更新数据大小与预期不符。'
                }
                $reader = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
                $buffer = New-Object byte[] 65536
                $total = 0L
                while ($true) {
                    try {
                        $task = $reader.ReadAsync($buffer, 0, $buffer.Length, $timeout.Token)
                        $task.Wait($timeout.Token)
                        $count = $task.Result
                    } catch {
                        if ($timeout.IsCancellationRequested) { throw '读取 SynthTag 更新数据超时，请稍后重试。' }
                        throw '读取 SynthTag 更新数据时连接中断，请重试。'
                    }
                    if ($count -eq 0) { break }
                    $total += $count
                    if ($total -gt $MaximumBytes) { throw '更新数据超过允许的大小。' }
                    $Destination.Write($buffer, 0, $count)
                }
                if ($ExpectedBytes -ge 0 -and $total -ne $ExpectedBytes) { throw '更新文件下载不完整，请重试。' }
                return $status
            } finally {
                if ($null -ne $response) { $response.Dispose() }
                $request.Dispose()
            }
        }
        throw '更新文件的下载跳转次数过多。'
    } finally {
        $timeout.Dispose()
        $client.Dispose()
    }
}

function Get-SynthTagUpdate {
    param([Parameter(Mandatory)][string]$CurrentVersion)

    $current = ConvertTo-SynthTagReleaseVersion $CurrentVersion
    $repo = Get-SynthTagReleaseRepository
    $api = "https://api.github.com/repos/$repo"
    $payload = [IO.MemoryStream]::new()
    try {
        $status = Copy-SynthTagUpdateResponse -Uri "$api/releases/latest" -Destination $payload -MaximumBytes 1MB -AllowNotFound
        if ($status -eq 404) {
            # GitHub returns 404 for both an empty public feed and an inaccessible repository.
            Copy-SynthTagUpdateResponse -Uri $api | Out-Null
            return [PSCustomObject]@{ Status = 'NoRelease'; Version = $null }
        }
        try {
            $release = [Text.Encoding]::UTF8.GetString($payload.ToArray()) | ConvertFrom-Json -ErrorAction Stop
        } catch { throw 'SynthTag 发布信息无法读取，请稍后重试。' }
    } finally { $payload.Dispose() }

    if ($release.draft -isnot [bool] -or $release.prerelease -isnot [bool] -or $release.draft -or $release.prerelease) {
        throw 'SynthTag 更新服务未返回正式发布版本。'
    }
    $tag = [string]$release.tag_name
    $version = ConvertTo-SynthTagReleaseVersion $tag
    if ($version -le $current) {
        return [PSCustomObject]@{ Status = 'Current'; Version = $version.ToString() }
    }
    $assets = @($release.assets | Where-Object { $_.name -ceq 'SynthTag.exe' -and $_.state -ceq 'uploaded' })
    $downloadUri = "https://github.com/$repo/releases/download/$tag/SynthTag.exe"
    if ($assets.Count -ne 1 -or $assets[0].browser_download_url -ine $downloadUri) {
        throw '该版本未提供有效的 SynthTag.exe 下载。请稍后重试。'
    }
    $asset = $assets[0]
    if ([string]$asset.digest -notmatch '\Asha256:([0-9a-fA-F]{64})\z') {
        throw '该版本缺少有效的 SHA-256 校验值。'
    }
    $sha256 = $Matches[1].ToLowerInvariant()
    if ([string]$asset.size -cnotmatch '\A[0-9]{1,9}\z' -or [long]$asset.size -lt 128 -or [long]$asset.size -gt 256MB) {
        throw '该版本的更新文件大小不符合预期。'
    }
    [PSCustomObject]@{
        Status = 'Available'
        Version = $version.ToString()
        Tag = $tag
        ReleaseUrl = "https://github.com/$repo/releases/tag/$tag"
        DownloadUri = $downloadUri
        Sha256 = $sha256
        Size = [long]$asset.size
    }
}

function Get-SynthTagPackageVersion([IO.Stream]$Stream) {
    # The launcher and packer define this layout in build/launcher.c and build/make_payload.py.
    $invalidPackage = '下载文件不是有效的 SynthTag Windows 程序。'
    $reader = [IO.BinaryReader]::new($Stream, [Text.Encoding]::UTF8, $true)
    try {
        $footerOffset = $Stream.Length - 16L
        if ($footerOffset -le 64 -or $reader.ReadUInt16() -ne 0x5a4d) { throw $invalidPackage }
        $Stream.Position = 0x3c
        $peOffset = $reader.ReadUInt32()
        if ($peOffset -lt 64 -or $peOffset -gt $footerOffset - 4) { throw $invalidPackage }
        $Stream.Position = $peOffset
        if ($reader.ReadUInt32() -ne 0x00004550) { throw $invalidPackage }

        $Stream.Position = $footerOffset
        if ([Text.Encoding]::ASCII.GetString($reader.ReadBytes(8)) -cne 'AITAGPK1') { throw $invalidPackage }
        $payloadOffset = $reader.ReadInt64()
        if ($payloadOffset -lt $peOffset + 4 -or $payloadOffset -ge $footerOffset) { throw $invalidPackage }
        $Stream.Position = $payloadOffset
        $versionText = $null
        while ($Stream.Position -lt $footerOffset) {
            if ($footerOffset - $Stream.Position -lt 12) { throw $invalidPackage }
            $nameLength = $reader.ReadUInt32()
            if ($nameLength -lt 1 -or $nameLength -gt 4096 -or $nameLength -gt $footerOffset - $Stream.Position - 8) {
                throw $invalidPackage
            }
            $name = [Text.Encoding]::UTF8.GetString($reader.ReadBytes($nameLength))
            $size = $reader.ReadInt64()
            if ($size -lt 0 -or $size -gt $footerOffset - $Stream.Position) { throw $invalidPackage }
            if ($name -ceq 'VERSION') {
                if ($size -lt 5 -or $size -gt 64 -or $null -ne $versionText) { throw $invalidPackage }
                $versionText = [Text.Encoding]::UTF8.GetString($reader.ReadBytes([int]$size)).Trim([char]0xfeff, [char]13, [char]10, [char]32)
            } else {
                $Stream.Position += $size
            }
        }
        if ($null -eq $versionText) { throw $invalidPackage }
        ConvertTo-SynthTagReleaseVersion $versionText
    } finally { $reader.Dispose() }
}

function Assert-SynthTagUpdateFile([string]$Path, [long]$Size, [string]$Sha256, [Version]$Version) {
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    $hasher = [Security.Cryptography.SHA256]::Create()
    try {
        if ($stream.Length -ne $Size) { throw '更新文件大小与发布信息不符。' }
        $actual = [BitConverter]::ToString($hasher.ComputeHash($stream)).Replace('-', '')
        if ($actual -ine $Sha256) { throw '更新文件的 SHA-256 校验失败，请重新下载。' }
        $stream.Position = 0
        if ((Get-SynthTagPackageVersion $stream) -ne $Version) { throw '下载文件的版本与发布版本不符。' }
    } finally {
        $hasher.Dispose()
        $stream.Dispose()
    }
}

function Save-SynthTagUpdate {
    param(
        [Parameter(Mandatory)]$Update,
        [Parameter(Mandatory)][string]$DestinationDirectory
    )

    $version = ConvertTo-SynthTagReleaseVersion $Update.Version
    $tag = [string]$Update.Tag
    $repo = Get-SynthTagReleaseRepository
    $downloadUri = "https://github.com/$repo/releases/download/$tag/SynthTag.exe"
    $hash = [string]$Update.Sha256
    if ($Update.Status -ne 'Available' -or (ConvertTo-SynthTagReleaseVersion $tag) -ne $version -or
        $Update.DownloadUri -ine $downloadUri -or $hash -cnotmatch '\A[0-9a-fA-F]{64}\z' -or
        [string]$Update.Size -cnotmatch '\A[0-9]{1,9}\z' -or [long]$Update.Size -lt 128 -or [long]$Update.Size -gt 256MB) {
        throw '该更新的下载信息无效，请重新检查更新。'
    }
    $size = [long]$Update.Size
    $directory = [IO.Directory]::CreateDirectory($DestinationDirectory).FullName
    $destination = [IO.Path]::Combine($directory, "SynthTag-$version.exe")
    $id = [Guid]::NewGuid().ToString('N')
    if ([IO.File]::Exists($destination)) {
        try {
            Assert-SynthTagUpdateFile $destination $size $hash $version
            return $destination
        } catch {
            $destination = [IO.Path]::Combine($directory, "SynthTag-$version-$($id.Substring(0, 8)).exe")
        }
    }

    $partialPath = [IO.Path]::Combine($directory, ".SynthTag-$id.download")
    try {
        $output = [IO.File]::Open($partialPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            Copy-SynthTagUpdateResponse -Uri $downloadUri -Destination $output -MaximumBytes $size -ExpectedBytes $size -TimeoutSeconds 180 -AllowAssetRedirect | Out-Null
            $output.Flush($true)
        } finally { $output.Dispose() }
        Assert-SynthTagUpdateFile $partialPath $size $hash $version
        # Preserve Windows' normal zone handling on filesystems that support alternate data streams.
        if ($env:OS -eq 'Windows_NT') {
            try { [IO.File]::WriteAllText("${partialPath}:Zone.Identifier", "[ZoneTransfer]`r`nZoneId=3`r`nHostUrl=$downloadUri`r`n") } catch {}
        }
        try {
            [IO.File]::Move($partialPath, $destination)
        } catch [IO.IOException] {
            if (-not [IO.File]::Exists($destination)) { throw }
            Assert-SynthTagUpdateFile $destination $size $hash $version
        }
        $destination
    } finally {
        if ([IO.File]::Exists($partialPath)) { [IO.File]::Delete($partialPath) }
    }
}

function Start-SynthTagUpdateInstaller {
    param([string]$Executable, [string]$DownloadedPackage, [string]$CurrentVersion, $Update)

    $executable = [IO.Path]::GetFullPath($Executable)
    $downloadedPackage = [IO.Path]::GetFullPath($DownloadedPackage)
    $current = ConvertTo-SynthTagReleaseVersion $CurrentVersion
    $next = ConvertTo-SynthTagReleaseVersion $Update.Version
    $size = [long]$Update.Size
    $hash = [string]$Update.Sha256
    if ($next -le $current -or $hash -notmatch '\A[0-9a-fA-F]{64}\z' -or $size -lt 128 -or $size -gt 256MB) {
        throw '更新信息无效，请重新检查更新。'
    }

    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $start.Arguments = ('-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "{0}" ' +
        '-WaitForProcessId {1} -InstalledExecutable "{2}" -UpdatePackage "{3}" -InstalledVersion {4} -PackageVersion {5} -PackageSize {6} -PackageSha256 {7}') -f
        $PSCommandPath, $PID, $executable, $downloadedPackage, $current, $next, $size, $hash
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $installer = [Diagnostics.Process]::Start($start)
    $installer.Dispose()
}

function Open-SynthTagUpdatedExecutable([string]$Path) {
    $start = [Diagnostics.ProcessStartInfo]::new($Path)
    $start.WorkingDirectory = [IO.Path]::GetDirectoryName($Path)
    $start.UseShellExecute = $true
    $process = [Diagnostics.Process]::Start($start)
    try {
        if ($process.WaitForExit(30000) -and $process.ExitCode -ne 0) {
            throw "新版启动失败（错误码 $($process.ExitCode)）。"
        }
    } finally { $process.Dispose() }
}

function Install-SynthTagUpdate {
    param([string]$Executable, [string]$DownloadedPackage, [Version]$CurrentVersion, [Version]$NextVersion, [long]$Size, [string]$Sha256)

    if ($NextVersion -le $CurrentVersion -or $Sha256 -notmatch '\A[0-9a-fA-F]{64}\z' -or $Size -lt 128 -or $Size -gt 256MB) {
        throw '更新信息无效，请重新检查更新。'
    }
    $executable = [IO.Path]::GetFullPath($Executable)
    if ([IO.Path]::GetExtension($executable) -ine '.exe' -or
        $executable -ieq [IO.Path]::GetFullPath($DownloadedPackage)) {
        throw '无法确认旧版程序的位置。'
    }
    $folder = [IO.Path]::GetDirectoryName($executable)
    $lockPath = Join-Path $folder '.synthtag-update.lock'
    $lock = [IO.FileStream]::new($lockPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite,
        [IO.FileShare]::None, 4096, [IO.FileOptions]::DeleteOnClose)
    $id = [Guid]::NewGuid().ToString('N')
    $staged = Join-Path $folder ".SynthTag-$id.update"
    $backup = Join-Path $folder "SynthTag-previous-$id.exe"
    $replaced = $false
    try {
        $currentFile = [IO.File]::OpenRead($executable)
        try {
            if ((Get-SynthTagPackageVersion $currentFile) -ne $CurrentVersion) {
                throw '原路径上的程序版本已变化。请从原快捷方式重新打开后检查更新。'
            }
        } finally { $currentFile.Dispose() }

        [IO.File]::Copy($DownloadedPackage, $staged)
        $stageFile = [IO.File]::Open($staged, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $stageFile.Flush($true) } finally { $stageFile.Dispose() }
        Assert-SynthTagUpdateFile $staged $Size $Sha256 $NextVersion
        [IO.File]::Replace($staged, $executable, $backup)
        $replaced = $true
        Open-SynthTagUpdatedExecutable $executable
        try { [IO.File]::Delete($backup) } catch { }
    } catch {
        $failure = $_
        if ([IO.File]::Exists($backup)) {
            try {
                if (-not [IO.File]::Exists($executable)) { [IO.File]::Move($backup, $executable) }
                elseif ($replaced) { [IO.File]::Replace($backup, $executable, $staged) }
            } catch { throw "更新失败，旧版备份保存在以下位置。`n$backup`n$($failure.Exception.Message)`n$($_.Exception.Message)" }
        }
        throw $failure
    } finally {
        try { [IO.File]::Delete($staged) } catch { }
        $lock.Dispose()
    }
}

if ($WaitForProcessId -gt 0) {
    $ErrorActionPreference = 'Stop'
    try {
        $parent = $null
        try { $parent = [Diagnostics.Process]::GetProcessById($WaitForProcessId) } catch [ArgumentException] { }
        if ($parent) {
            try {
                if (-not $parent.WaitForExit(30000)) { throw '旧版程序尚未退出，请关闭后重试。' }
            } finally { $parent.Dispose() }
        }
        Install-SynthTagUpdate -Executable $InstalledExecutable -DownloadedPackage $UpdatePackage `
            -CurrentVersion (ConvertTo-SynthTagReleaseVersion $InstalledVersion) -NextVersion (ConvertTo-SynthTagReleaseVersion $PackageVersion) `
            -Size $PackageSize -Sha256 $PackageSha256
    } catch {
        Add-Type -AssemblyName System.Windows.Forms
        $message = "无法完成更新。请检查原程序所在目录的写入权限，或关闭旧版后手动替换。`n$($_.Exception.Message)`n`n已下载的新版位于`n$UpdatePackage"
        [Windows.Forms.MessageBox]::Show($message,'SynthTag 更新失败','OK','Error') | Out-Null
        exit 1
    }
}
