'use strict';
// Flat JSON settings persisted in userData. Single writer (main process).
const fs = require('fs');
const path = require('path');

const DEFAULTS = {
  mode: 'compact',            // compact | full
  pollMs: 1000,               // 500 | 1000 | 2000
  send: false,                // send-to-Manta armed
  theme: { base: 'oceanic', accent: 'lime' },
  launchAtLogin: false,
  // Windows: has the user been asked about elevated sensor access?
  // 'unset' -> ask on first run | 'granted' -> elevate at launch
  // 'declined' -> run reduced, never ask again (re-enable in Settings)
  sensorAccess: 'unset',
  // Manta USB IDs — override in settings.json if a firmware build enumerates
  // differently (numbers, e.g. 121 / 6540 or 0x0079 / 0x198C as decimals)
  mantaVid: null,
  mantaPid: null,
  // Menu-bar appearance. `metrics` is an ordered subset of the ids in
  // TRAY_METRICS (src/main.js); each one draws its own mini graph.
  menubar: {
    metrics: ['cpu'],         // cpu | ram | gpu | temp | net | disk | bat
    graph: 'levels',          // levels | bars | line | off  (off = text only)
                              // levels is a fixed square; bars/line grow wide
    text: true,               // numeric values beside the graph
    ticks: true,              // quarter-scale marks across each level column
  },
};

class Settings {
  constructor(dir) {
    this.file = path.join(dir, 'settings.json');
    this.data = { ...DEFAULTS };
    try {
      const saved = JSON.parse(fs.readFileSync(this.file, 'utf8'));
      this.data = { ...DEFAULTS, ...saved,
        theme: { ...DEFAULTS.theme, ...(saved.theme || {}) },
        menubar: { ...DEFAULTS.menubar, ...(saved.menubar || {}) } };
    } catch (e) { /* first run */ }
  }
  get(key) { return key ? this.data[key] : this.data; }
  set(key, value) {
    this.data[key] = value;
    try {
      fs.mkdirSync(path.dirname(this.file), { recursive: true });
      fs.writeFileSync(this.file, JSON.stringify(this.data, null, 2));
    } catch (e) { console.error('settings save failed:', e.message); }
  }
}

module.exports = { Settings, DEFAULTS };
