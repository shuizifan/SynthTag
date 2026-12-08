param(
    [string]$OutputPath,
    [string]$ZigPath,
    [switch]$TestPackaging
)

$ErrorActionPreference = 'Stop'
$source = Split-Path -Parent $PSScriptRoot
$pythonCommand = Get-Command python -CommandType Application -ErrorAction SilentlyContinue |
    Where-Object { $_.Source -notlike '*\Microsoft\WindowsApps\*' } |
    Select-Object -First 1
if (-not $pythonCommand) { throw 'Python 3 is required. Install it and add it to PATH.' }
$python = $pythonCommand.Source
if (-not $OutputPath) { $OutputPath = Join-Path $source 'SynthTag.exe' }
if (-not [IO.Path]::IsPathRooted($OutputPath)) { $OutputPath = Join-Path (Get-Location).ProviderPath $OutputPath }
$OutputPath = [IO.Path]::GetFullPath($OutputPath)
$null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($OutputPath))

$zigArgs = @()
if (-not $ZigPath) {
    $zig = Get-Command zig -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($zig) { $ZigPath = $zig.Source }
    else { $ZigPath = $python; $zigArgs = @('-m', 'ziglang') }
}

$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([char]'\')
$scratch = [IO.Directory]::CreateDirectory((Join-Path $tempRoot ('SynthTag-build-' + [guid]::NewGuid().ToString('N')))).FullName
try {
    $resource = Join-Path $scratch 'app.res'
    $launcher = Join-Path $scratch 'launcher.exe'
    & $ZigPath @zigArgs rc (Join-Path $PSScriptRoot 'app.rc') $resource
    if ($LASTEXITCODE -ne 0) { throw 'Failed to compile the version and icon resources.' }
    & $ZigPath @zigArgs cc -target x86_64-windows-gnu -O2 -s '-Wl,--subsystem,windows' -o $launcher (Join-Path $PSScriptRoot 'launcher.c') $resource -lbcrypt
    if ($LASTEXITCODE -ne 0) { throw 'Failed to compile the SynthTag launcher.' }
    if ($TestPackaging) {
        & $python -B (Join-Path $PSScriptRoot 'test_packaging.py') $launcher
        if ($LASTEXITCODE -ne 0) { throw 'SynthTag packaging tests failed.' }
    }
    & $python (Join-Path $PSScriptRoot 'make_payload.py') $launcher $OutputPath $source
    if ($LASTEXITCODE -ne 0) { throw 'Failed to assemble SynthTag.exe.' }
} finally {
    $entry = Get-Item -LiteralPath $scratch
    if ($entry.Parent.FullName -ine $tempRoot -or $entry.Name -notmatch '^SynthTag-build-[0-9a-f]{32}$' -or
        ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Unexpected build scratch directory: $scratch"
    }
    Remove-Item -LiteralPath $scratch -Recurse -Force
}
