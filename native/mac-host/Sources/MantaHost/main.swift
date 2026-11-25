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
    var selfCheck = false      // --shot or --dump: a tool run that quits on its own
    var link: MantaLink?

    /// Posted by a copy that stands down because this one is already running.
    static let openedAgain = Notification.Name("com.genki.mantamonitor.opened-again")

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
        let args = CommandLine.arguments
        let shooting = args.firstIndex(of: "--shot").map { $0 + 1 < args.count } ?? false
        selfCheck = shooting || args.contains("--dump")

        // One copy per user, as the Electron build (requestSingleInstanceLock),
        // Windows (a mutex) and Linux are. A second copy - typically a new
        // download opened while the old one still runs from Applications -
        // kept its own settings in memory and saved all of them on every
        // change, so each copy overwrote the other's choices (the GPU sent to
        // the pad among them), and both streamed to the pad. It stands down
        // here, before the helper, the status item or the pad are touched,
        // and shows the running copy's panel the way opening a running app
        // brings it forward. Here rather than before NSApplication, so that
        // LaunchServices sees an ordinary launch and quit, not a process that
        // vanished before checking in. --shot and --dump run beside the
        // user's copy, like the Windows self-checks.
        if !selfCheck, let other = runningCopy() {
            hostLog("already running (pid \(other.processIdentifier), \(other.bundleURL?.path ?? "unknown path")); this copy exits")
            DistributedNotificationCenter.default().postNotificationName(
                AppDelegate.openedAgain, object: nil, userInfo: nil, deliverImmediately: true)
            NSApp.terminate(nil)
            return
        }
        if !selfCheck {
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(openedAgain(_:)), name: AppDelegate.openedAgain,
                object: nil, suspensionBehavior: .deliverImmediately)
        }

        let helperPath = [
            ProcessInfo.processInfo.environment["MANTA_MAC_HELPER"],
            resourceDir.appendingPathComponent("manta-sensors").path,
            "native/mac-sensors/.build/release/manta-sensors",
        ].compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0) }
        sensors = Sensors(helperPath: helperPath)
        sensors.gpuChoice = settings.get("mantaGpu") ?? NSNull()     // normalised on load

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
        if shooting {
            // --shot draws into a window no one sees, so WebKit runs the page
            // as hidden (document.visibilityState 'hidden'), and a hidden page
            // never advances CSS transitions: a switch that is ON from init —
            // SEND TO MANTA with send:true — was captured with its knob still
            // OFF beside its own "ON" label. With transitions and animations
            // off, every style lands at once, which is what a still should
            // show anyway. The panel's own prefers-reduced-motion rule does
            // the same for transitions. Before load, so it is in place before
            // init sets a single control.
            cfg.userContentController.addUserScript(
                WKUserScript(source: shotStillJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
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

        // (--conformance, --selftest-gpus, --selftest-sysmon and
        // --selftest-settings run before NSApplication — see the bottom of
        // this file.)
        setbuf(stdout, nil)

        // --dump: print one snapshot as JSON and exit. Lets the native and
        // Electron providers be diffed field by field rather than eyeballed.
        // stderr gets "frame: f1 01 01 ..." - the first 10 bytes the link
        // sends for that same sample, which come from its readings, not from
        // the rounded values in the JSON (protocol/sysmon-v1.md section 3,
        // rule 6). With stderr closed the line is dropped and --dump still
        // exits 0 (writeStderr).
        if CommandLine.arguments.contains("--dump") {
            // 4.5s, deliberately off the 1.0s sampling phase: landing in the
            // same runloop turn as a tick leaves ~0 elapsed time, and every
            // rate-derived field (disk and network throughput) then reads 0.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { [weak self] in
                guard let self else { return }
                var snap = self.sensors.sample(to: self.link)
                snap["__link"] = self.link?.status() ?? [:]
                if let d = try? JSONSerialization.data(withJSONObject: snap, options: [.sortedKeys]),
                   let s = String(data: d, encoding: .utf8) { print(s) }
                if let f = self.link?.frame {
                    writeStderr("frame: \(MantaLink.hex(f))\n")
                }
                NSApp.terminate(nil)
            }
        }

        // --shot <dir>: render the panel offscreen and exit. The native
        // equivalent of the Electron build's --screenshot self-check, and the
        // only way to see the UI without Screen Recording permission.
        if shooting, let i = args.firstIndex(of: "--shot") {
            let dir = URL(fileURLWithPath: args[i + 1])
            forceEmit = true
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let host = NSWindow(contentRect: web.frame, styleMask: [.borderless],
                                backing: .buffered, defer: false)
            host.contentView = web           // a view must be in a window to snapshot
            host.orderBack(nil)
            // --eval <js>: run in the panel once it has had a few samples, and
            // before the shot. It drives the panel's own controls — its GPU
            // picker, say — so the round trip panel → applySetting → next
            // poll → panel is what gets captured, not just the default state.
            if let j = args.firstIndex(of: "--eval"), j + 1 < args.count {
                let js = args[j + 1]
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    self?.web.evaluateJavaScript(js) { r, err in
                        print("EVAL \(err.map { "error: \($0.localizedDescription)" } ?? String(describing: r ?? "ok"))")
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
                self?.shoot(dir: dir, name: "panel") {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    // Quit from the menu, --dump, --shot and a logout all end here. The sensor
    // helper is ended with the app: a healthy one would die of SIGPIPE on its
    // next line anyway, but one that hangs never writes that line and stayed
    // behind as an orphan. (A crash or a kill skips this; manta-sensors
    // watches for its parent's exit itself.)
    func applicationWillTerminate(_ note: Notification) {
        timer?.invalidate()
        sensors?.stop()
    }

    /// Another running copy of this app for this user that started before
    /// this one: by bundle id, so a copy at any path counts, and so does the
    /// Electron build, which has the same id and the same settings.json. Two
    /// copies opened at the same moment would each see the other and both
    /// leave, so only the later one stands down (launch time, then pid).
    /// nil for an unbundled development binary, which has no bundle id.
    private func runningCopy() -> NSRunningApplication? {
        guard let id = Bundle.main.bundleIdentifier else { return nil }
        let me = NSRunningApplication.current
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).first { other in
            guard other.processIdentifier != me.processIdentifier, !other.isTerminated else { return false }
            if let a = other.launchDate, let b = me.launchDate, a != b { return a < b }
            return other.processIdentifier < me.processIdentifier
        }
    }

    /// A second copy was opened and stood down: show this copy's panel, so
    /// opening the app again visibly does something.
    @objc private func openedAgain(_ note: Notification) {
        if !panelShown, let button = item?.button {
            panel.show(under: button)
            bridge.emit("sample", latest)
        }
        hostLog("opened again while running: panel \(panelShown ? "shown" : "not shown")")
    }

    /// The same copy opened again (Finder, Spotlight, `open`): LaunchServices
    /// sends it here instead of starting a second process. Same answer.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !selfCheck { openedAgain(Notification(name: AppDelegate.openedAgain)) }
        return false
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
            print("TRAY \(dir.appendingPathComponent("tray.png").path) \(cfg0.metrics.joined(separator: "+")) \(cfg0.graph) \(Int(icon.size.width))x\(Int(icon.size.height))pt")
        }
        print("TOOLTIP \((item?.button?.toolTip ?? "none").replacingOccurrences(of: "\n", with: " | "))")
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
        // Clamped here as well as on load and on set: an interval of 0 or
        // less makes Foundation fire the timer about every 0.1 ms, which kept
        // half a core busy for as long as the app ran.
        let ms = Settings.pollMs(settings.get("pollMs")) ?? 1000
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Double(ms) / 1000, repeats: true) { [weak self] _ in
            self?.tick()
        }
        tick()
    }

    /// One poll. Sensors.sample hands the link the readings and returns the
    /// snapshot rounded for display; it is the only way to take a sample,
    /// and --selftest-sysmon runs that same call.
    private func tick() {
        let snap = sensors.sample(to: link)
        latest = snap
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
            "link": link?.status() ?? ["armed": false, "connected": false, "count": 0, "pads": 0],
            // What macOS has registered, not what settings.json says: the
            // switch must not read ON for an app that will not start at login
            // (a 0.1 file with launchAtLogin true, say).
            "launchAtLogin": LoginItem.isOn,
            "latest": latest.isEmpty ? NSNull() : latest,
        ]
    }

    private func applySetting(_ key: String, _ value: Any) {
        var value = value
        switch key {
        // mantaGpu is stored the way it is resolved, so what init.settings
        // hands back to the panel is exactly the choice being applied.
        case "mantaGpu": value = GPUs.normalizeChoice(value)
        // 250...5000 ms, as Linux and Windows store it; a value that is not a
        // number is ignored and the current rate kept, as on Linux.
        case "pollMs":
            guard let ms = Settings.pollMs(value) else {
                hostLog("settings: ignored pollMs \(value), not a number")
                return
            }
            value = ms
        default: break
        }
        settings.set(key, value)
        switch key {
        case "pollMs": startSampling()
        case "send":
            link?.setArmed((value as? Bool) ?? false)
            redrawStatusItem()
        case "theme", "menubar": redrawStatusItem()
        // Next poll: the pad, the menu-bar GPU metric and the panel all switch
        // together, because all three read the snapshot's `gpu`.
        case "mantaGpu": sensors.gpuChoice = value
        // A --shot click is saved like any other (NATIVE-PREVIEW.md), but a
        // capture run of a build folder must not add itself to the user's
        // login items.
        case "launchAtLogin":
            if selfCheck { hostLog("launch at login: not changed by --shot / --dump") }
            else { LoginItem.set((value as? Bool) ?? false) }
        default: break
        }
    }

    /// `h` is the whole window: panel.js reportHeight() counts .drop's margins
    /// in, as the Windows and Linux hosts take it. The 24 pt this used to add
    /// held the card's shadow, a translucent band under the panel; the card has
    /// no shadow now, so it was an empty strip that could still take clicks.
    private func resizePanel(_ h: Double) {
        let clamped = min(max(h, 120), (NSScreen.main?.visibleFrame.height ?? 800) - 40)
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
        button.font = TrayIcon.titleFont
        button.title = cfg.text ? " " + TrayIcon.title(cfg: cfg, snapshot: latest) : ""
        button.toolTip = TrayIcon.tooltip(cfg: cfg, snapshot: latest, link: link?.status())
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

// --shot only: no transitions or animations, so the capture shows each
// control in its final state (see the --shot setup in applicationDidFinish-
// Launching). At document start the document element exists but <head> does
// not yet, so the rule goes on the document element.
let shotStillJS = """
(() => {
  const s = document.createElement('style');
  s.id = 'manta-shot-still';
  s.textContent = '*,*::before,*::after{transition:none!important;animation:none!important}';
  (document.head || document.documentElement).appendChild(s);
})();
"""

// --conformance <test-vectors.json>: run the shared golden vectors through
// MantaLink.encodeSysmon. Same file the JS, Python and C# encoders are held
// to, so a drift in any one of them shows up here rather than on the pad.
// Held to the same checks as scripts/check-protocol.js: the first 10 bytes
// match `expect`, the frame is 64 bytes, and bytes 10..63 are zero.
//
// `expect` is the first 10 bytes, as every other runner holds it. A vector
// listing fewer or more is a FAIL that says so: this used to compare only as
// many bytes as `expect` listed, so a 4-byte expect passed with bytes 4-9
// unchecked, and an 11-byte one passed too.
//
// A run that checked nothing is a failure, not "passed: 0/0": a missing,
// unreadable or unparsable file, one with no "vectors" array, an empty array,
// or a vector with no snapshot or expect all count as FAIL, so a mistyped
// path in a release checklist exits 1. Reasons are fixed ASCII strings rather
// than Foundation's localised errors, which carry curly quotes.
func runConformance(_ path: String?) -> Bool {
    var pass = 0, fail = 0
    var vectors: [Any] = []
    var unread: String?
    if let path {
        let fm = FileManager.default
        if !fm.fileExists(atPath: path) {
            unread = "no such file"
        } else if let raw = try? Data(contentsOf: URL(fileURLWithPath: path)) {
            if let doc = try? JSONSerialization.jsonObject(with: raw) {
                if let v = (doc as? [String: Any])?["vectors"] as? [Any] {
                    vectors = v
                    if v.isEmpty { unread = "\"vectors\" array is empty" }
                } else {
                    unread = "no \"vectors\" array"
                }
            } else {
                unread = "not valid JSON"
            }
        } else {
            unread = "cannot be read"
        }
    } else {
        unread = "no path given: --conformance <test-vectors.json>"
    }
    if let unread {
        fail += 1
        print("  FAIL vectors file read (\(path ?? "none")): \(unread)")
    }
    for (n, item) in vectors.enumerated() {
        let v = item as? [String: Any] ?? [:]
        let name = (v["name"] as? String) ?? "vector #\(n)"
        let want = ((v["expect"] as? String) ?? "").lowercased()
            .split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let snap = v["snapshot"] as? [String: Any], !want.isEmpty else {
            fail += 1
            print("  FAIL \(name)\n       malformed vector: needs a snapshot object and an expect string")
            continue
        }
        let buf = MantaLink.encodeSysmon(snap)
        let got = MantaLink.hex(buf).split(separator: " ").map(String.init)
        let tailOk = buf.count == MantaLink.frameBytes && buf.dropFirst(10).allSatisfy { $0 == 0 }
        if got == want && tailOk {
            pass += 1
            print("  ok   \(name)")
        } else {
            fail += 1
            print("  FAIL \(name)\n       want \(want.joined(separator: " "))\n       got  \(got.joined(separator: " "))")
            if want.count != 10 { print("       expect lists \(want.count) bytes; it must be the first 10 of the frame") }
            if !tailOk { print("       frame must be \(MantaLink.frameBytes) bytes with bytes 10..63 zero, got \(buf.count) bytes") }
        }
    }
    print(fail == 0 ? "\nprotocol conformance passed: \(pass)/\(pass)"
                    : "\nprotocol conformance FAILED: \(fail) of \(pass + fail)")
    return fail == 0
}

// A standard stream closed at launch (`2>&-`, a job runner that closes fd 2)
// is reopened on /dev/null before anything else runs. Otherwise the next
// file or pipe the app opens is given that number - with stderr closed, the
// sensor helper's pipe became fd 2 - and a line meant for stderr is written
// into whatever holds it, or fails (writeStderr).
for fd: Int32 in 0...2 where fcntl(fd, F_GETFD) == -1 {
    let null = open("/dev/null", fd == 0 ? O_RDONLY : O_WRONLY)
    if null >= 0 && null != fd { dup2(null, fd); close(null) }
}

// --version: the bundle's CFBundleShortVersionString, which
// scripts/bundle-mac-host.sh writes - the figure the Linux host's --version
// and the Windows FileVersion give. Starts nothing.
if CommandLine.arguments.contains("--version") {
    let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    print("Manta Monitor " + (v ?? "(not bundled: no version)"))
    exit(0)
}

// Before NSApplication, like --selftest-gpus: the encoder is pure, so there
// is no reason to put up a menu-bar item, start the sensor helper or open the
// HID manager just to check bytes.
if let i = CommandLine.arguments.firstIndex(of: "--conformance") {
    setbuf(stdout, nil)
    let a = CommandLine.arguments
    let path = i + 1 < a.count && !a[i + 1].hasPrefix("--") ? a[i + 1] : nil
    exit(runConformance(path) ? 0 : 1)
}

// --selftest-gpus [gpu-selection-vectors.json]: the GPU list and selection
// rules (GPUs.swift) on synthetic lists — identical cards, a vanished card, no
// GPU — that an M1 cannot produce, plus the shared golden cases when a path
// is given. Before NSApplication, so no menu-bar item flashes up.
if let i = CommandLine.arguments.firstIndex(of: "--selftest-gpus") {
    setbuf(stdout, nil)
    let a = CommandLine.arguments
    let vectors = i + 1 < a.count && !a[i + 1].hasPrefix("--") ? a[i + 1] : nil
    exit(GPUs.selfTest(vectors: vectors) ? 0 : 1)
}

// --selftest-sysmon: which values the pad is sent (MantaLink.selfTest) - the
// readings, not the panel's rounded snapshot (protocol/sysmon-v1.md section
// 3, rule 6) - for the GPU that is sent. It runs the app's own poll,
// Sensors.sample, on fixed readings, with a link that opens no HID device:
// no helper, no menu-bar item, so before NSApplication too.
if CommandLine.arguments.contains("--selftest-sysmon") {
    setbuf(stdout, nil)
    exit(MantaLink.selfTest() ? 0 : 1)
}

// --selftest-settings: settings.json as this host reads it, in memory — the
// poll-rate table Windows (--check-protocol) and Linux
// (tests/test_settings.py) are held to, and the theme / menubar merge with
// Linux's rule for a hand-edited value of the wrong type. No settings file
// is read or written.
if CommandLine.arguments.contains("--selftest-settings") {
    setbuf(stdout, nil)
    exit(Settings.selfTest() ? 0 : 1)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)      // menu-bar only, no Dock icon
app.run()
