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
| Download | 148 MB universal / 78 MB arm64 | **about 0.8 MB** |
| Installed | 380 MB | **about 2 MB** |
| Memory in use | ~141 MB | **~68 MB** |
| Architectures | separate arm64 / universal downloads | **one universal file** |

The application itself was only ever about 2 MB — 98.6% of the Electron bundle
was Chromium. This is the same move the Windows host already made, which went
from 242 MB to 4 MB.

Because a native binary is small, carrying **both** processor architectures
adds about 260 KB to the download rather than 70 MB, so there is only one file
and nobody has to know which Mac they have.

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

If you edit that file by hand and it no longer parses, the app starts on the
defaults and keeps your file as `settings.json.corrupt` beside it — the next
change in the panel rewrites `settings.json`, the copy stays. A save that fails
(a locked file, a read-only folder) still applies the change until you quit.
Both are logged to stderr and to the system log:

```bash
log show --last 1h --predicate 'subsystem == "com.genki.mantamonitor"'
```

A hand-edited poll rate is held to 250–5000 ms, as on Windows and Linux. A
hand-edited `theme` or `menubar` that is not an object, or one of their fields
with the wrong type (`"metrics": "cpu"` rather than `["cpu"]`), keeps the
default and says so in the same log; the rest of the file still loads.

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
"Manta Monitor.app/Contents/MacOS/Manta Monitor" --selftest-gpus protocol/gpu-selection-vectors.json   # GPU list + which GPU is sent
"Manta Monitor.app/Contents/MacOS/Manta Monitor" --selftest-sysmon     # readings, not display values, go to the pad
"Manta Monitor.app/Contents/MacOS/Manta Monitor" --selftest-settings   # how settings.json is read
"Manta Monitor.app/Contents/MacOS/Manta Monitor" --version             # the bundle's version, starts nothing
```

`--dump` also writes `frame: f1 01 01 …` to stderr: the first 10 bytes the
link sends for the sample in the JSON. They are encoded from the readings,
not from the JSON's values, which are rounded for display — so a CPU load
shown as `63.5` is sent as 63 when it was read as 63.46
(`protocol/sysmon-v1.md` §3, rule 6). With stderr closed the line is
dropped, and `--dump > snap.json 2>&-; echo $?` still prints `0`.

`--selftest-sysmon` holds that rule on the app's own poll — the call the menu
bar and `--dump` take each sample with — fed fixed readings in place of the
CPU counters, the RAM figure and the sensor helper, and checks the frame the
link would send for each sample. The readings sit where display rounding
would move each byte, for whichever GPU is sent, and include 20 MiB used of
a 512 MiB pool, which the rounded value would send as 0, *no data*. It opens
no pad and starts no helper. The link only takes readings that `Sensors.swift`
made, so code anywhere else that handed it the rounded snapshot would not
compile.

`--selftest-settings` holds the poll-rate rule to the same table as Windows
(`--check-protocol`, "poll rate") and Linux (`linux/tests/test_settings.py`),
and checks the theme / menu bar merge; it reads and writes no settings file.

`--conformance` and `--selftest-gpus <vectors.json>` exit 1 when the file they
are given is missing, unreadable or holds no vectors, so a mistyped path fails
rather than reading as "passed: 0/0". `--conformance` needs the path, and
holds each vector's `expect` to the first 10 bytes of the frame, as every
other runner does: one listing fewer or more bytes fails and says so. A
malformed entry (a vector without a snapshot, a GPU case whose `gpus` is not a
list of `[id, name]` pairs — the id a string, the name a string or null, as in
`protocol/gpus.md` — or whose `expect` is incomplete) is that
entry's own FAIL line; the entries after it are still checked and the run
still ends with its summary line.

The sensor helper's memory should hold steady. Run it alone and read its
footprint a few minutes apart: after the first minute it stays put (about
5 MB on an M1).

```bash
"Manta Monitor.app/Contents/Resources/manta-sensors" > /dev/null & pid=$!
vmmap --summary $pid | grep 'Physical footprint:'   # again a few minutes later
kill $pid
```

The snapshot lists every GPU (`gpus`) and sends one (`gpu`, chosen in Settings →
MANTA LINK, default the first) — `protocol/gpus.md`. An M1 has exactly one.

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
  memory from 26 MB to 11 MB. It now stays there: each sample is made in its
  own autorelease pool, where before the helper grew by about 4 KB a second,
  some 300 MB a day, for as long as it ran.

---

## Building it yourself

```bash
bash scripts/bundle-mac-host.sh --universal   # -> dist/native/Manta Monitor.app
```

The app icon is made from `build/icon.png` with `sips` and `iconutil`, which
ship with macOS, unless an Electron build's `icon.icns` is already in
`dist/mac-universal/`. The bundle is put together and signed in
`dist/native/.staging` and replaces the previous one only once
`codesign --verify` passes, so a build that fails leaves the last good app
where it was.

Source is in `native/mac-host/`. `ui/` is used verbatim — the same files the
Electron build and the Windows host load — and `Bridge.swift` recreates the
`window.monitor` surface `src/preload.js` exposed, so the panel cannot tell the
difference.

To see the panel without a menu bar:

```bash
"dist/native/Manta Monitor.app/Contents/MacOS/Manta Monitor" --shot /tmp/shots
```

That writes `panel.png` and `tray.png`, the native equivalent of the Electron
build's `--screenshot` self-check. The capture window is never on screen, so
WebKit runs the page as hidden and would not advance CSS transitions; `--shot`
turns transitions and animations off so every switch is drawn in its final
position. Add `--eval '<js>'` to run script in the panel 3 s in, before the
shot — clicking one of its own controls, say. That click is a real change and
is saved to `settings.json` like one made by hand, except LAUNCH AT LOGIN:
`--shot` never adds or removes a login item. `TRAY` and `TOOLTIP` lines give
the menu-bar icon's style and size and its hover text.

`--shot` and `--dump` run beside a copy that is already running. An ordinary
launch does not: a second copy (by bundle id, at any path) logs "already
running", opens the running copy's panel and quits.
