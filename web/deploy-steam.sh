#!/usr/bin/env bash
# Uploads Deliverable/web-steam to the server behind www.gridconfigurator.cn.
#
# Run from MobaXterm's LOCAL terminal (the one whose prompt is your PC, not the
# server), where your Windows drives appear under /drives/.
#
#   bash web/deploy-steam.sh user@host /www/wwwroot/www.gridconfigurator.cn/steam
#   bash web/deploy-steam.sh user@host /path/to/steam --dry-run
#
# rsync when both ends have it, scp otherwise. rsync matters here: the universal
# DMG is 148 MB, a transfer to a mainland host can be slow enough to drop, and
# rsync resumes where scp starts over.
set -euo pipefail

TARGET="${1:-}"
REMOTE="${2:-}"
DRY="${3:-}"

if [ -z "$TARGET" ] || [ -z "$REMOTE" ]; then
    echo "usage: bash web/deploy-steam.sh user@host /remote/path/steam [--dry-run]" >&2
    exit 2
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$HERE/Deliverable/web-steam"

[ -d "$SRC" ] || { echo "not staged yet - run: pwsh -File web/build-steam-page.ps1" >&2; exit 1; }
echo "  source : $SRC"
echo "  target : $TARGET:$REMOTE"
echo "  size   : $(du -sh "$SRC" | cut -f1)"
echo

# Make the directory first; rsync will not create a deep path on its own.
echo "==> preparing remote directory"
ssh "$TARGET" "mkdir -p '$REMOTE'"

if ssh "$TARGET" "command -v rsync >/dev/null 2>&1" && command -v rsync >/dev/null 2>&1; then
    echo "==> rsync"
    # --partial keeps a half-sent DMG so a dropped link resumes instead of
    # restarting. No --delete: never remove files on a live web root implicitly.
    rsync -avz --partial --progress ${DRY:+--dry-run} "$SRC"/ "$TARGET:$REMOTE/"
else
    echo "==> rsync unavailable on one end, falling back to scp"
    [ -n "$DRY" ] && { echo "(dry run: would scp $(find "$SRC" -type f | wc -l) files)"; exit 0; }
    scp -r "$SRC"/* "$TARGET:$REMOTE/"
fi

[ -n "$DRY" ] && exit 0

echo
echo "==> permissions"
# www:www is what the BT panel (宝塔) runs nginx as, which is the common case on
# a mainland host; fall back to whatever the parent directory already uses so
# this does not break a hand-rolled setup.
ssh "$TARGET" "
    owner=\$(stat -c '%U:%G' '$REMOTE/..' 2>/dev/null || echo '')
    if id www >/dev/null 2>&1; then chown -R www:www '$REMOTE'
    elif [ -n \"\$owner\" ]; then chown -R \"\$owner\" '$REMOTE'
    fi
    find '$REMOTE' -type d -exec chmod 755 {} \;
    find '$REMOTE' -type f -exec chmod 644 {} \;
    echo '    done'
"

echo
echo "==> verifying over HTTPS"
for p in "" "manta-link.zip" "manta-monitor-windows.zip" "manual-windows.pdf"; do
    url="https://www.gridconfigurator.cn/steam/$p"
    code=$(curl -s -o /dev/null -w '%{http_code}' -I "$url" || echo "---")
    len=$(curl -s -o /dev/null -w '%{size_download}' -r 0-0 "$url" 2>/dev/null || echo 0)
    printf '  %-3s  %s\n' "$code" "$url"
done

echo
echo "  If any line above is not 200, the files are up but the web server is not"
echo "  serving that path yet - check the site root and the nginx/apache config."
