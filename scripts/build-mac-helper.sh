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
lipo -create \
  "$(find "$SRC/.build/uni-arm64"  -name manta-sensors -type f | head -1)" \
  "$(find "$SRC/.build/uni-x86_64" -name manta-sensors -type f | head -1)" \
  -output "$OUT/manta-sensors"
chmod 755 "$OUT/manta-sensors"
echo "-> $OUT/manta-sensors"
lipo -info "$OUT/manta-sensors"
