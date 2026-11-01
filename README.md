# Manta Monitor

Hardware monitor tray app for the Genki Manta, implemented from the Claude Design
prototype (`Manta Monitor.html`) per `MANTA_MONITOR_BRIEF.md`.

A tray icon shows a live CPU bar wall (accent when a bar exceeds 70 %) and a pip
when the Manta link is armed; clicking it opens the 392 px panel with COMPACT /
FULL / SETTINGS views, ported 1:1 from the prototype. The footer switch streams
telemetry to a wired Manta at 1 Hz.

## Hosts (what ships)

Every host draws the same panel (`ui/`) through the same `window.monitor`
bridge and sends the same 64-byte frame.

| Platform | Host | Install / build |
|---|---|---|
| Windows | `win/` - .NET Framework 4.8, LibreHardwareMonitor, WebView2 | [INSTALL-WINDOWS.md](INSTALL-WINDOWS.md) |
| macOS | `native/mac-host/` - Swift, WKWebView, menu-bar app; sensors from `native/mac-sensors/` | [INSTALL-MAC.md](INSTALL-MAC.md), [NATIVE-PREVIEW.md](NATIVE-PREVIEW.md) |
| Linux | `linux/` - Python 3, GTK 3 + WebKit2GTK, sysfs / procfs / hidraw | [INSTALL-LINUX.md](INSTALL-LINUX.md) |
| Steam Deck | `deck/` - Decky Loader plugin with its own UI | [deck/README.md](deck/README.md) |

Shared contracts, each with golden test files every host is checked against:

- [protocol/sysmon-v1.md](protocol/sysmon-v1.md) - the SYSMON frame
  (`protocol/test-vectors.json`).
- [protocol/gpus.md](protocol/gpus.md) - multiple GPUs: the panel lists them
  all, one is sent to the pad, the first by default
  (`protocol/gpu-selection-vectors.json`).

The Electron app below (`src/`) is the original implementation. It still
backs `npm run sim` / `npm run shot` for panel work, but no longer ships.

## Run

```powershell
npm install        # once
npm start          # real sensors (spawns bundled LibreHardwareMonitor → one UAC prompt)
npm run sim        # simulated data, no admin needed — testing only, labeled SIM in the UI
npm run shot       # sim + dump PNGs of all three views, then exit (self-check)
npm test           # src/manta-link.js and the panel's GPU pick vs the protocol/ golden files
```

> If launching from a VSCode terminal: `ELECTRON_RUN_AS_NODE` leaks from the
> extension host and breaks Electron — clear it first (`$env:ELECTRON_RUN_AS_NODE=$null`).

## Architecture

```
src/main.js            tray, panel window, 0.5/1/2 s sampler, settings IPC
src/sensors/index.js   SensorProvider selection — UI never knows the platform
src/sensors/windows.js systeminformation (CPU load, mem, net, capacity, SMART)
                       + LibreHardwareMonitor :8085/data.json (temps, power,
                       clocks, GPU, storage activity)
src/sensors/lhm.js     LHM lifecycle (reuse running instance, else spawn bundled
                       copy hidden; elevation via ShellExecute/runas fallback)
src/sensors/mock.js    --sim provider only
src/manta-link.js      node-hid vendor report writer (single writer, 1 Hz)
ui/                    panel, ported from the design prototype
lhm/                   portable LibreHardwareMonitor (web server pre-set :8085)
```

**No fake data:** sensors that don't exist on the host render `—` (pill greyed,
ring blank). The simulated provider runs only behind the explicit `--sim` flag.

## FPS — PresentMon service (install once, zero UAC afterwards)

```
service/fps-service.js     runs as Windows service (SYSTEM): owns the PresentMon
                           ETW capture, aggregates per-PID fps / frame time /
                           1% low, streams NDJSON on 127.0.0.1:8086
service/bin/PresentMon.exe Intel PresentMon 2.5.1 console (MIT)
service/bin/manta-fps-svc.exe  WinSW 2.12.0 wrapper (MIT)
src/fps-client.js          app side: connects to :8086, tracks the foreground
                           window's PID (persistent PowerShell watcher), reports
                           that process's numbers — desktop/no game → "—"
```

Install: `npm run fps-service` (one UAC), or the INSTALL button under
SETTINGS → MANTA LINK → FPS SVC. Remove: `npm run fps-service-remove`.
FPS feeds HID byte 8 (255 = "≥255", 0 = no data), the GPU row/section, and the
tray tooltip. Architecture per data-collection.md §2.1 — ETW under a privileged
service, unprivileged agent over local IPC; no game-process injection.

## Manta link (wired USB HID)

Per `PC数据对接说明.md` v0x01 + `SYSMON_EXPAND_CN.md` §3:

- Device: VID `0x1A34`, PID `0x0833` / `0x0834` (controller, XInput / DInput) or
  `0x0835` / `0x0836` (dongle, XInput / DInput), HID interface with usage page `0xFF00`
- 64-byte output report: `F1 01 01 cpu% gpu% ram% vram% cpuTemp fps gpuTemp 0…`
  (byte 9 = GPU temp is the zero-protocol-change expansion, page 0 / P+7)
- 1 Hz while the footer switch is ON, stops within one tick when OFF;
  device rescan every send tick while armed, so replug just works

## macOS — see [README-MAC.md](README-MAC.md)

> Start with `bash native/mac-probe.sh` on the Mac. Nothing in the macOS
> path has ever been compiled, so the first job is finding out which
> assumptions survive real hardware — not building an app.

`src/sensors/mac.js` + `native/mac-sensors/` (Swift helper: SMC temperatures via
key enumeration — chip-agnostic across Intel/Apple Silicon — and IOAccelerator
GPU load; no root, no kexts). On a Mac:

```bash
xcode-select --install                     # once (Swift toolchain)
cd native/mac-sensors && swift build -c release && cd ../..
npm install && npm start
```

The tray becomes a menu-bar item with live text (`34% 62°`); the dock icon is
hidden. Honest gaps on macOS: CPU/GPU power, clocks, hotspot, per-drive temps
and FPS all show `—` (power/clocks need the private IOReport framework — v2;
FPS has no injection-free capture API on macOS at all, per data-collection.md §4).
The Swift helper is UNTESTED-ON-HARDWARE (written on Windows) — expect one
debugging pass; it logs its discovered SMC key counts to stderr on launch.
Shipping later needs Apple Developer signing + notarization.

## v1 scope notes

- Windows provider implemented; a macOS (IOKit/SMC) provider slots into
  `src/sensors/index.js` behind the same snapshot shape. Linux is not an
  Electron provider: it has its own native host in `linux/` (see Hosts).
- The spawned LibreHardwareMonitor stays running after quit (it is elevated;
  killing it would need another UAC round-trip). Reused on next launch.
- Tray "glyph row" from the brief is macOS-menu-bar shaped; on Windows a tray
  slot is one 16 px icon, so it is approximated with a live-drawn bar wall icon
  + rich tooltip (CPU/temp/GPU/NET/MANTA).
- Paging (SYSMON pages 1–3: power/clocks/1 % low/net) is pending the factory's
  answer on TL byte-passthrough (§9.1 of the proposal) — the link module is the
  single place to add it.
