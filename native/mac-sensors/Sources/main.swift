// manta-sensors — tiny privileged-API helper for Manta Monitor on macOS.
// Prints one NDJSON line per second, e.g.
//   {"cpuTemp":46.6,"cpuPower":1.1,"pcpuClock":3118,"gpuLoad":12,"gpuPower":9.8}
// Missing values are omitted — the app renders them as "—", never 0.
//
// Sources (no root required for any of them):
//   - temperatures: AppleSMC user client, key enumeration (works across
//     Intel and Apple Silicon without per-chip key tables)
//   - GPU utilization + resident memory: IOAccelerator "PerformanceStatistics"
//   - power and DVFS clocks: IOReport (private, resolved at runtime)
//   - fan RPM and total system power: AppleSMC
//
// Verified on an M1 MacBook Pro: CPU 1.05 W idle / 14.87 W loaded, GPU
// 0.02 W / 9.83 W, P-core 3204 MHz and GPU 1278 MHz at their published peaks.

import Foundation
import IOKit
import CoreGraphics

// ── SMC plumbing (classic AppleSMC user-client layout, 80-byte struct) ───────

typealias SMCBytes = (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                      UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                      UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                      UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)

struct SMCVersion { var major: UInt8 = 0; var minor: UInt8 = 0; var build: UInt8 = 0
                    var reserved: UInt8 = 0; var release: UInt16 = 0 }
struct SMCPLimitData { var version: UInt16 = 0; var length: UInt16 = 0
                       var cpuPLimit: UInt32 = 0; var gpuPLimit: UInt32 = 0; var memPLimit: UInt32 = 0 }
struct SMCKeyInfoData { var dataSize: UInt32 = 0; var dataType: UInt32 = 0
                        var dataAttributes: UInt8 = 0; var pad0: UInt8 = 0; var pad1: UInt8 = 0; var pad2: UInt8 = 0 }
struct SMCKeyData {
    var key: UInt32 = 0
    var vers = SMCVersion()
    var pLimitData = SMCPLimitData()
    var keyInfo = SMCKeyInfoData()
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: SMCBytes = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
}

let kSMCHandleYPCEvent: UInt32 = 2
let kSMCReadKey: UInt8 = 5
let kSMCGetKeyFromIndex: UInt8 = 8
let kSMCGetKeyInfo: UInt8 = 9

func fourCC(_ s: String) -> UInt32 {
    var r: UInt32 = 0
    for c in s.utf8 { r = (r << 8) | UInt32(c) }
    return r
}
func fourCCString(_ v: UInt32) -> String {
    let b = [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
    return String(bytes: b, encoding: .ascii) ?? "????"
}

final class SMC {
    private var conn: io_connect_t = 0

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == kIOReturnSuccess else { return nil }
    }
    deinit { if conn != 0 { IOServiceClose(conn) } }

    private func call(_ input: inout SMCKeyData) -> SMCKeyData? {
        var output = SMCKeyData()
        var outSize = MemoryLayout<SMCKeyData>.stride
        let inSize = MemoryLayout<SMCKeyData>.stride
        let kr = IOConnectCallStructMethod(conn, kSMCHandleYPCEvent, &input, inSize, &output, &outSize)
        guard kr == kIOReturnSuccess, output.result == 0 else { return nil }
        return output
    }

    func keyCount() -> Int {
        guard let v = readRaw(key: "#KEY") else { return 0 }
        return Int(UInt32(v.bytes[0]) << 24 | UInt32(v.bytes[1]) << 16 | UInt32(v.bytes[2]) << 8 | UInt32(v.bytes[3]))
    }

    func keyAt(index: Int) -> String? {
        var input = SMCKeyData()
        input.data8 = kSMCGetKeyFromIndex
        input.data32 = UInt32(index)
        guard let out = call(&input) else { return nil }
        return fourCCString(out.key)
    }

    struct RawValue { var bytes: [UInt8]; var type: String }

    func readRaw(key: String) -> RawValue? {
        var info = SMCKeyData()
        info.key = fourCC(key)
        info.data8 = kSMCGetKeyInfo
        guard let infoOut = call(&info) else { return nil }
        let size = Int(infoOut.keyInfo.dataSize)
        guard size > 0, size <= 32 else { return nil }

        var read = SMCKeyData()
        read.key = fourCC(key)
        read.keyInfo = infoOut.keyInfo
        read.data8 = kSMCReadKey
        guard let out = call(&read) else { return nil }
        let mirror = Mirror(reflecting: out.bytes)
        let all = mirror.children.compactMap { $0.value as? UInt8 }
        return RawValue(bytes: Array(all.prefix(size)), type: fourCCString(infoOut.keyInfo.dataType))
    }

    /// Decode a key to Double if its type is a known numeric encoding.
    func readNumber(key: String) -> Double? {
        guard let raw = readRaw(key: key) else { return nil }
        let b = raw.bytes
        switch raw.type {
        case "flt ":
            guard b.count >= 4 else { return nil }
            let bits = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
            return Double(Float(bitPattern: bits))            // little-endian float
        case "sp78":
            guard b.count >= 2 else { return nil }
            let v = Int16(bitPattern: UInt16(b[0]) << 8 | UInt16(b[1]))
            return Double(v) / 256.0
        case "ioft":
            // 64-bit 16.16 fixed point, little-endian. Apple Silicon reports
            // the TG0* keys this way; without it they decode as nil.
            guard b.count >= 8 else { return nil }
            var v: UInt64 = 0
            for i in (0..<8).reversed() { v = (v << 8) | UInt64(b[i]) }
            return Double(v) / 65536.0
        case "ui8 ": return b.count >= 1 ? Double(b[0]) : nil
        case "ui16": return b.count >= 2 ? Double(UInt16(b[0]) << 8 | UInt16(b[1])) : nil
        default: return nil
        }
    }
}

// ── temperature discovery ────────────────────────────────────────────────────
// Enumerate every SMC key once, keep the plausible temperature keys, then poll
// only those. Chip-agnostic: no per-generation key tables to maintain.
//
// Apple Silicon reports each core sensor four times — "Tp7a"/"Tp7b"/"Tp7x"/
// "Tp7z" — where b and z are the a/x reading plus a fixed per-sensor offset
// (measured: Tp7a 46.6, Tp7b 55.7, Tp7x 50.4, Tp7z 65.4, all at the same
// instant). Taking a plain max across all of them reported 78 °C on an idle
// M1 whose cores were at 46 °C. So: collapse each sensor group to its base
// (lowest) variant, then take the hottest group.
//
// On Apple Silicon only Tp (P-core) and Te (E-core) are true core sensors;
// TC** on this generation tracks something hotter and is not the die.

func isAppleSilicon() -> Bool {
    var size = 0
    sysctlbyname("hw.optional.arm64", nil, &size, nil, 0)
    var v: Int32 = 0; size = MemoryLayout<Int32>.size
    guard sysctlbyname("hw.optional.arm64", &v, &size, nil, 0) == 0 else { return false }
    return v == 1
}

let ARM = isAppleSilicon()

func discoverTempKeys(_ smc: SMC) -> (cpu: [String], gpu: [String]) {
    var cpu: [String] = [], gpu: [String] = []
    let n = smc.keyCount()
    for i in 0..<n {
        guard let k = smc.keyAt(index: i) else { continue }
        let isCpu = ARM ? (k.hasPrefix("Tp") || k.hasPrefix("Te"))
                        : (k.hasPrefix("TC") || k.hasPrefix("Tp") || k.hasPrefix("Te") || k.hasPrefix("Tf"))
        // Apple Silicon has no GPU die sensor. TG0B/TG0C/TG0H/TG0V exist and
        // decode (as ioft), and Tg1b/Tg4b read a hard 0.0 — but measured across
        // 30 s of 99% GPU load on an M1 not one of them moved, while the shared
        // die sensors rose 20 °C. They are not the GPU. Reporting them would
        // put a number on screen that never changes, which is worse than "—".
        let isGpu = !ARM && (k.hasPrefix("TG") || k.hasPrefix("Tg"))
        guard isCpu || isGpu else { continue }
        guard let v = smc.readNumber(key: k), v > 5, v < 120 else { continue }
        if isCpu { cpu.append(k) } else { gpu.append(k) }
    }
    return (cpu, gpu)
}

/// Hottest sensor, after collapsing each 3-character sensor group ("Tp7a",
/// "Tp7b", "Tp7x", "Tp7z" -> "Tp7") to its base reading.
func maxTemp(_ smc: SMC, _ keys: [String]) -> Double? {
    var groups: [String: Double] = [:]
    for k in keys {
        guard let v = smc.readNumber(key: k), v > 5, v < 120 else { continue }
        let g = String(k.prefix(3))
        groups[g] = min(groups[g] ?? v, v)
    }
    return groups.values.max()
}

// ── GPU utilization + resident memory via IOAccelerator (public IORegistry) ──
// AGXAccelerator on Apple Silicon is a subclass of IOAccelerator, so the same
// match works on both architectures (verified on M1).

func gpuStats() -> (load: Double?, memBytes: Double?) {
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == kIOReturnSuccess else { return (nil, nil) }
    defer { IOObjectRelease(iter) }
    var load: Double? = nil, mem: Double? = nil
    var entry = IOIteratorNext(iter)
    while entry != 0 {
        defer { IOObjectRelease(entry); entry = IOIteratorNext(iter) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == kIOReturnSuccess,
              let dict = props?.takeRetainedValue() as? [String: Any],
              let stats = dict["PerformanceStatistics"] as? [String: Any] else { continue }
        for key in ["Device Utilization %", "GPU Activity(%)"] {
            if let v = stats[key] as? NSNumber { load = max(load ?? 0, v.doubleValue) }
        }
        if let v = stats["In use system memory"] as? NSNumber { mem = max(mem ?? 0, v.doubleValue) }
    }
    return (load, mem)
}

// ── IOReport: power and DVFS clocks ─────────────────────────────────────────
// Apple exposes no public API for CPU/GPU wattage or core frequency. IOReport
// is the interface every macOS hardware monitor uses and it needs no root, but
// it IS private: every symbol is resolved at runtime and any failure leaves the
// values nil, so a future macOS change degrades the panel to "—" instead of
// killing the helper.
//
// Energy arrives as a counter; watts = delta joules / delta seconds. Unit
// labels differ per channel (CPU reports mJ, GPU nJ on M1), so the label is
// read rather than assumed.
//
// Clocks come from per-core DVFS residency: the share of the interval each
// core spent in each P-state, weighted by that state's frequency. The
// frequency tables live in the device tree at /arm-io/pmgr as voltage-states*,
// pairs of (Hz, mV). Verified against the M1's published steps: E-core
// 600/972/1332/1704/2064 MHz, P-core 600/828/.../3204 MHz.

typealias IOReportSubRef = UnsafeMutableRawPointer

private typealias FnCopyAll = @convention(c) (UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
private typealias FnCopyInGroup = @convention(c) (CFString, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
private typealias FnMerge = @convention(c) (CFMutableDictionary, CFMutableDictionary, CFTypeRef?) -> Void
private typealias FnCreateSub = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> IOReportSubRef?
private typealias FnSamples = @convention(c) (IOReportSubRef, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
private typealias FnDelta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
private typealias FnIterate = @convention(c) (CFDictionary, @convention(block) (CFDictionary) -> Int32) -> Void
private typealias FnChStr = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
private typealias FnSimple = @convention(c) (CFDictionary, Int32) -> Int64
private typealias FnStCount = @convention(c) (CFDictionary) -> Int32
private typealias FnStName = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?
private typealias FnStRes = @convention(c) (CFDictionary, Int32) -> Int64

/// (Hz, mV) pairs from a device-tree voltage-states blob, as MHz.
func voltageStates(_ prop: String) -> [Double] {
    let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/arm-io/pmgr")
    guard entry != 0 else { return [] }
    defer { IOObjectRelease(entry) }
    guard let data = IORegistryEntryCreateCFProperty(entry, prop as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Data else { return [] }
    var out: [Double] = []
    var i = 0
    while i + 8 <= data.count {
        let hz = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt32.self) }
        if hz > 0 { out.append(Double(hz) / 1e6) }
        i += 8
    }
    return out
}

final class IOReportSampler {
    private var sub: IOReportSubRef?
    private var subbed: CFMutableDictionary?
    private var prev: CFDictionary?
    private var prevAt = Date()

    private let fSamples: FnSamples
    private let fDelta: FnDelta
    private let fIterate: FnIterate
    private let fGroup: FnChStr
    private let fSubGroup: FnChStr
    private let fName: FnChStr
    private let fUnit: FnChStr?
    private let fSimple: FnSimple
    private let fStCount: FnStCount
    private let fStName: FnStName
    private let fStRes: FnStRes

    private let eStates: [Double]
    private let pStates: [Double]
    private let gStates: [Double]

    init?() {
        guard let h = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return nil }
        func sym<T>(_ n: String, _ t: T.Type) -> T? {
            guard let p = dlsym(h, n) else { return nil }
            return unsafeBitCast(p, to: t)
        }
        guard let copyAll = sym("IOReportCopyAllChannels", FnCopyAll.self),
              let createSub = sym("IOReportCreateSubscription", FnCreateSub.self),
              let samples = sym("IOReportCreateSamples", FnSamples.self),
              let delta = sym("IOReportCreateSamplesDelta", FnDelta.self),
              let iterate = sym("IOReportIterate", FnIterate.self),
              let group = sym("IOReportChannelGetGroup", FnChStr.self),
              let subgroup = sym("IOReportChannelGetSubGroup", FnChStr.self),
              let name = sym("IOReportChannelGetChannelName", FnChStr.self),
              let simple = sym("IOReportSimpleGetIntegerValue", FnSimple.self),
              let stc = sym("IOReportStateGetCount", FnStCount.self),
              let stn = sym("IOReportStateGetNameForIndex", FnStName.self),
              let str = sym("IOReportStateGetResidency", FnStRes.self)
        else { return nil }

        fSamples = samples; fDelta = delta; fIterate = iterate
        fGroup = group; fSubGroup = subgroup; fName = name
        fUnit = sym("IOReportChannelGetUnitLabel", FnChStr.self)
        fSimple = simple; fStCount = stc; fStName = stn; fStRes = str

        eStates = voltageStates("voltage-states1-sram")
        pStates = voltageStates("voltage-states5-sram")
        gStates = voltageStates("voltage-states9")

        // Subscribe to the three groups this actually reads, not to everything.
        //
        // IOReportCopyAllChannels returns every channel the system publishes —
        // 7,287 on this M1 — and all of them were then sampled, delta'd and
        // iterated once a second. That cost 12% of a core, continuously, for a
        // helper that reports five numbers. Energy Model, CPU Stats and GPU
        // Stats together are ~240 channels.
        let wanted = ["Energy Model", "CPU Stats", "GPU Stats"]
        var scoped: CFMutableDictionary? = nil
        if let inGroup = sym("IOReportCopyChannelsInGroup", FnCopyInGroup.self),
           let merge = sym("IOReportMergeChannels", FnMerge.self) {
            for g in wanted {
                guard let part = inGroup(g as CFString, nil, 0, 0, 0)?.takeRetainedValue() else { continue }
                if let acc = scoped { merge(acc, part, nil) } else { scoped = part }
            }
            if let acc = scoped,
               (((acc as NSDictionary)["IOReportChannels"] as? [Any])?.count ?? 0) == 0 { scoped = nil }
        }
        // Fall back to the full subscription if the scoped symbols are absent —
        // correctness first; these are private and may move.
        guard let all = scoped ?? copyAll(0, 0)?.takeRetainedValue() else { return nil }
        let nch = ((all as NSDictionary)["IOReportChannels"] as? [Any])?.count ?? -1
        FileHandle.standardError.write(
            "manta-sensors: ioreport channels=\(nch)\(scoped == nil ? " (unscoped)" : "")\n"
                .data(using: .utf8)!)
        var out: Unmanaged<CFMutableDictionary>?
        guard let s = createSub(nil, all, &out, 0, nil) else { return nil }
        sub = s
        subbed = out?.takeRetainedValue()
        guard subbed != nil else { return nil }
        prev = fSamples(s, subbed!, nil)?.takeRetainedValue()
        prevAt = Date()
    }

    struct Reading { var cpuPower: Double?; var gpuPower: Double?
                     var eClock: Double?; var pClock: Double?; var gClock: Double? }

    /// Delta against the previous call. The first call after init covers the
    /// time since init, so the caller should discard nothing — it is valid.
    func sample() -> Reading {
        var r = Reading(cpuPower: nil, gpuPower: nil, eClock: nil, pClock: nil, gClock: nil)
        guard let s = sub, let ch = subbed, let old = prev else { return r }
        let now = Date()
        let dt = now.timeIntervalSince(prevAt)
        guard dt > 0.05, let cur = fSamples(s, ch, nil)?.takeRetainedValue(),
              let d = fDelta(old, cur, nil)?.takeRetainedValue() else { return r }
        prev = cur; prevAt = now

        var cpuJ: Double? = nil, gpuJ: Double? = nil
        var eSum = 0.0, eAct = 0.0, pSum = 0.0, pAct = 0.0, gSum = 0.0, gAct = 0.0

        let str: (Unmanaged<CFString>?) -> String = { $0.map { $0.takeUnretainedValue() as String } ?? "" }

        fIterate(d) { chan -> Int32 in
            let g = str(self.fGroup(chan))
            let sg = str(self.fSubGroup(chan))
            let nm = str(self.fName(chan))

            if g == "Energy Model" {
                let raw = Double(self.fSimple(chan, 0))
                let unit = str(self.fUnit?(chan))
                let joules: Double
                if unit.contains("nJ") { joules = raw / 1e9 }
                else if unit.contains("uJ") { joules = raw / 1e6 }
                else { joules = raw / 1e3 }            // mJ, and the safe default
                if nm == "CPU Energy" { cpuJ = joules }
                if nm == "GPU Energy" { gpuJ = joules }
                return 0
            }

            let isCPU = g == "CPU Stats" && sg.contains("CPU Core Performance States")
            let isGPU = g == "GPU Stats" && sg == "GPU Performance States"
            guard isCPU || isGPU else { return 0 }

            let table = isGPU ? self.gStates : (nm.hasPrefix("E") ? self.eStates : self.pStates)
            guard !table.isEmpty else { return 0 }
            let n = self.fStCount(chan)
            var active = 0.0, weighted = 0.0
            for i in 0..<n {
                let sname = str(self.fStName(chan, i))
                let res = Double(self.fStRes(chan, i))
                if sname == "IDLE" || sname == "OFF" || sname == "DOWN" { continue }
                let idx = Int(i) - 1          // index 0 is the idle/off bucket
                if idx >= 0 && idx < table.count {
                    active += res
                    weighted += res * table[idx]
                }
            }
            guard active > 0 else { return 0 }
            if isGPU { gSum += weighted; gAct += active }
            else if nm.hasPrefix("E") { eSum += weighted; eAct += active }
            else { pSum += weighted; pAct += active }
            return 0
        }

        if let j = cpuJ { r.cpuPower = j / dt }
        if let j = gpuJ { r.gpuPower = j / dt }
        if eAct > 0 { r.eClock = eSum / eAct }
        if pAct > 0 { r.pClock = pSum / pAct }
        if gAct > 0 { r.gClock = gSum / gAct }
        return r
    }
}

// ── memory: file-backed + purgeable pages ────────────────────────────────────
// systeminformation reports cached: 0 on macOS, so the panel showed "—".
// Activity Monitor's "Cached Files" is external (file-backed) + purgeable.

func memCachedGB() -> Double? {
    var stats = vm_statistics64_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &stats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return nil }
    var pageSize: vm_size_t = 0
    guard host_page_size(mach_host_self(), &pageSize) == KERN_SUCCESS else { return nil }
    let pages = Double(stats.external_page_count) + Double(stats.purgeable_count)
    return pages * Double(pageSize) / 1_073_741_824.0
}

// ── battery (IOKit AppleSmartBattery, no root) ───────────────────────────────
// Health is the raw full-charge capacity against the design capacity, which is
// what the "Battery Health" panel reports. Amperage is signed and arrives as a
// two's-complement UInt64, so it must be reinterpreted rather than cast.

func batteryInfo() -> [String: Any] {
    var out: [String: Any] = [:]
    let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard svc != 0 else { return out }
    defer { IOObjectRelease(svc) }
    var props: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == kIOReturnSuccess,
          let d = props?.takeRetainedValue() as? [String: Any] else { return out }

    func num(_ k: String) -> Double? { (d[k] as? NSNumber)?.doubleValue }

    if let pct = num("CurrentCapacity") { out["batteryPct"] = pct }
    if let raw = num("AppleRawMaxCapacity"), let design = num("DesignCapacity"), design > 0 {
        out["batteryHealth"] = ((raw / design) * 1000).rounded() / 10
    }
    if let c = num("CycleCount") { out["batteryCycles"] = c }
    if let t = num("Temperature") { out["batteryTemp"] = (t / 100 * 10).rounded() / 10 }
    let charging = (d["IsCharging"] as? Bool) ?? false
    out["batteryCharging"] = charging
    out["batteryExternal"] = (d["ExternalConnected"] as? Bool) ?? false
    if let mins = num("TimeRemaining"), mins > 0, mins < 60 * 24 { out["batteryMinutes"] = mins }
    // Amperage is signed; CF hands it back as an unsigned 64-bit value.
    if let mv = num("Voltage"), let amp = (d["Amperage"] as? NSNumber)?.uint64Value {
        let ma = Double(Int64(bitPattern: amp))
        let w = mv * ma / 1_000_000.0
        out["batteryPower"] = (abs(w) * 10).rounded() / 10
        if !charging { out["batteryDraining"] = ma < 0 }
    }
    return out
}

// ── display frame rate + foreground app ─────────────────────────────────────
// macOS exposes no per-application frame counter — not publicly, and not
// privately either: SkyLight has no per-window or per-connection frame symbol,
// only CGSGetPerformanceData, which reports the WindowServer compositor as a
// whole. (This is also why iStat Menus labels its figure "GPU Frames Per
// Second" rather than per-app.)
//
// So the honest reading is: this is the DISPLAY frame rate, and it equals the
// foreground app's frame rate exactly when that app is fullscreen, because
// then it is the only thing driving the compositor. Windowed, it is the sum of
// whatever is animating anywhere. The app reports the app name and the
// fullscreen flag so the UI can say which of the two it is showing.
//
// The signature was recovered by disassembly, not guessed:
//   CGError CGSGetPerformanceData(CGSConnectionID, float*, float*, float*, float*)
// All four out-pointers are NULL-checked by the callee and written as 32-bit
// floats; the first is frames per second. Resolved at runtime, so if a future
// macOS drops it the field simply goes missing.

private typealias FnMainConn = @convention(c) () -> Int32
private typealias FnPerfData = @convention(c) (Int32, UnsafeMutablePointer<Float>?, UnsafeMutablePointer<Float>?,
                                               UnsafeMutablePointer<Float>?, UnsafeMutablePointer<Float>?) -> Int32

final class DisplayFPS {
    private let conn: Int32
    private let perf: FnPerfData
    init?() {
        guard let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
              let c = dlsym(h, "CGSMainConnectionID"), let p = dlsym(h, "CGSGetPerformanceData")
        else { return nil }
        conn = unsafeBitCast(c, to: FnMainConn.self)()
        perf = unsafeBitCast(p, to: FnPerfData.self)
    }
    func sample() -> Double? {
        var fps: Float = -1
        guard perf(conn, &fps, nil, nil, nil) == 0 else { return nil }
        guard fps.isFinite, fps >= 0, fps < 1000 else { return nil }
        return Double(fps)
    }
}

/// Frontmost normal window's owning app, and whether it covers the display.
/// Uses only window owner and bounds — both readable without Screen Recording
/// permission (window *titles* are not, and are never requested).
func foregroundApp() -> (name: String, fullscreen: Bool)? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                kCGNullWindowID) as? [[String: Any]] else { return nil }
    let screen = CGDisplayBounds(CGMainDisplayID())
    for w in list {
        // layer 0 is the ordinary window layer; menu-bar extras and the Dock
        // sit above it and would otherwise always win.
        guard (w[kCGWindowLayer as String] as? Int) == 0,
              let name = w[kCGWindowOwnerName as String] as? String else { continue }
        var full = false
        if let b = w[kCGWindowBounds as String] as? [String: CGFloat] {
            let wide = (b["Width"] ?? 0) >= screen.width - 1
            let tall = (b["Height"] ?? 0) >= screen.height - 1
            full = wide && tall
        }
        return (name, full)
    }
    return nil
}

// ── main loop ────────────────────────────────────────────────────────────────

setbuf(stdout, nil)   // line-latency output through pipes

let smc = SMC()
let tempKeys = smc.map(discoverTempKeys) ?? (cpu: [], gpu: [])
let report = IOReportSampler()
let displayFps = DisplayFPS()

// Fan and total-system-power keys, present only on some models (the M1 Air has
// no fan at all). Probed once; absent keys simply never appear in the output.
let fanKeys: [String] = {
    guard let smc = smc, let n = smc.readNumber(key: "FNum"), n > 0 else { return [] }
    return (0..<Int(n)).map { "F\($0)Ac" }
}()
let sysPowerKey: String? = {
    guard let smc = smc else { return nil }
    return ["PSTR", "PHPS", "PDTR"].first { (smc.readNumber(key: $0) ?? 0) > 0.1 }
}()

FileHandle.standardError.write(
    ("manta-sensors: \(tempKeys.cpu.count) cpu / \(tempKeys.gpu.count) gpu temp keys, "
     + "ioreport=\(report != nil ? "yes" : "no"), fans=\(fanKeys.count), "
     + "syspower=\(sysPowerKey ?? "none"), fps=\(displayFps != nil ? "yes" : "no")\n").data(using: .utf8)!)

func r1(_ v: Double?) -> Double? { v.map { ($0 * 10).rounded() / 10 } }

// Sleep FIRST. IOReport power and DVFS clocks are deltas against the previous
// sample, so on the very first pass there is nothing to difference and those
// five fields were simply absent from line 1 — every consumer's opening reading
// arrived with no CPU power, no GPU power and no clocks at all.
while true {
    Thread.sleep(forTimeInterval: 1.0)
    var out: [String: Any] = [:]
    if let smc = smc {
        if let t = maxTemp(smc, tempKeys.cpu) { out["cpuTemp"] = r1(t)! }
        if let t = maxTemp(smc, tempKeys.gpu) { out["gpuTemp"] = r1(t)! }
        var rpms: [Double] = []
        for k in fanKeys { if let v = smc.readNumber(key: k), v >= 0 { rpms.append(v.rounded()) } }
        if !rpms.isEmpty { out["fanRpm"] = rpms }
        if let k = sysPowerKey, let v = smc.readNumber(key: k), v > 0 { out["sysPower"] = r1(v)! }
    }
    let g = gpuStats()
    if let u = g.load { out["gpuLoad"] = r1(u)! }
    if let m = g.memBytes { out["vramUsed"] = r1(m / 1_073_741_824)! }
    if let rep = report?.sample() {
        if let v = r1(rep.cpuPower) { out["cpuPower"] = v }
        if let v = r1(rep.gpuPower) { out["gpuPower"] = v }
        if let v = rep.eClock { out["ecpuClock"] = v.rounded() }
        if let v = rep.pClock { out["pcpuClock"] = v.rounded() }
        if let v = rep.gClock { out["gpuClock"] = v.rounded() }
    }
    if let f = displayFps?.sample() { out["displayFps"] = (f * 10).rounded() / 10 }
    if let fg = foregroundApp() { out["fgApp"] = fg.name; out["fgFull"] = fg.fullscreen }
    if let c = memCachedGB() { out["memCached"] = r1(c)! }
    for (k, v) in batteryInfo() { out[k] = v }
    if let data = try? JSONSerialization.data(withJSONObject: out),
       let line = String(data: data, encoding: .utf8) {
        print(line)
    }
}
