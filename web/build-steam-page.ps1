# Stages everything that goes to www.gridconfigurator.cn/steam into one folder.
#
#   pwsh -File web/build-steam-page.ps1
#
# Upload the result as-is; the page links by relative name, so nothing needs
# editing after upload. Files are renamed to lower-case ASCII without spaces or
# parentheses: "Manta Monitor 0.1.0 (single file).zip" becomes
# %20-riddled and inconsistently encoded across servers and browsers, and the
# Steam Deck plugin URL in particular has to survive being pasted by hand into
# Decky.

$ErrorActionPreference = 'Stop'
$repo  = Split-Path -Parent $PSScriptRoot
$del   = Join-Path $repo 'Deliverable'
$out   = Join-Path $del 'web-steam'

if (Test-Path $out) { Remove-Item -Recurse -Force $out }
New-Item -ItemType Directory -Force $out | Out-Null

# page + assets
Copy-Item (Join-Path $PSScriptRoot 'steam/index.html') (Join-Path $out 'index.html')
Copy-Item (Join-Path $repo 'build/icon.png')           (Join-Path $out 'manta-logo.png')
Copy-Item (Join-Path $repo 'ui/assets/fonts')          (Join-Path $out 'fonts') -Recurse

$map = @(
  @{ from = 'Windows/Manta Monitor 0.1.0 (single file).zip';          to = 'manta-monitor-windows.zip' }
  @{ from = 'Windows/Manta Monitor 0.1.0 (portable, x64).zip';        to = 'manta-monitor-windows-folder.zip' }
  @{ from = 'Windows/Install and Use - Windows.pdf';                  to = 'manual-windows.pdf' }
  @{ from = 'macOS/Manta Monitor-0.1.0-universal.dmg';                to = 'manta-monitor-macos-universal.dmg' }
  @{ from = 'macOS/Manta Monitor-0.1.0-arm64.dmg';                    to = 'manta-monitor-macos-arm64.dmg' }
  @{ from = 'macOS/Install and Use - macOS.pdf';                      to = 'manual-macos.pdf' }
  @{ from = 'Steam Deck/manta-link.zip';                              to = 'manta-link.zip' }
  @{ from = 'Steam Deck/Install and Use - Steam Deck.pdf';            to = 'manual-steam-deck.pdf' }
  @{ from = 'Open Source Dependencies.pdf';                           to = 'open-source-dependencies.pdf' }
)

foreach ($m in $map) {
  $src = Join-Path $del $m.from
  if (-not (Test-Path $src)) { throw "missing deliverable: $($m.from)" }
  Copy-Item $src (Join-Path $out $m.to)
}

# The page publishes SHA-256 for the binaries. Re-print them so a mismatch after
# a re-package is obvious rather than silently stale.
Write-Host ""
Write-Host "=== SHA-256 of the staged downloads (must match the page) ==="
foreach ($n in @('manta-monitor-windows.zip','manta-monitor-windows-folder.zip',
                 'manta-monitor-macos-universal.dmg','manta-monitor-macos-arm64.dmg',
                 'manta-link.zip')) {
  $h = (Get-FileHash (Join-Path $out $n) -Algorithm SHA256).Hash.ToLower()
  $inPage = (Get-Content (Join-Path $out 'index.html') -Raw) -match [regex]::Escape($h)
  "{0,-36} {1}  {2}" -f $n, $h, $(if ($inPage) { 'in page' } else { 'NOT IN PAGE' })
}

$total = (Get-ChildItem $out -Recurse -File | Measure-Object Length -Sum).Sum
Write-Host ""
Write-Host ("staged {0} files, {1:N1} MB -> {2}" -f (Get-ChildItem $out -Recurse -File).Count, ($total/1MB), $out)
