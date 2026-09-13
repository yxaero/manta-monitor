# FPS & Hardware Telemetry Collection — Technical Reference

**Project context:** A host-side agent collects real-time FPS and hardware metrics from a gaming PC (Windows / SteamOS / Linux), packages them into a vendor-defined USB HID report, and streams them to an external hardware display device. The device is driverless on all platforms (standard HID class). This document covers **how the data is collected** on each platform.

---

## 1. Data We Collect

| Category | Metrics | Typical rate |
|---|---|---|
| Frame data | FPS (avg over window), frame time (ms), 1% low | Per-present event, aggregated to 10–30 Hz for display |
| CPU | Total utilization %, package temperature, clock (optional) | 1–2 Hz |
| GPU | Utilization %, temperature, VRAM usage, clock (optional) | 1–2 Hz |
| Memory | System RAM usage % | 1 Hz |

Design principle: **frame data and hardware sensors are collected by separate pollers** at different rates, merged into one telemetry state struct, then serialized into the HID report at the display refresh rate. Never block the frame-event pipeline on sensor polling.

---

## 2. Windows

### 2.1 FPS — ETW / PresentMon

Windows has no single "get FPS of process X" API. The official mechanism is **ETW (Event Tracing for Windows)**: DXGI emits an event on every `Present()` call (provider `Microsoft-Windows-DXGI`). Counting presents per unit time = FPS. This is **cross-process and injection-free** — safe with EAC/BattlEye anti-cheat.

Three integration options, in order of preference for this project:

1. **PresentMon SDK / Service** (Intel, [GameTechDev/PresentMon](https://github.com/GameTechDev/PresentMon)) — install the PresentMon Service once; our client connects via its C API and receives structured per-frame data (frame time, present mode, GPU busy, latency). This is the production path.
2. **PresentMon CLI as child process** — `PresentMon.exe --process_name game.exe --output_stdout`, parse CSV lines (`MsBetweenPresents` → instantaneous frame time). Good for prototyping and automated test scripts.
3. **Custom ETW consumer** — C# `TraceEvent` (Microsoft NuGet) or C++ `krabsetw`, subscribing to the DXGI provider directly. Only needed if PresentMon doesn't expose something we need.

**Permissions:** opening an ETW session requires admin rights (or membership in *Performance Log Users*). Our architecture: a **Windows service** (installed once, one UAC prompt on first run via `ShellExecute` + `runas` → `CreateService`) runs the ETW/PresentMon session with SYSTEM privileges; the unprivileged UI/agent talks to it over a **named pipe**. Subsequent launches never show UAC.

**Which process to track:** enumerate the foreground fullscreen/borderless window (`GetForegroundWindow` → PID), or track all processes and pick the one with the highest present rate. PresentMon supports tracking by PID or name.

### 2.2 Hardware sensors

- **CPU/GPU utilization, RAM:** user-mode, no driver needed — PDH performance counters (`\Processor(_Total)\% Processor Time`, `\GPU Engine(*)\Utilization Percentage`) or WMI. GPU utilization via PDH's GPU Engine counters matches Task Manager.
- **Temperatures:** require ring-0 access to MSRs/SMBus. Do **not** write a kernel driver (needs EV cert + Microsoft attestation signing). Instead embed **LibreHardwareMonitorLib** (MPL-2.0, .NET), which bundles its own signed driver and exposes CPU package temp, GPU temp, fan speeds through a clean API. Runs inside our privileged service.
- **NVIDIA-specific:** NVML (`nvml.dll`, ships with the driver) gives GPU temp/util/VRAM/clocks without any extra driver. AMD equivalent: ADLX. Use vendor APIs when present, fall back to LibreHardwareMonitor.

### 2.3 Signing & distribution notes

User-mode service + ETW = **no mandatory signing, no Microsoft fees**. Unsigned builds trip SmartScreen ("Run anyway") and raise AV heuristics; an OV code-signing cert (~¥2–4k/yr) reduces false positives, EV grants instant SmartScreen reputation. Kernel-driver signing rules do not apply to us because LibreHardwareMonitor's driver is already signed.

---

## 3. Linux / SteamOS (Steam Deck)

### 3.1 FPS — MangoHud (Vulkan/OpenGL layer)

Linux has no ETW equivalent, and doesn't need one: the standard approach is a **Vulkan implicit layer** that hooks `vkQueuePresentKHR` inside the game process — an official, anti-cheat-safe injection mechanism requiring **no root**. **MangoHud** is the de-facto standard (and is what Steam Deck's built-in performance overlay uses).

We do not write our own layer; we consume MangoHud's logging output:

```bash
# Per-game (Steam launch options):
mangohud %command%

# Config via env or ~/.config/MangoHud/MangoHud.conf:
MANGOHUD_CONFIG=output_folder=/home/deck/.local/share/fpsmon/logs,log_interval=100,autostart_log=1
```

- Output is per-frame **CSV** (frame time in µs, FPS, CPU/GPU load and temp columns if enabled — MangoHud already collects hardware sensors itself, see 3.2).
- Our collector watches the log directory with **inotify**, tails the newest file, and aggregates.
- Covers native Vulkan/OpenGL **and** Windows games under Proton (DXVK/vkd3d translate to Vulkan, so the layer sees them).
- Escalation path if log granularity ever proves insufficient: write a minimal dedicated Vulkan layer that only timestamps presents and pushes to a socket. Not currently needed.

**Rule:** the layer/game side only *produces* data. HID device access happens in exactly one place — the daemon/plugin backend — never inside the game process (multiple games would fight over the device handle).

### 3.2 Hardware sensors

All user-space readable, no privileges required:

- **CPU utilization:** `/proc/stat` deltas.
- **Temperatures/fans:** `/sys/class/hwmon/*` (k10temp for the Deck's Van Gogh APU).
- **AMD GPU (Deck):** `/sys/class/drm/card*/device/` — `gpu_busy_percent`, `mem_info_vram_used`, hwmon temp nodes.
- **NVIDIA (desktop Linux):** NVML via `pynvml`.
- Alternatively, enable MangoHud's `cpu_temp,gpu_temp,cpu_load_change,...` columns and get sensors for free in the same CSV as frame data — fewer moving parts; preferred on the Deck.

### 3.3 SteamOS packaging — Decky plugin

SteamOS is an **immutable OS** (read-only rootfs, wiped on update). Do not `pacman -S` anything. Distribution/runtime model:

- **Decky Loader plugin** = Python backend + React frontend, lives in the user's home directory (update-safe), UI accessible in Gaming Mode.
- The Decky backend **runs as root**, so it can open `/dev/hidraw*` directly; for cleanliness ship a udev rule (`/etc/udev/rules.d/`, persists across updates) granting `uaccess` to our VID/PID.
- Backend responsibilities: configure/verify MangoHud logging, tail logs, poll sysfs sensors, serialize → write HID reports via `hidapi`.
- Frontend: status, device config, per-metric toggles.
- Distribution: Decky plugin store (free, GitHub PR review) and/or Flathub for the generic Linux build.

---

## 4. macOS (deferred)

No cross-process present-event API. Metal HUD (`MTL_HUD_ENABLED=1`) is display-only; programmatic capture requires Instruments/`xctrace`, unsuitable for a realtime agent. Distribution requires Apple Developer ($99/yr) + notarization. Low Steam market share → **out of scope for v1**.

---

## 5. Transport — Vendor HID Report (shared across platforms)

Both host agents converge on the same device protocol, defined once in `/protocol` and consumed by host and firmware code.

- **Interface:** vendor-defined usage page (`0xFF00`), its own HID interface on the composite device → driverless on Windows/Linux/macOS, coexists with any existing HID functions (e.g., gamepad).
> **⚠ SUPERSEDED.** The byte table below was never implemented. Both shipping
> encoders (`src/manta-link.js`, `deck/manta-link/main.py`) send the 64-byte
> `F1 01 01 …` page-0 layout instead. The normative definition is
> [`protocol/sysmon-v1.md`](protocol/sysmon-v1.md), with golden vectors in
> `protocol/test-vectors.json` enforced in CI. The table is kept only as a
> record of what was originally proposed to the factory — note it carried a
> sequence counter and a staleness flag, both of which the real format lacks
> and both of which are worth re-raising.
>
> The rest of this document (§2–§4, on *collection*) remains accurate.

- **Report (host → device), example layout, little-endian:**

| Offset | Field | Type | Unit |
|---|---|---|---|
| 0 | Report ID | u8 | — |
| 1 | FPS | u16 | frames/s ×10 |
| 3 | Frame time | u16 | µs /10 |
| 5 | 1% low FPS | u16 | frames/s ×10 |
| 7 | CPU load | u8 | % |
| 8 | CPU temp | u8 | °C |
| 9 | GPU load | u8 | % |
| 10 | GPU temp | u8 | °C |
| 11 | VRAM used | u16 | MiB /16 |
| 13 | RAM load | u8 | % |
| 14 | Flags | u8 | bitfield: game active, data stale, capture backend id |
| 15 | Sequence | u8 | rolling counter |

- **Rate:** 10–30 Hz output reports (interrupt OUT or `SetReport`); trivial bandwidth vs. HID's 64 B/1 ms full-speed budget.
- **Staleness:** device blanks/dims values if no report for >1 s or the stale flag is set — never display frozen numbers as if live.
- **Firmware:** TinyUSB (ESP32-S3) or STM32 USB stack; adding a vendor HID interface is a standard template.

---

## 6. Data Flow Summary

```
Windows:  Game --Present--> ETW --> PresentMon Service ──┐
          PDH / LibreHardwareMonitor / NVML ─────────────┤
                                                         ├─> Agent: aggregate → HID report → hidapi → Device
Linux:    Game --vkQueuePresentKHR--> MangoHud CSV ──────┤
          /proc, /sys/hwmon, drm sysfs ──────────────────┘
          (on SteamOS the "Agent" = Decky plugin backend)
```

Key invariants, all platforms:

1. **No game-process injection by us** — only OS-sanctioned mechanisms (ETW, Vulkan layers). Anti-cheat safe.
2. **Single writer to the HID device** — the agent/service, never per-game code.
3. **Separate collection rates, one merged state**, serialized at display rate.
4. **Protocol defined once**, shared by both hosts and firmware.
