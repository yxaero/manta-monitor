import Cocoa

/// Port of drawTrayIcon() from src/main.js. Same four styles — levels (a fixed
/// 18pt square of per-metric columns), bars, line, and the Manta M when the
/// graph is off — the same 17 degree lean, quarter-scale ticks and grey track.
/// Bars and line are history, one 16pt band per metric, so they grow wider
/// with each metric added (historyImage).
enum TrayIcon {
    static let metricOrder = ["cpu", "ram", "gpu", "temp", "net", "disk", "bat"]
    // TRAY_METRICS[id].label in main.js: the names the hover text uses.
    static let labels: [String: String] = [
        "cpu": "CPU", "ram": "RAM", "gpu": "GPU", "temp": "TEMP", "net": "NET", "disk": "DISK", "bat": "BATT",
    ]

    static let accents: [String: NSColor] = [
        "mono": NSColor(srgbRed: 242/255, green: 245/255, blue: 250/255, alpha: 1),
        "lime": NSColor(srgbRed: 200/255, green: 241/255, blue: 53/255, alpha: 1),
        "orange": NSColor(srgbRed: 1.0, green: 122/255, blue: 26/255, alpha: 1),
        "red": NSColor(srgbRed: 1.0, green: 59/255, blue: 71/255, alpha: 1),
        "blue": NSColor(srgbRed: 58/255, green: 160/255, blue: 1.0, alpha: 1),
        "aqua": NSColor(srgbRed: 52/255, green: 226/255, blue: 196/255, alpha: 1),
        "violet": NSColor(srgbRed: 167/255, green: 139/255, blue: 1.0, alpha: 1),
    ]
    // "cpu" is absent on purpose: it uses the theme accent.
    static let colors: [String: NSColor] = [
        "ram": NSColor(srgbRed: 58/255, green: 160/255, blue: 1.0, alpha: 1),
        "gpu": NSColor(srgbRed: 167/255, green: 139/255, blue: 1.0, alpha: 1),
        "temp": NSColor(srgbRed: 1.0, green: 122/255, blue: 26/255, alpha: 1),
        "net": NSColor(srgbRed: 52/255, green: 226/255, blue: 196/255, alpha: 1),
        "disk": NSColor(srgbRed: 1.0, green: 194/255, blue: 77/255, alpha: 1),
        "bat": NSColor(srgbRed: 90/255, green: 220/255, blue: 130/255, alpha: 1),
    ]
    static let track = NSColor(srgbRed: 150/255, green: 155/255, blue: 168/255, alpha: 1)
    static let tilt = tan(17.0 * Double.pi / 180.0)
    static let autoScale: Set<String> = ["net", "disk"]

    struct Config {
        var metrics: [String]
        var graph: String
        var text: Bool
        var ticks: Bool
        var accent: NSColor

        init(settings: Settings) {
            let m = (settings.get("menubar") as? [String: Any]) ?? [:]
            let picked = (m["metrics"] as? [String])?.filter { metricOrder.contains($0) } ?? ["cpu"]
            metrics = picked.isEmpty ? ["cpu"] : picked
            graph = (m["graph"] as? String) ?? "levels"
            text = (m["text"] as? Bool) ?? true
            ticks = (m["ticks"] as? Bool) ?? true
            let theme = (settings.get("theme") as? [String: Any]) ?? [:]
            accent = accents[(theme["accent"] as? String) ?? "lime"] ?? accents["lime"]!
        }
    }

    /// Normalised 0-100 value for a metric, matching TRAY_METRICS in main.js.
    static func value(_ id: String, _ s: [String: Any]) -> Double? {
        func num(_ path: [String]) -> Double? {
            var cur: Any? = s
            for p in path { cur = (cur as? [String: Any])?[p] }
            return cur as? Double
        }
        switch id {
        case "cpu": return num(["cpu", "load"])
        case "gpu": return num(["gpu", "load"])
        case "ram":
            guard let t = num(["mem", "total"]), let u = num(["mem", "used"]), t > 0 else { return nil }
            return u / t * 100
        case "temp": return num(["cpu", "temp"]).map { ($0 - 30) / 70 * 100 }
        case "bat": return ((s["battery"] as? [String: Any])?["pct"]) as? Double
        case "net":
            let n = (s["net"] as? [[String: Any]])?.first
            return ((n?["down"] as? Double) ?? 0) + ((n?["up"] as? Double) ?? 0)
        case "disk":
            let d = (s["disks"] as? [[String: Any]])?.first
            return ((d?["read"] as? Double) ?? 0) + ((d?["write"] as? Double) ?? 0)
        default: return nil
        }
    }

    /// One metric's figure as the menu bar text shows it.
    static func text(_ id: String, _ s: [String: Any]) -> String {
        let (v, suf) = reading(id, s)
        return v.map { "\(Int($0.rounded()))\(suf)" } ?? "—"
    }

    private static func reading(_ id: String, _ s: [String: Any]) -> (Double?, String) {
        switch id {
        case "cpu": return (((s["cpu"] as? [String: Any])?["load"]) as? Double, "%")
        case "gpu": return (((s["gpu"] as? [String: Any])?["load"]) as? Double, "%")
        case "ram": return (value("ram", s), "%")
        case "temp": return (((s["cpu"] as? [String: Any])?["temp"]) as? Double, "°")
        case "bat": return (value("bat", s), "%")
        case "net", "disk": return (value(id, s), "M")
        default: return (nil, "")
        }
    }

    /// The menu bar text never changes width, so a reading going from 9% to
    /// 10% does not push its neighbours, or the icons beside it, sideways.
    /// Digits are tabular, and every figure is padded to its slot with figure
    /// spaces (U+2007) - a no-reading shows a figure dash (U+2012) - which are
    /// exactly one digit wide. MB/s gets four digits, the rest three.
    static let titleFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)

    static func slot(_ id: String, _ s: [String: Any]) -> String {
        let (v, suf) = reading(id, s)
        let width = autoScale.contains(id) ? 4 : 3
        let cap = pow(10, Double(width)) - 1
        let digits = v.map { String(Int(min(cap, max(0, $0.rounded())))) } ?? "\u{2012}"
        return String(repeating: "\u{2007}", count: width - digits.count) + digits + suf
    }

    static func title(cfg: Config, snapshot s: [String: Any]) -> String {
        cfg.metrics.map { slot($0, s) }.joined(separator: " ")
    }

    /// Hover text for the status item, after updateTray() in main.js: the
    /// colours alone do not say which column is which, so name them in order.
    static func tooltip(cfg: Config, snapshot s: [String: Any], link: [String: Any]?) -> String {
        guard !s.isEmpty else { return "Manta Monitor" }
        let host = ((s["host"] as? [String: Any])?["name"] as? String).map { " — \($0)" } ?? ""
        let legend = cfg.metrics.map { "\(labels[$0] ?? $0.uppercased()) \(text($0, s))" }.joined(separator: " · ")
        let armed = (link?["armed"] as? Bool) ?? false, connected = (link?["connected"] as? Bool) ?? false
        return "Manta Monitor\(host)\nMENU BAR (left to right): \(legend)\n"
            + "MANTA \(armed ? (connected ? "ON" : "ON · NO DEVICE") : "OFF")"
    }

    static func render(cfg: Config, history: [String: [Double]], snapshot s: [String: Any]) -> NSImage? {
        switch cfg.graph {
        case "off": return logoImage(accent: cfg.accent)
        case "bars", "line": return historyImage(cfg: cfg, history: history)
        default: break
        }
        let sq = 18.0                                   // points; the bar allows 18
        let img = NSImage(size: NSSize(width: sq, height: sq))
        img.lockFocus()
        defer { img.unlockFocus() }
        NSColor.clear.set()
        NSBezierPath.fill(NSRect(x: 0, y: 0, width: sq, height: sq))

        let n = Double(cfg.metrics.count)
        let gap = 0.5
        let top = 0.5, base = sq - 1.0
        let cy = (top + base) / 2
        let lean = (base - top) * tilt
        let avail = sq - lean
        let colW = max(0.5, (avail - (n - 1) * gap) / n)
        let used = n * colW + (n - 1) * gap
        let ox0 = (sq - used) / 2

        for (i, id) in cfg.metrics.enumerated() {
            let col = colors[id] ?? cfg.accent
            let raw = history[id] ?? [0]
            let peak = autoScale.contains(id) ? max(8, raw.max() ?? 8) : 100
            let last = raw.last ?? 0
            let pct = min(100, max(0, last / peak * 100))
            let ox = ox0 + Double(i) * (colW + gap)

            // sheared column: a parallelogram, drawn as a path so the lean is
            // antialiased rather than integer-stepped
            func shear(_ y: Double) -> Double { (cy - y) * tilt }
            let fillTop = base - (pct / 100) * (base - top)

            let trackPath = NSBezierPath()
            trackPath.move(to: .init(x: ox + shear(top), y: sq - top))
            trackPath.line(to: .init(x: ox + colW + shear(top), y: sq - top))
            trackPath.line(to: .init(x: ox + colW + shear(base), y: sq - base))
            trackPath.line(to: .init(x: ox + shear(base), y: sq - base))
            trackPath.close()
            track.withAlphaComponent(0.28).setFill()
            trackPath.fill()

            if pct > 0.5 {
                let f = NSBezierPath()
                f.move(to: .init(x: ox + shear(fillTop), y: sq - fillTop))
                f.line(to: .init(x: ox + colW + shear(fillTop), y: sq - fillTop))
                f.line(to: .init(x: ox + colW + shear(base), y: sq - base))
                f.line(to: .init(x: ox + shear(base), y: sq - base))
                f.close()
                col.withAlphaComponent(pct > 70 ? 1.0 : 0.82).setFill()
                f.fill()
            }

            if cfg.ticks {
                NSColor.black.withAlphaComponent(0.42).setStroke()
                for q in [25.0, 50.0, 75.0] {
                    let y = base - (q / 100) * (base - top)
                    let p = NSBezierPath()
                    p.lineWidth = 0.6
                    p.move(to: .init(x: ox + shear(y), y: sq - y))
                    p.line(to: .init(x: ox + colW + shear(y), y: sq - y))
                    p.stroke()
                }
            }
        }
        return img
    }

    /// BARS and LINE, the history styles of drawTrayIcon(): one band per
    /// metric, 16pt wide with 4pt between, so the item grows with each metric
    /// (LEVELS stays a fixed square instead). BARS is the last 8 samples as
    /// 1.5pt columns; LINE the last 16 as a translucent area under a solid
    /// one-pixel edge. 16pt tall with main.js's margins (TOP 3, BASE 29 at @2x).
    static func historyImage(cfg: Config, history: [String: [Double]]) -> NSImage {
        let seg = 16.0, gap = 4.0, h = 16.0
        let bottom = 1.0, span = 13.0                   // baseline and full scale, points
        let n = Double(cfg.metrics.count)
        let img = NSImage(size: NSSize(width: n * seg + (n - 1) * gap, height: h))
        img.lockFocus()
        defer { img.unlockFocus() }

        for (i, id) in cfg.metrics.enumerated() {
            let col = colors[id] ?? cfg.accent
            let ox = Double(i) * (seg + gap)
            let raw = history[id] ?? []
            // throughput is auto-ranged against its own peak; the rest are percent
            let peak = autoScale.contains(id) ? max(8, raw.max() ?? 8) : 100
            var vals = raw.suffix(16).map { min(100, max(0, $0 / peak * 100)) }
            while vals.count < 16 { vals.insert(0, at: 0) }

            if cfg.graph == "line" {
                let pts = vals.enumerated().map {
                    NSPoint(x: ox + Double($0.offset) / 15 * seg, y: bottom + $0.element / 100 * span)
                }
                let area = NSBezierPath()
                area.move(to: NSPoint(x: ox, y: bottom))
                pts.forEach { area.line(to: $0) }
                area.line(to: NSPoint(x: ox + seg, y: bottom))
                area.close()
                col.withAlphaComponent(80 / 255).setFill()
                area.fill()
                // the solid edge sits on top of the area, as main.js's cap row
                let edge = NSBezierPath()
                edge.lineWidth = 0.5
                edge.move(to: NSPoint(x: pts[0].x, y: pts[0].y + 0.25))
                pts.dropFirst().forEach { edge.line(to: NSPoint(x: $0.x, y: $0.y + 0.25)) }
                col.setStroke()
                edge.stroke()
            } else {
                for (bi, v) in vals.suffix(8).enumerated() {
                    // at least 2 device pixels, so an idle metric still shows a stub
                    let px = max(2, (v / 100 * span * 2).rounded())
                    col.withAlphaComponent(v > 70 ? 1 : 175 / 255).setFill()
                    NSBezierPath.fill(NSRect(x: ox + Double(bi) * 2, y: bottom, width: 1.5, height: (px + 1) / 2))
                }
            }
        }
        return img
    }

    /// The wordmark's leading M. The glyph ends at 504/1956 of the artwork and
    /// its trailing edge is a straight 16.8 degree line (503 at the cap, 413 at
    /// the baseline) — a vertical crop cannot separate it from the following A,
    /// which overlaps it in x.
    static func logoImage(accent: NSColor) -> NSImage? {
        guard let url = Bundle.main.url(forResource: "manta-logo", withExtension: "png", subdirectory: "ui/assets")
                ?? URL(string: "file://" + FileManager.default.currentDirectoryPath + "/ui/assets/manta-logo.png"),
              let src = NSImage(contentsOf: url) else { return nil }
        let h = 12.5
        let cropFrac = 504.0 / 1956.0
        let w = h * (src.size.width * cropFrac) / src.size.height
        let img = NSImage(size: NSSize(width: w, height: h))
        img.lockFocus()
        defer { img.unlockFocus() }
        NSGraphicsContext.current?.imageInterpolation = .high
        src.draw(in: NSRect(x: 0, y: 0, width: w, height: h),
                 from: NSRect(x: 0, y: 0, width: src.size.width * cropFrac, height: src.size.height),
                 operation: .sourceOver, fraction: 1)
        // shear cut removing the A's foot
        NSColor.clear.set()
        let cut = NSBezierPath()
        cut.move(to: .init(x: w * (503.0 / 504.0), y: h))
        cut.line(to: .init(x: w * 1.4, y: h))
        cut.line(to: .init(x: w * 1.4, y: 0))
        cut.line(to: .init(x: w * (413.0 / 504.0), y: 0))
        cut.close()
        NSGraphicsContext.current?.compositingOperation = .clear
        cut.fill()
        return img
    }
}
