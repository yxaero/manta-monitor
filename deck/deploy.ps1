# Deploy the Manta Link plugin to a Steam Deck over SSH.
#   .\deck\deploy.ps1 -DeckIp 192.168.1.50
# Prereqs on the Deck (once): password set (passwd), sshd enabled, Decky Loader installed.
param(
  [Parameter(Mandatory = $true)][string]$DeckIp,
  [string]$User = 'deck'
)
$ErrorActionPreference = 'Stop'
$src = Join-Path $PSScriptRoot 'manta-link'

if (-not (Test-Path (Join-Path $src 'dist\index.js'))) {
  Write-Error "dist/index.js missing - run 'npm install; npm run build' in deck\manta-link first"
  exit 1
}

# ship only what the loader needs
$stage = Join-Path $env:TEMP 'manta-link-deploy'
Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force "$stage\manta-link\dist" | Out-Null
Copy-Item "$src\plugin.json", "$src\main.py", "$src\package.json" "$stage\manta-link\"
Copy-Item "$src\dist\index.js" "$stage\manta-link\dist\"

Write-Host "-> copying to $User@${DeckIp}:homebrew/plugins/ ..."
ssh "$User@$DeckIp" "mkdir -p ~/homebrew/plugins"
scp -r "$stage\manta-link" "${User}@${DeckIp}:homebrew/plugins/"
Write-Host '-> restarting Decky loader...'
ssh "$User@$DeckIp" 'sudo systemctl restart plugin_loader'
Write-Host 'done. Open Quick Access (...) -> Decky -> Manta Link on the Deck.'
Write-Host "logs: ssh $User@$DeckIp journalctl -u plugin_loader -f"
