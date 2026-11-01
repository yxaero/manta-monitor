// manta-sensors — tiny privileged-API helper for Manta Monitor on macOS.
// Prints one NDJSON line per second, e.g.
//   {"cpuTemp":46.6,"cpuPower":1.1,"pcpuClock":3118,"gpuLoad":12,"gpuPower":9.8,
//    "gpus":[{"model":"Apple M1","vendor":"apple","integrated":true,"load":12,"power":9.8,"clock":1278}]}
// Missing values are omitted — the app renders them as "—", never 0.
//
// What the pad's frame is made from goes out as read, not rounded: cpuTemp,
// displayFps, and each GPU's load, temp, vramUsed and vramTotal (and the flat
// gpu* copies of them). The host rounds what it shows and sends bytes from
// the readings (protocol/sysmon-v1.md section 3, rule 6); rounding here first
// moved a byte by one at every .x5 and put a discrete card's VRAM% in 0.1 GB
// steps. The Electron build's reader rounds for itself.
//
// Sources (no root required for any of them):
//   - temperatures: AppleSMC user client, key enumeration (works across
//     Intel and Apple Silicon without per-chip key tables)
//   - one entry per GPU: IOAccelerator "PerformanceStatistics", named from
//     the accelerator or the IOPCIDevice it hangs from
//   - power and DVFS clocks: IOReport (private, resolved at runtime)
//   - fan RPM and total system power: AppleSMC
//
// `manta-sensors --selftest-gpus` runs the GPU list rules against synthetic
// Intel-Mac and Apple Silicon registry dictionaries and exits.
//
// Verified on an M1 MacBook Pro: CPU 1.05 W idle / 14.87 W loaded, GPU
// 0.02 W / 9.83 W, P-core 3204 MHz and GPU 1278 MHz at their published peaks.

import Foundation
import IOKit
import CoreGraphics

/// A line to stderr, dropped when it cannot be written. FileHandle's
/// write(_:) raises an Objective-C exception on a failed write: run alone
/// with stderr closed (`2>&-`), the helper aborted at startup on its first
/// diagnostic line. (The host gives it /dev/null as stderr.)
func writeStderr(_ text: String) {
    try? FileHandle.standardError.write(contentsOf: Data(text.utf8))
}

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

// ── GPUs: one entry per IOAccelerator, in IORegistry order ──────────────────
// AGXAccelerator on Apple Silicon is a subclass of IOAccelerator, so the same
// match works on both architectures (verified on M1).
//
// Each accelerator is its own entry. This used to fold every accelerator into
// one max(), which is harmless on Apple Silicon (there is exactly one) but on a
// dual-GPU Intel MacBook Pro paired the busier card's load with the other
// card's memory. The order is the matching iterator's, i.e. IORegistry order:
// protocol/gpus.md makes that macOS's "system order", so entry 0 is what "the
// first GPU" — the one sent to the pad by default — means on a Mac.
//
// On an Intel Mac the accelerator carries no name. model, vendor-id and the
// VRAM size live on the IOPCIDevice it hangs from, and "model" there is a
// NUL-terminated byte string (CFData), not a CFString. None of that changes
// once the driver has published it, so it is kept per accelerator; only
// PerformanceStatistics is re-read every second — and by key, rather than
// copying the accelerator's whole property table (SurfaceList, scheduler
// state) each time as before. "Once published" matters: a hot-plugged eGPU's
// accelerator can be matched before its framebuffer driver has named the PCI
// device, and keeping that first read would leave the card "AMD GPU#0" with no
// VRAM size until it was re-plugged — so the id a saved choice names never
// appears. An identity is only kept once gpuIdentityComplete says so.

/// A registry string that may be a CFString or NUL-terminated bytes.
func registryString(_ v: Any?) -> String? {
    var s: String? = v as? String
    if s == nil, let d = v as? Data { s = String(decoding: d.prefix { $0 != 0 }, as: UTF8.self) }
    guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
    return t
}

/// A registry integer that may be a CFNumber or little-endian bytes — PCI
/// "vendor-id" is <02 10 00 00> for AMD; the M1's AGX accelerator carries the
/// same shape, <6b 10 00 00> (Apple).
func registryInt(_ v: Any?) -> UInt64? {
    if let n = v as? NSNumber { return n.uint64Value }
    guard let d = v as? Data, !d.isEmpty, d.count <= 8 else { return nil }
    var r: UInt64 = 0
    for (i, b) in d.enumerated() { r |= UInt64(b) << (8 * UInt64(i)) }
    return r
}

func gpuVendor(id: UInt64?, model: String?) -> String {
    switch (id ?? 0) & 0xffff {
    case 0x106b: return "apple"
    case 0x8086: return "intel"
    case 0x1002, 0x1022: return "amd"
    case 0x10de: return "nvidia"
    default: break
    }
    let m = (model ?? "").lowercased()
    if m.hasPrefix("apple") { return "apple" }
    if m.contains("intel") { return "intel" }
    if m.contains("amd") || m.contains("radeon") { return "amd" }
    if m.contains("nvidia") || m.contains("geforce") || m.contains("quadro") { return "nvidia" }
    return "other"
}

/// One GPU entry from its accelerator's identity properties, its PCI device's
/// (nil on Apple Silicon, where the GPU is not a PCI function) and the
/// accelerator's PerformanceStatistics. Pure, so --selftest-gpus can feed it
/// Intel-Mac shaped dictionaries on a Mac that has none. Missing values are
/// omitted, as everywhere in this helper.
func gpuEntry(accel: [String: Any], pci: [String: Any]?, stats: [String: Any]?) -> [String: Any] {
    func prop(_ k: String) -> Any? { accel[k] ?? pci?[k] }
    let model = registryString(accel["model"]) ?? registryString(pci?["model"])
    let vendor = gpuVendor(id: registryInt(prop("vendor-id")), model: model)
    // Apple Silicon and Intel graphics share system memory. Everything else
    // that can appear here — AMD or NVIDIA, built in or an eGPU — has its own.
    let integrated = vendor == "apple" || vendor == "intel"
    let label = ["apple": "Apple ", "intel": "Intel ", "amd": "AMD ", "nvidia": "NVIDIA "][vendor] ?? ""
    var e: [String: Any] = ["model": model ?? label + "GPU", "vendor": vendor, "integrated": integrated]

    let st = stats ?? [:]
    func num(_ k: String) -> Double? { (st[k] as? NSNumber)?.doubleValue }
    let gb = 1_073_741_824.0
    // Two names for the same figure, by driver generation; both are this card.
    // load, vramUsed, vramTotal and temp feed the pad: as read (see the top).
    if let l = ["Device Utilization %", "GPU Activity(%)"].compactMap(num).max() { e["load"] = l }
    if integrated {
        // Shared memory: what the GPU holds resident is the figure, and there
        // is no total to set it against — a share of system RAM is not VRAM.
        if let m = num("In use system memory") { e["vramUsed"] = m / gb }
    } else {
        // Not "In use system memory" here: on a discrete card that is the GART
        // pool in system RAM, and dividing it by the card's VRAM is nonsense.
        if let u = num("vramUsedBytes") { e["vramUsed"] = u / gb }
        var total = registryInt(prop("VRAM,totalMB")).map { Double($0) / 1024 }
            ?? registryInt(prop("VRAM,totalsize")).map { Double($0) / gb }
        if total == nil, let u = num("vramUsedBytes"), let f = num("vramFreeBytes") { total = (u + f) / gb }
        if let t = total, t > 0 { e["vramTotal"] = t }
    }
    // A discrete card's own driver (AMD's, at least) reports these per card.
    // They are the only per-card temperature and power an Intel Mac has: the
    // SMC's GPU sensors are the machine's, see finishGPUList.
    if let t = num("Temperature(C)"), t > 5, t < 130 { e["temp"] = t }
    if let p = num("Total Power(W)"), p >= 0, p < 1000 { e["power"] = r1(p)! }
    if let c = num("Core Clock(MHz)"), c > 0 { e["clock"] = c.rounded() }
    return e
}

/// Whether an identity read is final, i.e. safe to keep for the accelerator's
/// lifetime: it names the card and, for a card with its own memory, sizes it.
/// A card whose driver never publishes one of those is simply re-read every
/// poll — a handful of property reads, for that one card.
func gpuIdentityComplete(accel: [String: Any], pci: [String: Any]?) -> Bool {
    guard (registryString(accel["model"]) ?? registryString(pci?["model"])) != nil else { return false }
    let e = gpuEntry(accel: accel, pci: pci, stats: nil)
    return e["integrated"] as? Bool == true || e["vramTotal"] != nil
}

/// The SMC's GPU temperature and IOReport's GPU energy and DVFS clock each
/// describe the machine, not a card. With one GPU that is the same thing, and
/// it is how the M1 gets its GPU power and clock. With two — a dual-GPU Intel
/// MacBook Pro, a Mac Pro, an eGPU — nothing says which card the figure
/// belongs to, so it goes on neither: "—" is honest, a guess is not. A card
/// whose own driver reported a value keeps it.
///
/// Apple Silicon always has exactly one GPU. Should its accelerator ever fail
/// to match, it is synthesized here so those readings still have a home.
func finishGPUList(_ list: [[String: Any]], arm: Bool, chip: String,
                   temp: Double?, power: Double?, clockMHz: Double?) -> [[String: Any]] {
    var gpus = list
    if arm && gpus.isEmpty { gpus = [["model": chip, "vendor": "apple", "integrated": true]] }
    guard gpus.count == 1 else { return gpus }
    if gpus[0]["temp"] == nil, let v = temp { gpus[0]["temp"] = v }      // as read: feeds the pad
    if gpus[0]["power"] == nil, let v = power { gpus[0]["power"] = r1(v)! }
    if gpus[0]["clock"] == nil, let v = clockMHz { gpus[0]["clock"] = v.rounded() }
    return gpus
}

final class GPUReader {
    private static let identityKeys = ["model", "vendor-id", "VRAM,totalMB", "VRAM,totalsize"]
    /// Complete identity properties per accelerator, by registry entry ID.
    private var known: [UInt64: (accel: [String: Any], pci: [String: Any]?)] = [:]

    private static func read(_ e: io_registry_entry_t, _ keys: [String]) -> [String: Any] {
        var d: [String: Any] = [:]
        for k in keys {
            if let v = IORegistryEntryCreateCFProperty(e, k as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() { d[k] = v }
        }
        return d
    }

    /// The IOPCIDevice's identity properties for an accelerator, if it hangs
    /// from one. It is the direct provider on Intel Macs; a few levels are
    /// walked in case a driver interposes a nub. Apple Silicon finds none.
    private static func pciProps(_ e: io_registry_entry_t) -> [String: Any]? {
        var cur = e
        IOObjectRetain(cur)
        defer { IOObjectRelease(cur) }
        for _ in 0..<4 {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
            IOObjectRelease(cur)
            cur = parent
            if IOObjectConformsTo(cur, "IOPCIDevice") != 0 { return read(cur, identityKeys) }
        }
        return nil
    }

    func sample() -> [[String: Any]] {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == kIOReturnSuccess else { return [] }
        defer { IOObjectRelease(iter) }
        var out: [[String: Any]] = []
        var seen = Set<UInt64>()
        var entry = IOIteratorNext(iter)
        while entry != 0 {
            defer { IOObjectRelease(entry); entry = IOIteratorNext(iter) }
            // Without an entry ID there is no key that is this card's alone —
            // 0 would hand every such accelerator one shared identity — so it
            // is read fresh each poll instead.
            var rid: UInt64 = 0
            let keyed = IORegistryEntryGetRegistryEntryID(entry, &rid) == KERN_SUCCESS
            if keyed { seen.insert(rid) }
            let id: (accel: [String: Any], pci: [String: Any]?)
            if keyed, let k = known[rid] { id = k } else {
                id = (GPUReader.read(entry, GPUReader.identityKeys), GPUReader.pciProps(entry))
                if keyed && gpuIdentityComplete(accel: id.accel, pci: id.pci) { known[rid] = id }
            }
            let stats = IORegistryEntryCreateCFProperty(entry, "PerformanceStatistics" as CFString,
                                                        kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any]
            out.append(gpuEntry(accel: id.accel, pci: id.pci, stats: stats))
        }
        // an unplugged eGPU must not keep its identity cached forever
        known = known.filter { seen.contains($0.key) }
        return out
    }
}

/// --selftest-gpus: the rules above on registry dictionaries shaped like the
/// Macs this M1 cannot stand in for. PASS/FAIL per case; exit status is the
/// verdict.
func gpuSelfTest() -> Bool {
    var pass = 0, fail = 0
    func check(_ name: String, _ ok: Bool) {
        if ok { pass += 1; print("  PASS \(name)") } else { fail += 1; print("  FAIL \(name)") }
    }
    func bytes(_ s: String) -> Data { Data(s.utf8) + Data([0]) }
    func le(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    func d(_ e: [String: Any], _ k: String) -> Double? { e[k] as? Double }
    let gib = 1_073_741_824.0

    // Apple Silicon, as ioreg shows the M1's AGXAcceleratorG13G
    let m1 = gpuEntry(accel: ["model": "Apple M1", "vendor-id": le(0x106b)], pci: nil,
                      stats: ["Device Utilization %": 12, "Renderer Utilization %": 11,
                              "In use system memory": 30179328])
    check("M1: name, vendor apple, integrated",
          m1["model"] as? String == "Apple M1" && m1["vendor"] as? String == "apple" && m1["integrated"] as? Bool == true)
    check("M1: load, shared memory used (as read, 28.8 MiB), no VRAM total",
          d(m1, "load") == 12 && d(m1, "vramUsed") == 30179328 / gib && m1["vramTotal"] == nil)
    let m1f = finishGPUList([m1], arm: true, chip: "Apple M1", temp: nil, power: 9.83, clockMHz: 1278.4)
    check("M1: IOReport power and clock land on the one GPU",
          m1f.count == 1 && d(m1f[0], "power") == 9.8 && d(m1f[0], "clock") == 1278 && m1f[0]["temp"] == nil)
    let synth = finishGPUList([], arm: true, chip: "Apple M1 Pro", temp: nil, power: 1.2, clockMHz: nil)
    check("Apple Silicon with no accelerator match still has exactly one GPU",
          synth.count == 1 && synth[0]["model"] as? String == "Apple M1 Pro" && d(synth[0], "power") == 1.2)
    check("Intel Mac with no accelerator match has no GPU",
          finishGPUList([], arm: false, chip: "Intel(R) Core(TM) i9", temp: 60, power: nil, clockMHz: nil).isEmpty)

    // Dual-GPU Intel MacBook Pro: names and vendor live on the IOPCIDevice, as bytes
    let igpu = gpuEntry(accel: [:], pci: ["model": bytes("Intel UHD Graphics 630"), "vendor-id": le(0x8086),
                                          "VRAM,totalMB": 1536],
                        stats: ["Device Utilization %": 5, "In use system memory": 512 * 1_048_576])
    let amd = gpuEntry(accel: [:], pci: ["model": bytes("AMD Radeon Pro 5500M"), "vendor-id": le(0x1002),
                                         "VRAM,totalMB": 4096],
                       stats: ["Device Utilization %": 40, "GPU Activity(%)": 38,
                               "vramUsedBytes": gib, "vramFreeBytes": 3 * gib, "In use system memory": 2 * gib,
                               "Temperature(C)": 61, "Total Power(W)": 22, "Core Clock(MHz)": 1300])
    check("Intel IGPU: name from PCI bytes, vendor intel, integrated, no VRAM total",
          igpu["model"] as? String == "Intel UHD Graphics 630" && igpu["vendor"] as? String == "intel"
            && igpu["integrated"] as? Bool == true && igpu["vramTotal"] == nil && d(igpu, "vramUsed") == 0.5)
    check("AMD dGPU: name, vendor amd, discrete, VRAM 1.0 of 4.0 GB (not the GART pool)",
          amd["model"] as? String == "AMD Radeon Pro 5500M" && amd["vendor"] as? String == "amd"
            && amd["integrated"] as? Bool == false && d(amd, "vramUsed") == 1 && d(amd, "vramTotal") == 4)
    check("AMD dGPU: its own load, temperature, power and clock",
          d(amd, "load") == 40 && d(amd, "temp") == 61 && d(amd, "power") == 22 && d(amd, "clock") == 1300)
    let dual = finishGPUList([igpu, amd], arm: false, chip: "", temp: 70, power: 15, clockMHz: 900)
    check("two GPUs: the SMC's machine-wide GPU temperature goes on neither card",
          dual.count == 2 && dual[0]["temp"] == nil && dual[0]["power"] == nil && dual[0]["clock"] == nil
            && d(dual[1], "temp") == 61 && d(dual[1], "power") == 22)
    let single = finishGPUList([igpu], arm: false, chip: "", temp: 55.04, power: nil, clockMHz: nil)
    check("one Intel GPU: the SMC GPU temperature is its, as read", d(single[0], "temp") == 55.04)

    // What the pad's frame is made from goes out as read; the host rounds
    // what it shows (protocol/sysmon-v1.md section 3, rule 6). Power is
    // display-only and still rounded here.
    let asRead = gpuEntry(accel: [:], pci: ["model": bytes("AMD Radeon Pro W5700X"), "vendor-id": le(0x1002),
                                            "VRAM,totalMB": 8192],
                          stats: ["Device Utilization %": 63.46, "vramUsedBytes": 960 * 1_048_576,
                                  "Temperature(C)": 44.46, "Total Power(W)": 88.04])
    check("pad inputs not rounded: load 63.46, VRAM 0.9375 of 8 GB, temp 44.46 (power 88.0)",
          d(asRead, "load") == 63.46 && d(asRead, "vramUsed") == 0.9375 && d(asRead, "vramTotal") == 8
            && d(asRead, "temp") == 44.46 && d(asRead, "power") == 88)

    // Two identical cards (Mac Pro): two entries, same name; the host numbers them
    let w = ["model": bytes("AMD Radeon Pro W5700X"), "vendor-id": le(0x1002)] as [String: Any]
    let pair = [gpuEntry(accel: [:], pci: w, stats: ["vramUsedBytes": 2 * gib, "vramFreeBytes": 14 * gib]),
                gpuEntry(accel: [:], pci: w, stats: nil)]
    check("identical cards: both listed under the same name",
          pair.map { $0["model"] as? String ?? "" } == ["AMD Radeon Pro W5700X", "AMD Radeon Pro W5700X"])
    check("VRAM total from used + free when the PCI device has no size",
          d(pair[0], "vramTotal") == 16 && pair[1]["vramTotal"] == nil && pair[1]["load"] == nil)

    // Nothing to go on
    let bare = gpuEntry(accel: [:], pci: nil, stats: nil)
    check("no name, no vendor id: 'GPU', vendor other, no readings",
          bare["model"] as? String == "GPU" && bare["vendor"] as? String == "other" && bare["load"] == nil)
    let nameless = gpuEntry(accel: [:], pci: ["vendor-id": le(0x10de)], stats: nil)
    check("no name but a vendor id: 'NVIDIA GPU'", nameless["model"] as? String == "NVIDIA GPU")
    check("a driver reporting 0 C has no temperature",
          gpuEntry(accel: [:], pci: nil, stats: ["Temperature(C)": 0])["temp"] == nil)

    // Which identity reads are kept: a hot-plugged eGPU read before its driver
    // has named it must be read again, not remembered as "AMD GPU"
    check("identity kept: M1 accelerator, named Intel IGPU, named and sized AMD card",
          gpuIdentityComplete(accel: ["model": "Apple M1", "vendor-id": le(0x106b)], pci: nil)
            && gpuIdentityComplete(accel: [:], pci: ["model": bytes("Intel UHD Graphics 630"), "vendor-id": le(0x8086)])
            && gpuIdentityComplete(accel: [:], pci: ["model": bytes("AMD Radeon RX 6800 XT"),
                                                     "vendor-id": le(0x1002), "VRAM,totalMB": 16384]))
    check("identity re-read: no name yet, a NUL-only name, a discrete card not yet sized",
          !gpuIdentityComplete(accel: [:], pci: ["vendor-id": le(0x1002)])
            && !gpuIdentityComplete(accel: [:], pci: nil)
            && !gpuIdentityComplete(accel: [:], pci: ["model": Data([0]), "vendor-id": le(0x1002)])
            && !gpuIdentityComplete(accel: [:], pci: ["model": bytes("AMD Radeon RX 6800 XT"), "vendor-id": le(0x1002)]))

    print(fail == 0 ? "\ngpu selftest passed: \(pass)/\(pass)" : "\ngpu selftest FAILED: \(fail) of \(pass + fail)")
    return fail == 0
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
        writeStderr("manta-sensors: ioreport channels=\(nch)\(scoped == nil ? " (unscoped)" : "")\n")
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

if CommandLine.arguments.contains("--selftest-gpus") { exit(gpuSelfTest() ? 0 : 1) }

// Leave with whoever started us. A healthy helper dies of SIGPIPE on its next
// line once the host's end of the pipe is gone, but one stuck in an IOKit or
// SMC call never writes that line and ran on as an orphan until logout. The
// native host stops it at a normal quit (Helper.stop); this covers a host
// that crashed, was force-quit or killed. The watch runs on a dispatch
// thread, so a stuck main loop does not hold it up, and it calls _exit, not
// exit: no atexit handler or stdio lock that loop may hold can stall it.
let parentPid = getppid()
let parentWatch = DispatchSource.makeProcessSource(identifier: parentPid, eventMask: .exit, queue: .global())
parentWatch.setEventHandler { _exit(0) }
parentWatch.resume()
if getppid() != parentPid { _exit(0) }   // the parent was gone before the watch was armed

let smc = SMC()
let tempKeys = smc.map(discoverTempKeys) ?? (cpu: [], gpu: [])
let report = IOReportSampler()
let displayFps = DisplayFPS()
let gpuReader = GPUReader()
// Names the synthesized Apple Silicon GPU, should the accelerator not match.
let chipName: String = {
    var size = 0
    guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else { return "Apple GPU" }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0) == 0 else { return "Apple GPU" }
    return String(cString: buf)
}()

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

writeStderr("manta-sensors: \(tempKeys.cpu.count) cpu / \(tempKeys.gpu.count) gpu temp keys, "
            + "ioreport=\(report != nil ? "yes" : "no"), fans=\(fanKeys.count), "
            + "syspower=\(sysPowerKey ?? "none"), fps=\(displayFps != nil ? "yes" : "no")\n")

func r1(_ v: Double?) -> Double? { v.map { ($0 * 10).rounded() / 10 } }

// Sleep FIRST. IOReport power and DVFS clocks are deltas against the previous
// sample, so on the very first pass there is nothing to difference and those
// five fields were simply absent from line 1 — every consumer's opening reading
// arrived with no CPU power, no GPU power and no clocks at all.
//
// Each pass runs in its own autorelease pool. This loop is the main thread
// with no run loop, so nothing ever drained the Foundation/CF objects a sample
// autoreleases (IOKit property dictionaries, the window list, the JSON data):
// the helper grew by about 4 KB a sample, some 300 MB a day, for as long as
// the app ran.
while true {
    Thread.sleep(forTimeInterval: 1.0)
    autoreleasepool {
        var out: [String: Any] = [:]
        var smcGpuTemp: Double? = nil
        if let smc = smc {
            // cpuTemp and displayFps feed the pad: as read (see the top)
            if let t = maxTemp(smc, tempKeys.cpu) { out["cpuTemp"] = t }
            smcGpuTemp = maxTemp(smc, tempKeys.gpu)
            var rpms: [Double] = []
            for k in fanKeys { if let v = smc.readNumber(key: k), v >= 0 { rpms.append(v.rounded()) } }
            if !rpms.isEmpty { out["fanRpm"] = rpms }
            if let k = sysPowerKey, let v = smc.readNumber(key: k), v > 0 { out["sysPower"] = r1(v)! }
        }
        let rep = report?.sample()
        if let rep {
            if let v = r1(rep.cpuPower) { out["cpuPower"] = v }
            if let v = rep.eClock { out["ecpuClock"] = v.rounded() }
            if let v = rep.pClock { out["pcpuClock"] = v.rounded() }
        }
        let gpus = finishGPUList(gpuReader.sample(), arm: ARM, chip: chipName,
                                 temp: smcGpuTemp, power: rep?.gpuPower, clockMHz: rep?.gClock)
        out["gpus"] = gpus
        // The flat gpu* keys stay for src/sensors/mac.js, the Electron build's
        // reader, which knows one GPU. They are gpus[0] — the first GPU, the same
        // default the native host sends — rather than the old max across cards.
        if let g = gpus.first {
            for (flat, key) in [("gpuLoad", "load"), ("gpuTemp", "temp"), ("gpuPower", "power"),
                                ("gpuClock", "clock"), ("vramUsed", "vramUsed")] {
                if let v = g[key] { out[flat] = v }
            }
        }
        if let f = displayFps?.sample() { out["displayFps"] = f }
        if let fg = foregroundApp() { out["fgApp"] = fg.name; out["fgFull"] = fg.fullscreen }
        if let c = memCachedGB() { out["memCached"] = r1(c)! }
        for (k, v) in batteryInfo() { out[k] = v }
        if let data = try? JSONSerialization.data(withJSONObject: out),
           let line = String(data: data, encoding: .utf8) {
            print(line)
        }
    }
}
