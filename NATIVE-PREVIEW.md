# Manta Monitor — native preview (macOS)

This is the same application as the DMG in `macOS/`, rebuilt as a native Swift
menu-bar app instead of an Electron one.

**Streaming to the Manta works.** Verified on hardware: the pad's own screen
switches to the Mac's telemetry when SEND TO MANTA is on. This build is
functionally complete; it is marked preview only because it is new.

---

## Why it exists

| | Electron build | This build |
|---|---|---|
| Download | 148 MB universal / 78 MB arm64 | **673 KB** |
| Installed | 380 MB | **1.4 MB** |
| Memory in use | ~141 MB | **~68 MB** |
| Architectures | separate arm64 / universal downloads | **one universal file** |

The application itself was only ever about 2 MB — 98.6% of the Electron bundle
was Chromium. This is the same move the Windows host already made, which went
from 242 MB to 4 MB.

Because a native binary is small, carrying **both** processor architectures
costs about 95 KB rather than 150 MB, so there is only one file and nobody has
to know which Mac they have.

**No network, ever.** The panel's three typefaces used to be pulled from
`fonts.googleapis.com` every time it opened. They now ship inside the app (165
KB), so Manta Monitor makes no outbound request of any kind — it reads local
hardware and writes to a USB device, and it looks and behaves identically with
the Wi-Fi off.

---

## Install

1. Unzip **Manta Monitor (native, universal).zip**
2. Drag **Manta Monitor** into **Applications**
3. **Right-click → Open** the first time (this build is unsigned, exactly like
   the DMG — see the macOS install guide for the full explanation)

It appears in the menu bar with no Dock icon, same as before. Everything in the
main macOS guide — the panel, the menu-bar icon settings, troubleshooting —
applies unchanged.

**Settings are shared with the Electron build.** Both read the same
`~/Library/Application Support/Manta Monitor/settings.json`, so your theme,
menu-bar layout and poll rate carry across in either direction.

---

## Verified on hardware

The macOS link had **never been tested on any build** before this — the
Electron version shipped the code untested, and `README-MAC.md` flagged it as
the single riskiest unknown. It is now answered:

- The pad enumerates with `primaryUsagePage = 0xFF00`, so the vendor-interface
  filter both builds use is correct. This was a genuine coin flip: the Manta
  exposes five USB interfaces, and had the gamepad collection been primary the
  link would have silently connected to nothing.
- `IOHIDDeviceSetReport` reaches the firmware. The pad's screen shows the Mac's
  figures at 1 Hz, with no failed reports over sustained running.
- The frame encoder passes **9/9** against `protocol/test-vectors.json`, the
  same golden vectors the JavaScript and Python encoders are held to, so all
  three are byte-identical on the wire.

Check it yourself without a menu bar:

```bash
"Manta Monitor.app/Contents/MacOS/Manta Monitor" --conformance protocol/test-vectors.json
"Manta Monitor.app/Contents/MacOS/Manta Monitor" --dump        # includes link status
```

Two pads at once receive the identical frame — it is encoded once per tick and
written to every matching interface.

## Still worth knowing

- This build is **new**. The Electron DMG has more hours on it, so it stays in
  the package as a fallback.
- The two sensor fields that used to disagree with the Electron build are
  fixed. Disk used% read 21.4% against `df`'s 14% because APFS shares one
  container between the System and Data volumes, so `statfs` counted both; it
  now asks macOS for the same "available for important usage" figure Finder
  uses. The network row went blank at random because `getifaddrs` hands back
  **32-bit** byte counters that wrap every 4 GB, and a wrap was read as the
  counter going backwards; it now reads the 64-bit counters via
  `NET_RT_IFLIST2`, the same source as `netstat`.

## Two things fixed since the first preview

- **The MANTA wordmark is back in the panel header.** It is drawn as a CSS mask
  over the theme colour, and WKWebView refuses to use a cross-origin image as a
  mask — every `file://` document gets its own opaque origin, so the element
  reserved its width and then painted nothing. Electron has no such restriction,
  which is why the same file worked there. The UI now loads over a `manta://ui/`
  custom scheme, which gives the document a real origin. Public API, rather than
  the undocumented `allowFileAccessFromFileURLs` preference, which would fail
  silently the day that key is renamed.
- **The glass bezel is gone.** The panel was shown in an NSPopover, which draws
  its own translucent frame, border and arrow around whatever it holds — so
  macOS's chrome sat around the panel's own rounded card, two frames deep. It is
  now a plain borderless window, the way the Electron build always did it. It
  does not steal focus from what you are working in, and closes on an outside
  click, on Escape, or when you switch apps.

## Five things this build already does better

- **The menu-bar icon is drawn with real vector paths**, so the 17° lean is
  properly antialiased. The Electron version had to plot pixels into a PNG
  buffer by hand every second because nothing else was available to it.
- **A wrong-architecture sensor helper can no longer kill sensors.** The
  Electron build caught the asynchronous failure but not the synchronous throw,
  so a bad helper left every reading blank with no retry. This build catches
  both.
- **Phantom drives are filtered at the source.** Mounted disk images and
  synthesised APFS containers are excluded by asking IOKit for the physical
  device behind each driver, rather than by name.
- **Drives are attributed individually and rescanned.** Read/write figures are
  per drive rather than one system-wide total pinned to the first row, drives
  are ordered internal-first so an attached backup disk cannot be labelled with
  the startup disk's used%, and a stick plugged in after launch now appears.
- **The sensor helper costs a twentieth of what it did.** It subscribed to
  every IOReport channel the system publishes — 7,287 — and sampled all of them
  once a second to read five numbers. Scoped to the three groups it actually
  uses (237 channels), sustained CPU went from 12.4% to 0.7% and resident
  memory from 26 MB to 11 MB.

---

## Building it yourself

```bash
bash scripts/bundle-mac-host.sh --universal   # -> dist/native/Manta Monitor.app
```

Source is in `native/mac-host/`. `ui/` is used verbatim — the same files the
Electron build and the Windows host load — and `Bridge.swift` recreates the
`window.monitor` surface `src/preload.js` exposed, so the panel cannot tell the
difference.

To see the panel without a menu bar:

```bash
"dist/native/Manta Monitor.app/Contents/MacOS/Manta Monitor" --shot /tmp/shots
```

That writes `panel.png` and `tray.png`, the native equivalent of the Electron
build's `--screenshot` self-check.
