# Third-party notices

Manta Monitor is distributed under the MIT License (see `LICENSE`). It bundles
or depends on the components below. Versions are as verified in this tree.

> **Status: incomplete — two items block distribution.** See
> [Unresolved](#unresolved-must-be-settled-before-distribution) at the end.
> Nothing here may ship until those are closed.

---

## Bundled native components (Windows)

### LibreHardwareMonitor — LibreHardwareMonitorLib 0.9.7-pre785
**Mozilla Public License 2.0 (MPL-2.0)** · https://github.com/LibreHardwareMonitor/LibreHardwareMonitor

Used for CPU/GPU/storage sensor access. MPL-2.0 is file-level copyleft: it does
not affect Manta Monitor's own MIT-licensed files, but the licence text must
accompany the binaries and the source of the covered files must be offered.
Redistributed **unmodified**; source is available at the URL above.

Full licence text: https://www.mozilla.org/en-US/MPL/2.0/

### DiskInfoToolkit — 2.2.2
**Mozilla Public License 2.0 (MPL-2.0)** (as declared on its NuGet package) ·
https://github.com/Blacktempel/DiskInfoToolkit

Drive sensors. A dependency of LibreHardwareMonitorLib 0.9.7, shipped in the
Windows app as `DiskInfoToolkit.dll` plus two resource assemblies. Redistributed
**unmodified** from NuGet; source is available at the URL above.

Note: the copy under `lhm/` also ships LibreHardwareMonitor's own dependencies —
`HidSharp` 2.6.4 (Apache-2.0, © James F. Bellinger / Illusory Studios LLC),
`OxyPlot` 2.2.0 (MIT, © 2014-2022 OxyPlot Contributors), `Aga.Controls` 1.7.0
(BSD-style, © Andrey Gliznetsov 2006-2009), `Microsoft.Win32.TaskScheduler`
(MIT), and .NET Foundation `System.*` / `Microsoft.Bcl.*` assemblies (MIT).

### Intel PresentMon — 2.5.1
**MIT License** · © Intel Corporation · https://github.com/GameTechDev/PresentMon

Frame-time capture via ETW. Redistributed unmodified, retaining Intel's
Authenticode signature.

### WinSW (Windows Service Wrapper) — 2.12.0
**MIT License** · © Kohsuke Kawaguchi, Sun Microsystems, CloudBees Inc.,
Oleg Nenashev · https://github.com/winsw/winsw

Shipped as `service/bin/manta-fps-svc.exe`. **Scheduled for removal** — the
commercialisation plan replaces it with a first-party signed service.

---

## npm dependencies (runtime)

| Package | Version | Licence |
|---|---|---|
| `node-hid` | 3.4.0 | MIT OR X11 |
| `node-addon-api` | 8.9.2 | MIT |
| `pkg-prebuilds` | 1.1.0 | MIT |
| `systeminformation` | 5.33.8 | MIT |
| `electron` (build-time) | 33.4.11 | MIT |

### hidapi (vendored inside `node-hid`)
**BSD-style licence elected.** hidapi is tri-licensed — GPL v3.0, a BSD-style
licence, or the original HIDAPI licence — and the choice is the distributor's.

**Manta Monitor elects the BSD-style licence** (`LICENSE-bsd.txt`, shipped at
the root of the `node-hid` package). The presence of `LICENSE-gpl3.txt` in that
directory does **not** mean GPL terms apply here. This election is recorded
explicitly so it is not re-litigated later.

---

## Steam Deck plugin (`deck/manta-link`)

### @decky/ui — 4.12.0 · @decky/api — 1.1.3
**LGPL-2.1** · https://github.com/SteamDeckHomebrew/decky-frontend-lib

`@decky/api` is **inlined into the built `dist/index.js`**, which is static
linking under LGPL-2.1 §6 and obliges us to let users relink against a modified
library. Publishing the plugin's complete source plus its build recipe
discharges this. A binary-only Decky plugin would not.

### MangoHud
**MIT License** · https://github.com/flightlessmango/MangoHud

Not bundled. Read from at runtime for frame-time logs, and referenced in
per-game launch options.

---

## Fonts

| Font | Copyright | Licence |
|---|---|---|
| Rajdhani | © 2014 Indian Type Foundry | SIL OFL 1.1 |
| Barlow | © 2017 The Barlow Project Authors | SIL OFL 1.1 |
| JetBrains Mono | © 2020 The JetBrains Mono Project Authors | SIL OFL 1.1 |

**Bundled, not fetched.** All three ship inside the application as Latin-subset
`.woff2` files under `ui/assets/fonts/`, with the OFL text in
`ui/assets/fonts/OFL.txt`. 165 KB for nine files.

They were previously hot-linked from `fonts.googleapis.com` at runtime. That
broke offline use and meant a local hardware monitor made an outbound request
to a third party every time the panel opened. **Manta Monitor now makes no
network requests of any kind** — it reads local hardware and writes to a USB
device. The only remaining outbound URL anywhere in the shipped code is the
Microsoft WebView2 download page, opened in the user's browser only if they
answer Yes to a prompt shown when that runtime is missing.

---

## Unresolved (must be settled before distribution)

### 1. PawnIO — kernel driver — **BLOCKER**
`lhm/LibreHardwareMonitor.exe` embeds `PawnIO_setup.exe` (namazso PawnIO
2.1.0.0) as a resource and installs a **third-party kernel-mode driver** on
first run, to read CPU MSRs for package temperature and power.

**Redistribution and commercial-use terms are undetermined.** Written
permission from the author is required before this may be bundled, or the
driver must become a separate, clearly-disclosed, user-initiated install.

Contact: `admin@namazso.eu` (as embedded in the binary).

### 2. Undeclared LibreHardwareMonitor dependencies
Three DLLs under `lhm/` carry a copyright string (© Florian K.) but **no
declared licence**, and are unsigned:

- `RAMSPDToolkit-NDD.dll` 1.4.2 — upstream RAMSPDToolkit is MPL-2.0, but the
  `-NDD` suffix indicates a modified build, which would carry a source
  obligation for the modifications.
- `DiskInfoToolkit.dll` 1.1.2 — contains CrystalDiskInfo-derived SMART logic
  and vendor SDK bindings. (Its NuGet package, 1.1.2 and 2.2.2 alike, declares
  MPL-2.0; the native Windows app ships 2.2.2 on that basis - see above.)
- `BlackSharp.Core.dll` 1.0.7 — unknown.

Resolve with upstream, or eliminate: the commercialisation plan replaces the
bundled LibreHardwareMonitor **application** with `LibreHardwareMonitorLib`
referenced from NuGet, which does not pull these in. **That is the preferred
fix** — it closes this item and most of item 1 at the same time.
