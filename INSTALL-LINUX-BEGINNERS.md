# Manta Monitor on Linux — step by step, for first-time Linux users

This guide assumes you have never used the Linux terminal. Follow the steps in
order. Each step says what you should see, so you know it worked before you
move on.

You need: a Linux computer with a desktop (Ubuntu, Debian, Linux Mint,
Fedora…), your login password, and the file **`manta-monitor-0.2.0-beta-linux.tar.gz`**.

---

## Before you start: four terminal basics

**1. Open the Terminal.** Press the **Super** key (the Windows key), type
`terminal`, and press **Enter**. A window with a line like this opens:

```
yourname@yourcomputer:~$
```

This is the *prompt*. It means the terminal is waiting for a command.

**2. Paste with Ctrl + Shift + V.** Plain Ctrl + V does not work in the
terminal. You can also right-click and choose **Paste**. After pasting, press
**Enter** to run the command.

**3. Copy each command from its grey box, exactly.** Every command is one
line. If what you pasted is split over two lines, or two words got stuck
together, a space was lost on the way. Press **Ctrl + C** and type the
command by hand instead.

**4. Your password stays invisible.** When the terminal asks
`[sudo] password for yourname:`, type your login password and press
**Enter**. Nothing appears while you type, not even `*`. That is normal.

> **If you see strange characters** like `^[[200~` or `^C` in the
> terminal, press **Ctrl + C** to clear the line. Then paste the command again.

---

## Step 1 — Put the file in your Downloads folder

Save `manta-monitor-0.2.0-beta-linux.tar.gz` to your **Downloads** folder. Your
web browser normally saves downloads there.

---

## Step 2 — Unpack and install

Paste these four lines into the terminal **one at a time**, pressing
**Enter** after each:

```bash
cd ~/Downloads
```
```bash
tar xzf manta-monitor-0.2.0-beta-linux.tar.gz
```
```bash
cd manta-monitor-0.2.0-beta-linux
```
```bash
./install.sh
```

What they do: go to Downloads → unpack the file → go into the unpacked folder
→ run the installer.

**It worked if** the last command prints:

```
Installed Manta Monitor 0.2.0-beta to /home/yourname/.local/share/manta-monitor
```

You can ignore the extra notes it prints under that line. Skip to **Step 4**.

**If instead it says** *"Manta Monitor needs GTK 3 and WebKit2GTK…"*, your
computer is missing some parts. Do **Step 3**, then run `./install.sh` again.

---

## Step 3 — Only if the installer asked: install the missing parts

The installer prints the exact command for your Linux version. For Ubuntu,
Debian and Linux Mint, it is:

```bash
sudo apt install python3-gi python3-gi-cairo gir1.2-gtk-3.0 gir1.2-webkit2-4.1
```

Type your password when asked. If it asks **`Do you want to continue? [Y/n]`**,
type `y` and press **Enter**. Wait until the prompt (`$`) comes back.

Then run the installer again:

```bash
./install.sh
```

### "yourname is not in the sudoers file"

Your account is not allowed to install software. This is common on
**Debian**. Fix it once, as the computer's administrator (*root*).

First, become root. Run this, then type the **root password**: the one set
when Linux was installed, not your own. The prompt changes to end in `#`.

```bash
su -
```

Then give your account permission. Replace `yourname` with your user name,
which is the part before `@` in your normal prompt:

```bash
usermod -aG sudo yourname
```

Type `exit` and press **Enter**. Then **log out of the desktop and log back
in**: the new permission only works after that. Now go back to the top of
Step 3.

If you don't know the root password, ask whoever set up the computer.

---

## Step 4 — Start Manta Monitor

Press the **Super** key, type `manta`, and click **Manta Monitor**.

Or start it from the terminal:

```bash
~/.local/bin/manta-monitor
```

**It worked if** the Manta Monitor panel opens and shows your CPU, memory and
GPU readings. If your desktop has a system tray, the Manta icon appears
there; click it to open the panel. If not, the panel opens as a normal window.

---

## Step 5 — Only if you have a Manta controller: allow USB access (once)

Linux does not let apps talk to USB devices without permission. In the
terminal, run:

```bash
cd ~/Downloads/manta-monitor-0.2.0-beta-linux
```
```bash
./install.sh --udev
```

Type your password when asked. (If you get "not in the sudoers file", see
Step 3.) Then:

1. Unplug the Manta and plug it back in. It must be connected **by USB
   cable, in wired mode**.
2. In Manta Monitor, switch on **SEND TO MANTA** at the bottom of the panel.

---

## If something goes wrong

| What you see | What to do |
|---|---|
| `^[[200~` at the start of the line | Press **Ctrl + C**, then paste again |
| `E: Unable to locate package gir1.2-gtk-3.0gir1.2-webkit2-4.1` | Two package names got stuck together. Copy the command again from its grey box in Step 3, or type it by hand |
| `is not in the sudoers file` | See the end of Step 3 |
| `tar: manta-monitor-0.2.0-beta-linux.tar.gz: Cannot open` | The file is not in Downloads, or has a different name. Open the Files app, find it, and move it to Downloads |
| `cd: manta-monitor-0.2.0-beta-linux: No such file or directory` | You skipped the `tar` command. Run Step 2 again from the top |
| `./install.sh: Permission denied` | Run `sh install.sh` instead |
| `manta-monitor: command not found` | Use the full command `~/.local/bin/manta-monitor`, or log out and in once |
| The panel is blank | Start it from the terminal with `~/.local/bin/manta-monitor` and send us the messages it prints |
| A reading shows a dash (–) | That sensor cannot be read on your computer. It is not an error. See *What each GPU can report* in the full Linux guide |

---

## Uninstall

```bash
~/.local/share/manta-monitor/uninstall.sh
```

Your settings stay. Add `--purge` at the end to remove them too.
