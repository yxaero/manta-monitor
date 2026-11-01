'use strict';
const { app, BrowserWindow, Tray, Menu, ipcMain, screen, nativeImage, dialog, shell } = require('electron');
const path = require('path');
const fs = require('fs');
const { Settings } = require('./settings');
const paths = require('./paths');
const { createProvider } = require('./sensors');
const { normalizeGpuChoice } = require('./sensors/mock');
const { MantaLink } = require('./manta-link');
const { FpsClient } = require('./fps-client');
const { encodePng } = require('./png');
const { spawn } = require('child_process');

const SIM = process.argv.includes('--sim');
const SCREENSHOT = process.argv.includes('--screenshot');
const PATHS_ONLY = process.argv.includes('--paths');
const PANEL_W = 392;
const PANEL_MAX_H = 720;

// a closed/redirected stdout must never crash a tray app over a log line
process.stdout && process.stdout.on('error', () => {});
process.stderr && process.stderr.on('error', () => {});

// Sim runs (and the --screenshot self-check) can be pointed at a throwaway
// profile, so they neither rewrite a real install's settings nor arm a real
// pad from its saved send:true. Before the single-instance lock, which lives
// in the profile: a sim then also runs beside an installed copy.
if (SIM && process.env.MANTA_SIM_USERDATA) app.setPath('userData', process.env.MANTA_SIM_USERDATA);

if (!app.requestSingleInstanceLock()) {
  app.quit();
  process.exit(0);   // quit is async; don't let the rest of boot run
}

let tray = null, panel = null;
let settings, provider, link, fpsClient;
let latest = null;
let sampleTimer = null;
const trayHist = {};        // per-metric history for the menu-bar graphs

// ── tray icon: live CPU bar wall, dot when the Manta link is armed ──────────
const ACCENT_RGB = {
  mono: [242, 245, 250], lime: [200, 241, 53], orange: [255, 122, 26],
  red: [255, 59, 71], blue: [58, 160, 255], aqua: [52, 226, 196], violet: [167, 139, 255],
};
// What the menu bar can show. `pct` normalises to 0-100 for the graph; `text`
// is the compact numeric form. `scale` marks metrics with no natural ceiling
// (throughput), which are auto-ranged against their own running peak.
const TRAY_METRICS = {
  cpu:  { label: 'CPU',  color: null,            pct: s => s.cpu.load,
          text: s => n(s.cpu.load, '%') },
  ram:  { label: 'RAM',  color: [58, 160, 255],  pct: s => (s.mem.total ? s.mem.used / s.mem.total * 100 : null),
          text: s => (s.mem.total ? Math.round(s.mem.used / s.mem.total * 100) + '%' : '—') },
  gpu:  { label: 'GPU',  color: [167, 139, 255], pct: s => s.gpu.load,
          text: s => n(s.gpu.load, '%') },
  temp: { label: 'TEMP', color: [255, 122, 26],  pct: s => (s.cpu.temp === null ? null : (s.cpu.temp - 30) / 70 * 100),
          text: s => n(s.cpu.temp, '°') },
  net:  { label: 'NET',  color: [52, 226, 196],  scale: true,
          pct: s => (s.net[0] ? (s.net[0].down || 0) + (s.net[0].up || 0) : null),
          text: s => (s.net[0] ? f1(s.net[0].down) + 'M' : '—') },
  disk: { label: 'DISK', color: [255, 194, 77],  scale: true,
          pct: s => (s.disks[0] ? (s.disks[0].read || 0) + (s.disks[0].write || 0) : null),
          text: s => (s.disks[0] ? Math.round((s.disks[0].read || 0) + (s.disks[0].write || 0)) + 'M' : '—') },
  bat:  { label: 'BATT', color: [90, 220, 130],  pct: s => (s.battery ? s.battery.pct : null),
          text: s => (s.battery ? Math.round(s.battery.pct) + '%' : '—') },
};
const n = (v, suf) => (v === null || v === undefined ? '—' : Math.round(v) + suf);
const f1 = v => (v === null || v === undefined ? '—' : (Math.round(v * 10) / 10).toFixed(1));

function menubarCfg() {
  const m = settings.get('menubar') || {};
  const metrics = (m.metrics || ['cpu']).filter(id => TRAY_METRICS[id]);
  return { metrics: metrics.length ? metrics : ['cpu'], graph: m.graph || 'levels',
           text: m.text !== false, ticks: m.ticks !== false };
}

const SEG = 32, GAP = 8, H = 32, BASE = 29, TOP = 3;   // @2x pixels
const SQ = 36;                                         // 18pt at @2x — the menu bar's usable height
const TILT = Math.tan(17 * Math.PI / 180);             // matches the wordmark's slant
const TRACK_RGB = [150, 155, 168];                     // neutral backing for every column

// The wordmark's leading M, lifted from the same asset the panel masks. The
// glyph ends at 504/1956 of the artwork — measured, not eyeballed: the A's ink
// starts at 505 and only in the lower third, because the italic slant makes the
// two overlap in column projection. Kept as a fraction so a re-exported logo at
// a different resolution still crops correctly.
// Vertical crop alone cannot isolate it: at the top the M's right stem spans
// x 428-503 while at the bottom the following A's leg spans 460-532, so the two
// overlap in x. The M's own trailing edge is a straight line though — 503 at the
// cap, 413 at the baseline, i.e. 16.8°, the font's italic angle — so a shear cut
// along it separates them exactly. All values are fractions of the artwork so a
// re-exported logo at another resolution still crops correctly.
const LOGO_M = {
  crop: 504 / 1956,          // crop width, fraction of the full wordmark
  edgeTop: 503 / 504,        // trailing edge at the cap, fraction of the crop
  edgeBase: 413 / 504,       // ...and at the baseline
  pad: 0.03,                 // keep the stroke's own antialiased edge
  scale: 0.7,                // drawn at 70% of the square's height
};
let logoM;                                             // undefined = not tried
function logoMBitmap() {
  if (logoM !== undefined) return logoM;
  logoM = null;
  try {
    const img = nativeImage.createFromPath(path.join(__dirname, '..', 'ui', 'assets', 'manta-logo.png'));
    if (img.isEmpty()) return logoM;
    const { width, height } = img.getSize();
    const mw = Math.max(1, Math.round(width * LOGO_M.crop));
    const h = Math.max(1, Math.round(SQ * LOGO_M.scale));
    const w = Math.max(1, Math.round(mw * h / height));
    const scaled = img.crop({ x: 0, y: 0, width: mw, height }).resize({ width: w, height: h, quality: 'best' });
    const bmp = scaled.toBitmap();                     // BGRA
    // shear cut: drop everything right of the M's trailing edge (the A's foot)
    for (let y = 0; y < h; y++) {
      const t = h > 1 ? y / (h - 1) : 0;
      const edge = (LOGO_M.edgeTop + (LOGO_M.edgeBase - LOGO_M.edgeTop) * t + LOGO_M.pad) * w;
      for (let x = Math.ceil(edge); x < w; x++) bmp[(y * w + x) * 4 + 3] = 0;
    }
    logoM = { w, h, bmp };
  } catch (e) { logoM = null; }
  return logoM;
}

function drawTrayIcon() {
  const cfg = menubarCfg();
  const acc = ACCENT_RGB[settings.get('theme').accent] || ACCENT_RGB.lime;

  // Graph off: show the Manta M instead of an empty sliver. The asset is an
  // alpha mask, so only its coverage is used and the colour comes from the
  // accent, exactly as the panel's CSS mask does.
  if (cfg.graph === 'off') {
    const L = logoMBitmap();
    if (L) {
      const out = Buffer.alloc(L.w * L.h * 4);
      for (let i = 0; i < L.w * L.h; i++) {
        const a = L.bmp[i * 4 + 3];
        if (!a) continue;
        out[i * 4 + 3] = a;                            // RGB stays 0; alpha is the mask
      }
      const put = (x, y, aa) => {
        if (x < 0 || y < 0 || x >= L.w || y >= L.h) return;
        out[(y * L.w + x) * 4 + 3] = aa;
      };
      // A template image is monochrome, so the pip cannot use colour to say
      // whether the pad is connected. Encode it in the shape instead: filled
      // when connected, hollow when armed but searching.
      const st0 = link ? link.status() : {};
      if (st0.armed) {
        const cx = L.w - 3, cyp = 3;
        for (let dx = -4; dx <= 4; dx++) for (let dy = -4; dy <= 4; dy++) {
          const d2 = dx * dx + dy * dy;
          if (d2 <= 8) put(cx + dx, cyp + dy, 0);      // clear a gap around it
          if (st0.connected ? d2 <= 4 : (d2 <= 4 && d2 >= 2)) put(cx + dx, cyp + dy, 255);
        }
      }
      const im = nativeImage.createFromBuffer(encodePng(L.w, L.h, out), { scaleFactor: 2 });
      im.setTemplateImage(true);                       // macOS picks black/white
      return im;
    }
    // asset missing — fall through to the old sliver rather than showing nothing
  }
  const ids = cfg.metrics;
  const graphs = cfg.graph !== 'off';
  // 'levels' is a fixed square regardless of metric count — the columns get
  // thinner instead of the icon getting wider. The history styles still grow.
  const square = cfg.graph === 'levels';
  // Text-only mode still needs a sliver of image, or the pip has nowhere to go.
  const W = !graphs ? 8 : square ? SQ : ids.length * SEG + (ids.length - 1) * GAP;
  const HH = square ? SQ : H;
  const img = Buffer.alloc(W * HH * 4);          // transparent
  const px = (x, y, r, g, b, a) => {
    if (x < 0 || y < 0 || x >= W || y >= HH) return;
    const i = (y * W + x) * 4;
    img[i] = r; img[i + 1] = g; img[i + 2] = b; img[i + 3] = a;
  };
  const blend = (x, y, r, g, b, a) => {
    if (x < 0 || y < 0 || x >= W || y >= HH) return;
    const i = (y * W + x) * 4;
    const sa = a / 255, da = img[i + 3] / 255;
    const oa = sa + da * (1 - sa);
    if (oa <= 0) return;
    img[i]     = Math.round((r * sa + img[i]     * da * (1 - sa)) / oa);
    img[i + 1] = Math.round((g * sa + img[i + 1] * da * (1 - sa)) / oa);
    img[i + 2] = Math.round((b * sa + img[i + 2] * da * (1 - sa)) / oa);
    img[i + 3] = Math.round(oa * 255);
  };

  if (square) {
    // One column per metric, filled bottom-up. A dim track behind each shows
    // the ceiling, so a short column reads as "low" rather than "no data".
    //
    // Columns lean 17° to match the italic MANTA wordmark. The lean is pivoted
    // about the vertical centre so the group stays centred, and the edges are
    // coverage-antialiased — at 16pt an integer-stepped slant reads as a
    // rendering bug rather than as a deliberate angle.
    const n = ids.length;
    // A 17° shear already costs ~30% of the width, so the separation between
    // columns is kept to a single pixel and the rest goes to the bars.
    const gap = 1;
    const top = 1, base = SQ - 2;
    const cy = (top + base) / 2;
    const lean = (base - top) * TILT;                    // total horizontal travel
    const avail = SQ - Math.ceil(lean);
    const colW = Math.max(1, Math.floor((avail - (n - 1) * gap) / n));
    const used = n * colW + (n - 1) * gap;
    const ox0 = (SQ - used) / 2;
    ids.forEach((id, mi) => {
      const M = TRAY_METRICS[id];
      const col = M.color || acc;
      const raw = trayHist[id] || [];
      const last = raw.length ? raw[raw.length - 1] : 0;
      const peak = M.scale ? Math.max(8, ...raw) : 100;
      const pct = Math.max(0, Math.min(100, (last / peak) * 100));
      const fillTop = base - (pct / 100) * (base - top);
      const ox = ox0 + mi * (colW + gap);
      for (let y = top; y <= base; y++) {
        const dx = (cy - y) * TILT;
        const xa = ox + dx, xb = xa + colW;
        const filled = y >= fillTop;
        const rgb = filled ? col : TRACK_RGB;
        const alpha = filled ? (pct > 70 ? 255 : 205) : 70;
        for (let x = Math.floor(xa); x < Math.ceil(xb); x++) {
          const cov = Math.max(0, Math.min(x + 1, xb) - Math.max(x, xa));
          if (cov > 0) px(x, y, ...rgb, Math.round(alpha * cov));
        }
      }
      // quarter scale: a dark notch reads as a tick against the grey track and
      // against a coloured fill alike, on both light and dark menu bars
      if (cfg.ticks) for (const q of [25, 50, 75]) {
        const y = Math.round(base - (q / 100) * (base - top));
        const dx = (cy - y) * TILT;
        const xa = ox + dx, xb = xa + colW;
        for (let x = Math.floor(xa); x < Math.ceil(xb); x++) {
          const cov = Math.max(0, Math.min(x + 1, xb) - Math.max(x, xa));
          if (cov > 0) blend(x, y, 0, 0, 0, Math.round(105 * cov));
        }
      }
    });
  } else if (graphs) ids.forEach((id, mi) => {
    const M = TRAY_METRICS[id];
    const col = M.color || acc;
    const ox = mi * (SEG + GAP);
    const raw = trayHist[id] || [];
    // Auto-range throughput against its own peak; everything else is a percent.
    const peak = M.scale ? Math.max(8, ...raw) : 100;
    const vals = raw.map(v => Math.max(0, Math.min(100, (v / peak) * 100)));
    while (vals.length < 16) vals.unshift(0);

    if (cfg.graph === 'line') {
      // filled area: solid 1px cap, translucent body
      const last = vals.slice(-16);
      for (let x = 0; x < SEG; x++) {
        const t = (x / (SEG - 1)) * (last.length - 1);
        const i0 = Math.floor(t), i1 = Math.min(last.length - 1, i0 + 1);
        const v = last[i0] + (last[i1] - last[i0]) * (t - i0);
        const y = BASE - Math.round((v / 100) * (BASE - TOP));
        for (let yy = y; yy <= BASE; yy++) px(ox + x, yy, ...col, yy === y ? 255 : 80);
      }
    } else {
      const bars = vals.slice(-8);
      bars.forEach((v, bi) => {
        const h = Math.max(2, Math.round((v / 100) * (BASE - TOP)));
        for (let x = ox + bi * 4; x < ox + bi * 4 + 3; x++)
          for (let y = BASE - h; y <= BASE; y++)
            px(x, y, ...col, v > 70 ? 255 : 175);
      });
    }
  });

  // armed+connected pip, top-right. Cleared to transparent first so it still
  // reads when a full-height column runs behind it.
  const st = link ? link.status() : {};
  if (st.armed) {
    const [r, g, b] = st.connected ? acc : [255, 194, 77];
    const cx = W - 4, cyp = 3;
    for (let dx = -4; dx <= 4; dx++) for (let dy = -4; dy <= 4; dy++) {
      const d2 = dx * dx + dy * dy;
      if (d2 <= 10) px(cx + dx, cyp + dy, 0, 0, 0, 0);              // halo
      if (d2 <= 5) px(cx + dx, cyp + dy, r, g, b, 255);
    }
  }
  return nativeImage.createFromBuffer(encodePng(W, HH, img), { scaleFactor: 2 });
}

function fmtUptime(sec) {
  const d = Math.floor(sec / 86400), h = Math.floor((sec % 86400) / 3600), m = Math.floor((sec % 3600) / 60);
  return `UP ${d}D ${String(h).padStart(2, '0')}:${String(m).padStart(2, '0')}`;
}

function updateTray() {
  if (!tray || !latest) return;
  tray.setImage(drawTrayIcon());
  const s = latest;
  const f = (v, suf) => (v === null || v === undefined ? '—' : Math.round(v) + suf);
  const net = s.net[0] || {};
  const st = link.status();
  // macOS menu bar renders live text beside the icon (brief §1 tray glyphs)
  if (process.platform === 'darwin') {
    const cfg = menubarCfg();
    const title = cfg.text
      ? ' ' + cfg.metrics.map(id => { try { return TRAY_METRICS[id].text(s); } catch (e) { return '—'; } }).join(' ')
      : '';
    tray.setTitle(title, { fontType: 'monospacedDigit' });
  }
  const cfg2 = menubarCfg();
  const legend = cfg2.metrics
    .map(id => { try { return `${TRAY_METRICS[id].label} ${TRAY_METRICS[id].text(s)}`; } catch (e) { return ''; } })
    .filter(Boolean).join(' · ');
  tray.setToolTip(
    `Manta Monitor — ${s.host.name}\n` +
    `MENU BAR (left to right): ${legend}\n` +
    `CPU ${f(s.cpu.load, '%')} · ${f(s.cpu.temp, '°C')} · GPU ${f(s.gpu.load, '%')}` +
    (s.fps ? ` · FPS ${Math.round(s.fps.value)}` : '') + `\n` +
    `NET ↓ ${net.down ?? '—'} MB/s · MANTA ${st.armed ? (st.connected ? 'ON' : 'ON · NO DEVICE') : 'OFF'}`
  );
}

// ── elevated sensor access (Windows) ─────────────────────────────────────────
// CPU package temperature and power can only be read through a kernel driver,
// so they need an elevated helper — every session, not just once. The driver
// install itself is one-time.
//
// This is a portable app: it must run from anywhere with no installer and no
// admin. So elevation is opt-in and explained, never a bare UAC prompt at
// launch, and declining leaves a working app rather than a panel of dashes.
async function requestSensorAccess({ force = false } = {}) {
  if (process.platform !== 'win32' || !provider || !provider.enableElevated) return false;
  if (provider.sensorAccess().available) return true;      // already attached

  const choice = settings.get('sensorAccess');
  if (!force && choice === 'declined') return false;       // asked, said no

  if (force || choice === 'unset') {
    const { response } = await dialog.showMessageBox({
      type: 'question',
      title: 'Manta Monitor',
      message: 'Enable full sensor access?',
      detail: [
        'CPU temperature, power and clock speeds can only be read with administrator access on Windows.',
        '',
        'Enabling will:',
        '    \u2022  ask for administrator permission (a Windows UAC prompt)',
        '    \u2022  start LibreHardwareMonitor in the background',
        '    \u2022  install the PawnIO driver the first time, if not already present',
        '',
        'Without it Manta Monitor still works. CPU and GPU load, GPU temperature, memory, disk and network are all read with no special permission \u2014 only CPU temperature and power will show \u201C\u2014\u201D.',
        '',
        'You can change this any time in Settings.',
      ].join('\n'),
      buttons: ['Enable', 'Not now'],
      defaultId: 0,
      cancelId: 1,
      noLink: true,
    });
    settings.set('sensorAccess', response === 0 ? 'granted' : 'declined');
    if (response !== 0) return false;
  }

  const ok = await provider.enableElevated();
  if (!ok) {
    // Declining UAC used to mean permanently blank sensors, with no explanation
    // and no retry for the life of the process. Say so, and leave a way back.
    dialog.showMessageBox({
      type: 'info',
      title: 'Manta Monitor',
      message: 'Full sensor access was not enabled',
      detail: [
        'CPU temperature and power will show \u201C\u2014\u201D. Everything else keeps working.',
        '',
        'You can try again from Settings at any time.',
      ].join('\n'),
      buttons: ['OK'],
      noLink: true,
    });
  }
  if (panel && !panel.isDestroyed()) panel.webContents.send('sensorAccess', provider.sensorAccess());
  return ok;
}

// ── panel window ─────────────────────────────────────────────────────────────
function createPanel() {
  panel = new BrowserWindow({
    width: PANEL_W + 24, height: 560,      // margin for shadow + notch
    frame: false, transparent: true, resizable: false, movable: false,
    show: false, skipTaskbar: true, alwaysOnTop: true, fullscreenable: false,
    webPreferences: {
      preload: path.join(__dirname, 'preload.js'),
      contextIsolation: true, nodeIntegration: false, sandbox: false,
    },
  });
  // MANTA_SIM_UI: render another copy of ui/ (e.g. a previous commit's) against
  // the same simulated data, to diff the two panels pixel for pixel
  const uiDir = SIM && process.env.MANTA_SIM_UI ? process.env.MANTA_SIM_UI : path.join(__dirname, '..', 'ui');
  // The self-check's shots are only as good as the page behind them: a panel
  // script error leaves every reading at "—" and says so nowhere. Print the
  // renderer's warnings and errors with the SHOT lines.
  if (SCREENSHOT) {
    panel.webContents.on('console-message', (_e, level, message, line, source) => {
      if (level >= 2) console.log('RENDERER', level === 3 ? 'error' : 'warn', `${path.basename(source || '')}:${line}`, message);
    });
  }
  panel.loadFile(path.join(uiDir, 'index.html'));
  panel.on('blur',() => { if (!SCREENSHOT && !panel.webContents.isDevToolsOpened()) panel.hide(); });
}

function positionPanel() {
  const tb = tray.getBounds();
  const wa = screen.getDisplayMatching(tb).workArea;
  const [w, h] = panel.getSize();
  const trayCx = tb.x + tb.width / 2;
  let x = Math.round(trayCx - w + 60);
  x = Math.max(wa.x, Math.min(x, wa.x + wa.width - w));
  // Windows/Linux tray at the bottom → panel above the tray, notch below.
  // macOS menu bar at the top → panel under it, notch on top.
  const below = tb.y < wa.y + wa.height / 2;
  const y = below ? tb.y + tb.height + 8 : tb.y - h - 8;
  panel.setPosition(x, Math.max(wa.y, y));
  panel.webContents.send('placement', {
    notch: below ? 'top' : 'bottom',
    notchX: Math.round(trayCx - x),
  });
}

function togglePanel() {
  if (panel.isVisible()) { panel.hide(); return; }
  positionPanel();
  panel.show();
  panel.focus();
}

// ── sampling ─────────────────────────────────────────────────────────────────
let ticking = false;
async function tick() {
  if (ticking) return;         // a slow sensor read must not stack ticks
  ticking = true;
  try {
    latest = await provider.snapshot();
  } catch (e) { console.error('snapshot failed:', e.message); return; }
  finally { ticking = false; }
  // frame data rides alongside the sensor snapshot (separate collectors,
  // one merged state — data-collection.md §1); sim provider brings its own
  if (!SIM) {
    // The Windows FPS service is authoritative where it exists; otherwise keep
    // whatever the provider supplied (macOS fills this from the compositor).
    const svcFps = fpsClient ? fpsClient.sample() : null;
    if (svcFps) latest.fps = svcFps;
    latest.fpsSvc = fpsClient ? fpsClient.status().connected : false;
  }
  for (const [id, M] of Object.entries(TRAY_METRICS)) {
    let v = null;
    try { v = M.pct(latest); } catch (e) { v = null; }
    const val = v === null || v === undefined || Number.isNaN(v) ? 0 : v;
    const h = (trayHist[id] = trayHist[id] || Array(16).fill(val));
    h.push(val);
    if (h.length > 16) h.shift();
  }
  link.update(latest);
  updateTray();
  if (panel && !panel.isDestroyed()) panel.webContents.send('sample', latest);
}

function setPoll(ms) {
  if (sampleTimer) clearInterval(sampleTimer);
  sampleTimer = setInterval(tick, ms);
}

// ── IPC ──────────────────────────────────────────────────────────────────────
ipcMain.handle('init', () => ({
  settings: settings.get(),
  simulated: SIM,
  // MANTA_SIM_PLATFORM=linux|darwin: preview the panel as another host shows it
  platform: (SIM && process.env.MANTA_SIM_PLATFORM) || process.platform,
  link: link.status(),
  launchAtLogin: app.getLoginItemSettings().openAtLogin,
  latest,
}));

ipcMain.handle('set', (_e, key, value) => {
  switch (key) {
    case 'pollMs': settings.set('pollMs', value); setPoll(value); break;
    case 'send': settings.set('send', value); link.setArmed(value); updateTray(); break;
    case 'mode': settings.set('mode', value); break;
    case 'theme': settings.set('theme', value); updateTray(); break;
    case 'menubar': settings.set('menubar', value); updateTray(); break;
    case 'mantaGpu': {
      // protocol/gpus.md: null = auto (first GPU), else {id, name}. Applied from
      // the next poll by providers that list GPUs; the others report one GPU
      // and have nothing to choose between. Stored in the shape every host
      // stores, so garbage is saved as Auto rather than as a choice.
      const choice = normalizeGpuChoice(value);
      settings.set('mantaGpu', choice);
      if (provider.setGpuChoice) provider.setGpuChoice(choice);
      break;
    }
    case 'launchAtLogin':
      settings.set('launchAtLogin', value);
      app.setLoginItemSettings({ openAtLogin: value, args: [] });
      break;
    case 'sensorAccess':
      // user pressed ENABLE in Settings — force the prompt even if declined before
      requestSensorAccess({ force: true }).catch(e => console.error('sensor access:', e.message));
      break;
    case 'installFps': {
      if (process.platform !== 'win32') break;   // service is the Windows FPS path only
      // one-time elevated install of the FPS service (UAC prompt)
      const script = paths.script('install-fps-service.ps1');
      spawn('powershell', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script],
        { detached: true, stdio: 'ignore' }).unref();
      break;
    }
  }
  return settings.get();
});

ipcMain.on('panel:resize', (_e, h) => {
  if (!panel) return;
  const clamped = Math.min(PANEL_MAX_H, Math.max(120, Math.ceil(h) + 24));
  const [w] = panel.getSize();
  if (SCREENSHOT) console.log('RESIZE req', h, '->', clamped);
  // transparent non-resizable windows ignore setSize on Windows — toggle around it
  panel.setResizable(true);
  panel.setSize(w, clamped);
  panel.setResizable(false);
  if (panel.isVisible() && !SCREENSHOT) positionPanel();
});

// ── screenshot self-check (--screenshot) ────────────────────────────────────
async function screenshotRun() {
  const outDir = process.env.MANTA_SHOT_DIR || app.getPath('temp');
  try { fs.mkdirSync(outDir, { recursive: true }); } catch (e) { /* already there */ }
  await panel.webContents.executeJavaScript(`document.getElementById('m-compact').click()`);
  const shot = async name => {
    const img = await panel.webContents.capturePage();
    const f = path.join(outDir, `manta-${name}.png`);
    fs.writeFileSync(f, img.toPNG());
    console.log('SHOT', f, 'size', panel.getSize().join('x'));
    // A scrollbar with nothing to scroll is a window a fraction of a pixel
    // short of its content (ui/panel.js reportHeight); a capped view that
    // really overflows scrolls, and that is fine.
    const lay = await panel.webContents.executeJavaScript(`(() => { const b = document.querySelector('.pbody');
      return { sbW: b.offsetWidth - b.clientWidth, over: b.scrollHeight - b.clientHeight }; })()`);
    console.log('LAYOUT', name, JSON.stringify(lay), lay.sbW > 0 && lay.over <= 0 ? 'FAIL scrollbar with nothing to scroll' : 'ok');
  };
  // The menu-bar art is the one surface a window capture cannot reach, so the
  // self-check writes it out directly, in both graph styles.
  const cfg0 = settings.get('menubar');
  for (const g of ['levels', 'bars', 'line', 'off']) {
    settings.data.menubar = { ...cfg0, graph: g };     // in-memory only
    const f = path.join(outDir, `manta-tray-${g}.png`);
    fs.writeFileSync(f, drawTrayIcon().toPNG());
    console.log('TRAY', f, cfg0.metrics.join('+'), g);
  }
  settings.data.menubar = cfg0;
  panel.setPosition(40, 40); panel.show();
  await new Promise(r => setTimeout(r, 3500));
  // MANTA_SIM_LINK=connected[:<n>]: draw the footer as if n pads (default 1)
  // were streaming, without arming the real link (which would write to any
  // pad plugged in). Two or more is the "STREAMING TO n PADS" wording.
  const simLink = /^connected(?::([1-9]))?$/.exec(process.env.MANTA_SIM_LINK || '');
  if (simLink) {
    panel.webContents.send('link', { armed: true, connected: true, count: Number(simLink[1] || 1), ids: ['1A34:0833'] });
    await new Promise(r => setTimeout(r, 300));
  }
  await shot('compact');
  await panel.webContents.executeJavaScript(`document.getElementById('m-full').click()`);
  await new Promise(r => setTimeout(r, 1200));
  await shot('full');
  // The full view is taller than the work area, so a single capture misses
  // everything below the fold. Scroll the body and take a second frame.
  // let the resize settle first — resizing the window resets scrollTop, so
  // scrolling before it lands silently captures the top of the panel again
  await new Promise(r => setTimeout(r, 500));
  await panel.webContents.executeJavaScript(
    `(() => { const b = document.querySelector('.pbody'); if (b) b.scrollTop = b.scrollHeight; })()`);
  await new Promise(r => setTimeout(r, 600));
  await shot('full-bottom');
  await panel.webContents.executeJavaScript(
    `(() => { const b = document.querySelector('.pbody'); if (b) b.scrollTop = 0; })()`);
  await panel.webContents.executeJavaScript(`document.getElementById('m-settings').click()`);
  await new Promise(r => setTimeout(r, 800));
  await shot('settings');
  // MANTA LINK is the last settings group; on a short work area it is below
  // the fold the same way the end of the full view is
  await new Promise(r => setTimeout(r, 300));
  await panel.webContents.executeJavaScript(
    `(() => { const b = document.querySelector('.pbody'); if (b) b.scrollTop = b.scrollHeight; })()`);
  await new Promise(r => setTimeout(r, 600));
  await shot('settings-bottom');
  // MANTA_SHOT_PICK=<n>: press GPU choice n in the picker (-1 = AUTO) the way a
  // user would, give the host a poll to apply it, and capture both views. This
  // runs the whole loop: panel -> set('mantaGpu') -> provider -> gpuSel -> panel.
  const pick = process.env.MANTA_SHOT_PICK;
  if (pick !== undefined && pick !== '') {
    const sel = () => panel.webContents.executeJavaScript('JSON.stringify(S && S.gpuSel)');
    console.log('STATE before pick', await sel());
    await panel.webContents.executeJavaScript(
      `document.querySelector('#gpu-pick button[data-gi="${Number(pick)}"]').click()`);
    await new Promise(r => setTimeout(r, Math.max(2500, settings.get('pollMs') * 2.5)));
    console.log('STATE after pick', await sel(), 'saved', JSON.stringify(settings.get('mantaGpu')));
    await shot('settings-picked');
    await panel.webContents.executeJavaScript(`document.getElementById('m-compact').click()`);
    await new Promise(r => setTimeout(r, 800));
    await shot('compact-picked');
  }
  // MANTA_SHOT_SET='<json>': hand set('mantaGpu') a raw value, as an older or
  // foreign panel could, and log what the host saved and resolved. Parsed
  // here first, so only JSON reaches the page.
  const raw = process.env.MANTA_SHOT_SET;
  if (raw !== undefined && raw !== '') {
    let v;
    try { v = JSON.stringify(JSON.parse(raw)); } catch (e) { console.error('MANTA_SHOT_SET:', e.message); }
    if (v !== undefined) {
      await panel.webContents.executeJavaScript(`window.monitor.set('mantaGpu', ${v})`);
      await new Promise(r => setTimeout(r, Math.max(2500, settings.get('pollMs') * 2.5)));
      console.log('STATE after set', v, await panel.webContents.executeJavaScript('JSON.stringify(S && S.gpuSel)'),
        'saved', JSON.stringify(settings.get('mantaGpu')));
      await shot('settings-set');
    }
  }
  app.quit();
}

// ── boot ─────────────────────────────────────────────────────────────────────
// --paths: resolve every external-resource path and exit. Support tool, and
// the packaging regression test: anything that resolves INTO app.asar is
// unreachable by CreateProcess/powershell.exe and will fail only once packaged.
function dumpPaths() {
  const probe = p => ({ path: p, exists: (() => { try { return fs.existsSync(p); } catch (e) { return false; } })() });
  const out = {
    isPackaged: paths.isPackaged,
    base: paths.base,
    resourcesPath: process.resourcesPath || null,
    insideAsar: /app\.asar(?![.\w])/.test(paths.base),
    lhmDir: probe(paths.lhmDir),
    lhmExe: probe(paths.lhmExe),
    installScript: probe(paths.script('install-fps-service.ps1')),
    // Positive confirmation that the single shipped node-hid prebuild resolves.
    // The build filters out 12 of 13 platform triples, so a wrong filter would
    // show up here and nowhere else until the Manta link silently never connects.
    nodeHid: (() => {
      try {
        const HID = require('node-hid');
        return { loaded: true, devices: HID.devices().length };
      } catch (e) {
        return { loaded: false, error: e.message };
      }
    })(),
  };
  process.stdout.write(JSON.stringify(out, null, 2) + '\n');
  app.exit(out.insideAsar ? 1 : 0);
}

app.whenReady().then(async () => {
  if (PATHS_ONLY) return dumpPaths();
  settings = new Settings(app.getPath('userData'));
  // MANTA_SIM_MANTAGPU='{"id":..,"name":..}' stages a saved GPU choice - e.g.
  // one the sim machine does not have, for the "not found" state. In memory,
  // but the next save of any setting writes it out: pair it with
  // MANTA_SIM_USERDATA.
  if (SIM && process.env.MANTA_SIM_MANTAGPU) {
    try { settings.data.mantaGpu = JSON.parse(process.env.MANTA_SIM_MANTAGPU); } catch (e) { console.error('MANTA_SIM_MANTAGPU:', e.message); }
  }
  provider = createProvider({ sim: SIM });
  if (provider.setGpuChoice) provider.setGpuChoice(settings.get('mantaGpu') || null);
  link = new MantaLink(st => {
    if (panel && !panel.isDestroyed()) panel.webContents.send('link', st);
    updateTray();
  }, { vid: settings.get('mantaVid'), pid: settings.get('mantaPid') });

  if (process.platform === 'darwin' && app.dock) app.dock.hide();   // menu-bar-only app
  if (!SIM) { fpsClient = new FpsClient(); fpsClient.start(); }
  createPanel();
  tray = new Tray(drawTrayIcon());
  tray.setToolTip('Manta Monitor');
  const trayMenu = Menu.buildFromTemplate([
    { label: 'Open panel', click: togglePanel },
    { type: 'separator' },
    { label: 'Quit Manta Monitor', click: () => app.quit() },
  ]);
  tray.on('click', togglePanel);
  if (process.platform === 'darwin') {
    // An NSStatusItem with an attached menu pops that menu on mouse-down, so
    // setContextMenu() suppresses 'click' and the panel becomes unreachable.
    // Left-click opens the panel, right-click gets the menu — the macOS
    // convention anyway.
    tray.on('right-click', () => tray.popUpContextMenu(trayMenu));
  } else {
    // Linux AppIndicator/StatusNotifierItem frequently never emits 'click',
    // so the menu is the only reliable affordance there; Windows gets both.
    tray.setContextMenu(trayMenu);
  }

  await provider.init();
  await tick();
  setPoll(settings.get('pollMs'));

  // After the first sample: if a privileged sensor source is not attached,
  // either ask (first run) or silently re-elevate (previously granted).
  if (!SIM && process.platform === 'win32') requestSensorAccess().catch(e => console.error('sensor access:', e.message));
  if (settings.get('send')) link.setArmed(true);

  if (SCREENSHOT) screenshotRun().catch(e => { console.error(e); app.quit(); });
});

app.on('second-instance', () => { if (panel && tray) togglePanel(); });
app.on('window-all-closed', () => { /* tray app: keep running */ });
app.on('before-quit', () => {
  if (sampleTimer) clearInterval(sampleTimer);
  link && link.dispose();
  fpsClient && fpsClient.dispose();
  provider && provider.dispose();
});
