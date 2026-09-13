# Manta Monitor — build brief for Claude Code

Cross-platform (macOS / Windows / Linux) hardware monitor that lives in the menu bar / system tray. One dropdown panel, two density modes, a settings view, and an optional telemetry stream to a connected Manta controller.

Visual source of truth: `Manta Monitor.html` in this project (open it — it is a working prototype with live mock data). Alternate layout studies: `Manta Monitor — Directions.html`. Recreate from the prototype's CSS and structure, not from screenshots.

---

## 1. Product shape

- **Surface:** a tray/menu-bar item that opens a 392px-wide dropdown. No main window in v1.
- **Chrome is neutral.** No traffic lights, no caption buttons, no platform-specific title bar. The same panel must read correctly as a macOS menu-bar extra, a Windows tray flyout and a Linux panel applet. A small notch at the top points at the tray item.
- **Tray item itself** shows live glyphs: `CPU` + 34px area sparkline + %, `°C` package temp, `GPU` %, `NET` ↓ MB/s, and a `MANTA` pill whose dot lights when the link is armed.
- **Host hardware only.** The app does not read the Manta's own sensors.

## 2. Panel anatomy (top → bottom)

1. **Header** — Manta logo mark (`os/assets/manta-logo-78x12.png`, tinted to the base foreground) + `MONITOR`; host line (`WORKSTATION · UP 4D 06:12 · 14 SENSORS`); `COMPACT | FULL` segmented control; gear button.
2. **Body** — one of three views: COMPACT, FULL, SETTINGS.
3. **Footer** — `SEND TO MANTA` switch with a one-line status under it.

The header, footer and 392px width are constant across all three views.

## 3. Sensor groups (v1)

Exactly five. Fans/pump, voltages, board temps and process list are **out of scope** — do not add them.

| Group | Fields |
|---|---|
| CPU | total load %, per-thread load (16), package temp °C, package power W, core clock GHz |
| GPU | core load %, core temp, hotspot temp, VRAM used / total GB, board power W, core clock |
| MEMORY | used GB, cached GB, free GB, swap GB, total |
| STORAGE | per drive: name, used / capacity, read MB/s, write MB/s, temp, SMART status |
| NETWORK | per interface: down MB/s, up MB/s, link speed, state |

Sensor sources: LibreHardwareMonitor-style providers on Windows, `IOKit`/SMC + `sysctl` on macOS, `/sys/class/hwmon` + `/proc` on Linux. Abstract behind one `SensorProvider` interface so the UI never knows the platform.

## 4. COMPACT view

Five rows, one per group, in this order: CPU, GPU, MEM, DISK (busiest drive), NET (active interface).

Row grid: `44px label | flexible value column | 96px instrument`.

- **Label** — mono 8px caps, two lines (`CPU` / `LOAD`).
- **Value column** — headline number in display face 25px; a facts line of 2–3 secondary values (mono 8.5px); a **3px utilisation meter** under the facts.
- **Instrument (right)** — CPU: 16-thread bar wall (bars > 70% take the accent). GPU / MEM / DISK: filled area sparkline on a **fixed** scale (0–100 %, 0–total GB, 0–3400 MB/s). NET: **mirrored** chart — down above the axis in accent, up below in teal, both sharing one adaptive cap (`max(8, 1.12 × recent peak)`).

Temperatures render as coloured pills: ok (teal) / warn (amber) / err (red). Thresholds: CPU 80/88, GPU 78/86, GPU hotspot 88/95, NVMe 60/70.

MEM meter is stacked: used (accent) then cached (muted).

## 5. FULL view

Same five groups as collapsible sections. Section header = caret + mono title + live summary value.

Each section opens with a **hero band**: oversized value (display 34px), a 120×40 area trace, then ring gauges (r = 13, stroke 3) for temps and power. Then dense rows: `name | value | inline range bar`.

Extra per group:
- CPU — full-width 16-thread bar wall with `PEAK n %` readout.
- GPU — VRAM stacked bar.
- MEMORY — used / cached / free stacked bar with legend.
- STORAGE — every drive: usage bar, R/W/temp/SMART line, mirrored read (accent, up) / write (teal, down) chart.
- NETWORK — mirrored chart per interface, 116×44.

## 6. SETTINGS view (under the gear)

Three groups, same row grammar:

- **APPEARANCE** — `BASE` segmented (OCEANIC / BLACK / WHITE); `ACCENT` seven swatches (MONO, LIME, ORANGE, RED, BLUE, LAGOON, VIOLET).
- **SAMPLING** — `POLL RATE` .5S / 1S / 2S; `LAUNCH AT LOGIN`.
- **MANTA LINK** — what is sent, over which transport (read-only status in v1).

Opening settings deselects COMPACT/FULL; picking either returns to that view.

## 7. Theme tokens

Same model as the Manta pad (`os/theme.jsx`): a base palette + one accent. MONO resolves to the base's own foreground.

```
oceanic: bg #021D48 panel #04244F panelHi #062A5A raised #083166 border #123E7A borderHi #2A5C9E text #F2F5FA dim #AEC4E0 faint #6E90BD
black:   bg #0A0A0A panel #151515 panelHi #1F1F1F raised #282828 border #2B2B2B borderHi #484848 text #F2F2F2 dim #8F8F8F faint #575757
white:   bg #F2F1ED panel #E7E6E1 panelHi #DDDBD4 raised #D2D0C8 border #C4C2B9 borderHi #9C9A90 text #131313 dim #5C5B55 faint #93918A
accents: lime #C8F135 · orange #FF7A1A · red #FF3B47 · blue #3AA0FF · lagoon #34E2C4 · violet #A78BFF · mono = base text
fixed:   ok #38D1BA · warn #FFC24D · err #FF5A5A
```

Derived per accent: `accF` (area fill, 0.17 dark / 0.22 light), `accF2` (armed tint), `onAcc` (`#0A0A0A` on any swatch; base-inverse for MONO). Tray bar background = base `bg` at 0.84 alpha.

**Rules:** the accent marks only what is live or armed (traces, meters, selected control, armed switch, tray pip). Teal is always upstream / write. ok/warn/err never change with the accent. Flat fills only — no gradients, no blur, no drop shadows inside the panel.

**Type:** Rajdhani 700 for headline numbers and section names; JetBrains Mono for every label, unit and secondary value (`tabular-nums` throughout); Barlow for the little prose there is.

## 8. Data & timing

- Default poll 1 Hz; user-selectable 0.5 / 1 / 2 s.
- History buffer: 44 samples per series, shared by tray, COMPACT and FULL.
- **Seed the buffer on launch** with the first ~44 real samples taken at a fast rate (or hold the panel closed until it fills). An empty buffer draws every trace as a flat line and reads as "no data".
- Persist: density mode, settings state, poll rate, base + accent, send-to-Manta.

## 9. Send to Manta

- Footer switch. When ON: tray `MANTA` pill dot lights, status line reads `ON · CPU · GPU · TEMP STREAMING AT 1 HZ`.
- Payload: `{ cpu: %, gpu: %, pkgTemp: °C }` at 1 Hz over the 2.4G dongle, wired fallback. The pad's dashboards (L.1d etc.) consume this.
- When OFF the pad shows its own telemetry; the app must not send anything.

## 10. Recommended stack

- **Tauri 2** (Rust core, web UI) — small footprint, native tray on all three platforms, one codebase. Electron acceptable if Tauri tray limitations bite on Linux.
- Sensor providers in Rust behind a trait; UI in plain HTML/CSS/JS ported from the prototype (no framework required; the prototype is ~600 lines of vanilla JS).
- Serial / HID transport for the Manta link isolated in its own module.

## 11. Definition of done (v1)

- Tray glyphs update live on all three OSes.
- COMPACT and FULL render every field in §3 from real sensors; unsupported sensors show `—`, never fake values.
- All 3 × 7 base/accent combinations pass contrast on both the panel and the tray bar.
- Panel never exceeds 392px wide; FULL scrolls inside the panel with sections collapsible.
- Send-to-Manta emits the §9 payload at 1 Hz and stops within one tick when switched off.
