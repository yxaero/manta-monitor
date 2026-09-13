using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Web.Script.Serialization;

namespace MantaMonitor
{
    /// <summary>
    /// Holds SysmonEncoder to protocol/test-vectors.json - the same golden file
    /// that scripts/check-protocol.js and deck/manta-link/test_protocol.py check
    /// their encoders against.
    ///
    /// Three implementations in three languages, one set of expected bytes. A
    /// shared prose spec does not stop them drifting; a shared test does. It
    /// already caught the JavaScript and Python encoders disagreeing on every
    /// .5 boundary, and C# has exactly the same banker's-rounding trap.
    ///
    /// Run: "Manta Monitor.exe" --check-protocol
    /// </summary>
    public static class ProtocolCheck
    {
        public static int Run()
        {
            string path = FindVectors();
            if (path == null)
            {
                Console.Error.WriteLine("protocol/test-vectors.json not found");
                return 2;
            }

            var js = new JavaScriptSerializer();
            var root = (Dictionary<string, object>)js.DeserializeObject(File.ReadAllText(path));
            var vectors = (object[])root["vectors"];

            int failed = 0;
            var report = new StringBuilder();

            foreach (Dictionary<string, object> v in vectors)
            {
                string name = (string)v["name"];
                string expect = (string)v["expect"];
                var snap = (Dictionary<string, object>)v["snapshot"];

                byte[] buf = SysmonEncoder.Encode(FromVector(snap));
                string got = string.Join(" ", buf.Take(10).Select(b => b.ToString("x2")));

                bool headOk = got == expect;
                bool tailOk = buf.Skip(10).All(b => b == 0);
                bool lenOk = buf.Length == 64;

                if (headOk && tailOk && lenOk)
                {
                    report.AppendLine("  ok   " + name);
                    continue;
                }

                failed++;
                report.AppendLine("  FAIL " + name);
                report.AppendLine("       " + v["why"]);
                if (!headOk)
                {
                    report.AppendLine("       expect  " + expect);
                    report.AppendLine("       got     " + got);
                    var e = expect.Split(' ');
                    var g = got.Split(' ');
                    for (int i = 0; i < Math.Min(e.Length, g.Length); i++)
                        if (e[i] != g[i])
                            report.AppendLine("       byte[" + i + "]: expect " + e[i] + ", got " + g[i]);
                }
                if (!lenOk) report.AppendLine("       length: expect 64, got " + buf.Length);
                if (!tailOk) report.AppendLine("       reserved bytes must all be 0");
            }

            report.AppendLine();
            report.AppendLine(failed == 0
                ? "protocol conformance passed: " + vectors.Length + "/" + vectors.Length
                : "protocol conformance FAILED: " + failed + "/" + vectors.Length);

            Console.WriteLine(report.ToString());
            // A WinExe has no reliable stdout, so leave the result on disk too.
            try
            {
                File.WriteAllText(Path.Combine(
                    Path.GetDirectoryName(System.Windows.Forms.Application.ExecutablePath) ?? ".",
                    "protocol-check.txt"), report.ToString());
            }
            catch { }

            return failed == 0 ? 0 : 1;
        }

        /// <summary>
        /// Adapt a vector's Electron-shaped snapshot to the seven wire values.
        /// The vectors carry absolute GB; the pad wants percentages, so the
        /// ratios are resolved here. This adapter is the only place the two
        /// shapes meet - the encoders must still agree byte for byte.
        /// </summary>
        private static Telemetry FromVector(Dictionary<string, object> s)
        {
            var cpu = (Dictionary<string, object>)s["cpu"];
            var gpu = (Dictionary<string, object>)s["gpu"];
            var mem = (Dictionary<string, object>)s["mem"];
            var fps = s.ContainsKey("fps") ? s["fps"] as Dictionary<string, object> : null;

            return new Telemetry
            {
                CpuLoad = Num(cpu, "load"),
                GpuLoad = Num(gpu, "load"),
                RamPct = SysmonEncoder.Pct(Num(mem, "used"), Num(mem, "total")),
                VramPct = SysmonEncoder.Pct(Num(gpu, "vramUsed"), Num(gpu, "vramTotal")),
                CpuTemp = Num(cpu, "temp"),
                GpuTemp = Num(gpu, "temp"),
                Fps = fps == null ? (double?)null : Num(fps, "value"),
            };
        }

        private static double? Num(Dictionary<string, object> d, string key)
        {
            if (d == null || !d.ContainsKey(key) || d[key] == null) return null;
            return Convert.ToDouble(d[key], System.Globalization.CultureInfo.InvariantCulture);
        }

        /// <summary>Walk up from the exe to find the repo's protocol/ directory.</summary>
        private static string FindVectors()
        {
            var dir = new DirectoryInfo(AppDomain.CurrentDomain.BaseDirectory);
            for (int i = 0; i < 8 && dir != null; i++, dir = dir.Parent)
            {
                string p = Path.Combine(dir.FullName, "protocol", "test-vectors.json");
                if (File.Exists(p)) return p;
            }
            return null;
        }
    }
}
