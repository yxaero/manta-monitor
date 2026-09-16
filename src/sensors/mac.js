'use strict';
// macOS SensorProvider: systeminformation for the OS-level half, plus the
// bundled Swift helper (native/mac-sensors) for SMC temperatures and
// IOAccelerator GPU load. No root, no kexts. Anything the helper or OS
// cannot provide is null → the UI renders "—", never a fake value.
//
// v0 scope notes (deliberate, honest gaps):
//   - CPU/GPU power, core clocks, GPU hotspot: null (needs private IOReport)
//   - VRAM on Apple Silicon: unified memory → null unless the OS reports it
//   - FPS: impossible on macOS without injection → handled app-side as null
const os = require('os');
const fs = require('fs');
const path = require('path');
const paths = require('../paths');
const { spawn } = require('child_process');
const si = require('systeminformation');

const GB = 1024 ** 3;
const round1 = v => (v === null || v === undefined || Number.isNaN(v) ? null : Math.round(v * 10) / 10);
const round4 = v => (v === null || v === undefined || Number.isNaN(v) ? null : Math.round(v * 1e4) / 1e4);
// The snapshot carries clocks in GHz (protocol/sysmon-v1.md, and mock.js walks
// cpuc over 3.2–5.7). The helper measures MHz, so convert on the way in.
const ghz = v => (v === null || v === undefined || Number.isNaN(v) ? null : Math.round(v / 100) / 10);
const STALE_MS = 5000;

const HELPER_CANDIDATES = paths.macHelperCandidates;   // see src/paths.js

const HELPER_RETRY_MS = 5000;
const HELPER_FATAL_RETRY_MS = 60000;   // spawn failures are usually permanent; back off hard

class MacProvider {
  constructor() {
    this.helper = null;
    this.helperData = null;    // {cpuTemp, gpuTemp, gpuLoad}
    this.helperTs = 0;
    this.disposed = false;
    this.fpsHist = [];         // rolling window for the 1% low
    this.static = {
      hostname: os.hostname(),
      cpuName: null, threadCount: os.cpus().length,
      memLine: null, gpuName: null, vramTotal: null,
      diskCaps: [], smart: {},
      isArm: os.arch() === 'arm64',
    };
  }

  async init() {
    this.startHelper();
    try {
      const cpu = await si.cpu();
      const brand = (cpu.brand || '').replace(/[®™]/g, '').trim();
      this.static.cpuName = brand.toLowerCase().includes((cpu.manufacturer || '').toLowerCase())
        ? brand : `${cpu.manufacturer} ${brand}`.trim();
    } catch (e) {}
    try {
      const mem = await si.mem();
      const layout = await si.memLayout().catch(() => []);
      const t = layout[0] || {};
      this.static.memLine = `${Math.round(mem.total / GB)} GB${t.type ? ' ' + t.type : this.static.isArm ? ' UNIFIED' : ''}`;
    } catch (e) {}
    try {
      const g = (await si.graphics()).controllers[0];
      if (g) {
        this.static.gpuName = (g.model || '').replace(/[®™]/g, '').trim() || null;
        if (g.vram && g.vram > 256) this.static.vramTotal = round1(g.vram / 1024); // MB -> GB, ignore bogus small values
      }
    } catch (e) {}
    try {
      // Mounted disk images come back from diskLayout looking like drives
      // (type/interfaceType "Disk Image", no serial). They are not physical
      // storage and were padding the drive list with phantom 1 GB entries.
      const disks = (await si.diskLayout())
        .filter(d => d.type !== 'Disk Image' && d.interfaceType !== 'Disk Image');
      this.static.diskCaps = disks.map(d => ({ name: d.name || '', sizeGB: d.size / GB }));
      for (const d of disks) {
        if (d.smartStatus && /^ok$/i.test(d.smartStatus)) this.static.smart[d.name] = 'OK';
      }
    } catch (e) {}
  }

  startHelper() {
    if (this.disposed) return;
    const bin = HELPER_CANDIDATES.find(p => { try { return fs.existsSync(p); } catch (e) { return false; } });
    if (!bin) {
      console.error('mac-sensors helper not built — temps/GPU load will show "—". See README (swift build).');
      return;
    }
    // Packagers do not reliably preserve the exec bit through zip/DMG round
    // trips. Without this the spawn below fails EACCES.
    try { fs.chmodSync(bin, 0o755); } catch (e) { /* read-only or already fine */ }

    // A failed spawn can emit BOTH 'error' and 'exit', so funnel them through
    // one guarded path — otherwise each failure would schedule two restarts,
    // and the helper count would double on every cycle.
    let scheduled = false;
    const restart = delay => {
      if (scheduled) return;
      scheduled = true;
      this.helper = null;
      if (!this.disposed) setTimeout(() => this.startHelper(), delay);
    };

    // spawn() does not always fail asynchronously. A wrong-architecture binary
    // (EBADARCH — an x86_64 helper on Apple Silicon, or the reverse) is
    // detected by the kernel at exec time and THROWS here, before any 'error'
    // event can fire. Observed for real: a cross-compiled helper left in
    // .build/release took out init() with an unhandled rejection, leaving every
    // sensor dead with no retry scheduled. The 'error' handler below cannot
    // catch this; only try/catch can.
    let h;
    try {
      h = spawn(bin, [], { stdio: ['ignore', 'pipe', 'pipe'] });
    } catch (e) {
      console.error('mac-sensors spawn threw:', e.code || e.message, '-', bin);
      this.helperData = null;
      restart(HELPER_FATAL_RETRY_MS);
      return;
    }
    this.helper = h;

    // MUST exist. An unhandled 'error' on a ChildProcess is an uncaught
    // exception that takes down the whole Electron main process — so a lost
    // exec bit (EACCES) or a wrong-architecture helper (ENOEXEC) would kill
    // the app at startup rather than just losing temperatures.
    h.on('error', e => {
      console.error('mac-sensors spawn failed:', e.code || e.message, '-', bin);
      this.helperData = null;
      restart(HELPER_FATAL_RETRY_MS);
    });

    let buf = '';
    h.stdout.on('data', d => {
      buf += d;
      let i;
      while ((i = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, i); buf = buf.slice(i + 1);
        try { this.helperData = JSON.parse(line); this.helperTs = Date.now(); } catch (e) {}
      }
    });
    h.stderr.on('data', d => console.error('mac-sensors:', String(d).trim().slice(0, 200)));
    h.on('exit', () => restart(HELPER_RETRY_MS));
  }

  helperVal(key) {
    if (!this.helperData || Date.now() - this.helperTs > STALE_MS) return null;
    const v = this.helperData[key];
    return v === undefined ? null : v;
  }

  async snapshot() {
    const [load, mem, netStats, netIfs, fsSizes, fsIo] = await Promise.all([
      si.currentLoad().catch(() => null),
      si.mem().catch(() => null),
      si.networkStats('*').catch(() => []),
      si.networkInterfaces().catch(() => []),
      si.fsSize().catch(() => []),
      si.fsStats().catch(() => null),
    ]);

    // one aggregate throughput figure (macOS has no per-drive rates without root)
    const readMB = fsIo && fsIo.rx_sec != null ? round1(fsIo.rx_sec / 1024 / 1024) : null;
    const writeMB = fsIo && fsIo.wx_sec != null ? round1(fsIo.wx_sec / 1024 / 1024) : null;
    // Prefer the DATA volume. Since Catalina, "/" is the sealed read-only
    // system volume and sits at ~100% used, so matching it first made every
    // modern Mac report a full disk. User data lives on /System/Volumes/Data.
    const rootFs = fsSizes.find(f => f.mount === '/System/Volumes/Data')
      || fsSizes.find(f => f.mount === '/')
      || fsSizes[0];
    const disks = this.static.diskCaps.length ? this.static.diskCaps.map((d, i) => ({
      name: d.name || `DISK ${i}`,
      temp: null,                              // no user-space NVMe temp on macOS
      read: i === 0 ? readMB : null,
      write: i === 0 ? writeMB : null,
      usedPct: i === 0 && rootFs ? round1(rootFs.use) : null,
      capGB: Math.round(d.sizeGB),
      smart: this.static.smart[d.name] || null,
    })) : [];

    const net = netStats
      .filter(n => {
        const inf = netIfs.find(i => i.iface === n.iface);
        return inf && !inf.internal && !inf.virtual && !/^(utun|awdl|llw|bridge|gif|stf)/.test(n.iface);
      })
      .map(n => {
        const inf = netIfs.find(i => i.iface === n.iface) || {};
        return {
          name: n.iface,
          // Rates are carried in MB/s but must NOT be rounded to 1dp here:
          // ordinary traffic is well under 0.05 MB/s, so round1 collapsed it to
          // 0.0 and the panel showed a permanent zero. 4dp keeps ~0.1 KB/s.
          // systeminformation reports -1 on its first sample; a negative rate
          // drives the panel's mirrored traffic chart through its own axis.
          down: round4(Math.max(0, n.rx_sec || 0) / 1024 / 1024),
          up: round4(Math.max(0, n.tx_sec || 0) / 1024 / 1024),
          speedMbit: inf.speed || null,
          state: n.operstate || inf.operstate || null,
        };
      })
      .filter(n => n.state === 'up' || n.down > 0 || n.up > 0)
      .sort((a, b) => (b.state === 'up') - (a.state === 'up') || (b.down + b.up) - (a.down + a.up));

    return {
      simulated: false,
      lhm: this.helperData !== null && Date.now() - this.helperTs <= STALE_MS,
      host: {
        name: this.static.hostname, uptime: os.uptime(),
        cpuName: this.static.cpuName, gpuName: this.static.gpuName,
        memLine: this.static.memLine, threadCount: this.static.threadCount,
      },
      cpu: {
        load: load ? round1(load.currentLoad) : null,
        threads: load ? load.cpus.map(c => Math.round(c.load)) : [],
        temp: round1(this.helperVal('cpuTemp')),
        power: round1(this.helperVal('cpuPower')),
        // Apple Silicon runs two clock domains. The performance cores are the
        // headline figure; both are carried so the panel can show the split.
        // The helper reports MHz; the snapshot contract is GHz (see mock.js).
        clock: ghz(this.helperVal('pcpuClock') ?? this.helperVal('ecpuClock')),
        pClock: ghz(this.helperVal('pcpuClock')),
        eClock: ghz(this.helperVal('ecpuClock')),
      },
      gpu: {
        load: round1(this.helperVal('gpuLoad')),
        // No GPU die sensor exists on Apple Silicon — see the helper for the
        // measurement that established this. Intel Macs still report one.
        temp: round1(this.helperVal('gpuTemp')),
        hotspot: null,
        power: round1(this.helperVal('gpuPower')),
        clock: ghz(this.helperVal('gpuClock')),
        // Unified memory: "total" stays null because there is no dedicated
        // pool to divide by, but resident GPU memory is a real number.
        vramUsed: round1(this.helperVal('vramUsed')),
        vramTotal: this.static.vramTotal,
      },
      mem: mem ? {
        total: round1(mem.total / GB),
        used: round1((mem.active || mem.used) / GB),
        // systeminformation reports 0 on macOS; the helper computes the real
        // figure (file-backed + purgeable) from host_statistics64.
        cached: round1(this.helperVal('memCached')) ?? (mem.cached ? round1(mem.cached / GB) : null),
        free: round1(mem.available / GB),
        swapUsed: round1(mem.swapused / GB),
        swapTotal: round1(mem.swaptotal / GB),
      } : { total: null, used: null, cached: null, free: null, swapUsed: null, swapTotal: null },
      disks,
      net,
      // Display frame rate. Equal to the foreground app's rate only when that
      // app is fullscreen — see the helper for why macOS cannot do per-app.
      fps: this.fpsSnapshot(),
      fans: (this.helperVal('fanRpm') || []).map((rpm, i) => ({ name: `FAN ${i}`, rpm })),
      power: {
        system: round1(this.helperVal('sysPower')),
        cpu: round1(this.helperVal('cpuPower')),
        gpu: round1(this.helperVal('gpuPower')),
      },
      battery: this.helperVal('batteryPct') === null ? null : {
        pct: round1(this.helperVal('batteryPct')),
        health: round1(this.helperVal('batteryHealth')),
        cycles: this.helperVal('batteryCycles'),
        temp: round1(this.helperVal('batteryTemp')),
        power: round1(this.helperVal('batteryPower')),
        charging: this.helperVal('batteryCharging') === true,
        external: this.helperVal('batteryExternal') === true,
        minutes: this.helperVal('batteryMinutes'),
      },
    };
  }

  /// 1% low is computed here rather than in the helper: it is a property of a
  /// window of samples, and the helper is stateless per tick.
  fpsSnapshot() {
    const v = this.helperVal('displayFps');
    if (v === null) return null;
    this.fpsHist.push(v);
    if (this.fpsHist.length > 120) this.fpsHist.shift();
    const sorted = [...this.fpsHist].sort((a, b) => a - b);
    const low1 = sorted.length >= 20 ? sorted[Math.floor(sorted.length * 0.01)] : undefined;
    return {
      value: round1(v),
      low1: low1 === undefined ? undefined : round1(low1),
      app: this.helperVal('fgApp'),
      fullscreen: this.helperVal('fgFull') === true,
      source: 'display',
    };
  }

  async dispose() {
    this.disposed = true;
    try { this.helper && this.helper.kill(); } catch (e) {}
  }
}

module.exports = { MacProvider };
