# Stages everything that goes to www.gridconfigurator.cn/manta into one folder,
# and zips that folder for the upload.
#
#   pwsh -File web/build-manta-page.ps1                       # Deliverable/Milestone 2.1
#   pwsh -File web/build-manta-page.ps1 -Release 'Milestone 3'
#
# Reads the release from Deliverable/<Release> and writes
# Deliverable/<Release>/web-manta plus manta-site-update-<date>.zip beside it.
#
# Upload the result as-is; the page links by relative name, so nothing needs
# editing after upload. Files are renamed to lower-case ASCII without spaces or
# parentheses: "Manta Monitor 0.2.0 (single file).zip" becomes
# %20-riddled and inconsistently encoded across servers and browsers, and the
# Steam Deck plugin URL in particular has to survive being pasted by hand into
# Decky.

param([string]$Release = 'Milestone 2.1')

$ErrorActionPreference = 'Stop'
$repo  = Split-Path -Parent $PSScriptRoot
$del   = Join-Path (Join-Path $repo 'Deliverable') $Release
$out   = Join-Path $del 'web-manta'
$zip   = Join-Path $del ('manta-site-update-' + (Get-Date -Format 'yyyy-MM-dd') + '.zip')

if (-not (Test-Path $del)) { throw "no such release folder: $del" }
if (Test-Path $out) { Remove-Item -Recurse -Force $out }
New-Item -ItemType Directory -Force $out | Out-Null

# page + assets
Copy-Item (Join-Path $PSScriptRoot 'manta/index.html') (Join-Path $out 'index.html')
Copy-Item (Join-Path $repo 'build/icon.png')           (Join-Path $out 'manta-logo.png')
Copy-Item (Join-Path $repo 'ui/assets/fonts')          (Join-Path $out 'fonts') -Recurse

# Sources are patterns where the name carries the version, so a new release
# needs no edit here; each must match exactly one file.
$map = @(
  @{ from = 'Windows/Manta Monitor * (single file).zip';              to = 'manta-monitor-windows.zip' }
  @{ from = 'Windows/Manta Monitor * (portable, x64).zip';            to = 'manta-monitor-windows-folder.zip' }
  @{ from = 'Windows/Install and Use - Windows.pdf';                  to = 'manual-windows.pdf' }
  @{ from = 'macOS - Native Preview/Manta Monitor (native, universal).zip'; to = 'manta-monitor-macos.zip' }
  @{ from = 'macOS - Native Preview/Install and Use - macOS.pdf';          to = 'manual-macos.pdf' }
  @{ from = 'Linux/manta-monitor-*-linux.tar.gz';                     to = 'manta-monitor-linux.tar.gz' }
  @{ from = 'Linux/Install and Use - Linux.pdf';                      to = 'manual-linux.pdf' }
  @{ from = 'Linux/Install and Use - Linux (Beginners).pdf';          to = 'manual-linux-beginners.pdf' }
  @{ from = 'Steam Deck/manta-link.zip';                              to = 'manta-link.zip' }
  @{ from = 'Steam Deck/Install and Use - Steam Deck.pdf';            to = 'manual-steam-deck.pdf' }
  @{ from = 'Open Source Dependencies.pdf';                           to = 'open-source-dependencies.pdf' }
)

foreach ($m in $map) {
  # -Path, not -LiteralPath, so the * matches; [ and ] in a name would need
  # escaping, and none of these has any.
  $src = @(Get-Item -Path (Join-Path $del $m.from) -ErrorAction SilentlyContinue)
  if ($src.Count -ne 1) { throw "expected one deliverable for '$($m.from)', found $($src.Count)" }
  Copy-Item -LiteralPath $src[0].FullName (Join-Path $out $m.to)
}

$page = Get-Content (Join-Path $out 'index.html') -Raw -Encoding UTF8
$bad = 0

# Every relative link and image on the page must be in the folder: a missing
# one is a dead button on the live site.
Write-Host ""
Write-Host "=== links on the page ==="
$refs = [regex]::Matches($page, '(?:href|src)="([^"#?]+)"') | ForEach-Object { $_.Groups[1].Value } |
        Where-Object { $_ -notmatch '^(https?:|mailto:|/)' } | Sort-Object -Unique
foreach ($r in $refs) {
  $ok = Test-Path -LiteralPath (Join-Path $out $r)
  if (-not $ok) { $bad++ }
  "{0,-36} {1}" -f $r, $(if ($ok) { 'staged' } else { 'MISSING' })
}

# The page publishes SHA-256 for the binaries. Re-print them so a mismatch after
# a re-package is obvious rather than silently stale.
Write-Host ""
Write-Host "=== SHA-256 of the staged downloads (must match the page) ==="
foreach ($n in @('manta-monitor-windows.zip','manta-monitor-windows-folder.zip',
                 'manta-monitor-macos.zip','manta-monitor-linux.tar.gz','manta-link.zip')) {
  $f = Get-Item (Join-Path $out $n)
  $h = (Get-FileHash $f.FullName -Algorithm SHA256).Hash.ToLower()
  $inPage = $page -match [regex]::Escape($h)
  if (-not $inPage) { $bad++ }
  "{0,-36} {1}  {2,7:N0} KB  {3}" -f $n, $h, ($f.Length / 1KB), $(if ($inPage) { 'in page' } else { 'NOT IN PAGE' })
}

if ($bad) { throw "$bad problem(s) above: fix web/manta/index.html and run this again; nothing was zipped" }

# Zip with '/' separators. Windows PowerShell 5.1's Compress-Archive writes
# '\', and unzip on the Linux web server then makes files literally named
# "fonts\barlow-400.woff2" instead of a fonts folder.
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
if (Test-Path $zip) { Remove-Item -Force $zip }
$z = [System.IO.Compression.ZipFile]::Open($zip, 'Create')
try {
  foreach ($f in Get-ChildItem $out -Recurse -File) {
    $rel = $f.FullName.Substring($out.Length + 1).Replace('\', '/')
    [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($z, $f.FullName, $rel, 'Optimal') | Out-Null
  }
} finally { $z.Dispose() }

$files = Get-ChildItem $out -Recurse -File
$total = ($files | Measure-Object Length -Sum).Sum
Write-Host ""
Write-Host ("staged {0} files, {1:N1} MB -> {2}" -f $files.Count, ($total/1MB), $out)
Write-Host ("zipped for upload ({0:N1} MB) -> {1}" -f ((Get-Item $zip).Length/1MB), $zip)
