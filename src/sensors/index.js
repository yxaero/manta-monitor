'use strict';
// SensorProvider selection. The UI never knows the platform (brief §3):
// every provider returns the same snapshot shape with nulls for absent data.
// macOS (IOKit/SMC) and Linux (/sys/class/hwmon, /proc) providers slot in here.
const { MockProvider } = require('./mock');

function createProvider({ sim }) {
  if (sim) return new MockProvider();
  if (process.platform === 'win32') {
    const { WindowsProvider } = require('./windows');
    return new WindowsProvider();
  }
  if (process.platform === 'darwin') {
    const { MacProvider } = require('./mac');
    return new MacProvider();
  }
  // TODO: linux -> LinuxProvider (hwmon + /proc + MangoHud) — see README
  console.warn(`no sensor provider for ${process.platform} yet — running simulated`);
  return new MockProvider();
}

module.exports = { createProvider };
