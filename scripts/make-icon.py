#!/usr/bin/env python3
"""Generate build/icon.png (1024x1024) for Manta Monitor.

Cross-platform counterpart to win/build/make-icon.ps1, which only runs on
Windows. electron-builder converts this PNG to .icns for macOS and .ico for
Windows automatically, so one source file covers both.

The mark is the leading M of the MANTA wordmark, lifted from the same
ui/assets/manta-logo.png the panel masks. A vertical crop cannot isolate it:
the italic slant makes the M's right stem (x 428-503 at the cap) overlap the
following A's leg (x 460-532 at the baseline). The M's own trailing edge is a
straight 16.8 degree line though - 503 at the cap, 413 at the baseline - so a
shear cut along it separates them exactly. Values are fractions of the artwork
so a re-exported logo at another resolution still crops correctly.

Colours are sampled from the existing Windows icon: #04244F panel navy,
#C8F135 lime accent.

    python3 scripts/make-icon.py
"""
import os
import struct
import sys
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SRC = os.path.join(ROOT, "ui", "assets", "manta-logo.png")
OUT = os.path.join(ROOT, "build", "icon.png")

SIZE = 1024
BG = (0x04, 0x24, 0x4F)          # --panel navy
FG = (0xC8, 0xF1, 0x35)          # lime accent
RADIUS = 0.2246 * SIZE           # macOS squircle-ish corner
MARK_W = 0.62                    # mark width as a fraction of the tile

CROP = 504 / 1956                # M crop width, fraction of the wordmark
EDGE_TOP = 503 / 504             # trailing edge at the cap, fraction of crop
EDGE_BASE = 413 / 504            # ...and at the baseline
PAD = 0.03                       # keep the stroke's own antialiased edge


def load_png(path):
    """Minimal RGBA PNG reader - enough for our own 8-bit RGBA assets."""
    d = open(path, "rb").read()
    if d[:8] != b"\x89PNG\r\n\x1a\n":
        raise SystemExit(f"{path}: not a PNG")
    i, idat, w, h = 8, b"", 0, 0
    while i < len(d):
        ln = struct.unpack(">I", d[i:i + 4])[0]
        typ, data = d[i + 4:i + 8], d[i + 8:i + 8 + ln]
        if typ == b"IHDR":
            w, h, depth, ctype = struct.unpack(">IIBB", data[:10])
            if depth != 8 or ctype != 6:
                raise SystemExit(f"{path}: need 8-bit RGBA, got depth={depth} type={ctype}")
        elif typ == b"IDAT":
            idat += data
        i += 12 + ln
    raw, stride, out, prev, k = zlib.decompress(idat), w * 4, bytearray(), bytearray(w * 4), 0
    for _ in range(h):
        f, line, k = raw[k], bytearray(raw[k + 1:k + 1 + stride]), k + 1 + stride
        for x in range(stride):
            a = line[x - 4] if x >= 4 else 0
            b = prev[x]
            c = prev[x - 4] if x >= 4 else 0
            if f == 1:
                line[x] = (line[x] + a) & 255
            elif f == 2:
                line[x] = (line[x] + b) & 255
            elif f == 3:
                line[x] = (line[x] + ((a + b) >> 1)) & 255
            elif f == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[x] = (line[x] + (a if (pa <= pb and pa <= pc) else (b if pb <= pc else c))) & 255
        out += line
        prev = line
    return w, h, bytes(out)


def write_png(path, w, h, rgba):
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)
    raw = b"".join(b"\x00" + rgba[y * w * 4:(y + 1) * w * 4] for y in range(h))
    png = (b"\x89PNG\r\n\x1a\n"
           + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(raw, 9))
           + chunk(b"IEND", b""))
    os.makedirs(os.path.dirname(path), exist_ok=True)
    open(path, "wb").write(png)


def main():
    lw, lh, lpx = load_png(SRC)
    mw = max(1, round(lw * CROP))

    def mask(x, y):
        """Alpha of the M at source pixel (x, y), 0 outside the shear cut."""
        if not (0 <= x < mw and 0 <= y < lh):
            return 0.0
        t = y / (lh - 1) if lh > 1 else 0.0
        if x > (EDGE_TOP + (EDGE_BASE - EDGE_TOP) * t + PAD) * mw:
            return 0.0
        return lpx[(y * lw + x) * 4 + 3] / 255.0

    tw = int(SIZE * MARK_W)
    th = max(1, round(tw * lh / mw))
    ox, oy = (SIZE - tw) // 2, (SIZE - th) // 2

    out = bytearray(SIZE * SIZE * 4)
    r2 = RADIUS
    for py in range(SIZE):
        for px_ in range(SIZE):
            # rounded-rect coverage, 1 sample per pixel with a soft 1px edge
            dx = max(r2 - px_, px_ - (SIZE - 1 - r2), 0.0)
            dy = max(r2 - py, py - (SIZE - 1 - r2), 0.0)
            d = (dx * dx + dy * dy) ** 0.5
            cov = 1.0 if d <= r2 - 0.5 else (0.0 if d >= r2 + 0.5 else (r2 + 0.5 - d))
            if cov <= 0:
                continue
            # bilinear sample of the mark
            a = 0.0
            if ox <= px_ < ox + tw and oy <= py < oy + th:
                sx = (px_ - ox) * (mw - 1) / max(1, tw - 1)
                sy = (py - oy) * (lh - 1) / max(1, th - 1)
                x0, y0 = int(sx), int(sy)
                fx, fy = sx - x0, sy - y0
                a = (mask(x0, y0) * (1 - fx) * (1 - fy) + mask(x0 + 1, y0) * fx * (1 - fy)
                     + mask(x0, y0 + 1) * (1 - fx) * fy + mask(x0 + 1, y0 + 1) * fx * fy)
            i = (py * SIZE + px_) * 4
            out[i] = round(BG[0] + (FG[0] - BG[0]) * a)
            out[i + 1] = round(BG[1] + (FG[1] - BG[1]) * a)
            out[i + 2] = round(BG[2] + (FG[2] - BG[2]) * a)
            out[i + 3] = round(255 * cov)

    write_png(OUT, SIZE, SIZE, bytes(out))
    print(f"  wrote {OUT}  {SIZE}x{SIZE}  ({os.path.getsize(OUT):,} bytes)")


if __name__ == "__main__":
    sys.exit(main())
