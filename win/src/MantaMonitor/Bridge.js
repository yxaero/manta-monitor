// Host bridge injected before ui/panel.js runs.
//
// The Electron build exposed `window.monitor` from a preload script over
// contextBridge. WebView2 has no preload, so the same surface is recreated here
// on top of window.chrome.webview and injected with
// AddScriptToExecuteOnDocumentCreatedAsync. ui/panel.js is unchanged - it
// cannot tell which host it is running in, which is the point: the entire
// visual product ports across without edits.
(function () {
  const pending = new Map();
  let seq = 0;
  const subs = { sample: [], link: [], placement: [], sensorAccess: [] };

  window.chrome.webview.addEventListener('message', e => {
    const m = e.data;
    if (m.id !== undefined && pending.has(m.id)) {
      const resolve = pending.get(m.id);
      pending.delete(m.id);
      resolve(m.result);
      return;
    }
    const list = subs[m.event];
    if (list) list.forEach(cb => cb(m.payload));
  });

  const call = (method, args) => new Promise(resolve => {
    const id = ++seq;
    pending.set(id, resolve);
    window.chrome.webview.postMessage({ id, method, args });
  });

  window.monitor = {
    getInit: () => call('init', []),
    set: (key, value) => call('set', [key, value]),
    resize: h => window.chrome.webview.postMessage({ method: 'resize', args: [h] }),
    // Hands the drag to the host, which hands it to Windows. Fire-and-forget:
    // the window moves under the real drag loop, not under our control.
    drag: () => window.chrome.webview.postMessage({ method: 'drag', args: [] }),
    onSample: cb => subs.sample.push(cb),
    onLink: cb => subs.link.push(cb),
    onPlacement: cb => subs.placement.push(cb),
    onSensorAccess: cb => subs.sensorAccess.push(cb),
  };
})();
