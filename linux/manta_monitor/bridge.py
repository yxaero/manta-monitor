"""The window.monitor surface, for WebKit2GTK.

Recreates exactly what src/preload.js exposed to the Electron build, so ui/
runs unmodified - the same contract the Mac host's Bridge.swift and the
Windows host's Bridge.js keep:

    getInit() -> Promise    set(k, v) -> Promise    resize(h)    drag()
    onSample(cb)  onLink(cb)  onPlacement(cb)  onSensorAccess(cb)

WebKitGTK and WKWebView share the script-message API, so the page half is the
Mac's, plus drag() from the Windows host (the panel calls it when the header
is pressed, and only if it exists). One message of its own, outside the
surface: 'zoom', the page's devicePixelRatio, as the page starts and whenever
it changes. WebKitGTK zooms the page by the desktop's font DPI, and the host
sizes the window in GTK px from the CSS px resize(h) asks for.

Everything here is GTK-free: the host hands in a run_js callable.
"""
import json
import math

BRIDGE_JS = r"""
(() => {
  const pending = new Map();
  let seq = 0;
  const subs = { sample: [], link: [], placement: [], sensorAccess: [] };
  const post = m => window.webkit.messageHandlers.monitor.postMessage(m);

  // The panel boots in one async IIFE, so a throw in its first ingest() used
  // to abort silently and leave it frozen on dashes. Surface it instead.
  const report = what => { try { post({ id: 0, method: 'error', args: [String(what)] }); } catch (e) {} };
  window.addEventListener('error', e => report((e.error && e.error.stack) || e.message));
  window.addEventListener('unhandledrejection', e =>
    report('unhandled rejection: ' + ((e.reason && e.reason.stack) || e.reason)));

  window.__mantaReply = (id, payload) => {
    const r = pending.get(id);
    if (r) { pending.delete(id); r(payload); }
  };
  window.__mantaEmit = (name, payload) => {
    (subs[name] || []).forEach(cb => { try { cb(payload); } catch (e) { report(e && e.stack || e); } });
  };

  const call = (method, args) => new Promise(resolve => {
    const id = ++seq;
    pending.set(id, resolve);
    post({ id, method, args });
  });

  window.monitor = {
    getInit: () => call('init', []),
    set: (key, value) => call('set', [key, value]),
    resize: h => post({ id: 0, method: 'resize', args: [h] }),
    drag: () => post({ id: 0, method: 'drag', args: [] }),
    onSample: cb => subs.sample.push(cb),
    onLink: cb => subs.link.push(cb),
    onPlacement: cb => subs.placement.push(cb),
    onSensorAccess: cb => subs.sensorAccess.push(cb),
  };

  // A font DPI change re-zooms the page, which changes its size in CSS px.
  // Text laid out at another zoom also takes a few px more or less (a panel
  // opened at 120 dpi and switched to 96 came up 5 px short and scrolled),
  // and the card the host stretches to the window's width (FILL_CSS) is
  // measured at the width it has, which changes once the host has the new
  // zoom. So the panel measures itself again on every resize:
  // reportHeight() is panel.js's own, and asks the host for a height only
  // when it changed.
  let dpr = 0;
  const zoom = () => {
    if (window.devicePixelRatio !== dpr) {
      dpr = window.devicePixelRatio;
      post({ id: 0, method: 'zoom', args: [dpr] });
    }
    try {
      if (typeof window.reportHeight === 'function') window.reportHeight();
    } catch (e) { report(e && e.stack || e); }
  };
  zoom();
  window.addEventListener('resize', zoom);
})();
"""


def _clean(o):
    """JSON-safe copy: NaN/Infinity become null, as JSON.stringify would."""
    if isinstance(o, float) and not math.isfinite(o):
        return None
    if isinstance(o, dict):
        return {str(k): _clean(v) for k, v in o.items()}
    if isinstance(o, (list, tuple)):
        return [_clean(v) for v in o]
    return o


def to_json(o):
    # ensure_ascii also escapes U+2028/U+2029, which are legal in JSON but
    # end a statement in JavaScript source.
    return json.dumps(_clean(o), separators=(",", ":"), ensure_ascii=True)


class Bridge:
    def __init__(self, run_js, on_init, on_set, on_resize=None, on_drag=None, log=None, on_zoom=None):
        self.run_js = run_js
        self.on_init = on_init
        self.on_set = on_set
        self.on_resize = on_resize or (lambda h: None)
        self.on_drag = on_drag or (lambda: None)
        self.on_zoom = on_zoom or (lambda dpr: None)
        self.log = log or (lambda m: None)
        # Set by the page's first getInit(). Until then the bridge script may
        # not be in the page yet (the view starts on about:blank), and an
        # emit would only be a "__mantaEmit is not a function" error; the
        # init reply carries the latest sample anyway.
        self.ready = False

    def handle(self, msg):
        if not isinstance(msg, dict) or not isinstance(msg.get("method"), str):
            return
        method = msg["method"]
        try:
            mid = int(msg.get("id") or 0)
        except (TypeError, ValueError):
            mid = 0
        args = msg.get("args") if isinstance(msg.get("args"), list) else []
        try:
            if method == "init":
                self.ready = True
                self.reply(mid, self.on_init())
            elif method == "set":
                key = args[0] if args and isinstance(args[0], str) else None
                result = self.on_set(key, args[1] if len(args) > 1 else None) if key else None
                self.reply(mid, result if result is not None else {})
            elif method == "resize":
                if args and isinstance(args[0], (int, float)):
                    self.on_resize(float(args[0]))
            elif method == "zoom":
                if args and isinstance(args[0], (int, float)) and not isinstance(args[0], bool):
                    self.on_zoom(float(args[0]))
            elif method == "drag":
                self.on_drag()
            elif method == "error":
                self.log("panel JS error: %s" % (args[0] if args else "?"))
            else:
                self.log("bridge: unknown method %s" % method)
                self.reply(mid, {})
        except Exception as e:                       # one bad call must not kill the bridge
            self.log("bridge: %s failed: %s" % (method, e))
            self.reply(mid, {})

    def reply(self, mid, payload):
        if mid:
            self.run_js("window.__mantaReply(%d, %s)" % (mid, to_json(payload)))

    def emit(self, name, payload):
        if not self.ready:
            return
        self.run_js("window.__mantaEmit(%s, %s)" % (json.dumps(name), to_json(payload)))
