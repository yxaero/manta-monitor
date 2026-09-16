'use strict';
// Manta telemetry link — vendor HID output report, per PC数据对接说明.md (v0x01)
// and SYSMON_EXPAND_CN.md §3 (GPU temp at payload offset P+7 = report byte 9).
//
//   [0] 0xF1 ReportID   [1] 0x01 cmd   [2] 0x01 payload ver
//   [3] cpu%  [4] gpu%  [5] ram%  [6] vram%  [7] cpuTemp°C  [8] fps  [9] gpuTemp°C
//   [10..63] reserved 0
//
// Fixed 1 Hz while armed (brief §9), independent of the UI poll rate.
// Stops within one tick when disarmed. Streams to EVERY connected Manta —
// the protocol is one-way fire-and-forget, so multiple pads simply all
// receive the same frame. Rescan every tick: replug/extra pads just work.
// VID/PID can vary between firmware builds (per the protocol doc) — both are
// overridable via settings.json (mantaVid / mantaPid, numbers).
let HID = null;
try { HID = require('node-hid'); } catch (e) { console.error('node-hid unavailable:', e.message); }

const DEFAULT_VID = 0x0079, DEFAULT_PID = 0x198c;
const USAGE_PAGE = 0xff00, REPORT_ID = 0xf1;
const SEND_HZ_MS = 1000;

const clampByte = v => (v === null || v === undefined || Number.isNaN(v))
  ? 0 : Math.max(0, Math.min(255, Math.round(v)));

// Encode one SYSMON page-0 frame from a provider snapshot.
//
// Pure and exported so protocol/ conformance tests exercise the exact code the
// app ships, rather than a copy that can drift. The Deck plugin has its own
// encoder in another language; both are held to protocol/test-vectors.json.
// Normative spec: protocol/sysmon-v1.md
function encodeSysmon(s) {
  const buf = Buffer.alloc(64);
  // Every field is reached through an optional chain. A provider that fails
  // mid-read can hand back a snapshot missing whole sections, and a bare
  // s.cpu.load then threw a TypeError inside setInterval — which in Electron
  // is an unhandled exception in the main process, i.e. the whole app dies
  // rather than one frame being skipped.
  const o = s || {};
  const mem = o.mem || {}, gpu = o.gpu || {}, cpu = o.cpu || {};
  buf[0] = REPORT_ID; buf[1] = 0x01; buf[2] = 0x01;
  buf[3] = clampByte(cpu.load);
  buf[4] = clampByte(gpu.load);
  buf[5] = clampByte(mem.total ? (mem.used / mem.total) * 100 : null);
  buf[6] = clampByte(gpu.vramTotal ? (gpu.vramUsed / gpu.vramTotal) * 100 : null);
  buf[7] = clampByte(cpu.temp);
  buf[8] = clampByte(o.fps ? o.fps.value : null); // 255 = "≥255", 0 = no data
  buf[9] = clampByte(gpu.temp);
  return buf;
}

class MantaLink {
  constructor(onStatus, opts = {}) {
    this.onStatus = onStatus;    // ({armed, connected, count}) => void
    this.vid = opts.vid || DEFAULT_VID;
    this.pid = opts.pid || DEFAULT_PID;
    this.devs = new Map();       // path -> HID.HID
    this.armed = false;
    this.timer = null;
    this.latest = null;          // last sensor snapshot
  }

  update(snapshot) { this.latest = snapshot; }

  status() {
    return { armed: this.armed, connected: this.devs.size > 0, count: this.devs.size, hid: !!HID };
  }
  emit() { this.onStatus(this.status()); }

  // open every matching vendor interface not already open, drop vanished ones
  rescan() {
    if (!HID) return;
    let found = [];
    try {
      found = HID.devices(this.vid, this.pid)
        .filter(d => d.usagePage === USAGE_PAGE && d.path);
    } catch (e) { return; }
    const paths = new Set(found.map(d => d.path));
    const before = this.devs.size;
    for (const [p, dev] of this.devs) {
      if (!paths.has(p)) { try { dev.close(); } catch (e) {} this.devs.delete(p); }
    }
    for (const p of paths) {
      if (this.devs.has(p)) continue;
      try {
        const dev = new HID.HID(p);
        dev.on('error', () => this.dropOne(p));
        this.devs.set(p, dev);
      } catch (e) { /* claimed or transient — retry next tick */ }
    }
    if (this.devs.size !== before) this.emit();
  }

  dropOne(path) {
    const dev = this.devs.get(path);
    if (dev) { try { dev.close(); } catch (e) {} }
    if (this.devs.delete(path)) this.emit();
  }

  dropAll() {
    for (const [, dev] of this.devs) { try { dev.close(); } catch (e) {} }
    if (this.devs.size) { this.devs.clear(); this.emit(); }
  }

  setArmed(on) {
    this.armed = on;
    if (this.timer) { clearInterval(this.timer); this.timer = null; }
    if (on) {
      this.tick();               // first frame immediately
      this.timer = setInterval(() => this.tick(), SEND_HZ_MS);
    } else {
      this.dropAll();
    }
    this.emit();
  }

  tick() {
    if (!this.armed) return;
    this.rescan();
    const s = this.latest;
    if (!s || !this.devs.size) return;
    let arr;
    try { arr = Array.from(encodeSysmon(s)); }
    catch (e) { console.error('encode failed:', e.message); return; }
    for (const [p, dev] of this.devs) {
      try { dev.write(arr); }
      catch (e) { this.dropOne(p); }  // unplugged / mode switch — rescan next tick
    }
  }

  dispose() { this.setArmed(false); }
}

module.exports = { MantaLink, encodeSysmon };
