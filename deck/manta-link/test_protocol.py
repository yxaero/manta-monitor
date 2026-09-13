#!/usr/bin/env python3
"""SYSMON protocol conformance for the Steam Deck encoder.

    python3 deck/manta-link/test_protocol.py

Holds the shipping encoder in main.py to protocol/test-vectors.json - the same
golden file scripts/check-protocol.js holds the Windows encoder to. Two
implementations in two languages, one set of expected bytes. That shared file
is what stops them drifting; a shared prose spec does not.

Run both in CI.

main.py imports decky, which only exists on a Deck, so it is stubbed here -
the encoder itself has no Decky dependency.
"""
import json
import os
import sys
import types

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))

# Stub the Decky runtime so main.py imports off-device.
if "decky" not in sys.modules:
    stub = types.ModuleType("decky")
    stub.logger = types.SimpleNamespace(
        info=lambda *a, **k: None, warning=lambda *a, **k: None,
        error=lambda *a, **k: None, exception=lambda *a, **k: None,
        debug=lambda *a, **k: None,
    )
    stub.DECKY_USER_HOME = "/home/deck"
    stub.DECKY_PLUGIN_SETTINGS_DIR = "/tmp"
    sys.modules["decky"] = stub

sys.path.insert(0, HERE)
from main import encode_sysmon  # noqa: E402


def to_deck_snapshot(s):
    """Adapt a vector's Electron-shaped snapshot to the Deck's flat dict.

    The Deck reads percentages straight from sysfs rather than deriving them
    from absolute GB, so the vectors' ratios are resolved here. This adapter is
    the only place the two snapshot shapes meet - the encoders themselves must
    still produce identical bytes.
    """
    def pct(used, total):
        if used is None or not total:
            return None
        return used / total * 100.0

    cpu, gpu, mem, fps = s["cpu"], s["gpu"], s["mem"], s.get("fps")
    return {
        "cpu": cpu.get("load"),
        "gpu": gpu.get("load"),
        "ram": pct(mem.get("used"), mem.get("total")),
        "vram": pct(gpu.get("vramUsed"), gpu.get("vramTotal")),
        "cpuTemp": cpu.get("temp"),
        "gpuTemp": gpu.get("temp"),
        "fps": fps.get("value") if fps else None,
    }


def main():
    path = os.path.join(ROOT, "protocol", "test-vectors.json")
    with open(path, encoding="utf-8") as fh:
        vectors = json.load(fh)["vectors"]

    failed = 0
    for v in vectors:
        buf = encode_sysmon(to_deck_snapshot(v["snapshot"]))
        got = " ".join("%02x" % b for b in buf[:10])
        head_ok = got == v["expect"]
        tail_ok = all(b == 0 for b in buf[10:])
        len_ok = len(buf) == 64

        if head_ok and tail_ok and len_ok:
            print("  ok   %s" % v["name"])
            continue

        failed += 1
        print("  FAIL %s" % v["name"])
        print("       %s" % v["why"])
        if not head_ok:
            print("       expect  %s" % v["expect"])
            print("       got     %s" % got)
            for i, (e, g) in enumerate(zip(v["expect"].split(), got.split())):
                if e != g:
                    print("       byte[%d]: expect %s, got %s" % (i, e, g))
        if not len_ok:
            print("       length: expect 64, got %d" % len(buf))
        if not tail_ok:
            i = next(i for i, b in enumerate(buf[10:]) if b != 0)
            print("       reserved byte[%d] is %d, must be 0" % (10 + i, buf[10 + i]))

    print()
    if failed:
        print("protocol conformance FAILED: %d/%d" % (failed, len(vectors)), file=sys.stderr)
        return 1
    print("protocol conformance passed: %d/%d" % (len(vectors), len(vectors)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
