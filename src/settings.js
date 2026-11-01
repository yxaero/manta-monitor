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
  // Force one Manta USB ID instead of every factory one (src/manta-link.js).
  // Numbers, e.g. 6708 / 2099 for 0x1A34 / 0x0833. null = all factory IDs.
  mantaVid: null,
  mantaPid: null,
  // GPU sent to the Manta (protocol/gpus.md): null = auto, the first GPU;
  // else {id, name}.
  mantaGpu: null,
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
