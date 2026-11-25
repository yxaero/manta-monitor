# Installing Manta Monitor on Linux

Manta Monitor shows what your PC is doing — CPU and GPU load, temperatures,
power, clock speeds, memory, storage, network, fans and battery — and can
stream that telemetry to a Genki Manta controller over USB.

It shows **every GPU** in your machine and sends **one** of them to the Manta:
the first GPU on the system unless you pick another in Settings.

It is a small native app (Python + GTK + WebKit) and installs for your user
only — no root, nothing outside your home directory, except the optional USB
rule in Step 3.

---

## Step 1 — Requirements

Python 3.9 or newer, GTK 3 and WebKit2GTK with their Python bindings. Most
desktops already have them. If not, one command installs them:

| Distribution | Command |
|---|---|
| Debian 12+, Ubuntu 22.04+, Mint, Pop!_OS | `sudo apt install python3-gi python3-gi-cairo gir1.2-gtk-3.0 gir1.2-webkit2-4.1` |
| Fedora | `sudo dnf install python3-gobject gtk3 webkit2gtk4.1` |
| Arch, Manjaro, EndeavourOS | `sudo pacman -S --needed python-gobject gtk3 webkit2gtk-4.1` |

On Debian 11 and other older releases use `gir1.2-webkit2-4.0` instead of
`-4.1`; Manta Monitor accepts either.

You do not have to work this out in advance: `install.sh` checks, and if
something is missing it prints the exact command for your distribution.

**Optional, for a tray icon:**

| Distribution | Command |
|---|---|
| Debian, Ubuntu | `sudo apt install gir1.2-ayatanaappindicator3-0.1` |
| Fedora | `sudo dnf install libayatana-appindicator-gtk3` |
| Arch | `sudo pacman -S --needed libayatana-appindicator` |

Without it Manta Monitor runs as a normal window instead — see Step 4.

---

## Step 2 — Install

```bash
tar xzf manta-monitor-0.2.0-beta-linux.tar.gz
cd manta-monitor-0.2.0-beta-linux
./install.sh
```

That puts the app in `~/.local/share/manta-monitor`, a `manta-monitor`
command in `~/.local/bin`, and **Manta Monitor** in your applications menu.
The download works on any processor (x86-64, ARM, Raspberry Pi): it contains
no compiled code.

Start it from the menu, or run `manta-monitor`.

From a source checkout, `linux/install.sh` installs the same way, and
`linux/build.sh` builds the download above.

---

## Step 3 — Allow it to talk to the Manta (once)

Sending telemetry needs write access to the Manta's USB HID interface
(`/dev/hidraw*`), which Linux gives only to root by default. Run, once:

```bash
./install.sh --udev
```

It asks for your password and installs `/etc/udev/rules.d/60-manta-link.rules`,
one line per Manta model:

```
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="1a34", ATTRS{idProduct}=="0833", TAG+="uaccess", MODE="0660"
```

**Why this and not "run it as root":** the rule matches *only* the Manta's
USB IDs, and `uaccess` gives access to whoever is logged in at the computer,
for as long as they are logged in — no group to join, no logout. Nothing else
on your system gains any permission. `./install.sh --udev-print` shows the
rule without installing anything.

Unplug and replug the Manta after installing the rule. Then switch on
**SEND TO MANTA** at the bottom of the panel.

If you skip this step, Manta Monitor says so instead of quietly finding
nothing. Started from a terminal, it prints

```
manta-monitor: manta link: permission denied on /dev/hidraw3 - install the udev rule (install.sh --udev), then replug the pad
```

as soon as a Manta is plugged in, and `manta-monitor --dump --once` shows the
same message under `__link` → `error`.

> The Manta must be connected **by USB cable in wired mode**.

---

## Step 4 — Where to find it

**With a tray** (KDE Plasma, Cinnamon, XFCE, MATE, Budgie, Ubuntu's GNOME):
a Manta icon appears in the system tray. Click it for **Show panel**, **Send
to Manta** and **Quit**. The panel closes when you click elsewhere; drag it by
its header to leave it open where you put it (the **×** closes it again).

**Stock GNOME** (Fedora, Debian's GNOME) has no tray. Manta Monitor detects
this and opens as a normal window instead; closing the window quits it. For a
tray icon on GNOME, install the **AppIndicator and KStatusNotifierItem
Support** extension (`gnome-shell-extension-appindicator` on most
distributions), log out and in, and start Manta Monitor again.
`manta-monitor --window` forces the window either way.

**Launch at login** is in Settings. It adds
`~/.config/autostart/manta-monitor.desktop`, which starts it quietly in the
tray (or minimised, without one). If the desktop's tray comes up after it,
Manta Monitor waits up to 15 seconds for the tray before settling for a
window.

---

## Choosing the GPU that is sent

Every GPU is listed in the panel. The Manta has room for one, so one GPU is
sent to it: by default the first GPU on the system — on Linux, the
lowest-numbered `/sys/class/drm/cardN`. With more than one GPU, the one being
sent is tagged **MANTA**; to send another, open **Settings → MANTA LINK →
GPU** and click it. **AUTO** goes back to the default. The choice is
remembered. On a machine with one GPU there is nothing to choose and the GPU
line does not appear — unless a GPU you chose earlier is no longer there: then
the line shows **AUTO** and your one GPU, so that you can clear the old
choice.

If the GPU you chose is missing — an eGPU unplugged, a card removed, a driver
reset — the first GPU is sent and Settings says *SAVED GPU NOT FOUND*. Your
choice is kept until you click **AUTO** or another GPU: Manta Monitor looks
for GPUs again every 10 seconds, so once that GPU is back it is sent again.
If it is gone for good, click **AUTO**: the note goes away, and on a machine
left with one GPU so does the GPU line.

---

## What each GPU can report

All readings come from the kernel's own files, without root. What is
available depends on the driver:

| GPU | Load | Temp | Hot spot | Power | Clock | VRAM |
|---|---|---|---|---|---|---|
| AMD (amdgpu) | yes | yes | discrete cards | yes | yes | yes |
| NVIDIA (proprietary driver) | yes | yes | — | yes | yes | yes |
| Intel integrated (i915 / xe) | **—** | **—** | — | **—** | yes | shared memory |
| NVIDIA (nouveau), others | — | usually | — | sometimes | — | — |

**Intel integrated graphics** show only their clock. Linux publishes GPU busy
time for Intel only through the kernel's performance counters, which need
root (or a system-wide setting) to read, and Intel iGPUs have no temperature
sensor or power meter of their own — their heat and power are part of the
CPU package. VRAM is shown as a dash because there is none: the iGPU shares
system memory.

**NVIDIA** readings come from `nvidia-smi`, which ships with the proprietary
driver. Without it the card is listed by name only.

**Laptops with two GPUs** — Manta Monitor leaves the discrete GPU free to
power down. While it is asleep it shows dashes (its VRAM size stays), and
while the panel is closed it is read only every 30 seconds unless it is the
GPU being sent to the Manta, because reading it every second would keep it
awake and drain the battery. Opening the panel reads it straight away.

A dash in the panel always means *no reading* — never a guessed value.

CPU power is usually a dash too: since 2020 the kernel only lets root read
the CPU's energy counter (Intel RAPL).

---

## Uninstall

```bash
~/.local/share/manta-monitor/uninstall.sh
```

It closes Manta Monitor first if it is running, then removes the app, the
launcher, the menu entry and the launch-at-login entry. Your settings stay in
`~/.config/manta-monitor` unless you add `--purge`, which also clears the
panel's cache in `~/.cache/manta-monitor`; `--udev` also removes the USB rule
(asks for your password).

---

## Troubleshooting

- **`manta-monitor: command not found`** — `~/.local/bin` is not on your
  `PATH` on some distributions until you log in again. Run
  `~/.local/bin/manta-monitor` meanwhile.
- **The panel is blank** — run `manta-monitor` from a terminal; errors are
  printed there. `MANTA_DEBUG=1 manta-monitor` also prints the panel's own
  console.
- **The panel is larger (or smaller) than expected** — it is scaled with
  your desktop's text: GNOME's Large Text, KDE's or Xfce's font DPI, or
  `Xft.dpi` in `~/.Xresources`. At 120 dpi (125 %) the whole panel is a
  quarter larger, as the desktop's text is; the window is sized to match.
  Change the scaling there; an open panel follows when the desktop applies
  the change to running apps.
- **Check the readings without the GUI** — `manta-monitor --dump --once`
  prints one snapshot as JSON, including what the GPU list contains, and
  then a `frame:` line with the first 10 bytes the Manta would be sent for
  it (on stderr, so `2>/dev/null` leaves only the JSON). Nothing is sent.
