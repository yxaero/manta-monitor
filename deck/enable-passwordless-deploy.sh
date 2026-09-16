#!/usr/bin/env bash
# ONE-TIME, OPTIONAL. Lets deck/deploy.sh install without a sudo password, by
# granting NOPASSWD on ONE fixed root-owned script (deck/manta-install-plugin)
# — not on cp/rm/chown/systemctl generally, which would be a blank cheque.
#
#   bash deck/enable-passwordless-deploy.sh [host]
#
# The Deck asks for its own password once, in your terminal. Nothing records it.
#
# Scope note: the deck user already has full password sudo and Decky runs
# plugins as root, so this removes a prompt rather than granting new privilege.
# Undo:  sudo rm -r /etc/sudoers.d/zz-manta-link /var/lib/manta-link
set -euo pipefail
HOST="${1:-steamdeck.local}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE/manta-install-plugin"
[ -f "$SRC" ] || { echo "missing $SRC" >&2; exit 1; }

echo "-> copying the installer to $HOST ..."
scp -q "$SRC" "deck@$HOST:/tmp/manta-install-plugin"

echo "-> installing it as root and adding the sudoers rule"
echo "   (the Deck will ask for its password now)"
# NOT /usr/local/bin: that is on SteamOS's read-only root and install(1) fails
# with "Read-only file system". /var is a separate rw mount (and /etc is an
# overlayfs with its own upperdir), so neither needs steamos-readonly disable.
ssh -t "deck@$HOST" 'set -e
  sudo mkdir -p /var/lib/manta-link
  sudo install -o root -g root -m 755 /tmp/manta-install-plugin /var/lib/manta-link/manta-install-plugin
  rm -f /tmp/manta-install-plugin
  # The filename matters. sudoers.d is read in lexical order and the LAST
  # matching rule wins — SteamOS ships /etc/sudoers.d/wheel granting the deck
  # user a blanket "(ALL) ALL", which requires a password. A file named
  # "manta-link" sorts before "wheel" and is silently overridden: sudo -l
  # still lists the NOPASSWD entry, but running the command asks for a
  # password anyway. Valve hit the same thing — note their own
  # wheel-prepare-oobe-test is named to sort after wheel. So: zz- prefix.
  sudo rm -f /etc/sudoers.d/manta-link
  printf "deck ALL=(root) NOPASSWD: /var/lib/manta-link/manta-install-plugin\n" | sudo tee /etc/sudoers.d/zz-manta-link >/dev/null
  sudo chmod 440 /etc/sudoers.d/zz-manta-link
  sudo visudo -cf /etc/sudoers.d/zz-manta-link
  echo "OK - deploy.sh will no longer prompt"'
