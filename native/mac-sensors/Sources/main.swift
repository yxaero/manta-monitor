// manta-sensors — tiny privileged-API helper for Manta Monitor on macOS.
// Prints one NDJSON line per second: {"cpuTemp":58.2,"gpuTemp":54.1,"gpuLoad":13}
// Missing values are omitted — the app renders them as "—", never 0.
//
// Sources (no root required for any of them):
//   - temperatures: AppleSMC user client, key enumeration (works across
//     Intel and Apple Silicon without per-chip key tables)
//   - GPU utilization: IORegistry IOAccelerator "PerformanceStatistics"
//
// CPU/GPU power and core clocks are intentionally absent in v0 — the only
// no-root path on Apple Silicon is the private IOReport framework; wire it
// later if the "—" bothers anyone. UNTESTED-ON-HARDWARE: written on Windows,
// expects one debugging pass on a real Mac.

import Foundation
import IOKit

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
        case "ui8 ": return b.count >= 1 ? Double(b[0]) : nil
        case "ui16": return b.count >= 2 ? Double(UInt16(b[0]) << 8 | UInt16(b[1])) : nil
        default: return nil
        }
    }
}

// ── temperature discovery ────────────────────────────────────────────────────
// Enumerate every SMC key once, keep the plausible temperature keys, then poll
// only those. CPU: "TC.."/"Tp.."/"Te.."/"Tf.." · GPU: "TG.."/"Tg..".
// Chip-agnostic: no per-generation key tables to maintain.

func discoverTempKeys(_ smc: SMC) -> (cpu: [String], gpu: [String]) {
    var cpu: [String] = [], gpu: [String] = []
    let n = smc.keyCount()
    for i in 0..<n {
        guard let k = smc.keyAt(index: i) else { continue }
        let isCpu = k.hasPrefix("TC") || k.hasPrefix("Tp") || k.hasPrefix("Te") || k.hasPrefix("Tf")
        let isGpu = k.hasPrefix("TG") || k.hasPrefix("Tg")
        guard isCpu || isGpu else { continue }
        guard let v = smc.readNumber(key: k), v > 5, v < 120 else { continue }
        if isCpu { cpu.append(k) } else { gpu.append(k) }
    }
    return (cpu, gpu)
}

func maxTemp(_ smc: SMC, _ keys: [String]) -> Double? {
    let vals = keys.compactMap { smc.readNumber(key: $0) }.filter { $0 > 5 && $0 < 120 }
    return vals.max()
}

// ── GPU utilization via IOAccelerator (public IORegistry) ────────────────────

func gpuUtilization() -> Double? {
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == kIOReturnSuccess else { return nil }
    defer { IOObjectRelease(iter) }
    var best: Double? = nil
    var entry = IOIteratorNext(iter)
    while entry != 0 {
        defer { IOObjectRelease(entry); entry = IOIteratorNext(iter) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == kIOReturnSuccess,
              let dict = props?.takeRetainedValue() as? [String: Any],
              let stats = dict["PerformanceStatistics"] as? [String: Any] else { continue }
        for key in ["Device Utilization %", "GPU Activity(%)"] {
            if let v = stats[key] as? NSNumber {
                best = max(best ?? 0, v.doubleValue)
            }
        }
    }
    return best
}

// ── main loop ────────────────────────────────────────────────────────────────

setbuf(stdout, nil)   // line-latency output through pipes

let smc = SMC()
let tempKeys = smc.map(discoverTempKeys) ?? (cpu: [], gpu: [])
FileHandle.standardError.write("manta-sensors: \(tempKeys.cpu.count) cpu / \(tempKeys.gpu.count) gpu temp keys\n".data(using: .utf8)!)

while true {
    var out: [String: Any] = [:]
    if let smc = smc {
        if let t = maxTemp(smc, tempKeys.cpu) { out["cpuTemp"] = (t * 10).rounded() / 10 }
        if let t = maxTemp(smc, tempKeys.gpu) { out["gpuTemp"] = (t * 10).rounded() / 10 }
    }
    if let u = gpuUtilization() { out["gpuLoad"] = (u * 10).rounded() / 10 }
    if let data = try? JSONSerialization.data(withJSONObject: out),
       let line = String(data: data, encoding: .utf8) {
        print(line)
    }
    Thread.sleep(forTimeInterval: 1.0)
}
