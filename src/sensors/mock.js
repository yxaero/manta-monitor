'use strict';
// Simulated provider (--sim flag), equivalent to the original sender's --sim.
// Clearly labeled in the UI; never used implicitly.
const walk = (v, amp, lo, hi) => Math.min(hi, Math.max(lo, v + (Math.random() - 0.5) * amp));

class MockProvider {
  constructor() {
    this.s = {
      cpu: 22, cput: 54, cpuw: 78, cpuc: 4.4,
      threads: Array.from({ length: 16 }, () => 10),
      gpu: 14, gput: 48, gpuhs: 57, gpuw: 96, gpuc: 2.31, vram: 6.2,
      mem: 23.4, swap: 0.4,
      dn: 2.1, up: 0.4, d0: 180, d0t: 44, d1: 60, d1t: 38,
    };
  }
  async init() {}
  async snapshot() {
    const s = this.s;
    s.cpu = walk(s.cpu, 14, 3, 99); s.cput = walk(s.cput, 3, 42, 92);
    s.cpuw = walk(s.cpuw, 16, 28, 210); s.cpuc = walk(s.cpuc, 0.3, 3.2, 5.7);
    s.threads = s.threads.map(v => walk(v, 34, 0, 100));
    s.gpu = walk(s.gpu, 16, 2, 99); s.gput = walk(s.gput, 3, 38, 84);
    s.gpuhs = Math.min(96, s.gput + 9 + Math.random() * 4);
    s.gpuw = walk(s.gpuw, 30, 25, 440); s.gpuc = walk(s.gpuc, 0.12, 0.4, 2.75);
    s.vram = walk(s.vram, 0.7, 3.1, 23.2);
    s.mem = walk(s.mem, 0.8, 12, 50); s.swap = walk(s.swap, 0.1, 0, 4.2);
    s.dn = walk(s.dn, 7, 0, 118); s.up = walk(s.up, 1.6, 0, 26);
    s.d0 = walk(s.d0, 220, 0, 3400); s.d0t = walk(s.d0t, 1.2, 36, 68);
    s.d1 = walk(s.d1, 90, 0, 1800); s.d1t = walk(s.d1t, 1, 34, 58);
    const r1 = v => Math.round(v * 10) / 10;
    return {
      simulated: true, lhm: true,
      host: {
        name: 'WORKSTATION', uptime: 4 * 86400 + 6 * 3600 + 12 * 60,
        cpuName: 'RYZEN 9 7950X', gpuName: 'RTX 4090', memLine: '64 GB DDR5-6000',
        threadCount: 16,
      },
      cpu: { load: r1(s.cpu), threads: s.threads.map(Math.round), temp: r1(s.cput), power: Math.round(s.cpuw), clock: r1(s.cpuc) },
      gpu: { load: r1(s.gpu), temp: r1(s.gput), hotspot: r1(s.gpuhs), power: Math.round(s.gpuw), clock: r1(s.gpuc), vramUsed: r1(s.vram), vramTotal: 24 },
      mem: { total: 64, used: r1(s.mem), cached: 11.2, free: r1(64 - s.mem - 11.2), swapUsed: r1(s.swap), swapTotal: 8 },
      disks: [
        { name: 'NVME0', temp: r1(s.d0t), read: r1(s.d0 * 0.6), write: r1(s.d0 * 0.4), usedPct: 70, capGB: 2000, smart: 'OK' },
        { name: 'NVME1', temp: r1(s.d1t), read: r1(s.d1), write: r1(s.d1 * 0.25), usedPct: 60, capGB: 1000, smart: 'OK' },
      ],
      net: [
        { name: 'ETH0', down: r1(s.dn), up: r1(s.up), speedMbit: 1000, state: 'up' },
        { name: 'WLAN0', down: 0, up: 0, speedMbit: null, state: 'down' },
      ],
      fps: { value: Math.round(100 - s.gpu / 3 + Math.random() * 8), ft: 9.4, low1: 71, name: 'GAME.EXE' },
      fpsSvc: true,
    };
  }
  async dispose() {}
}

module.exports = { MockProvider };
