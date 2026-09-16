import Foundation
import WebKit

/// Recreates the exact `window.monitor` surface src/preload.js exposed, so
/// ui/ runs unmodified. Same six members:
///   getInit() -> Promise    set(k, v) -> Promise    resize(h)
///   onSample(cb)  onLink(cb)  onPlacement(cb)  onSensorAccess(cb)
///
/// Promises are matched to replies by an incrementing id, the way ipcRenderer
/// .invoke does. Events go the other way as a direct evaluateJavaScript call.
let bridgeJS = """
(() => {
  const pending = new Map();
  let seq = 0;
  const subs = { sample: [], link: [], placement: [], sensorAccess: [] };

  // A throw anywhere in the panel used to abort silently: the boot sequence is
  // one async IIFE, so an exception in the first ingest() skipped both setMode()
  // and the onSample() subscription, leaving a panel frozen on dashes with no
  // indication of why. Surface it instead.
  const report = (what) => {
    try { window.webkit.messageHandlers.monitor.postMessage({ id: 0, method: 'error', args: [String(what)] }); }
    catch (e) {}
  };
  window.addEventListener('error', e => report((e.error && e.error.stack) || e.message));
  window.addEventListener('unhandledrejection', e =>
    report('unhandled rejection: ' + ((e.reason && e.reason.stack) || e.reason)));

  window.__mantaReply = (id, payload) => {
    const r = pending.get(id);
    if (r) { pending.delete(id); r(payload); }
  };
  window.__mantaEmit = (name, payload) => {
    (subs[name] || []).forEach(cb => { try { cb(payload); } catch (e) {} });
  };

  const call = (method, args) => new Promise(resolve => {
    const id = ++seq;
    pending.set(id, resolve);
    window.webkit.messageHandlers.monitor.postMessage({ id, method, args });
  });

  window.monitor = {
    getInit: () => call('init', []),
    set: (key, value) => call('set', [key, value]),
    resize: h => window.webkit.messageHandlers.monitor.postMessage({ id: 0, method: 'resize', args: [h] }),
    onSample: cb => subs.sample.push(cb),
    onLink: cb => subs.link.push(cb),
    onPlacement: cb => subs.placement.push(cb),
    onSensorAccess: cb => subs.sensorAccess.push(cb),
  };
})();
"""

final class Bridge: NSObject, WKScriptMessageHandler {
    weak var web: WKWebView?
    var onInit: (() -> [String: Any])?
    var onSet: ((String, Any) -> Void)?
    var onResize: ((Double) -> Void)?

    func userContentController(_ c: WKUserContentController, didReceive msg: WKScriptMessage) {
        guard let body = msg.body as? [String: Any],
              let method = body["method"] as? String else { return }
        let id = (body["id"] as? Int) ?? 0
        let args = (body["args"] as? [Any]) ?? []

        switch method {
        case "init":
            reply(id, onInit?() ?? [:])
        case "set":
            if let key = args.first as? String {
                onSet?(key, args.count > 1 ? args[1] : NSNull())
            }
            reply(id, [:])
        case "resize":
            if let h = args.first as? Double { onResize?(h) }
        case "error":
            FileHandle.standardError.write(
                "panel JS error: \((args.first as? String) ?? "?")\n".data(using: .utf8)!)
        default:
            reply(id, [:])
        }
    }

    private func reply(_ id: Int, _ payload: Any) {
        guard id != 0, let js = Bridge.json(payload) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.web?.evaluateJavaScript("window.__mantaReply(\(id), \(js))", completionHandler: nil)
        }
    }

    func emit(_ name: String, _ payload: Any) {
        guard let js = Bridge.json(payload) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.web?.evaluateJavaScript("window.__mantaEmit('\(name)', \(js))", completionHandler: nil)
        }
    }

    static func json(_ o: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(o),
              let d = try? JSONSerialization.data(withJSONObject: o),
              let s = String(data: d, encoding: .utf8) else { return nil }
        return s
    }
}
