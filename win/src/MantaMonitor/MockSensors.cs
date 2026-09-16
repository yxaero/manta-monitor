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
        private static double _cpu = 22, _gpu = 14;

        public static double LastCpu { get; private set; }

        public static object Next()
        {
            _cpu = Clamp(_cpu + (R.NextDouble() - 0.45) * 14, 3, 99);
            _gpu = Clamp(_gpu + (R.NextDouble() - 0.47) * 18, 0, 99);

            LastCpu = Math.Round(_cpu, 1);

            return new
            {
                simulated = true,
                lhm = true,
                host = new
                {
                    name = Environment.MachineName,
                    uptime = (double)Environment.TickCount / 1000.0,
                    cpuName = "SIMULATED CPU",
                    gpuName = "SIMULATED GPU",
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
                gpu = new
                {
                    load = (double?)Math.Round(_gpu, 1),
                    temp = (double?)Math.Round(38 + _gpu * 0.4, 1),
                    hotspot = (double?)Math.Round(44 + _gpu * 0.5, 1),
                    power = (double?)Math.Round(22 + _gpu * 1.6, 1),
                    clock = (double?)Math.Round(1.4 + _gpu / 120.0, 2),
                    vramUsed = (double?)Math.Round(2.1 + _gpu / 22.0, 1),
                    vramTotal = (double?)12.0,
                },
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
