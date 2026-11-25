'use strict';
/* Manta Monitor panel logic — ported from the Claude Design prototype.
   The mock random-walk machine is replaced by real snapshots pushed from the
   main process. Absent sensors arrive as null and render as "—", never 0. */

const el = id => document.getElementById(id);
// ── DOM writes ───────────────────────────────────────────────────────────────
// Each sample used to rewrite every figure, pill, bar and chart, changed or
// not. With the panel open on macOS, WebKit's WebContent process grew about
// 1 MB a minute at a 0.5 s poll and kept it, in step with those writes: a
// render() that wrote nothing stayed flat. Per-sample writes go through these,
// which leave a value the element already has alone; a new text goes into the
// element's own text node instead of a new node replacing it.
// Only when just digits change, though: WebKitGTK 2.54 lays out new node
// data but does not re-size an auto grid track around it, so BOARD POWER
// going from '89 W' to '105 W' wrapped in the old column and stayed on two
// lines. A new node is re-measured. The values in auto tracks (.drgrid,
// .dr.wide) are monospaced, so digits for digits cannot change their width.
const shape = s => s.replace(/[0-9]/g, '0');
function txt(e, v) {
  if (!e) return;
  v = v === null || v === undefined ? '' : String(v);
  const t = e.firstChild;
  if (t && t.nodeType === 3 && !t.nextSibling && shape(t.data) === shape(v)) { if (t.data !== v) t.data = v; }
  else if (e.textContent !== v) e.textContent = v;
}
const set = (id, v) => txt(el(id), v);
const attr = (e, k, v) => { if (e && e.getAttribute(k) !== v) e.setAttribute(k, v); };
const cls = (e, v) => { if (e.className !== v) e.className = v; };
const hide = (e, v) => { if (e.hidden !== v) e.hidden = v; };
// Compared with what was last written here, not read back: a browser returns
// a style in its own form ('33.333333333333336%' comes back as '33.3333%').
function sty(e, k, v) {
  const w = e.__sty || (e.__sty = {});
  if (w[k] !== v) { w[k] = v; e.style[k] = v; }
}
const f1 = v => (v === null || v === undefined ? '—' : v.toFixed(1));
const f0 = v => (v === null || v === undefined ? '—' : String(Math.round(v)));
// Watts, at a precision that suits the part. A desktop CPU idles around 15 W
// and a whole number is right; Apple Silicon idles under 1 W and the Deck's APU
// near 1 W, where Math.round() prints "0" — indistinguishable from the "—" that
// means no sensor. Sub-10 W readings therefore keep one decimal.
const watt = v => (v === null || v === undefined ? '—'
  : Math.abs(v) < 10 ? (Math.round(v * 10) / 10).toFixed(1) : String(Math.round(v)));
// VRAM totals, in GB. Whole numbers suit a discrete card (8, 12, 24), but an
// APU's carve-out is a fraction of one: the Windows host reports a Radeon
// iGPU's 512 MB as 0.5, which Math.round() printed as "1". Below 10 GB one
// decimal stays, minus a trailing ".0", so an 8 GB card still reads 8.
const gbT = v => (v === null || v === undefined ? '—'
  : v < 10 ? String(Math.round(v * 10) / 10) : String(Math.round(v)));
// A drive's fill as "used<sep>capacity unit". TB to one decimal suits desktop
// drives, but a small Linux box's 30 GB disk read "0.0 / 0.0 TB": below
// 1000 GB (the threshold buildFull's gb() uses) both figures are in GB.
function capTxt(capGB, usedPct, sep) {
  const used = capGB * usedPct / 100;
  return capGB >= 1000
    ? `${(used / 1000).toFixed(1)}${sep}${(capGB / 1000).toFixed(1)} TB`
    : `${used < 10 ? used.toFixed(1) : Math.round(used)}${sep}${Math.round(capGB)} GB`;
}
const N = 44;                     // history depth (brief §8)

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
  attr(lineEl, 'points', d);
  attr(fillEl, 'd', `M0,${h} L${d.replace(/ /g, ' L')} L${w},${h} Z`);
}
function mirror(fillEl, lineEl, arr, w, h, dir, cap) {
  if (!arr) return;
  const half = h / 2, ax = half;
  const P = arr.map((v, i) => [i / (arr.length - 1) * w, ax + dir * Math.min(1, v / cap) * (half - 1)]);
  const d = P.map(p => `${p[0].toFixed(1)},${p[1].toFixed(1)}`).join(' ');
  attr(lineEl, 'points', d);
  attr(fillEl, 'd', `M0,${ax} L${d.replace(/ /g, ' L')} L${w},${ax} Z`);
}
const CIRC = 2 * Math.PI * 13;
function setRing(id, frac, col, label) {
  const arc = el(id + '-a'), tx = el(id + '-t');
  if (!arc) return;
  attr(arc, 'stroke-dasharray', CIRC.toFixed(1));
  attr(arc, 'stroke-dashoffset', (CIRC * (1 - Math.max(0, Math.min(1, frac || 0)))).toFixed(1));
  attr(arc, 'stroke', col);
  // The arc is a stroke and keeps the accent itself; the reading is text, so
  // it takes the accent's text shade (--accT, see applyTheme). warn / err are
  // already text colours on every base.
  if (tx) { txt(tx, label); attr(tx, 'fill', col === 'var(--acc)' ? 'var(--accT)' : col); }
}
// Per-thread load bars, `room` px wide. A bar is never narrower than 2 px, so
// at the usual 2 px gaps a wall holds (room + 2) / 4 bars - 24 in the compact
// row's 96 px column - and at 1 px gaps (.dense) (room + 1) / 3, which is the
// 32 a 7950X3D needs. Past that, neighbouring threads share a bar showing the
// busiest of them: a pegged thread still shows, and no thread runs past the
// column and off the card's edge.
function drawWall(w, thr, room) {
  const g = Math.max(1, Math.ceil(thr.length / Math.max(1, Math.floor((room + 1) / 3))));
  const cols = [];
  for (let i = 0; i < thr.length; i += g) cols.push(Math.max(...thr.slice(i, i + g)));
  w.classList.toggle('dense', cols.length > Math.floor((room + 2) / 4));
  if (w.children.length !== cols.length) w.innerHTML = cols.map(() => '<i></i>').join('');
  cols.forEach((v, i) => { const b = w.children[i]; sty(b, 'height', Math.max(2, v / 100 * 34) + 'px'); cls(b, v > 70 ? 'hot' : ''); });
}
const tempCol = (v, warn, bad) => v == null ? 'var(--faint)' : v >= bad ? 'var(--err)' : v >= warn ? 'var(--warn)' : 'var(--acc)';

// Thermal limits are a property of the silicon, not of the panel. 80/88 °C is
// right for a desktop x86 part and wrong everywhere else: Apple Silicon runs a
// ~110 °C Tjmax and sits in the high 90s under sustained load entirely by
// design, and the Deck's Van Gogh APU targets 95 °C. With the desktop numbers
// hardcoded, a healthy Mac or Deck showed a red CPU pill whenever it was busy.
const TEMP_LIMITS = {
  darwin: { cpu: [95, 103], gpu: [95, 103], hot: [100, 108] },
  deck:   { cpu: [90, 97],  gpu: [90, 97],  hot: [95, 103] },
  win32:  { cpu: [80, 88],  gpu: [78, 86],  hot: [88, 95] },
};
// Linux is no longer only the Deck: the native Linux host runs on ordinary
// desktops, whose x86 parts have the same limits they have under Windows. The
// Deck's APU is recognised by its own CPU name (LCD 0405, OLED 0932) instead.
const DECK_APU = /\bCustom APU 0(405|932)\b/i;
const tlim = k => (platform === 'darwin' ? TEMP_LIMITS.darwin
  : platform === 'linux' && S && DECK_APU.test(S.host.cpuName || '') ? TEMP_LIMITS.deck
    : TEMP_LIMITS.win32)[k];
function tpill(id, v, warn, bad, suffix) {
  const e = el(id); if (!e) return;
  if (v === null || v === undefined) {
    txt(e, '—'); sty(e, 'color', 'var(--faint)'); sty(e, 'background', 'var(--raised)');
    return;
  }
  const col = v >= bad ? 'var(--err)' : v >= warn ? 'var(--warn)' : 'var(--ok)';
  txt(e, Math.round(v) + (suffix || '°C'));
  sty(e, 'color', col);
  sty(e, 'background', v >= bad ? 'var(--errF)' : v >= warn ? 'var(--warnF)' : 'var(--okPillF)');
}
// A drive's SMART tag: red while it reports a fault, and plain again once it
// stops (the red used to stay on after a recovery).
function smartTag(e, d) {
  const bad = !!(d && d.smart && d.smart !== 'OK');
  txt(e, d && d.smart ? 'SMART ' + d.smart.toUpperCase() : 'SMART —');
  cls(e, !d || !d.smart ? 'tagdim' : bad ? 'tagerr' : 'tagok');
  sty(e, 'color', bad ? 'var(--err)' : '');
}
// adaptive caps for range bars (floor keeps idle readable, never shrinks)
const capsSeen = {};
const cap = (k, v, floor) => {
  capsSeen[k] = Math.max(capsSeen[k] || floor, (v || 0) * 1.15);
  return capsSeen[k];
};

// ── FULL view markup, built from the actual hardware ─────────────────────────
const ringSvg = (id, k) => `<svg class="ring" width="38" height="38" viewBox="0 0 32 32"><circle cx="16" cy="16" r="13" fill="none" stroke="var(--raised)" stroke-width="3"></circle><circle id="${id}-a" cx="16" cy="16" r="13" fill="none" stroke="var(--acc)" stroke-width="3" stroke-linecap="butt" transform="rotate(-90 16 16)"></circle><text id="${id}-t" class="rl" x="16" y="15.5" text-anchor="middle" dominant-baseline="middle" fill="var(--accT)">—</text><text class="rk" x="16" y="23" text-anchor="middle">${k}</text></svg>`;
const traceSvg = (id, h, w) => `<svg style="width:100%;height:${h}px;display:block" viewBox="0 0 ${w} ${h}" preserveAspectRatio="none"><path id="${id}-f" class="fA" stroke="none"></path><polyline id="${id}-l" fill="none" stroke="var(--acc)" stroke-width="1.2"></polyline></svg>`;
const mirrorSvg = (id, h, w) => `<svg style="width:100%;height:${h}px;display:block" viewBox="0 0 ${w} ${h}" preserveAspectRatio="none"><path id="${id}r-f" class="fA" stroke="none"></path><path id="${id}w-f" class="fB" stroke="none"></path><polyline id="${id}r-l" fill="none" stroke="var(--acc)" stroke-width="1"></polyline><polyline id="${id}w-l" fill="none" stroke="var(--ok)" stroke-width="1"></polyline><line x1="0" y1="${h / 2}" x2="${w}" y2="${h / 2}" stroke="var(--border)" stroke-width=".5"></line></svg>`;
// Network rates live in MB/s, but ordinary traffic is a fraction of one — a
// fixed "MB/S" readout sat at 0.0 permanently. Switch to KB/s below 1 MB/s.
const fmtRate = v => (v === null || v === undefined || Number.isNaN(v)) ? '—'
  : (v < 1 ? Math.round(v * 1024) + ' KB/S' : (Math.round(v * 10) / 10).toFixed(1) + ' MB/S');
const drGrid = (...rows) => `<div class="drgrid">${rows.filter(Boolean).join('')}</div>`;
const drw = (n, v) => `<div class="dr wide"><span class="n">${n}</span><span class="v" data-v="${v}">—</span></div>`;
// `ord`: a GPU's "#n", kept clear of the name's ellipsis (labHtml)
const dr = (n, v, bar, ord) => `<div class="dr"><span class="n${ord ? ' nf' : ''}">${ord ? labHtml('nt', n, ord) : n}</span><span class="v" data-v="${v}">—</span>${bar ? `<span class="rowbar"><i data-bar="${bar}"></i></span>` : '<span></span>'}</div>`;
// `ord` ("#2") sits outside the ellipsis of the title, so a long name that
// gets cut still shows which of two identical cards this is.
const sec = (id, title, sum, body, tag, ord) => `<section class="sec"><button class="sh" data-sec="${id}"><span class="cv"></span><span class="t">${title}</span>${ord ? `<span class="ord">${ord}</span>` : ''}${tag ? '<span class="mtag">MANTA</span>' : ''}<span class="s" data-s="${sum}">—</span></button><div class="sb" data-body="${id}">${body}</div></section>`;
const esc = s => String(s || '').replace(/[&<>"]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));

// ── GPUs (protocol/gpus.md) ──────────────────────────────────────────────────
// Every GPU is shown; exactly one (gpuSel.index) is the one the pad receives.
// GV is the latest snapshot's GPU list in one shape, whichever host sent it.
let GV = null;
function gpuView(s) {
  // A host that predates the list (the legacy Electron build) sends only
  // `gpu`, which is a one-entry list named by host.gpuName.
  const listed = Array.isArray(s.gpus);
  const real = listed ? s.gpus : [Object.assign({ id: null, name: s.host.gpuName || null }, s.gpu)];
  // No GPU at all still gets one row of dashes: that is what the panel always
  // showed for an absent GPU, and the compact layout keeps its shape.
  const list = real.length ? real : [Object.assign({ id: null, name: null }, s.gpu)];
  const sel = (listed && s.gpuSel) || {};
  const L = gpuLabels(list);
  return {
    list, count: real.length, multi: real.length > 1,
    // -1 (no GPU) still points at the placeholder row, which carries the FPS
    index: sel.index >= 0 && sel.index < list.length ? sel.index : 0,
    hasSel: !!(listed && s.gpuSel), auto: sel.auto !== false, missing: !!sel.missing,
    short: L.short, head: L.head, ord: L.ord, named: L.named,
  };
}
// The tag line and the settings picker are a few dozen monospace characters
// wide, and a vendor's full name is mostly vendor: "NVIDIA GeForce RTX 3090"
// says RTX 3090. A family word goes only when a model still follows it
// ("Radeon RX 7900 XTX" -> RX 7900 XTX); "AMD Radeon(TM) Graphics" is all
// family and stays RADEON GRAPHICS.
function shortGpu(name) {
  let n = String(name || '').trim();
  // lspci style, "Advanced Micro Devices, Inc. [AMD/ATI] Navi 31 [Radeon RX
  // 7900 XT/7900 XTX]": the last bracket is the name people know
  const br = n.match(/\[([^\]]+)\]\s*$/);
  if (br) n = br[1];
  n = n.replace(/\((?:tm|r|c)\)|[™®©]/gi, ' ').replace(/\s+/g, ' ').trim()
    .replace(/^(?:nvidia(?: corporation)?|advanced micro devices,? inc\.?|amd|ati|intel(?: corporation)?|apple)\s+/i, '')
    .replace(/^(?:geforce|radeon)\s+(?=(?:rtx|gtx|gt|mx|rx|pro|titan|vega|vii)\b)/i, '');
  const tail = n.match(/^(.*\d.*?)\s+(?:graphics|gpu)$/i);   // "Arc A770 Graphics" -> ARC A770
  if (tail) n = tail[1];
  return (n || String(name || '').trim()).toUpperCase();
}
// Two identical cards must still be told apart: #1, #2 follow system order,
// and a GPU with no name is GPU n. Every view names a card from these - the
// compact row, the picker, the footer, and the full view's section title and
// POWER row - so one card never goes by two names.
//   short[i]  the short label ("PRO W5700X #2", "GPU 3")
//   head[i]   short[i] without its "#n" ("PRO W5700X", "GPU 3")
//   ord[i]    its "#n" when the short name is shared, else ''
//   named[i]  false for a GPU with no (or a blank) name
// Wherever a label can be cut, head and ord are drawn apart (labHtml) so the
// name gives way and the "#n" stays: twins differ only in that "#n", and a
// long workstation name ("RTX PRO 6000 BLACKWELL WORKSTATION EDITION") cut as
// one string lost it first.
function gpuLabels(list) {
  const base = list.map(g => (g.name ? shortGpu(g.name) : ''));
  const ord = base.map((b, i) => (!b || base.filter(x => x === b).length < 2 ? ''
    : '#' + (base.slice(0, i).filter(x => x === b).length + 1)));
  const head = base.map((b, i) => b || 'GPU ' + (i + 1));
  return {
    short: head.map((h, i) => (ord[i] ? h + ' ' + ord[i] : h)),
    head, ord, named: base.map(b => !!b),
  };
}
// A label (escaped HTML) whose "#n" survives truncation: `cls` is the span
// that shrinks and ellipsises, .ord sits beside it and never shrinks. The
// container lays them out (display:flex). No ord, no second span.
const labHtml = (cls, text, ord) => `<span class="${cls}">${text}</span>`
  + (ord ? `<span class="ord">${ord}</span>` : '');
// History follows the card, not the slot: when a GPU vanishes the next one
// moves up an index but keeps its own trace.
const gk = (g, i) => 'gpu:' + (g.id != null ? g.id : '#' + i);

// One compact row per GPU: the markup the single static row used to be, with
// the index on every id. The name and MANTA tag ride on the big-number line
// and stay hidden on a one-GPU machine, which therefore looks exactly as before.
const gpuRowHtml = i => `<div class="row gpurow"><div class="lab">GPU<br>CORE</div><div>`
  + `<div class="big"><span class="n" id="c-gpu${i}">—</span><span class="u">%</span>`
  + `<span class="gn" id="c-gn${i}" hidden><span class="gnm" id="c-gnm${i}"></span><span class="ord" id="c-gord${i}" hidden></span><span class="mtag" id="c-gtag${i}" hidden>MANTA</span></span></div>`
  + `<div class="facts"><span class="tpill" id="c-gput${i}">—</span><span>VRAM <b id="c-vram${i}">—</b>/<span id="c-vramtot${i}">—</span></span><span><b id="c-gpuw${i}">—</b> W</span><span id="c-fpsw${i}" hidden>FPS <b id="c-fps${i}">—</b></span></div>`
  + `<div class="meter"><i id="mt-gpu${i}" style="width:0"></i></div></div>`
  + `<svg style="width:96px;height:34px;display:block" viewBox="0 0 96 34" preserveAspectRatio="none"><path id="sp-gpu${i}-f" class="fA" stroke="none"></path><polyline id="sp-gpu${i}" fill="none" stroke="var(--acc)" stroke-width="1.2"></polyline></svg></div>`;
let gpuRowSig = null;
function buildGpuRows(G) {
  const sig = JSON.stringify([G.list.map(g => [g.id, g.name]), G.multi]);
  if (sig === gpuRowSig) return false;
  gpuRowSig = sig;
  document.querySelectorAll('#view-compact .gpurow').forEach(r => r.remove());
  el('c-memrow').insertAdjacentHTML('beforebegin', G.list.map((g, i) => gpuRowHtml(i)).join(''));
  G.list.forEach((g, i) => {
    // the name ellipsises, its "#n" beside it does not (gpuLabels)
    set('c-gnm' + i, G.head[i]);
    set('c-gord' + i, G.ord[i]);
    el('c-gord' + i).hidden = !G.ord[i];
    const gn = el('c-gn' + i);
    gn.hidden = !G.multi;
    gn.title = g.name || '';
  });
  buildGpuPick(G);
  return true;
}

// Settings > MANTA LINK > GPU. A vertical list, not a segmented row: GPU
// names do not fit side by side in the ~300px the settings values get.
let gpuPick = null;      // settings.mantaGpu as this panel last knew it
let gpuPickAt = 0;       // a click the host has not reflected in a sample yet
const gpuMeta = g => (g.integrated ? 'INTEGRATED'
  : g.vramTotal != null ? gbT(g.vramTotal) + ' GB' : '');
function buildGpuPick(G) {
  const box = el('gpu-pick');
  if (!box) return;
  // AUTO names the first GPU, "#1" included when it has a twin
  box.innerHTML = `<button data-gi="-1" aria-pressed="false" title="${esc(G.list[0].name)}"><span class="gpn">`
    + labHtml('gpt', 'AUTO · ' + esc(G.head[0]), esc(G.ord[0])) + '</span><span class="gpm">FIRST GPU</span></button>'
    + G.list.map((g, i) => `<button data-gi="${i}" aria-pressed="false" title="${esc(g.name)}"><span class="gpn">${labHtml('gpt', esc(G.head[i]), esc(G.ord[i]))}</span><span class="gpm">${gpuMeta(g)}</span></button>`).join('');
  box.querySelectorAll('button').forEach(b => b.onclick = () => pickGpu(+b.dataset.gi));
}
// The contract's resolution (steps 1-4), run here only to show a click at
// once; the host's own answer, gpuSel, takes over with the next sample.
// -1 = AUTO, i = that GPU, null = the saved one is not present.
function resolvePick(p, list) {
  // Read the way every host reads the setting: a choice needs a non-empty
  // id or name, so a hand-edited {} or {id:'', name:''} is AUTO, not missing.
  const id = p && typeof p.id === 'string' && p.id ? p.id : null;
  const name = p && typeof p.name === 'string' && p.name ? p.name : null;
  if (id === null && name === null) return -1;
  const byId = id !== null ? list.findIndex(g => g.id === id && (name === null || g.name === name)) : -1;
  if (byId >= 0) return byId;
  const byName = name === null ? [] : list.map((g, i) => (g.name === name ? i : -1)).filter(i => i >= 0);
  return byName.length === 1 ? byName[0] : null;
}
function pickGpu(gi) {
  if (!GV) return;
  const g = GV.list[gi];
  gpuPick = gi < 0 || !g ? null : { id: g.id, name: g.name };
  gpuPickAt = Date.now();
  renderGpuPick();
  window.monitor.set('mantaGpu', gpuPick);
}
function renderGpuPick() {
  const G = GV, row = el('gpu-pick-row'), miss = el('gpu-pick-miss');
  if (!G || !row) return;
  // Nothing to choose on one GPU - unless a saved choice is missing: with the
  // other card gone for good, AUTO is the only way back from that note short
  // of editing settings.json. Picking AUTO hides the row again.
  const show = G.multi || (G.count === 1 && G.missing);
  let moved = row.hidden === show;
  hide(row, !show);
  const local = resolvePick(gpuPick, G.list);
  const live = !G.hasSel ? local : G.auto ? -1 : G.missing ? null : G.index;
  // Polls are up to 2 s apart and the host applies a choice on the next one,
  // so the sample after a click can still show the old GPU. Hold the click
  // until the host agrees, or long enough that it evidently will not.
  if (gpuPickAt && (live === local || Date.now() - gpuPickAt > 4000)) gpuPickAt = 0;
  const on = gpuPickAt ? local : live;
  document.querySelectorAll('#gpu-pick button').forEach(b =>
    attr(b, 'aria-pressed', String(+b.dataset.gi === on)));
  // The hints follow every sample, not just a rebuild: a runtime-suspended
  // dGPU (Linux blanks all its fields) only learns its VRAM size on waking,
  // and that alone does not rebuild the picker. Index 0 is AUTO's own hint.
  el('gpu-pick').querySelectorAll('.gpm').forEach((e, j) => {
    const g = j && G.list[j - 1];
    if (g) txt(e, gpuMeta(g));
  });
  // Whenever a saved choice is not honoured and some GPU is sent instead. The
  // usual way a saved GPU goes missing is a two-GPU machine losing one (eGPU
  // unplugged, driver reset), which leaves one GPU: that is the case the
  // picker above stays up for. Hidden while a click waits for the host.
  const lost = G.count > 0 && G.missing && !gpuPickAt;
  if (miss.hidden === lost) moved = true;
  hide(miss, !lost);
  if (lost) set('gpu-pick-miss-t', 'SAVED GPU NOT FOUND · SENDING ' + G.short[0]);
  if (moved) reportHeight();
}

let hwSig = '';
// Collapsed sections persist per install. Renderer-local on purpose: it is a
// view preference, not something the Manta or the main process needs.
const collapsed = new Set((() => {
  try { return JSON.parse(localStorage.getItem('mm.collapsed') || '[]'); } catch (e) { return []; }
})());
const saveCollapsed = () => {
  try { localStorage.setItem('mm.collapsed', JSON.stringify([...collapsed])); } catch (e) {}
};
// The GPU list is part of the layout: a GPU appearing, vanishing or being
// renamed rebuilds the view, and so does a new choice of which one is sent,
// because the FPS rows and the MANTA tag move with it.
function hardwareSig(s) {
  return JSON.stringify([s.host.cpuName, s.host.memLine, s.host.threadCount,
    GV.list.map(g => [g.id, g.name, g.vramTotal]), GV.index,
    // an interface's state picks its markup (traces when up, "DOWN · IDLE"
    // otherwise), so a cable plugged in or pulled has to rebuild it too
    s.disks.map(d => [d.name, d.capGB]), s.net.map(n => [n.name, n.state || null]),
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
    // the sent GPU, as everywhere a single GPU figure is shown, by the label
    // its own section and compact row carry (a nameless one is just GPU n)
    dr(!GV.multi ? 'GPU' : (GV.named[GV.index] ? 'GPU · ' : '') + esc(GV.head[GV.index]),
      'pgpu', 'gpuw', GV.multi ? esc(GV.ord[GV.index]) : ''),
    ...fans.map((f, i) => dr(esc(f.name.toUpperCase()), `fan${i}`, `fan${i}`)))
    // An SMC with no fans is a fanless Mac. A Linux hwmon tree with none only
    // means no fan sensor is exposed, which is common on boxes that have fans.
    + (fans.length ? '' : platform === 'darwin'
      ? '<div class="pad snote">FANLESS — PASSIVELY COOLED</div>'
      : '<div class="pad snote">NO FAN SENSORS REPORTED</div>');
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
      ? `${capTxt(d.capGB, d.usedPct, ' / ')} · ${Math.round(d.usedPct)}%`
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

    // One section per GPU, keyed g0, g1... The first keeps the section id
    // 'gpu' so a collapse saved before there was a list still applies. FPS is
    // system-wide and shown once, in the section of the GPU the pad receives.
    // With 2+ GPUs the title names the card the way the compact row and the
    // picker do: identical cards get their #1/#2, a nameless one is GPU n.
    + GV.list.map((g, i) => {
      const k = 'g' + i, sent = i === GV.index;
      const title = !GV.multi ? 'GPU' + (GV.named[i] ? ' · ' + up(g.name) : '')
        : GV.named[i] ? 'GPU · ' + up(g.name) : 'GPU ' + (i + 1);
      return sec(i ? 'gpu' + i : 'gpu', title, k,
        `<div class="hero"><div><span class="hn" data-v="${k}N">—</span><span class="hu">CORE %</span></div>
          <div class="htr">${traceSvg('f-' + k, 40, 120)}</div>
          ${ringSvg(`r-${k}t`, 'CORE')}${ringSvg(`r-${k}hs`, 'HOT')}</div>`
        + `<div class="pad"><div class="wt" style="display:flex;justify-content:space-between;margin-bottom:5px"><span style="font-family:var(--fm);font-size:7.5px;letter-spacing:.7px;color:var(--faint)">VRAM</span><span style="font-family:var(--fm);font-size:8.5px;font-weight:700" data-v="${k}vramL">—</span></div>
          <div class="stack"><i data-bar="${k}vram" style="background:var(--acc)"></i></div></div>`
        + drGrid(dr('BOARD POWER', k + 'w', k + 'w'), dr('CORE CLOCK', k + 'c', k + 'c'),
                 sent ? dr(platform === 'darwin' ? 'FPS · DISPLAY' : 'FPS', 'fps', 'fps') : '',
                 sent ? dr('1% LOW', 'fpslow') : '')
        + (sent && platform === 'darwin' ? drw('FOREGROUND APP', 'fgapp') : '')
        + (sent && platform === 'darwin'
            ? '<div class="pad snote">FULLSCREEN APPS DRIVE THE COMPOSITOR ALONE, SO THIS IS THEIR FRAME RATE. '
              + 'WINDOWED, IT IS THE WHOLE DISPLAY — MACOS EXPOSES NO PER-APP COUNTER.</div>'
            : ''),
        GV.multi && sent, GV.multi ? GV.ord[i] : '');
    }).join('')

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
  GV.list.forEach(g => [g.load, g.temp, g.hotspot, g.power, g.clock, g.vramUsed].forEach(add));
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
  GV = gpuView(s);
  // Either rebuild can change the panel's height: a GPU row coming or going,
  // and in the full view a drive or interface appearing, or a new sent GPU
  // moving the FPS rows into or out of a collapsed section. The Windows admin
  // banner happens to re-report every sample; Linux and macOS have no banner,
  // so without this their window kept the old height. reportHeight() reports
  // only a height that changed, so a rebuild that moved nothing costs nothing.
  let rebuilt = false;
  if (hardwareSig(s) !== hwSig) { hwSig = hardwareSig(s); buildFull(s); rebuilt = true; }
  if (buildGpuRows(GV)) rebuilt = true;
  if (rebuilt) reportHeight();
  renderSensorAccess();
  renderLink();
  // busiest drive for the compact row (sticky-ish: only jump when clearly busier)
  let bi = busiest, best = -1;
  s.disks.forEach((d, i) => { const t = (d.read || 0) + (d.write || 0); if (t > best) { best = t; bi = i; } });
  busiest = Math.min(bi, Math.max(0, s.disks.length - 1));
  const bd = s.disks[busiest];

  // H.gpu stays the sent GPU, like every other single-GPU figure; each GPU
  // also keeps its own trace for its row and section.
  hist('cpu', s.cpu.load); hist('gpu', s.gpu && s.gpu.load); hist('mem', s.mem.used);
  GV.list.forEach((g, i) => hist(gk(g, i), g.load));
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
  sty(el('mt-cpu'), 'width', (s.cpu.load || 0) + '%');

  const G = GV;
  G.list.forEach((g, i) => {
    set('c-gpu' + i, f0(g.load)); set('c-gpuw' + i, watt(g.power));
    set('c-vram' + i, f1(g.vramUsed)); set('c-vramtot' + i, gbT(g.vramTotal));
    tpill('c-gput' + i, g.temp, ...tlim('gpu'));
    sty(el('mt-gpu' + i), 'width', (g.load || 0) + '%');
    // FPS is system-wide: shown once, on the row whose GPU the pad shows
    const sent = i === G.index;
    hide(el('c-fpsw' + i), !s.fps || !sent);
    if (s.fps && sent) set('c-fps' + i, s.fps.value >= 255 ? '255+' : f0(s.fps.value));
    hide(el('c-gtag' + i), !(G.multi && sent));
    area(el(`sp-gpu${i}-f`), el(`sp-gpu${i}`), H[gk(g, i)], 96, 34, [0, 100]);
  });
  renderGpuPick();

  const mt = s.mem.total;
  set('c-mem', f1(s.mem.used)); set('c-memtot', f0(mt));
  set('c-memp', mt ? f0(s.mem.used / mt * 100) : '—');
  set('c-cache', f1(s.mem.cached)); set('c-swap', f1(s.mem.swapUsed));
  sty(el('mt-mem'), 'width', (mt ? s.mem.used / mt * 100 : 0) + '%');
  sty(el('mt-cache'), 'left', (mt ? s.mem.used / mt * 100 : 0) + '%');
  sty(el('mt-cache'), 'width', (mt && s.mem.cached ? s.mem.cached / mt * 100 : 0) + '%');

  const bd = s.disks[busiest];
  set('c-diskdrv', s.disks.length ? 'DRIVE ' + busiest : '—');
  set('c-disk', bd ? f0((bd.read || 0) + (bd.write || 0)) : '—');
  tpill('c-diskt', bd ? bd.temp : null, 60, 70);
  set('c-diskcap', bd && bd.capGB !== null && bd.usedPct !== null ? capTxt(bd.capGB, bd.usedPct, '/') : '—');
  smartTag(el('c-smart'), bd);
  sty(el('mt-disk'), 'width', bd ? Math.min(100, ((bd.read || 0) + (bd.write || 0)) / 3400 * 100) + '%' : '0');

  const an = s.net[0];
  set('c-netif', an ? an.name.toUpperCase().slice(0, 7) : '—');
  set('c-dn', an ? fmtRate(an.down).replace(/ (K|M)B\/S$/, '') : '—');
  set('c-dnu', an ? (an.down < 1 ? 'KB/S DOWN' : 'MB/S DOWN') : 'DOWN');
  set('c-up', an ? fmtRate(an.up) : '—');
  const linkMBs = an && an.speedMbit ? an.speedMbit / 8 : null;
  set('c-link', an && linkMBs
    ? `${an.speedMbit >= 950 ? (Math.round(an.speedMbit / 100) / 10) + ' GBIT' : Math.round(an.speedMbit) + ' MBIT'} LINK · ${f0((an.down || 0) / linkMBs * 100)}%` : '—');
  sty(el('mt-net'), 'width', an && linkMBs ? Math.min(100, (an.down || 0) / linkMBs * 100) + '%' : '0');

  const thr = s.cpu.threads;
  // the compact wall's column is a fixed 96 px (.row's third track); read
  // while the compact view is hidden, clientWidth is 0
  drawWall(el('c-threads'), thr, 96);

  area(el('sp-mem-f'), el('sp-mem'), H.mem, 96, 34, [0, mt || 1]);
  area(el('sp-disk-f'), el('sp-disk'), H.disk, 96, 34, [0, 3400]);
  const ncap = Math.max(8, Math.max(...(H.dn || [0]), ...(H.up || [0])) * 1.12);
  mirror(el('sp-dn-f'), el('sp-dn'), H.dn, 96, 34, -1, ncap);
  mirror(el('sp-up-f'), el('sp-up'), H.up, 96, 34, 1, ncap);

  // ── full ──
  if (el('view-full').hidden) return;
  const V = {
    cpu: f0(s.cpu.load) + ' %', cpuN: f0(s.cpu.load),
    cput: s.cpu.temp === null ? '—' : f0(s.cpu.temp) + ' °C',
    cpuw: s.cpu.power === null ? '—' : watt(s.cpu.power) + ' W',
    cpuc: s.cpu.clock === null ? '—' : f1(s.cpu.clock) + ' GHz',
    cpue: s.cpu.eClock === null || s.cpu.eClock === undefined ? '—' : f1(s.cpu.eClock) + ' GHz',
    thrmax: thr.length ? 'PEAK ' + Math.max(...thr) + ' %' : '—',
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
  G.list.forEach((g, i) => {
    const k = 'g' + i;
    V[k] = f0(g.load) + ' %'; V[k + 'N'] = f0(g.load);
    V[k + 'w'] = g.power == null ? '—' : watt(g.power) + ' W';
    V[k + 'c'] = g.clock == null ? '—' : f1(g.clock) + ' GHz';
    V[k + 'vramL'] = g.vramUsed == null ? '—' : `${f1(g.vramUsed)} / ${gbT(g.vramTotal)} GB`;
  });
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
  document.querySelectorAll('#view-full [data-v]').forEach(e => { const v = V[e.dataset.v]; if (v !== undefined) txt(e, v); });
  document.querySelectorAll('#view-full [data-s]').forEach(e => { const v = V[e.dataset.s]; if (v !== undefined) txt(e, v); });

  const BAR = {
    cput: (s.cpu.temp || 0) / 100,
    cpuw: (s.cpu.power || 0) / cap('cpuw', s.cpu.power, 150),
    cpuc: (s.cpu.clock || 0) / cap('cpuc', s.cpu.clock, 5),
    cpue: (s.cpu.eClock || 0) / cap('cpue', s.cpu.eClock, 5),
    // the sent GPU, for the single GPU row under POWER & COOLING
    gpuw: s.gpu ? (s.gpu.power || 0) / cap('gpuw', s.gpu.power, 250) : 0,
    fps: s.fps ? (s.fps.value || 0) / cap('fps', s.fps.value, 60) : 0,
    mem: mt ? (s.mem.used || 0) / mt : 0,
    cache: mt && s.mem.cached ? s.mem.cached / mt : 0,
    swap: s.mem.swapTotal ? (s.mem.swapUsed || 0) / s.mem.swapTotal : 0,
    psys: s.power ? (s.power.system || 0) / cap('psys', s.power.system, 100) : 0,
    batw: b ? (b.power || 0) / cap('batw', b.power, 30) : 0,
    bath: b ? (b.health || 0) / 100 : 0,
    batt: b ? (b.temp || 0) / 60 : 0,
  };
  G.list.forEach((g, i) => {
    const k = 'g' + i;
    BAR[k + 'w'] = (g.power || 0) / cap(k + 'w', g.power, 250);
    BAR[k + 'c'] = (g.clock || 0) / cap(k + 'c', g.clock, 2.6);
    BAR[k + 'vram'] = g.vramTotal ? (g.vramUsed || 0) / g.vramTotal : 0;
  });
  (s.fans || []).forEach((f, i) => { BAR[`fan${i}`] = (f.rpm || 0) / cap(`fan${i}`, f.rpm, 6000); });
  s.disks.forEach((d, i) => { BAR[`d${i}used`] = (d.usedPct || 0) / 100; });
  document.querySelectorAll('#view-full [data-bar]').forEach(e => { const f = BAR[e.dataset.bar]; if (f !== undefined) sty(e, 'width', (Math.max(0, Math.min(1, f)) * 100) + '%'); });

  setRing('r-cput', s.cpu.temp === null ? 0 : (s.cpu.temp - 30) / 70, tempCol(s.cpu.temp, ...tlim('cpu')), s.cpu.temp === null ? '—' : f0(s.cpu.temp) + '°');
  setRing('r-cpuw', BAR.cpuw, 'var(--acc)', watt(s.cpu.power));
  G.list.forEach((g, i) => {
    setRing(`r-g${i}t`, g.temp == null ? 0 : (g.temp - 30) / 70, tempCol(g.temp, ...tlim('gpu')), g.temp == null ? '—' : f0(g.temp) + '°');
    setRing(`r-g${i}hs`, g.hotspot == null ? 0 : (g.hotspot - 30) / 70, tempCol(g.hotspot, ...tlim('hot')), g.hotspot == null ? '—' : f0(g.hotspot) + '°');
  });
  if (b) setRing('r-bath', BAR.bath, b.health !== null && b.health < 80 ? 'var(--warn)' : 'var(--acc)',
                 b.health === null ? '—' : f0(b.health) + '%');
  setRing('r-memp', BAR.mem, 'var(--acc)', mt ? f0(s.mem.used / mt * 100) + '%' : '—');
  s.disks.forEach((d, i) => tpill(`d${i}t`, d.temp, 60, 70));
  document.querySelectorAll('#view-full [data-smart]').forEach(e => smartTag(e, s.disks[+e.dataset.smart]));

  const fw = el('f-wall');
  if (fw) drawWall(fw, thr, fw.clientWidth || 362);
  area(el('f-cpu-f'), el('f-cpu-l'), H.cpu, 120, 40, [0, 100]);
  G.list.forEach((g, i) => area(el(`f-g${i}-f`), el(`f-g${i}-l`), H[gk(g, i)], 120, 40, [0, 100]));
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
  attr(sw, 'aria-pressed', String(linkSt.armed));
  const n = linkSt.count || 0;
  // With 2+ GPUs "GPU" alone is ambiguous: name the one the pad is getting.
  const gi = GV && GV.multi ? GV.index : -1;
  const head = gi >= 0 ? GV.head[gi] : null, ord = gi >= 0 ? GV.ord[gi] : '';
  // Why the pad cannot be written to, when the host knows: Linux reports a
  // pad it lacks permission for (no udev rule) even while sending is off, and
  // Windows a failed open or write. Left in the host's case - it names device
  // paths and a command to run, which upper case would make wrong to type.
  const err = typeof linkSt.error === 'string' ? linkSt.error.trim() : '';
  // [lead, keep]: the footer clips to one line, at its end. With twins the
  // "#n" is all that tells them apart, so the note splits after the GPU's
  // name: the name ellipsises, its "#n" and whatever follows always show.
  const [lead, keep] = !linkSt.armed
    ? ['OFF · PAD DASHBOARD SHOWS ITS OWN TELEMETRY', '']
    : linkSt.connected
      ? (n > 1 ? [`ON · STREAMING TO ${n} PADS AT 1 HZ${head ? ' · ' + head : ''}`, ord]
        : ord ? [`ON · CPU · ${head}`, `${ord} · TEMP STREAMING AT 1 HZ`]
          : [`ON · CPU · ${head || 'GPU'} · TEMP STREAMING AT 1 HZ`, ''])
      : [err ? 'ON · ' + err : 'ON · NO DEVICE — CONNECT MANTA BY USB (WIRED MODE)', ''];
  const note = keep ? lead + ' ' + keep : lead;
  const ne = el('sw-note'), nk = JSON.stringify([lead, keep]);
  if (ne.dataset.k !== nk) {
    ne.dataset.k = nk;
    ne.classList.toggle('split', !!keep);
    if (keep) ne.innerHTML = labHtml('nt', esc(lead), esc(keep));
    else ne.textContent = note;
    ne.title = note;                    // the whole note, for what is clipped
  }
  // ids: "1A34:0833" per distinct connected device, reported by the host.
  const ids = (linkSt.ids || []).map(id => {
    const [v, p] = id.split(':');
    return `VID ${v} · PID ${p}`;
  }).join(' + ');
  // With an error a "connected" pad is only one the host can see: Linux counts
  // a pad it may not open while sending is off, so it is FOUND, not CONNECTED.
  // The reason wraps here, and a browser breaks lines after a hyphen, which
  // split Linux's "install.sh --udev" into "--" and "udev": a word joiner
  // after each hyphen inside a word keeps a flag in one piece.
  const dev = err
    ? (linkSt.connected ? `FOUND${ids ? ' · ' + ids : ''} · ` : '') + err.replace(/-(?=\S)/g, '-\u2060')
    : linkSt.connected
      ? `CONNECTED${n > 1 ? ' ×' + n : ''}${ids ? ' · ' + ids : ''}`
      : 'NOT FOUND · REQUIRES USB WIRED MODE';
  const d = el('link-dev');
  if (d && d.textContent !== dev) {
    d.textContent = dev;
    reportHeight();                     // an error can wrap onto a second line
  }
}
let sensorAccessAt = 0;
let sensorAccess = null;        // {available, error, elevated?, driver?} pushed from main
// Already elevated with no driver: admin is not what is missing, so saying
// "NEED ADMIN" sends the user round in a circle. The native Windows host sends
// elevated/driver; the Electron one does not, and keeps the old wording.
function driverIsWhatsMissing() {
  return !!sensorAccess && sensorAccess.elevated === true && sensorAccess.driver === false;
}
function renderSensorBanner() {
  const b = el('sensor-banner');
  if (!b) return;
  // Windows only: elevation is the one thing that unlocks these, and on macOS
  // and the Deck the same readings come from sources that need no such thing.
  const on = sensorAccess ? sensorAccess.available : (S && S.lhm);
  const waiting = !on && Date.now() - sensorAccessAt < 45000;
  hide(b, platform !== 'win32' || !!on || sim);
  set('sensor-banner-text', waiting
    ? 'WAITING — ACCEPT THE ADMIN PROMPT…'
    : driverIsWhatsMissing() ? 'CPU TEMP, POWER AND CLOCKS NEED PAWNIO'
      : 'CPU TEMP, POWER AND CLOCKS NEED ADMIN');
  const go = el('sensor-banner-go');
  if (go) hide(go, waiting);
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
    set('sensor-access', platform === 'darwin' ? 'SMC · NO ADMIN REQUIRED'
      : platform === 'linux' ? 'HWMON / SYSFS · NO ADMIN PROMPT' : 'NOT APPLICABLE');
    hide(el('sensor-enable'), true);
    return;
  }
  const on = sensorAccess ? sensorAccess.available : (S && S.lhm);
  const waiting = !on && Date.now() - sensorAccessAt < 45000;
  set('sensor-access', on ? 'FULL · CPU TEMP & POWER LIVE'
    : waiting ? 'WAITING — ACCEPT THE ADMIN PROMPT…'
      : 'LIMITED — CPU TEMP & POWER SHOW "—"');
  hide(el('sensor-enable'), !!on || waiting || sim);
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
  set('mbtext-note', (platform === 'win32' ? 'TOOLTIP NUMBERS · ' : 'NUMBERS · ') +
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
// Linux is a third object again: an AppIndicator with a fixed icon and a text
// label, so GRAPH and SCALE (which shape a drawn icon) have nothing to act on
// and go; SHOW and VALUES pick the label's text. Whether a label is drawn at
// all is up to the desktop (GNOME's AppIndicator extension does, others may
// not), so the note promises no more than that. With no tray at all - the
// host runs as a plain window and says init.tray === false - the whole group
// would configure an icon nobody sees, and is hidden.
function localizeMenubar(tray) {
  const mac = platform === 'darwin', linux = platform === 'linux';
  set('mb-title', mac ? 'MENU BAR' : 'TRAY');
  el('mb-grp').hidden = tray === false;
  el('mb-graph-row').hidden = linux;
  el('mb-ticks-row').hidden = linux;
  set('mb-note', mac
    ? 'LEVELS STAYS A FIXED SQUARE — COLUMNS THIN AS YOU ADD METRICS. BARS AND LINE SHOW HISTORY BUT GROW WIDER.'
    : linux
      ? 'THE SELECTED METRICS SHOW AS TEXT BESIDE THE TRAY ICON, WHERE YOUR DESKTOP DRAWS INDICATOR TEXT.'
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
// The status colours (ok / warn / err) belong to the base too. The pad's teal,
// amber and red read at 5-11:1 on the dark bases but at 1.3-2.5:1 on WHITE's
// panel, where the "saved GPU not found" note, the temperature pills and the
// admin banner all but vanished. WHITE takes darker shades of the same hues:
// about 5.3:1 on its panel, and still above 4.5:1 inside their own pill tint.
const BASES = {
  oceanic: { bg: '#021D48', panel: '#04244F', panelHi: '#062A5A', raised: '#083166', border: '#123E7A', borderHi: '#2A5C9E', text: '#F2F5FA', dim: '#AEC4E0', faint: '#6E90BD', ok: '#38D1BA', warn: '#FFC24D', err: '#FF5A5A', light: false },
  black: { bg: '#0A0A0A', panel: '#151515', panelHi: '#1F1F1F', raised: '#282828', border: '#2B2B2B', borderHi: '#484848', text: '#F2F2F2', dim: '#8F8F8F', faint: '#575757', ok: '#38D1BA', warn: '#FFC24D', err: '#FF5A5A', light: false },
  white: { bg: '#F2F1ED', panel: '#E7E6E1', panelHi: '#DDDBD4', raised: '#D2D0C8', border: '#C4C2B9', borderHi: '#9C9A90', text: '#131313', dim: '#5C5B55', faint: '#93918A', ok: '#00695A', warn: '#805300', err: '#B0262B', light: true },
};
const ACCENTS = [
  { id: 'mono', name: 'MONO', sw: null }, { id: 'lime', name: 'LIME', sw: '#C8F135' },
  { id: 'orange', name: 'ORANGE', sw: '#FF7A1A' }, { id: 'red', name: 'RED', sw: '#FF3B47' },
  { id: 'blue', name: 'BLUE', sw: '#3AA0FF' }, { id: 'aqua', name: 'LAGOON', sw: '#34E2C4' },
  { id: 'violet', name: 'VIOLET', sw: '#A78BFF' }];
const rgbaOf = (h, a) => { const n = parseInt(h.slice(1), 16); return `rgba(${n >> 16 & 255},${n >> 8 & 255},${n & 255},${a})`; };
// WCAG 2 relative luminance and contrast ratio of #RRGGBB colours.
const lumOf = h => { const n = parseInt(h.slice(1), 16);
  return [n >> 16 & 255, n >> 8 & 255, n & 255].map(v => (v /= 255) <= .03928 ? v / 12.92 : ((v + .055) / 1.055) ** 2.4)
    .reduce((t, v, i) => t + v * [.2126, .7152, .0722][i], 0); };
const contrastOf = (a, b) => { const x = lumOf(a), y = lumOf(b); return (Math.max(x, y) + .05) / (Math.min(x, y) + .05); };
// The accent used as TEXT on a light base. The pad's accents are bright
// colours made for dark grounds: on WHITE's panel lime reads at 1.04:1, aqua
// 1.31, orange 2.09, red/blue/violet 2.2-2.8, so the full view's ring
// readings (each GPU's CORE and HOT, CPU PKG and WATT, memory USED) vanished.
// This keeps the accent's hue and saturation and lowers only its lightness,
// to the lightest shade that reaches `min` against `bg` - the same move, and
// the same ~5.3:1, as WHITE's hand-picked ok / warn / err. A colour already
// readable (MONO's own foreground) comes back unchanged.
function inkOf(hex, bg, min) {
  if (contrastOf(hex, bg) >= min) return hex;
  const n = parseInt(hex.slice(1), 16), [r, g, b] = [n >> 16 & 255, n >> 8 & 255, n & 255].map(v => v / 255);
  const mx = Math.max(r, g, b), mn = Math.min(r, g, b), d = mx - mn, l = (mx + mn) / 2;
  const s = d ? d / (1 - Math.abs(2 * l - 1)) : 0;
  const h = !d ? 0 : mx === r ? ((g - b) / d + 6) % 6 : mx === g ? (b - r) / d + 2 : (r - g) / d + 4;
  const at = L => {   // HSL (h, s, L) back to #RRGGBB; every channel rises with L
    const c = (1 - Math.abs(2 * L - 1)) * s, x = c * (1 - Math.abs(h % 2 - 1)), m = L - c / 2;
    return '#' + [[c, x, 0], [x, c, 0], [0, c, x], [0, x, c], [x, 0, c], [c, 0, x]][Math.floor(h) % 6]
      .map(v => Math.round((v + m) * 255).toString(16).padStart(2, '0')).join('').toUpperCase();
  };
  let lo = 0, hi = l;   // at(0) is black, which always passes on a light ground
  for (let i = 0; i < 24; i++) { const mid = (lo + hi) / 2; if (contrastOf(at(mid), bg) >= min) lo = mid; else hi = mid; }
  return at(lo);
}
let TH = { base: 'oceanic', accent: 'lime' };
function applyTheme(persist = true) {
  const c = BASES[TH.base] || BASES.oceanic;
  const a = ACCENTS.find(x => x.id === TH.accent) || ACCENTS[1];
  const acc = a.sw || c.text;
  const onAcc = a.sw ? '#0A0A0A' : (c.light ? '#F2F1ED' : '#0A0A0A');
  const r = document.documentElement.style;
  Object.entries({ bg: c.bg, panel: c.panel, panelHi: c.panelHi, raised: c.raised, border: c.border, borderHi: c.borderHi, text: c.text, dim: c.dim, faint: c.faint,
    ok: c.ok, warn: c.warn, err: c.err })
    .forEach(([k, v]) => r.setProperty('--' + k, v));
  r.setProperty('--acc', acc); r.setProperty('--onAcc', onAcc);
  // --acc stays the pad's colour for every fill, stroke and pressed control;
  // --accT is the accent wherever it is the colour of text. The dark bases
  // keep the accent itself (lime is 11.7:1 on OCEANIC, 14:1 on BLACK).
  r.setProperty('--accT', c.light ? inkOf(acc, c.panel, 5.3) : acc);
  r.setProperty('--accF', rgbaOf(acc, c.light ? .22 : .17));
  r.setProperty('--accF2', rgbaOf(acc, c.light ? .16 : .12));
  // the area under the upload trace: a fill, not text, so it keeps the bright teal
  r.setProperty('--okF', rgbaOf('#38D1BA', c.light ? .24 : .2));
  // pill and banner tints follow their (base-dependent) text colour
  r.setProperty('--okPillF', rgbaOf(c.ok, c.light ? .1 : .12));
  r.setProperty('--warnF', rgbaOf(c.warn, c.light ? .1 : .14));
  r.setProperty('--warnF2', rgbaOf(c.warn, c.light ? .1 : .12));
  r.setProperty('--errF', rgbaOf(c.err, c.light ? .1 : .16));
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
    // Unrounded heights, rounded up once at the end. offsetHeight and
    // scrollHeight round each part: at 125 % banner, head, view and foot
    // (29.2 + 51.2 + 863.2 + 42.4) came to 1008 for 1009.0 px of content, and
    // .pbody showed a scrollbar over a fraction of a pixel that did not
    // scroll. The view is never height-constrained, so its box is its content.
    const R = e => e.getBoundingClientRect().height;
    // The Windows admin banner sits in the card above the head; left out, the
    // body came up its height short and scrolled.
    const banner = el('sensor-banner');
    const bh = banner && !banner.hidden ? R(banner) : 0;
    // Plus .drop's margins and border as laid out (9 + 12, no border): the
    // whole window, which the Windows and Linux hosts use as is (.drop's
    // max-height leaves the same 21). Read rather than written in, so a host
    // stylesheet that drops the margins (Linux, where the window cannot be
    // see-through) gets a window the card fills.
    const cs = getComputedStyle(drop);
    const edge = ['marginTop', 'marginBottom', 'borderTopWidth', 'borderBottomWidth']
      .reduce((a, k) => a + (parseFloat(cs[k]) || 0), 0);
    // Less 0.01, under a layout unit: the rects are single precision, and
    // their noise (1009.000015) otherwise asked for a pixel the content
    // does not need.
    const need = edge + bh + R(head) + R(view) + R(foot) - 0.01;
    // Hosts size the window in whole device pixels, and Windows rounds: 1009
    // CSS px at 125 % is 1261 px, 1008.8 CSS. Ask for the first whole CSS px
    // that still holds the content after that rounding (a half rounded down).
    const dpr = window.devicePixelRatio || 1;
    let h = Math.ceil(need);
    while (Math.ceil(h * dpr - 0.5) < need * dpr) h++;
    // Any change: a height that grew by a pixel or two and went unreported
    // left the body that much short, scrolling.
    if (h !== lastH) { lastH = h; window.monitor.resize(h); }
  });
}

// ── boot ─────────────────────────────────────────────────────────────────────
// One placeholder GPU row before any sample, so the compact view opens with
// the same five rows it always did instead of growing one when data lands.
buildGpuRows(gpuView({ host: {}, gpu: {} }));
(async () => {
  buildBench();
  const init = await window.monitor.getInit();
  sim = init.simulated;
  platform = init.platform || 'win32';
  gpuPick = init.settings.mantaGpu || null;
  TH = { ...TH, ...(init.settings.theme || {}) };
  applyTheme(false);
  document.querySelectorAll('#poll button').forEach(b =>
    b.setAttribute('aria-pressed', String(+b.dataset.ms === init.settings.pollMs)));
  // Placement arrives with init as well as by event: on startup the host has
  // already decided where the panel sits before this handler exists.
  if (init.placement) applyPlacement(init.placement);
  localizeMenubar(init.tray);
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
  // A push means main has finished handling the request - the user answered
  // the dialog, or no admin prompt was ever coming (already elevated). Either
  // way stop showing "ACCEPT THE ADMIN PROMPT"; a restart that is under way
  // replaces this whole panel anyway.
  window.monitor.onSensorAccess(st => { sensorAccess = st; sensorAccessAt = 0; renderSensorAccess(); });
  // notch side + position follow where the panel opens relative to the tray
  window.monitor.onPlacement(applyPlacement);
})();
