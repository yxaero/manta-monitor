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

**Nothing in this directory has ever run on real hardware.** Every VID/PID,
hwmon path, RAPL node and hidraw write below is an assumption until the probe
says otherwise. Run it before writing any more Deck code.

```powershell
scp deck\probe.sh deck@<ip>:/tmp/probe.sh
ssh -t deck@<ip> "bash /tmp/probe.sh"              # inventory
ssh -t deck@<ip> "bash /tmp/probe.sh --send"       # + the transport test
```

> Copy the file rather than piping it. PowerShell has no `<` input
> redirection, and piping the script into `bash -s` hands stdin to bash — so
> `sudo` inside the `--send` path has nothing to prompt on and dies with
> *"no tty present"*. `ssh -t` allocates the TTY sudo needs.

### The decisive question: can we write to the pad at all?

The backend sends with `os.write()` on `/dev/hidrawN`. On Linux that needs an
**interrupt OUT endpoint** and returns `-ENOSYS` without one — whereas Windows
hidapi silently converts the same call into a `SET_REPORT` control transfer,
which is what `SYSMON_EXPAND_CN.md` actually specifies. So the Windows path
working tells us nothing about Linux.

`--send` writes one frame three ways with four seconds between each, stepping
the pad's CPU field 41 → 42 → 43. **Watch the pad's screen** — a syscall can
succeed while the firmware ignores the report, so the screen is ground truth:

| Pad ends on | Transport | What it means |
|---|---|---|
| 41 | `write()` | current code path is sound |
| 42 | `HIDIOCSOUTPUT` | ship the ioctl; matches the spec's SET_REPORT(Output) |
| 43 | `HIDIOCSFEATURE` | works, but flag to the factory — spec says Output |
| unchanged | none | firmware ask: add an interrupt OUT endpoint |

### Run it three times

1. **Pad wired, native mode** — the baseline, and the transport answer.
2. **2.4G dongle instead of the pad** — decides whether the docked-Deck
   scenario works at all. The docs conflict here: `SYSMON_EXPAND_CN.md` says
   SYSMON is wired-only, `MANTA_MONITOR_BRIEF.md` §9 says it goes over the
   dongle.
3. **Pad in an emulation-cartridge mode** (GameCube/DS4/…) — captures those
   VID/PIDs so the UI can say *"Manta is in DS4 mode"* instead of *"No pad"*.

Paste all three outputs back. They also confirm the hwmon names, the battery
and fan nodes, whether RAPL exists on this kernel, and whether mangoapp logs
without per-game launch options.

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
