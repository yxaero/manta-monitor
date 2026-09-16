import Cocoa
import WebKit

// Native menu-bar host for Manta Monitor. ui/ is loaded verbatim — the same
// files the Electron build and the Windows host use — and Bridge.swift
// recreates the window.monitor surface it expects.

final class AppDelegate: NSObject, NSApplicationDelegate {
    var item: NSStatusItem!
    var panel: PanelWindow!
    var web: WKWebView!
    var panelShown: Bool { panel?.isVisible ?? false }
    let bridge = Bridge()
    let settings = Settings()
    var sensors: Sensors!
    var timer: Timer?
    var latest: [String: Any] = [:]
    var trayHistory: [String: [Double]] = [:]
    var forceEmit = false      // --shot: the popover is never shown
    var link: MantaLink?

    private var resourceDir: URL {
        // Inside a .app this is Contents/Resources; when run straight from
        // .build during development, fall back to the repo checkout.
        if let r = Bundle.main.resourceURL,
           FileManager.default.fileExists(atPath: r.appendingPathComponent("ui/index.html").path) {
            return r
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        let helperPath = [
            ProcessInfo.processInfo.environment["MANTA_MAC_HELPER"],
            resourceDir.appendingPathComponent("manta-sensors").path,
            "native/mac-sensors/.build/release/manta-sensors",
        ].compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0) }
        sensors = Sensors(helperPath: helperPath)

        // ── status item ──
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(statusClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        redrawStatusItem()

        // after the status item exists: its onStatus callback redraws the icon
        link = MantaLink(vid: settings.get("mantaVid") as? Int,
                         pid: settings.get("mantaPid") as? Int) { [weak self] st in
            self?.bridge.emit("link", st)
            self?.redrawStatusItem()
        }
        link?.setArmed((settings.get("send") as? Bool) ?? false)

        // ── web view ──
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(UISchemeHandler(root: resourceDir),
                                forURLScheme: UISchemeHandler.scheme)
        cfg.userContentController.add(bridge, name: "monitor")
        cfg.userContentController.addUserScript(
            WKUserScript(source: bridgeJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 416, height: 620), configuration: cfg)
        web.setValue(false, forKey: "drawsBackground")
        bridge.web = web
        bridge.onInit = { [weak self] in self?.initPayload() ?? [:] }
        bridge.onSet = { [weak self] k, v in self?.applySetting(k, v) }
        bridge.onResize = { [weak self] h in self?.resizePanel(h) }

        web.load(URLRequest(url: UISchemeHandler.indexURL))

        panel = PanelWindow(content: web)
        panel.onDismiss = { [weak self] in self?.hidePanel() }

        startSampling()

        // --conformance <vectors.json>: run the shared golden vectors through
        // this encoder. Same file the JS and Python encoders are held to, so a
        // drift in any one of the three shows up here rather than on the pad.
        let a = CommandLine.arguments
        setbuf(stdout, nil)
        if let i = a.firstIndex(of: "--conformance"), i + 1 < a.count {
            var pass = 0, fail = 0
            if let raw = try? Data(contentsOf: URL(fileURLWithPath: a[i + 1])),
               let doc = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
               let vectors = doc["vectors"] as? [[String: Any]] {
                for v in vectors {
                    let snap = (v["snapshot"] as? [String: Any]) ?? [:]
                    let want = ((v["expect"] as? String) ?? "").lowercased()
                    let got = MantaLink.encodeSysmon(snap).prefix(want.split(separator: " ").count)
                        .map { String(format: "%02x", $0) }.joined(separator: " ")
                    if got == want { pass += 1; print("  ok   \(v["name"] ?? "")") }
                    else { fail += 1; print("  FAIL \(v["name"] ?? "")\n       want \(want)\n       got  \(got)") }
                }
            }
            print(fail == 0 ? "\nprotocol conformance passed: \(pass)/\(pass)"
                            : "\nprotocol conformance FAILED: \(fail) of \(pass + fail)")
            fflush(stdout)
            exit(fail == 0 ? 0 : 1)
        }

        // --dump: print one snapshot as JSON and exit. Lets the native and
        // Electron providers be diffed field by field rather than eyeballed.
        if CommandLine.arguments.contains("--dump") {
            // 4.5s, deliberately off the 1.0s sampling phase: landing in the
            // same runloop turn as a tick leaves ~0 elapsed time, and every
            // rate-derived field (disk and network throughput) then reads 0.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { [weak self] in
                guard let self else { return }
                var snap = self.sensors.snapshot()
                snap["__link"] = self.link?.status() ?? [:]
                if let d = try? JSONSerialization.data(withJSONObject: snap, options: [.sortedKeys]),
                   let s = String(data: d, encoding: .utf8) { print(s) }
                NSApp.terminate(nil)
            }
        }

        // --shot <dir>: render the panel offscreen and exit. The native
        // equivalent of the Electron build's --screenshot self-check, and the
        // only way to see the UI without Screen Recording permission.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--shot"), i + 1 < args.count {
            let dir = URL(fileURLWithPath: args[i + 1])
            forceEmit = true
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let host = NSWindow(contentRect: web.frame, styleMask: [.borderless],
                                backing: .buffered, defer: false)
            host.contentView = web           // a view must be in a window to snapshot
            host.orderBack(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
                self?.shoot(dir: dir, name: "panel") {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    private func shoot(dir: URL, name: String, done: @escaping () -> Void) {
        // Give the view a tall frame FIRST: .drop is max-height:calc(100vh-22px),
        // so measuring inside a 620pt view just reports 620 and the capture
        // stops at the fold, hiding storage and network.
        web.frame = NSRect(x: 0, y: 0, width: 416, height: 1500)
        web.window?.setContentSize(web.frame.size)
        // also dump the status-item art, which no window capture can reach
        let cfg0 = TrayIcon.Config(settings: settings)
        if let icon = TrayIcon.render(cfg: cfg0, history: trayHistory, snapshot: latest),
           let tiff = icon.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: dir.appendingPathComponent("tray.png"))
            print("TRAY \(dir.appendingPathComponent("tray.png").path) \(cfg0.metrics.joined(separator: "+")) \(cfg0.graph)")
        }
        web.evaluateJavaScript("(document.querySelector('.drop')||document.body).scrollHeight") { [weak self] h, _ in
            guard let self else { return done() }
            if let hh = h as? Double {
                self.web.frame = NSRect(x: 0, y: 0, width: 416, height: min(hh + 24, 1500))
                self.web.window?.setContentSize(self.web.frame.size)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                let cfg = WKSnapshotConfiguration()
                cfg.rect = self.web.bounds
                self.web.takeSnapshot(with: cfg) { image, err in
                    if let image, let tiff = image.tiffRepresentation,
                       let rep = NSBitmapImageRep(data: tiff),
                       let png = rep.representation(using: .png, properties: [:]) {
                        let f = dir.appendingPathComponent("\(name).png")
                        try? png.write(to: f)
                        print("SHOT \(f.path) \(Int(image.size.width))x\(Int(image.size.height))")
                    } else {
                        print("SHOT FAILED \(err?.localizedDescription ?? "unknown")")
                    }
                    done()
                }
            }
        }
    }

    // ── sampling ─────────────────────────────────────────────────────────────
    private func startSampling() {
        let ms = (settings.get("pollMs") as? Int) ?? 1000
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Double(ms) / 1000, repeats: true) { [weak self] _ in
            self?.tick()
        }
        tick()
    }

    private func tick() {
        let snap = sensors.snapshot()
        latest = snap
        link?.update(snap)
        pushTrayHistory(snap)
        redrawStatusItem()
        if panelShown || forceEmit { bridge.emit("sample", snap) }
    }

    // ── bridge handlers ──────────────────────────────────────────────────────
    private func initPayload() -> [String: Any] {
        [
            "settings": settings.data,
            "simulated": false,
            "platform": "darwin",
            "link": link?.status() ?? ["armed": false, "connected": false, "pads": 0],
            "launchAtLogin": (settings.get("launchAtLogin") as? Bool) ?? false,
            "latest": latest.isEmpty ? NSNull() : latest,
        ]
    }

    private func applySetting(_ key: String, _ value: Any) {
        settings.set(key, value)
        switch key {
        case "pollMs": startSampling()
        case "send":
            link?.setArmed((value as? Bool) ?? false)
            redrawStatusItem()
        case "theme", "menubar": redrawStatusItem()
        default: break
        }
    }

    private func resizePanel(_ h: Double) {
        let clamped = min(max(h + 24, 120), (NSScreen.main?.visibleFrame.height ?? 800) - 40)
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.panel else { return }
            let size = NSSize(width: 416, height: clamped)
            self.web.frame = NSRect(origin: .zero, size: size)
            panel.setContentSize(size)
            // The panel hangs from the menu bar, so it grows downwards: hold the
            // top edge still rather than letting the window walk up the screen.
            if panel.isVisible, let button = self.item?.button { panel.show(under: button) }
        }
    }

    private func hidePanel() { panel?.hide() }

    // ── status item ──────────────────────────────────────────────────────────
    private func pushTrayHistory(_ snap: [String: Any]) {
        for id in TrayIcon.metricOrder {
            let v = TrayIcon.value(id, snap) ?? 0
            var h = trayHistory[id] ?? Array(repeating: v, count: 16)
            h.append(v)
            if h.count > 16 { h.removeFirst() }
            trayHistory[id] = h
        }
    }

    private func redrawStatusItem() {
        // MantaLink emits its first status from inside init, which can land
        // before the status item is built — an implicitly-unwrapped `item`
        // then traps and takes the whole app down at launch.
        guard let item, let button = item.button else { return }
        let cfg = TrayIcon.Config(settings: settings)
        button.image = TrayIcon.render(cfg: cfg, history: trayHistory, snapshot: latest)
        button.image?.isTemplate = cfg.graph == "off"
        button.title = cfg.text ? " " + TrayIcon.title(cfg: cfg, snapshot: latest) : ""
    }

    @objc private func statusClicked() {
        guard let event = NSApp.currentEvent, let button = item.button else { return }
        if event.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(withTitle: "Quit Manta Monitor", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            item.menu = menu
            button.performClick(nil)
            item.menu = nil
            return
        }
        if panelShown {
            hidePanel()
        } else {
            panel.show(under: button)
            bridge.emit("sample", latest)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)      // menu-bar only, no Dock icon
app.run()
