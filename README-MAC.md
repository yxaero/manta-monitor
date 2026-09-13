# Manta Monitor on macOS

Start here if you've just copied this folder to a Mac.

**Nothing in the macOS path has ever been compiled**, let alone run. The Swift
sensor helper was written on Windows. So the first job is not building an app —
it's finding out which of its assumptions survive contact with real hardware.

---

## 1. After copying the folder

Copying the whole folder works. Delete four things once it lands, because they
are Windows build output and will either waste space or actively mislead you:

```bash
cd "Manta Hardware Monitor"
rm -rf node_modules dist win/src/MantaMonitor/bin win/src/MantaMonitor/obj
```

`node_modules` matters most: it contains the **Windows** Electron binary, so
`npm start` fails confusingly until you reinstall. `lhm/` can stay — it's
Windows-only but harmless, and it's already gitignored.

Source is ~750 KB; everything above is ~800 MB.

### Working on two machines

There's no git remote yet. The moment you edit on both Macs and the PC you'll
fork the history with no way to merge. Create a private GitHub repo and push
before you start — it also makes `.github/workflows/ci.yml` actually run, which
currently does nothing for want of a remote.

## 2. Install

```bash
xcode-select --install      # Swift toolchain — required
```

That's the only hard requirement. `python3` comes with it. Install `node` only
if you want to run the Electron build or the JavaScript conformance test.

## 3. What builds here, and what doesn't

| Path | On macOS |
|---|---|
| `native/mac-sensors/` | **Yes** — `swift build -c release` |
| `ui/` | Shared verbatim with every host. No build step. |
| `protocol/` | Shared. `python3 deck/manta-link/test_protocol.py` runs here. |
| `src/` (Electron) | Yes, after `npm install` — but see §6 |
| `deck/` | Edit only; it deploys to the Deck |
| **`win/`** | **No.** .NET Framework + WinForms + WebView2 are Windows-only. Don't try. |

## 4. Do this first — the 30-minute probe

```bash
bash native/mac-probe.sh
```

Plug the Manta in by USB (wired, native mode) first. **Run it on both Macs.**
The Intel one is a real control: SMC enumeration may work there and not on the
M1, which instantly tells you whether a failure is the code or the chip.

It answers four things I could not answer from Windows:

1. **Does the Swift helper even compile?** It never has. Expect at least one
   error — `main.swift:183` uses an `Optional.map` with a labelled-tuple
   default, which Swift's type inference sometimes refuses.
2. **Does SMC key enumeration find temperature keys on Apple Silicon?** The
   helper enumerates keys rather than using a per-chip table, which *should*
   be chip-agnostic. Unverified.
3. **Which IOKit class exposes GPU utilisation?** `main.swift` matches
   `IOServiceMatching("IOAccelerator")`, the Intel-era path. Apple Silicon uses
   `AGXAccelerator` under IOGPU, so I expect **GPU load to be null on every
   M-series Mac**. The probe dumps both.
4. **How does macOS enumerate the Manta?** On Windows it appears as two
   interfaces — vendor usage page `0xFF00` and gamepad `0x01` — and the link
   filters on `usagePage`. macOS hidapi reports the device's *primary* usage
   page, so if the gamepad collection is primary that filter matches nothing
   and the link silently never connects. This is the single riskiest unknown.

## 5. Already fixed, blind, from Windows

These are in the code; they need verifying, not writing:

- **`src/sensors/mac.js:79` would have killed the app at startup.** The helper
  was spawned with no `'error'` handler, so a lost exec bit (`EACCES`) or a
  wrong-architecture binary (`ENOEXEC`) raised an unhandled exception that took
  down the whole Electron main process. Restart paths are now funnelled through
  one guarded call, since a failed spawn can emit both `'error'` and `'exit'`.
- **Disk showed ~100% full on every modern Mac.** Since Catalina, `/` is the
  sealed read-only system volume. Now prefers `/System/Volumes/Data`.
- **The panel may have been unreachable.** `tray.on('click')` together with
  `setContextMenu()` — macOS suppresses click when a menu is attached.
  Left-click now opens the panel, right-click pops the menu.
- **Universal-binary output path** added to the helper lookup
  (`.build/apple/Products/Release/`, which differs from `.build/release/`).

Still wrong and *not* fixed, because it needs a design decision: the thermal
thresholds in `ui/panel.js` are tuned for a Windows desktop (CPU warn 80 / bad
88). Apple Silicon idles 45–60 °C and sustains 100–108 °C, so **a MacBook will
read permanently red** until per-platform limits move into the snapshot.

## 6. The decision waiting for you

Two ways to ship on macOS, and it mirrors a choice already made on Windows.

**Electron** (`src/`, exists today) — a few days to a running app, because the
code is written. Produces a **~250 MB** `.app`. That is the same size problem
that was rejected on Windows, for the same reason.

**Native Swift + WKWebView** — roughly **3–5 MB**, reusing `ui/` verbatim
exactly as the Windows host does. `NSStatusItem` gives the iStat-Menus shape
(live text beside the menu-bar icon) natively. About two weeks.

The Windows app moved from Electron to a native host and went from 242 MB to
4 MB. The same argument applies here. If you take the native route, the pattern
to copy is `win/src/MantaMonitor/`: a thin host, `ui/` untouched, and a bridge
script that recreates the `window.monitor` surface — `win/src/MantaMonitor/Bridge.js`
is ~40 lines and ports almost directly to `WKScriptMessageHandler`.

**Don't start either until the probe has run.** If GPU load turns out to need
the private IOReport framework, that is a meaningful chunk of work and it
belongs in the estimate.

## 7. Distribution realities

- **The Mac App Store is impossible.** App Sandbox forbids `IOServiceOpen` on
  `AppleSMC`, which is how temperatures are read. Developer ID + notarization
  is the only channel.
- **$99/year Apple Developer account**, 1–2 days to enrol. Needed before any
  signed build exists.
- **Ship universal.** `swift build -c release --arch arm64 --arch x86_64`.
  You have both architectures on your desk, which is the ideal test matrix.
- **FPS is not possible on macOS.** There is no injection-free per-present API.
  `ui/panel.js` already handles this and shows `—`; don't revisit it.

## 8. Honest scope for a macOS v1

**Ships:** CPU load and per-core load, CPU temperature (SMC), GPU temperature
(SMC), memory, storage capacity and throughput, network, and the Manta link.

**Marked unsupported, deliberately:** FPS, CPU/GPU power, core clocks, GPU
hotspot, VRAM (unified memory makes the number a lie), per-drive temperature.
GPU *load* may join this list depending on what the probe finds.

---

## Reference

| File | What it is |
|---|---|
| `native/mac-probe.sh` | The step-zero diagnostic. Start here. |
| `native/mac-sensors/Sources/main.swift` | SMC + IOKit helper. Never compiled. |
| `src/sensors/mac.js` | Electron provider that drives the helper |
| `protocol/sysmon-v1.md` | Wire format — normative, shared by all platforms |
| `README.md` | Project overview |
| `deck/README.md` | The Steam Deck equivalent of this document |
