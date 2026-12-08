$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http
$compilerOptions = if ($PSVersionTable.PSEdition -eq 'Desktop') { @{ ReferencedAssemblies = 'System.Net.Http' } } else { @{} }
Add-Type @compilerOptions -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

public sealed class SynthTagUpdateTestHandler : HttpMessageHandler {
    public readonly Queue<HttpResponseMessage> Responses = new Queue<HttpResponseMessage>();
    public readonly List<Uri> Requests = new List<Uri>();

    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
        Requests.Add(request.RequestUri);
        return Task.FromResult(Responses.Dequeue());
    }
}
'@

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}

function Assert-Throws([scriptblock]$Action, [string]$Message, [string]$ErrorPattern = '.') {
    try { & $Action | Out-Null } catch {
        Assert-True ($_.Exception.Message -match $ErrorPattern) "$Message (received: $($_.Exception.Message))"
        return
    }
    throw "ASSERTION FAILED: $Message"
}

$updaterFile = Join-Path $PSScriptRoot '..\updater.ps1'
Assert-True (Test-Path -LiteralPath $updaterFile) 'Updater exists beside the app.'
. $updaterFile

function New-SynthTagUpdateHttpClient {
    [Net.Http.HttpClient]::new($script:updateHandler, $false)
}

function Reset-UpdateResponses {
    if ($null -ne $script:updateHandler) { $script:updateHandler.Dispose() }
    $script:updateHandler = [SynthTagUpdateTestHandler]::new()
}

function Add-Response([int]$StatusCode, [byte[]]$Body, [string]$Location) {
    $response = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]$StatusCode)
    if ($null -ne $Body) { $response.Content = [Net.Http.ByteArrayContent]::new($Body) }
    if ($Location) { $response.Headers.Location = [Uri]$Location }
    $script:updateHandler.Responses.Enqueue($response)
}

function New-TestPackage([string]$Version) {
    $bytes = New-Object byte[] 256
    $bytes[0] = 0x4d
    $bytes[1] = 0x5a
    $bytes[0x3c] = 0x80
    $bytes[0x80] = 0x50
    $bytes[0x81] = 0x45
    $stream = [IO.MemoryStream]::new()
    $writer = [IO.BinaryWriter]::new($stream)
    try {
        $writer.Write($bytes)
        $name = [Text.Encoding]::ASCII.GetBytes('VERSION')
        $value = [Text.Encoding]::ASCII.GetBytes("$Version`n")
        $writer.Write([int]$name.Length)
        $writer.Write($name)
        $writer.Write([long]$value.Length)
        $writer.Write($value)
        $writer.Write([Text.Encoding]::ASCII.GetBytes('AITAGPK1'))
        $writer.Write([long]$bytes.Length)
        return ,($stream.ToArray())
    } finally {
        $writer.Dispose()
    }
}

function Get-BytesSha256([byte[]]$Bytes) {
    $hasher = [Security.Cryptography.SHA256]::Create()
    try {
        [BitConverter]::ToString($hasher.ComputeHash($Bytes)).Replace('-', '').ToLowerInvariant()
    } finally { $hasher.Dispose() }
}

$repo = Get-SynthTagReleaseRepository
$expectedApi = "https://api.github.com/repos/$repo/releases/latest"
$expectedDownload = "https://github.com/$repo/releases/download/v1.10.2/SynthTag.exe"
$expectedRelease = "https://github.com/$repo/releases/tag/v1.10.2"
$cdn = 'https://release-assets.githubusercontent.com/github-production-release-asset/example?token=test-signature'
$testPackage = New-TestPackage '1.10.2'
$digest = Get-BytesSha256 $testPackage
$asset = [ordered]@{
    name = 'SynthTag.exe'
    state = 'uploaded'
    browser_download_url = $expectedDownload
    size = $testPackage.Length
    digest = "sha256:$digest"
}
$release = [ordered]@{
    tag_name = 'v1.10.2'
    draft = $false
    prerelease = $false
    assets = @($asset)
}
function Add-ReleaseResponse {
    Add-Response 200 ([Text.Encoding]::UTF8.GetBytes(($release | ConvertTo-Json -Depth 8 -Compress)))
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('SynthTag-update-test-' + [Guid]::NewGuid().ToString('N'))
try {
    Reset-UpdateResponses
    Add-ReleaseResponse
    $update = Get-SynthTagUpdate -CurrentVersion '1.9.9'
    Assert-True ($update.Status -eq 'Available' -and $update.Version -eq '1.10.2') 'Compares release version components numerically.'
    Assert-True ($update.Sha256 -ceq $digest -and $update.Size -eq $testPackage.Length) 'Carries the trusted digest and file length.'
    Assert-True ($update.ReleaseUrl -ceq $expectedRelease -and $update.DownloadUri -ceq $expectedDownload) 'Builds URLs from the public channel.'
    Assert-True ($script:updateHandler.Requests.Count -eq 1 -and $script:updateHandler.Requests[0].AbsoluteUri -ceq $expectedApi) 'Reads the official latest release API only.'

    Reset-UpdateResponses
    Add-ReleaseResponse
    Assert-True ((Get-SynthTagUpdate '1.10.2').Status -eq 'Current') 'An equal release is current.'
    Add-ReleaseResponse
    Assert-True ((Get-SynthTagUpdate '1.11.0').Status -eq 'Current') 'An older release is never offered.'
    Assert-Throws { Get-SynthTagUpdate '1.1.0-beta' } 'Rejects invalid local versions.'

    Reset-UpdateResponses
    Add-Response 404
    Add-Response 200
    Assert-True ((Get-SynthTagUpdate '1.0.0').Status -eq 'NoRelease') 'An existing public channel can have no release yet.'
    Assert-True ($script:updateHandler.Requests[1].AbsoluteUri -ceq "https://api.github.com/repos/$repo") 'Checks repository availability after a 404.'
    Add-Response 404
    Add-Response 404
    Assert-Throws { Get-SynthTagUpdate '1.0.0' } 'Distinguishes an unavailable channel from an empty one.' '404'
    Add-Response 403
    Assert-Throws { Get-SynthTagUpdate '1.0.0' } 'Distinguishes a remote HTTP error from an empty channel.' '403'
    Add-Response 302 -Location 'https://example.com/releases/latest'
    Assert-Throws { Get-SynthTagUpdate '1.0.0' } 'Does not follow redirects from the release API.' '302'

    Reset-UpdateResponses
    $release.prerelease = $true
    Add-ReleaseResponse
    Assert-Throws { Get-SynthTagUpdate '1.0.0' } 'Rejects prereleases even when the endpoint returns one.'
    $release.prerelease = $false
    $release.draft = $true
    Add-ReleaseResponse
    Assert-Throws { Get-SynthTagUpdate '1.0.0' } 'Rejects draft releases.'
    $release.draft = $false
    $release.tag_name = 'v1.10.2-beta.1'
    Add-ReleaseResponse
    Assert-Throws { Get-SynthTagUpdate '1.0.0' } 'Rejects prerelease syntax in a release tag.'
    $release.tag_name = 'v1.10.2'
    $asset.digest = $null
    Add-ReleaseResponse
    Assert-Throws { Get-SynthTagUpdate '1.0.0' } 'A missing SHA-256 never enables a download.' 'SHA-256'
    $asset.digest = "sha256:$digest"
    $asset.browser_download_url = 'https://example.com/SynthTag.exe'
    Add-ReleaseResponse
    Assert-Throws { Get-SynthTagUpdate '1.0.0' } 'Rejects an executable URL outside the release channel.'
    $asset.browser_download_url = $expectedDownload

    Reset-UpdateResponses
    Add-Response 302 -Location $cdn
    Add-Response 200 $testPackage
    $saved = Save-SynthTagUpdate -Update $update -DestinationDirectory $testRoot
    Assert-True ($saved -eq (Join-Path $testRoot 'SynthTag-1.10.2.exe')) 'Returns a verified executable in the requested directory.'
    Assert-True ((Get-FileHash -LiteralPath $saved -Algorithm SHA256).Hash -ieq $digest) 'Preserves the full published executable bytes.'
    Assert-True ($script:updateHandler.Requests.Count -eq 2 -and $script:updateHandler.Requests[1].AbsoluteUri -ceq $cdn) 'Follows the expected GitHub asset CDN redirect.'
    $savedAgain = Save-SynthTagUpdate -Update $update -DestinationDirectory $testRoot
    Assert-True ($savedAgain -eq $saved -and $script:updateHandler.Requests.Count -eq 2) 'Reuses an already verified download.'

    Reset-UpdateResponses
    $differentDirectory = Join-Path $testRoot 'existing'
    [IO.Directory]::CreateDirectory($differentDirectory) | Out-Null
    $existing = Join-Path $differentDirectory 'SynthTag-1.10.2.exe'
    [IO.File]::WriteAllText($existing, 'existing user file')
    Add-Response 200 $testPackage
    $alternate = Save-SynthTagUpdate -Update $update -DestinationDirectory $differentDirectory
    Assert-True ($alternate -ne $existing -and [IO.File]::ReadAllText($existing) -eq 'existing user file') 'Preserves a conflicting existing file.'

    Reset-UpdateResponses
    $failureDirectory = Join-Path $testRoot 'failures'
    Add-Response 302 -Location 'https://example.com/asset'
    Assert-Throws { Save-SynthTagUpdate $update $failureDirectory } 'Rejects cross-site redirects.'
    Assert-True ($script:updateHandler.Requests.Count -eq 1) 'Never connects to an untrusted redirect.'
    Add-Response 302 -Location 'http://release-assets.githubusercontent.com/asset'
    Assert-Throws { Save-SynthTagUpdate $update $failureDirectory } 'Rejects a downgrade to HTTP on the approved CDN.'
    $tampered = [byte[]]$testPackage.Clone()
    $tampered[0] = 0
    Add-Response 200 $tampered
    Assert-Throws { Save-SynthTagUpdate $update $failureDirectory } 'Rejects a same-size file with modified content.' 'SHA-256'
    Add-Response 200 ([byte[]](0, 1))
    Assert-Throws { Save-SynthTagUpdate $update $failureDirectory } 'Rejects a truncated download.'
    $badPackage = $update.PSObject.Copy()
    $badPackage.Sha256 = Get-BytesSha256 $tampered
    Add-Response 200 $tampered
    Assert-Throws { Save-SynthTagUpdate $badPackage $failureDirectory } 'Rejects matching-digest bytes without a valid PE package.'
    $wrongVersion = New-TestPackage '1.11.2'
    $badPackage.Sha256 = Get-BytesSha256 $wrongVersion
    Add-Response 200 $wrongVersion
    Assert-Throws { Save-SynthTagUpdate $badPackage $failureDirectory } 'Rejects a verified binary packed with a different version.'
    Assert-True (@(Get-ChildItem -LiteralPath $failureDirectory -Force).Count -eq 0) 'Leaves neither an executable nor a partial file after failures.'

    $portableDirectory = Join-Path $testRoot 'portable app'
    $null = [IO.Directory]::CreateDirectory($portableDirectory)
    $portableExe = Join-Path $portableDirectory 'original shortcut target.exe'
    $oldPackage = New-TestPackage '1.9.9'
    $oldDigest = Get-BytesSha256 $oldPackage
    $install = @{ Executable = $portableExe; DownloadedPackage = $saved; CurrentVersion = [version]'1.9.9'
        NextVersion = [version]'1.10.2'; Size = $testPackage.Length; Sha256 = $digest }
    [IO.File]::WriteAllBytes($portableExe,$oldPackage)
    $script:attemptedRestart = $null
    $script:failRestart = $false
    function Open-SynthTagUpdatedExecutable([string]$Path) {
        $script:attemptedRestart = $Path
        Assert-SynthTagUpdateFile $Path $install.Size $install.Sha256 $install.NextVersion
        if ($script:failRestart) { throw 'Simulated launcher failure' }
    }

    $changedDownload = Join-Path $testRoot 'changed.exe'
    [IO.File]::WriteAllBytes($changedDownload,$tampered)
    $install.DownloadedPackage = $changedDownload
    Assert-Throws { Install-SynthTagUpdate @install } 'A changed download cannot replace the installed executable.' 'SHA-256'
    Assert-True ((Get-FileHash -LiteralPath $portableExe).Hash -eq $oldDigest -and -not $script:attemptedRestart) 'The existing executable was changed or restarted after a bad download.'
    $install.DownloadedPackage = $saved

    $sharingLock = [IO.File]::Open($portableExe, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try { Assert-Throws { Install-SynthTagUpdate @install } 'The installer must not bypass a lock on the target.' }
    finally { $sharingLock.Dispose() }
    Assert-True ((Get-FileHash -LiteralPath $portableExe).Hash -eq $oldDigest) 'An update under a file lock changed the original.'

    $script:failRestart = $true
    Assert-Throws { Install-SynthTagUpdate @install } 'The launcher failure must be reported.' 'Simulated launcher failure'
    Assert-True ((Get-FileHash -LiteralPath $portableExe).Hash -eq $oldDigest) 'A failed restart did not restore the original executable bytes.'

    $script:failRestart = $false
    Install-SynthTagUpdate @install
    Assert-True ($script:attemptedRestart -eq $portableExe -and (Get-FileHash -LiteralPath $portableExe).Hash -eq $digest) 'A successful update restarts the verified executable at the original shortcut path.'
    Assert-Throws { Install-SynthTagUpdate @install } 'An already replaced executable invalidates the previous update request.'
    Assert-True (@(Get-ChildItem -LiteralPath $portableDirectory -Force).Count -eq 1) 'Update left staging, lock or backup files beside the program.'

    'Updater tests passed.'
} finally {
    if ($null -ne $script:updateHandler) { $script:updateHandler.Dispose() }
    if ([IO.Directory]::Exists($testRoot)) { [IO.Directory]::Delete($testRoot, $true) }
}
