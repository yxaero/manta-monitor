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
const { spawn } = require('child_process');
const si = require('systeminformation');

const GB = 1024 ** 3;
const round1 = v => (v === null || v === undefined || Number.isNaN(v) ? null : Math.round(v * 10) / 10);
const STALE_MS = 5000;

const HELPER_CANDIDATES = [
  process.env.MANTA_MAC_HELPER,
  // universal build (swift build --arch arm64 --arch x86_64) lands here...
  path.join(__dirname, '..', '..', 'native', 'mac-sensors', '.build', 'apple', 'Products', 'Release', 'manta-sensors'),
  // ...single-arch dev build here
  path.join(__dirname, '..', '..', 'native', 'mac-sensors', '.build', 'release', 'manta-sensors'),
  path.join(process.resourcesPath || '', 'manta-sensors'),
].filter(Boolean);

const HELPER_RETRY_MS = 5000;
const HELPER_FATAL_RETRY_MS = 60000;   // spawn failures are usually permanent; back off hard

class MacProvider {
  constructor() {
    this.helper = null;
    this.helperData = null;    // {cpuTemp, gpuTemp, gpuLoad}
    this.helperTs = 0;
    this.disposed = false;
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
      const disks = await si.diskLayout();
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

    const h = spawn(bin, [], { stdio: ['ignore', 'pipe', 'pipe'] });
    this.helper = h;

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
          down: round1((n.rx_sec || 0) / 1024 / 1024),
          up: round1((n.tx_sec || 0) / 1024 / 1024),
          speedMbit: inf.speed || null,
          state: n.operstate || inf.operstate || null,
        };
      })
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
        power: null,                           // IOReport (private) — v2
        clock: null,                           // not measurable on Apple Silicon
      },
      gpu: {
        load: round1(this.helperVal('gpuLoad')),
        temp: round1(this.helperVal('gpuTemp')),
        hotspot: null, power: null, clock: null,
        vramUsed: null, vramTotal: this.static.vramTotal,
      },
      mem: mem ? {
        total: round1(mem.total / GB),
        used: round1((mem.active || mem.used) / GB),
        cached: mem.cached ? round1(mem.cached / GB) : null,
        free: round1(mem.available / GB),
        swapUsed: round1(mem.swapused / GB),
        swapTotal: round1(mem.swaptotal / GB),
      } : { total: null, used: null, cached: null, free: null, swapUsed: null, swapTotal: null },
      disks,
      net,
    };
  }

  async dispose() {
    this.disposed = true;
    try { this.helper && this.helper.kill(); } catch (e) {}
  }
}

module.exports = { MacProvider };
