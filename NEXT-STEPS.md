# What to do next

Status as of 2026-09-15, after a full day on the Mac and the Steam Deck.
Ordered by what unblocks the most. Every command here is run **on the Mac**
unless it says otherwise.

---

## 0. The two-minute test that is still outstanding

**Plug the Manta into the Mac and check it enumerates.** This is the single
riskiest unknown in the whole macOS app and it has never been tested — the pad
went straight to the Deck and stayed there.

`src/manta-link.js:68` filters devices on `usagePage === 0xFF00`. On Windows the
pad presents two interfaces and that filter picks the vendor one. macOS hidapi
reports the device's *primary* usage page, so **if the gamepad collection is
primary, the filter matches nothing and the link silently never connects** — no
error, just a pad that never receives anything.

```bash
# with the pad plugged into the Mac, wired / native mode
node -e '
const HID = require("node-hid");
const d = HID.devices(0x0079, 0x198c);
if (!d.length) return console.log("NOT ENUMERATED — check cable and native mode");
d.forEach(x => console.log(
  "usagePage=0x" + (x.usagePage||0).toString(16),
  "usage=0x" + (x.usage||0).toString(16),
  "iface=" + x.interface, "|", x.path));
console.log(d.some(x => x.usagePage === 0xFF00)
  ? "OK — the 0xFF00 filter will match"
  : "PROBLEM — no interface reports usagePage 0xFF00; the filter needs changing");'
```

We already know from the Deck that the pad exposes **five** USB interfaces —
three USB audio, an Xbox-360 vendor interface, and the HID one. That makes the
"which collection is primary" question a real coin flip, not a formality.

If it fails, the fix is to match on the report descriptor prefix `06 00 FF`
instead of `usagePage`, the same rule `deck/manta-link/main.py` uses.

---

## 1. Create a git remote

There are **24 uncommitted files** and **no remote**. This blocks three things
at once: the Deck store submission needs a public commit to point a submodule
at, `.github/workflows/ci.yml` does nothing without one, and editing on two
machines will fork the history with no way to merge.

```bash
cd "/Users/eddie2/Desktop/Manta Hardware Monitor"
git add -A
git commit -m "macOS sensors, Deck sensor fixes, packaging"
# create a private repo on GitHub, then:
git remote add origin git@github.com:<you>/manta-monitor.git
git push -u origin master
```

Do this before anything else in section 3.

---

## 2. Known bugs with known fixes

### 2a. Windows reports clocks in the wrong unit

`src/sensors/windows.js:192` passes LibreHardwareMonitor's clock straight
through, but LHM reports **MHz** while the UI formats `clock` as **GHz**
(`f1(clock) + ' GHz'`, meters capped at 5 and 2.6, and `mock.js` walks `cpuc`
over 3.2–5.7). Your shipped Windows app is displaying something like
"4200.0 GHz".

Fix: divide by 1000, exactly as `src/sensors/mac.js` now does with its `ghz()`
helper. One line. Untested here because there is no Windows machine on this
desk.

### 2b. Thermal thresholds are tuned for a Windows desktop

`ui/panel.js:386` hardcodes warn 80 / bad 88. Apple Silicon idles 45–60 °C and
sustains 92 °C under load, so a MacBook shows **red during normal use**. The
temperature itself is now accurate, so this is the last thing making the panel
misleading.

Fix: move the thresholds into the snapshot per platform rather than retuning
the constant — the Deck, a MacBook and a Windows desktop all want different
numbers.

### 2c. The Deck's "Set up MangoHud logging" button writes a file nothing reads

`setup_config()` writes `~/.config/MangoHud/MangoHud.conf`, but Gaming Mode's
`mangoapp` is started by Steam with
`MANGOHUD_CONFIGFILE=/run/user/1000/gamescope.<random>/mangohud.config` and
**never reads the user config**. The button therefore cannot work.

The sequence that does work, verified on hardware, needs no per-game launch
options and no game restart:

```bash
cfg=$(ls -t /run/user/1000/gamescope.*/mangohud.config | head -1)
grep -q output_folder "$cfg" || printf 'output_folder=/tmp/manta-fps\nlog_interval=100\n' >> "$cfg"
mangohudctl set reload_config true
mangohudctl set log_session true
```

Rewrite `setup_config()` to do that, keeping the user-config write as a
fallback for Desktop Mode. Note the gamescope path is per-session and random,
so it must be globbed each time, and `control=mangohud` (already in that file)
is what makes `mangohudctl` work at all.

### 2d. The macOS helper subscribes to 30× more IOReport channels than it uses

`native/mac-sensors/Sources/main.swift:295` calls `IOReportCopyAllChannels` and
subscribes to everything: **7,287 channels, of which 237 are used**. The rest
are AOP endpoints, WLAN counters and AMC stats, sampled and discarded every
second. It is the main reason the helper spikes to ~20% CPU.

Fix: `IOReportCopyChannelsInGroup` scoped to `Energy Model`, `CPU Stats` and
`GPU Stats`. This is my own inefficiency and the biggest single CPU win
available.

---

## 3. Shipping to other people

### 3a. Steam Deck — the Decky store

The easiest path for anyone who is not you. Users then install from Decky's
built-in store with two taps.

Submission is a PR to
[decky-plugin-database](https://github.com/SteamDeckHomebrew/decky-plugin-database)
adding the plugin as a git submodule under `/plugins`, followed by review from
a Loader team member and basic community testing.

Three gaps to close first:

1. **A public git remote** (section 1) — the submodule must point at a commit.
2. **`deck/manta-link/plugin.json` has `"image": ""`** — the store card needs one.
3. **No `README.md` or `LICENSE`** in `deck/manta-link/`.

Also worth writing into that README: the plugin requests `"flags": ["root"]`,
which reviewers scrutinise. The justification is solid — hidraw writes and
root-only RAPL — but state it explicitly.

**Until then**, to put it on another Deck:

```bash
bash deck/make-plugin-zip.sh          # -> dist/manta-link.zip (10 KB)
bash deck/serve-setup.sh              # serves it over the LAN
```

On the other Deck: Decky → Settings → enable **Developer mode**, then
Decky → Developer → **Install Plugin from URL**, paste
`http://<your-mac-ip>:8777/manta-link.zip`. No SSH, no terminal.

If that Deck is not on your network, the same zip works via
Decky → Developer → **Install Plugin from ZIP** from a USB stick.

### 3b. macOS — a signed, notarized DMG

Everything buildable without an Apple account is done: the Swift helper is
bundled universal, entitlements are written, hardened runtime is configured,
the icon is generated, and `npm run build:mac` is wired up.

What remains is only what the account buys:

1. **Enrol in the Apple Developer Program** — $99/year, 1–2 days.
2. Install a **Developer ID Application** certificate in the login keychain.
3. Export `APPLE_ID`, `APPLE_APP_SPECIFIC_PASSWORD`, `APPLE_TEAM_ID`.
4. Flip `notarize: false` → `true` in `electron-builder.yml:168`.
5. `npm run build:mac`

The Mac App Store is **not** an option and never will be: App Sandbox forbids
`IOServiceOpen` on `AppleSMC`, which is how every temperature is read. That is
the same reason iStat Menus ships a DMG.

---

## 4. Optional, in rough value order

- **Per-app FPS on macOS.** Currently display-wide, attributed to the
  foreground app only when it is fullscreen. There is no per-app frame counter
  in macOS — not publicly and not privately; I scanned SkyLight for nine
  candidate symbols and only the display-wide one exists. iStat Menus has the
  same limitation, which is why it says "GPU Frames Per Second".
- **Windows app icon.** `build/icon.png` works for Windows too and would close
  the `TODO(launch-blocker)` at `electron-builder.yml:104`, but it swaps the
  bar-graph tile for the M mark. A design call, not a fix — one uncommented
  line.
- **Memory pressure on macOS.** The metric Mac users actually reason about;
  "6.0 of 8 GB used" reads alarming while pressure is green. The compressor
  page counts come from the `host_statistics64` call the helper already makes.
- **Thermal state** via `NSProcessInfo.thermalState` — public API, a few lines,
  genuinely meaningful on a fan-limited laptop.
- **Top processes by CPU and memory** — the most-used part of iStat Menus, and
  `systeminformation` already provides it.
- **Native Swift host instead of Electron.** ~250 MB → single-digit MB, reusing
  `ui/` verbatim as the Windows host does. Cheaper than the original estimate
  now that the Swift helper already does all the privileged work; what is left
  in Electron has direct Mach/POSIX equivalents. Worth doing *before* the
  section 4 features, so they are not built twice.

---

## Reference — what changed today

**macOS.** The Swift helper had never been compiled; it built first try. CPU
temperature read 78 °C on an idle M1 (Apple Silicon reports each core sensor
four times with per-sensor offsets; a plain `max` picked the inflated variant) —
now 43 °C. GPU temperature genuinely does not exist on M1 and is correctly
absent rather than fabricated. CPU/GPU power and E/P core clocks now work via
IOReport, contradicting the README's "deliberately unsupported". Added fan,
battery, VRAM, memory-cached and display FPS. Network rates read a permanent
0.0 because `round1` on MB/s collapsed everything under 50 KB/s — fixed in both
`mac.js` and `windows.js`. Packaging shipped **no sensor helper at all**, so a
DMG would have installed with every value blank.

**Steam Deck.** Transport verified: `write()` works, because the kernel falls
back to `SET_REPORT` when there is no interrupt OUT endpoint — the `-ENOSYS`
fear in `deck/README.md` was never true for hidraw. `deploy.ps1` could never
have worked (it scp'd into a root-owned directory). The panel was dead from a
missing `React` import while the backend logged nothing. Every APU sensor was
wrong: `gpu_busy_percent` is an instantaneous sample reading 0 or 99 at random,
`power1_average` is `slowPPT` (whole-APU budget), RAPL `package-0` is the whole
socket. All now come from the `gpu_metrics` table — **which must be read before
any other amdgpu node**, or it returns zeros.

Full detail lives in `deck/README.md` and `README-MAC.md`, both updated with
the hardware measurements rather than the original assumptions.
