"""SYSMON page-0 encoder. Normative spec: protocol/sysmon-v1.md.

    [0]=0xF1 [1]=0x01 [2]=0x01 [3]=cpu% [4]=gpu% [5]=ram% [6]=vram%
    [7]=cpuTemp [8]=fps (0 = no data, 255 = >=255) [9]=gpuTemp [10..63]=0

The byte logic is the Deck plugin's (deck/manta-link/main.py), fed from the
full panel snapshot the way src/manta-link.js is rather than from the Deck's
flat dict. Held to protocol/test-vectors.json like every other encoder, so a
drift in any one of them shows up in --conformance rather than on the pad.
"""
import json
import math
import os

REPORT_ID = 0xF1
FRAME_BYTES = 64


def clamp_byte(v):
    """Encode one SYSMON u8 field. 0 = no data, 255 = ">= 255".

    Rounds half-UP, per protocol/sysmon-v1.md. Python's round() is banker's
    rounding (round(42.5) == 42) while JavaScript's Math.round(42.5) == 43, and
    the Deck encoder once sent different bytes from Windows on every .5 for
    exactly that reason.
    """
    if v is None:
        return 0
    try:
        if v != v:                       # NaN
            return 0
        return max(0, min(255, int(math.floor(v + 0.5))))
    except (TypeError, ValueError, OverflowError):
        return 0


def _pct(used, total):
    # Same guard as the JS `total ? used / total * 100 : null`: a zero or
    # missing denominator is "no data", never NaN or Infinity.
    if not isinstance(total, (int, float)) or not total:
        return None
    if not isinstance(used, (int, float)):
        return None
    return used / total * 100.0


def encode_sysmon(s):
    """One 64-byte frame from a panel snapshot.

    `gpu` is the GPU being sent (protocol/gpus.md), never gpus[]: the pad has
    exactly one GPU slot and the wire format did not change for Milestone 2.
    Every section is optional - a provider that failed mid-read must cost one
    frame's worth of zeros, not an exception in the send loop.
    """
    o = s if isinstance(s, dict) else {}

    def section(k):
        v = o.get(k)
        return v if isinstance(v, dict) else {}

    cpu, gpu, mem, fps = section("cpu"), section("gpu"), section("mem"), section("fps")
    frame = bytes([
        REPORT_ID, 0x01, 0x01,
        clamp_byte(cpu.get("load")),
        clamp_byte(gpu.get("load")),
        clamp_byte(_pct(mem.get("used"), mem.get("total"))),
        clamp_byte(_pct(gpu.get("vramUsed"), gpu.get("vramTotal"))),
        clamp_byte(cpu.get("temp")),
        clamp_byte(fps.get("value")),
        clamp_byte(gpu.get("temp")),
    ])
    return frame + bytes(FRAME_BYTES - len(frame))


# The fields encode_sysmon reads, per section.
WIRE_FIELDS = {"cpu": ("load", "temp"), "mem": ("used", "total"),
               "gpu": ("load", "temp", "vramUsed", "vramTotal"), "fps": ("value",)}


def _with_readings(shown, readings, keys):
    """`shown`'s fields for the encoder, each replaced by its unrounded
    reading where the source kept one (gpus.Rounded.readings)."""
    out = dict(shown) if isinstance(shown, dict) else {}
    if isinstance(readings, dict):
        for k in keys:
            if k in readings:
                out[k] = readings[k]
    return out


def _sent_gpu(o):
    """The sent GPU's fields for the encoder.

    `gpu` is what is sent, but apply_selection makes it a plain copy for
    display; its readings stay on the gpus[] entry with the same id. Matching
    by id rather than trusting gpuSel.index alone keeps a frame consistent
    even when the GTK thread re-resolves the choice while the sender thread
    reads the snapshot: whichever `gpu` the sender sees, it gets that GPU's
    own readings - or, failing a match, the rounded values it shows.
    """
    gpu = o.get("gpu") if isinstance(o.get("gpu"), dict) else {}
    gid = gpu.get("id")
    gpus = o.get("gpus") if isinstance(o.get("gpus"), list) else []
    sel = o.get("gpuSel") if isinstance(o.get("gpuSel"), dict) else {}
    i = sel.get("index")
    first = [gpus[i]] if type(i) is int and 0 <= i < len(gpus) else []
    keys = WIRE_FIELDS["gpu"]
    if gid is not None:
        for g in first + gpus:
            if isinstance(g, dict) and g.get("id") == gid:
                return _with_readings(gpu, getattr(g, "readings", None), keys)
    return _with_readings(gpu, getattr(gpu, "readings", None), keys)


def wire_values(snap):
    """What encode_sysmon is given for one published snapshot: the readings
    of that same sample before display rounding (protocol/sysmon-v1.md
    section 3, rule 6), for the GPU actually sent. A section without kept
    readings - the golden vectors, an older source - is encoded as shown."""
    o = snap if isinstance(snap, dict) else {}
    out = {"gpu": _sent_gpu(o)}
    for k in ("cpu", "mem", "fps"):
        sec = o.get(k)
        out[k] = _with_readings(sec, getattr(sec, "readings", None), WIRE_FIELDS[k])
    return out


def wire_frame(snap):
    """The 64-byte frame the link sends for a published snapshot. --dump
    prints its first 10 bytes on stderr ('frame: f1 01 01 ...'), so testers
    see exactly what the pad gets."""
    return encode_sysmon(wire_values(snap))


def frame_hex(frame, n=10):
    """'f1 01 01 2a ...': the first n bytes, lowercase, as the golden vectors
    write them."""
    return " ".join("%02x" % b for b in frame[:n])


def _read_vectors(path):
    """(vectors, None), or ([], why the file holds no vectors to check)."""
    if not path:
        return [], "no path given: --conformance <test-vectors.json>"
    if not os.path.exists(path):
        return [], "no such file"
    try:
        with open(path, "rb") as fh:
            raw = fh.read()
    except OSError:                                  # a directory, no permission
        return [], "cannot be read"
    try:
        doc = json.loads(raw)                        # bytes: a UTF-8 BOM is fine
    except (ValueError, RecursionError):             # incl. UnicodeDecodeError
        return [], "not valid JSON"
    vectors = doc.get("vectors") if isinstance(doc, dict) else None
    if not isinstance(vectors, list):
        return [], 'no "vectors" array'
    if not vectors:
        return [], '"vectors" array is empty'
    return vectors, None


def conformance(path, out=print):
    """Run protocol/test-vectors.json through encode_sysmon. Returns failures.

    Mirrors runConformance in native/mac-host main.swift. Nothing checked is
    not a pass: a file that is missing, unreadable or not JSON, a missing or
    empty "vectors" array, and a vector without a snapshot object or an
    expect string each count as a failure with a FAIL line, never a
    traceback - so a truncated test-vectors.json fails CI and build.sh
    instead of passing 0/0.

    `expect` is the first 10 bytes of the frame, as scripts/check-protocol.js
    and the Deck runner hold it: a vector listing fewer or more is a FAIL
    that says so, not a check of whatever prefix it happens to list (a
    4-byte expect used to pass while bytes 4-9 went unchecked).
    """
    passed = failed = 0
    vectors, unread = _read_vectors(path)
    if unread:
        failed += 1
        out("  FAIL vectors file read (%s): %s" % (path or "none", unread))
    for n, item in enumerate(vectors):
        v = item if isinstance(item, dict) else {}
        name = v.get("name") if isinstance(v.get("name"), str) else "vector #%d" % n
        expect = v.get("expect")
        want = expect.lower().split() if isinstance(expect, str) else []
        snap = v.get("snapshot")
        if not isinstance(snap, dict) or not want:
            failed += 1
            out("  FAIL %s" % name)
            out("       malformed vector: needs a snapshot object and an expect string")
            continue
        buf = encode_sysmon(snap)
        got = frame_hex(buf).split()
        tail_ok = len(buf) == FRAME_BYTES and not any(buf[10:])
        if got == want and tail_ok:
            passed += 1
            out("  ok   %s" % name)
            continue
        failed += 1
        out("  FAIL %s" % name)
        out("       want %s" % " ".join(want))
        out("       got  %s" % " ".join(got))
        if len(want) != 10:
            out("       expect lists %d bytes; it must be the first 10 of the frame" % len(want))
        if not tail_ok:
            out("       frame must be %d bytes with bytes 10..63 zero, got %d bytes" % (FRAME_BYTES, len(buf)))
    out("")
    if failed:
        out("protocol conformance FAILED: %d of %d" % (failed, passed + failed))
    else:
        out("protocol conformance passed: %d/%d" % (passed, passed))
    return failed
