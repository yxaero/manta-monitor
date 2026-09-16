#!/usr/bin/env bash
# Deploy the Manta Link plugin to a Steam Deck over SSH.
#   bash deck/deploy.sh <deck-ip> [user]
#
# macOS/Linux equivalent of deploy.ps1 — same staging, same destination, so
# either host can deploy to the same Deck.
#
# Prereqs on the Deck (once): passwd set, sshd enabled, Decky Loader installed.
set -euo pipefail

DECK_IP="${1:-}"
USER_NAME="${2:-deck}"
if [ -z "$DECK_IP" ]; then
  echo "usage: bash deck/deploy.sh <deck-ip> [user]" >&2
  exit 2
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/manta-link"

if [ ! -f "$SRC/dist/index.js" ]; then
  echo "dist/index.js missing — run 'npm install && npm run build' in deck/manta-link first" >&2
  exit 1
fi

# ship only what the loader needs, never node_modules or src
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/manta-link/dist"
cp "$SRC/plugin.json" "$SRC/main.py" "$SRC/package.json" "$STAGE/manta-link/"
cp "$SRC/dist/index.js" "$STAGE/manta-link/dist/"

# Decky owns ~/homebrew/plugins as root:root, so the deck user cannot scp into
# it directly — that fails with "stat remote: No such file or directory", which
# reads like a missing path but is really permission denied. Stage in /tmp,
# which is writable, then install with sudo.
echo "-> staging to $USER_NAME@$DECK_IP:/tmp ..."
ssh "$USER_NAME@$DECK_IP" 'rm -rf /tmp/manta-link-deploy && mkdir -p /tmp/manta-link-deploy'
scp -q -r "$STAGE/manta-link" "$USER_NAME@$DECK_IP:/tmp/manta-link-deploy/"

# If deck/enable-passwordless-deploy.sh has been run, a scoped NOPASSWD rule
# covers one fixed installer script and this needs no TTY at all — which also
# means it can run unattended from CI or a helper. Otherwise fall back to the
# interactive path.
# Do NOT pre-detect with `sudo -n -l <cmd>`: it happily lists a NOPASSWD rule
# that a later sudoers file overrides, so the check passes and the real call
# then fails with "a password is required" and no fallback. Just attempt it.
if ssh -o BatchMode=yes "$USER_NAME@$DECK_IP" 'sudo -n /var/lib/manta-link/manta-install-plugin' 2>/dev/null; then
  :
else
  echo '   (no passwordless rule in effect — falling back)' 
  echo '-> installing + restarting Decky loader (sudo password prompt follows)...'
  # one TTY session for both: sudo needs a terminal to prompt on
  ssh -t "$USER_NAME@$DECK_IP" '
    sudo rm -rf ~/homebrew/plugins/manta-link &&
    sudo cp -r /tmp/manta-link-deploy/manta-link ~/homebrew/plugins/manta-link &&
    sudo chown -R root:root ~/homebrew/plugins/manta-link &&
    rm -rf /tmp/manta-link-deploy &&
    sudo systemctl restart plugin_loader &&
    echo "installed:" && sudo ls -1 ~/homebrew/plugins/'
fi

echo 'done. On the Deck: Quick Access (...) -> Decky -> Manta Link.'
echo "logs: ssh $USER_NAME@$DECK_IP journalctl -u plugin_loader -f"
