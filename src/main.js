'use strict';
const { app, BrowserWindow, Tray, Menu, ipcMain, screen, nativeImage, dialog, shell } = require('electron');
const path = require('path');
const fs = require('fs');
const { Settings } = require('./settings');
const paths = require('./paths');
const { createProvider } = require('./sensors');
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

if (!app.requestSingleInstanceLock()) {
  app.quit();
  process.exit(0);   // quit is async; don't let the rest of boot run
}

let tray = null, panel = null;
let settings, provider, link, fpsClient;
let latest = null;
let sampleTimer = null;
const trayHist = [];        // short CPU history for the tray icon bars

// ── tray icon: live CPU bar wall, dot when the Manta link is armed ──────────
const ACCENT_RGB = {
  mono: [242, 245, 250], lime: [200, 241, 53], orange: [255, 122, 26],
  red: [255, 59, 71], blue: [58, 160, 255], aqua: [52, 226, 196], violet: [167, 139, 255],
};
function drawTrayIcon() {
  const W = 32, H = 32;
  const img = Buffer.alloc(W * H * 4);           // transparent
  const acc = ACCENT_RGB[settings.get('theme').accent] || ACCENT_RGB.lime;
  const px = (x, y, r, g, b, a) => {
    if (x < 0 || y < 0 || x >= W || y >= H) return;
    const i = (y * W + x) * 4;
    img[i] = r; img[i + 1] = g; img[i + 2] = b; img[i + 3] = a;
  };
  // 8 bars, 3px wide + 1px gap, baseline y=29
  const bars = trayHist.slice(-8);
  while (bars.length < 8) bars.unshift(0);
  bars.forEach((v, bi) => {
    const h = Math.max(2, Math.round((v / 100) * 26));
    const hot = v > 70;
    for (let x = bi * 4; x < bi * 4 + 3; x++)
      for (let y = 29 - h; y <= 29; y++)
        px(x, y, ...(hot ? acc : [140, 150, 165]), 255);
  });
  // armed+connected pip, top-right
  const st = link ? link.status() : {};
  if (st.armed) {
    const [r, g, b] = st.connected ? acc : [255, 194, 77];
    for (let dx = -2; dx <= 2; dx++) for (let dy = -2; dy <= 2; dy++)
      if (dx * dx + dy * dy <= 5) px(27 + dx, 4 + dy, r, g, b, 255);
  }
  return nativeImage.createFromBuffer(encodePng(W, H, img), { scaleFactor: 2 });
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
    tray.setTitle(` ${f(s.cpu.load, '%')} ${f(s.cpu.temp, '°')}`, { fontType: 'monospacedDigit' });
  }
  tray.setToolTip(
    `Manta Monitor — ${s.host.name}\n` +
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
  panel.loadFile(path.join(__dirname, '..', 'ui', 'index.html'));
  panel.on('blur', () => { if (!SCREENSHOT && !panel.webContents.isDevToolsOpened()) panel.hide(); });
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
    latest.fps = fpsClient ? fpsClient.sample() : null;
    latest.fpsSvc = fpsClient ? fpsClient.status().connected : false;
  }
  trayHist.push(latest.cpu.load || 0);
  if (trayHist.length > 8) trayHist.shift();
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
  platform: process.platform,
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
  await panel.webContents.executeJavaScript(`document.getElementById('m-compact').click()`);
  const shot = async name => {
    const img = await panel.webContents.capturePage();
    const f = path.join(outDir, `manta-${name}.png`);
    fs.writeFileSync(f, img.toPNG());
    console.log('SHOT', f, 'size', panel.getSize().join('x'));
  };
  panel.setPosition(40, 40); panel.show();
  await new Promise(r => setTimeout(r, 3500));
  await shot('compact');
  await panel.webContents.executeJavaScript(`document.getElementById('m-full').click()`);
  await new Promise(r => setTimeout(r, 1200));
  await shot('full');
  await panel.webContents.executeJavaScript(`document.getElementById('m-settings').click()`);
  await new Promise(r => setTimeout(r, 800));
  await shot('settings');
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
  provider = createProvider({ sim: SIM });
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
