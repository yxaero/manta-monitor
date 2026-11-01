'use strict';
// Simulated provider (--sim flag), equivalent to the original sender's --sim.
// Clearly labeled in the UI; never used implicitly.
//
// Sim-only knobs, read from the environment so the screenshot self-check can
// stage each state the panel has to draw:
//   MANTA_SIM_GPUS=2|1|0   how many GPUs the machine has (default 2)
//   MANTA_SIM_GPUS=dup     two identical RTX 3090s and a GPU that reports no
//                          name: the cards the panel must label #1 / #2 / GPU 3
//   MANTA_SIM_DUP_NAME=<s> with dup: the twins' name instead of the 3090's, e.g.
//                          'NVIDIA RTX PRO 6000 Blackwell Workstation Edition',
//                          a name long enough to be cut wherever it is shown
//   MANTA_SIM_THREADS=<n>  hardware threads (default 16; 1..512), e.g. 32 for
//                          a 7950X3D or 128 for a Threadripper's thread wall
//   MANTA_SIM_LEGACY=1     snapshot shaped like a pre-0.2 host: no gpus/gpuSel
//   MANTA_SIM_FANS=1       fans and whole-machine power, as the macOS and Linux
//                          hosts send them: the full view's POWER & COOLING
//   MANTA_SIM_FREEZE=1     no random walk, so two renders can be pixel-compared
const walk = (v, amp, lo, hi) => Math.min(hi, Math.max(lo, v + (Math.random() - 0.5) * amp));

// Two GPUs, the case milestone 2 is about: the integrated Radeon first, as a
// desktop driving its display from the iGPU lists it, then a discrete 3090.
// A one-GPU sim keeps only the 3090, i.e. the ordinary gaming desktop.
const SIM_GPUS = [
  { id: '/gpu-amd/0', name: 'AMD Radeon(TM) Graphics', vendor: 'amd', integrated: true, vramTotal: null },
  { id: '/gpu-nvidia/0', name: 'NVIDIA GeForce RTX 3090', vendor: 'nvidia', integrated: false, vramTotal: 24 },
];
// MANTA_SIM_GPUS=dup. Identical cards are why the setting keeps an id beside
// the name (protocol/gpus.md); a nameless entry is what a host sends for a
// GPU whose driver reports none.
const SIM_DUP_GPUS = [
  SIM_GPUS[1],
  { id: '/gpu-nvidia/1', name: 'NVIDIA GeForce RTX 3090', vendor: 'nvidia', integrated: false, vramTotal: 24 },
  { id: '/gpu-other/2', name: null, vendor: 'other', integrated: false, vramTotal: 8 },
];
const GPU_FIELDS = ['load', 'temp', 'hotspot', 'power', 'clock', 'vramUsed', 'vramTotal'];

// settings.mantaGpu as stored, read the way the Windows (GpuChoice.From), macOS
// (normalizeChoice) and Linux (normalize_choice) hosts read it: a choice needs
// a non-empty string id or name, so a hand-edited {} or {id:'', name:''} is
// Auto rather than a saved GPU that is missing forever.
function normalizeGpuChoice(v) {
  if (!v || typeof v !== 'object') return null;
  const id = typeof v.id === 'string' && v.id ? v.id : null;
  const name = typeof v.name === 'string' && v.name ? v.name : null;
  return id === null && name === null ? null : { id, name };
}

// protocol/gpus.md "Setting": the five-step resolution every host runs on every
// poll. `pick` is settings.mantaGpu: null for auto, else {id, name}.
function resolveGpu(gpus, pick) {
  pick = normalizeGpuChoice(pick);
  if (!gpus.length) return { index: -1, id: null, auto: !pick, missing: false };      // 5
  if (!pick) return { index: 0, id: gpus[0].id, auto: true, missing: false };       // 1
  let i = pick.id === null ? -1 : gpus.findIndex(g =>                              // 2
    g.id === pick.id && (pick.name === null || g.name === pick.name));
  if (i < 0 && pick.name !== null) {                                                // 3
    const named = gpus.map((g, j) => (g.name === pick.name ? j : -1)).filter(j => j >= 0);
    if (named.length === 1) i = named[0];
  }
  if (i >= 0) return { index: i, id: gpus[i].id, auto: false, missing: false };
  // 4: fall back to the first GPU but keep the saved choice, so the GPU is
  // picked again by itself when it comes back
  return { index: 0, id: gpus[0].id, auto: false, missing: true };
}

class MockProvider {
  constructor() {
    const n = Number.parseInt(process.env.MANTA_SIM_GPUS, 10);
    const dupName = (process.env.MANTA_SIM_DUP_NAME || '').trim();
    this.gpuDefs = process.env.MANTA_SIM_GPUS === 'dup'
      ? SIM_DUP_GPUS.map(d => (dupName && d.name ? { ...d, name: dupName } : d))
      : n === 0 ? [] : n === 1 ? SIM_GPUS.slice(1) : SIM_GPUS;
    const t = Number.parseInt(process.env.MANTA_SIM_THREADS, 10);
    this.threadCount = t >= 1 && t <= 512 ? t : 16;
    this.legacy = process.env.MANTA_SIM_LEGACY === '1';
    this.frozen = process.env.MANTA_SIM_FREEZE === '1';
    this.fans = process.env.MANTA_SIM_FANS === '1';
    this.gpuChoice = null;
    this.s = {
      cpu: 22, cput: 54, cpuw: 78, cpuc: 4.4,
      // a fixed spread rather than a flat 10, so a frozen frame still has a shape
      threads: Array.from({ length: this.threadCount }, (_, i) => [10, 34, 62, 18, 76, 8, 45, 27][i % 8]),
      gpu: 14, gput: 48, gpuhs: 57, gpuw: 96, gpuc: 2.31, vram: 6.2,
      igpu: 9, igput: 46, igpuw: 7.5, igpuc: 1.6, ivram: 0.9,
      mem: 23.4, swap: 0.4,
      dn: 2.1, up: 0.4, d0: 180, d0t: 44, d1: 60, d1t: 38,
    };
  }
  async init() {}
  // settings.mantaGpu, applied from the next snapshot on
  setGpuChoice(pick) { this.gpuChoice = normalizeGpuChoice(pick); }
  async snapshot() {
    const s = this.s;
    if (!this.frozen) {
      s.cpu = walk(s.cpu, 14, 3, 99); s.cput = walk(s.cput, 3, 42, 92);
      s.cpuw = walk(s.cpuw, 16, 28, 210); s.cpuc = walk(s.cpuc, 0.3, 3.2, 5.7);
      s.threads = s.threads.map(v => walk(v, 34, 0, 100));
      s.gpu = walk(s.gpu, 16, 2, 99); s.gput = walk(s.gput, 3, 38, 84);
      s.gpuhs = Math.min(96, s.gput + 9 + Math.random() * 4);
      s.gpuw = walk(s.gpuw, 30, 25, 440); s.gpuc = walk(s.gpuc, 0.12, 0.4, 2.75);
      s.vram = walk(s.vram, 0.7, 3.1, 23.2);
      s.igpu = walk(s.igpu, 10, 1, 60); s.igput = walk(s.igput, 2, 38, 72);
      s.igpuw = walk(s.igpuw, 3, 2, 28); s.igpuc = walk(s.igpuc, 0.15, 0.4, 2.2);
      s.ivram = walk(s.ivram, 0.2, 0.3, 2.5);
      s.mem = walk(s.mem, 0.8, 12, 50); s.swap = walk(s.swap, 0.1, 0, 4.2);
      s.dn = walk(s.dn, 7, 0, 118); s.up = walk(s.up, 1.6, 0, 26);
      s.d0 = walk(s.d0, 220, 0, 3400); s.d0t = walk(s.d0t, 1.2, 36, 68);
      s.d1 = walk(s.d1, 90, 0, 1800); s.d1t = walk(s.d1t, 1, 34, 58);
    }
    const r1 = v => Math.round(v * 10) / 10;
    const live = {
      '/gpu-amd/0': { load: r1(s.igpu), temp: r1(s.igput), hotspot: null, power: r1(s.igpuw), clock: r1(s.igpuc), vramUsed: r1(s.ivram) },
      '/gpu-nvidia/0': { load: r1(s.gpu), temp: r1(s.gput), hotspot: r1(s.gpuhs), power: Math.round(s.gpuw), clock: r1(s.gpuc), vramUsed: r1(s.vram) },
      // MANTA_SIM_GPUS=dup only: the twin idles at a fixed point, which is
      // enough to tell the two traces apart; the nameless GPU reads nothing
      '/gpu-nvidia/1': { load: 3, temp: 34, hotspot: 41, power: 21, clock: 0.21, vramUsed: 0.4 },
      '/gpu-other/2': { load: null, temp: null, hotspot: null, power: null, clock: null, vramUsed: null },
    };
    const gpus = this.gpuDefs.map(d => ({ ...d, ...live[d.id] }));
    const gpuSel = resolveGpu(gpus, this.gpuChoice);
    // `gpu` is the sent entry; with no GPU every field is null, id and name too
    const gpu = gpuSel.index >= 0 ? { ...gpus[gpuSel.index] }
      : Object.fromEntries(['id', 'name', 'vendor', 'integrated', ...GPU_FIELDS].map(k => [k, null]));
    const snap = {
      simulated: true, lhm: true,
      host: {
        name: 'WORKSTATION', uptime: 4 * 86400 + 6 * 3600 + 12 * 60,
        cpuName: 'RYZEN 9 7950X', gpuName: gpu.name, memLine: '64 GB DDR5-6000',
        threadCount: this.threadCount,
      },
      cpu: { load: r1(s.cpu), threads: s.threads.map(Math.round), temp: r1(s.cput), power: Math.round(s.cpuw), clock: r1(s.cpuc) },
      gpus, gpu, gpuSel,
      mem: { total: 64, used: r1(s.mem), cached: 11.2, free: r1(64 - s.mem - 11.2), swapUsed: r1(s.swap), swapTotal: 8 },
      disks: [
        { name: 'NVME0', temp: r1(s.d0t), read: r1(s.d0 * 0.6), write: r1(s.d0 * 0.4), usedPct: 70, capGB: 2000, smart: 'OK' },
        { name: 'NVME1', temp: r1(s.d1t), read: r1(s.d1), write: r1(s.d1 * 0.25), usedPct: 60, capGB: 1000, smart: 'OK' },
      ],
      net: [
        { name: 'ETH0', down: r1(s.dn), up: r1(s.up), speedMbit: 1000, state: 'up' },
        { name: 'WLAN0', down: 0, up: 0, speedMbit: null, state: 'down' },
      ],
      fps: { value: this.frozen ? 104 : Math.round(100 - s.gpu / 3 + Math.random() * 8), ft: 9.4, low1: 71, name: 'GAME.EXE' },
      fpsSvc: true,
    };
    if (this.fans) {
      snap.fans = [{ name: 'cpu fan', rpm: 1180 }, { name: 'chassis 1', rpm: 840 }];
      // the hosts' shape: whole machine, CPU package and the sent GPU
      snap.power = { system: Math.round(s.cpuw + s.gpuw + 40), cpu: Math.round(s.cpuw), gpu: gpu.power };
    }
    if (this.legacy) {
      // what a 0.1 host sent: one bare `gpu` and its name only in host.gpuName
      delete snap.gpus; delete snap.gpuSel;
      snap.gpu = Object.fromEntries(GPU_FIELDS.map(k => [k, gpu[k]]));
    }
    return snap;
  }
  async dispose() {}
}

module.exports = { MockProvider, resolveGpu, normalizeGpuChoice };
