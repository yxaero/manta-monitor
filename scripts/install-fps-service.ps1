# Installs the Manta FPS Service (WinSW wrapper around service/fps-service.js).
# One elevated run; afterwards the app gets FPS with no UAC, ever.
$ErrorActionPreference = 'Stop'

# self-elevate
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) {
  Start-Process powershell -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
  exit
}

$root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)   # project root
$bin  = Join-Path $root 'service\bin'
$svc  = Join-Path $bin 'manta-fps-svc.exe'
$node = (Get-Command node -ErrorAction SilentlyContinue).Source
if (-not $node) { $node = 'C:\Program Files\nodejs\node.exe' }
if (-not (Test-Path $node)) { Write-Error 'node.exe not found — install Node.js or edit this script'; exit 1 }

# WinSW config next to the wrapper exe, same basename
@"
<service>
  <id>MantaFpsService</id>
  <name>Manta FPS Service</name>
  <description>Frame-time capture (Intel PresentMon, ETW) for Manta Monitor. Streams per-process FPS to local clients on 127.0.0.1:8086.</description>
  <executable>$node</executable>
  <arguments>"$(Join-Path $root 'service\fps-service.js')"</arguments>
  <startmode>Automatic</startmode>
  <onfailure action="restart" delay="10 sec"/>
  <log mode="roll-by-size">
    <sizeThreshold>1024</sizeThreshold>
    <keepFiles>2</keepFiles>
  </log>
</service>
"@ | Set-Content -Encoding UTF8 (Join-Path $bin 'manta-fps-svc.xml')

& $svc stop 2>$null | Out-Null
& $svc uninstall 2>$null | Out-Null
& $svc install
& $svc start
Start-Sleep 2
Get-Service MantaFpsService | Format-List Name, Status, StartType
Write-Host 'Done. The app reads FPS from 127.0.0.1:8086 with no elevation.'
