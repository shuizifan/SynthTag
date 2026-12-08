# Windows PowerShell 5.1 compatible. Set the repository before packaging if the release channel moves.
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
