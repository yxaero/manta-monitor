#!/usr/bin/env bash
# Assemble the native host into dist/native/Manta Monitor.app
#   bash scripts/bundle-mac-host.sh [--universal]
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/dist/native/Manta Monitor.app"
HOST="$ROOT/native/mac-host"

if [ "${1:-}" = "--universal" ]; then
  for a in arm64 x86_64; do
    swift build --package-path "$HOST" -c release \
      --scratch-path "$HOST/.build/uni-$a" --triple "$a-apple-macosx12.0" >/dev/null
  done
  # explicit product paths: find(1) also matches the .dSYM DWARF binary
  BIN="$HOST/.build/universal-host"
  mkdir -p "$(dirname "$BIN")"
  lipo -create \
    "$HOST/.build/uni-arm64/arm64-apple-macosx/release/MantaHost" \
    "$HOST/.build/uni-x86_64/x86_64-apple-macosx/release/MantaHost" -output "$BIN"
  bash "$ROOT/scripts/build-mac-helper.sh" >/dev/null
  HELPER="$ROOT/native/mac-sensors/.build/universal/manta-sensors"
else
  swift build --package-path "$HOST" -c release >/dev/null
  BIN="$HOST/.build/release/MantaHost"
  swift build --package-path "$ROOT/native/mac-sensors" -c release >/dev/null
  HELPER="$ROOT/native/mac-sensors/.build/release/manta-sensors"
fi

# The bundle is assembled, signed and verified in a staging folder and only
# then moved over the previous one. Built in place, any failed step below -
# the icon, say, under set -e - left the old good bundle deleted and a
# half-assembled one in its place: no Info.plist, no icon, no signature.
STAGE="$ROOT/dist/native/.staging"
trap 'rm -rf "$STAGE"' EXIT
rm -rf "$STAGE"
OUT="$APP"
APP="$STAGE/Manta Monitor.app"

# Info.plist below names icon.icns. The Electron build's copy is used when
# there is one; otherwise it is made from build/icon.png (1024 px) with sips
# and iconutil, which ship with macOS. dist/ is not in git, so a fresh
# checkout - or a synced copy - has no Electron output, and the bundle used
# to go out with no icon although Info.plist names one.
ICNS="$ROOT/dist/mac-universal/Manta Monitor.app/Contents/Resources/icon.icns"
if [ ! -f "$ICNS" ]; then
  # sips only warns about a missing input and exits 0
  [ -f "$ROOT/build/icon.png" ] || { echo "error: no app icon: $ROOT/build/icon.png is missing" >&2; exit 1; }
  SET="$HOST/.build/icon.iconset"
  rm -rf "$SET"
  mkdir -p "$SET"
  for s in 16 32 128 256 512; do
    sips -z "$s" "$s" "$ROOT/build/icon.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
    sips -z "$((s * 2))" "$((s * 2))" "$ROOT/build/icon.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
  done
  ICNS="$HOST/.build/icon.icns"
  iconutil -c icns "$SET" -o "$ICNS"
fi

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Manta Monitor"
cp "$HELPER" "$APP/Contents/Resources/manta-sensors"
cp -R "$ROOT/ui" "$APP/Contents/Resources/ui"
cp "$ICNS" "$APP/Contents/Resources/icon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Manta Monitor</string>
  <key>CFBundleDisplayName</key><string>Manta Monitor</string>
  <key>CFBundleIdentifier</key><string>com.genki.mantamonitor</string>
  <key>CFBundleExecutable</key><string>Manta Monitor</string>
  <key>CFBundleIconFile</key><string>icon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2.0-beta</string>
  <key>CFBundleVersion</key><string>0.2.0</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
# Normalise permissions before signing. cp -R carries whatever modes the
# source had, and ui/ arrived 700 - readable only by whoever built it.
chmod -R u+rwX,go+rX "$APP"

# Ad-hoc sign, helper first then the bundle.
#
# Without this the two slices disagree: the linker ad-hoc signs arm64 by
# default and leaves x86_64 unsigned, and lipo just concatenates them, so the
# app carried a signed arm64 slice, an unsigned x86_64 slice and no bundle
# signature at all. Apple Silicon then runs it while an Intel Mac - or any Mac
# where the download picked up com.apple.quarantine - has Gatekeeper kill the
# process on exec. For an LSUIElement app with no window, Finder reports that
# killed process as "you can't open the application because it is not
# responding", which is what sent us looking for a broken bundle.
#
# Ad-hoc (-) is not notarization and does not stop the first-run warning. It
# makes the app consistently launchable once the user allows it, which
# unsigned arm64 code never is.
codesign --force --timestamp=none --sign - "$APP/Contents/Resources/manta-sensors"
codesign --force --timestamp=none --sign - "$APP"
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | sed 's/^/   /'

# Signed and verified: now replace the previous bundle. A rename within
# dist/native, so the old one is only gone once the new one is complete.
rm -rf "$OUT"
mv "$APP" "$OUT"
APP="$OUT"

echo "-> $APP"
du -sh "$APP" | awk '{print "   size: "$1}'
