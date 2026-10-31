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
    private var latest: [String: Any]?
    private(set) var armed = false
    private let onStatus: ([String: Any]) -> Void

    /// Set when a device matched but reported a usage page other than 0xFF00 —
    /// the failure mode README-MAC.md flags as the riskiest macOS unknown, where
    /// the filter silently matches nothing and the pad never receives anything.
    private(set) var sawNonVendorOnly = false

    init(vid: Int? = nil, pid: Int? = nil, onStatus: @escaping ([String: Any]) -> Void) {
        if let vid, let pid, (vid, pid) != MantaLink.legacyID {
            ids = [(vid, pid)]
        } else {
            ids = MantaLink.deviceIDs
        }
        self.onStatus = onStatus
        startManager()
    }

    // ── frame encoding ───────────────────────────────────────────────────────
    static func clampByte(_ v: Double?) -> UInt8 {
        guard let v, v.isFinite else { return 0 }
        return UInt8(max(0, min(255, (v).rounded(.toNearestOrAwayFromZero))))
    }

    /// One SYSMON page-0 frame. Byte-for-byte the same layout as
    /// encodeSysmon() in src/manta-link.js and encode_sysmon() in the Deck plugin.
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
            FileHandle.standardError.write(
                "manta-link: pad present but no interface reports usagePage 0xFF00 — the filter matches nothing\n"
                    .data(using: .utf8)!)
        }
        devices = vendor
        emit()
    }

    // ── sending ──────────────────────────────────────────────────────────────
    func update(_ snapshot: [String: Any]) { latest = snapshot }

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
        guard let snap = latest, !devices.isEmpty else { return }
        let frame = MantaLink.encodeSysmon(snap)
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

    func status() -> [String: Any] {
        ["armed": armed, "connected": !devices.isEmpty, "pads": devices.count,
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
}
