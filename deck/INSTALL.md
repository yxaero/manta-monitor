# Installing Manta Link on a Steam Deck

Manta Link streams the Deck's telemetry — CPU, GPU, RAM, temperatures, power
and FPS — to a Genki Manta controller over USB. It runs as a **Decky Loader**
plugin.

Takes about 10 minutes, most of it Decky Loader's own installer.

---

## What you need

- A Steam Deck (or other SteamOS handheld) with **Desktop Mode** available
- A **password set** on the `deck` user — Decky's installer needs `sudo`
- `manta-link.zip`, or a URL serving it
- The Manta, connected by **USB-C in wired / native mode** (not the 2.4 GHz
  dongle, not Bluetooth)

---

## Step 1 — Set a password (skip if you already have one)

Steam button → **Power** → **Switch to Desktop**. Open **Konsole**:

```bash
passwd
```

You type it twice and nothing echoes as you type. That is normal.

---

## Step 2 — Install Decky Loader

Still in Konsole:

```bash
curl -L https://github.com/SteamDeckHomebrew/decky-installer/releases/latest/download/install_release.sh | sh
```

It asks for the password from step 1. When it finishes, return to Gaming Mode —
double-click **Return to Gaming Mode** on the desktop.

Skip this step if Decky is already installed: press the **···** (Quick Access)
button and look for the plug icon at the bottom of the menu.

---

## Step 3 — Turn on Developer mode

In Gaming Mode:

1. Press **···** (Quick Access, right of the screen below the trackpad)
2. Scroll to the **plug icon** — that's Decky
3. **Gear icon** → **Settings** → **General**
4. Turn on **Developer mode**

A **Developer** tab appears in Decky's menu.

---

## Step 4 — Install the plugin

Decky → **Developer** tab. Two ways, whichever suits you:

### From a URL (easiest if the Deck is on your network)

Choose **Install Plugin from URL** and paste the address, for example:

```
http://192.168.1.50:8777/manta-link.zip
```

You may need to enable **Allow installation from arbitrary URLs** first — it's
in the same Developer tab, and it resets each session.

### From a file

Copy `manta-link.zip` onto the Deck first — USB stick, SD card, or
`scp manta-link.zip deck@steamdeck.local:~/`. Then choose **Install Plugin from
ZIP** and pick the file.

---

## Step 5 — Use it

1. Plug the Manta in by **USB-C, wired / native mode**
2. Press **···** → Decky → **Manta Link**
3. Turn on **Send to Manta**

The panel shows live values, and the pad's screen switches from its own
telemetry to the Deck's. The toggle is remembered across restarts.

---

## If something does not work

**The plugin is not in the Decky menu.** Developer mode has to be on before the
install (step 3), and the install has to report success. Try it again.

**"Send to Manta" is on, but the pad shows its own telemetry.** The pad is
probably not in wired / native mode — the 2.4 GHz dongle and Bluetooth do not
carry this data. Also try a different USB-C cable: charge-only cables are
common, and the Deck will not see the pad at all through one.

**The pad disappears after the Deck sleeps.** It has to re-enumerate on wake and
does not always manage it. Unplug and replug.

**FPS shows "—".** FPS comes from MangoHud's logs, which need to be switched on
once — use **Set up MangoHud logging** in the plugin, then start a game.
Nothing is logged while you sit in the Steam library.

**Everything reads "—".** The backend did not start. Check the log:

```bash
ssh deck@steamdeck.local journalctl -u plugin_loader -f
```

---

## Removing it

Decky → gear icon → find **Manta Link** → uninstall. Or from Konsole:

```bash
sudo rm -rf ~/homebrew/plugins/manta-link
sudo systemctl restart plugin_loader
```

---

## Building the zip yourself

From a checkout of the project, on any machine with Node:

```bash
cd deck/manta-link && npm install && npm run build
cd ../.. && bash deck/make-plugin-zip.sh          # -> dist/manta-link.zip
```

To serve it over the local network so a Deck can install it by URL:

```bash
bash deck/serve-setup.sh
```

That prints the address to paste into Decky.
