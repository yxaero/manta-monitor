using System;
using System.Linq;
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
    /// enums, so picking the discrete GPU is correct by construction.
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

        private string _cpuName, _gpuName, _memLine;
        private int _threadCount;
        private bool _opened;

        public bool MsrAvailable { get; private set; }
        public string LastError { get; private set; }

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

                // No CPU temperature at all means ring 0 is unavailable - no
                // driver, or blocked by HVCI/Memory Integrity. Everything else
                // still works, so record it and let the UI explain, rather than
                // showing a panel of dashes with no reason, as before.
                var cpu = _computer.Hardware.FirstOrDefault(h => h.HardwareType == HardwareType.Cpu);
                // A present-but-zero temperature sensor is NOT availability.
                MsrAvailable = cpu != null && cpu.Sensors.Any(s =>
                    s.SensorType == SensorType.Temperature && s.Value.HasValue && s.Value.Value > 0.0001);

                Log.Info("hw open: cpu=" + (_cpuName ?? "?") + " gpu=" + (_gpuName ?? "?") +
                         " threads=" + _threadCount + " msr=" + MsrAvailable);
                if (!_computer.Hardware.Any(h => h.HardwareType == HardwareType.Storage))
                    Log.Info("no storage nodes - drive temps and SMART need elevation");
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
            _gpuName = PickGpu()?.Name;

            var mem = _computer.Hardware.FirstOrDefault(h => h.HardwareType == HardwareType.Memory);
            var total = Val(mem, SensorType.Data, "Memory Used") + Val(mem, SensorType.Data, "Memory Available");
            if (total.HasValue && total.Value > 0) _memLine = Math.Round(total.Value) + " GB";
        }

        /// <summary>
        /// Discrete GPU wins over integrated. This is the fix for the
        /// regex-on-an-icon-filename heuristic the old provider used, which had
        /// never executed on a machine with a discrete card.
        /// </summary>
        private IHardware PickGpu()
        {
            var gpus = _computer.Hardware.Where(h =>
                h.HardwareType == HardwareType.GpuNvidia ||
                h.HardwareType == HardwareType.GpuAmd ||
                h.HardwareType == HardwareType.GpuIntel).ToList();
            if (gpus.Count == 0) return null;

            return gpus.FirstOrDefault(h => h.HardwareType == HardwareType.GpuNvidia)
                ?? gpus.FirstOrDefault(h => h.HardwareType == HardwareType.GpuAmd)
                ?? gpus[0];
        }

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

        private static double? R1(double? v) => v.HasValue ? (double?)Math.Round(v.Value, 1) : null;
        private static double? R2(double? v) => v.HasValue ? (double?)Math.Round(v.Value, 2) : null;

        public object Snapshot()
        {
            if (!_opened) return null;
            try { _computer.Accept(_visitor); }
            catch (Exception e) { Log.Warn("hw update: " + e.Message); }

            var cpu = _computer.Hardware.FirstOrDefault(h => h.HardwareType == HardwareType.Cpu);
            var gpu = PickGpu();
            var mem = _computer.Hardware.FirstOrDefault(h => h.HardwareType == HardwareType.Memory);

            // Per-thread load feeds the 16-bar wall. Exclude the Total so it
            // does not become a bar of its own.
            var threads = cpu == null ? new int[0] : cpu.Sensors
                .Where(s => s.SensorType == SensorType.Load && s.Value.HasValue &&
                            s.Name.IndexOf("Total", StringComparison.OrdinalIgnoreCase) < 0 &&
                            s.Name.IndexOf("Core", StringComparison.OrdinalIgnoreCase) >= 0)
                .OrderBy(s => s.Index)
                .Select(s => (int)Math.Round(s.Value.Value))
                .ToArray();

            double? memUsed = Val(mem, SensorType.Data, "Memory Used");
            double? memAvail = Val(mem, SensorType.Data, "Memory Available");
            double? swapUsed = Val(mem, SensorType.Data, "Virtual Memory Used");
            double? swapAvail = Val(mem, SensorType.Data, "Virtual Memory Available");

            double? vramUsed = Val(gpu, SensorType.SmallData, "GPU Memory Used", "D3D Dedicated Memory Used");
            double? vramTotal = Val(gpu, SensorType.SmallData, "GPU Memory Total");
            if (vramUsed.HasValue) vramUsed = vramUsed / 1024.0;      // MB -> GB
            if (vramTotal.HasValue) vramTotal = vramTotal / 1024.0;

            var disks = _computer.Hardware
                .Where(h => h.HardwareType == HardwareType.Storage)
                .Select(h => (object)new
                {
                    name = h.Name,
                    temp = R1(Val(h, SensorType.Temperature, "Temperature")),
                    read = R1(Val(h, SensorType.Throughput, "Read Rate") / 1024.0 / 1024.0),
                    write = R1(Val(h, SensorType.Throughput, "Write Rate") / 1024.0 / 1024.0),
                    usedPct = R1(Val(h, SensorType.Load, "Used Space")),
                    capGB = (int?)null,
                    smart = (string)null,
                })
                .ToArray();

            var net = _computer.Hardware
                .Where(h => h.HardwareType == HardwareType.Network)
                .Where(h => h.Name.IndexOf("Loopback", StringComparison.OrdinalIgnoreCase) < 0)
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

            return new
            {
                simulated = false,
                lhm = MsrAvailable,
                host = new
                {
                    name = Environment.MachineName,
                    uptime = Environment.TickCount / 1000.0,
                    cpuName = _cpuName,
                    gpuName = _gpuName,
                    memLine = _memLine,
                    threadCount = _threadCount,
                },
                cpu = new
                {
                    load = R1(Val(cpu, SensorType.Load, "CPU Total")),
                    threads,
                    // AMD names these differently from Intel: "Core (Tctl/Tdie)"
                    // not "CPU Package", and plain "Package" for power.
                    temp = R1(ValNz(cpu, SensorType.Temperature, "Core (Tctl/Tdie)", "CPU Package", "Core Average")),
                    power = R1(ValNz(cpu, SensorType.Power, "Package")),
                    clock = R2(ValNz(cpu, SensorType.Clock, "Cores (Average Effective)", "Cores (Average)", "Core #1") / 1000.0),
                },
                gpu = new
                {
                    load = R1(Val(gpu, SensorType.Load, "GPU Core", "D3D 3D")),
                    temp = R1(ValNz(gpu, SensorType.Temperature, "GPU Core")),
                    hotspot = R1(ValNz(gpu, SensorType.Temperature, "GPU Hot Spot")),
                    power = R1(ValNz(gpu, SensorType.Power, "GPU Package", "GPU Power", "GPU PPT")),
                    clock = R2(ValNz(gpu, SensorType.Clock, "GPU Core") / 1000.0),
                    vramUsed = R1(vramUsed),
                    vramTotal = R1(vramTotal),
                },
                mem = new
                {
                    total = R1(memUsed + memAvail),
                    used = R1(memUsed),
                    cached = (double?)null,   // not exposed by the library
                    free = R1(memAvail),
                    swapUsed = R1(swapUsed),
                    swapTotal = R1(swapUsed + swapAvail),
                },
                disks,
                net,
                fps = (object)null,           // no capture backend in the portable build
                fpsSvc = false,
            };
        }

        /// <summary>
        /// Print every discovered sensor. Diagnostic for name matching: the
        /// names differ between Intel and AMD (CPU Package vs Core (Tctl/Tdie)),
        /// so matching them by guesswork is how you end up displaying 0 degrees.
        /// </summary>
        public string Dump()
        {
            var sb = new System.Text.StringBuilder();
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

        public void Dispose()
        {
            // Unlike the Electron build, which left an elevated GUI running after
            // quit AND after uninstall, this actually releases the hardware.
            try { if (_opened) _computer.Close(); }
            catch (Exception e) { Log.Warn("hw close: " + e.Message); }
        }
    }
}
