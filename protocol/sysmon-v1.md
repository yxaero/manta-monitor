# SYSMON v1 — host → Manta telemetry report

**Status:** normative · **Version:** 1 · **Updated:** 2026-09-13

This is the single authoritative definition of the bytes Manta Monitor sends to
the pad. Where any other document in this repository disagrees, **this file
wins**.

Superseded by this file:
- `data-collection.md` §5 — specifies a 16-byte little-endian layout with `u16`
  FPS at offset 1 and a sequence counter at 15. **No implementation has ever
  sent that.** It also references a `/protocol` directory that did not exist.
- `README.md` and `deck/README.md` byte tables — informative summaries only.

Derived from the factory's `PC数据对接说明.md` (v0x01) and
`SYSMON_EXPAND_CN.md` §3. **Neither is in this repository** — four files cite
`PC数据对接说明.md` and nobody has a copy. Obtain it and vendor it into
`protocol/vendor/` so this file can be checked against its source.

Machine-readable form: `protocol/sysmon.json`.
Golden vectors: `protocol/test-vectors.json`.

---

## 1. Transport

| | |
|---|---|
| Device | vendor-defined HID interface, usage page `0xFF00` |
| Report | Output, ID `0xF1`, **64 bytes including the ID** |
| Direction | host → pad, one-way, fire-and-forget (no reads, no ACK) |
| Rate | 1 Hz while armed, independent of the UI poll rate |
| Connection | **wired USB only** |

On wireless, `SYSMON_EXPAND_CN.md` §8 states the pad shows `--` and requires a
wired connection. `MANTA_MONITOR_BRIEF.md` §9 contradicts this, claiming the
2.4G dongle carries telemetry with wired as fallback. **Unresolved** — see §5.

### Per-platform transport

The same logical SET_REPORT reaches the device three different ways:

| Platform | Mechanism | Status |
|---|---|---|
| Windows | `node-hid` `write()` — hidapi converts to SET_REPORT when there is no interrupt OUT endpoint | works |
| Linux | `write()` on `/dev/hidrawN` — **requires an interrupt OUT endpoint**, else `-ENOSYS`; falls back to `HIDIOCSOUTPUT` | **unverified**, see `deck/probe.sh --send` |
| macOS | `node-hid` `write()` | **unverified** |

Because Windows silently papers over the missing endpoint, the Windows
implementation working says nothing about the other two.

---

## 2. Page 0 layout — the only page implemented

```
 byte  0    1    2    3    4    5     6      7        8    9        10..63
      F1   01   01  cpu% gpu% ram% vram% cpuTemp    fps gpuTemp   reserved 0
           cmd  ver   %    %    %     %     degC     fps   degC
```

| Offset | Field | Unit | Source |
|---|---|---|---|
| 0 | Report ID `0xF1` | — | constant |
| 1 | Command `0x01` | — | constant |
| 2 | Payload version `0x01` | — | constant |
| 3 | CPU load | % | `cpu.load` |
| 4 | GPU load | % | `gpu.load` |
| 5 | RAM used | % | `mem.used / mem.total × 100` |
| 6 | VRAM used | % | `gpu.vramUsed / gpu.vramTotal × 100` |
| 7 | CPU package temp | °C | `cpu.temp` |
| 8 | FPS | fps | `fps.value` |
| 9 | GPU temp | °C | `gpu.temp` |
| 10–63 | reserved | — | **must be 0** |

Byte 9 is the `SYSMON_EXPAND_CN.md` §3 zero-protocol-change expansion (page 0,
payload offset P+7).

---

## 3. Encoding rules

Every payload field is an unsigned byte.

1. **`0` means NO DATA.** Never fabricate a value for a sensor that does not
   exist or could not be read. The pad renders `--`.
2. **`255` means "≥ 255".** Saturate; never wrap.
3. **Round half-UP**, then clamp to `[0, 255]`.
4. Absent, `null`, `NaN` and negative all encode to `0`.
5. A zero denominator (`mem.total`, `gpu.vramTotal`) yields `0`, not `NaN`.

> **Rule 3 is not incidental.** Python's built-in `round()` is banker's
> rounding — `round(42.5) == 42` — while JavaScript's `Math.round(42.5) == 43`.
> The two implementations disagreed on every `.5` boundary until this was
> pinned down. Worse, a genuine `0.5%` load rounded to `0` on the Deck, which
> this protocol reads as *"no data"*. Use `floor(v + 0.5)` in Python.

### Known gaps

- **A genuine reading of `0` is indistinguishable from absent.** 0% idle load
  and 0 °C both encode as "no data". Fixing this needs a protocol change (a
  validity bitfield), so it is deliberately locked in by the
  `genuine-zero-is-indistinguishable` test vector.
- **No sequence counter and no staleness flag.** The pad cannot tell a frozen
  host from a steady one. `data-collection.md` §5 proposed both; neither is in
  the wire format the firmware accepts.

---

## 4. Pages 1–3 — collected but unreachable

Power, clocks, fan, 1% low, frame time, battery and network are all collected
by at least one host implementation and **cannot currently reach the pad**.
Paging is blocked on `SYSMON_EXPAND_CN.md` §9.1: does TL pass payload bytes
`[2..8]` through verbatim?

Until that is answered, these are display-only in the host UI. See
`protocol/sysmon.json` → `pagesNotYetImplemented`.

---

## 5. Open questions for the factory

1. Can the vendor HID interface expose an **interrupt OUT endpoint** (64 B,
   `bInterval` 8–10 ms)? Makes Linux `write()` work natively, removes the
   ioctl special-case, and lowers Windows latency.
2. Can the **2.4G dongle relay** SET_REPORT `0xF1` to the pad? Decides whether
   telemetry works docked or wireless at all, and resolves the §1 contradiction.
3. Complete **emulation-mode VID/PID list** (GameCube, DS4, N64, Neo Geo …), so
   the host can report *"Manta is in DS4 mode"* rather than *"no pad found"*.
4. §9.1 — **TL byte pass-through**, which gates all of §4.
5. A copy of **`PC数据对接说明.md`** and KC-IPC V2.6 for `protocol/vendor/`.

---

## 6. Conformance

Any encoder, in any language, must reproduce `protocol/test-vectors.json`
byte for byte.

```bash
npm run check:protocol                        # src/manta-link.js
python3 deck/manta-link/test_protocol.py      # deck/manta-link/main.py
```

Both run in CI. Adding a field means adding a vector first.
