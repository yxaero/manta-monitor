import Cocoa

/// Port of drawTrayIcon() from src/main.js. Same four styles — levels (a fixed
/// 18pt square of per-metric columns), bars, line, and the Manta M when the
/// graph is off — the same 17 degree lean, quarter-scale ticks and grey track.
enum TrayIcon {
    static let metricOrder = ["cpu", "ram", "gpu", "temp", "net", "disk", "bat"]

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

    static func title(cfg: Config, snapshot s: [String: Any]) -> String {
        cfg.metrics.map { id -> String in
            func fmt(_ v: Double?, _ suf: String) -> String { v.map { "\(Int($0.rounded()))\(suf)" } ?? "—" }
            switch id {
            case "cpu": return fmt(((s["cpu"] as? [String: Any])?["load"]) as? Double, "%")
            case "gpu": return fmt(((s["gpu"] as? [String: Any])?["load"]) as? Double, "%")
            case "ram": return fmt(value("ram", s), "%")
            case "temp": return fmt(((s["cpu"] as? [String: Any])?["temp"]) as? Double, "°")
            case "bat": return fmt(value("bat", s), "%")
            case "net", "disk": return fmt(value(id, s), "M")
            default: return "—"
            }
        }.joined(separator: " ")
    }

    static func render(cfg: Config, history: [String: [Double]], snapshot s: [String: Any]) -> NSImage? {
        if cfg.graph == "off" { return logoImage(accent: cfg.accent) }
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
