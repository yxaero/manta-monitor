import Foundation
import Darwin
import IOKit

// Everything src/sensors/mac.js got from `systeminformation`, done directly
// against Mach and POSIX. The privileged half — temperatures, power, clocks,
// the per-GPU list, fan, battery, display FPS — still comes from the
// manta-sensors helper, which is already validated on hardware.

private func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
    return String(cString: buf)
}

private func sysctlInt(_ name: String) -> Int64? {
    var v: Int64 = 0
    var size = MemoryLayout<Int64>.size
    if sysctlbyname(name, &v, &size, nil, 0) == 0 { return v }
    var v32: Int32 = 0
    size = MemoryLayout<Int32>.size
    if sysctlbyname(name, &v32, &size, nil, 0) == 0 { return Int64(v32) }
    return nil
}

func r1(_ v: Double?) -> Any { v.map { ($0 * 10).rounded() / 10 } ?? NSNull() }
func r4(_ v: Double?) -> Any { v.map { ($0 * 1e4).rounded() / 1e4 } ?? NSNull() }
/// The helper reports clocks in MHz; the panel shows GHz to one place.
func ghz(_ mhz: Double?) -> Any { mhz.map { (($0 / 100).rounded()) / 10 } ?? NSNull() }

final class Sensors {
    private var prevCPU: [UInt32] = []
    private var prevNet: (rx: UInt64, tx: UInt64, at: Date)?
    private var prevDisk: [String: (rd: UInt64, wr: UInt64, at: Date)] = [:]
    private var lastDiskScan = Date.distantPast
    private var helper: Helper
    private let startedAt = Date()

    let hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    let cpuName: String
    let threadCount: Int
    let memTotal: Double
    let memLine: String
    private let arm: Bool
    private var diskCaps: [DiskInfo]

    /// The mantaGpu setting, normalised (GPUs.normalizeChoice). Resolved
    /// against the list on every poll, so a change applies on the next one.
    var gpuChoice: Any = NSNull()
    /// The last GPU list the helper reported, identity only — see GPUs.rawList.
    private var lastGpus: [[String: Any]] = []

    /// The readings the last snapshot() was rounded from, for the GPU it
    /// sends: what MantaLink encodes (protocol/sysmon-v1.md section 3, rule 6).
    /// The snapshot is rounded for the panel, loads and temperatures to 0.1
    /// and GB to 0.1; encoding that moved a byte by one at every .x5 (a CPU
    /// load of 63.46, shown as 63.5, went out as 64) and sent an 8 GB Mac's
    /// RAM one point off about half the time. Set by the same call as the
    /// snapshot, so the two are always one sample. Windows keeps the same
    /// thing as HardwareMonitor.LastTelemetry, Linux as sysmon.wire_frame.
    private var readings = Readings([:])

    /// What MantaLink.update takes: one sample's readings, in the snapshot's
    /// shape (Sensors.wire). Only this file can make one, so code elsewhere
    /// that handed the link the rounded snapshot would not compile; how this
    /// file makes them is what --selftest-sysmon checks.
    struct Readings {
        let values: [String: Any]
        fileprivate init(_ values: [String: Any]) { self.values = values }
    }

    /// Readings put in place of the hardware for --selftest-sysmon: the CPU
    /// tick counters, the used RAM from the VM statistics, and the helper's
    /// line. Everything after them - rounding for the panel, picking the GPU,
    /// handing the link its readings - is this class's own code, so the
    /// selftest checks the frame the app would send, not a copy of the path
    /// that builds it. nil in the app.
    struct Fixed {
        var cpuLoad: Double?
        var memUsed: Double?
        var helper: [String: Any]
    }
    var fixed: Fixed?

    struct DiskInfo {
        let name: String
        let sizeGB: Double
        let isInternal: Bool
    }

    init(helperPath: String?) {
        cpuName = sysctlString("machdep.cpu.brand_string") ?? "Apple Silicon"
        threadCount = Int(sysctlInt("hw.logicalcpu") ?? 0)
        let bytes = Double(sysctlInt("hw.memsize") ?? 0)
        memTotal = bytes / 1_073_741_824
        arm = (sysctlInt("hw.optional.arm64") ?? 0) == 1
        memLine = "\(Int(memTotal.rounded())) GB\(arm ? " UNIFIED" : "")"
        diskCaps = Sensors.physicalDisks()
        helper = Helper(path: helperPath)
        helper.start()
    }

    /// For --selftest-sysmon: `fixed` from the first sample on, `memTotal` GB
    /// of RAM, no helper process and no drives.
    init(fixed: Fixed, memTotal: Double) {
        self.fixed = fixed
        cpuName = ""
        threadCount = 0
        self.memTotal = memTotal
        arm = false
        memLine = ""
        diskCaps = []
        lastDiskScan = .distantFuture
        helper = Helper(path: nil)
    }

    /// At quit: ends the helper (Helper.stop).
    func stop() { helper.stop() }

    // ── CPU ──────────────────────────────────────────────────────────────────
    private func cpuTicks() -> [UInt32] {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                  &count, &info, &infoCount) == KERN_SUCCESS,
              let arr = info else { return [] }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: arr), vm_size_t(infoCount) * 4) }
        return (0..<Int(infoCount)).map { UInt32(bitPattern: arr[$0]) }
    }

    private func cpuLoad() -> (total: Double?, perCore: [Int]) {
        if let fixed { return (fixed.cpuLoad, []) }
        let now = cpuTicks()
        defer { prevCPU = now }
        guard !prevCPU.isEmpty, now.count == prevCPU.count, now.count >= 4 else { return (nil, []) }
        let n = now.count / Int(CPU_STATE_MAX)
        var per: [Int] = []
        var busyAll = 0.0, totalAll = 0.0
        for c in 0..<n {
            let o = c * Int(CPU_STATE_MAX)
            var busy = 0.0, total = 0.0
            for s in 0..<Int(CPU_STATE_MAX) {
                let d = Double(now[o + s] &- prevCPU[o + s])
                total += d
                if s != Int(CPU_STATE_IDLE) { busy += d }
            }
            per.append(total > 0 ? Int((busy / total * 100).rounded()) : 0)
            busyAll += busy; totalAll += total
        }
        return (totalAll > 0 ? busyAll / totalAll * 100 : nil, per)
    }

    // ── memory ───────────────────────────────────────────────────────────────
    /// The mem section, rounded for the panel, and the used GB it was rounded
    /// from (for the pad, see `readings`).
    private func memory() -> (shown: [String: Any], used: Double?) {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        var page: vm_size_t = 0
        host_page_size(mach_host_self(), &page)
        let gb = { (pages: UInt64) in Double(pages) * Double(page) / 1_073_741_824 }
        guard kr == KERN_SUCCESS else {
            return (["total": r1(memTotal), "used": NSNull(), "cached": NSNull(),
                     "free": NSNull(), "swapUsed": NSNull(), "swapTotal": NSNull()], nil)
        }
        let active = gb(UInt64(stats.active_count))
        let wired = gb(UInt64(stats.wire_count))
        let compressed = gb(UInt64(stats.compressor_page_count))
        let cached = gb(UInt64(stats.external_page_count) + UInt64(stats.purgeable_count))
        // free_count alone is ~64 MB on a healthy Mac — macOS keeps almost
        // nothing truly free. What Activity Monitor and systeminformation both
        // call available is free + inactive + speculative + purgeable.
        let free = gb(UInt64(stats.free_count) + UInt64(stats.inactive_count)
                      + UInt64(stats.speculative_count) + UInt64(stats.purgeable_count))
        var xsw = xsw_usage()
        var xswSize = MemoryLayout<xsw_usage>.size
        let haveSwap = sysctlbyname("vm.swapusage", &xsw, &xswSize, nil, 0) == 0
        // Activity Monitor's "Memory Used": app memory + wired + compressed
        var used: Double? = active + wired + compressed
        if let fixed { used = fixed.memUsed }
        return ([
            "total": r1(memTotal),
            "used": r1(used),
            "cached": r1(cached),
            "free": r1(free),
            "swapUsed": haveSwap ? r1(Double(xsw.xsu_used) / 1_073_741_824) : NSNull(),
            "swapTotal": haveSwap ? r1(Double(xsw.xsu_total) / 1_073_741_824) : NSNull(),
        ], used)
    }

    // ── network ──────────────────────────────────────────────────────────────
    /// Byte counters via NET_RT_IFLIST2, not getifaddrs.
    ///
    /// `ifa_data`'s if_data carries **32-bit** counters: measured 2,289,871,872
    /// on en0 where the true total was 105,369,225,350. They wrap every 4 GB,
    /// and the old code treated a wrap as "counter went backwards", returned no
    /// delta, and dropped the whole interface list — so the panel's network row
    /// vanished at random. NET_RT_IFLIST2 returns if_data64, which does not wrap
    /// in any realistic uptime. It is also what netstat itself reads.
    private func interfaceBytes() -> (rx: UInt64, tx: UInt64, primary: String)? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return nil }

        var rx: UInt64 = 0, tx: UInt64 = 0
        var primary: String? = nil
        var best: UInt64 = 0
        // sockaddr_dl: len,family,index(2),type,nlen,alen,slen then sdl_data.
        let sdlDataOff = 8
        buf.withUnsafeBytes { raw in
            var off = 0
            while off + MemoryLayout<if_msghdr>.size <= len {
                let hdr = raw.baseAddress!.advanced(by: off).assumingMemoryBound(to: if_msghdr.self)
                let msglen = Int(hdr.pointee.ifm_msglen)
                if msglen <= 0 { break }               // malformed: stop, don't spin
                defer { off += msglen }
                guard hdr.pointee.ifm_type == RTM_IFINFO2,
                      off + MemoryLayout<if_msghdr2>.size + MemoryLayout<sockaddr_dl>.size <= len
                else { continue }
                let m2 = raw.baseAddress!.advanced(by: off).assumingMemoryBound(to: if_msghdr2.self)
                let sdlOff = off + MemoryLayout<if_msghdr2>.size
                let sdl = raw.baseAddress!.advanced(by: sdlOff).assumingMemoryBound(to: sockaddr_dl.self)
                let nlen = Int(sdl.pointee.sdl_nlen)
                guard nlen > 0, sdlOff + sdlDataOff + nlen <= len else { continue }
                let name = String(decoding: raw[(sdlOff + sdlDataOff)..<(sdlOff + sdlDataOff + nlen)],
                                  as: UTF8.self)
                // Loopback, VPN tunnels, AWDL/low-latency-WLAN, Thunderbolt
                // bridges and the sidecar/anpi links are not the user's network.
                let skip = ["lo", "utun", "awdl", "llw", "bridge", "gif", "stf", "anpi", "ap1"]
                guard !name.isEmpty, !skip.contains(where: { name.hasPrefix($0) }) else { continue }
                let ib = m2.pointee.ifm_data.ifi_ibytes
                let ob = m2.pointee.ifm_data.ifi_obytes
                guard ib > 0 || ob > 0 else { continue }
                rx &+= ib; tx &+= ob
                if ib > best { best = ib; primary = name }
            }
        }
        guard let p = primary else { return nil }
        return (rx, tx, p)
    }

    private func network() -> [[String: Any]] {
        guard let cur = interfaceBytes() else { return [] }
        let now = Date()
        var down = 0.0, up = 0.0
        if let prev = prevNet {
            let dt = now.timeIntervalSince(prev.at)
            if dt > 0.05 {
                // 64-bit counters, but stay wrap-safe anyway: a decrease means a
                // driver reset, which should read as zero rather than negative.
                down = cur.rx >= prev.rx ? Double(cur.rx - prev.rx) / dt / 1_048_576 : 0
                up = cur.tx >= prev.tx ? Double(cur.tx - prev.tx) / dt / 1_048_576 : 0
            }
        }
        prevNet = (cur.rx, cur.tx, now)
        // Always report the interface. Previously a missing delta returned [],
        // so the whole NETWORK section disappeared instead of showing 0.
        return [["name": cur.primary, "down": r4(down), "up": r4(up),
                 "speedMbit": NSNull(), "state": "up"]]
    }

    // ── storage ──────────────────────────────────────────────────────────────
    /// Product name and bus of the physical device behind a storage driver, or
    /// nil for anything that is not real hardware.
    private static func driverDevice(_ driver: io_service_t) -> (name: String, isInternal: Bool)? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(driver, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(parent) }
        func dict(_ key: String) -> [String: Any]? {
            IORegistryEntryCreateCFProperty(parent, key as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any]
        }
        guard let props = dict("Device Characteristics"),
              let name = props["Product Name"] as? String else { return nil }
        // Mounted DMGs present as real block devices named "Disk Image"; they
        // are not storage and were padding the drive list with phantom entries.
        guard name != "Disk Image" else { return nil }
        let loc = (dict("Protocol Characteristics")?["Physical Interconnect Location"] as? String) ?? ""
        return (name.trimmingCharacters(in: .whitespaces), loc == "Internal")
    }

    /// Whole-media size directly beneath a storage driver.
    private static func driverSize(_ driver: io_service_t) -> Double? {
        var it: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(driver, kIOServicePlane, &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        var c = IOIteratorNext(it)
        while c != 0 {
            defer { IOObjectRelease(c); c = IOIteratorNext(it) }
            guard let p = properties(c),
                  (p["Whole"] as? Bool) == true,
                  let size = (p["Size"] as? NSNumber)?.doubleValue else { continue }
            return size / 1_073_741_824
        }
        return nil
    }

    private static func properties(_ e: io_registry_entry_t) -> [String: Any]? {
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(e, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS
        else { return nil }
        return props?.takeRetainedValue() as? [String: Any]
    }

    private static func withBlockStorageDrivers(_ body: (io_service_t) -> Void) {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOBlockStorageDriver"), &iter) == KERN_SUCCESS
        else { return }
        defer { IOObjectRelease(iter) }
        var e = IOIteratorNext(iter)
        while e != 0 {
            defer { IOObjectRelease(e); e = IOIteratorNext(iter) }
            body(e)
        }
    }

    /// Internal drives first, then largest first.
    ///
    /// Sorting purely by size put a big external drive at index 0, and index 0
    /// is the row that receives the boot volume's used%, so an attached 2 TB
    /// backup disk would have been labelled with the startup disk's fullness.
    private static func physicalDisks() -> [DiskInfo] {
        var out: [DiskInfo] = []
        withBlockStorageDrivers { e in
            guard let dev = driverDevice(e), let size = driverSize(e), size > 8 else { return }
            out.append(DiskInfo(name: dev.name, sizeGB: size, isInternal: dev.isInternal))
        }
        return out.sorted {
            $0.isInternal != $1.isInternal ? $0.isInternal : $0.sizeGB > $1.sizeGB
        }.prefix(4).map { $0 }
    }

    /// Per-drive throughput, keyed by product name.
    ///
    /// The previous version summed every driver's counters and reported the
    /// total against drive 0, so copying to a USB stick showed up as activity
    /// on the internal SSD.
    private func diskThroughput() -> [String: (read: Double, write: Double)] {
        var totals: [String: (UInt64, UInt64)] = [:]
        Sensors.withBlockStorageDrivers { e in
            guard let dev = Sensors.driverDevice(e),
                  let d = Sensors.properties(e),
                  let st = d["Statistics"] as? [String: Any] else { return }
            let rd = (st["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            let wr = (st["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
            let cur = totals[dev.name] ?? (0, 0)
            totals[dev.name] = (cur.0 &+ rd, cur.1 &+ wr)
        }
        let now = Date()
        var out: [String: (read: Double, write: Double)] = [:]
        for (name, cur) in totals {
            if let p = prevDisk[name] {
                let dt = now.timeIntervalSince(p.at)
                if dt > 0.05 {
                    out[name] = (cur.0 >= p.rd ? Double(cur.0 - p.rd) / dt / 1_048_576 : 0,
                                 cur.1 >= p.wr ? Double(cur.1 - p.wr) / dt / 1_048_576 : 0)
                }
            }
            prevDisk[name] = (cur.0, cur.1, now)
        }
        // A drive that went away must not keep a stale baseline around forever.
        prevDisk = prevDisk.filter { totals[$0.key] != nil }
        return out
    }

    private func dataVolumeUsedPct() -> Double? {
        // Since Catalina "/" is the sealed read-only system volume and sits at
        // ~100% used; user data lives on /System/Volumes/Data.
        //
        // NOT statfs: on APFS its f_bfree reflects the whole shared container,
        // so blocks-bfree counts the System volume's data too and reported
        // 21.4% where df and Finder both say 14%. volumeAvailableCapacityFor-
        // ImportantUsage is the figure macOS itself considers available.
        let path = FileManager.default.fileExists(atPath: "/System/Volumes/Data")
            ? "/System/Volumes/Data" : "/"
        let url = URL(fileURLWithPath: path)
        guard let v = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey,
                                                        .volumeAvailableCapacityForImportantUsageKey]),
              let total = v.volumeTotalCapacity, total > 0,
              let avail = v.volumeAvailableCapacityForImportantUsage
        else { return nil }
        return (Double(total) - Double(avail)) / Double(total) * 100
    }

    // ── snapshot ─────────────────────────────────────────────────────────────
    /// One poll: the snapshot the panel and the menu bar show, with the
    /// readings of the same sample handed to `link`. The pad is sent those
    /// readings, not the snapshot, which is rounded for display
    /// (protocol/sysmon-v1.md section 3, rule 6). The app's only way to take a
    /// sample - AppDelegate.tick and --dump call it - and the call
    /// --selftest-sysmon checks the frame of.
    func sample(to link: MantaLink?) -> [String: Any] {
        let snap = snapshot()
        link?.update(readings)
        return snap
    }

    private func snapshot() -> [String: Any] {
        let (load, per) = cpuLoad()
        let h = fixed?.helper ?? helper.latest
        let io = diskThroughput()
        let usedPct = dataVolumeUsedPct()

        // Drives were enumerated once at launch, so a stick plugged in later
        // never appeared and one removed stayed on screen forever. Rescanning
        // walks the IORegistry, so do it on a slow cadence, not every tick.
        if Date().timeIntervalSince(lastDiskScan) > 10 {
            lastDiskScan = Date()
            diskCaps = Sensors.physicalDisks()
        }

        var disks: [[String: Any]] = []
        for (i, d) in diskCaps.enumerated() {
            let t = io[d.name]
            disks.append([
                "name": d.name.uppercased(),
                "temp": NSNull(),
                "read": r1(t?.read),
                "write": r1(t?.write),
                // used% comes from the boot volume, which lives on the first
                // internal drive — never on an external one.
                "usedPct": i == 0 && d.isInternal ? r1(usedPct) : NSNull(),
                "capGB": Int(d.sizeGB.rounded()),
                "smart": NSNull(),
            ])
        }

        // Every GPU for the panel; `gpu` is the one sent to the pad and the
        // single source for everything that knew one GPU — the menu-bar GPU
        // metric, host.gpuName, and through g.readings (the same card,
        // unrounded) the SYSMON encoder — so they cannot disagree.
        let g = GPUs.section(GPUs.rawList(helper: h, last: &lastGpus, arm: arm, chipName: cpuName),
                             choice: gpuChoice)

        var fps: Any = NSNull()
        if let v = h["displayFps"] as? Double {
            fps = ["value": r1(v), "app": h["fgApp"] ?? NSNull(),
                   "fullscreen": (h["fgFull"] as? Bool) ?? false, "source": "display"]
        }

        let mem = memory()
        readings = Readings(Sensors.wire(cpuLoad: load, cpuTemp: h["cpuTemp"] as? Double,
                                         memUsed: mem.used, memTotal: memTotal,
                                         gpu: g.readings, fps: h["displayFps"] as? Double))

        return [
            "simulated": false,
            "lhm": helper.fresh,
            "host": ["name": hostName, "uptime": Date().timeIntervalSince1970 - bootTime(),
                     // recomputed every poll: it follows the selection, and an
                     // Intel Mac's GPU names only arrive with the helper
                     "cpuName": cpuName, "gpuName": g.gpu["name"] ?? NSNull(),
                     "memLine": memLine, "threadCount": threadCount],
            "cpu": ["load": r1(load), "threads": per,
                    "temp": r1(h["cpuTemp"] as? Double), "power": r1(h["cpuPower"] as? Double),
                    "clock": ghz((h["pcpuClock"] as? Double) ?? (h["ecpuClock"] as? Double)),
                    "pClock": ghz(h["pcpuClock"] as? Double), "eClock": ghz(h["ecpuClock"] as? Double)],
            "gpus": g.gpus,
            "gpu": g.gpu,
            "gpuSel": g.sel,
            "mem": mem.shown,
            "disks": disks,
            "net": network(),
            "fps": fps,
            "fans": (h["fanRpm"] as? [Double])?.enumerated().map {
                ["name": "FAN \($0.offset)", "rpm": $0.element] } ?? [],
            "power": ["system": r1(h["sysPower"] as? Double), "cpu": r1(h["cpuPower"] as? Double),
                      "gpu": g.gpu["power"] ?? NSNull()],
            "battery": h["batteryPct"] == nil ? NSNull() : [
                "pct": r1(h["batteryPct"] as? Double), "health": r1(h["batteryHealth"] as? Double),
                "cycles": h["batteryCycles"] ?? NSNull(), "temp": r1(h["batteryTemp"] as? Double),
                "power": r1(h["batteryPower"] as? Double),
                "charging": (h["batteryCharging"] as? Bool) ?? false,
                "external": (h["batteryExternal"] as? Bool) ?? false,
                "minutes": h["batteryMinutes"] ?? NSNull(),
            ],
        ]
    }

    /// `readings` for one sample: the snapshot's shape, so that
    /// MantaLink.encodeSysmon reads it the way it reads a golden vector, but
    /// only the fields bytes 3-9 come from, each as read. `gpu` is
    /// GPUs.section's readings of the GPU sent. A value not read is null.
    static func wire(cpuLoad: Double?, cpuTemp: Double?, memUsed: Double?, memTotal: Double?,
                     gpu: [String: Any], fps: Double?) -> [String: Any] {
        func v(_ x: Double?) -> Any { x ?? NSNull() }
        return ["cpu": ["load": v(cpuLoad), "temp": v(cpuTemp)],
                "mem": ["used": v(memUsed), "total": v(memTotal)],
                "gpu": gpu,
                "fps": ["value": v(fps)]]
    }

    private func bootTime() -> TimeInterval {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        var mib = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return Date().timeIntervalSince1970 }
        return TimeInterval(tv.tv_sec)
    }
}
