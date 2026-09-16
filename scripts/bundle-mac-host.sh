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

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Manta Monitor"
cp "$HELPER" "$APP/Contents/Resources/manta-sensors"
cp -R "$ROOT/ui" "$APP/Contents/Resources/ui"
[ -f "$ROOT/dist/mac-universal/Manta Monitor.app/Contents/Resources/icon.icns" ] && \
  cp "$ROOT/dist/mac-universal/Manta Monitor.app/Contents/Resources/icon.icns" "$APP/Contents/Resources/"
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
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>0.1.0</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
echo "-> $APP"
du -sh "$APP" | awk '{print "   size: "$1}'
