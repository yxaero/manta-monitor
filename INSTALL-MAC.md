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

That is the whole download: about 0.8 MB, and about 2 MB once installed.
There is nothing to choose between — the one file runs on both Apple Silicon
and Intel, so you do not need to know which Mac you have.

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

- **COMPACT** — one line per subsystem: CPU, each GPU, memory, disk, network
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

### Starting at login

Settings → SAMPLING → **LAUNCH** adds Manta Monitor to **System Settings →
General → Login Items** (macOS 13 or later), and turning it off removes it. The
switch shows what macOS has registered, so it also reads OFF if you remove the
app from that list yourself. On macOS 12 this build cannot add itself, so the
switch has no effect there and reads OFF again at the next launch; add the app
in **System Settings → Users & Groups → Login Items** instead.

### Connecting the Manta

Plug the pad in by **USB in wired / native mode** — the 2.4 GHz dongle and
Bluetooth do not carry this data. Then turn on **SEND TO MANTA** at the bottom
of the panel. Settings → MANTA LINK shows whether the pad was found.

The pad shows one GPU. On a Mac with more than one — an Intel MacBook Pro with
discrete graphics, a Mac Pro, an eGPU — the panel lists every GPU, and
Settings → MANTA LINK → **GPU** picks the one that is sent. **AUTO** sends the
first GPU macOS lists. The menu bar GPU figure follows the same choice. The
choice is remembered; if that GPU is not found (an eGPU unplugged, say), the
first GPU is sent and Settings says *SAVED GPU NOT FOUND* until it is back.

Apple Silicon Macs have one GPU, so the picker only appears if a GPU chosen
earlier is not found — one picked on another Mac and brought over by Migration
Assistant, say. Choose **AUTO** to clear it.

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
  The same goes for Intel integrated graphics; a discrete card shows its VRAM.
- **Which GPU is warm, on a Mac with two.** The Mac's GPU temperature sensor
  and GPU power reading describe the machine, not a card. With one GPU they are
  that GPU's; with two nothing says which card they belong to, so neither card
  shows them. A card whose own driver reports its temperature and power still
  shows those.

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

**Settings went back to the defaults, or a change is gone after a restart.**
Settings live in `~/Library/Application Support/Manta Monitor/settings.json`.
If that file was edited and no longer reads as JSON, the app starts on the
defaults and keeps your copy as `settings.json.corrupt` in the same folder. A
`theme` or `menubar` entry of the wrong kind (text where a list or a block is
expected) falls back to its default on its own, and the rest of the file still
applies. If the file or folder is locked, a change applies until you quit but
is not saved. The app logs each of these; to see why:

```bash
log show --last 1d --predicate 'subsystem == "com.genki.mantamonitor"'
```

---

## Quitting and uninstalling

**Quit:** right-click the menu bar icon → Quit.

**Update:** quit the running copy first, then replace **Manta Monitor** in
Applications with the new one and open it. Only one copy runs at a time:
opening another while one is running — a new download in Downloads, say —
just opens the running copy's panel, so if nothing seems to have changed, the
old copy is the one still running.

**Uninstall:** quit first, then drag **Manta Monitor** from Applications to the
Bin. To remove its settings as well:

```bash
rm -rf ~/Library/Application\ Support/Manta\ Monitor
```
