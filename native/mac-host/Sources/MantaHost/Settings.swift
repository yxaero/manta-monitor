import Foundation

/// Same on-disk location and shape Electron used, so an existing install's
/// preferences — theme, menu bar layout, poll rate — carry straight over.
final class Settings {
    static let defaults: [String: Any] = [
        "mode": "compact",
        "pollMs": 1000,
        "send": false,
        "theme": ["base": "oceanic", "accent": "lime"],
        "launchAtLogin": false,
        "sensorAccess": "unset",
        "mantaVid": NSNull(),
        "mantaPid": NSNull(),
        "menubar": ["metrics": ["cpu"], "graph": "levels", "text": true, "ticks": true],
    ]

    private(set) var data: [String: Any]
    private let url: URL

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Manta Monitor")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("settings.json")
        var d = Settings.defaults
        if let raw = try? Data(contentsOf: url),
           let saved = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] {
            for (k, v) in saved { d[k] = v }
            // nested dictionaries merge rather than replace, matching settings.js
            for key in ["theme", "menubar"] {
                if let def = Settings.defaults[key] as? [String: Any],
                   let sav = saved[key] as? [String: Any] {
                    d[key] = def.merging(sav) { _, new in new }
                }
            }
        }
        data = d
    }

    func get(_ key: String) -> Any? { data[key] }

    func set(_ key: String, _ value: Any) {
        data[key] = value
        guard let out = try? JSONSerialization.data(withJSONObject: data, options: [.prettyPrinted]) else { return }
        // .atomic: settings are rewritten on every toggle, and a truncated file
        // does not fail to load — it parses as nothing and silently resets the
        // user's theme, menu-bar layout and poll rate to the defaults.
        try? out.write(to: url, options: .atomic)
    }
}
