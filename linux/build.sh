#!/usr/bin/env bash
# Build the Linux release tarball:
#
#   linux/build.sh            -> dist/linux/manta-monitor-<version>-linux.tar.gz
#   linux/build.sh --no-test  skip the unit tests and the conformance check
#
# Pure Python, so one tarball serves every architecture: x86_64, aarch64, a
# Raspberry Pi. It holds the app, a copy of ui/ (the same files the Windows
# and Mac hosts ship), the icon, the device table the udev rule is generated
# from, and install.sh / uninstall.sh. The version is manta_monitor.VERSION.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
py="${PYTHON:-python3}"
test=1
[ "${1:-}" = "--no-test" ] && test=0

version="$("$py" -B -c 'import sys; sys.path.insert(0, sys.argv[1]); from manta_monitor import VERSION; print(VERSION)' "$here")"
name="manta-monitor-$version-linux"
out="$root/dist/linux"

if [ "$test" = 1 ]; then
  # A tarball that fails its own tests is not a release.
  if ! log="$(cd "$here" && "$py" -B -m unittest discover -s tests -t . 2>&1)"; then
    echo "$log" | tail -n 30 >&2
    echo "build.sh: unit tests failed" >&2
    exit 1
  fi
  echo "unit tests: $(echo "$log" | grep -E '^Ran ') - $(echo "$log" | tail -n 1)"
  "$py" -B "$here/manta-monitor.py" --conformance "$root/protocol/test-vectors.json" | tail -n 1
fi

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
dest="$stage/$name"
mkdir -p "$dest/manta_monitor"

cp "$here"/manta_monitor/*.py "$dest/manta_monitor/"
cp "$here/manta-monitor.py" "$here/install.sh" "$here/uninstall.sh" "$dest/"
cp -R "$root/ui" "$dest/ui"
cp "$root/build/icon.png" "$dest/icon.png"
cp "$root/protocol/manta-devices.json" "$dest/manta-devices.json"
cp "$root/INSTALL-LINUX.md" "$root/LICENSE" "$root/THIRD-PARTY-NOTICES.md" "$dest/"
find "$dest" -name '__pycache__' -prune -exec rm -rf {} +
chmod 755 "$dest/manta-monitor.py" "$dest/install.sh" "$dest/uninstall.sh"

mkdir -p "$out"
# Owned by root:root inside the archive, whoever built it: a user extracting
# it gets their own files either way, and the build user's name does not leak.
tar -C "$stage" --owner=0 --group=0 --numeric-owner -czf "$out/$name.tar.gz" "$name"
echo "$out/$name.tar.gz ($(du -h "$out/$name.tar.gz" | cut -f1))"
