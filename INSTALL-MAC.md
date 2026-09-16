# Installing Manta Monitor on macOS

Manta Monitor lives in the menu bar and shows what your Mac is doing — CPU and
GPU load, temperatures, power draw, clock speeds, memory, storage, network,
fan and battery. It can also stream that telemetry to a Genki Manta controller
over USB.

Requires **macOS 12 or later**.

---

## Step 1 — Install

1. Unzip **Manta Monitor (native, universal).zip**
2. Drag **Manta Monitor** into your **Applications** folder

That is the whole download: 673 KB, and 1.4 MB once installed. There is
nothing to choose between — the one file runs on both Apple Silicon and Intel,
so you do not need to know which Mac you have.

> It is that small because it is a native Mac app. An earlier build wrapped the
> same panel in a copy of Chromium, which is what made it 148 MB.

---

## Step 2 — First launch

This build is **not yet signed by Apple**, so macOS will refuse it the first
time with a message like *"Apple could not verify Manta Monitor is free of
malware."* That is expected for an in-house build, not a sign anything is
wrong.

To open it the first time:

1. Open **Applications** in Finder
2. **Right-click** (or Control-click) **Manta Monitor** → **Open**
3. Click **Open** in the dialog

If macOS gives you no **Open** option, go to **System Settings → Privacy &
Security**, scroll down, and click **Open Anyway** next to the Manta Monitor
message, then try again. On macOS 15 (Sequoia) and later this is the only
route — right-click → Open no longer bypasses the check on its own.

You only do this once. Afterwards it launches normally.

### If it says "not responding"

*"You can't open the application Manta Monitor because it is not responding."*

That message is misleading: nothing is hung. Manta Monitor has no window and no
Dock icon, so when macOS blocks it the process is killed before it can report
anything, and the Finder describes the silence that way.

It means the download is still flagged as quarantined. Open **Terminal** and
run this, which clears the flag on that one app:

```bash
xattr -dr com.apple.quarantine "/Applications/Manta Monitor.app"
```

Then open it again. If it still refuses and you have the Xcode command line
tools installed:

```bash
codesign --force --deep --sign - "/Applications/Manta Monitor.app"
```

> A future signed and notarized release will install without any of this. It
> needs an Apple Developer account, which is a paid, separate step.

---

## Step 3 — Find it

Manta Monitor has **no Dock icon and no window** — it is a menu bar app. Look
at the **top-right of your screen**, near the clock, for a small square icon
with coloured columns.

**Click it** to open the panel. Click anywhere else to dismiss.
**Right-click** it for the menu, including Quit.

---

## Using it

### The panel

- **COMPACT** — one line per subsystem: CPU, GPU, memory, disk, network
- **FULL** — everything, including per-core load, clocks, power, storage per
  drive, every network interface, and battery
- **Gear icon** — settings

Sections in the full view collapse by tapping their heading, and stay collapsed
next time.

### The menu bar icon

Settings → **MENU BAR** controls what the icon shows:

- **SHOW** — pick any combination of CPU, RAM, GPU, TEMP, NET, DISK, BATT.
  Each one draws its own column.
- **GRAPH** — `LEVELS` is a fixed-size square whose columns fill to the current
  value. `BARS` and `LINE` show recent history instead, and grow wider with each
  metric you add. `OFF` shows the Manta **M** logo.
- **SCALE** — quarter marks at 25 / 50 / 75 so a column can be read at a glance
- **VALUES** — the numbers beside the icon

Each column is one metric, in the order listed, and keeps its own colour. The
grey backing is the full scale, so a short column means a low value rather than
missing data. Hovering the icon names them.

### Connecting the Manta

Plug the pad in by **USB in wired / native mode** — the 2.4 GHz dongle and
Bluetooth do not carry this data. Then turn on **SEND TO MANTA** at the bottom
of the panel. Settings → MANTA LINK shows whether the pad was found.

---

## What macOS cannot provide

These show **—** on purpose rather than a made-up number:

- **GPU temperature.** Apple Silicon has no GPU die sensor. The keys that look
  like one do not change under load, so nothing honest can be shown. Intel Macs
  do report it.
- **Per-app FPS.** macOS exposes no per-application frame counter. The panel
  reports the *display* frame rate and names the foreground app, which equals
  that app's rate only when it is fullscreen.
- **VRAM total.** Apple Silicon shares one pool of memory with the CPU, so a
  separate VRAM figure would be meaningless. Memory in use by the GPU is shown.

---

## If something does not work

**No icon in the menu bar.** If the bar is crowded, macOS hides items that do
not fit — try quitting another menu bar app. Otherwise check Manta Monitor is
actually running in Activity Monitor.

**All temperatures and power show —.** The sensor helper did not start.
Re-unzipping and replacing the app usually fixes it; the helper ships inside
the app bundle.

**SEND TO MANTA is on but the pad shows its own screen.** The pad is most
likely not in wired / native mode. Also try a different USB-C cable — charge-only
cables are common and carry no data.

**CPU temperature looks high.** Apple Silicon runs hot by design: 45–60 °C idle
and 90 °C+ under sustained load is normal, not a fault.

---

## Quitting and uninstalling

**Quit:** right-click the menu bar icon → Quit.

**Uninstall:** quit first, then drag **Manta Monitor** from Applications to the
Bin. To remove its settings as well:

```bash
rm -rf ~/Library/Application\ Support/Manta\ Monitor
```
