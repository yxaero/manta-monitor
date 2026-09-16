'use strict';
// Windows SensorProvider: systeminformation for the OS-level half
// (CPU load, memory, network, disk capacity), LibreHardwareMonitor for the
// privileged half (temps, power, clocks, GPU, storage activity).
// Missing sensors resolve to null; the UI shows "—", never a fake value.
const os = require('os');
const si = require('systeminformation');
const { execFile } = require('child_process');
const { Lhm } = require('./lhm');

const GB = 1024 ** 3;
const round1 = v => (v === null || v === undefined ? null : Math.round(v * 10) / 10);
const round4 = v => (v === null || v === undefined ? null : Math.round(v * 1e4) / 1e4);

class WindowsProvider {
  constructor() {
    this.lhm = new Lhm();
    this.static = {
      hostname: os.hostname(),
      cpuName: null, threadCount: os.cpus().length,
      memLine: null, gpuName: null, vramTotal: null,
      smart: {},           // disk name fragment -> 'OK' | 'FAIL'
      diskCaps: [],        // [{name, sizeGB}]
    };
  }

  async init() {
    // Attach only — never prompts. Elevation is a separate, consented step
    // (see requestSensorAccess() in src/main.js), so launching the app can
    // never fire an unexplained UAC prompt at the user.
    this.lhm.attach().catch(() => {});
    try {
      const cpu = await si.cpu();
      const brand = (cpu.brand || '').replace(/[®™]/g, '').trim();
      this.static.cpuName = brand.toLowerCase().includes((cpu.manufacturer || '').toLowerCase())
        ? brand : `${cpu.manufacturer} ${brand}`.trim();
    } catch (e) {}
    try {
      const mem = await si.mem();
      const layout = await si.memLayout().catch(() => []);
      const totalGB = Math.round(mem.total / GB);
      const t = layout[0] || {};
      this.static.memLine = `${totalGB} GB${t.type ? ' ' + t.type : ''}${t.clockSpeed ? '-' + t.clockSpeed : ''}`;
    } catch (e) {}
    try {
      const disks = await si.diskLayout();
      this.static.diskCaps = disks.map(d => ({ name: d.name || '', sizeGB: d.size / GB }));
    } catch (e) {}
    // SMART via Win32_DiskDrive.Status — genuine OS-reported health, no guesses
    execFile('powershell', ['-NoProfile', '-Command',
      'Get-CimInstance Win32_DiskDrive | ForEach-Object { "$($_.Model)|$($_.Status)" }'],
      { timeout: 10000 }, (err, stdout) => {
        if (err || !stdout) return;
        for (const line of stdout.trim().split(/\r?\n/)) {
          const [model, status] = line.split('|');
          if (model) this.static.smart[model.trim()] = status === 'OK' ? 'OK' : status;
        }
      });
  }

  matchCap(lhmName) {
    const hit = this.static.diskCaps.find(d =>
      d.name && lhmName && (lhmName.includes(d.name) || d.name.includes(lhmName)));
    return hit ? hit.sizeGB : null;
  }
  matchSmart(lhmName) {
    for (const [model, status] of Object.entries(this.static.smart)) {
      if (lhmName.includes(model) || model.includes(lhmName)) return status;
    }
    return null;
  }

  async snapshot() {
    const [load, mem, netStats, netIfs, sensors] = await Promise.all([
      si.currentLoad().catch(() => null),
      si.mem().catch(() => null),
      si.networkStats('*').catch(() => []),
      si.networkInterfaces().catch(() => []),
      this.lhm.read(),
    ]);

    const S = t => sensors.filter(s => s.hwType === t);
    const cpuS = S('cpu'), gpuAll = S('gpu');
    // several GPU entries can exist (iGPU + dGPU): prefer discrete
    // (NVIDIA/AMD) over Intel iGPU, then richer sensor sets over sparser ones
    const gpus = [...new Set(gpuAll.map(s => s.hwName))].map(n => gpuAll.filter(s => s.hwName === n));
    const gpuRank = g =>
      (g[0].hwVendor !== 'intel' ? 100 : 0) +
      (g.some(s => s.category === 'Powers') ? 10 : 0) +
      (g.some(s => s.category === 'Load' && /^GPU Core$/i.test(s.name)) ? 5 : 0) +
      Math.min(4, g.length / 8);
    const gpuS = gpus.slice().sort((a, b) => gpuRank(b) - gpuRank(a))[0] || [];

    const inCat = (arr, cat) => arr.filter(s => s.category === cat);
    const byName = (arr, re) => { const s = arr.find(x => re.test(x.name)); return s ? s.value : null; };

    // ── CPU ──
    // package temp first (Intel "CPU Package" / AMD "Core (Tctl/Tdie)"),
    // then averages — order matters, LHM lists Core Average before Package
    const cpuTemps = inCat(cpuS, 'Temperatures');
    const cpuTemp = byName(cpuTemps, /Package|Tctl|Tdie/i)
      ?? byName(cpuTemps, /Average/i)
      ?? (cpuTemps[0] ? cpuTemps[0].value : null);
    const cpuPow = byName(inCat(cpuS, 'Powers'), /Package/i)
      ?? byName(inCat(cpuS, 'Powers'), /CPU/i);
    const coreClocks = inCat(cpuS, 'Clocks').filter(s => /Core/i.test(s.name) && s.value);
    const cpuClock = coreClocks.length ? Math.max(...coreClocks.map(s => s.value)) : null;

    // ── GPU ──
    // iGPUs (Intel) expose no "GPU Core" load — fall back to the busiest
    // D3D engine, which is what Task Manager reports as GPU utilization
    let gLoad = byName(inCat(gpuS, 'Load'), /^GPU Core$/i);
    if (gLoad === null) {
      const d3d = inCat(gpuS, 'Load').filter(s => /^D3D/i.test(s.name) && s.value !== null);
      if (d3d.length) gLoad = Math.max(...d3d.map(s => s.value));
    }
    // temp: "GPU Core" (NV/AMD), else "GPU Temperature"/"GPU VR..." variants,
    // else any temp that isn't the hotspot/memory sensor
    const gTemps = inCat(gpuS, 'Temperatures');
    const gTemp = byName(gTemps, /^GPU Core$/i)
      ?? byName(gTemps, /^GPU Temperature$/i)
      ?? (gTemps.find(s => !/Hot ?Spot|Junction|Memory|VR/i.test(s.name)) || {}).value ?? null;
    const gHot = byName(gTemps, /Hot ?Spot|Junction/i);
    // power: NVIDIA "GPU Package"/"GPU Power" · AMD "GPU Package"/"GPU PPT"/
    // "GPU Core" · else the first power sensor the card exposes
    const gPows = inCat(gpuS, 'Powers');
    const gPow = byName(gPows, /^GPU (Package|Power|PPT)$/i)
      ?? byName(gPows, /^GPU Core$/i)
      ?? (gPows[0] ? gPows[0].value : null);
    const gClock = byName(inCat(gpuS, 'Clocks'), /^GPU Core$/i)
      ?? byName(inCat(gpuS, 'Clocks'), /^GPU$/i);
    // VRAM: dedicated ("GPU Memory ...") first; iGPUs report shared memory
    const gData = inCat(gpuS, 'Data');
    const vramUsed = byName(gData, /^GPU Memory Used$/i) ?? byName(gData, /Shared Memory Used/i);
    const vramTotal = byName(gData, /^GPU Memory Total$/i) ?? byName(gData, /Shared Memory Total/i);
    if (vramTotal) this.static.vramTotal = vramTotal;
    if (gpuS.length && !this.static.gpuName) this.static.gpuName = gpuS[0].hwName.replace(/[®™]|\(R\)|\(TM\)/gi, '').trim();
    if (cpuS.length) this.static.cpuName = cpuS[0].hwName;  // LHM's CPU name is the cleanest

    // ── storage (one entry per LHM storage device) ──
    const stoS = S('storage');
    const disks = [...new Set(stoS.map(s => s.hwName))].map(name => {
      const d = stoS.filter(s => s.hwName === name);
      const capGB = this.matchCap(name);
      return {
        name,
        temp: byName(inCat(d, 'Temperatures'), /./),
        read: round1(byName(inCat(d, 'Throughput'), /Read/i)),
        write: round1(byName(inCat(d, 'Throughput'), /Write/i)),
        usedPct: byName(inCat(d, 'Load'), /Used Space/i),
        capGB: capGB ? Math.round(capGB) : null,
        smart: this.matchSmart(name),
      };
    });

    // ── network (physical, connected first) ──
    const net = netStats
      .filter(n => {
        const inf = netIfs.find(i => i.iface === n.iface);
        return inf && !inf.internal && !inf.virtual;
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
      .sort((a, b) => (b.state === 'up') - (a.state === 'up') || (b.down + b.up) - (a.down + a.up));

    const snap = {
      simulated: false,
      lhm: this.lhm.available,
      host: {
        name: this.static.hostname,
        uptime: os.uptime(),
        cpuName: this.static.cpuName,
        gpuName: this.static.gpuName,
        memLine: this.static.memLine,
        threadCount: this.static.threadCount,
      },
      cpu: {
        load: load ? round1(load.currentLoad) : null,
        threads: load ? load.cpus.map(c => Math.round(c.load)) : [],
        temp: round1(cpuTemp), power: cpuPow === null ? null : Math.round(cpuPow),
        clock: round1(cpuClock),
      },
      gpu: {
        load: round1(gLoad), temp: round1(gTemp), hotspot: round1(gHot),
        power: gPow === null ? null : Math.round(gPow), clock: round1(gClock),
        vramUsed: round1(vramUsed), vramTotal: round1(this.static.vramTotal),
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
    return snap;
  }

  // Explicit, user-consented elevation. Returns true if sensors came online.
  async enableElevated() { return this.lhm.elevate(); }

  // Is the privileged sensor source attached, and if not, why not?
  sensorAccess() { return { available: this.lhm.available, error: this.lhm.lastError }; }

  async dispose() { /* LHM left running by design — it is elevated and reusable */ }
}

module.exports = { WindowsProvider };
