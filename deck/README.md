# Manta Link on Steam Deck

Decky plugin: streams Deck telemetry (CPU/GPU/RAM/VRAM/temps/FPS) to a Genki
Manta over USB, same `0xF1` HID report as the Windows app. Backend runs as
root (hidraw + RAPL); sensors from sysfs/procfs; FPS from MangoHud per-frame
CSV logs in `/tmp/manta-fps` (tmpfs — self-cleaning on reboot).

## One-time Deck setup (Desktop Mode)

```bash
passwd                                   # set a password
sudo systemctl enable --now sshd         # remote access from the PC
# install Decky Loader (decky.xyz):
curl -L https://github.com/SteamDeckHomebrew/decky-installer/releases/latest/download/install_release.sh | sh
```

## Step zero — probe before deploying (from this PC)

```powershell
ssh deck@<ip> 'bash -s' < deck/probe.sh              # inventory
ssh deck@<ip> 'bash -s -- --send' < deck/probe.sh    # + one test frame to the pad
```

`--send` (pad in USB wired mode) should make the pad show CPU 42% / 55°C /
GPU 17%. Paste the output back — it confirms the pad's VID/PID, the hwmon
names, and whether mangoapp writes logs without launch options.

## Build + deploy (from this PC)

```powershell
cd deck\manta-link
npm install
npm run build          # rollup -> dist/index.js
cd ..\..
.\deck\deploy.ps1 -DeckIp <ip>
```

Iterate: edit -> `npm run build` (frontend) or nothing (backend) -> `deploy.ps1`.
Backend logs: `ssh deck@<ip> journalctl -u plugin_loader -f` and
`~/homebrew/logs/Manta Link/`.

## FPS notes

- The plugin's "Set up MangoHud logging" button creates
  `~/.config/MangoHud/MangoHud.conf` with `output_folder=/tmp/manta-fps,
  autostart_log=1` (never clobbers an existing config).
- Open question to test on hardware: whether Gaming Mode's built-in overlay
  (mangoapp) honors logging without per-game setup. If not, add
  `mangohud %command%` to a game's launch options — that always works.
- No logs -> FPS byte sends 0 (protocol: no data) and the panel shows "—".

## Known assumptions (verify via probe.sh)

- Pad enumerates as VID 0079 / PID 198C with a vendor interface whose report
  descriptor starts `06 00 FF` (same rule as Windows). Different firmware IDs:
  edit `VIDPID` in `main.py`.
- CPU temp = hwmon `k10temp/temp1_input`; GPU = `amdgpu` hwmon + drm
  `gpu_busy_percent` (standard on the Deck APU).
- RAPL CPU power node may or may not exist on SteamOS kernels — degrades to "—".
