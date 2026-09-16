# Builds the portable Manta Monitor package.
#
#   pwsh -File win/build/package.ps1                 # default: folder layout
#   pwsh -File win/build/package.ps1 -Layout single  # one .exe
#   pwsh -File win/build/package.ps1 -Layout all     # both, for comparison
#
# Unzip anywhere and run. No installer, no admin, no service. Everything the
# app writes goes in data\ beside the exe, so the whole thing still travels on
# a USB stick and an upgrade never touches your settings.
#
# Layouts
#   folder  Manta Monitor.exe + app\   - 2 items. Dependencies resolve out of
#                                        app\ through Bundle.cs.
#   single  Manta Monitor.exe          - 1 item. Payload embedded as resources;
#                                        WebView2Loader.dll is native and gets
#                                        written to data\ on first run.
#   flat    everything beside the exe  - what shipped before; kept because it
#                                        is the layout the dev build uses.

param(
    [string]$Configuration = 'Release',
    [ValidateSet('folder', 'single', 'flat', 'all')]
    [string]$Layout = 'folder'
)

$ErrorActionPreference = 'Stop'
$root   = Split-Path -Parent $PSScriptRoot          # win/
$repo   = Split-Path -Parent $root
$proj   = Join-Path $root 'src/MantaMonitor/MantaMonitor.csproj'
$outDir = Join-Path $root 'dist'

if (-not (Test-Path (Join-Path $PSScriptRoot 'icon.ico'))) {
    Write-Host 'generating icon...'
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'make-icon.ps1')
}

# Ship only what the app needs. Everything below is either developer output or
# runtime state that must not be baked into a release - settings.json in
# particular would hand every user the packager's configuration, which is the
# mistake the Electron build made by shipping the developer's LHM config.
$skipFiles = @('*.pdb', 'settings.json', 'sensors.txt', 'protocol-check.txt',
               'send-test.txt', '*.log')
$skipDirs  = @('logs', 'webview-data', 'data')

function Build-One([string]$mode) {
    $bundle = if ($mode -eq 'single') { 'single' } else { 'folder' }
    Write-Host ''
    Write-Host "=== $mode ==="
    Write-Host 'building...'

    # Force a recompile: the two variants differ only by a property, and MSBuild
    # will happily reuse the other one's assembly if the timestamps look fine.
    & dotnet build $proj -c $Configuration -v minimal -p:Bundle=$bundle --no-incremental | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "build failed ($mode)" }

    $bin = Join-Path $root "src/MantaMonitor/bin/$Configuration/net48"

    # Gate the release on the protocol vectors. A build that cannot reproduce
    # protocol/test-vectors.json must not be handed to anyone.
    Write-Host 'protocol conformance...'
    Remove-Item (Join-Path $bin 'data/protocol-check.txt') -ErrorAction SilentlyContinue
    $p = Start-Process -FilePath (Join-Path $bin 'Manta Monitor.exe') `
                       -ArgumentList '--check-protocol' -Wait -PassThru -WindowStyle Hidden
    $check = Join-Path $bin 'data/protocol-check.txt'
    if (-not (Test-Path $check)) { throw 'protocol check produced no result' }
    $result = Get-Content $check -Raw
    if ($result -match 'FAILED' -or $p.ExitCode -ne 0) { Write-Host $result; throw "protocol conformance FAILED ($mode)" }
    Write-Host ('  ' + ($result -split "`n" | Where-Object { $_ -match 'passed' }).Trim())

    $stage = Join-Path $outDir "stage-$mode"
    if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
    New-Item -ItemType Directory -Force $stage | Out-Null

    # Where each shipped file goes, relative to the zip root.
    $payloadDir = switch ($mode) {
        'folder' { 'app' }
        'flat'   { '' }
        'single' { $null }     # nothing but the exe ships
    }

    Get-ChildItem $bin -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($bin.Length).TrimStart('\', '/')
        foreach ($d in $skipDirs)  { if ($rel -like "$d\*") { return } }
        foreach ($f in $skipFiles) { if ($_.Name -like $f)  { return } }

        $isExe = $rel -eq 'Manta Monitor.exe'
        if ($mode -eq 'single' -and -not $isExe) { return }

        # The WinForms host never loads the WPF wrapper.
        if ($_.Name -eq 'Microsoft.Web.WebView2.Wpf.dll') { return }
        # Either copy of the native loader works; one is enough. Keep the flat
        # one and drop runtimes\, which removes a folder from the top level.
        if ($rel -like 'runtimes\*') { return }

        $dest = if ($isExe -or $payloadDir -eq '') { Join-Path $stage $rel }
                else { Join-Path $stage (Join-Path $payloadDir $rel) }
        New-Item -ItemType Directory -Force (Split-Path -Parent $dest) | Out-Null
        Copy-Item $_.FullName $dest
    }

    if ($mode -ne 'single') {
        $to = if ($payloadDir) { Join-Path $stage $payloadDir } else { $stage }
        New-Item -ItemType Directory -Force $to | Out-Null
        Copy-Item (Join-Path $repo 'LICENSE') $to -ErrorAction SilentlyContinue
        Copy-Item (Join-Path $repo 'THIRD-PARTY-NOTICES.md') $to -ErrorAction SilentlyContinue
    }

    $ver = (Get-Item (Join-Path $stage 'Manta Monitor.exe')).VersionInfo.FileVersion
    $suffix = if ($mode -eq 'folder') { '' } else { "-$mode" }
    $zip = Join-Path $outDir "MantaMonitor-$ver-win-x64$suffix.zip"
    if (Test-Path $zip) { Remove-Item $zip }
    Compress-Archive -Path "$stage\*" -DestinationPath $zip -CompressionLevel Optimal

    $unpacked = (Get-ChildItem $stage -Recurse -File | Measure-Object Length -Sum).Sum
    $top = (Get-ChildItem $stage).Count
    Write-Host ''
    Write-Host ('  top level : {0} item(s)  -> {1}' -f $top, (((Get-ChildItem $stage).Name) -join ', '))
    Write-Host ('  files     : {0}' -f (Get-ChildItem $stage -Recurse -File).Count)
    Write-Host ('  unpacked  : {0:N1} MB' -f ($unpacked / 1MB))
    Write-Host ('  zip       : {0:N1} MB  {1}' -f ((Get-Item $zip).Length / 1MB), $zip)
}

$modes = if ($Layout -eq 'all') { @('folder', 'single') } else { @($Layout) }
foreach ($m in $modes) { Build-One $m }
