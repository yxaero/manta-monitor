'use strict';
// LibreHardwareMonitor manager: launches the bundled portable copy (its
// remote web server is pre-configured on :8085) and parses /data.json.
// Everything here returns null when a sensor is absent — the UI renders "—".
const { spawn, execFile } = require('child_process');
const fs = require('fs');
const path = require('path');
const paths = require('../paths');
const http = require('http');

const PORT = 8085;
const LHM_DIR = paths.lhmDir;   // resolved via src/paths.js - NOT __dirname (asar)
const LHM_EXE = path.join(LHM_DIR, 'LibreHardwareMonitor.exe');

function fetchJson(url, timeoutMs = 1500) {
  return new Promise((resolve, reject) => {
    const req = http.get(url, { timeout: timeoutMs }, res => {
      let body = '';
      res.on('data', d => (body += d));
      res.on('end', () => {
        try { resolve(JSON.parse(body)); } catch (e) { reject(e); }
      });
    });
    req.on('timeout', () => req.destroy(new Error('timeout')));
    req.on('error', reject);
  });
}

// "45.3 °C" / "1,234.5 MHz" / "12.3 KB/s" -> number in canonical unit
// (°C, W, GHz, %, GB, MB/s). Returns null on "-" or unparsable.
function parseValue(str) {
  if (typeof str !== 'string') return null;
  const m = str.replace(/,/g, '').match(/(-?\d+(?:\.\d+)?)\s*(.*)/);
  if (!m) return null;
  let v = parseFloat(m[1]);
  const unit = m[2].trim();
  switch (unit) {
    case 'MHz': return v / 1000;          // -> GHz
    case 'GHz': return v;
    case 'KB/s': return v / 1024;         // -> MB/s
    case 'MB/s': return v;
    case 'GB/s': return v * 1024;
    case 'MB': return v / 1024;           // -> GB
    case 'GB': return v;
    default: return v;                    // °C, W, %, V, RPM...
  }
}

// Flatten data.json into [{hwType, hwName, category, name, value}]
function flatten(node, out, hw, category) {
  const img = node.ImageURL || '';
  let nextHw = hw, nextCat = category;
  const gpuMatch = img.match(/(nvidia|ati|amd|intel)\.png/);
  if (/cpu\.png/.test(img)) nextHw = { type: 'cpu', name: node.Text };
  else if (gpuMatch) nextHw = { type: 'gpu', name: node.Text, vendor: gpuMatch[1] === 'ati' ? 'amd' : gpuMatch[1] };
  else if (/(hdd|nvme|ssd)\.png/.test(img)) nextHw = { type: 'storage', name: node.Text };
  else if (/nic\.png/.test(img)) nextHw = { type: 'nic', name: node.Text };
  else if (/ram\.png/.test(img)) nextHw = { type: 'ram', name: node.Text };
  else if (/mainboard\.png|chip\.png/.test(img)) nextHw = { type: 'board', name: node.Text };

  if (node.Children && node.Children.length) {
    // category nodes are the unnamed grouping level ("Temperatures", "Load"...)
    const isCategory = !node.ImageURL || /transparent|category/.test(img) ||
      ['Temperatures', 'Load', 'Powers', 'Clocks', 'Data', 'Throughput', 'Levels', 'Factors', 'Fans', 'Voltages', 'Controls'].includes(node.Text);
    if (isCategory && nextHw === hw) nextCat = node.Text;
    for (const c of node.Children) flatten(c, out, nextHw, nextCat);
  } else if (nextHw && node.Value !== undefined) {
    out.push({
      hwType: nextHw.type, hwName: nextHw.name, hwVendor: nextHw.vendor || null,
      category: nextCat || '', name: node.Text,
      value: parseValue(node.Value), raw: node.Value,
    });
  }
  return out;
}

const pick = (sensors, filter) => {
  const s = sensors.find(filter);
  return s && s.value !== null && s.value !== undefined ? s.value : null;
};

class Lhm {
  constructor() {
    this.available = false;
    this.startedByUs = false;
    this.lastError = null;
    this.lastSensors = [];
    this.lastOk = 0;
  }

  async probe() {
    try { await fetchJson(`http://127.0.0.1:${PORT}/data.json`, 800); return true; }
    catch (e) { return false; }
  }

  // Add start-minimized / minimize-to-tray keys so the spawned instance
  // never flashes a window. Harmless if the keys already exist.
  patchConfig() {
    try {
      const cfg = path.join(LHM_DIR, 'LibreHardwareMonitor.config');
      let xml = fs.readFileSync(cfg, 'utf8');
      const want = {
        startMinMenuItem: 'true',
        minTrayMenuItem: 'true',
        minCloseMenuItem: 'true',
        runWebServerMenuItem: 'true',
        listenerPort: String(PORT),
        // loopback only. "+" is an HttpListener wildcard binding every
        // interface, which with auth off serves full host telemetry to the
        // LAN and trips a firewall prompt. Re-asserted every launch so a
        // stale or user-edited config cannot reopen it.
        listenerIp: '127.0.0.1',
        authenticationEnabled: 'false',
      };
      for (const [k, v] of Object.entries(want)) {
        const re = new RegExp(`<add key="${k}" value="[^"]*"`);
        if (re.test(xml)) xml = xml.replace(re, `<add key="${k}" value="${v}"`);
        else xml = xml.replace(/<\/appSettings>/, `    <add key="${k}" value="${v}" />\n  </appSettings>`);
      }
      fs.writeFileSync(cfg, xml);
    } catch (e) { console.error('lhm config patch failed:', e.message); }
  }

  // Attach to an ALREADY-RUNNING LibreHardwareMonitor. Never elevates, never
  // prompts. Safe on every launch.
  async attach() {
    if (process.platform !== 'win32') return false;
    this.available = await this.probe();
    return this.available;
  }

  // Start our bundled copy elevated. This ALWAYS shows a UAC prompt, and on a
  // clean machine LibreHardwareMonitor installs the PawnIO kernel driver as
  // part of first start. Only call with explicit user consent — see
  // requestSensorAccess() in src/main.js.
  //
  // There is deliberately no unelevated spawn attempt first. LibreHardwareMonitor.exe
  // carries a requireAdministrator manifest, so CreateProcess fails with
  // ERROR_ELEVATION_REQUIRED every single time. The previous code tried anyway,
  // swallowed the async 'error' event, set startedByUs on a process that never
  // existed, and then waited 4 s for it to appear — 4 s added to every launch
  // for an outcome that was impossible.
  async elevate() {
    if (process.platform !== 'win32') return false;
    if (await this.probe()) { this.available = true; return true; }
    if (!fs.existsSync(LHM_EXE)) { this.lastError = 'lhm bundle missing'; return false; }
    this.patchConfig();
    try {
      execFile('powershell', ['-NoProfile', '-Command',
        `Start-Process -FilePath '${LHM_EXE.replace(/'/g, "''")}' -WorkingDirectory '${LHM_DIR.replace(/'/g, "''")}' -Verb RunAs -WindowStyle Hidden`],
        err => { if (err) this.lastError = 'elevation declined or failed'; });
      this.startedByUs = true;
    } catch (e) {
      this.lastError = e.message;
    }
    await this.waitUp(30000);   // the user may take a while to answer UAC
    this.available = await this.probe();
    if (!this.available && !this.lastError) this.lastError = 'elevation declined';
    return this.available;
  }

  async waitUp(ms) {
    const end = Date.now() + ms;
    while (Date.now() < end) {
      if (await this.probe()) return true;
      await new Promise(r => setTimeout(r, 700));
    }
    return false;
  }

  async read() {
    try {
      // data.json can take seconds to build under full CPU load — be patient
      const tree = await fetchJson(`http://127.0.0.1:${PORT}/data.json`, 5000);
      this.available = true;
      this.lastSensors = flatten(tree, [], null, null);
      this.lastOk = Date.now();
      return this.lastSensors;
    } catch (e) {
      // tolerate one slow/missed read; blank out after 5 s of silence
      if (Date.now() - this.lastOk < 5000) return this.lastSensors;
      this.available = false;
      return [];
    }
  }
}

module.exports = { Lhm, pick };
