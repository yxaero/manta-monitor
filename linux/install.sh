#!/bin/sh
# Manta Monitor for Linux - per-user install. No root needed.
#
#   ./install.sh               install the app for this user
#   ./install.sh --udev        also install the udev rule that lets you send
#                              telemetry to a Manta (asks for sudo, once)
#   ./install.sh --udev-print  print that rule and change nothing
#
# Installs to ~/.local/share/manta-monitor, a launcher at
# ~/.local/bin/manta-monitor and an app-menu entry. ./uninstall.sh undoes it.
# Run it from the release tarball (linux/build.sh makes one), or as
# linux/install.sh in a source checkout.
set -eu

src=$(cd "$(dirname "$0")" && pwd)
PY=${PYTHON:-python3}
data=${XDG_DATA_HOME:-$HOME/.local/share}
app=$data/manta-monitor
bin=$HOME/.local/bin
menu=$data/applications
rule=${MANTA_UDEV_RULE:-/etc/udev/rules.d/60-manta-link.rules}

udev=0
print=0
for a in "$@"; do
  case $a in
    --udev) udev=1 ;;
    --udev-print) print=1 ;;
    # The comment block at the top, without its '# '.
    -h|--help) sed -n '1d; /^#/!q; s/^# \{0,1\}//; p' "$0"; exit 0 ;;
    *) echo "install.sh: unknown option '$a' (try --help)" >&2; exit 2 ;;
  esac
done

# ── what to install ──────────────────────────────────────────────────────────
# The release tarball has everything beside this script. A source checkout
# keeps the files every host shares at the top of the repo, where the app
# finds them too when it runs from there.
first() {
  for f in "$@"; do
    if [ -e "$f" ]; then echo "$f"; return 0; fi
  done
  return 1
}
missing() {
  echo "install.sh: $1 was not found beside install.sh." >&2
  echo "Run install.sh from the release tarball (linux/build.sh builds it), or as" >&2
  echo "linux/install.sh in a complete source checkout." >&2
  exit 1
}
for f in manta-monitor.py uninstall.sh manta_monitor/__init__.py manta_monitor/udev.py; do
  [ -f "$src/$f" ] || missing "$f"
done
ui=$(first "$src/ui/index.html" "$src/../ui/index.html") || missing ui/index.html
ui=${ui%/index.html}
icon=$(first "$src/icon.png" "$src/../build/icon.png") || missing icon.png
devices=$(first "$src/manta-devices.json" "$src/../protocol/manta-devices.json") || missing manta-devices.json
doc=$(first "$src/INSTALL-LINUX.md" "$src/../INSTALL-LINUX.md") || doc=

if [ "$print" = 1 ]; then
  exec "$PY" -B "$src/manta_monitor/udev.py" "$devices"
fi

# Print the one command that installs what is missing, for this distro.
packages() {
  # $1: "base" or "tray"
  osr=${MANTA_OS_RELEASE:-/etc/os-release}
  id=$( (. "$osr" 2>/dev/null; echo "${ID:-} ${ID_LIKE:-}") || true)
  deb="sudo apt install python3 python3-gi python3-gi-cairo gir1.2-gtk-3.0 gir1.2-webkit2-4.1"
  fed="sudo dnf install python3 python3-gobject gtk3 webkit2gtk4.1"
  arc="sudo pacman -S --needed python python-gobject gtk3 webkit2gtk-4.1"
  if [ "$1" = tray ]; then
    deb="sudo apt install gir1.2-ayatanaappindicator3-0.1"
    fed="sudo dnf install libayatana-appindicator-gtk3"
    arc="sudo pacman -S --needed libayatana-appindicator"
  fi
  old=no
  case " $id " in
    *" debian "*|*" ubuntu "*) echo "    $deb"; old=yes ;;
    *" fedora "*|*" rhel "*)   echo "    $fed" ;;
    *" arch "*)                echo "    $arc" ;;
    *) echo "    Debian/Ubuntu: $deb"
       echo "    Fedora:        $fed"
       echo "    Arch:          $arc"
       old=yes ;;
  esac
  if [ "$1" = base ] && [ "$old" = yes ]; then
    echo "    (Debian 11 and older Ubuntu: gir1.2-webkit2-4.0 instead of -4.1.)"
  fi
}

# ── requirements ─────────────────────────────────────────────────────────────
if ! command -v "$PY" >/dev/null 2>&1 || \
   ! "$PY" -c 'import sys; sys.exit(sys.version_info < (3, 9))' 2>/dev/null; then
  echo "Manta Monitor needs Python 3.9 or newer. Install it with:" >&2
  packages base >&2
  exit 1
fi
# Typelib checks only: importing Gtk would need a display, and install.sh
# must work over ssh too.
if ! "$PY" -B - 2>/dev/null <<'EOF'
import gi
gi.require_version("Gtk", "3.0")
for v in ("4.1", "4.0"):
    try:
        gi.require_version("WebKit2", v)
        break
    except ValueError:
        pass
else:
    raise SystemExit(1)
EOF
then
  echo "Manta Monitor needs GTK 3 and WebKit2GTK for Python, which are not installed." >&2
  echo "Install them with:" >&2
  packages base >&2
  echo "Then run ./install.sh again." >&2
  exit 1
fi
tray=yes
"$PY" -B - 2>/dev/null <<'EOF' || tray=no
import gi
for ns in ("AyatanaAppIndicator3", "AppIndicator3"):
    try:
        gi.require_version(ns, "0.1")
        break
    except ValueError:
        pass
else:
    raise SystemExit(1)
EOF

# The launcher - and launch at login, which runs it - must start the very
# interpreter that passed the checks above, not whichever python3 is first on
# PATH later: a terminal with conda, pyenv or a venv active has one without
# gi. sys.executable rather than `command -v`: through a pyenv shim it is the
# real interpreter, and it keeps /usr/bin/python3 rather than the python3.13
# it links to, which a distribution upgrade removes.
exe=$("$PY" -B -c 'import sys; print(sys.executable or "")' 2>/dev/null || true)
case $exe in
  /*) PY=$exe ;;
  *) PY=$(command -v "$PY") ;;
esac

version=$("$PY" -B -c 'import sys; sys.path.insert(0, sys.argv[1]); from manta_monitor import VERSION; print(VERSION)' "$src")

# ── files ────────────────────────────────────────────────────────────────────
# Staged beside the old copy and swapped in, so a failed copy never leaves a
# half-installed app behind - nor the staging folder: whatever stops the
# script before the swap is done removes it, and puts the old copy back if it
# had already been moved aside.
rm -rf "$app.new" "$app.old"
trap 'rm -rf "$app.new"; if [ ! -e "$app" ] && [ -d "$app.old" ]; then mv "$app.old" "$app"; fi' EXIT
trap 'exit 1' HUP INT TERM
mkdir -p "$app.new"
cp -R "$src/manta_monitor" "$ui" "$app.new/"
cp "$src/manta-monitor.py" "$src/uninstall.sh" "$app.new/"
cp "$icon" "$app.new/icon.png"
cp "$devices" "$app.new/manta-devices.json"
if [ -n "$doc" ]; then cp "$doc" "$app.new/INSTALL-LINUX.md"; fi
find "$app.new" -name '__pycache__' -prune -exec rm -rf {} +
chmod 755 "$app.new/manta-monitor.py" "$app.new/uninstall.sh"
if [ -d "$app" ]; then mv "$app" "$app.old"; fi
mv "$app.new" "$app"
trap - EXIT HUP INT TERM
rm -rf "$app.old"

mkdir -p "$bin"
cat > "$bin/manta-monitor" <<EOF
#!/bin/sh
# Manta Monitor $version - installed by install.sh
exec "$PY" "$app/manta-monitor.py" "\$@"
EOF
chmod 755 "$bin/manta-monitor"

mkdir -p "$menu"
cat > "$menu/manta-monitor.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Manta Monitor
Comment=Hardware monitor and Genki Manta telemetry link
Exec="$bin/manta-monitor"
Icon=$app/icon.png
Terminal=false
Categories=System;Monitor;
StartupWMClass=manta-monitor
EOF
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$menu" 2>/dev/null || true

echo "Installed Manta Monitor $version to $app"
echo "  Run it:     manta-monitor   (or Manta Monitor in your app menu)"
case ":$PATH:" in
  *":$bin:"*) ;;
  *) echo "  Note: $bin is not on your PATH - start it as $bin/manta-monitor" ;;
esac
if [ "$tray" = no ]; then
  echo "  No AppIndicator library: it runs as a normal window. For a tray icon:"
  packages tray
fi
echo "  Uninstall:  $app/uninstall.sh"

# ── udev rule ────────────────────────────────────────────────────────────────
# /dev/hidraw* is root-only. The rule gives the logged-in user access to the
# Manta's vendor interface - and only the Manta's - while they are at the seat.
if [ "$udev" = 1 ]; then
  tmp=$(mktemp)
  "$PY" -B "$app/manta_monitor/udev.py" "$app/manta-devices.json" > "$tmp"
  echo
  echo "Installing $rule (sudo asks for your password):"
  cat "$tmp"
  sudo install -m 0644 "$tmp" "$rule"
  rm -f "$tmp"
  sudo udevadm control --reload-rules
  sudo udevadm trigger --subsystem-match=hidraw --action=change
  echo "Done. Unplug and replug the Manta if it was already connected."
else
  echo "  To send telemetry to a Manta, once:  ./install.sh --udev"
fi
