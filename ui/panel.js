'use strict';
/* Manta Monitor panel logic — ported from the Claude Design prototype.
   The mock random-walk machine is replaced by real snapshots pushed from the
   main process. Absent sensors arrive as null and render as "—", never 0. */

const el = id => document.getElementById(id);
const set = (id, v) => { const e = el(id); if (e) e.textContent = v; };
const f1 = v => (v === null || v === undefined ? '—' : v.toFixed(1));
const f0 = v => (v === null || v === undefined ? '—' : String(Math.round(v)));
// Watts, at a precision that suits the part. A desktop CPU idles around 15 W
// and a whole number is right; Apple Silicon idles under 1 W and the Deck's APU
// near 1 W, where Math.round() prints "0" — indistinguishable from the "—" that
// means no sensor. Sub-10 W readings therefore keep one decimal.
const watt = v => (v === null || v === undefined ? '—'
  : Math.abs(v) < 10 ? (Math.round(v * 10) / 10).toFixed(1) : String(Math.round(v)));
const N = 44;                      // history depth (brief §8)

let S = null;                      // latest snapshot
let linkSt = { armed: false, connected: false };
let mode = 'compact', settingsOpen = false;
let sim = false, platform = 'win32';

// ── history ──────────────────────────────────────────────────────────────────
const H = {};
const hist = (k, v, n = N) => {
  if (v === null || v === undefined) v = (H[k] && H[k][H[k].length - 1]) || 0;
  (H[k] = H[k] || Array(n).fill(v)).push(v);   // seeded flat at first real value
  if (H[k].length > n) H[k].shift();
  return H[k];
};

// ── chart primitives (verbatim from the prototype) ───────────────────────────
const pts = (arr, w, h, lo, hi) => { const r = (hi - lo) || 1; return arr.map((v, i) => [i / (arr.length - 1) * w, h - 1 - ((v - lo) / r) * (h - 2)]); };
function area(fillEl, lineEl, arr, w, h, fixed) {
  if (!arr) return;
  const lo = fixed ? fixed[0] : Math.min(...arr), hi = fixed ? fixed[1] : Math.max(...arr);
  const P = pts(arr, w, h, lo, hi);
  const d = P.map(p => `${p[0].toFixed(1)},${p[1].toFixed(1)}`).join(' ');
  if (lineEl) lineEl.setAttribute('points', d);
  if (fillEl) fillEl.setAttribute('d', `M0,${h} L${d.replace(/ /g, ' L')} L${w},${h} Z`);
}
function mirror(fillEl, lineEl, arr, w, h, dir, cap) {
  if (!arr) return;
  const half = h / 2, ax = half;
  const P = arr.map((v, i) => [i / (arr.length - 1) * w, ax + dir * Math.min(1, v / cap) * (half - 1)]);
  const d = P.map(p => `${p[0].toFixed(1)},${p[1].toFixed(1)}`).join(' ');
  if (lineEl) lineEl.setAttribute('points', d);
  if (fillEl) fillEl.setAttribute('d', `M0,${ax} L${d.replace(/ /g, ' L')} L${w},${ax} Z`);
}
const CIRC = 2 * Math.PI * 13;
function setRing(id, frac, col, label) {
  const arc = el(id + '-a'), tx = el(id + '-t');
  if (!arc) return;
  arc.setAttribute('stroke-dasharray', CIRC.toFixed(1));
  arc.setAttribute('stroke-dashoffset', (CIRC * (1 - Math.max(0, Math.min(1, frac || 0)))).toFixed(1));
  arc.setAttribute('stroke', col);
  if (tx) { tx.textContent = label; tx.setAttribute('fill', col); }
}
const tempCol = (v, warn, bad) => v === null ? 'var(--faint)' : v >= bad ? 'var(--err)' : v >= warn ? 'var(--warn)' : 'var(--acc)';

// Thermal limits are a property of the silicon, not of the panel. 80/88 °C is
// right for a desktop x86 part and wrong everywhere else: Apple Silicon runs a
// ~110 °C Tjmax and sits in the high 90s under sustained load entirely by
// design, and the Deck's Van Gogh APU targets 95 °C. With the desktop numbers
// hardcoded, a healthy Mac or Deck showed a red CPU pill whenever it was busy.
const TEMP_LIMITS = {
  darwin: { cpu: [95, 103], gpu: [95, 103], hot: [100, 108] },
  linux:  { cpu: [90, 97],  gpu: [90, 97],  hot: [95, 103] },
  win32:  { cpu: [80, 88],  gpu: [78, 86],  hot: [88, 95] },
};
const tlim = k => (TEMP_LIMITS[platform] || TEMP_LIMITS.win32)[k];
function tpill(id, v, warn, bad, suffix) {
  const e = el(id); if (!e) return;
  if (v === null || v === undefined) {
    e.textContent = '—'; e.style.color = 'var(--faint)'; e.style.background = 'var(--raised)';
    return;
  }
  const col = v >= bad ? 'var(--err)' : v >= warn ? 'var(--warn)' : 'var(--ok)';
  e.textContent = Math.round(v) + (suffix || '°C');
  e.style.color = col;
  e.style.background = v >= bad ? 'var(--errF)' : v >= warn ? 'var(--warnF)' : 'var(--okPillF)';
}
// adaptive caps for range bars (floor keeps idle readable, never shrinks)
const capsSeen = {};
const cap = (k, v, floor) => {
  capsSeen[k] = Math.max(capsSeen[k] || floor, (v || 0) * 1.15);
  return capsSeen[k];
};

// ── FULL view markup, built from the actual hardware ─────────────────────────
const ringSvg = (id, k) => `<svg class="ring" width="38" height="38" viewBox="0 0 32 32"><circle cx="16" cy="16" r="13" fill="none" stroke="var(--raised)" stroke-width="3"></circle><circle id="${id}-a" cx="16" cy="16" r="13" fill="none" stroke="var(--acc)" stroke-width="3" stroke-linecap="butt" transform="rotate(-90 16 16)"></circle><text id="${id}-t" class="rl" x="16" y="15.5" text-anchor="middle" dominant-baseline="middle" fill="var(--acc)">—</text><text class="rk" x="16" y="23" text-anchor="middle">${k}</text></svg>`;
const traceSvg = (id, h, w) => `<svg style="width:100%;height:${h}px;display:block" viewBox="0 0 ${w} ${h}" preserveAspectRatio="none"><path id="${id}-f" class="fA" stroke="none"></path><polyline id="${id}-l" fill="none" stroke="var(--acc)" stroke-width="1.2"></polyline></svg>`;
const mirrorSvg = (id, h, w) => `<svg style="width:100%;height:${h}px;display:block" viewBox="0 0 ${w} ${h}" preserveAspectRatio="none"><path id="${id}r-f" class="fA" stroke="none"></path><path id="${id}w-f" class="fB" stroke="none"></path><polyline id="${id}r-l" fill="none" stroke="var(--acc)" stroke-width="1"></polyline><polyline id="${id}w-l" fill="none" stroke="var(--ok)" stroke-width="1"></polyline><line x1="0" y1="${h / 2}" x2="${w}" y2="${h / 2}" stroke="var(--border)" stroke-width=".5"></line></svg>`;
// Network rates live in MB/s, but ordinary traffic is a fraction of one — a
// fixed "MB/S" readout sat at 0.0 permanently. Switch to KB/s below 1 MB/s.
const fmtRate = v => (v === null || v === undefined || Number.isNaN(v)) ? '—'
  : (v < 1 ? Math.round(v * 1024) + ' KB/S' : (Math.round(v * 10) / 10).toFixed(1) + ' MB/S');
const drGrid = (...rows) => `<div class="drgrid">${rows.filter(Boolean).join('')}</div>`;
const drw = (n, v) => `<div class="dr wide"><span class="n">${n}</span><span class="v" data-v="${v}">—</span></div>`;
const dr = (n, v, bar) => `<div class="dr"><span class="n">${n}</span><span class="v" data-v="${v}">—</span>${bar ? `<span class="rowbar"><i data-bar="${bar}"></i></span>` : '<span></span>'}</div>`;
const sec = (id, title, sum, body) => `<section class="sec"><button class="sh" data-sec="${id}"><span class="cv"></span><span class="t">${title}</span><span class="s" data-s="${sum}">—</span></button><div class="sb" data-body="${id}">${body}</div></section>`;
const esc = s => String(s || '').replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

let hwSig = '';
// Collapsed sections persist per install. Renderer-local on purpose: it is a
// view preference, not something the Manta or the main process needs.
const collapsed = new Set((() => {
  try { return JSON.parse(localStorage.getItem('mm.collapsed') || '[]'); } catch (e) { return []; }
})());
const saveCollapsed = () => {
  try { localStorage.setItem('mm.collapsed', JSON.stringify([...collapsed])); } catch (e) {}
};
function hardwareSig(s) {
  return JSON.stringify([s.host.cpuName, s.host.gpuName, s.host.memLine, s.host.threadCount,
    s.gpu.vramTotal, s.disks.map(d => [d.name, d.capGB]), s.net.map(n => n.name),
    (s.fans || []).length, !!s.battery, !!(s.power && s.power.system !== null),
    s.cpu.eClock != null]);
}

// Fans and whole-machine power. Present on macOS (SMC) and on any future host
// that fills them; hosts that report neither omit the section entirely.
function powerSec(s) {
  const fans = s.fans || [];
  const hasSys = s.power && s.power.system !== null && s.power.system !== undefined;
  if (!fans.length && !hasSys) return '';
  const rows = drGrid(
    hasSys ? dr('SYSTEM TOTAL', 'psys', 'psys') : '',
    dr('CPU PACKAGE', 'pcpu', 'cpuw'),
    dr('GPU', 'pgpu', 'gpuw'),
    ...fans.map((f, i) => dr(esc(f.name.toUpperCase()), `fan${i}`, `fan${i}`)))
    + (fans.length ? '' : '<div class="pad snote">FANLESS — PASSIVELY COOLED</div>');
  return sec('pwr', 'POWER & COOLING', 'psys', rows);
}

function batterySec(s) {
  if (!s.battery) return '';
  return sec('bat', 'BATTERY', 'batp',
    `<div class="hero"><div><span class="hn" data-v="batN">—</span><span class="hu">% CHARGE</span></div>
      <div class="htr">${traceSvg('f-bat', 40, 120)}</div>
      ${ringSvg('r-bath', 'HLTH')}</div>`
    + drw('STATUS', 'batst')
    + drGrid(dr('TIME REMAINING', 'batrem'), dr('DRAW', 'batw', 'batw'),
             dr('HEALTH VS DESIGN', 'bath', 'bath'), dr('CYCLE COUNT', 'batc'),
             dr('TEMPERATURE', 'batt', 'batt')));
}

function buildFull(s) {
  const up = t => esc((t || '').toUpperCase());
  const gb = v => v === null ? '—' : (v >= 1000 ? (v / 1000).toFixed(1) + ' TB' : Math.round(v) + ' GB');
  const drives = s.disks.map((d, i) => {
    const usedTxt = d.usedPct !== null && d.capGB !== null
      ? `${(d.capGB * d.usedPct / 100 / 1000).toFixed(1)} / ${(d.capGB / 1000).toFixed(1)} TB · ${Math.round(d.usedPct)}%`
      : d.capGB !== null ? gb(d.capGB) : '—';
    return `<div class="drive"><div class="top"><span class="nm">${up(d.name)}</span><span class="cap">${usedTxt}</span></div>
      <div class="b"><i data-bar="d${i}used"></i></div>
      <div class="row2"><span>R <b data-v="d${i}r">—</b></span><span>W <b data-v="d${i}w">—</b></span><span class="tpill" id="d${i}t">—</span><span data-smart="${i}" class="tagdim">—</span></div>
      ${mirrorSvg('m-d' + i, 30, 120)}</div>`;
  }).join('');

  const ifaces = s.net.map((n, i) => {
    const live = n.state === 'up';
    return `<div class="iface"${i ? ' style="border-top:1px solid var(--border)"' : ''}><div><span class="nm"${live ? '' : ' style="color:var(--faint)"'}>${up(n.name)}</span>
      <div class="du">${live
        ? `<span>↓ <b data-v="n${i}d">—</b></span><span>↑ <b data-v="n${i}u">—</b></span>`
        : `<span style="color:var(--faint)">${n.state ? up(n.state) : 'DOWN'} · IDLE</span>`}</div></div>
      <svg style="width:116px;height:44px;display:block" viewBox="0 0 116 44" preserveAspectRatio="none">
        ${live ? `<path id="f-n${i}d-f" class="fA" stroke="none"></path><path id="f-n${i}u-f" class="fB" stroke="none"></path>
        <polyline id="f-n${i}d-l" fill="none" stroke="var(--acc)" stroke-width="1.1"></polyline>
        <polyline id="f-n${i}u-l" fill="none" stroke="var(--ok)" stroke-width="1.1"></polyline>` : ''}
        <line x1="0" y1="22" x2="116" y2="22" stroke="var(--border)" stroke-width=".5"></line>
      </svg></div>`;
  }).join('');

  el('view-full').innerHTML =
    sec('cpu', 'CPU' + (s.host.cpuName ? ' · ' + up(s.host.cpuName) : ''), 'cpu',
      `<div class="hero"><div><span class="hn" data-v="cpuN">—</span><span class="hu">LOAD %</span></div>
        <div class="htr">${traceSvg('f-cpu', 40, 120)}</div>
        ${ringSvg('r-cput', 'PKG')}${ringSvg('r-cpuw', 'WATT')}</div>`
      + `<div class="wallblk"><div class="wt"><span>${s.host.threadCount} THREADS</span><span data-v="thrmax">—</span></div><div class="wall" id="f-wall"></div></div>`
      + drGrid(dr('PACKAGE TEMP', 'cput', 'cput'), dr('PACKAGE POWER', 'cpuw', 'cpuw'),
               dr(s.cpu.eClock != null ? 'P-CORE CLOCK' : 'CORE CLOCK', 'cpuc', 'cpuc'),
               s.cpu.eClock != null ? dr('E-CORE CLOCK', 'cpue', 'cpue') : ''))

    + sec('gpu', 'GPU' + (s.host.gpuName ? ' · ' + up(s.host.gpuName) : ''), 'gpu',
      `<div class="hero"><div><span class="hn" data-v="gpuN">—</span><span class="hu">CORE %</span></div>
        <div class="htr">${traceSvg('f-gpu', 40, 120)}</div>
        ${ringSvg('r-gput', 'CORE')}${ringSvg('r-gpuhs', 'HOT')}</div>`
      + `<div class="pad"><div class="wt" style="display:flex;justify-content:space-between;margin-bottom:5px"><span style="font-family:var(--fm);font-size:7.5px;letter-spacing:.7px;color:var(--faint)">VRAM</span><span style="font-family:var(--fm);font-size:8.5px;font-weight:700" data-v="vramL">—</span></div>
        <div class="stack"><i data-bar="vram" style="background:var(--acc)"></i></div></div>`
      + drGrid(dr('BOARD POWER', 'gpuw', 'gpuw'), dr('CORE CLOCK', 'gpuc', 'gpuc'),
               dr(platform === 'darwin' ? 'FPS · DISPLAY' : 'FPS', 'fps', 'fps'),
               dr('1% LOW', 'fpslow'))
      + (platform === 'darwin' ? drw('FOREGROUND APP', 'fgapp') : '')
      + (platform === 'darwin'
          ? '<div class="pad snote">FULLSCREEN APPS DRIVE THE COMPOSITOR ALONE, SO THIS IS THEIR FRAME RATE. '
            + 'WINDOWED, IT IS THE WHOLE DISPLAY — MACOS EXPOSES NO PER-APP COUNTER.</div>'
          : ''))

    + sec('mem', 'MEMORY' + (s.host.memLine ? ' · ' + up(s.host.memLine) : ''), 'mem',
      `<div class="hero"><div><span class="hn" data-v="memN">—</span><span class="hu">GB USED</span></div>
        <div class="htr">${traceSvg('f-mem', 40, 120)}</div>
        ${ringSvg('r-memp', 'USED')}</div>`
      + `<div class="pad"><div class="stack"><i data-bar="mem" style="background:var(--acc)"></i><i data-bar="cache" style="background:var(--borderHi)"></i></div>
        <div class="leg"><span><em style="background:var(--acc)"></em>USED <b data-v="memL">—</b></span><span><em style="background:var(--borderHi)"></em>CACHED <b data-v="cacheL">—</b></span><span><em style="background:var(--raised)"></em>FREE <b data-v="freeL">—</b></span></div></div>`
      + dr('SWAP', 'swap', 'swap'))

    + sec('sto', 'STORAGE', 'disk', drives || '<div class="pad snote">NO DRIVES REPORTED — SENSOR SOURCE OFFLINE</div>')
    + sec('net', 'NETWORK', 'net', ifaces || '<div class="pad snote">NO ACTIVE INTERFACES</div>')
    + powerSec(s) + batterySec(s);

  // restore collapsed state — the full view is tall, and a section the user
  // shut should stay shut across restarts
  document.querySelectorAll('.sh').forEach(b => {
    if (!collapsed.has(b.dataset.sec)) return;
    const body = document.querySelector(`[data-body="${b.dataset.sec}"]`);
    if (body) { body.hidden = true; b.querySelector('.cv').classList.add('cl'); }
  });
  document.querySelectorAll('.sh').forEach(b => b.onclick = () => {
    const body = document.querySelector(`[data-body="${b.dataset.sec}"]`);
    const open = !body.hidden; body.hidden = open;
    b.querySelector('.cv').classList.toggle('cl', open);
    if (open) collapsed.add(b.dataset.sec); else collapsed.delete(b.dataset.sec);
    saveCollapsed();
    reportHeight();
  });
}

// ── sensor bookkeeping ───────────────────────────────────────────────────────
function countSensors(s) {
  let n = 0;
  const add = v => { if (v !== null && v !== undefined) n++; };
  [s.cpu.load, s.cpu.temp, s.cpu.power, s.cpu.clock].forEach(add);
  if (s.cpu.threads.length) n++;
  [s.gpu.load, s.gpu.temp, s.gpu.hotspot, s.gpu.power, s.gpu.clock, s.gpu.vramUsed].forEach(add);
  if (s.fps) n++;
  [s.mem.used, s.mem.cached, s.mem.swapUsed].forEach(add);
  s.disks.forEach(d => [d.temp, d.read, d.write, d.usedPct].forEach(add));
  s.net.forEach(nn => [nn.down, nn.up].forEach(add));
  return n;
}
const fmtUp = sec => {
  const d = Math.floor(sec / 86400), h = Math.floor(sec % 86400 / 3600), m = Math.floor(sec % 3600 / 60);
  return `UP ${d}D ${String(h).padStart(2, '0')}:${String(m).padStart(2, '0')}`;
};

// ── per-sample ingest ────────────────────────────────────────────────────────
let busiest = 0;
function ingest(s) {
  S = s;
  if (hardwareSig(s) !== hwSig) { hwSig = hardwareSig(s); buildFull(s); }
  renderSensorAccess();
  // busiest drive for the compact row (sticky-ish: only jump when clearly busier)
  let bi = busiest, best = -1;
  s.disks.forEach((d, i) => { const t = (d.read || 0) + (d.write || 0); if (t > best) { best = t; bi = i; } });
  busiest = Math.min(bi, Math.max(0, s.disks.length - 1));
  const bd = s.disks[busiest];

  hist('cpu', s.cpu.load); hist('gpu', s.gpu.load); hist('mem', s.mem.used);
  if (s.battery) hist('bat', s.battery.pct);
  hist('disk', bd ? (bd.read || 0) + (bd.write || 0) : null);
  s.disks.forEach((d, i) => { hist(`d${i}r`, d.read); hist(`d${i}w`, d.write); });
  const active = s.net[0];
  hist('dn', active ? active.down : null); hist('up', active ? active.up : null);
  s.net.forEach((nn, i) => { hist(`n${i}d`, nn.down); hist(`n${i}u`, nn.up); });
  render();
}

// ── render ───────────────────────────────────────────────────────────────────
function render() {
  if (!S) return;
  const s = S;
  const hostShort = (s.host.name || '—').toUpperCase().slice(0, 13);
  set('hostline', settingsOpen ? 'SETTINGS' :
    `${sim ? 'SIM · ' : ''}${hostShort} · ${fmtUp(s.host.uptime)} · ${countSensors(s)} SENSORS`);

  // ── compact ──
  set('c-cpu', f0(s.cpu.load)); set('c-cpuw', watt(s.cpu.power)); set('c-cpuc', f1(s.cpu.clock));
  tpill('c-cput', s.cpu.temp, ...tlim('cpu'));
  el('mt-cpu').style.width = (s.cpu.load || 0) + '%';

  set('c-gpu', f0(s.gpu.load)); set('c-gpuw', watt(s.gpu.power));
  set('c-vram', f1(s.gpu.vramUsed)); set('c-vramtot', s.gpu.vramTotal === null ? '—' : Math.round(s.gpu.vramTotal));
  tpill('c-gput', s.gpu.temp, ...tlim('gpu'));
  el('mt-gpu').style.width = (s.gpu.load || 0) + '%';
  el('c-fpsw').hidden = !s.fps;
  if (s.fps) set('c-fps', s.fps.value >= 255 ? '255+' : f0(s.fps.value));

  const mt = s.mem.total;
  set('c-mem', f1(s.mem.used)); set('c-memtot', f0(mt));
  set('c-memp', mt ? f0(s.mem.used / mt * 100) : '—');
  set('c-cache', f1(s.mem.cached)); set('c-swap', f1(s.mem.swapUsed));
  el('mt-mem').style.width = (mt ? s.mem.used / mt * 100 : 0) + '%';
  el('mt-cache').style.left = (mt ? s.mem.used / mt * 100 : 0) + '%';
  el('mt-cache').style.width = (mt && s.mem.cached ? s.mem.cached / mt * 100 : 0) + '%';

  const bd = s.disks[busiest];
  el('c-disklab').innerHTML = 'DISK<br>' + (s.disks.length ? 'DRIVE ' + busiest : '—');
  set('c-disk', bd ? f0((bd.read || 0) + (bd.write || 0)) : '—');
  tpill('c-diskt', bd ? bd.temp : null, 60, 70);
  set('c-diskcap', bd && bd.capGB !== null && bd.usedPct !== null
    ? `${(bd.capGB * bd.usedPct / 100 / 1000).toFixed(1)}/${(bd.capGB / 1000).toFixed(1)} TB` : '—');
  const sm = el('c-smart');
  if (bd && bd.smart === 'OK') { sm.textContent = 'SMART OK'; sm.className = 'tagok'; }
  else if (bd && bd.smart) { sm.textContent = 'SMART ' + bd.smart.toUpperCase(); sm.className = 'tagerr'; sm.style.color = 'var(--err)'; }
  else { sm.textContent = 'SMART —'; sm.className = 'tagdim'; }
  el('mt-disk').style.width = bd ? Math.min(100, ((bd.read || 0) + (bd.write || 0)) / 3400 * 100) + '%' : '0';

  const an = s.net[0];
  el('c-netlab').innerHTML = 'NET<br>' + (an ? an.name.toUpperCase().slice(0, 7) : '—');
  set('c-dn', an ? fmtRate(an.down).replace(/ (K|M)B\/S$/, '') : '—');
  set('c-dnu', an ? (an.down < 1 ? 'KB/S DOWN' : 'MB/S DOWN') : 'DOWN');
  set('c-up', an ? fmtRate(an.up) : '—');
  const linkMBs = an && an.speedMbit ? an.speedMbit / 8 : null;
  set('c-link', an && linkMBs
    ? `${an.speedMbit >= 950 ? (Math.round(an.speedMbit / 100) / 10) + ' GBIT' : Math.round(an.speedMbit) + ' MBIT'} LINK · ${f0((an.down || 0) / linkMBs * 100)}%` : '—');
  el('mt-net').style.width = an && linkMBs ? Math.min(100, (an.down || 0) / linkMBs * 100) + '%' : '0';

  const w = el('c-threads');
  const thr = s.cpu.threads;
  if (w.children.length !== thr.length) w.innerHTML = thr.map(() => '<i></i>').join('');
  thr.forEach((v, i) => { const b = w.children[i]; b.style.height = Math.max(2, v / 100 * 34) + 'px'; b.className = v > 70 ? 'hot' : ''; });

  area(el('sp-gpu-f'), el('sp-gpu'), H.gpu, 96, 34, [0, 100]);
  area(el('sp-mem-f'), el('sp-mem'), H.mem, 96, 34, [0, mt || 1]);
  area(el('sp-disk-f'), el('sp-disk'), H.disk, 96, 34, [0, 3400]);
  const ncap = Math.max(8, Math.max(...(H.dn || [0]), ...(H.up || [0])) * 1.12);
  mirror(el('sp-dn-f'), el('sp-dn'), H.dn, 96, 34, -1, ncap);
  mirror(el('sp-up-f'), el('sp-up'), H.up, 96, 34, 1, ncap);

  // ── full ──
  if (el('view-full').hidden) return;
  const vt = s.gpu.vramTotal;
  const V = {
    cpu: f0(s.cpu.load) + ' %', cpuN: f0(s.cpu.load),
    cput: s.cpu.temp === null ? '—' : f0(s.cpu.temp) + ' °C',
    cpuw: s.cpu.power === null ? '—' : watt(s.cpu.power) + ' W',
    cpuc: s.cpu.clock === null ? '—' : f1(s.cpu.clock) + ' GHz',
    cpue: s.cpu.eClock === null || s.cpu.eClock === undefined ? '—' : f1(s.cpu.eClock) + ' GHz',
    thrmax: thr.length ? 'PEAK ' + Math.max(...thr) + ' %' : '—',
    gpu: f0(s.gpu.load) + ' %', gpuN: f0(s.gpu.load),
    gpuw: s.gpu.power === null ? '—' : watt(s.gpu.power) + ' W',
    gpuc: s.gpu.clock === null ? '—' : f1(s.gpu.clock) + ' GHz',
    vramL: s.gpu.vramUsed === null ? '—' : `${f1(s.gpu.vramUsed)} / ${vt === null ? '—' : Math.round(vt)} GB`,
    fps: s.fps ? (s.fps.value >= 255 ? '255+' : f0(s.fps.value)) : '—',
    fgapp: s.fps && s.fps.app
      ? esc(s.fps.app.toUpperCase()) + (s.fps.fullscreen ? ' · FULLSCREEN' : ' · WINDOWED')
      : '—',
    fpslow: s.fps && s.fps.low1 !== undefined ? f0(s.fps.low1) : '—',
    mem: f1(s.mem.used) + ' GB', memN: f1(s.mem.used), memL: f1(s.mem.used) + ' GB',
    cacheL: s.mem.cached === null ? '—' : f1(s.mem.cached) + ' GB',
    freeL: f1(s.mem.free) + ' GB',
    swap: s.mem.swapUsed === null ? '—' : f1(s.mem.swapUsed) + ' GB',
    disk: bd ? f0((bd.read || 0) + (bd.write || 0)) + ' MB/S' : '—',
    net: an ? fmtRate(an.down) : '—',
  };
  if (s.power) {
    V.psys = s.power.system === null || s.power.system === undefined ? '—' : f1(s.power.system) + ' W';
    V.pcpu = s.power.cpu === null || s.power.cpu === undefined ? '—' : f1(s.power.cpu) + ' W';
    V.pgpu = s.power.gpu === null || s.power.gpu === undefined ? '—' : f1(s.power.gpu) + ' W';
  }
  (s.fans || []).forEach((f, i) => { V[`fan${i}`] = f.rpm === null ? '—' : f0(f.rpm) + ' RPM'; });
  const b = s.battery;
  if (b) {
    V.batN = b.pct === null ? '—' : f0(b.pct);
    V.batp = b.pct === null ? '—' : f0(b.pct) + ' %';
    V.batst = b.charging ? 'CHARGING' : b.external ? 'AC · NOT CHARGING' : 'ON BATTERY';
    V.batrem = b.minutes ? `${Math.floor(b.minutes / 60)}H ${String(Math.round(b.minutes % 60)).padStart(2, '0')}M` : '—';
    V.batw = b.power === null ? '—' : f1(b.power) + ' W';
    V.bath = b.health === null ? '—' : f1(b.health) + ' %';
    V.batc = b.cycles === null ? '—' : f0(b.cycles);
    V.batt = b.temp === null ? '—' : f1(b.temp) + ' °C';
  }
  s.disks.forEach((d, i) => {
    V[`d${i}r`] = d.read === null ? '—' : f1(d.read) + ' MB/S';
    V[`d${i}w`] = d.write === null ? '—' : f1(d.write) + ' MB/S';
  });
  s.net.forEach((nn, i) => {
    V[`n${i}d`] = fmtRate(nn.down); V[`n${i}u`] = fmtRate(nn.up);
  });
  document.querySelectorAll('#view-full [data-v]').forEach(e => { const v = V[e.dataset.v]; if (v !== undefined) e.textContent = v; });
  document.querySelectorAll('#view-full [data-s]').forEach(e => { const v = V[e.dataset.s]; if (v !== undefined) e.textContent = v; });

  const BAR = {
    cput: (s.cpu.temp || 0) / 100,
    cpuw: (s.cpu.power || 0) / cap('cpuw', s.cpu.power, 150),
    cpuc: (s.cpu.clock || 0) / cap('cpuc', s.cpu.clock, 5),
    cpue: (s.cpu.eClock || 0) / cap('cpue', s.cpu.eClock, 5),
    gpuw: (s.gpu.power || 0) / cap('gpuw', s.gpu.power, 250),
    gpuc: (s.gpu.clock || 0) / cap('gpuc', s.gpu.clock, 2.6),
    fps: s.fps ? (s.fps.value || 0) / cap('fps', s.fps.value, 60) : 0,
    vram: vt ? (s.gpu.vramUsed || 0) / vt : 0,
    mem: mt ? (s.mem.used || 0) / mt : 0,
    cache: mt && s.mem.cached ? s.mem.cached / mt : 0,
    swap: s.mem.swapTotal ? (s.mem.swapUsed || 0) / s.mem.swapTotal : 0,
    psys: s.power ? (s.power.system || 0) / cap('psys', s.power.system, 100) : 0,
    batw: b ? (b.power || 0) / cap('batw', b.power, 30) : 0,
    bath: b ? (b.health || 0) / 100 : 0,
    batt: b ? (b.temp || 0) / 60 : 0,
  };
  (s.fans || []).forEach((f, i) => { BAR[`fan${i}`] = (f.rpm || 0) / cap(`fan${i}`, f.rpm, 6000); });
  s.disks.forEach((d, i) => { BAR[`d${i}used`] = (d.usedPct || 0) / 100; });
  document.querySelectorAll('#view-full [data-bar]').forEach(e => { const f = BAR[e.dataset.bar]; if (f !== undefined) e.style.width = (Math.max(0, Math.min(1, f)) * 100) + '%'; });

  setRing('r-cput', s.cpu.temp === null ? 0 : (s.cpu.temp - 30) / 70, tempCol(s.cpu.temp, ...tlim('cpu')), s.cpu.temp === null ? '—' : f0(s.cpu.temp) + '°');
  setRing('r-cpuw', BAR.cpuw, 'var(--acc)', watt(s.cpu.power));
  setRing('r-gput', s.gpu.temp === null ? 0 : (s.gpu.temp - 30) / 70, tempCol(s.gpu.temp, ...tlim('gpu')), s.gpu.temp === null ? '—' : f0(s.gpu.temp) + '°');
  setRing('r-gpuhs', s.gpu.hotspot === null ? 0 : (s.gpu.hotspot - 30) / 70, tempCol(s.gpu.hotspot, ...tlim('hot')), s.gpu.hotspot === null ? '—' : f0(s.gpu.hotspot) + '°');
  if (b) setRing('r-bath', BAR.bath, b.health !== null && b.health < 80 ? 'var(--warn)' : 'var(--acc)',
                 b.health === null ? '—' : f0(b.health) + '%');
  setRing('r-memp', BAR.mem, 'var(--acc)', mt ? f0(s.mem.used / mt * 100) + '%' : '—');
  s.disks.forEach((d, i) => tpill(`d${i}t`, d.temp, 60, 70));
  document.querySelectorAll('#view-full [data-smart]').forEach(e => {
    const d = s.disks[+e.dataset.smart];
    if (d && d.smart === 'OK') { e.textContent = 'SMART OK'; e.className = 'tagok'; }
    else if (d && d.smart) { e.textContent = 'SMART ' + d.smart.toUpperCase(); e.style.color = 'var(--err)'; }
    else { e.textContent = 'SMART —'; e.className = 'tagdim'; }
  });

  const fw = el('f-wall');
  if (fw) {
    if (fw.children.length !== thr.length) fw.innerHTML = thr.map(() => '<i></i>').join('');
    thr.forEach((v, i) => { const b = fw.children[i]; b.style.height = Math.max(2, v / 100 * 34) + 'px'; b.className = v > 70 ? 'hot' : ''; });
  }
  area(el('f-cpu-f'), el('f-cpu-l'), H.cpu, 120, 40, [0, 100]);
  area(el('f-gpu-f'), el('f-gpu-l'), H.gpu, 120, 40, [0, 100]);
  area(el('f-mem-f'), el('f-mem-l'), H.mem, 120, 40, [0, mt || 1]);
  if (s.battery) area(el('f-bat-f'), el('f-bat-l'), H.bat, 120, 40, [0, 100]);
  s.disks.forEach((d, i) => {
    const c = Math.max(40, Math.max(...(H[`d${i}r`] || [0]), ...(H[`d${i}w`] || [0])) * 1.12);
    mirror(el(`m-d${i}r-f`), el(`m-d${i}r-l`), H[`d${i}r`], 120, 30, -1, c);
    mirror(el(`m-d${i}w-f`), el(`m-d${i}w-l`), H[`d${i}w`], 120, 30, 1, c);
  });
  s.net.forEach((nn, i) => {
    const c = Math.max(8, Math.max(...(H[`n${i}d`] || [0]), ...(H[`n${i}u`] || [0])) * 1.12);
    mirror(el(`f-n${i}d-f`), el(`f-n${i}d-l`), H[`n${i}d`], 116, 44, -1, c);
    mirror(el(`f-n${i}u-f`), el(`f-n${i}u-l`), H[`n${i}u`], 116, 44, 1, c);
  });
}

// ── views ────────────────────────────────────────────────────────────────────
function setMode(m, persist = true) {
  mode = m; settingsOpen = false;
  el('m-settings').setAttribute('aria-pressed', 'false');
  el('view-settings').hidden = true;
  el('m-compact').setAttribute('aria-pressed', String(m === 'compact'));
  el('m-full').setAttribute('aria-pressed', String(m === 'full'));
  el('view-compact').hidden = m !== 'compact';
  el('view-full').hidden = m !== 'full';
  if (persist) window.monitor.set('mode', m);
  render(); reportHeight();
}
function toggleSettings() {
  settingsOpen = !settingsOpen;
  el('m-settings').setAttribute('aria-pressed', String(settingsOpen));
  el('view-settings').hidden = !settingsOpen;
  el('view-compact').hidden = settingsOpen || mode !== 'compact';
  el('view-full').hidden = settingsOpen || mode !== 'full';
  el('m-compact').setAttribute('aria-pressed', String(!settingsOpen && mode === 'compact'));
  el('m-full').setAttribute('aria-pressed', String(!settingsOpen && mode === 'full'));
  render(); reportHeight();
}
el('m-settings').onclick = toggleSettings;
el('m-compact').onclick = () => setMode('compact');
el('m-full').onclick = () => setMode('full');

// ── footer switch / link status ──────────────────────────────────────────────
const sw = el('sw-manta');
function renderLink() {
  sw.setAttribute('aria-pressed', String(linkSt.armed));
  const n = linkSt.count || 0;
  set('sw-note', !linkSt.armed
    ? 'OFF · PAD DASHBOARD SHOWS ITS OWN TELEMETRY'
    : linkSt.connected
      ? (n > 1 ? `ON · STREAMING TO ${n} PADS AT 1 HZ` : 'ON · CPU · GPU · TEMP STREAMING AT 1 HZ')
      : 'ON · NO DEVICE — CONNECT MANTA BY USB (WIRED MODE)');
  // ids: "1A34:0833" per distinct connected device, reported by the host.
  const ids = (linkSt.ids || []).map(id => {
    const [v, p] = id.split(':');
    return `VID ${v} · PID ${p}`;
  }).join(' + ');
  set('link-dev', linkSt.connected
    ? `CONNECTED${n > 1 ? ' ×' + n : ''}${ids ? ' · ' + ids : ''}`
    : 'NOT FOUND · REQUIRES USB WIRED MODE');
}
let sensorAccessAt = 0;
let sensorAccess = null;        // {available, error} pushed from main
function renderSensorBanner() {
  const b = el('sensor-banner');
  if (!b) return;
  // Windows only: elevation is the one thing that unlocks these, and on macOS
  // and the Deck the same readings come from sources that need no such thing.
  const on = sensorAccess ? sensorAccess.available : (S && S.lhm);
  const waiting = !on && Date.now() - sensorAccessAt < 45000;
  b.hidden = platform !== 'win32' || !!on || sim;
  set('sensor-banner-text', waiting
    ? 'WAITING — ACCEPT THE ADMIN PROMPT…'
    : 'CPU TEMP, POWER AND CLOCKS NEED ADMIN');
  const go = el('sensor-banner-go');
  if (go) go.hidden = waiting;
  reportHeight();
}
const bannerGo = el('sensor-banner-go');
if (bannerGo) bannerGo.onclick = () => {
  sensorAccessAt = Date.now();
  renderSensorAccess();
  window.monitor.set('sensorAccess', true);
};

function renderSensorAccess() {
  if (platform !== 'win32') {   // elevation is a Windows concern only
    set('sensor-access', platform === 'darwin' ? 'SMC · NO ADMIN REQUIRED' : 'NOT APPLICABLE');
    el('sensor-enable').hidden = true;
    return;
  }
  const on = sensorAccess ? sensorAccess.available : (S && S.lhm);
  const waiting = !on && Date.now() - sensorAccessAt < 45000;
  set('sensor-access', on ? 'FULL · CPU TEMP & POWER LIVE'
    : waiting ? 'WAITING — ACCEPT THE ADMIN PROMPT…'
      : 'LIMITED — CPU TEMP & POWER SHOW "—"');
  el('sensor-enable').hidden = !!on || waiting || sim;
  renderSensorBanner();
}
el('sensor-enable').onclick = () => {
  sensorAccessAt = Date.now();
  renderSensorAccess();
  window.monitor.set('sensorAccess', true);
};

sw.onclick = () => { linkSt.armed = !linkSt.armed; renderLink(); window.monitor.set('send', linkSt.armed); };

// ── settings controls ────────────────────────────────────────────────────────
document.querySelectorAll('#poll button').forEach(b => b.onclick = () => {
  document.querySelectorAll('#poll button').forEach(x => x.setAttribute('aria-pressed', String(x === b)));
  window.monitor.set('pollMs', +b.dataset.ms);
});
// ── menu bar ────────────────────────────────────────────────────────────────
// Mirrors settings.menubar. Metrics are multi-select and ordered by the button
// order in the markup, which is the order they are drawn left to right.
let MB = { metrics: ['cpu'], graph: 'levels', text: true, ticks: true };
const pushMenubar = () => window.monitor.set('menubar', { ...MB });

function renderMenubar() {
  document.querySelectorAll('#mb-metrics button').forEach(b =>
    b.setAttribute('aria-pressed', String(MB.metrics.includes(b.dataset.m))));
  document.querySelectorAll('#mb-graph button').forEach(b =>
    b.setAttribute('aria-pressed', String(b.dataset.g === MB.graph)));
  const t = el('sw-mbtext');
  if (t) t.setAttribute('aria-pressed', String(!!MB.text));
  set('mbtext-note', (platform === 'darwin' ? 'NUMBERS · ' : 'TOOLTIP NUMBERS · ') +
                     (MB.text ? 'ON' : 'OFF'));
  const k = el('sw-mbticks');
  if (k) k.setAttribute('aria-pressed', String(!!MB.ticks));
  set('mbticks-note', '25/50/75 MARKS · ' + (MB.ticks ? 'ON' : 'OFF'));
}

// The same four controls, but the tray they drive is not the same object.
// macOS has a variable-width menu bar item that can carry live text beside the
// icon; the Windows notification area has a fixed square and no text at all, so
// the width claim would be false there and the numbers land in the hover
// tooltip instead. Reworded here rather than shipping a second settings markup.
function localizeMenubar() {
  const mac = platform === 'darwin';
  set('mb-title', mac ? 'MENU BAR' : 'TRAY');
  set('mb-note', mac
    ? 'LEVELS STAYS A FIXED SQUARE — COLUMNS THIN AS YOU ADD METRICS. BARS AND LINE SHOW HISTORY BUT GROW WIDER.'
    : 'THE TRAY ICON IS A FIXED SQUARE. LEVELS THINS ITS COLUMNS AS YOU ADD METRICS; BARS AND LINE STACK ONE BAND EACH. NUMBERS GO TO THE HOVER TOOLTIP.');
}

function initMenubar(m) {
  MB = { metrics: (m.metrics || ['cpu']).slice(), graph: m.graph || 'levels',
         text: m.text !== false, ticks: m.ticks !== false };
  renderMenubar();
}

document.querySelectorAll('#mb-metrics button').forEach(b => b.onclick = () => {
  const id = b.dataset.m;
  const on = MB.metrics.includes(id);
  // keep at least one: an empty menu bar item is unclickable
  if (on && MB.metrics.length === 1) return;
  MB.metrics = on ? MB.metrics.filter(x => x !== id)
    : [...document.querySelectorAll('#mb-metrics button')].map(x => x.dataset.m)
        .filter(x => x === id || MB.metrics.includes(x));
  renderMenubar(); pushMenubar();
});
document.querySelectorAll('#mb-graph button').forEach(b => b.onclick = () => {
  MB.graph = b.dataset.g; renderMenubar(); pushMenubar();
});
const swMbText = el('sw-mbtext');
if (swMbText) swMbText.onclick = () => { MB.text = !MB.text; renderMenubar(); pushMenubar(); };
const swMbTicks = el('sw-mbticks');
if (swMbTicks) swMbTicks.onclick = () => { MB.ticks = !MB.ticks; renderMenubar(); pushMenubar(); };

const swLogin = el('sw-login');
swLogin.onclick = () => {
  const on = swLogin.getAttribute('aria-pressed') !== 'true';
  swLogin.setAttribute('aria-pressed', String(on));
  set('login-note', 'AT LOGIN · ' + (on ? 'ON' : 'OFF'));
  window.monitor.set('launchAtLogin', on);
};

// ── theme (same base + accent model as the pad) ──────────────────────────────
const BASES = {
  oceanic: { bg: '#021D48', panel: '#04244F', panelHi: '#062A5A', raised: '#083166', border: '#123E7A', borderHi: '#2A5C9E', text: '#F2F5FA', dim: '#AEC4E0', faint: '#6E90BD', light: false },
  black: { bg: '#0A0A0A', panel: '#151515', panelHi: '#1F1F1F', raised: '#282828', border: '#2B2B2B', borderHi: '#484848', text: '#F2F2F2', dim: '#8F8F8F', faint: '#575757', light: false },
  white: { bg: '#F2F1ED', panel: '#E7E6E1', panelHi: '#DDDBD4', raised: '#D2D0C8', border: '#C4C2B9', borderHi: '#9C9A90', text: '#131313', dim: '#5C5B55', faint: '#93918A', light: true },
};
const ACCENTS = [
  { id: 'mono', name: 'MONO', sw: null }, { id: 'lime', name: 'LIME', sw: '#C8F135' },
  { id: 'orange', name: 'ORANGE', sw: '#FF7A1A' }, { id: 'red', name: 'RED', sw: '#FF3B47' },
  { id: 'blue', name: 'BLUE', sw: '#3AA0FF' }, { id: 'aqua', name: 'LAGOON', sw: '#34E2C4' },
  { id: 'violet', name: 'VIOLET', sw: '#A78BFF' }];
const rgbaOf = (h, a) => { const n = parseInt(h.slice(1), 16); return `rgba(${n >> 16 & 255},${n >> 8 & 255},${n & 255},${a})`; };
let TH = { base: 'oceanic', accent: 'lime' };
function applyTheme(persist = true) {
  const c = BASES[TH.base] || BASES.oceanic;
  const a = ACCENTS.find(x => x.id === TH.accent) || ACCENTS[1];
  const acc = a.sw || c.text;
  const onAcc = a.sw ? '#0A0A0A' : (c.light ? '#F2F1ED' : '#0A0A0A');
  const r = document.documentElement.style;
  Object.entries({ bg: c.bg, panel: c.panel, panelHi: c.panelHi, raised: c.raised, border: c.border, borderHi: c.borderHi, text: c.text, dim: c.dim, faint: c.faint })
    .forEach(([k, v]) => r.setProperty('--' + k, v));
  r.setProperty('--acc', acc); r.setProperty('--onAcc', onAcc);
  r.setProperty('--accF', rgbaOf(acc, c.light ? .22 : .17));
  r.setProperty('--accF2', rgbaOf(acc, c.light ? .16 : .12));
  r.setProperty('--okF', rgbaOf('#38D1BA', c.light ? .24 : .2));
  document.querySelectorAll('#bases button').forEach(b => b.setAttribute('aria-pressed', String(b.dataset.b === TH.base)));
  document.querySelectorAll('#accents button').forEach(b => b.setAttribute('aria-pressed', String(b.dataset.a === TH.accent)));
  const nm = el('accname'); if (nm) nm.textContent = a.name;
  if (persist) window.monitor.set('theme', { ...TH });
  render();
}
function buildBench() {
  el('bases').innerHTML = Object.keys(BASES).map(b => `<button data-b="${b}" aria-pressed="false">${b.toUpperCase()}</button>`).join('');
  el('accents').innerHTML = ACCENTS.map(a => `<button data-a="${a.id}" title="${a.name}" aria-pressed="false" style="background:${a.sw || 'var(--text)'}"></button>`).join('');
  document.querySelectorAll('#bases button').forEach(b => b.onclick = () => { TH.base = b.dataset.b; applyTheme(); });
  document.querySelectorAll('#accents button').forEach(b => b.onclick = () => { TH.accent = b.dataset.a; applyTheme(); });
}

// ── dragging ─────────────────────────────────────────────────────────────────
// Only the host can move the window, so the page just reports the press. Any
// press that lands on a control is left alone, or the buttons stop working.
const headEl = document.querySelector('.head');
if (headEl) headEl.addEventListener('mousedown', e => {
  if (e.button !== 0) return;
  if (e.target.closest('button, .seg, a, input')) return;
  if (window.monitor.drag) { e.preventDefault(); window.monitor.drag(); }
});

let pinned = false;
function renderPinned() {
  const b = el('m-unpin');
  if (b) b.hidden = !pinned;
  const n = el('notch');
  if (n) n.hidden = pinned;
  // Reserves the header room the close control sits in, so the gear does not
  // get pushed off the edge.
  el('drop').classList.toggle('pinned', pinned);
  reportHeight();
}
const unpinBtn = el('m-unpin');
if (unpinBtn) unpinBtn.onclick = () => window.monitor.set('pinned', false);

function applyPlacement(p) {
  if (!p) return;
  pinned = !!p.pinned;
  renderPinned();
  el('drop').classList.toggle('flip', p.notch === 'bottom');
  const notch = el('notch');
  const x = Math.max(18, Math.min(392 - 22, (p.notchX || 300) - 12 - 5));
  notch.style.right = 'auto'; notch.style.left = x + 'px';
}

// ── window sizing / placement ────────────────────────────────────────────────
let lastH = 0;
function reportHeight() {
  requestAnimationFrame(() => {
    const drop = el('drop');
    const head = drop.querySelector('.head'), foot = drop.querySelector('.foot');
    const view = settingsOpen ? el('view-settings') : el(`view-${mode}`);
    const h = 9 + head.offsetHeight + view.scrollHeight + foot.offsetHeight + 14;
    if (Math.abs(h - lastH) > 2) { lastH = h; window.monitor.resize(h); }
  });
}

// ── boot ─────────────────────────────────────────────────────────────────────
(async () => {
  buildBench();
  const init = await window.monitor.getInit();
  sim = init.simulated;
  platform = init.platform || 'win32';
  TH = { ...TH, ...(init.settings.theme || {}) };
  applyTheme(false);
  document.querySelectorAll('#poll button').forEach(b =>
    b.setAttribute('aria-pressed', String(+b.dataset.ms === init.settings.pollMs)));
  // Placement arrives with init as well as by event: on startup the host has
  // already decided where the panel sits before this handler exists.
  if (init.placement) applyPlacement(init.placement);
  localizeMenubar();
  // The fallback has to match the hosts' own defaults (src/settings.js and
  // win Settings.cs), or a first run with no saved block lights the wrong
  // graph button while the tray draws something else.
  initMenubar(init.settings.menubar || { metrics: ['cpu'], graph: 'levels', text: true, ticks: true });
  swLogin.setAttribute('aria-pressed', String(!!init.launchAtLogin));
  set('login-note', 'AT LOGIN · ' + (init.launchAtLogin ? 'ON' : 'OFF'));
  linkSt = init.link || linkSt;
  renderLink();
  if (init.latest) ingest(init.latest);
  setMode(init.settings.mode === 'full' ? 'full' : 'compact', false);

  window.monitor.onSample(ingest);
  window.monitor.onLink(st => { linkSt = st; renderLink(); });
  window.monitor.onSensorAccess(st => { sensorAccess = st; renderSensorAccess(); });
  // notch side + position follow where the panel opens relative to the tray
  window.monitor.onPlacement(applyPlacement);
})();
