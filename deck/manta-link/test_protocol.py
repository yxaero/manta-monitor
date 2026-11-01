#!/usr/bin/env python3
"""SYSMON protocol conformance for the Steam Deck encoder.

    python3 deck/manta-link/test_protocol.py [test-vectors.json]

The path defaults to protocol/test-vectors.json; CI runs it with none.

Holds the shipping encoder in main.py to protocol/test-vectors.json - the same
golden file scripts/check-protocol.js holds the JavaScript encoder to. Two
implementations in two languages, one set of expected bytes. That shared file
is what stops them drifting; a shared prose spec does not.

Run both in CI.

Nothing checked is not a pass. A golden file that is missing, unreadable, not
UTF-8 or not JSON, or has no "vectors" array or an empty one, is a
'protocol conformance FAILED: <reason>' line and exit 1 - never "passed: 0/0"
and never a traceback. A UTF-8 BOM is accepted. A vector that is not an
object, or has no snapshot object or expect string, is that vector's own FAIL
line, and the rest are still checked. Same rule as scripts/check-protocol.js,
Windows --check-protocol and macOS and Linux --conformance.

Also checks that every GPU field comes from ONE card (protocol/gpus.md, "Steam
Deck plugin" row): the first DRM card in numeric order and that card's own
hwmon, against a fake sysfs tree with two AMD GPUs.

main.py imports decky, which only exists on a Deck, so it is stubbed here -
the encoder itself has no Decky dependency.
"""
import json
import os
import shutil
import sys
import tempfile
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
import main as plugin  # noqa: E402
from main import encode_sysmon  # noqa: E402


def to_deck_snapshot(s):
    """Adapt a vector's Electron-shaped snapshot to the Deck's flat dict.

    The Deck reads percentages straight from sysfs rather than deriving them
    from absolute GB, so the vectors' ratios are resolved here. This adapter is
    the only place the two snapshot shapes meet - the encoders themselves must
    still produce identical bytes.

    A section that is missing or not an object reads as empty, as it does in
    the other encoders (src/manta-link.js, linux/manta_monitor/sysmon.py).
    """
    def num(x):
        return isinstance(x, (int, float)) and not isinstance(x, bool)

    def pct(used, total):
        if not num(used) or not num(total) or not total:
            return None
        return used / total * 100.0

    def section(k):
        v = s.get(k)
        return v if isinstance(v, dict) else {}

    cpu, gpu, mem, fps = section("cpu"), section("gpu"), section("mem"), section("fps")
    return {
        "cpu": cpu.get("load"),
        "gpu": gpu.get("load"),
        "ram": pct(mem.get("used"), mem.get("total")),
        "vram": pct(gpu.get("vramUsed"), gpu.get("vramTotal")),
        "cpuTemp": cpu.get("temp"),
        "gpuTemp": gpu.get("temp"),
        "fps": fps.get("value"),
    }


def _put(root, rel, text):
    path = os.path.join(root, *rel.split("/"))
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as fh:
        fh.write(text)


def check_gpu_sources():
    """Two AMD GPUs: card2 (no metrics table) and card10 (with one).

    card2 is first in numeric order, so every GPU field must come from it.
    The old code took load from the first card with a metrics table (card10,
    which a string sort also put first) and temperature/power from whichever
    amdgpu hwmon enumerated last - here hwmon7, which is card10's.
    """
    tmp = tempfile.mkdtemp(prefix="deck-gpu-")
    old = plugin.SYS
    try:
        for card, hw, busy, temp, power, metrics in (("card2", "hwmon3", "21", "50000", "40000000", False),
                                                    ("card10", "hwmon7", "88", "70000", "9000000", True)):
            d = "class/drm/%s/device/" % card
            _put(tmp, d + "gpu_busy_percent", busy + "\n")
            _put(tmp, d + "mem_info_vram_used", "1073741824\n")
            _put(tmp, d + "mem_info_vram_total", "4294967296\n" if card == "card2" else "1073741824\n")
            if metrics:
                _put(tmp, d + "gpu_metrics", "\0" * 4)         # not format 2: ignored by gpu_metrics()
            for base in (d + "hwmon/" + hw + "/", "class/hwmon/" + hw + "/"):
                _put(tmp, base + "name", "amdgpu\n")
                _put(tmp, base + "temp1_input", temp + "\n")
                _put(tmp, base + "power1_average", power + "\n")
        _put(tmp, "class/drm/card2-DP-1/status", "connected\n")
        _put(tmp, "class/drm/version", "drm 1.1.0\n")
        plugin.SYS = tmp
        s = plugin.Sensors()
        snap = s.snapshot()
        card2 = os.path.join(tmp, "class", "drm", "card2")
        checks = [
            ("drm card", s.drm and s.drm.startswith(card2 + os.sep)),
            ("metrics table", s.gpu_metrics_path is None),
            ("gpu temp source", s.hw_gpu_temp and s.hw_gpu_temp.startswith(card2 + os.sep)),
            ("gpu power source", s.hw_gpu_power and s.hw_gpu_power.startswith(card2 + os.sep)),
            ("cpu temp fallback", s.cpu_temp_src == "amdgpu" and s.hw_cpu_temp == s.hw_gpu_temp),
            ("gpu load", snap["gpu"] == 21),
            ("gpu temp", snap["gpuTemp"] == 50.0),
            ("gpu power", snap["gpuPower"] == 40.0),
            ("vram", snap["vram"] == 25.0),
        ]
    finally:
        plugin.SYS = old
        shutil.rmtree(tmp, ignore_errors=True)
    failed = [name for name, ok in checks if not ok]
    for name, ok in checks:
        print("  %s gpu source: %s" % ("ok  " if ok else "FAIL", name))
    return len(failed)


def load_golden(path, key):
    """(the non-empty array under `key` in a golden JSON file, None),
    or (None, why there is nothing to check) - never an exception."""
    try:
        # utf-8-sig: a file saved as "UTF-8 with BOM" (Notepad, PowerShell
        # 5.1) is still the golden file, as it is for the other runners.
        with open(path, encoding="utf-8-sig") as fh:
            text = fh.read()
    except FileNotFoundError:
        return None, "%s not found" % path
    except UnicodeDecodeError as e:                  # a ValueError, not an OSError
        return None, "%s is not UTF-8 text (%s)" % (path, e.reason)
    except OSError as e:                             # a directory, no permission
        return None, "%s cannot be read (%s)" % (path, e.strerror or e.__class__.__name__)
    try:
        doc = json.loads(text)
    except (ValueError, RecursionError) as e:        # RecursionError: absurdly deep nesting
        return None, "%s is not valid JSON (%s)" % (path, e)
    items = doc.get(key) if isinstance(doc, dict) else None
    if items is None:
        return None, '%s has no "%s" array' % (path, key)
    if not isinstance(items, list):
        return None, '%s: "%s" is not an array' % (path, key)
    if not items:
        return None, '%s: "%s" array is empty' % (path, key)
    return items, None


def check_vector(v):
    """The lines that say why vector `v` fails, or [] when it passes.

    Raises ValueError for a malformed vector; main() reports that, and any
    other exception, as the vector's own FAIL line.
    """
    if not isinstance(v, dict):
        raise ValueError("entry is not an object")
    if not isinstance(v.get("snapshot"), dict):
        raise ValueError('"snapshot" missing or not an object')
    expect = v.get("expect")
    if not isinstance(expect, str) or not expect.strip():
        raise ValueError('"expect" missing or not a string')

    buf = encode_sysmon(to_deck_snapshot(v["snapshot"]))
    got = " ".join("%02x" % b for b in buf[:10])
    want = expect.lower().split()
    head_ok = want == got.split()
    tail_ok = all(b == 0 for b in buf[10:])
    len_ok = len(buf) == 64
    if head_ok and tail_ok and len_ok:
        return []

    why = []
    if isinstance(v.get("why"), str):
        why.append(v["why"])
    if not head_ok:
        why.append("expect  %s" % expect)
        why.append("got     %s" % got)
        if len(want) != 10:
            why.append("expect lists %d bytes; it must be the first 10 of the frame" % len(want))
        g = got.split()
        for i in range(10):
            e = want[i] if i < len(want) else "(none)"
            if e != g[i]:
                why.append("byte[%d]: expect %s, got %s" % (i, e, g[i]))
    if not len_ok:
        why.append("length: expect 64, got %d" % len(buf))
    if not tail_ok:
        i = next(i for i, b in enumerate(buf[10:]) if b != 0)
        why.append("reserved byte[%d] is %d, must be 0" % (10 + i, buf[10 + i]))
    return why


def failed_line(why):
    """The verdict on stderr, as scripts/check-protocol.js prints it; exit 1."""
    sys.stdout.flush()                               # after the FAIL lines, not before
    print("protocol conformance FAILED: %s" % why, file=sys.stderr)
    return 1


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    path = os.path.abspath(argv[0] if argv else os.path.join(ROOT, "protocol", "test-vectors.json"))
    # Nothing checked is not a pass: a missing, unreadable or truncated golden
    # file must fail CI rather than print "passed: 0/0" or a traceback.
    vectors, unread = load_golden(path, "vectors")
    if unread:
        return failed_line(unread)

    failed = 0
    for n, v in enumerate(vectors):
        name = v.get("name") if isinstance(v, dict) else None
        label = name if isinstance(name, str) and name else "vector #%d" % n
        # One vector's problem is that vector's FAIL line, not the end of the run.
        try:
            why = check_vector(v)
        except ValueError as e:
            why = [str(e)]
        except Exception as e:                       # an encoder bug: still one FAIL line
            why = ["%s: %s" % (e.__class__.__name__, e)]
        if not why:
            print("  ok   %s" % label)
            continue
        failed += 1
        print("  FAIL %s" % label)
        for line in why:
            print("       %s" % line)

    print()
    if failed:
        return failed_line("%d/%d" % (failed, len(vectors)))
    print("protocol conformance passed: %d/%d" % (len(vectors), len(vectors)))
    print()
    if check_gpu_sources():
        print("gpu sources FAILED: not all from the first card", file=sys.stderr)
        return 1
    print("gpu sources passed: every GPU field from the first DRM card")
    return 0


if __name__ == "__main__":
    sys.exit(main())
