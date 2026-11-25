using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.RegularExpressions;
using LibreHardwareMonitor.Hardware;

namespace MantaMonitor.Sensors
{
    /// <summary>
    /// Snapshot source, reading LibreHardwareMonitorLib in-process.
    ///
    /// Replaces the Electron build's approach of spawning the LibreHardwareMonitor
    /// GUI elevated and scraping http://127.0.0.1:8085/data.json. That path
    /// inferred hardware types from the icon filename in the JSON tree - a regex
    /// against ImageURL - which is why the discrete-GPU selection had never once
    /// run correctly on real hardware. Here HardwareType and SensorType are
    /// enums, so telling one GPU from another is correct by construction.
    ///
    /// Runs UNPRIVILEGED. Everything that does not need ring 0 works: GPU load,
    /// temperature, power and VRAM (vendor APIs), memory, storage, network, CPU
    /// load and clock. CPU package temperature and power need MSR access and
    /// report null without the driver, which the UI renders as an em dash.
    /// Nothing here installs anything.
    /// </summary>
    public sealed class HardwareMonitor : IDisposable
    {
        private readonly Computer _computer;
        private readonly UpdateVisitor _visitor = new UpdateVisitor();

        private string _cpuName, _memLine;
        private int _threadCount;
        private bool _opened;
        private bool _loggedShape;
        private bool _loggedMissing;
        private bool _loggedSwap;

        /// <summary>
        /// Every GPU, in system order (GpuOrder). Fixed at Open: the library
        /// enumerates hardware once per Computer.Open, so a GPU it did not see
        /// then has no sensors to read later anyway. The flip side: a GPU
        /// removed mid-session keeps its slot (its readings go stale or null)
        /// and one added is not seen until the next launch.
        /// </summary>
        private List<GpuSlot> _gpus = new List<GpuSlot>();
        private List<DxgiAdapter> _dxgi;
        private string _dxgiError;

        public bool MsrAvailable { get; private set; }
        public string LastError { get; private set; }

        /// <summary>The CPU as the sensor library names it; null before Open.</summary>
        public string CpuName => _cpuName;

        private volatile GpuChoice _gpuChoice;

        /// <summary>
        /// The "mantaGpu" setting: which GPU goes to the pad, null for Auto
        /// (the first in system order). Settable any time from the UI thread -
        /// it is resolved afresh on every snapshot, so the next poll applies it
        /// with no re-open.
        /// </summary>
        public GpuChoice GpuChoice
        {
            get => _gpuChoice;
            set => _gpuChoice = value;
        }

        /// <summary>
        /// The seven values the pad displays, from the last snapshot's
        /// readings before display rounding (BuildTelemetry).
        /// </summary>
        public Telemetry LastTelemetry { get; private set; }

        public HardwareMonitor()
        {
            _computer = new Computer
            {
                IsCpuEnabled = true,
                IsGpuEnabled = true,
                IsMemoryEnabled = true,
                IsStorageEnabled = true,
                IsNetworkEnabled = true,
                // Out of scope per MANTA_MONITOR_BRIEF.md section 3: fans,
                // voltages, board temps. Leaving these off also avoids touching
                // SuperIO, the most driver-dependent part of the library.
                IsMotherboardEnabled = false,
                IsControllerEnabled = false,
                IsBatteryEnabled = false,
                IsPsuEnabled = false,
            };
        }

        public void Open()
        {
            try
            {
                _computer.Open();
                _computer.Accept(_visitor);
                _opened = true;
                ReadStatics();
                OrderGpus();
                DecideVramSources();

                // No CPU temperature at all means ring 0 is unavailable - no
                // driver, or blocked by HVCI/Memory Integrity. Everything else
                // still works, so record it and let the UI explain, rather than
                // showing a panel of dashes with no reason, as before.
                var cpu = _computer.Hardware.FirstOrDefault(h => h.HardwareType == HardwareType.Cpu);
                // A present-but-zero temperature sensor is NOT availability.
                MsrAvailable = cpu != null && cpu.Sensors.Any(s =>
                    s.SensorType == SensorType.Temperature && s.Value.HasValue && s.Value.Value > 0.0001);

                Log.Info("hw open: cpu=" + (_cpuName ?? "?") + " gpus=" + _gpus.Count +
                         " threads=" + _threadCount + " msr=" + MsrAvailable);
                if (!_computer.Hardware.Any(h => h.HardwareType == HardwareType.Storage))
                    Log.Info("no storage nodes - drive temps and SMART need elevation");
                for (int i = 0; i < _gpus.Count; i++)
                    Log.Info("  gpu[" + i + "] " + _gpus[i].Id + " \"" + _gpus[i].Name + "\" match=" + _gpus[i].Match +
                             (_gpus[i].Dxgi != null ? " dxgi#" + _gpus[i].Dxgi.Index : "") +
                             (_gpus[i].Integrated ? " integrated" : "") +
                             " vram=" + VramSourceText(_gpus[i]));
                foreach (var h in _computer.Hardware)
                    Log.Info("  " + h.HardwareType + ": " + h.Name + " (" + h.Sensors.Count() + " sensors)");
            }
            catch (Exception e)
            {
                LastError = e.Message;
                Log.Error("hw open failed: " + e);
            }
        }

        private void ReadStatics()
        {
            var cpu = _computer.Hardware.FirstOrDefault(h => h.HardwareType == HardwareType.Cpu);
            _cpuName = cpu?.Name;
            _threadCount = Environment.ProcessorCount;

            var mem = PhysicalMemory();
            var total = DataGb(mem, "Memory Used") + DataGb(mem, "Memory Available");
            if (total.HasValue && total.Value > 0) _memLine = Math.Round(total.Value) + " GB";
        }

        /// <summary>
        /// Put the GPUs in system order - DXGI adapter order, so gpus[0] is the
        /// one driving the main display. See GpuOrder.
        ///
        /// This replaces PickGpu, which chose ONE GPU by most dedicated VRAM
        /// and dropped the rest. That was right for an iGPU plus a discrete
        /// card, but had no principled answer for two discrete cards, and it
        /// meant the other GPU's readings were never shown at all. Now every
        /// GPU is read and the user chooses which one the pad gets.
        /// </summary>
        private void OrderGpus()
        {
            var lhm = _computer.Hardware.Where(h =>
                h.HardwareType == HardwareType.GpuNvidia ||
                h.HardwareType == HardwareType.GpuAmd ||
                h.HardwareType == HardwareType.GpuIntel).ToList();

            _dxgi = GpuOrder.EnumerateDxgi(out _dxgiError);
            // Logged once, here: Open runs once, and the order it settles on
            // stands for the session.
            if (_dxgi == null) Log.Warn("DXGI unavailable (" + _dxgiError + ") - GPUs listed in LibreHardwareMonitor order");
            try { _gpus = GpuOrder.Build(lhm, _dxgi); }
            catch (Exception e)
            {
                // Ordering is a nicety; losing every GPU reading over it is
                // not. LHM order is still a complete list.
                Log.Warn("GPU ordering failed, using LibreHardwareMonitor order: " + e.Message);
                _dxgiError = e.Message;
                _dxgi = null;
                _gpus = GpuOrder.Build(lhm, null);
            }
        }

        /// <summary>
        /// Physical RAM node, as opposed to the Virtual Memory node - whose
        /// sensors are ALSO called "Memory Used"/"Memory Available", which is
        /// why taking the first Memory node reported 68.3 of 183 GB on a 64 GB
        /// machine. The Virtual Memory node is the commit charge, not swap, so
        /// nothing reads it (see Native.PageFileUsage).
        /// </summary>
        private IHardware PhysicalMemory() => _computer.Hardware.FirstOrDefault(h =>
            h.HardwareType == HardwareType.Memory &&
            h.Name.IndexOf("Virtual", StringComparison.OrdinalIgnoreCase) < 0);

        private static double? Val(IHardware hw, SensorType type, params string[] nameContains)
        {
            if (hw == null) return null;
            foreach (var want in nameContains)
            {
                var s = hw.Sensors.FirstOrDefault(x => x.SensorType == type && x.Value.HasValue &&
                    x.Name.IndexOf(want, StringComparison.OrdinalIgnoreCase) >= 0);
                if (s != null) return s.Value;
            }
            return null;
        }

        /// <summary>
        /// Like Val, but treats 0 as absent.
        ///
        /// This matters more than it looks. Without ring 0 access, the library
        /// does not return null for MSR-backed sensors - it returns ZERO. On
        /// this 7950X3D, "Core (Tctl/Tdie)" is present and reads 0, every
        /// per-core power reads 0, and "Cores (Average)" clock reads 0. Passed
        /// straight through, the panel displayed a confident "0 degrees C" in
        /// the ok-coloured pill, which is precisely the fabricated value
        /// MANTA_MONITOR_BRIEF.md section 11 forbids - and worse than a dash,
        /// because it looks like a real reading.
        ///
        /// Only safe for quantities where a true zero is implausible on a
        /// running machine: temperature, clock, package power. NOT for load,
        /// where 0 is perfectly real.
        /// </summary>
        /// <summary>
        /// Size sensors in the units the rest of this app was written in: MB
        /// for VRAM, GB for system memory (both binary, as the library always
        /// used). LibreHardwareMonitorLib 0.9.7 folded SmallData (which was MB)
        /// into Data and moved every Data sensor to BYTES - system memory was
        /// GB. Measured on this machine's 3090 and 64 GB, 0.9.7-pre785. Every
        /// size read goes through here, so a library unit change has one place
        /// to land instead of a panel showing 9356055552 MB.
        /// </summary>
        internal const double BytesPerMb = 1024.0 * 1024.0, BytesPerGb = BytesPerMb * 1024.0;
        internal static double? DataMb(IHardware hw, string nameContains) => Val(hw, SensorType.Data, nameContains) / BytesPerMb;
        private static double? DataGb(IHardware hw, string nameContains) => Val(hw, SensorType.Data, nameContains) / BytesPerGb;

        /// <summary>
        /// A drive's actual temperature, never one of its limits. 0.9.7 lists
        /// drives without elevation, and there the only temperature sensors
        /// are the NVMe "Warning Temperature" and "Critical Temperature"
        /// thresholds (70 and 75 on this machine's 990 PRO). A plain name match
        /// on "Temperature" took the warning limit and showed a steady "70" as
        /// the drive's temperature. So: the first real reading - "Temperature",
        /// "Temperature 1", "Composite Temperature" - and a dash otherwise.
        /// </summary>
        private static double? DiskTemp(IHardware hw)
        {
            if (hw == null) return null;
            var s = hw.Sensors.FirstOrDefault(x => x.SensorType == SensorType.Temperature && x.Value.HasValue &&
                Math.Abs(x.Value.Value) > 0.0001 &&
                x.Name.IndexOf("Warning", StringComparison.OrdinalIgnoreCase) < 0 &&
                x.Name.IndexOf("Critical", StringComparison.OrdinalIgnoreCase) < 0 &&
                x.Name.IndexOf("Threshold", StringComparison.OrdinalIgnoreCase) < 0 &&
                x.Name.IndexOf("Limit", StringComparison.OrdinalIgnoreCase) < 0);
            return s?.Value;
        }

        private static double? ValNz(IHardware hw, SensorType type, params string[] nameContains)
        {
            if (hw == null) return null;
            foreach (var want in nameContains)
            {
                var s = hw.Sensors.FirstOrDefault(x => x.SensorType == type && x.Value.HasValue &&
                    Math.Abs(x.Value.Value) > 0.0001 &&
                    x.Name.IndexOf(want, StringComparison.OrdinalIgnoreCase) >= 0);
                if (s != null) return s.Value;
            }
            return null;
        }

        private static readonly Regex CoreLoadName =
            new Regex(@"Core #\d+", RegexOptions.Compiled | RegexOptions.IgnoreCase);

        /// <summary>
        /// Drop adapters that are not the machine's real link.
        ///
        /// This box reports six: Ethernet, Wi-Fi, Bluetooth, a Hyper-V virtual
        /// switch and two "Local Area Connection*" pseudo-adapters. Picking by
        /// throughput alone lets a VPN or virtual switch win and show traffic
        /// that is really just loopback through the host.
        ///
        /// LIMITATION, and it is a real one: these are English substrings, and
        /// Windows localises adapter names. On a German or Chinese install some
        /// of these will not match. LibreHardwareMonitorLib does not expose the
        /// virtual/physical flag that would make this robust, so a proper fix
        /// means reading it from the OS separately.
        /// </summary>
        private static bool IsVirtualAdapter(string name)
        {
            if (string.IsNullOrEmpty(name)) return true;
            string[] bad = { "Loopback", "vEthernet", "Hyper-V", "Virtual", "VMware",
                             "VirtualBox", "TAP-", "TAP ", "Bluetooth", "Local Area Connection*",
                             "WAN Miniport", "Teredo", "isatap", "Npcap", "WireGuard", "ZeroTier" };
            foreach (var b in bad)
                if (name.IndexOf(b, StringComparison.OrdinalIgnoreCase) >= 0) return true;
            return false;
        }


        /// <summary>The snapshot's display rounding. Never applied to what the pad gets: see BuildTelemetry.</summary>
        internal static double? R1(double? v) => v.HasValue ? (double?)Math.Round(v.Value, 1) : null;
        private static double? R2(double? v) => v.HasValue ? (double?)Math.Round(v.Value, 2) : null;

        /// <summary>
        /// One GPU's readings, unrounded and with VRAM in GB. Kept raw because
        /// the pad's bytes come from these and SysmonEncoder rounds half-up
        /// itself; rounding here first would round twice.
        /// </summary>
        internal sealed class GpuRead
        {
            public double? Load, Temp, Hotspot, Power, Clock, VramUsed, VramTotal;
        }

        /// <summary>
        /// The pad's seven values from one poll's readings: the GPU being sent
        /// (null when there is none), CPU load and temperature, and physical
        /// RAM used and available in GB.
        ///
        /// protocol/sysmon-v1.md section 3, rule 6: the readings, never the
        /// snapshot's display values (R1). Rounding twice moves a byte by one
        /// at .x5 boundaries - a CPU load of 63.46 shows as 63.5 and would be
        /// sent as 64 - and on a small pool far more: the Radeon iGPU's 512 MB
        /// carve-out shows 19 MB used as 0.0 GB, which would be sent as 0, "no
        /// data", instead of 4%. Pure and static so --check-protocol holds it
        /// to that ("readings, not display values").
        /// </summary>
        internal static Telemetry BuildTelemetry(GpuRead sent, double? cpuLoad, double? cpuTemp,
                                                 double? memUsed, double? memAvail) => new Telemetry
        {
            CpuLoad = cpuLoad,
            // The selected GPU only: the pad has one GPU slot, and these
            // are the same readings the panel tags as sent and the tray
            // draws, so all three always show the same card.
            GpuLoad = sent?.Load,
            RamPct  = SysmonEncoder.Pct(memUsed, memUsed + memAvail),
            VramPct = SysmonEncoder.Pct(sent?.VramUsed, sent?.VramTotal),
            CpuTemp = cpuTemp,
            GpuTemp = sent?.Temp,
            Fps     = null,   // no capture backend in the portable build
        };

        private static bool HasSensor(IHardware hw, SensorType type, string nameContains) =>
            hw != null && hw.Sensors.Any(x => x.SensorType == type &&
                x.Name.IndexOf(nameContains, StringComparison.OrdinalIgnoreCase) >= 0);

        private const string LibTotalName = "GPU Memory Total";
        private const string LibUsedName = "GPU Memory Used";
        private const string D3dUsedName = "D3D Dedicated Memory Used";

        /// <summary>What DecideVram needs to know about one GPU, read once at Open. Sizes in MB.</summary>
        internal sealed class VramFacts
        {
            public string Family;           // the library's GpuNvidia / GpuAmd / GpuIntel
            public bool LibraryHasPool;     // the node has a GPU Memory Total sensor at all
            public double? LibTotal, LibUsed;
            public bool HasD3dUsed;         // the node has the D3D dedicated-usage sensor
            public double? D3dUsed;
            public double? AdapterMb;       // the adapter's own pool: driver registry, else DXGI
        }

        /// <summary>
        /// Where each GPU's VRAM figures come from for the whole session: null
        /// for LibreHardwareMonitor's vendor-API sensors (GPU Memory Used /
        /// Total), or why not - and then the adapter's own figures are used,
        /// its total from the driver's registry entry (else DXGI) and its usage
        /// from the D3D counter, both addressed to the adapter itself rather
        /// than to a vendor-API index.
        ///
        /// Not hypothetical: on this machine (RTX 3090 + RTX 4070 SUPER)
        /// LibreHardwareMonitor 0.9.6 reports the 4070's 12282 MB total and
        /// usage on BOTH NVIDIA nodes, so the 3090 showed 2.8 of 12 GB while
        /// nvidia-smi said 23.5 of 24 - and with the 3090 selected the pad
        /// would have shown the wrong card's VRAM. Three tells:
        ///   total  - the library total is not within 25% of the adapter's.
        ///            Catches this machine's 3090.
        ///   used   - the library's used figure and the node's own D3D one are
        ///            over 1 GB apart and one is under half the other. They
        ///            track closely when both are this card's (4070: 2934 vs
        ///            2660; iGPU: 13 vs 13.2).
        ///   shared - another GPU is read through the same vendor library.
        ///            The library pairs its nodes with that API's devices, and
        ///            that pairing is what went wrong here, so with two or more
        ///            no node's vendor figures are taken on trust - including
        ///            the 4070's, which happened to be right but could not be
        ///            told apart from the copy on the 3090's node. Needs the
        ///            D3D sensor, so a card is never left with no usage just
        ///            for having a sibling.
        ///
        /// DECIDED ONCE, AT OPEN, from figures that do not drift. The tells
        /// used to be re-tested every poll until one fired, and the "twin"
        /// tell that this replaces - the two nodes' figures identical to the
        /// MB - depended on both nodes updating inside the same poll: it fired
        /// at poll 1 or 2, or never, so the 4070's total read 12.0 GB, then
        /// 11.7 GB (DXGI), within one session, and differed between runs,
        /// rebuilding the panel's full view each time. "shared" is a fact
        /// about the machine, and "total" compares two fixed sizes.
        ///
        /// A wrong verdict costs little: the adapter's own total matches the
        /// vendor's (registry) or is a few percent under it (DXGI), and the
        /// D3D usage is the adapter's own.
        /// </summary>
        internal static List<(string Why, string Detail)> DecideVram(IList<VramFacts> gpus)
        {
            var verdicts = new List<(string, string)>();
            for (int i = 0; i < gpus.Count; i++)
            {
                var f = gpus[i];
                string why = null, detail = null;
                if (f.LibraryHasPool && f.AdapterMb.HasValue && f.AdapterMb.Value > 0)
                {
                    double adapter = f.AdapterMb.Value;
                    int siblings = gpus.Where((o, j) => j != i && o.Family == f.Family && o.LibraryHasPool).Count();
                    if (f.LibTotal.HasValue && (f.LibTotal.Value / adapter < 0.8 || f.LibTotal.Value / adapter > 1.25))
                    {
                        why = "total";
                        detail = "library total " + Math.Round(f.LibTotal.Value) + " MB vs the adapter's " + Math.Round(adapter) + " MB";
                    }
                    else if (f.LibUsed.HasValue && f.D3dUsed.HasValue &&
                             Math.Abs(f.LibUsed.Value - f.D3dUsed.Value) >
                             Math.Max(1024, 0.5 * Math.Max(f.LibUsed.Value, f.D3dUsed.Value)))
                    {
                        why = "used";
                        detail = "library used " + Math.Round(f.LibUsed.Value) + " MB vs D3D " + Math.Round(f.D3dUsed.Value) + " MB";
                    }
                    else if (siblings > 0 && f.HasD3dUsed)
                    {
                        why = "shared";
                        detail = (siblings + 1) + " GPUs read through " + f.Family + ", whose node-to-device pairing cannot be trusted";
                    }
                }
                verdicts.Add((why, detail));
            }
            return verdicts;
        }

        /// <summary>Apply DecideVram to this machine's GPUs, once, at Open.</summary>
        private void DecideVramSources()
        {
            try
            {
                foreach (var g in _gpus)
                {
                    double? dxgi = g.Dxgi != null && g.Dxgi.DedicatedVideoMb > 0 ? g.Dxgi.DedicatedVideoMb : (double?)null;
                    g.AdapterVramMb = GpuOrder.DriverVramMb(g.PnpId, dxgi);
                    g.AdapterVramFrom = "driver";
                    if (!g.AdapterVramMb.HasValue) { g.AdapterVramMb = dxgi; g.AdapterVramFrom = dxgi.HasValue ? "DXGI" : null; }
                }
                var facts = _gpus.Select(g => new VramFacts
                {
                    Family = g.Hw.HardwareType.ToString(),
                    LibraryHasPool = HasSensor(g.Hw, SensorType.Data, LibTotalName),
                    LibTotal = DataMb(g.Hw, LibTotalName),
                    LibUsed = DataMb(g.Hw, LibUsedName),
                    HasD3dUsed = HasSensor(g.Hw, SensorType.Data, D3dUsedName),
                    D3dUsed = DataMb(g.Hw, D3dUsedName),
                    AdapterMb = g.AdapterVramMb,
                }).ToList();
                var verdicts = DecideVram(facts);
                for (int i = 0; i < _gpus.Count; i++)
                {
                    var g = _gpus[i];
                    g.VramDistrust = verdicts[i].Why;
                    g.VramDistrustWhy = verdicts[i].Detail;
                    if (g.VramDistrust == null) continue;
                    string line = "gpu " + g.Id + ": " + g.VramDistrustWhy + " - VRAM from the adapter itself for this session (" +
                                  g.AdapterVramFrom + " total " + Math.Round(g.AdapterVramMb.Value) + " MB, D3D usage)";
                    if (g.VramDistrust == "shared") Log.Info(line); else Log.Warn(line);
                }
            }
            catch (Exception e)
            {
                // Library figures for every GPU - what this did before.
                Log.Warn("vram source decision failed, using the library's figures: " + e.Message);
                foreach (var g in _gpus) { g.VramDistrust = null; g.VramDistrustWhy = null; }
            }
        }

        private static string VramSourceText(GpuSlot g) =>
            g.VramDistrust != null
                ? "adapter(" + g.AdapterVramFrom + " " + Math.Round(g.AdapterVramMb ?? 0) + " MB + D3D; " + g.VramDistrust + ")"
                : "library" + (g.AdapterVramMb.HasValue ? " (adapter " + g.AdapterVramFrom + " " + Math.Round(g.AdapterVramMb.Value) + " MB)" : "");

        /// <summary>Whole-card power sensors, in order of preference.</summary>
        private static readonly string[] CardPowerNames = { "GPU Package", "GPU Power", "GPU PPT" };

        /// <summary>
        /// Which of a GPU's power sensors is its power, as (sensor name,
        /// watts), or (null, null) when none is: the first non-zero whole-card
        /// figure - "GPU Package" (NVIDIA, AMD), "GPU Power" (Intel), "GPU PPT"
        /// (AMD). Zero counts as absent, as in ValNz.
        ///
        /// Nothing else, deliberately. The Electron provider fell back to
        /// "GPU Core" and then to any power sensor; on an AMD APU that shows a
        /// number that is not the GPU's power. Measured on XIAO_STUDIO (Ryzen
        /// 9 7950X3D, unelevated, iGPU at 0% load and a fixed 600 MHz): the
        /// iGPU's "GPU Core" power jumped between 0 and 65 W from one 0.7 s
        /// sample to the next, while the Windows RAPL energy meter put the
        /// whole package at a steady 95-102 W, 70-76 W of it the CPU cores.
        /// That leaves about 25 W for the entire I/O die the iGPU sits on, so
        /// a 60 W iGPU reading is impossible - and the panel showed exactly
        /// that, "BOARD POWER 59 W", when "GPU Core" was tried as a fallback.
        /// "GPU SoC" (18-21 W) is the I/O die's own rail, memory controller and
        /// fabric included, drawn whether the iGPU works or idles. Such an
        /// iGPU therefore reports no power: a dash, not a made-up figure.
        /// </summary>
        internal static (string Name, double? Watts) PickGpuPower(IEnumerable<(string Name, double? Value)> sensors)
        {
            var power = (sensors ?? Enumerable.Empty<(string Name, double? Value)>())
                .Where(s => s.Name != null && s.Value.HasValue &&
                            !double.IsNaN(s.Value.Value) && Math.Abs(s.Value.Value) > 0.0001)
                .ToList();
            foreach (var want in CardPowerNames)
                foreach (var s in power)
                    if (s.Name.IndexOf(want, StringComparison.OrdinalIgnoreCase) >= 0) return (s.Name, s.Value);
            return (null, null);
        }

        private static IEnumerable<(string Name, double? Value)> PowerSensors(IHardware hw) =>
            hw == null
                ? Enumerable.Empty<(string, double?)>()
                : hw.Sensors.Where(x => x.SensorType == SensorType.Power).Select(x => (x.Name, (double?)x.Value));

        /// <summary>The per-field rules every GPU is read with - formerly only the picked one.</summary>
        private static GpuRead ReadGpu(GpuSlot g)
        {
            var gpu = g.Hw;
            double? d3dUsed = DataMb(gpu, D3dUsedName);
            double? vramUsed, vramTotal;
            if (g.VramDistrust != null)
            {
                // Set at Open for the session: see DecideVram.
                vramTotal = g.AdapterVramMb;
                vramUsed = d3dUsed;
            }
            else
            {
                vramUsed = DataMb(gpu, LibUsedName) ?? d3dUsed;
                vramTotal = DataMb(gpu, LibTotalName);
            }
            // A property of the card (protocol/gpus.md): a poll that cannot
            // read it - a vendor API backing off, a suspended laptop dGPU -
            // reports the last known total rather than flipping the panel.
            if (vramTotal.HasValue) g.LastVramTotalMb = vramTotal;
            else vramTotal = g.LastVramTotalMb;

            return new GpuRead
            {
                // Val, NOT ValNz: an idle GPU genuinely reads 0%, and ValNz would
                // turn that into "no data" - the pad would show a dash mid-game
                // whenever the GPU briefly idled.
                Load = Val(gpu, SensorType.Load, "GPU Core", "D3D 3D"),
                Temp = ValNz(gpu, SensorType.Temperature, "GPU Core"),
                Hotspot = ValNz(gpu, SensorType.Temperature, "GPU Hot Spot"),
                Power = PickGpuPower(PowerSensors(gpu)).Watts,
                Clock = ValNz(gpu, SensorType.Clock, "GPU Core") / 1000.0,   // MHz -> GHz
                VramUsed = vramUsed / 1024.0,                                 // MB -> GB
                VramTotal = vramTotal / 1024.0,
            };
        }

        private static object GpuEntry(GpuSlot g, GpuRead r) => new
        {
            id = g.Id,
            name = g.Name,
            vendor = g.Vendor,
            integrated = g.Integrated,
            load = R1(r.Load),
            temp = R1(r.Temp),
            hotspot = R1(r.Hotspot),
            power = R1(r.Power),
            clock = R2(r.Clock),
            vramUsed = R1(r.VramUsed),
            vramTotal = R1(r.VramTotal),
        };

        /// <summary>snapshot.gpu on a machine with no GPU the library can read.</summary>
        private static readonly object NoGpu = new
        {
            id = (string)null,
            name = (string)null,
            vendor = (string)null,
            integrated = (bool?)null,
            load = (double?)null,
            temp = (double?)null,
            hotspot = (double?)null,
            power = (double?)null,
            clock = (double?)null,
            vramUsed = (double?)null,
            vramTotal = (double?)null,
        };

        /// <summary>What Compose makes of one poll's readings.</summary>
        internal sealed class Poll
        {
            public object[] Gpus;         // snapshot.gpus, rounded for display
            public object Gpu;            // snapshot.gpu: the very entry of Gpus that is sent, or NoGpu
            public GpuSelection Sel;      // snapshot.gpuSel
            public string GpuName;        // snapshot.host.gpuName
            public Telemetry Telemetry;   // the pad's seven values: LastTelemetry
        }

        /// <summary>
        /// One poll, from its readings to the snapshot's GPU part and the
        /// pad's values: every GPU's entry rounded for display, which one is
        /// sent (GpuChoice.Resolve), and the Telemetry from THAT GPU's readings
        /// and the CPU and RAM readings as read (BuildTelemetry). Choosing the
        /// GPU here, beside the frame, keeps gpu, gpuSel, host.gpuName and the
        /// pad on the same card.
        ///
        /// Snapshot hands it what it read, nothing rounded. Pure and static
        /// so --check-protocol drives this same path ("sample to frame"):
        /// protocol/sysmon-v1.md section 3, rule 6 asks every host that
        /// rounds its snapshot to test it from a sample to the frame it would
        /// send.
        /// </summary>
        internal static Poll Compose(IList<GpuSlot> slots, IList<GpuRead> reads, GpuChoice choice,
                                     double? cpuLoad, double? cpuTemp, double? memUsed, double? memAvail)
        {
            var sel = MantaMonitor.GpuChoice.Resolve(
                slots.Select(g => g.Id).ToList(), slots.Select(g => g.Name).ToList(), choice);
            var gpus = slots.Select((g, i) => GpuEntry(g, reads[i])).ToArray();
            return new Poll
            {
                Gpus = gpus,
                Gpu = sel.Index >= 0 ? gpus[sel.Index] : NoGpu,
                Sel = sel,
                GpuName = sel.Index >= 0 ? slots[sel.Index].Name : null,
                Telemetry = BuildTelemetry(sel.Index >= 0 ? reads[sel.Index] : null, cpuLoad, cpuTemp, memUsed, memAvail),
            };
        }

        public object Snapshot()
        {
            if (!_opened) return null;
            try { _computer.Accept(_visitor); }
            catch (Exception e) { Log.Warn("hw update: " + e.Message); }

            var cpu = _computer.Hardware.FirstOrDefault(h => h.HardwareType == HardwareType.Cpu);
            var mem = PhysicalMemory();

            // Per-thread load feeds the 16-bar wall. Exclude the Total so it
            // does not become a bar of its own.
            // Per-thread load feeds the bar wall. Match "Core #<n>" strictly:
            // a plain "contains Core" test also swallowed "CPU Core Max", an
            // across-cores peak, which then rendered as the tallest bar in the
            // wall and made the machine look permanently pegged.
            var threads = cpu == null ? new int[0] : cpu.Sensors
                .Where(s => s.SensorType == SensorType.Load && s.Value.HasValue &&
                            CoreLoadName.IsMatch(s.Name))
                .OrderBy(s => s.Index)
                .Select(s => (int)Math.Round(s.Value.Value))
                .ToArray();

            // Read once: the panel shows these rounded, the pad gets them as
            // read (Compose).
            double? cpuLoad = Val(cpu, SensorType.Load, "CPU Total");
            double? cpuTemp = ValNz(cpu, SensorType.Temperature, "Core (Tctl/Tdie)", "CPU Package", "Core Average");
            double? memUsed = DataGb(mem, "Memory Used");
            double? memAvail = DataGb(mem, "Memory Available");
            // Swap is the page file, read directly (Native.PageFileUsage). Not
            // the library's Virtual Memory node: that is the commit charge and
            // limit, RAM plus page file, and showed SWAP 92 GB on a 64 GB PC
            // whose page file held 4 GB. macOS and Linux report real swap, and
            // so does this now. Unreadable stays null - a dash, not a guess.
            double? swapUsed = null, swapTotal = null;
            try
            {
                if (Native.PageFileUsage(out var pfUsed, out var pfTotal)) { swapUsed = pfUsed; swapTotal = pfTotal; }
                else if (!_loggedSwap) { _loggedSwap = true; Log.Warn("page file usage unavailable - SWAP reads as a dash"); }
            }
            catch (Exception e)
            {
                if (!_loggedSwap) { _loggedSwap = true; Log.Warn("page file usage: " + e.Message); }
            }

            // Every GPU is read; one is sent. Resolved on every poll, so a
            // choice made in Settings lands on the next tick. The list itself
            // is fixed at Open, though: a saved GPU absent at startup stays
            // missing (gpus[0] is sent) until the next launch finds it, and
            // the choice is kept for that.
            var choice = _gpuChoice;
            var reads = _gpus.Select(ReadGpu).ToList();
            // The readings as read, never R1'd: the pad's values are built
            // from these (Compose), and the panel's GPU entries rounded there.
            var poll = Compose(_gpus, reads, choice, cpuLoad, cpuTemp, memUsed, memAvail);
            var sel = poll.Sel;

            // A transition, not every poll: a saved GPU that stays missing
            // would otherwise write this line once a second all day.
            if (sel.Missing != _loggedMissing)
            {
                _loggedMissing = sel.Missing;
                if (sel.Missing)
                    Log.Warn("mantaGpu " + choice + " matches no GPU - sending gpu[0] until it returns");
                else
                    Log.Info("mantaGpu " + (choice?.ToString() ?? "auto") + " resolves - sending gpu[" + sel.Index + "] " + sel.Id);
            }

            var disks = _computer.Hardware
                .Where(h => h.HardwareType == HardwareType.Storage)
                .Select(h => (object)new
                {
                    name = h.Name,
                    temp = R1(DiskTemp(h)),
                    read = R1(Val(h, SensorType.Throughput, "Read Rate") / 1024.0 / 1024.0),
                    write = R1(Val(h, SensorType.Throughput, "Write Rate") / 1024.0 / 1024.0),
                    usedPct = R1(Val(h, SensorType.Load, "Used Space")),
                    capGB = (int?)null,
                    smart = (string)null,
                })
                .ToArray();

            var net = _computer.Hardware
                .Where(h => h.HardwareType == HardwareType.Network)
                .Where(h => !IsVirtualAdapter(h.Name))
                .Select(h => new
                {
                    name = h.Name,
                    down = R2(Val(h, SensorType.Throughput, "Download Speed") / 1024.0 / 1024.0) ?? 0,
                    up = R2(Val(h, SensorType.Throughput, "Upload Speed") / 1024.0 / 1024.0) ?? 0,
                    speedMbit = (double?)null,
                    state = "up",
                })
                .OrderByDescending(n => n.down + n.up)
                .Select(n => (object)n)
                .ToArray();

            // Keep the wire values beside the snapshot so MantaLink never has
            // to reflect over an anonymous type. From the readings, not the
            // rounded values below (Compose).
            LastTelemetry = poll.Telemetry;

            if (!_loggedShape)
            {
                _loggedShape = true;
                Log.Info("snapshot shape: threads=" + threads.Length + " disks=" + disks.Length +
                         " nets=" + net.Length + " physRam=" + (memUsed + memAvail) +
                         " pageFile=" + R1(swapUsed) + "/" + R1(swapTotal));
            }

            return new
            {
                simulated = false,
                lhm = MsrAvailable,
                host = new
                {
                    name = Environment.MachineName,
                    uptime = Native.UptimeSeconds(),
                    cpuName = _cpuName,
                    // Recomputed every poll from the GPU being sent. It used to
                    // be read once at startup, so changing the GPU left the
                    // panel's heading naming the old one.
                    gpuName = poll.GpuName,
                    memLine = _memLine,
                    threadCount = _threadCount,
                },
                cpu = new
                {
                    load = R1(cpuLoad),
                    threads,
                    // AMD names these differently from Intel: "Core (Tctl/Tdie)"
                    // not "CPU Package", and plain "Package" for power.
                    temp = R1(cpuTemp),
                    power = R1(ValNz(cpu, SensorType.Power, "Package")),
                    // "Cores (Average)" FIRST, not "Cores (Average Effective)".
                    //
                    // They are different quantities. Average is the requested
                    // clock - what Task Manager and CPU-Z report, and what
                    // anyone means by "my CPU runs at 5 GHz". Effective weights
                    // it by how long the cores were actually awake, so a 7950X3D
                    // idling with cores parked reads about 0.7 GHz while boosting
                    // to 5. Effective was first because it is non-zero without
                    // ring 0 and made the row look populated, which is the wrong
                    // trade: a plausible wrong number is worse than a dash.
                    //
                    // ValNz skips zeros, so unelevated this still falls through
                    // to effective and then to Core #1 exactly as before.
                    clock = R2(ValNz(cpu, SensorType.Clock, "Cores (Average)", "Cores (Average Effective)", "Core #1") / 1000.0),
                },
                // protocol/gpus.md: all GPUs in system order, the one sent
                // (the very same object, so the two cannot drift), and which
                // index that is and why.
                gpus = poll.Gpus,
                gpu = poll.Gpu,
                gpuSel = sel.Payload(),
                mem = new
                {
                    total = R1(memUsed + memAvail),
                    used = R1(memUsed),
                    cached = (double?)null,   // not exposed by the library
                    free = R1(memAvail),
                    swapUsed = R1(swapUsed),
                    swapTotal = R1(swapTotal),
                },
                disks,
                net,
                // Not from LibreHardwareMonitor: see Native.BatteryStatus.
                battery = Native.BatteryStatus(),
                fps = (object)null,           // no capture backend in the portable build
                fpsSvc = false,
            };
        }

        /// <summary>
        /// Print every discovered sensor. Diagnostic for name matching: the
        /// names differ between Intel and AMD (CPU Package vs Core (Tctl/Tdie)),
        /// so matching them by guesswork is how you end up displaying 0 degrees.
        ///
        /// Opens with the GPU list in system order, with the id and name the
        /// mantaGpu setting stores and how each was matched to DXGI, so a user
        /// asking "why is GPU 1 that card" has the answer in one file.
        /// </summary>
        public string Dump()
        {
            var sb = new System.Text.StringBuilder();
            DumpGpus(sb);
            // The panel's SWAP row. Beside the library's Virtual Memory node
            // below, which is the commit charge and is not what SWAP shows.
            try
            {
                sb.AppendLine(Native.PageFileUsage(out var pfUsed, out var pfTotal)
                    ? string.Format(System.Globalization.CultureInfo.InvariantCulture,
                        "== Page file (the panel's SWAP): {0:0.###} GB used of {1:0.###} GB allocated", pfUsed, pfTotal)
                    : "== Page file (the panel's SWAP): unavailable");
            }
            catch (Exception e) { sb.AppendLine("== Page file (the panel's SWAP): " + e.Message); }
            sb.AppendLine();
            foreach (var h in _computer.Hardware)
            {
                sb.AppendLine("== " + h.HardwareType + " : " + h.Name);
                foreach (var x in h.Sensors.OrderBy(x => x.SensorType).ThenBy(x => x.Index))
                    sb.AppendLine(string.Format("   {0,-12} [{1,2}] {2,-34} {3}",
                        x.SensorType, x.Index, x.Name,
                        x.Value.HasValue ? x.Value.Value.ToString("0.###") : "(null)"));
                foreach (var sub in h.SubHardware)
                {
                    sb.AppendLine("   -- sub: " + sub.Name);
                    foreach (var x in sub.Sensors.OrderBy(x => x.SensorType))
                        sb.AppendLine(string.Format("      {0,-12} {1,-34} {2}",
                            x.SensorType, x.Name,
                            x.Value.HasValue ? x.Value.Value.ToString("0.###") : "(null)"));
                }
            }
            return sb.ToString();
        }

        private void DumpGpus(System.Text.StringBuilder sb)
        {
            sb.AppendLine("== GPUs in system order (DXGI adapter order; [0] is sent unless mantaGpu says otherwise)");
            for (int i = 0; i < _gpus.Count; i++)
            {
                var g = _gpus[i];
                sb.AppendLine(string.Format("   [{0}] id={1}  name=\"{2}\"  vendor={3}  integrated={4}",
                    i, g.Id, g.Name, g.Vendor, g.Integrated ? "yes" : "no"));
                sb.AppendLine("       pnp   " + (g.PnpId ?? "(none)") +
                              (g.Luid.HasValue ? string.Format("  luid {0:X8}:{1:X8}", (uint)(g.Luid.Value >> 32), (uint)g.Luid.Value) : "  luid (none)"));
                sb.AppendLine("       match " + g.Match + (g.Dxgi != null ? "  " + g.Dxgi : "  (not listed by DXGI - appended after)"));
                if (g.VramDistrust != null)
                    sb.AppendLine("       vram  " + g.AdapterVramFrom + " total " + Math.Round(g.AdapterVramMb ?? 0) + " MB + D3D usage, for the session (" +
                                  g.VramDistrust + ": " + g.VramDistrustWhy + ")" +
                                  (g.VramDistrust == "shared" ? ": the library's GPU Memory sensors below may be another card's"
                                                              : ": the library's GPU Memory sensors below are another card's"));
                else
                    sb.AppendLine("       vram  library (GPU Memory sensors below)" +
                                  (g.AdapterVramMb.HasValue ? "; adapter " + g.AdapterVramFrom + " " + Math.Round(g.AdapterVramMb.Value) + " MB" : ""));
                // Which power sensor the panel's figure comes from, and which
                // ones it deliberately ignores (PickGpuPower says why).
                var pw = PickGpuPower(PowerSensors(g.Hw));
                var ignored = PowerSensors(g.Hw).Where(s => s.Name != pw.Name)
                    .Select(s => "\"" + s.Name + "\" " + (s.Value.HasValue ? s.Value.Value.ToString("0.###") + " W" : "(null)"))
                    .ToList();
                sb.AppendLine("       power " + (pw.Name != null
                                  ? "\"" + pw.Name + "\" " + pw.Watts.Value.ToString("0.###") + " W"
                                  : "none - no whole-card power sensor, so the panel shows a dash") +
                              (ignored.Count > 0 ? "; not used: " + string.Join(", ", ignored) : ""));
            }
            if (_gpus.Count == 0) sb.AppendLine("   (none)");

            if (_dxgi == null)
                sb.AppendLine("   DXGI failed: " + _dxgiError + " - order above is LibreHardwareMonitor's");
            else
                foreach (var a in _dxgi.Where(a => !_gpus.Any(g => g.Dxgi == a)))
                    sb.AppendLine("   unused " + a + (a.Software ? "" : " (no LibreHardwareMonitor node)"));

            var choice = _gpuChoice;
            var sel = MantaMonitor.GpuChoice.Resolve(
                _gpus.Select(g => g.Id).ToList(), _gpus.Select(g => g.Name).ToList(), choice);
            sb.AppendLine("   mantaGpu = " + (choice == null ? "null (auto)" : choice.ToString()) +
                          "  ->  sends [" + sel.Index + "]" + (sel.Missing ? " (saved GPU not found)" : ""));
            sb.AppendLine();
        }

        public void Dispose()
        {
            // Unlike the Electron build, which left an elevated GUI running after
            // quit AND after uninstall, this actually releases the hardware.
            try { if (_opened) _computer.Close(); }
            catch (Exception e) { Log.Warn("hw close: " + e.Message); }
        }
    }
}
