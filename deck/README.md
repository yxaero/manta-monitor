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

**ANSWERED on hardware (SteamOS 6.18.42-valve2, pad wired/native): `write()`
works. Ship `main.py` as written.**

The worry was that `os.write()` on `/dev/hidrawN` needs an **interrupt OUT
endpoint** and returns `-ENOSYS` without one. The Manta's HID interface
(intf#04) genuinely has no OUT endpoint — only `ep_84 in` — so by that reading
it should have failed. It did not: the kernel's `hidraw_send_report()` calls
`hid_hw_output_report()` and, on `-ENOSYS`, **falls back to `SET_REPORT` on the
control endpoint**. That is the same transfer Windows hidapi performs and the
one `SYSMON_EXPAND_CN.md` specifies, so both hosts end up on the wire
identically. A missing OUT endpoint changes the transfer underneath, not
whether the call succeeds.

Measured: the pad displayed **41** (write), then **42** (`HIDIOCSOUTPUT`), and
stayed at 42 — `HIDIOCSFEATURE` was rejected, which is correct, since the spec
calls for Output rather than Feature.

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

## Sensor findings on real hardware (Van Gogh, SteamOS 6.18.42-valve2)

Everything the plan assumed about APU sensors was wrong, and the failures were
silent — the panel showed plausible numbers that did not match SteamOS's own
overlay.

**Use the metrics table, not the per-node sysfs values.**
`/sys/class/drm/card0/device/gpu_metrics` (format revision 2 = APU) carries
pre-averaged, correctly-attributed figures and is what MangoHud itself uses.
Verified field offsets — confirmed by dumping the struct and matching the
overlay, not by trusting the published layout:

| offset | field | |
|---|---|---|
| 4 | `temperature_gfx` | /100 = GPU temp |
| 6 | `temperature_soc` | /100 = CPU temp |
| 28 | `average_gfx_activity` | GPU load % |
| 40 | `average_socket_power` | whole APU, mW |
| 42 | `average_cpu_power` | mW |
| 46 | `average_gfx_power` | real GPU power, mW |

What the per-node values actually are:

- `gpu_busy_percent` is an **instantaneous** GRBM sample. Ten reads 200 ms
  apart: `49 0 0 100 0 0 99 0 0 73`. Polled once a second it is a coin flip —
  it reported 99% while the overlay read 29%.
- `amdgpu` hwmon `power1_average` is labelled **`slowPPT`**: the whole-APU
  package budget, not the GPU. It read 7.1 W against a real 1.0 W GPU draw.
  `power2_average` is `fastPPT`. Neither is GPU power.
- RAPL `package-0` is likewise the whole socket — `cpuPower` read ~6 W against
  the overlay's 1.5 W.
- `amdgpu` hwmon `temp1_input` (edge) is a single sensor, so using it for both
  CPU and GPU made the two figures identical. The metrics table has two.

**READ ORDER MATTERS — this one is subtle and will be reintroduced by anyone
"tidying" the sensor code.** Reading `gpu_busy_percent` or the amdgpu hwmon
nodes *before* `gpu_metrics` corrupts the table. Eight reads a second apart:

```
gpu_metrics alone            39,36,36,37,37,30,45,42    0 zeros
other amdgpu nodes first     35, 0, 0, 0,32, 0,99,31    4 zeros + a bogus 99
gpu_metrics first            38,35,30,28,23,34,47,37    0 zeros
```

So `Sensors.snapshot()` reads the metrics table first and, when it succeeds,
does not read the redundant nodes at all. An all-zero table (socket power 0,
impossible on a running APU) is treated as "no sample yet" and the previous
good reading is reused.

**Which GPU: one card for every GPU field.** The plugin sends the first
`/sys/class/drm/cardN`, in numeric order, that amdgpu drives (it has
`gpu_metrics` or `gpu_busy_percent`), and reads temperature and power from
**that card's own** `device/hwmon` — never from "an amdgpu hwmon somewhere".
Load and VRAM used to come from the first card with a metrics table while
temperature and power came from whichever amdgpu hwmon enumerated last, which
on a Linux PC with two AMD GPUs mixed one card's load with the other's
temperature. On the Deck (one APU) both rules land on the same card. There is
no GPU list or selector here: that is the desktop apps' job
(`protocol/gpus.md`), and the Deck has one GPU.

## FPS: Gaming Mode CAN log, without per-game launch options

The open question is answered, and the documented fallback is not needed.
`mangoapp` **ignores** `~/.config/MangoHud/MangoHud.conf` — Steam starts it with
`MANGOHUD_CONFIGFILE=/run/user/1000/gamescope.<random>/mangohud.config`, so the
plugin's "Set up MangoHud logging" button writes a file nothing reads.

The working sequence, needing no launch options and no game restart:

```bash
cfg=$(ls -t /run/user/1000/gamescope.*/mangohud.config | head -1)
grep -q output_folder "$cfg" || printf 'output_folder=/tmp/manta-fps\nlog_interval=100\n' >> "$cfg"
mangohudctl set reload_config true
mangohudctl set log_session true
```

That config already contains `control=mangohud`, which is what makes
`mangohudctl` work. Logs appear immediately as
`/tmp/manta-fps/mangoapp_<date>.csv`, with the column header on **line 3**
(lines 1-2 are system info).

## Known assumptions (verify via probe.sh)

- **CONFIRMED:** pad enumerates as `0079:198c` "Genki Manta", and `hidraw4`
  reports `HID_ID=0003:00000079:0000198C` with a descriptor starting `0600ff` —
  the same vendor-page rule as Windows. Different firmware IDs: edit `VIDPID`
  in `main.py`.
- **Undocumented until now:** the pad exposes *five* USB interfaces — three USB
  **audio** (`snd-usb-audio`), one Xbox-360 vendor interface at ff/5d/01 claimed
  by **`xpad`** (this is the one carrying `ep_02 out`), and the HID interface
  that becomes `hidraw4`. The OUT endpoint belongs to the xpad interface, not to
  the hidraw node, so "does the device have an interrupt OUT endpoint" is the
  wrong question — ask which interface owns the node you write to.
- **Enumeration is flaky:** two full-speed attempts failed with
  `device not accepting address, error -71` before a high-speed attempt
  succeeded. Worth retry tolerance on the Deck side.
- **WRONG:** there is no `k10temp` on this kernel. Available instead:
  `acpitz/temp1_input` (45 C), `amdgpu/temp1_input` labelled `edge` (45 C),
  `steamdeck_hwmon` (Battery Temp, **plus `fan1_input`**), `nvme` (38.8 C),
  `ath11k_hwmon`. The APU is one package, so the `amdgpu` edge sensor is the
  honest CPU/GPU die temperature.
- GPU = the card's own `amdgpu` hwmon + drm `gpu_busy_percent` — **confirmed**,
  and `amdgpu` also exposes `power1_average`, so GPU wattage works without RAPL.
- **RAPL exists but is root-only** (`energy_uj` is `-r--------`). The plan's
  approach — open the fd while root at startup and retain it across the
  privilege drop — is therefore required, not optional.
- **`steamdeck_hwmon/fan1_input` exists and is not collected.** The README
  called fan one of the two sensors a handheld obviously wants; it is available.
- Battery is **BAT1**, not BAT0.
