'use strict';
// Manta FPS Service — runs as a Windows service (SYSTEM) via WinSW.
// Owns the PresentMon ETW capture (the one thing that needs elevation),
// aggregates per-process frame data, and streams it as NDJSON to local
// clients on 127.0.0.1:8086. Install once → the app never needs UAC for FPS.
//
// Architecture per data-collection.md §2.1: privileged service does ETW,
// unprivileged agent consumes over local IPC.
const { spawn } = require('child_process');
const net = require('net');
const path = require('path');

const PORT = 8086;
const HOST = '127.0.0.1';
const PRESENTMON = path.join(__dirname, 'bin', 'PresentMon.exe');
const PM_ARGS = [
  '--output_stdout', '--no_console_stats',
  '--session_name', 'MantaSysmon', '--stop_existing_session',
  '--v1_metrics',                       // stable msBetweenPresents column
  '--no_track_display', '--no_track_input', '--no_track_gpu',
];
const WINDOW_FPS_MS = 1000;             // avg fps over the last second
const WINDOW_LOW_MS = 4000;             // 1% low over the last 4 s
const BROADCAST_MS = 500;
const STALE_MS = 5000;

// logging must never take the service down if the log pipe breaks
process.stdout && process.stdout.on('error', () => {});
process.stderr && process.stderr.on('error', () => {});
const log = (...a) => console.error(new Date().toISOString(), ...a);

// ── per-process frame store ──────────────────────────────────────────────────
const procs = new Map();   // pid -> {name, frames: [{t, ft}]}

function addFrame(pid, name, ftMs) {
  let p = procs.get(pid);
  if (!p) { p = { name, frames: [] }; procs.set(pid, p); }
  p.frames.push({ t: Date.now(), ft: ftMs });
  if (p.frames.length > 2000) p.frames.splice(0, p.frames.length - 2000);
}

function summarize() {
  const now = Date.now();
  const out = [];
  for (const [pid, p] of procs) {
    const recent = p.frames.filter(f => now - f.t <= WINDOW_LOW_MS);
    if (!recent.length || now - p.frames[p.frames.length - 1].t > STALE_MS) {
      if (now - (p.frames[p.frames.length - 1] || { t: 0 }).t > STALE_MS) procs.delete(pid);
      continue;
    }
    const lastSec = recent.filter(f => now - f.t <= WINDOW_FPS_MS);
    if (lastSec.length < 2) continue;
    const avgFt = lastSec.reduce((a, f) => a + f.ft, 0) / lastSec.length;
    const sorted = recent.map(f => f.ft).sort((a, b) => a - b);
    const p99 = sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * 0.99))];
    out.push({
      pid, name: p.name,
      fps: Math.round(1000 / avgFt * 10) / 10,
      ft: Math.round(avgFt * 100) / 100,
      low1: Math.round(1000 / p99 * 10) / 10,
      n: recent.length,
    });
  }
  return out.sort((a, b) => b.fps - a.fps).slice(0, 24);
}

// ── PresentMon lifecycle ─────────────────────────────────────────────────────
let child = null, colApp = -1, colPid = -1, colFt = -1;
let recentExits = [];

function parseHeader(line) {
  const cols = line.split(',').map(c => c.trim().toLowerCase());
  colApp = cols.indexOf('application');
  colPid = cols.indexOf('processid');
  colFt = cols.findIndex(c => c === 'msbetweenpresents' || c === 'frametime');
  log('csv header parsed:', { colApp, colPid, colFt });
}

function startPresentMon() {
  log('starting PresentMon');
  child = spawn(PRESENTMON, PM_ARGS, { stdio: ['ignore', 'pipe', 'pipe'] });
  let buf = '';
  child.stdout.on('data', d => {
    buf += d;
    let i;
    while ((i = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, i).trim();
      buf = buf.slice(i + 1);
      if (!line) continue;
      if (/^application,/i.test(line)) { parseHeader(line); continue; }
      if (colFt < 0) continue;
      const f = line.split(',');
      const ft = parseFloat(f[colFt]);
      const pid = parseInt(f[colPid], 10);
      if (Number.isFinite(ft) && ft > 0 && Number.isFinite(pid)) addFrame(pid, f[colApp], ft);
    }
  });
  child.stderr.on('data', d => log('presentmon:', String(d).trim().slice(0, 300)));
  child.on('exit', code => {
    log('PresentMon exited', code);
    child = null;
    recentExits.push(Date.now());
    recentExits = recentExits.filter(t => Date.now() - t < 60000);
    setTimeout(startPresentMon, recentExits.length >= 5 ? 30000 : 3000);
  });
}

// ── NDJSON stream server ─────────────────────────────────────────────────────
const clients = new Set();
const server = net.createServer(sock => {
  clients.add(sock);
  sock.on('close', () => clients.delete(sock));
  sock.on('error', () => clients.delete(sock));
  sock.write(JSON.stringify({ ts: Date.now(), procs: summarize() }) + '\n');
});
server.listen(PORT, HOST, () => log(`listening on ${HOST}:${PORT}`));

setInterval(() => {
  // summarize() also purges dead PIDs — run it even with no clients so the
  // frame store cannot grow while the app is closed
  const snap = summarize();
  if (!clients.size) return;
  const msg = JSON.stringify({ ts: Date.now(), procs: snap }) + '\n';
  for (const c of clients) c.write(msg);
}, BROADCAST_MS);

process.on('exit', () => { try { child && child.kill(); } catch (e) {} });
process.on('SIGTERM', () => process.exit(0));
process.on('SIGINT', () => process.exit(0));

startPresentMon();
