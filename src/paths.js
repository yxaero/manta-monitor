'use strict';
// Single source of truth for paths to files OUTSIDE the JavaScript bundle.
//
// Why this file exists: once packaged, app code lives inside `app.asar`, a
// virtual filesystem that only Node's fs layer understands. CreateProcess,
// PowerShell and the OS loader cannot read it. So any binary or script that
// ANOTHER process has to open must ship via electron-builder `extraResources`
// (landing in `process.resourcesPath`) and be resolved here — never through
// `__dirname`, which silently resolves into the asar and fails at runtime.
//
// This was a live bug: lhm/ and scripts/ were both __dirname-relative, so the
// first packaged build would have shipped an app that could neither start
// LibreHardwareMonitor nor install the FPS service.
//
// Note fs.existsSync() returns TRUE for a path inside the asar, so an
// existence check is not enough to catch the mistake — hence one resolver
// rather than probing.

const path = require('path');

// Tolerate being required outside Electron (conformance tests, tooling).
let app = null;
try { ({ app } = require('electron')); } catch (e) { /* not in Electron */ }

const isPackaged = !!(app && app.isPackaged);

// Dev: the repo root. Packaged: <install>/resources, where extraResources land.
const base = isPackaged
  ? process.resourcesPath
  : path.join(__dirname, '..');

module.exports = {
  isPackaged,
  base,

  // Windows: bundled LibreHardwareMonitor (extraResources → resources/lhm)
  lhmDir: path.join(base, 'lhm'),
  lhmExe: path.join(base, 'lhm', 'LibreHardwareMonitor.exe'),

  // PowerShell helpers (extraResources → resources/scripts)
  script: name => path.join(base, 'scripts', name),

  // macOS: Swift sensor helper. Packaged it sits directly in Resources/;
  // in dev it is wherever SwiftPM last built it, universal path first.
  macHelperCandidates: [
    process.env.MANTA_MAC_HELPER,
    isPackaged
      ? path.join(base, 'manta-sensors')
      : path.join(base, 'native', 'mac-sensors', '.build', 'apple', 'Products', 'Release', 'manta-sensors'),
    path.join(base, 'native', 'mac-sensors', '.build', 'release', 'manta-sensors'),
    path.join(process.resourcesPath || '', 'manta-sensors'),
  ].filter(Boolean),
};
