import Foundation
import IOKit.hid

/// Streams SYSMON frames to a Genki Manta over USB HID.
///
/// Port of src/manta-link.js. node-hid has no Swift equivalent, so this goes
/// straight to IOKit HID — which is the better transport anyway: probing on the
/// Steam Deck showed the pad's HID interface has NO interrupt OUT endpoint, so
/// writes only land as SET_REPORT on the control endpoint.
/// IOHIDDeviceSetReport *is* SET_REPORT, whereas a plain write() needs the
/// kernel to fall back to one.
///
/// Normative wire format: protocol/sysmon-v1.md. encodeSysmon is held to the
/// same golden vectors as the JS and Python encoders (protocol/test-vectors.json).
final class MantaLink {
    /// Factory VID/PIDs, protocol/manta-devices.json. All are matched; only the
    /// vendor interface (usage page 0xFF00) of whichever is present is written.
    static let deviceIDs: [(vid: Int, pid: Int)] = [
        (0x1A34, 0x0833),   // controller, XInput
        (0x1A34, 0x0834),   // controller, DInput
        (0x1A34, 0x0835),   // dongle, XInput
        (0x1A34, 0x0836),   // dongle, DInput
    ]
    /// Pre-factory firmware's ID. A saved override equal to it is a stale
    /// default from an older build, not a choice - see "legacy" in manta-devices.json.
    static let legacyID = (vid: 0x0079, pid: 0x198C)
    static let usagePage = 0xFF00
    static let reportID: UInt8 = 0xF1
    static let frameBytes = 64

    private let ids: [(vid: Int, pid: Int)]
    private var manager: IOHIDManager?
    private var devices: [IOHIDDevice] = []
    private var timer: Timer?
    private var latest: Sensors.Readings?
    private(set) var armed = false
    private let onStatus: ([String: Any]) -> Void

    /// Set when a device matched but reported a usage page other than 0xFF00 —
    /// the failure mode README-MAC.md flags as the riskiest macOS unknown, where
    /// the filter silently matches nothing and the pad never receives anything.
    private(set) var sawNonVendorOnly = false

    /// `hid: false` opens no HID manager, so no device is ever found or
    /// written: --selftest-sysmon reads `frame` from such a link.
    init(vid: Int? = nil, pid: Int? = nil, hid: Bool = true,
         onStatus: @escaping ([String: Any]) -> Void) {
        if let vid, let pid, (vid, pid) != MantaLink.legacyID {
            ids = [(vid, pid)]
        } else {
            ids = MantaLink.deviceIDs
        }
        self.onStatus = onStatus
        if hid { startManager() }
    }

    // ── frame encoding ───────────────────────────────────────────────────────
    static func clampByte(_ v: Double?) -> UInt8 {
        guard let v, v.isFinite else { return 0 }
        return UInt8(max(0, min(255, (v).rounded(.toNearestOrAwayFromZero))))
    }

    /// One SYSMON page-0 frame. Byte-for-byte the same layout as
    /// encodeSysmon() in src/manta-link.js and encode_sysmon() in the Deck plugin.
    /// `s` has the snapshot's shape: a golden vector's snapshot, or for the
    /// pad the readings Sensors.sample hands over - never the rounded
    /// snapshot the panel shows.
    static func encodeSysmon(_ s: [String: Any]) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: frameBytes)
        func d(_ path: [String]) -> Double? {
            var cur: Any? = s
            for p in path { cur = (cur as? [String: Any])?[p] }
            return cur as? Double
        }
        let memTotal = d(["mem", "total"]), memUsed = d(["mem", "used"])
        let vramTotal = d(["gpu", "vramTotal"]), vramUsed = d(["gpu", "vramUsed"])
        buf[0] = reportID; buf[1] = 0x01; buf[2] = 0x01
        buf[3] = clampByte(d(["cpu", "load"]))
        buf[4] = clampByte(d(["gpu", "load"]))
        buf[5] = clampByte((memTotal ?? 0) > 0 ? (memUsed ?? 0) / memTotal! * 100 : nil)
        buf[6] = clampByte((vramTotal ?? 0) > 0 ? (vramUsed ?? 0) / vramTotal! * 100 : nil)
        buf[7] = clampByte(d(["cpu", "temp"]))
        buf[8] = clampByte(d(["fps", "value"]))      // 255 = ">=255", 0 = no data
        buf[9] = clampByte(d(["gpu", "temp"]))
        return buf
    }

    /// "f1 01 01 2a ...": the first `count` bytes, lowercase, the way the
    /// golden vectors write them. --dump prints a frame with it.
    static func hex(_ frame: [UInt8], count: Int = 10) -> String {
        frame.prefix(count).map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    // ── device discovery ─────────────────────────────────────────────────────
    private func startManager() {
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [[String: Any]] = ids.map {
            [kIOHIDVendorIDKey as String: $0.vid, kIOHIDProductIDKey as String: $0.pid]
        }
        IOHIDManagerSetDeviceMatchingMultiple(mgr, match as CFArray)
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let cb: IOHIDDeviceCallback = { context, _, _, _ in
            guard let context else { return }
            Unmanaged<MantaLink>.fromOpaque(context).takeUnretainedValue().rescan()
        }
        // hotplug, rather than the JS version's polling rescan
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, cb, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, cb, ctx)
        manager = mgr
        rescan()
    }

    func rescan() {
        guard let mgr = manager else { return }
        let all = (IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>).map(Array.init) ?? []
        var vendor: [IOHIDDevice] = []
        var sawAny = false
        for dev in all {
            sawAny = true
            let up = IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsagePageKey as CFString) as? Int
            if up == MantaLink.usagePage { vendor.append(dev) }
        }
        sawNonVendorOnly = sawAny && vendor.isEmpty
        if sawNonVendorOnly {
            writeStderr("manta-link: pad present but no interface reports usagePage 0xFF00 — the filter matches nothing\n")
        }
        devices = vendor
        emit()
    }

    // ── sending ──────────────────────────────────────────────────────────────
    /// What the frames from now on are encoded from: Sensors.sample hands
    /// over the readings behind the snapshot the panel shows rather than
    /// that rounded snapshot (protocol/sysmon-v1.md section 3, rule 6). A
    /// Sensors.Readings, not a dictionary, so a snapshot cannot be passed.
    func update(_ readings: Sensors.Readings) { latest = readings }

    /// The frame the next tick sends, nil before the first update.
    var frame: [UInt8]? { latest.map { MantaLink.encodeSysmon($0.values) } }

    func setArmed(_ on: Bool) {
        armed = on
        timer?.invalidate(); timer = nil
        if on {
            rescan()
            timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.tick()
            }
            tick()
        } else {
            emit()
        }
    }

    private func tick() {
        guard armed else { return }
        // A failed SetReport drops the device from the list, and hotplug is the
        // only thing that ever put it back — so one transient error (pad asleep,
        // 2.4 GHz dongle re-associating) killed the link until the app was
        // restarted. Re-ask IOKit whenever there is nothing to write to.
        if devices.isEmpty { rescan() }
        guard !devices.isEmpty, let frame = self.frame else { return }
        var alive: [IOHIDDevice] = []
        for dev in devices {
            let r = frame.withUnsafeBufferPointer { p -> IOReturn in
                IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput,
                                     CFIndex(MantaLink.reportID), p.baseAddress!, p.count)
            }
            if r == kIOReturnSuccess { alive.append(dev) }
        }
        if alive.count != devices.count { devices = alive; emit() }
    }

    /// `count` is the key the panel reads (and every other host sends); with
    /// only `pads` here, two pads on a Mac read as one in the footer and the
    /// DEVICE line. `pads` stays for anything already reading --dump's __link.
    func status() -> [String: Any] {
        ["armed": armed, "connected": !devices.isEmpty, "count": devices.count, "pads": devices.count,
         "usagePageMismatch": sawNonVendorOnly, "ids": connectedIDs()]
    }

    /// "1A34:0833" per distinct connected device, for the panel's status line.
    private func connectedIDs() -> [String] {
        var seen: [String] = []
        for dev in devices {
            let v = IOHIDDeviceGetProperty(dev, kIOHIDVendorIDKey as CFString) as? Int ?? 0
            let p = IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int ?? 0
            let id = String(format: "%04X:%04X", v, p)
            if !seen.contains(id) { seen.append(id) }
        }
        return seen
    }

    private func emit() { onStatus(status()) }

    func dispose() { setArmed(false) }

    // ── --selftest-sysmon ────────────────────────────────────────────────────

    /// protocol/sysmon-v1.md section 3, rule 6 on this host, from a sample to
    /// the frame it would send: the pad is sent bytes from the readings, the
    /// panel the values rounded from them. Each poll is Sensors.sample, the
    /// call AppDelegate.tick and --dump make, on readings put in place of the
    /// CPU counters, the RAM figure and the helper's line (Sensors.Fixed),
    /// with a link that opens no HID device; what is checked is the frame
    /// that link would send. Every reading sits where rounding twice moves
    /// its byte, so a host that handed the link the panel's values again -
    /// in Sensors.sample or in how snapshot() builds the readings - fails
    /// here. No file is read or written, no helper or device is opened.
    static func selfTest() -> Bool {
        var pass = 0, fail = 0
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            if ok { pass += 1; print("  PASS \(name)"); return }
            fail += 1
            print("  FAIL \(name)")
            let d = detail()
            if !d.isEmpty { print("       \(d)") }
        }
        func helper(_ json: String) -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        }
        func at(_ d: Any?, _ path: String...) -> Any? {
            var cur = d
            for k in path { cur = (cur as? [String: Any])?[k] }
            return cur
        }

        // Two identical cards, the second one picked; integers as the helper's
        // JSON carries them, so NSNumber is read the way it arrives.
        let twins = helper("""
            {"cpuTemp": 44.46, "displayFps": 29.46, "gpus": [
              {"model": "AMD Radeon Pro W5700X", "vendor": "amd", "integrated": false,
               "load": 10, "temp": 50, "vramUsed": 1, "vramTotal": 16},
              {"model": "AMD Radeon Pro W5700X", "vendor": "amd", "integrated": false,
               "load": 41.46, "temp": 52.46, "vramUsed": 0.94, "vramTotal": 8}]}
            """)
        let pick = ["id": "AMD Radeon Pro W5700X#1", "name": "AMD Radeon Pro W5700X"]
        let sensors = Sensors(fixed: Sensors.Fixed(cpuLoad: nil, memUsed: nil, helper: [:]), memTotal: 8)
        let link = MantaLink(hid: false) { _ in }
        /// One poll as the app takes it: the snapshot it shows, and the first
        /// 10 bytes of the frame the link would send for that sample. A CPU
        /// load of 63.46 (rule 6's own example) and 4.5273 of the 8 GB of RAM
        /// unless given.
        func poll(_ h: [String: Any], _ choice: Any, cpu: Double? = 63.46, mem: Double? = 4.5273)
            -> (snap: [String: Any], sent: String) {
            sensors.fixed = Sensors.Fixed(cpuLoad: cpu, memUsed: mem, helper: h)
            sensors.gpuChoice = choice
            let snap = sensors.sample(to: link)
            return (snap, link.frame.map { hex($0) } ?? "no frame")
        }

        // gpu 41.46, VRAM 0.94 of 8 GB, cpu temp 44.46, 29.46 fps, gpu temp 52.46
        let p = poll(twins, pick)
        check("the panel is shown the sample rounded: cpu 63.5, RAM 4.5 of 8, the second card 41.5 / 52.5 / VRAM 0.9 of 8",
              at(p.snap, "cpu", "load") as? Double == 63.5 && at(p.snap, "mem", "used") as? Double == 4.5
                && at(p.snap, "mem", "total") as? Double == 8 && at(p.snap, "gpuSel", "index") as? Int == 1
                && at(p.snap, "gpu", "load") as? Double == 41.5 && at(p.snap, "gpu", "temp") as? Double == 52.5
                && at(p.snap, "gpu", "vramUsed") as? Double == 0.9 && at(p.snap, "gpu", "vramTotal") as? Double == 8,
              "got cpu \(at(p.snap, "cpu", "load") ?? "nil"), mem \(at(p.snap, "mem") ?? "nil"), gpu \(at(p.snap, "gpu") ?? "nil")")
        check("rule 6: the link sends every byte from the readings (cpu 63.46 is byte 3 = 63, not 64)",
              p.sent == "f1 01 01 3f 29 39 0c 2c 1d 34",
              "want f1 01 01 3f 29 39 0c 2c 1d 34\n       got  \(p.sent)")
        // The same sample as the panel shows it, to show these readings do
        // sit where encoding the display moves a byte.
        let shown = hex(encodeSysmon(p.snap))
        check("the snapshot shown would send bytes 3-9 each one off",
              shown == "f1 01 01 40 2a 38 0b 2d 1e 35",
              "want f1 01 01 40 2a 38 0b 2d 1e 35\n       got  \(shown)")

        // whichever GPU is sent, its own readings go with it
        let auto = poll(twins, NSNull())
        check("Auto: the first card is sent, from its readings (integers from JSON read as numbers)",
              at(auto.snap, "gpuSel", "index") as? Int == 0 && auto.sent == "f1 01 01 3f 0a 39 06 2c 1d 32",
              "want f1 01 01 3f 0a 39 06 2c 1d 32\n       got  \(auto.sent)")
        let gone = poll(twins, ["id": "AMD Radeon Pro W5800X#0", "name": "AMD Radeon Pro W5800X"])
        check("saved GPU missing: the first card is sent, with its readings",
              at(gone.snap, "gpuSel", "missing") as? Bool == true && gone.sent == "f1 01 01 3f 0a 39 06 2c 1d 32",
              "got \(gone.sent), gpuSel \(at(gone.snap, "gpuSel") ?? "nil")")
        // helper restarting: the rows keep the cards' identity only
        let stale = poll([:], pick)
        check("helper stale: both rows stay, every helper byte is 0 (no data), cpu load and RAM still sent",
              (at(stale.snap, "gpus") as? [Any])?.count == 2 && at(stale.snap, "gpuSel", "index") as? Int == 1
                && at(stale.snap, "gpu", "vramTotal") as? Double == 8 && stale.sent == "f1 01 01 3f 00 39 00 00 00 00",
              "want f1 01 01 3f 00 39 00 00 00 00\n       got  \(stale.sent)")
        let none = poll(helper(#"{"cpuTemp": 44.46, "displayFps": 29.46, "gpus": []}"#), NSNull())
        check("no GPU: bytes 4, 6 and 9 are 0 (no data), the rest still sent",
              (at(none.snap, "gpus") as? [Any])?.isEmpty == true && at(none.snap, "gpuSel", "index") as? Int == -1
                && none.sent == "f1 01 01 3f 00 39 00 2c 1d 00",
              "want f1 01 01 3f 00 39 00 2c 1d 00\n       got  \(none.sent)")

        // rule 6's other case, as sysmon-v1.md states it: a small pool is
        // not sent in 0.1 GB steps. 20 MiB of a 512 MiB carve-out is 3.9% -
        // shown as 0.0 GB, it went out as 0, "no data".
        let small = poll(helper("""
            {"gpus": [{"model": "AMD Radeon Graphics", "vendor": "amd", "integrated": false,
                       "vramUsed": 0.01953125, "vramTotal": 0.5}]}
            """), NSNull())
        check("20 MiB of 512 MiB: shown as 0.0 GB, sent as VRAM byte 4, not 0 (no data)",
              at(small.snap, "gpu", "vramUsed") as? Double == 0 && encodeSysmon(small.snap)[6] == 0
                && small.sent == "f1 01 01 3f 00 39 04 00 00 00",
              "want f1 01 01 3f 00 39 04 00 00 00\n       got  \(small.sent)")

        // cpu, RAM and fps not read: no data, never a fabricated 0 reading
        let blank = poll(helper(#"{"gpus": []}"#), NSNull(), cpu: nil, mem: nil)
        check("nothing read: every payload byte 0",
              at(blank.snap, "cpu", "load") is NSNull && at(blank.snap, "mem", "used") is NSNull
                && blank.sent == "f1 01 01 00 00 00 00 00 00 00",
              "got \(blank.sent)")

        print(fail == 0 ? "\nsysmon selftest passed: \(pass)/\(pass)" : "\nsysmon selftest FAILED: \(fail) of \(pass + fail)")
        return fail == 0
    }
}
