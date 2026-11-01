#!/usr/bin/env bash
# Build manta-sensors as a universal binary for packaging.
#
# NOT `swift build --arch arm64 --arch x86_64` — that needs full Xcode and
# fails on Command Line Tools alone with a missing xcbuild. Build each slice
# into its own scratch path (without --scratch-path, --triple repoints
# .build/release at whichever arch ran last) and lipo them together.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$HERE/native/mac-sensors"
OUT="$SRC/.build/universal"

for arch in arm64 x86_64; do
  echo "-> building $arch ..."
  swift build -c release --package-path "$SRC" \
    --scratch-path "$SRC/.build/uni-$arch" --triple "$arch-apple-macosx12.0" >/dev/null
done

mkdir -p "$OUT"
# Explicit product paths, as bundle-mac-host.sh uses: a find(1) for
# manta-sensors also matches the DWARF file inside manta-sensors.dSYM, and
# which of the two came first was up to directory order.
SLICES=()
for arch in arm64 x86_64; do
  BIN="$SRC/.build/uni-$arch/$arch-apple-macosx/release/manta-sensors"
  [ -f "$BIN" ] || { echo "error: $arch slice missing: $BIN" >&2; exit 1; }
  SLICES+=("$BIN")
done
lipo -create "${SLICES[@]}" -output "$OUT/manta-sensors"
chmod 755 "$OUT/manta-sensors"
echo "-> $OUT/manta-sensors"
lipo -info "$OUT/manta-sensors"
