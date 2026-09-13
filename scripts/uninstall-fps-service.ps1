# Removes the Manta FPS Service.
$ErrorActionPreference = 'Continue'
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) {
  Start-Process powershell -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
  exit
}
$svc = Join-Path (Split-Path -Parent (Split-Path -Parent $PSCommandPath)) 'service\bin\manta-fps-svc.exe'
& $svc stop
& $svc uninstall
Write-Host 'Manta FPS Service removed.'
