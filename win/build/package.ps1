# Builds the portable Manta Monitor package.
#
#   pwsh -File win/build/package.ps1
#
# Produces win/dist/MantaMonitor-<version>-win-x64.zip: unzip anywhere and run.
# No installer, no admin, no service. Settings and logs live beside the exe, so
# the whole thing travels on a USB stick.

param([string]$Configuration = 'Release')

$ErrorActionPreference = 'Stop'
$root    = Split-Path -Parent $PSScriptRoot          # win/
$proj    = Join-Path $root 'src/MantaMonitor/MantaMonitor.csproj'
$outDir  = Join-Path $root 'dist'
$stage   = Join-Path $outDir 'MantaMonitor'

if (-not (Test-Path (Join-Path $PSScriptRoot 'icon.ico'))) {
    Write-Host 'generating icon...'
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'make-icon.ps1')
}

Write-Host 'building...'
& dotnet build $proj -c $Configuration -v minimal | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'build failed' }

$bin = Join-Path $root "src/MantaMonitor/bin/$Configuration/net48"

# Gate the release on the protocol vectors. A build that cannot reproduce
# protocol/test-vectory.json must not be handed to anyone.
Write-Host 'protocol conformance...'
& (Join-Path $bin 'Manta Monitor.exe') --check-protocol | Out-Null
Start-Sleep -Milliseconds 800
$check = Join-Path $bin 'protocol-check.txt'
if (-not (Test-Path $check)) { throw 'protocol check produced no result' }
$result = Get-Content $check -Raw
if ($result -match 'FAILED') { Write-Host $result; throw 'protocol conformance FAILED' }
Write-Host ('  ' + ($result -split "`n" | Where-Object { $_ -match 'passed' }).Trim())

if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
New-Item -ItemType Directory -Force $stage | Out-Null

# Ship only what the app needs. Everything below is either developer output or
# runtime state that must not be baked into a release - settings.json in
# particular would hand every user the packager's configuration, which is the
# mistake the Electron build made by shipping the developer's LHM config.
$skipFiles = @('*.pdb', 'settings.json', 'sensors.txt', 'protocol-check.txt',
               'send-test.txt', '*.log')
$skipDirs  = @('logs', 'webview-data')

Get-ChildItem $bin -Recurse -File | ForEach-Object {
    $rel = $_.FullName.Substring($bin.Length).TrimStart('\', '/')
    foreach ($d in $skipDirs)  { if ($rel -like "$d\*") { return } }
    foreach ($f in $skipFiles) { if ($_.Name -like $f)  { return } }
    $dest = Join-Path $stage $rel
    New-Item -ItemType Directory -Force (Split-Path -Parent $dest) | Out-Null
    Copy-Item $_.FullName $dest
}

# The WinForms host never loads the WPF wrapper.
Remove-Item (Join-Path $stage 'Microsoft.Web.WebView2.Wpf.dll') -ErrorAction SilentlyContinue

Copy-Item (Join-Path (Split-Path -Parent $root) 'LICENSE') $stage -ErrorAction SilentlyContinue
Copy-Item (Join-Path (Split-Path -Parent $root) 'THIRD-PARTY-NOTICES.md') $stage -ErrorAction SilentlyContinue

$ver = (Get-Item (Join-Path $stage 'Manta Monitor.exe')).VersionInfo.FileVersion
$zip = Join-Path $outDir "MantaMonitor-$ver-win-x64.zip"
if (Test-Path $zip) { Remove-Item $zip }
Compress-Archive -Path "$stage\*" -DestinationPath $zip -CompressionLevel Optimal

$unpacked = (Get-ChildItem $stage -Recurse -File | Measure-Object Length -Sum).Sum
Write-Host ''
Write-Host ('  files    : {0}' -f (Get-ChildItem $stage -Recurse -File).Count)
Write-Host ('  unpacked : {0:N1} MB' -f ($unpacked / 1MB))
Write-Host ('  zip      : {0:N1} MB  {1}' -f ((Get-Item $zip).Length / 1MB), $zip)
