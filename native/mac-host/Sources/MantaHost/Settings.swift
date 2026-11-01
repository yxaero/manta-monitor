import Foundation
import os

private let hostLogger = Logger(subsystem: "com.genki.mantamonitor", category: "host")

/// `text` to stderr, or nowhere when stderr cannot take it. Every stderr
/// line the app writes goes through here. FileHandle's write(_:) raises an
/// Objective-C exception when the write fails, which nothing catches: with
/// stderr closed (`2>&-`, a job runner that closes fd 2) --dump printed its
/// JSON and then aborted on its frame line, exit 134 and a crash report.
/// write(contentsOf:) returns the failure as an error instead, and the line
/// is dropped, as Linux drops it.
func writeStderr(_ text: String) {
    try? FileHandle.standardError.write(contentsOf: Data(text.utf8))
}

/// One line to stderr, which a Terminal launch (and every CLI check) shows,
/// and to the unified log, which is the only place a Finder launch's output
/// can be found afterwards:
///   log show --last 1h --predicate 'subsystem == "com.genki.mantamonitor"'
func hostLog(_ msg: String) {
    writeStderr("manta-monitor: \(msg)\n")
    hostLogger.error("\(msg, privacy: .public)")
}

/// Same on-disk location and shape Electron used, so an existing install's
/// preferences — theme, menu bar layout, poll rate — carry straight over.
///
/// Neither a load nor a save fails silently, matching Settings.cs on Windows
/// and settings.py on Linux. A file that does not parse is kept as
/// settings.json.corrupt before the app runs on defaults: the first change in
/// the panel rewrites settings.json as defaults plus that one change, and a
/// hand-edited theme, menu bar and poll rate would otherwise be gone with no
/// trace. A save that fails (an immutable file, a read-only folder) is logged:
/// the change still applies for this session, but it is not there next launch.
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
        // GPU sent to the pad: null = Auto (the first GPU), else {id, name}.
        // protocol/gpus.md; resolved in GPUs.resolve on every poll.
        "mantaGpu": NSNull(),
        "menubar": ["metrics": ["cpu"], "graph": "levels", "text": true, "ticks": true],
    ]

    private(set) var data: [String: Any]
    private let url: URL

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Manta Monitor")
        // A folder that cannot be created shows up as "settings save failed"
        // on the first change, which names the reason.
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("settings.json")
        data = Settings.load(url)
    }

    private static func load(_ url: URL) -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else { return Settings.defaults }   // first run
        var raw: Data?
        let saved: [String: Any]
        do {
            let bytes = try Data(contentsOf: url)
            raw = bytes
            let doc: Any
            do { doc = try JSONSerialization.jsonObject(with: bytes) } catch {
                throw Unreadable(text: "not valid JSON (\(reason(error)))")
            }
            guard let obj = doc as? [String: Any] else { throw Unreadable(text: "not a JSON object") }
            saved = obj
        } catch {
            hostLog("settings unreadable, using defaults: \(reason(error)); \(keepCorrupt(url, raw))")
            return Settings.defaults
        }
        return merged(saved, log: hostLog)
    }

    /// Merged key by key rather than replaced: a hand-edited settings.json
    /// often carries only the one field someone changed.
    static let nested = ["theme", "menubar"]

    /// The defaults with a parsed settings.json laid over them. Pure, so
    /// --selftest-settings can drive it without a file.
    ///
    /// theme and menubar merge field by field, by the rule Linux uses
    /// (settings.py _merge_nested): a value that is not an object, or a field
    /// whose JSON type differs from its default's (theme.base: ["white"],
    /// menubar.metrics: "cpu"), keeps the default and is logged; null keeps
    /// the default quietly; fields with no default are kept as saved. Copied
    /// over as they were, "theme": "white" reached the panel as an object of
    /// single letters and menubar.metrics: "cpu" as a string, which the menu
    /// bar's SHOW buttons then threw on.
    ///
    /// A hand-edited mantaGpu that is not null or {id, name} reads as Auto,
    /// and a hand-edited pollMs is held to what the timer will use — here, so
    /// init.settings tells the panel what the host acts on. The file keeps the
    /// hand-edited values only until any setting is next saved: set() writes
    /// `data`, normalised values and all.
    static func merged(_ saved: [String: Any], log: (String) -> Void) -> [String: Any] {
        var d = Settings.defaults
        for (k, v) in saved where !nested.contains(k) { d[k] = v }
        for key in nested {
            guard let v = saved[key], !(v is NSNull) else { continue }
            guard let obj = v as? [String: Any] else {
                log("settings: \"\(key)\" is \(a(jsonType(v))), not an object - using the default")
                continue
            }
            var cur = (d[key] as? [String: Any]) ?? [:]
            for k in obj.keys.sorted() {            // sorted: the same log order every launch
                let field = obj[k]!
                if let want = cur[k], !(want is NSNull), jsonType(field) != jsonType(want) {
                    log("settings: \"\(key).\(k)\" is \(a(jsonType(field))), not \(a(jsonType(want))) - using the default")
                    continue
                }
                cur[k] = field
            }
            d[key] = cur
        }
        d["mantaGpu"] = GPUs.normalizeChoice(d["mantaGpu"])
        d["pollMs"] = Settings.pollMs(d["pollMs"]) ?? 1000
        return d
    }

    /// The JSON type of a parsed (or default) value, as settings.py names it.
    /// JSONSerialization hands numbers and true/false over as NSNumber, and a
    /// Swift Bool bridges to the CFBoolean one, so the type ID tells them apart.
    static func jsonType(_ v: Any?) -> String {
        guard let v, !(v is NSNull) else { return "null" }
        if let n = v as? NSNumber { return CFGetTypeID(n) == CFBooleanGetTypeID() ? "boolean" : "number" }
        if v is String { return "string" }
        if v is [Any] { return "array" }
        if v is [String: Any] { return "object" }
        return "null"
    }

    private static func a(_ word: String) -> String {
        ("aeiou".contains(word.first ?? "x") ? "an " : "a ") + word
    }

    /// Copies the file that would not load to settings.json.corrupt, which the
    /// next save does not touch, and says where it went for the log line.
    private static func keepCorrupt(_ url: URL, _ raw: Data?) -> String {
        let bad = url.appendingPathExtension("corrupt")
        do {
            if let raw {
                try raw.write(to: bad, options: .atomic)
            } else {
                if FileManager.default.fileExists(atPath: bad.path) {
                    try FileManager.default.removeItem(at: bad)
                }
                try FileManager.default.copyItem(at: url, to: bad)
            }
            return "kept a copy as \(bad.path)"
        } catch {
            return "could not keep a copy: \(reason(error))"
        }
    }

    private struct Unreadable: Error { let text: String }

    /// A short reason for a log line: the POSIX error behind a file failure
    /// ("Operation not permitted"), the parser's own detail for bad JSON
    /// (which gives the line and column), or Foundation's description.
    static func reason(_ error: Error) -> String {
        if let u = error as? Unreadable { return u.text }
        let ns = error as NSError
        let posix = ns.domain == NSPOSIXErrorDomain ? ns
            : (ns.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? $0 : nil }
        if let posix { return String(cString: strerror(Int32(posix.code))) }
        if let detail = ns.userInfo[NSDebugDescriptionErrorKey] as? String { return detail }
        return ns.localizedDescription
    }

    /// The sampling interval in ms, held to 250...5000 as on Linux (app.py)
    /// and Windows (Program.cs). nil when the value is not a number, so a
    /// caller can fall back to 1000 or ignore it. A JSON number or a numeric
    /// string counts; a boolean does not. A string must be plain decimal, as
    /// on Linux (settings._NUMERIC) and Windows: Double(String) alone would
    /// also take "0x10", "nan" and "inf".
    static func pollMs(_ v: Any?) -> Int? {
        var d: Double?
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { d = n.doubleValue }
        else if let s = v as? String {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.range(of: "^[+-]?(?:[0-9]+\\.?[0-9]*|\\.[0-9]+)(?:[eE][+-]?[0-9]+)?$",
                       options: .regularExpression) != nil { d = Double(t) }
        }
        guard let d, d.isFinite else { return nil }
        return Int(max(250, min(5000, d)))
    }

    func get(_ key: String) -> Any? { data[key] }

    func set(_ key: String, _ value: Any) {
        // JSONSerialization raises an Objective-C exception rather than a
        // Swift error on a value it cannot encode (a JS Date, NaN), which no
        // catch here would stop, and one such value in `data` would also make
        // the init payload unencodable. Refuse it before it gets in.
        guard JSONSerialization.isValidJSONObject([key: value]) else {
            hostLog("settings: ignored \(key), its value is not JSON")
            return
        }
        data[key] = value
        do {
            let out = try JSONSerialization.data(withJSONObject: data, options: [.prettyPrinted])
            // .atomic: settings are rewritten on every toggle, and a truncated
            // file would not load — it would be kept as .corrupt and the app
            // would start on defaults.
            try out.write(to: url, options: .atomic)
        } catch {
            hostLog("settings save failed: \(Settings.reason(error)) (\(url.path)); \(key) applies until the app quits")
        }
    }
}

// ── --selftest-settings ─────────────────────────────────────────────────────

extension Settings {
    /// pollMs as JSON text, and the ms the host runs at (nil: not a number,
    /// so 1000). Windows ProtocolCheck.CheckPollMs's table first, then the
    /// strings linux/tests/test_settings.py POLL_TABLE adds, so the three
    /// hosts are held to one table. Change it there and here together.
    static let pollTable: [(json: String, ms: Int?)] = [
        ("1000", 1000), ("2000", 2000), ("2000.7", 2000), (#""2000""#, 2000), (#"" 500 ""#, 500),
        ("250", 250), ("5000", 5000), ("10", 250), ("1", 250), ("0", 250), ("-5", 250),
        ("99999", 5000), ("3600000", 5000), ("99999999999", 5000), ("1e30", 5000),
        (#""1e3""#, 1000), (#""fast""#, nil), ("\"\"", nil), ("true", nil), ("false", nil),
        ("[1000]", nil), ("{}", nil), ("null", nil), (#""NaN""#, nil), (#""Infinity""#, nil),
        // Linux additions
        (#""2000.7""#, 2000), (#""+2e3""#, 2000), (#"".5e4""#, 5000), (#""-1""#, 250), ("1e400", nil),
        (#""1e400""#, nil), (#""1_000""#, nil), (#""inf""#, nil), (#""nan""#, nil),
        ("\"\\uFF12\\uFF10\\uFF10\\uFF10\"", nil), (#""0x10""#, nil), (#""2000ms""#, nil),
    ]

    /// --selftest-settings: Settings.pollMs on the shared table, and merged()
    /// (what a settings.json turns into) on hand-edited files of the kinds
    /// linux/tests/test_settings.py checks. All in memory: no settings file
    /// is read or written. Exit 0 only when every check passes.
    static func selfTest() -> Bool {
        var pass = 0, fail = 0
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            if ok { pass += 1; print("  PASS \(name)"); return }
            fail += 1
            print("  FAIL \(name)")
            let d = detail()
            if !d.isEmpty { print("       \(d)") }
        }
        func show(_ ms: Int?) -> String { ms.map { "\($0)" } ?? "not a number" }
        func parse(_ text: String) -> [String: Any]? {
            (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
        }
        /// One canonical JSON text, so true and 1 (equal as NSNumber) differ.
        func canon(_ v: Any?) -> String {
            guard let d = try? JSONSerialization.data(withJSONObject: ["v": v ?? NSNull()], options: [.sortedKeys])
            else { return "<not JSON>" }
            return String(decoding: d, as: UTF8.self)
        }

        print("poll rate")
        for c in pollTable {
            guard let doc = parse("{\"p\": \(c.json)}") else {
                // JSONSerialization refuses a number past Double's range,
                // where Python's json reads infinity: such a settings.json is
                // unreadable here (kept as .corrupt, defaults used), so the
                // host polls at 1000 ms, which is what "not a number" means.
                check("\(c.json) -> not JSON to JSONSerialization: settings.json unreadable, 1000 ms",
                      c.ms == nil, "expect \(show(c.ms))")
                continue
            }
            let got = pollMs(doc["p"])
            let loaded = merged(["pollMs": doc["p"] ?? NSNull()], log: { _ in })["pollMs"]
            check("\(c.json) -> \(show(got))",
                  got == c.ms && canon(loaded) == canon(c.ms ?? 1000) && loaded is Int,
                  "expect \(show(c.ms)), loads as \(c.ms ?? 1000)  got \(show(got)), loads as \(canon(loaded))")
        }
        check("infinity, NaN and true -> not a number",
              pollMs(Double.infinity) == nil && pollMs(-Double.infinity) == nil
                && pollMs(Double.nan) == nil && pollMs(true) == nil && pollMs(false) == nil)

        print("nested theme / menubar")
        func load(_ text: String) -> (d: [String: Any], log: [String]) {
            var msgs: [String] = []
            let d = merged(parse(text) ?? [:], log: { msgs.append($0) })
            return (d, msgs)
        }
        let defTheme = canon(defaults["theme"]), defMenubar = canon(defaults["menubar"])
        let defMb = defaults["menubar"] as? [String: Any]
        check("default and parsed types: boolean, array, number, null",
              jsonType(defMb?["text"]) == "boolean" && jsonType(defMb?["metrics"]) == "array"
                && jsonType(defaults["pollMs"]) == "number" && jsonType(parse(#"{"b": true}"#)?["b"]) == "boolean"
                && jsonType(parse(#"{"n": 1}"#)?["n"]) == "number" && jsonType(NSNull()) == "null")
        for (theme, menubar) in [(#""white""#, "5"), (#"["white"]"#, #""cpu""#), ("true", #"["cpu"]"#)] {
            let r = load("{\"theme\": \(theme), \"menubar\": \(menubar), \"pollMs\": 2000, \"mode\": \"full\"}")
            check("theme \(theme), menubar \(menubar): both keep the default and are logged, the rest loads",
                  canon(r.d["theme"]) == defTheme && canon(r.d["menubar"]) == defMenubar
                    && r.d["pollMs"] as? Int == 2000 && r.d["mode"] as? String == "full"
                    && r.log.count == 2 && r.log[0].hasPrefix("settings: \"theme\" is a")
                    && r.log[0].hasSuffix(", not an object - using the default")
                    && r.log[1].hasPrefix("settings: \"menubar\" is a"),
                  "got theme \(canon(r.d["theme"])) menubar \(canon(r.d["menubar"])) log \(r.log)")
        }
        let s = load(#"{"theme": "white"}"#)
        check("wording as on Linux",
              s.log == [#"settings: "theme" is a string, not an object - using the default"#], "got \(s.log)")
        let nulls = load(#"{"theme": null, "menubar": null}"#)
        check("null theme / menubar: the defaults, quietly",
              canon(nulls.d["theme"]) == defTheme && canon(nulls.d["menubar"]) == defMenubar && nulls.log.isEmpty,
              "got \(canon(nulls.d["theme"])) \(canon(nulls.d["menubar"])) log \(nulls.log)")
        let fields = load(#"{"theme": {"base": ["white"], "accent": "red"}, "menubar": {"metrics": "cpu", "text": false, "graph": 3}}"#)
        check("a field of the wrong type keeps its default, the others merge",
              canon(fields.d["theme"]) == canon(["base": "oceanic", "accent": "red"])
                && canon(fields.d["menubar"])
                    == canon(["metrics": ["cpu"], "graph": "levels", "text": false, "ticks": true] as [String: Any])
                && fields.log.count == 3
                && fields.log.contains(#"settings: "theme.base" is an array, not a string - using the default"#)
                && fields.log.contains(#"settings: "menubar.metrics" is a string, not an array - using the default"#)
                && fields.log.contains(#"settings: "menubar.graph" is a number, not a string - using the default"#),
              "got theme \(canon(fields.d["theme"])) menubar \(canon(fields.d["menubar"])) log \(fields.log)")
        let partial = load(#"{"theme": {"accent": "red"}, "menubar": {"metrics": ["gpu", "ram"]}}"#)
        check("one field saved: merged into the default, quietly",
              canon(partial.d["theme"]) == canon(["base": "oceanic", "accent": "red"])
                && canon(partial.d["menubar"])
                    == canon(["metrics": ["gpu", "ram"], "graph": "levels", "text": true, "ticks": true] as [String: Any])
                && partial.log.isEmpty,
              "got \(canon(partial.d["theme"])) \(canon(partial.d["menubar"])) log \(partial.log)")
        let extra = load(#"{"theme": {"base": "white", "glow": 2}, "menubar": {"graph": null, "ticks": 0}}"#)
        check("a field with no default is kept; null or 0 for a string or boolean field is not",
              canon(extra.d["theme"]) == canon(["base": "white", "accent": "lime", "glow": 2] as [String: Any])
                && canon(extra.d["menubar"]) == defMenubar && extra.log.count == 2,
              "got \(canon(extra.d["theme"])) \(canon(extra.d["menubar"])) log \(extra.log)")
        let gpu = load(#"{"mantaGpu": "Apple M1", "send": true}"#)
        check("mantaGpu that is not {id, name} reads as Auto; other keys load as saved",
              gpu.d["mantaGpu"] is NSNull && gpu.d["send"] as? Bool == true && gpu.log.isEmpty)
        check("an empty object is the defaults", canon(load("{}").d) == canon(defaults))

        print(fail == 0 ? "\nsettings selftest passed: \(pass)/\(pass)"
                        : "\nsettings selftest FAILED: \(fail) of \(pass + fail)")
        return fail == 0
    }
}
