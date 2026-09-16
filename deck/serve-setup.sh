#!/usr/bin/env bash
# Serve the Deck setup page on the LAN so the Steam Deck can copy commands
# instead of having them typed on the on-screen keyboard.
#
#   bash deck/serve-setup.sh [port]
#
# On the Deck (Desktop Mode) open the printed URL in a browser and tap COPY,
# then paste into Konsole with Ctrl+Shift+V. probe.sh is served alongside the
# page, so the Deck curls it straight from this Mac — no SSH, no long URLs.
set -euo pipefail

PORT="${1:-8777}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Serve a staging dir, not the repo: only the page and the probe are exposed.
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp "$HERE/setup.html" "$STAGE/index.html"
cp "$HERE/probe.sh"   "$STAGE/probe.sh"
# Serve the plugin zip too, so another Deck can use Decky's
# "Install Plugin from URL" without any SSH or file copying.
[ -f "$HERE/../dist/manta-link.zip" ] && cp "$HERE/../dist/manta-link.zip" "$STAGE/manta-link.zip"

ip=""
for dev in $(networksetup -listallhardwareports 2>/dev/null | awk '/Device:/{print $2}'); do
  a="$(ipconfig getifaddr "$dev" 2>/dev/null || true)"
  [ -n "$a" ] && { ip="$a"; break; }
done
[ -z "$ip" ] && ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
[ -z "$ip" ] && ip="<this-mac-ip>"

echo
echo "  On the Steam Deck, open:   http://$ip:$PORT"
echo
echo "  Serving : $STAGE  (index.html, probe.sh, manta-link.zip)"
[ -f "$STAGE/manta-link.zip" ] && echo "  Plugin  : http://$ip:$PORT/manta-link.zip   <- paste into Decky > Developer > Install from URL"
echo "  Stop    : Ctrl+C   — reachable by anything on this network while it runs"
echo
# Not exec: exec replaces this shell, so the EXIT trap above would never fire
# and the staging dir would be left behind every time the server is stopped.
cd "$STAGE"
python3 -m http.server "$PORT" --bind 0.0.0.0
