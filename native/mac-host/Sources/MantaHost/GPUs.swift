import Foundation

/// The GPU list, and which GPU goes to the pad — protocol/gpus.md, macOS side.
///
/// manta-sensors reports one entry per IOAccelerator, in IORegistry order, in
/// its own units. This turns that into the snapshot's gpus[] / gpu / gpuSel.
/// Everything here is a pure function over dictionaries so that --selftest-gpus
/// can drive the resolution rules — two identical cards, a card that vanished,
/// no GPU at all — on an M1, which only ever has the one.
enum GPUs {
    /// `gpu` when there is no GPU: every field present, every field null, so
    /// the panel and the SYSMON encoder read "no data" rather than a stale card.
    static let none: [String: Any] = [
        "id": NSNull(), "name": NSNull(), "vendor": NSNull(), "integrated": NSNull(),
        "load": NSNull(), "temp": NSNull(), "hotspot": NSNull(), "power": NSNull(),
        "clock": NSNull(), "vramUsed": NSNull(), "vramTotal": NSNull(),
    ]

    /// What survives a helper restart: the parts of an entry that name the card.
    static let identityKeys: Set<String> = ["model", "vendor", "integrated", "vramTotal"]

    /// The list to show this poll. Normally the helper's. While the helper is
    /// starting, restarting or missing it is the last list the helper reported
    /// with the readings dropped, so a helper crash blanks values for a few
    /// seconds instead of removing the GPU rows — and with them the panel's
    /// layout and the user's selection. Before the helper has said anything,
    /// Apple Silicon still has its one GPU, named after the chip as it always was.
    static func rawList(helper h: [String: Any], last: inout [[String: Any]],
                        arm: Bool, chipName: String) -> [[String: Any]] {
        if let g = h["gpus"] as? [[String: Any]] {
            last = g.map { $0.filter { identityKeys.contains($0.key) } }
            return g
        }
        if !last.isEmpty { return last }
        return arm ? [["model": chipName, "vendor": "apple", "integrated": true]] : []
    }

    /// Snapshot entries from the helper's list. id is "<model>#<n>", n counting
    /// earlier accelerators with the same model, so two identical cards stay
    /// distinct and both ids survive a restart for as long as the order does.
    static func entries(_ raw: [[String: Any]]) -> [[String: Any]] {
        var seen: [String: Int] = [:]
        return raw.map { g in
            let model = (g["model"] as? String) ?? "GPU"
            let n = seen[model, default: 0]
            seen[model] = n + 1
            return [
                "id": "\(model)#\(n)", "name": model,
                "vendor": (g["vendor"] as? String) ?? "other",
                "integrated": (g["integrated"] as? Bool) ?? false,
                "load": r1(g["load"] as? Double), "temp": r1(g["temp"] as? Double),
                "hotspot": NSNull(),               // no Mac GPU exposes a hotspot sensor
                "power": r1(g["power"] as? Double), "clock": ghz(g["clock"] as? Double),
                "vramUsed": r1(g["vramUsed"] as? Double), "vramTotal": r1(g["vramTotal"] as? Double),
            ]
        }
    }

    /// The mantaGpu setting as it is stored and resolved: NSNull for Auto, else
    /// {id, name}. Anything else — a bare string, an empty object from a
    /// hand-edited settings.json — reads as Auto, rather than as a choice that
    /// can never match and would report "saved GPU not found" forever.
    static func normalizeChoice(_ v: Any?) -> Any {
        guard let d = v as? [String: Any] else { return NSNull() }
        let id = (d["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let name = (d["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard id != nil || name != nil else { return NSNull() }
        return ["id": id ?? NSNull(), "name": name ?? NSNull()] as [String: Any]
    }

    struct Selection: Equatable {
        var index: Int
        var auto: Bool
        var missing: Bool
    }

    /// The five-step rule from protocol/gpus.md, identical on every host.
    static func resolve(_ gpus: [[String: Any]], choice: Any?) -> Selection {
        let c = choice as? [String: Any]
        guard !gpus.isEmpty else { return Selection(index: -1, auto: c == nil, missing: false) }
        guard let c else { return Selection(index: 0, auto: true, missing: false) }
        // The id counts only with the saved name (protocol/gpus.md step 2). Mac
        // ids embed the model, so this never differs here, but every host
        // runs the same rule.
        let savedName = c["name"] as? String
        if let id = c["id"] as? String, let i = gpus.firstIndex(where: {
            ($0["id"] as? String) == id && (savedName == nil || ($0["name"] as? String) == savedName)
        }) {
            return Selection(index: i, auto: false, missing: false)
        }
        // Ids shift when a card moves slot, and a name still finds it — but
        // only when exactly one GPU has that name: identical cards share one.
        if let name = c["name"] as? String {
            let hits = gpus.indices.filter { (gpus[$0]["name"] as? String) == name }
            if hits.count == 1 { return Selection(index: hits[0], auto: false, missing: false) }
        }
        // Gone (driver reset, eGPU unplugged): send the first GPU meanwhile. The
        // saved choice is not touched, so the card is picked again on its return.
        return Selection(index: 0, auto: false, missing: true)
    }

    /// The fields of the sent GPU that SYSMON bytes 4, 6 and 9 come from.
    static let wireKeys = ["load", "temp", "vramUsed", "vramTotal"]

    /// The GPU at `index` as the helper read it, before entries() rounds it
    /// for the panel: what the pad is sent (protocol/sysmon-v1.md section 3,
    /// rule 6). Every wireKeys field is present; one the helper did not
    /// report, or no GPU at all (index -1), is null - no data, never 0.
    static func readings(_ raw: [[String: Any]], index: Int) -> [String: Any] {
        let g = raw.indices.contains(index) ? raw[index] : [:]
        var out: [String: Any] = [:]
        for k in wireKeys { out[k] = (g[k] as? Double) ?? NSNull() }
        return out
    }

    /// gpus[] / gpu / gpuSel for one snapshot, and the readings of the GPU
    /// that `gpu` shows rounded. entries() keeps the helper's order, so the
    /// index resolve() picks in the list is the same card in `raw`.
    static func section(_ raw: [[String: Any]], choice: Any?)
        -> (gpus: [[String: Any]], gpu: [String: Any], sel: [String: Any], readings: [String: Any]) {
        let list = entries(raw)
        let s = resolve(list, choice: choice)
        let gpu = s.index >= 0 ? list[s.index] : none
        return (list, gpu, ["index": s.index, "id": gpu["id"] ?? NSNull(),
                            "auto": s.auto, "missing": s.missing],
                readings(raw, index: s.index))
    }

    // ── --selftest-gpus ──────────────────────────────────────────────────────

    /// One case of protocol/gpu-selection-vectors.json, its shape checked.
    struct GoldenCase {
        var gpus: [[String: Any]]
        var choice: Any?
        var expect: Selection
        var expectId: String?
    }

    struct Malformed: Error { let why: String }

    /// A golden case, shape checked the way Windows ProtocolCheck and
    /// scripts/check-gpu-selection.js check it: an object whose gpus is a list
    /// of [id, name] pairs and whose expect has an integer index, an id
    /// (string or null) and boolean auto and missing. The id is a string and
    /// the name a string or null, a GPU whose driver reports no name (the
    /// file's "about"). Anything else throws, and the case is reported as its
    /// own FAIL line rather than indexed into — a short pair used to take the
    /// whole run down with it.
    static func goldenCase(_ item: Any) throws -> GoldenCase {
        guard let c = item as? [String: Any] else { throw Malformed(why: "not an object") }
        guard let raw = c["gpus"] as? [Any] else { throw Malformed(why: "\"gpus\" missing or not an array") }
        var gpus: [[String: Any]] = []
        for (i, g) in raw.enumerated() {
            guard let p = g as? [Any], p.count == 2, let id = p[0] as? String,
                  p[1] is NSNull || p[1] is String else {
                throw Malformed(why: "\"gpus\"[\(i)] is not an [id, name] pair (id a string, name a string or null)")
            }
            // a nameless GPU has no "name" key, as resolve reads it: as? String is nil
            gpus.append(p[1] is String ? ["id": id, "name": p[1]] : ["id": id])
        }
        guard let e = c["expect"] as? [String: Any] else {
            throw Malformed(why: "\"expect\" missing or not an object")
        }
        // JSONSerialization hands true/false and numbers over as NSNumber, and
        // NSNumber converts either way; check which one the file wrote.
        func isBool(_ x: Any?) -> Bool {
            guard let n = x as? NSNumber else { return false }
            return CFGetTypeID(n) == CFBooleanGetTypeID()
        }
        guard !isBool(e["index"]), let index = (e["index"] as? NSNumber).flatMap({ Int(exactly: $0) }) else {
            throw Malformed(why: "\"expect.index\" missing or not an integer")
        }
        guard let eid = e["id"], eid is NSNull || eid is String else {
            throw Malformed(why: "\"expect.id\" missing or not a string or null")
        }
        guard isBool(e["auto"]), let auto = e["auto"] as? Bool else {
            throw Malformed(why: "\"expect.auto\" missing or not true/false")
        }
        guard isBool(e["missing"]), let missing = e["missing"] as? Bool else {
            throw Malformed(why: "\"expect.missing\" missing or not true/false")
        }
        return GoldenCase(gpus: gpus, choice: c["choice"],
                          expect: Selection(index: index, auto: auto, missing: missing),
                          expectId: eid as? String)
    }

    static func selfTest(vectors: String? = nil) -> Bool {
        var pass = 0, fail = 0
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            if ok { pass += 1; print("  PASS \(name)"); return }
            fail += 1
            print("  FAIL \(name)")
            let d = detail()
            if !d.isEmpty { print("       \(d)") }
        }
        func sel(_ i: Int, auto: Bool = false, missing: Bool = false) -> Selection {
            Selection(index: i, auto: auto, missing: missing)
        }
        let w5700 = ["model": "AMD Radeon Pro W5700X", "vendor": "amd", "integrated": false] as [String: Any]
        let pair = entries([w5700.merging(["load": 10.0]) { $1 },
                            w5700.merging(["load": 90.0, "clock": 1850.0]) { $1 }])
        let ids = pair.map { $0["id"] as? String ?? "" }

        // ids
        check("two identical cards get distinct ids",
              ids == ["AMD Radeon Pro W5700X#0", "AMD Radeon Pro W5700X#1"])
        let mixed = entries([["model": "Intel UHD Graphics 630"], ["model": "AMD Radeon Pro 5500M"],
                             ["model": "Intel UHD Graphics 630"], [:]])
        check("n counts per model, in order; a nameless entry is 'GPU#0'",
              mixed.map { $0["id"] as? String ?? "" } ==
                ["Intel UHD Graphics 630#0", "AMD Radeon Pro 5500M#0", "Intel UHD Graphics 630#1", "GPU#0"])
        check("entry carries every contract field, units converted",
              Set(pair[1].keys) == Set(none.keys) && pair[1]["clock"] as? Double == 1.9
                && pair[1]["hotspot"] is NSNull && pair[1]["vramTotal"] is NSNull)

        // the five steps
        check("1. no setting: first GPU, auto",
              resolve(pair, choice: NSNull()) == sel(0, auto: true) && resolve(pair, choice: nil) == sel(0, auto: true))
        check("2. id match picks the second of two identical cards",
              resolve(pair, choice: ["id": ids[1], "name": "AMD Radeon Pro W5700X"]) == sel(1))
        check("2. an id whose card now has another name is not trusted",
              resolve(mixed, choice: ["id": "AMD Radeon Pro 5500M#0", "name": "AMD Radeon Pro 5600M"])
                == sel(0, missing: true))
        check("2. a saved id with no name matches by id",
              resolve(mixed, choice: ["id": "AMD Radeon Pro 5500M#0"]) == sel(1))
        check("3. id gone, name unique: found by name",
              resolve(mixed, choice: ["id": "AMD Radeon Pro 5500M#3", "name": "AMD Radeon Pro 5500M"]) == sel(1))
        check("3. id gone, name shared by identical cards: not guessed, missing",
              resolve(pair, choice: ["id": "AMD Radeon Pro W5700X#7", "name": "AMD Radeon Pro W5700X"])
                == sel(0, missing: true))
        check("4. id and name gone: first GPU, missing",
              resolve(pair, choice: ["id": "NVIDIA GeForce GTX 680#0", "name": "NVIDIA GeForce GTX 680"])
                == sel(0, missing: true))
        check("5. no GPUs: index -1",
              resolve([], choice: NSNull()) == sel(-1, auto: true) && resolve([], choice: ["id": "x"]) == sel(-1))

        // the snapshot section the host emits
        let s = section([w5700.merging(["load": 10.0]) { $1 }, w5700.merging(["load": 90.0]) { $1 }],
                        choice: ["id": ids[1], "name": "AMD Radeon Pro W5700X"])
        check("gpu is the chosen card's object, gpuSel names it",
              s.gpu["id"] as? String == ids[1] && s.gpu["load"] as? Double == 90
                && s.sel["index"] as? Int == 1 && s.sel["id"] as? String == ids[1]
                && s.sel["auto"] as? Bool == false && s.sel["missing"] as? Bool == false)
        let gone = section([w5700], choice: ["id": "Apple M1#0", "name": "Apple M1"])
        check("saved GPU absent: first sent, missing flagged, gpuSel.id is what is sent",
              gone.sel["index"] as? Int == 0 && gone.sel["missing"] as? Bool == true
                && gone.sel["id"] as? String == "AMD Radeon Pro W5700X#0")
        let empty = section([], choice: NSNull())
        check("empty list: gpus [], gpu all-null, gpuSel -1 / null id",
              empty.gpus.isEmpty && empty.gpu.values.allSatisfy { $0 is NSNull }
                && Set(empty.gpu.keys) == Set(none.keys)
                && empty.sel["index"] as? Int == -1 && empty.sel["id"] is NSNull)

        // the setting as the panel (or a hand-edited file) hands it over
        let n = normalizeChoice(["id": "Apple M1#0", "name": "Apple M1", "extra": 1]) as? [String: Any]
        check("setting {id,name,extra} keeps id and name only",
              n?.count == 2 && n?["id"] as? String == "Apple M1#0" && n?["name"] as? String == "Apple M1")
        check("setting null / garbage / {} / empty strings read as Auto",
              normalizeChoice(NSNull()) is NSNull && normalizeChoice(nil) is NSNull
                && normalizeChoice("Apple M1") is NSNull && normalizeChoice([String: Any]()) is NSNull
                && normalizeChoice(["id": "", "name": ""]) is NSNull)
        check("setting with only a name is kept and resolves by name",
              resolve(mixed, choice: normalizeChoice(["name": "AMD Radeon Pro 5500M"])) == sel(1))

        // helper restarts
        var last: [[String: Any]] = []
        let live = rawList(helper: ["gpus": [["model": "Apple M1", "vendor": "apple", "integrated": true,
                                              "load": 40.0, "power": 9.8]]],
                           last: &last, arm: true, chipName: "Apple M1")
        let stale = rawList(helper: [:], last: &last, arm: true, chipName: "Apple M1")
        check("helper stale: GPU row stays, readings go null",
              live.count == 1 && stale.count == 1 && stale[0]["model"] as? String == "Apple M1"
                && stale[0]["load"] == nil && stale[0]["power"] == nil
                && entries(stale)[0]["id"] as? String == entries(live)[0]["id"] as? String)
        var none0: [[String: Any]] = []
        let armStart = rawList(helper: [:], last: &none0, arm: true, chipName: "Apple M2 Max")
        let intelStart = rawList(helper: [:], last: &none0, arm: false, chipName: "Intel(R) Core(TM) i9")
        check("before the helper speaks: Apple Silicon has its chip's GPU, Intel waits",
              armStart.count == 1 && armStart[0]["model"] as? String == "Apple M2 Max" && intelStart.isEmpty)

        // protocol/gpu-selection-vectors.json, shared with every other host.
        // normalizeChoice then resolve: the path a saved or clicked choice takes.
        // Nothing checked is not a pass: a file that is missing, unreadable, not
        // JSON or without cases is a FAIL, and so is each malformed case — on
        // its own line, so the cases after it are still checked and reported.
        if let vectors {
            var cases: [Any] = []
            var unread: String?
            if !FileManager.default.fileExists(atPath: vectors) {
                unread = "no such file"
            } else if let raw = try? Data(contentsOf: URL(fileURLWithPath: vectors)) {
                if let doc = try? JSONSerialization.jsonObject(with: raw) {
                    if let v = (doc as? [String: Any])?["cases"] as? [Any] {
                        cases = v
                        if v.isEmpty { unread = "\"cases\" array is empty" }
                    } else {
                        unread = "no \"cases\" array"
                    }
                } else {
                    unread = "not valid JSON"
                }
            } else {
                unread = "cannot be read"
            }
            check("golden vectors file read (\(vectors))", unread == nil, unread ?? "")
            for (n, item) in cases.enumerated() {
                let label = "vector: " + (((item as? [String: Any])?["name"] as? String)
                    .flatMap { $0.isEmpty ? nil : $0 } ?? "cases[\(n)]")
                let g: GoldenCase
                do { g = try goldenCase(item) } catch {
                    check(label, false, "malformed case: \((error as? Malformed)?.why ?? "\(error)")")
                    continue
                }
                let s = resolve(g.gpus, choice: normalizeChoice(g.choice))
                let id = s.index >= 0 ? g.gpus[s.index]["id"] as? String : nil
                func show(_ s: Selection, _ id: String?) -> String {
                    "index \(s.index) id \(id ?? "null") auto \(s.auto) missing \(s.missing)"
                }
                check(label, s == g.expect && id == g.expectId,
                      "expect \(show(g.expect, g.expectId))\n       got    \(show(s, id))")
            }
        }

        print(fail == 0 ? "\ngpu selftest passed: \(pass)/\(pass)" : "\ngpu selftest FAILED: \(fail) of \(pass + fail)")
        return fail == 0
    }
}
