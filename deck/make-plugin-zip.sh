#!/usr/bin/env bash
# Build a Decky-installable zip:  dist/manta-link.zip
#
#   bash deck/make-plugin-zip.sh
#
# The zip contains ONE top-level folder named after the plugin, holding exactly
# what the loader needs — plugin.json, main.py, package.json and dist/index.js.
# No node_modules, no src, no tsconfig: the frontend is already bundled.
#
# On the target Deck: Decky -> Settings -> enable Developer mode, then
# Decky -> Developer -> "Install Plugin from ZIP" (or "from URL").
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
SRC="$HERE/manta-link"
OUT="$ROOT/dist/manta-link.zip"

[ -f "$SRC/dist/index.js" ] || { echo "dist/index.js missing — run 'npm run build' in deck/manta-link" >&2; exit 1; }

STAGE="$(mktemp -d)"; trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/manta-link/dist"
cp "$SRC/plugin.json" "$SRC/main.py" "$SRC/package.json" "$STAGE/manta-link/"
cp "$SRC/dist/index.js" "$STAGE/manta-link/dist/"

mkdir -p "$ROOT/dist"
rm -f "$OUT"
( cd "$STAGE" && zip -qr "$OUT" manta-link )
echo "-> $OUT  ($(wc -c < "$OUT" | tr -d ' ') bytes)"
unzip -l "$OUT" | sed 's/^/   /'
