using System;
using System.Linq;

namespace MantaMonitor
{
    /// <summary>
    /// Placeholder snapshot source for the host spike, so the panel can be
    /// verified before LibreHardwareMonitorLib is wired in. Shape matches
    /// protocol/snapshot expectations exactly - see src/sensors/windows.js.
    ///
    /// TEMPORARY: replaced by Sensors/HardwareMonitor.cs.
    /// </summary>
    public static class MockSensors
    {
        private static readonly Random R = new Random(7);
        private static double _cpu = 22, _gpu = 14, _igpu = 6;

        public static double LastCpu { get; private set; }

        /// <summary>
        /// The mantaGpu setting, resolved exactly as the real source resolves
        /// it (GpuChoice.Resolve), so --sim exercises the same selection the
        /// panel will see on hardware.
        /// </summary>
        public static GpuChoice Choice { get; set; }

        // Two GPUs in the order DXGI gives on a typical desktop: the discrete
        // card that drives the display first, the CPU's integrated GPU second.
        // Ids mirror LibreHardwareMonitor's identifiers.
        private static readonly string[] Ids = { "/gpu-nvidia/0", "/gpu-amd/0" };
        private static readonly string[] Names = { "SIMULATED GPU", "SIMULATED IGPU" };

        public static object Next()
        {
            _cpu = Clamp(_cpu + (R.NextDouble() - 0.45) * 14, 3, 99);
            _gpu = Clamp(_gpu + (R.NextDouble() - 0.47) * 18, 0, 99);
            _igpu = Clamp(_igpu + (R.NextDouble() - 0.5) * 6, 0, 40);

            LastCpu = Math.Round(_cpu, 1);

            var gpus = new object[]
            {
                new
                {
                    id = Ids[0],
                    name = Names[0],
                    vendor = "nvidia",
                    integrated = false,
                    load = (double?)Math.Round(_gpu, 1),
                    temp = (double?)Math.Round(38 + _gpu * 0.4, 1),
                    hotspot = (double?)Math.Round(44 + _gpu * 0.5, 1),
                    power = (double?)Math.Round(22 + _gpu * 1.6, 1),
                    clock = (double?)Math.Round(1.4 + _gpu / 120.0, 2),
                    vramUsed = (double?)Math.Round(2.1 + _gpu / 22.0, 1),
                    vramTotal = (double?)12.0,
                },
                // Shaped like the Radeon iGPU on real hardware: no hot-spot
                // sensor and a 512 MB carve-out, so the nulls the panel has to
                // handle show up in --sim too.
                new
                {
                    id = Ids[1],
                    name = Names[1],
                    vendor = "amd",
                    integrated = true,
                    load = (double?)Math.Round(_igpu, 1),
                    temp = (double?)Math.Round(41 + _igpu * 0.3, 1),
                    hotspot = (double?)null,
                    power = (double?)Math.Round(6 + _igpu * 0.4, 1),
                    clock = (double?)Math.Round(0.6 + _igpu / 25.0, 2),
                    vramUsed = (double?)Math.Round(0.1 + _igpu / 100.0, 1),
                    vramTotal = (double?)0.5,
                },
            };
            var sel = GpuChoice.Resolve(Ids, Names, Choice);

            return new
            {
                simulated = true,
                lhm = true,
                host = new
                {
                    name = Environment.MachineName,
                    uptime = (double)Environment.TickCount / 1000.0,
                    cpuName = "SIMULATED CPU",
                    gpuName = Names[sel.Index],
                    memLine = "32 GB",
                    threadCount = 16,
                },
                cpu = new
                {
                    load = (double?)Math.Round(_cpu, 1),
                    threads = Enumerable.Range(0, 16).Select(_ => (int)Clamp(_cpu + (R.NextDouble() - 0.5) * 40, 0, 100)).ToArray(),
                    temp = (double?)Math.Round(44 + _cpu * 0.35, 1),
                    power = (double?)Math.Round(18 + _cpu * 0.9, 1),
                    clock = (double?)Math.Round(3.2 + _cpu / 90.0, 2),
                },
                gpus,
                gpu = gpus[sel.Index],
                gpuSel = sel.Payload(),
                mem = new { total = (double?)32.0, used = (double?)Math.Round(11 + _cpu / 12.0, 1), cached = (double?)6.2, free = (double?)13.4, swapUsed = (double?)0.4, swapTotal = (double?)8.0 },
                disks = new object[] { new { name = "SIMULATED NVME", temp = (double?)41.0, read = (double?)Math.Round(_gpu * 3, 1), write = (double?)Math.Round(_cpu * 2, 1), usedPct = (double?)58.0, capGB = 2000, smart = "OK" } },
                net = new object[] { new { name = "ETH0", down = (double?)Math.Round(_gpu / 9.0, 2), up = (double?)Math.Round(_cpu / 30.0, 2), speedMbit = (double?)1000.0, state = "up" } },
                // Real even here. This path runs unelevated, where there are no
                // sensors at all, and a laptop's charge is the one reading that
                // stays truthful without a driver - so it is worth not faking.
                battery = Native.BatteryStatus(),
                fps = (object)null,
                fpsSvc = false,
            };
        }

        private static double Clamp(double v, double lo, double hi) => Math.Max(lo, Math.Min(hi, v));
    }
}
