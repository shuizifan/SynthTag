$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\fast-metadata.ps1')

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Read-Metadata([string]$Path) {
    $output = & $exifTool -j -ImageDataHash -api 'ImageHashType=SHA256' -XMP-dc:Subject -XMP-dc:Title -Artist $Path
    Assert-True ($LASTEXITCODE -eq 0) 'Could not read fixture metadata.'
    return ($output | Out-String | ConvertFrom-Json)
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('SynthTag-fast-metadata-' + [guid]::NewGuid().ToString('N'))
$exifTool = Join-Path $PSScriptRoot '..\exiftool_bin\exiftool.exe'
$tag = 'contains-synthetic-performer'
$original = Join-Path $testRoot 'original.jpg'
$fresh = Join-Path $testRoot 'fresh.jpg'
$readOnly = Join-Path $testRoot 'read-only-xmp.jpg'
$staged = Join-Path $testRoot 'staged.jpg'
$fallback = Join-Path $testRoot 'fallback.jpg'
$seed = Join-Path $testRoot 'existing-subject.txt'
$previousConsoleEncoding = [Console]::OutputEncoding

try {
    [void][IO.Directory]::CreateDirectory($testRoot)
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    Add-Type -AssemblyName System.Drawing
    $bitmap = New-Object Drawing.Bitmap(8, 8)
    try {
        $bitmap.SetPixel(2, 3, [Drawing.Color]::Red)
        $bitmap.Save($fresh, [Drawing.Imaging.ImageFormat]::Jpeg)
    } finally { $bitmap.Dispose() }
    [IO.File]::Copy($fresh, $original)
    $existingSubject = ([string][char]0x4fdd + [char]0x7559 + [char]::ConvertFromUtf32(0x1f642) + ' & previous')
    [IO.File]::WriteAllText($seed, $existingSubject, [Text.UTF8Encoding]::new($false))
    $null = & $exifTool -overwrite_original "-XMP-dc:Subject<=$seed" '-XMP-dc:Title=Existing title' '-EXIF:Artist=Existing artist' $original
    Assert-True ($LASTEXITCODE -eq 0) 'Could not seed fixture metadata.'

    $originalHash = (Get-FileHash -LiteralPath $original).Hash
    $before = Read-Metadata $original
    $patch = Get-FastMetadataPatch -OriginalPath $original -StagedPath $staged -Mode add -Tag $tag
    Assert-True ($null -ne $patch -and $patch.Offset -is [long] -and $patch.Length -is [int]) 'Expected typed patch for writable, padded JPEG XMP.'
    Assert-True ($patch.Offset -gt 0 -and $patch.Length -gt 0) 'Expected a nonempty patch inside the JPEG.'
    Assert-True ((Get-FileHash -LiteralPath $original).Hash -eq $originalHash) 'Candidate generation changed the original file.'

    $originalBytes = [IO.File]::ReadAllBytes($original)
    $stagedBytes = [IO.File]::ReadAllBytes($staged)
    Assert-True ($originalBytes.Length -eq $stagedBytes.Length) 'Candidate must preserve file length.'
    $from = $patch.Offset
    $to = $from + $patch.Length - 1
    Assert-True ($originalBytes[$from] -ne $stagedBytes[$from] -and $originalBytes[$to] -ne $stagedBytes[$to]) 'Patch reports its actual changed byte range.'
    for ($i = 0; $i -lt $originalBytes.Length; $i++) {
        if ($i -lt $from -or $i -gt $to) {
            Assert-True ($originalBytes[$i] -eq $stagedBytes[$i]) "Changed byte outside the patch at $i."
        }
    }

    $after = Read-Metadata $staged
    Assert-True ($before.ImageDataHash -and $before.ImageDataHash -eq $after.ImageDataHash) 'JPEG image hash changed.'
    Assert-True ($after.Subject.Count -eq 2 -and $after.Subject[0] -ceq $existingSubject -and $after.Subject[1] -eq $tag) 'Candidate must append one tag and preserve existing subjects.'
    Assert-True ($after.Title -eq $before.Title -and $after.Artist -eq $before.Artist) 'Candidate changed unrelated metadata.'
    Write-Output ('PASS: padded JPEG candidate preserves source and media, changes {0} bytes' -f $patch.Length)

    $writeFlag = "<?xpacket end='"
    $trailer = [Text.Encoding]::ASCII.GetString($originalBytes).IndexOf($writeFlag + "w'?>", [StringComparison]::Ordinal)
    Assert-True ($trailer -ge 0) 'Fixture must contain a writable XMP trailer.'
    $readOnlyBytes = [byte[]]$originalBytes.Clone()
    $readOnlyBytes[$trailer + $writeFlag.Length] = [byte][char]'r'
    [IO.File]::WriteAllBytes($readOnly, $readOnlyBytes)
    foreach ($case in @(@($fresh, 'add'), @($readOnly, 'add'), @($original, 'remove'), @($original, 'normalize'), @($staged, 'add'))) {
        $result = Get-FastMetadataPatch -OriginalPath $case[0] -StagedPath $fallback -Mode $case[1] -Tag $tag
        Assert-True ($null -eq $result -and -not [IO.File]::Exists($fallback)) ('Unsupported or duplicate case must leave no stage: ' + $case[1])
    }
    $result = Get-FastMetadataPatch -OriginalPath $original -StagedPath $fallback -Mode add -Tag ('x' * 8192)
    Assert-True ($null -eq $result -and -not [IO.File]::Exists($fallback)) 'Insufficient padding must leave no stage.'

    [IO.File]::WriteAllText($fallback, 'existing staged contents')
    $result = Get-FastMetadataPatch -OriginalPath $original -StagedPath $fallback -Mode add -Tag $tag
    Assert-True ($null -eq $result -and [IO.File]::ReadAllText($fallback) -eq 'existing staged contents') 'An existing stage must remain intact.'
    Write-Output 'PASS: unsupported candidates leave the staging path untouched'
} finally {
    [Console]::OutputEncoding = $previousConsoleEncoding
    foreach ($path in @($original, $fresh, $readOnly, $staged, $fallback, $seed)) { [IO.File]::Delete($path) }
    if ([IO.Directory]::Exists($testRoot)) { [IO.Directory]::Delete($testRoot) }
}
