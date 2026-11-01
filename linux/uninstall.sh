#!/bin/sh
# Remove Manta Monitor installed by install.sh.
#
#   ./uninstall.sh          remove the app, launcher, menu entry and the
#                           launch-at-login entry; keep your settings
#   ./uninstall.sh --purge  also remove settings (~/.config/manta-monitor,
#                           which holds the panel's web storage too) and the
#                           web view's cache (~/.cache/manta-monitor)
#   ./uninstall.sh --udev   also remove the udev rule (asks for sudo)
#
# A running Manta Monitor is stopped first.
set -eu

data=${XDG_DATA_HOME:-$HOME/.local/share}
conf=${XDG_CONFIG_HOME:-$HOME/.config}
cache=${XDG_CACHE_HOME:-$HOME/.cache}
app=$data/manta-monitor
rule=${MANTA_UDEV_RULE:-/etc/udev/rules.d/60-manta-link.rules}

purge=0
udev=0
for a in "$@"; do
  case $a in
    --purge) purge=1 ;;
    --udev) udev=1 ;;
    # The comment block at the top, without its '# '.
    -h|--help) sed -n '1d; /^#/!q; s/^# \{0,1\}//; p' "$0"; exit 0 ;;
    *) echo "uninstall.sh: unknown option '$a' (try --help)" >&2; exit 2 ;;
  esac
done

# ── stop the running copy ────────────────────────────────────────────────────
# So that it does not keep streaming from a deleted install, and waited for
# before anything is removed: a copy that is still starting up acts on SIGTERM
# only once its main loop runs, and would then recreate the folders --purge
# removes. One that has not exited 5 seconds later gets SIGKILL.
#
# A process is this install's copy when it is a python with
# $app/manta-monitor.py as an argument - not an editor that has that file
# open, nor a copy running from somewhere else.
script=$app/manta-monitor.py

ours() {
  # $1: a pid. A process that has exited, a zombie too, has no cmdline.
  tr '\0' '\n' 2>/dev/null < "/proc/$1/cmdline" | {
    IFS= read -r exe || exit 1
    case ${exe##*/} in python*) ;; *) exit 1 ;; esac
    while IFS= read -r arg; do
      if [ "$arg" = "$script" ]; then exit 0; fi
    done
    exit 1
  }
}
alive() {
  # The pids in "$@" that are still a running copy.
  for p in "$@"; do
    if ours "$p"; then echo "$p"; fi
  done
  return 0
}
running() {
  # This user's running copies. pgrep only narrows the search.
  if command -v pgrep >/dev/null 2>&1; then
    # shellcheck disable=SC2046
    alive $(pgrep -u "$(id -u)" -f 'manta-monitor[.]py' 2>/dev/null || true)
  else
    for d in /proc/[0-9]*; do
      if [ -O "$d" ] && ours "${d#/proc/}"; then echo "${d#/proc/}"; fi
    done
    return 0
  fi
}
stop() {
  # $1: TERM or KILL, $2: how many 0.2 s waits. The pids left after it.
  sig=$1 n=$2
  shift 2
  kill -s "$sig" "$@" 2>/dev/null || true
  left=$(alive "$@")
  while [ -n "$left" ] && [ "$n" -gt 0 ]; do
    sleep 0.2
    n=$((n - 1))
    # shellcheck disable=SC2086
    left=$(alive $left)
  done
  echo "$left"
}

pids=$(running)
if [ -n "$pids" ]; then
  # shellcheck disable=SC2086
  pids=$(stop TERM 25 $pids)
fi
if [ -n "$pids" ]; then
  # shellcheck disable=SC2086
  pids=$(stop KILL 10 $pids)
fi
if [ -n "$pids" ]; then
  # shellcheck disable=SC2086,SC2116
  echo "uninstall.sh: could not stop Manta Monitor (pid $(echo $pids)); removing it anyway." >&2
fi

rm -rf "$app" "$app.new" "$app.old"
rm -f "$HOME/.local/bin/manta-monitor" "$data/applications/manta-monitor.desktop" \
      "$conf/autostart/manta-monitor.desktop"
command -v update-desktop-database >/dev/null 2>&1 && \
  update-desktop-database "$data/applications" 2>/dev/null || true
echo "Removed Manta Monitor from $app"

if [ "$purge" = 1 ]; then
  rm -rf "$conf/manta-monitor" "$cache/manta-monitor"
  echo "Removed settings ($conf/manta-monitor) and cache ($cache/manta-monitor)"
else
  echo "Kept settings in $conf/manta-monitor (--purge removes them)"
fi

if [ "$udev" = 1 ]; then
  sudo rm -f "$rule"
  sudo udevadm control --reload-rules
  echo "Removed $rule"
elif [ -f "$rule" ]; then
  echo "The udev rule $rule is system-wide and was left in place (--udev removes it)."
fi
