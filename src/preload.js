'use strict';
const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('monitor', {
  getInit: () => ipcRenderer.invoke('init'),
  set: (key, value) => ipcRenderer.invoke('set', key, value),
  resize: h => ipcRenderer.send('panel:resize', h),
  onSample: cb => ipcRenderer.on('sample', (_e, snap) => cb(snap)),
  onLink: cb => ipcRenderer.on('link', (_e, st) => cb(st)),
  onPlacement: cb => ipcRenderer.on('placement', (_e, p) => cb(p)),
  onSensorAccess: cb => ipcRenderer.on('sensorAccess', (_e, st) => cb(st)),
});
