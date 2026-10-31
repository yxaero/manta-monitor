# Installing Manta Monitor on Windows

Manta Monitor lives in the notification area and shows what your PC is doing —
CPU and GPU load, temperatures, power draw, clock speeds, memory, storage,
network and battery. It can also stream that telemetry to a Genki Manta
controller over USB.

Requires **64-bit Windows 10 version 1903 or later**, or any **Windows 11**.

There is nothing to install. You unzip it and run it: no installer, no
administrator rights to start it, no background service. Everything it writes
stays in one `data` folder beside the program, so the whole thing runs from a
USB stick if you want it to.

---

## Step 1 — Pick a download

Two zips. **The same application** — identical features, identical readings.
They differ only in how the files are arranged once unzipped.

| File | Size | Unzips to |
|---|---|---|
| `Manta Monitor 0.1.0 (single file).zip` | 1.8 MB | One file: `Manta Monitor.exe` |
| `Manta Monitor 0.1.0 (portable, x64).zip` | 1.9 MB | `Manta Monitor.exe` and an `app` folder |

Take the single file unless you have a reason not to. The folder version keeps
its libraries as ordinary files on disk, which makes them easy to inspect and
lets antivirus software see them individually — some managed environments
prefer that.

## Step 2 — Unzip it

1. **Right-click** the zip → **Extract All…**
2. Pick where it should live — Desktop, Documents, or a USB stick all work

Extract it somewhere you can write to. Program Files is read-only for normal
users; the app copes by putting its settings in `%APPDATA%` instead, but there
is no reason to make it.

## Step 3 — Run it

Open the extracted folder and double-click **Manta Monitor.exe**.

This build is **not code-signed**, so Windows will stop it the first time with a
blue *"Windows protected your PC"* box. That is expected for an in-house build,
not a sign anything is wrong.

1. Click **More info**
2. Click **Run anyway**

You only do this once per machine.

> A future signed release will start without the warning. Code signing needs a
> purchased certificate, which is a separate step.

---

## Step 4 — Find it

Manta Monitor has **no taskbar button and no window**. It is a notification-area
app — the row of small icons at the **bottom-right of your screen**, next to the
clock.

**Windows almost certainly hid it.** New icons go into the overflow tray by
default, behind the **`^` arrow**. Click that arrow and look for a small square
icon with coloured columns.

To keep it visible, **drag the icon out of the overflow popup** and drop it onto
the taskbar next to the clock. It stays there. (On Windows 11 you can also use
**Settings → Personalisation → Taskbar → Other system tray icons** and switch
Manta Monitor on.)

**Click** the icon to open the panel. Click anywhere else to dismiss it.
**Right-click** it for the menu, including Quit.

---

## Step 5 — Turn on full sensor access

Out of the box, Windows lets any program read GPU load, GPU temperature, memory,
and network throughput. It does **not** let an ordinary program read CPU
temperature, CPU package power, core clock speeds, or drive temperatures — those
come from CPU model-specific registers and direct disk access, which need
administrator rights.

Until you grant that, those fields show **—** rather than a made-up number, and
the panel puts an amber bar across the top saying so with an **ENABLE** button
in it. Clicking that is the whole job.

You can also get there from **gear icon** → **MANTA LINK** → **SENSORS**.
That line reads *LIMITED — CPU TEMP & POWER SHOW "—"* until you click the
**ENABLE** button beside it. Windows asks for permission, the app restarts with
rights, and the line changes to *FULL · CPU TEMP & POWER LIVE*.

The ENABLE button disappears once access is granted, so if you do not see it,
you already have it.

This is per-launch unless you also turn on **LAUNCH AT LOGIN**. If you would
rather not grant it at all, everything else keeps working — you simply see
dashes where those readings would be.

---

## Using it

### The panel

- **COMPACT** — one line per subsystem: CPU, GPU, memory, disk, network
- **FULL** — everything, including per-core load, clocks, power, storage per
  drive, every network interface, and battery on a laptop
- **Gear icon** — settings

Sections in the full view collapse by clicking their heading, and stay collapsed
next time.

### Keeping the panel open

By default the panel behaves like a menu: click the tray icon to open it, click
anywhere else and it closes.

**Drag it by its header and it stops doing that.** It becomes an ordinary
floating window that stays where you put it and stays open while you work in
other apps — useful if you want to watch load during a game or a build. A **×**
appears in the header; click it to close and go back to menu behaviour. Its
position is remembered, so it reopens where you left it.

If it ends up somewhere awkward — a monitor you later unplug, say — it falls
back to opening at the tray.

### The tray icon

Settings → **TRAY** controls what the icon shows:

- **SHOW** — pick any combination of CPU, RAM, GPU, TEMP, NET, DISK, BATT
- **GRAPH** — `LEVELS` fills one column per metric to its current value.
  `BARS` and `LINE` show recent history instead, stacked one band per metric.
  `OFF` shows the Manta **M** logo.
- **SCALE** — quarter marks at 25 / 50 / 75 so a column can be read at a glance
- **VALUES** — puts the numbers in the hover tooltip

The Windows notification area gives every icon the same small square — 16 pixels
at 100% scaling, more at 125% and 150%. Everything is drawn to fit it, so adding
metrics makes each one narrower rather than making the icon wider. Two or three
metrics stay comfortably readable; all seven is dense by the nature of the
space.

Windows also has no way to print live text beside a tray icon, so **VALUES**
puts the numbers in the tooltip that appears when you hover the icon. The
tooltip is limited by Windows to 63 characters, so with many metrics selected
the last few are left out.

### Connecting the Manta

Plug the pad in by **USB in wired / native mode** — the 2.4 GHz dongle and
Bluetooth do not carry this data. Then turn on **SEND TO MANTA** at the bottom
of the panel. Settings → MANTA LINK shows whether the pad was found.

---

## What needs administrator rights

These read **—** until you use **ENABLE** (Step 5):

- **CPU temperature** and **CPU package power** — from model-specific registers
- **Core clock speeds** — same source
- **Drive temperature and SMART health** — needs direct disk access

These work without any of that:

- GPU load, temperature, clock and power
- Memory used / total, swap
- Network throughput per adapter
- Battery charge and time remaining on a laptop
- CPU load, overall and per core

## What this build does not provide

- **Per-app FPS.** The frame-rate counter needs a capture backend that is not in
  the portable build, so FPS reads **—**. Nothing else depends on it.
- **Two GPUs at once.** The panel shows one adapter. On a PC with an
  integrated chip plus a discrete card, it auto-picks the one with the most
  dedicated video memory — your discrete card, not the one built into the
  processor. On a PC with **two real discrete GPUs**, that guess has no
  principled way to know which one you mean; run `Manta Monitor.exe
  --sensors` to write `data\sensors.txt` with every adapter's exact name,
  then close the app, add `"gpuOverride": "<part of that name>"` to
  `data\settings.json` — for example `"gpuOverride": "3090"` — and start it
  again. Whichever adapter it picks is still the only one shown; the other
  one's readings are not tracked at all.

---

## If something does not work

**No icon anywhere.** It is in the overflow tray behind the `^` arrow — see
Step 4. If it is genuinely absent, check Task Manager for "Manta Monitor".

**A dialog says it needs the Edge WebView2 runtime.** The panel is drawn with
the same engine as Edge. It ships with Windows 11 and reached most Windows 10
machines through Windows Update, but not all. Click **Yes** and the app opens
Microsoft's download page; install it, then start Manta Monitor again.

**CPU temperature and clocks show —.** That is Step 5. They need administrator
rights and stay blank until you grant them.

**Drive temperatures are missing but everything else is fine.** Same cause —
SMART needs the same elevation.

**SEND TO MANTA is on but the pad shows its own screen.** The pad is most likely
not in wired / native mode. Also try a different USB-C cable — charge-only
cables are common and carry no data.

**Something else.** The app writes `data\manta-monitor.log`. It records what
hardware was detected and what failed, and is the right thing to send with a
bug report.

---

## Where it keeps things

The app creates one folder, `data`, next to itself on first run. Everything it
writes goes in there and nowhere else, which is what makes it portable:

| In `data\` | What it is |
|---|---|
| `settings.json` | Your settings. Delete it to start fresh. |
| `manta-monitor.log` | Diagnostic log |
| `webview-data\` | Panel rendering cache |
| `LICENSE`, `THIRD-PARTY-NOTICES.md` | Licences, written out by the single-file build |
| `WebView2Loader.dll` | Written out by the single-file build — see below |

Nothing is written anywhere else on your PC, with the one exception of the
launch-at-login setting. If you extracted somewhere read-only, `data` goes to
`%APPDATA%\Manta Monitor` instead.

Keeping it separate means an upgrade is safe: replace the exe (and the `app`
folder, if you took that version) and your settings carry over untouched.

> **Why the single-file build still writes a DLL.** The panel is drawn by
> Microsoft's WebView2, which is loaded through a small native library. Windows
> can only load a native library from a real file on disk, so that one file is
> unpacked into `data` the first time you run it. Everything else stays inside
> the exe.

## Quitting and uninstalling

**Quit:** right-click the tray icon → **Quit Manta Monitor**.

**Uninstall:** turn **LAUNCH AT LOGIN** off first, then quit and delete the
folder. That is the whole removal — nothing is installed elsewhere.

Turning off launch-at-login matters because it is the one thing that lives
outside the folder: a single registry entry named `Manta Monitor` under
`HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Run`. If you
deleted the folder without switching it off, remove that value and Windows will
stop trying to start a program that is no longer there.
