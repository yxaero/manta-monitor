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
    /// It also holds GpuChoice to protocol/gpu-selection-vectors.json, the
    /// mantaGpu rule every host and the panel share, and checks six
    /// Windows-only rules from tables of its own: which VRAM figures to trust
    /// (vram source), how a hand-edited pollMs is read (poll rate), which
    /// power sensor is a GPU's power (gpu power), how settings.json is read
    /// and when it may be written (settings), which values the pad's bytes
    /// are encoded from (readings, not display values), and which GPU's
    /// readings a poll sends, from the sample to the frame (sample to frame).
    ///
    /// A run that checked nothing is a failure, not "passed: 0/0". A golden
    /// file that is missing, unreadable, not JSON, has no "vectors"/"cases"
    /// array or an empty one is a FAILED line, and so is a malformed entry.
    /// The release gates (win/build/package.ps1, the CI windows job) look
    /// only at the exit code and the word FAILED, so an emptied or truncated
    /// golden file must not get through them as a pass - the same inputs fail
    /// macOS --conformance and --selftest-gpus. Every outcome, an unexpected
    /// exception included, still writes protocol-check.txt, so a broken file
    /// reads as FAILED with a reason rather than as "no result".
    ///
    /// Run: "Manta Monitor.exe" --check-protocol
    /// Exit code 0 only when every section passed with at least one case.
    /// </summary>
    public static class ProtocolCheck
    {
        public static int Run()
        {
            var js = new JavaScriptSerializer();
            var report = new StringBuilder();
            int failed = 0;

            failed += Section(report, "protocol conformance", () => CheckEncoder(js, report));
            report.AppendLine();
            failed += Section(report, "gpu selection", () => CheckGpuSelection(js, report));
            report.AppendLine();
            failed += Section(report, "vram source", () => CheckVramSources(report));
            report.AppendLine();
            failed += Section(report, "poll rate", () => CheckPollMs(js, report));
            report.AppendLine();
            failed += Section(report, "gpu power", () => CheckGpuPower(report));
            report.AppendLine();
            failed += Section(report, "settings", () => CheckSettings(js, report));
            report.AppendLine();
            failed += Section(report, "readings, not display values", () => CheckReadingsNotDisplay(report));
            report.AppendLine();
            failed += Section(report, "sample to frame", () => CheckSampleToFrame(js, report));

            Console.WriteLine(report.ToString());
            // A WinExe has no reliable stdout, so leave the result on disk too.
            try
            {
                File.WriteAllText(AppPaths.InData("protocol-check.txt"), report.ToString());
            }
            catch { }

            return failed == 0 ? 0 : 1;
        }

        /// <summary>
        /// One section of the report, fenced: a check that throws becomes a
        /// FAILED line and a failure count instead of an unhandled exception,
        /// which would leave no result file and skip the sections after it.
        /// </summary>
        private static int Section(StringBuilder report, string title, Func<int> check)
        {
            try
            {
                return check();
            }
            catch (Exception ex)
            {
                report.AppendLine();
                report.AppendLine(title + " FAILED: " + Describe(ex));
                return 1;
            }
        }

        /// <summary>
        /// SysmonEncoder against protocol/test-vectors.json. Returns the
        /// failure count; a file with no vectors to check counts as one.
        /// </summary>
        private static int CheckEncoder(JavaScriptSerializer js, StringBuilder report)
        {
            var vectors = LoadGolden(js, "test-vectors.json", "vectors", out string why);
            if (vectors == null)
            {
                report.AppendLine("protocol conformance FAILED: " + why);
                return 1;
            }

            int failed = 0;
            for (int n = 0; n < vectors.Length; n++)
            {
                var v = vectors[n] as Dictionary<string, object>;
                string name = Label(v, "vectors[" + n + "]");
                string expect;
                byte[] buf;
                try
                {
                    if (v == null) throw new FormatException("not an object");
                    expect = Need<string>(v, "expect", "a string");
                    buf = SysmonEncoder.Encode(FromVector(Need<Dictionary<string, object>>(v, "snapshot", "an object")));
                }
                catch (Exception ex)
                {
                    failed++;
                    report.AppendLine("  FAIL " + name);
                    report.AppendLine("       malformed vector: " + Describe(ex));
                    continue;
                }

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
                if (v.TryGetValue("why", out var note) && note != null) report.AppendLine("       " + note);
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
            return failed;
        }

        /// <summary>
        /// Adapt a vector's Electron-shaped snapshot to the seven wire values.
        /// The vectors carry absolute GB; the pad wants percentages, so the
        /// ratios are resolved here. This adapter is the only place the two
        /// shapes meet - the encoders must still agree byte for byte.
        /// </summary>
        private static Telemetry FromVector(Dictionary<string, object> s)
        {
            var cpu = Need<Dictionary<string, object>>(s, "cpu", "an object");
            var gpu = Need<Dictionary<string, object>>(s, "gpu", "an object");
            var mem = Need<Dictionary<string, object>>(s, "mem", "an object");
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
            try
            {
                return Convert.ToDouble(d[key], System.Globalization.CultureInfo.InvariantCulture);
            }
            catch (Exception ex) when (ex is FormatException || ex is InvalidCastException || ex is OverflowException)
            {
                throw new FormatException("\"" + key + "\" is not a number");
            }
        }

        /// <summary>
        /// GpuChoice.From + Resolve - the path a saved or clicked mantaGpu
        /// takes in the host - against every case. Returns the failure count;
        /// a file with no cases to check counts as one, so CI cannot pass by
        /// not finding it, or by finding it emptied.
        /// </summary>
        private static int CheckGpuSelection(JavaScriptSerializer js, StringBuilder report)
        {
            var cases = LoadGolden(js, "gpu-selection-vectors.json", "cases", out string why);
            if (cases == null)
            {
                report.AppendLine("gpu selection FAILED: " + why);
                return 1;
            }

            int failed = 0;
            for (int n = 0; n < cases.Length; n++)
            {
                var c = cases[n] as Dictionary<string, object>;
                string name = Label(c, "cases[" + n + "]");
                GpuSelection s;
                int eIndex;
                string eId;
                bool eAuto, eMissing;
                try
                {
                    if (c == null) throw new FormatException("not an object");
                    var ids = new List<string>();
                    var names = new List<string>();
                    foreach (object g in Need<object[]>(c, "gpus", "an array"))
                    {
                        // the id a string, the name a string or null (a GPU with no name)
                        if (!(g is object[] pair) || pair.Length != 2 || !(pair[0] is string)
                            || !(pair[1] == null || pair[1] is string))
                            throw new FormatException("\"gpus\" entry is not an [id, name] pair (id a string, name a string or null)");
                        ids.Add(pair[0] as string);
                        names.Add(pair[1] as string);
                    }
                    c.TryGetValue("choice", out var choice);

                    var e = Need<Dictionary<string, object>>(c, "expect", "an object");
                    eIndex = Need<int>(e, "index", "an integer");
                    if (!e.ContainsKey("id")) throw new FormatException("\"expect.id\" missing");
                    eId = e["id"] as string;
                    eAuto = Need<bool>(e, "auto", "true/false");
                    eMissing = Need<bool>(e, "missing", "true/false");

                    s = GpuChoice.Resolve(ids, names, GpuChoice.From(choice));
                }
                catch (Exception ex)
                {
                    failed++;
                    report.AppendLine("  FAIL " + name);
                    report.AppendLine("       malformed case: " + Describe(ex));
                    continue;
                }

                bool ok = s.Index == eIndex && s.Id == eId && s.Auto == eAuto && s.Missing == eMissing;
                if (ok)
                {
                    report.AppendLine("  ok   " + name);
                    continue;
                }
                failed++;
                report.AppendLine("  FAIL " + name);
                report.AppendLine("       expect index " + eIndex + " id " + (eId ?? "null")
                                  + " auto " + eAuto + " missing " + eMissing);
                report.AppendLine("       got    index " + s.Index + " id " + (s.Id ?? "null")
                                  + " auto " + s.Auto + " missing " + s.Missing);
            }

            report.AppendLine();
            report.AppendLine(failed == 0
                ? "gpu selection passed: " + cases.Length + "/" + cases.Length
                : "gpu selection FAILED: " + failed + "/" + cases.Length);
            return failed;
        }

        /// <summary>
        /// The non-empty array under <paramref name="key"/> in
        /// protocol/<paramref name="file"/>, or null with <paramref name="why"/>
        /// saying why there is nothing to check: the file is missing,
        /// unreadable or not JSON, or the array is absent, not an array, or
        /// empty. Each of those is a failure; none of them is "0/0 passed".
        /// </summary>
        private static object[] LoadGolden(JavaScriptSerializer js, string file, string key, out string why)
        {
            why = null;
            string path = FindProtocolFile(file);
            if (path == null)
            {
                why = "protocol/" + file + " not found";
                return null;
            }

            string text;
            try
            {
                text = File.ReadAllText(path);
            }
            catch (Exception ex)
            {
                why = path + " cannot be read (" + Describe(ex) + ")";
                return null;
            }

            object doc;
            try
            {
                doc = js.DeserializeObject(text);
            }
            catch (Exception ex)
            {
                // JavaScriptSerializer ends its message with " (<pos>): " and
                // then the ENTIRE input; keep the position, drop the echo.
                string msg = System.Text.RegularExpressions.Regex.Replace(
                    Describe(ex), @"\s*\((\d+)\):.*$", " (at character $1)");
                why = path + " is not valid JSON (" + msg + ")";
                return null;
            }

            if (!(doc is Dictionary<string, object> root) || !root.TryGetValue(key, out var raw) || raw == null)
                why = path + " has no \"" + key + "\" array";
            else if (!(raw is object[] items))
                why = path + ": \"" + key + "\" is not an array";
            else if (items.Length == 0)
                why = path + ": \"" + key + "\" array is empty";
            else
                return items;
            return null;
        }

        /// <summary>A required field of a golden-file entry, or a FormatException naming it.</summary>
        private static T Need<T>(Dictionary<string, object> d, string key, string what)
        {
            if (d != null && d.TryGetValue(key, out var x) && x is T t) return t;
            throw new FormatException("\"" + key + "\" missing or not " + what);
        }

        /// <summary>An entry's "name", or its position when it has none.</summary>
        private static string Label(Dictionary<string, object> d, string fallback)
        {
            return d != null && d.TryGetValue("name", out var n) && n is string s && s.Length > 0 ? s : fallback;
        }

        /// <summary>
        /// One line for an exception. A FormatException raised here already
        /// says which field is wrong; anything else keeps its type name and
        /// the frame it was thrown in, since "Object reference not set" alone
        /// says nothing about where (CI has no debugger to ask).
        /// </summary>
        private static string Describe(Exception ex)
        {
            string msg = (ex.Message ?? "").Replace("\r", " ").Replace("\n", " ").Trim();
            if (ex is FormatException) return msg;
            string frame = (ex.StackTrace ?? "").Split('\n').Select(l => l.Trim()).FirstOrDefault(l => l.Length > 0);
            return ex.GetType().Name + ": " + msg + (frame != null ? " [" + frame + "]" : "");
        }

        /// <summary>
        /// HardwareMonitor.DecideVram - which GPUs' VRAM figures are taken from
        /// the library and which from the adapter itself - against machines it
        /// has to get right. Windows-only, so the cases live here rather than
        /// in a shared golden file. Returns the failure count.
        /// </summary>
        private static int CheckVramSources(StringBuilder report)
        {
            Sensors.HardwareMonitor.VramFacts G(string family, double? libTotal, double? libUsed, double? d3dUsed, double? adapter,
                                                bool pool = true, bool d3d = true) =>
                new Sensors.HardwareMonitor.VramFacts
                {
                    Family = family, LibraryHasPool = pool, LibTotal = libTotal, LibUsed = libUsed,
                    HasD3dUsed = d3d, D3dUsed = d3dUsed, AdapterMb = adapter,
                };
            const string Nv = "GpuNvidia", Amd = "GpuAmd", Intel = "GpuIntel";

            var cases = new (string Name, Sensors.HardwareMonitor.VramFacts[] Gpus, string[] Expect)[]
            {
                // XIAO_STUDIO as measured: LHM 0.9.6 reports the 4070's figures
                // on both NVIDIA nodes; the driver registry has each card's own.
                ("4070 SUPER + Radeon iGPU + 3090, library copies the 4070 onto the 3090",
                    new[] { G(Nv, 12282, 2934, 2660, 12282), G(Amd, 512, 13, 13.2, 512), G(Nv, 12282, 2934, 23508, 24576) },
                    new[] { "shared", null, "total" }),
                // The same machine on a poll where the two copies had drifted a
                // few MB apart - the case the old per-poll "twin" test missed.
                ("same, copies drifted apart",
                    new[] { G(Nv, 12282, 2941, 2660, 12282), G(Amd, 512, 13, 13.2, 512), G(Nv, 12282, 2934, 23508, 24576) },
                    new[] { "shared", null, "total" }),
                ("same, DXGI totals only (no registry)",
                    new[] { G(Nv, 12282, 2934, 2660, 11997), G(Amd, 512, 13, 13.2, 486), G(Nv, 12282, 2934, 23508, 24326) },
                    new[] { "shared", null, "total" }),
                ("one NVIDIA card + AMD iGPU: library as-is",
                    new[] { G(Nv, 24576, 23503, 23508, 24576), G(Amd, 512, 13, 13.2, 512) },
                    new[] { (string)null, null }),
                ("Intel iGPU (no pool) + NVIDIA: the iGPU keeps no total",
                    new[] { G(Intel, null, null, 300, 128, pool: false), G(Nv, 8192, 1200, 1150, 8192) },
                    new[] { (string)null, null }),
                ("two identical cards, both nodes reading card A",
                    new[] { G(Nv, 24576, 1000, 1010, 24576), G(Nv, 24576, 1000, 20000, 24576) },
                    new[] { "shared", "used" }),
                ("two NVIDIA cards, one without a D3D sensor keeps the library",
                    new[] { G(Nv, 8192, 1200, 1150, 8192), G(Nv, 8192, 900, null, 8192, d3d: false) },
                    new[] { "shared", null }),
                ("no adapter figure at all: library as-is",
                    new[] { G(Nv, 12282, 2934, 2660, null), G(Nv, 12282, 2934, 23508, null) },
                    new[] { (string)null, null }),
                ("AMD dGPU + AMD iGPU share a library",
                    new[] { G(Amd, 16368, 2100, 2050, 16368), G(Amd, 512, 40, 41, 512) },
                    new[] { "shared", "shared" }),
            };

            int failed = 0;
            foreach (var c in cases)
            {
                var got = Sensors.HardwareMonitor.DecideVram(c.Gpus).Select(v => v.Why).ToArray();
                if (got.SequenceEqual(c.Expect))
                {
                    report.AppendLine("  ok   " + c.Name);
                    continue;
                }
                failed++;
                report.AppendLine("  FAIL " + c.Name);
                report.AppendLine("       expect " + string.Join(", ", c.Expect.Select(x => x ?? "library")));
                report.AppendLine("       got    " + string.Join(", ", got.Select(x => x ?? "library")));
            }
            report.AppendLine();
            report.AppendLine(failed == 0
                ? "vram source passed: " + cases.Length + "/" + cases.Length
                : "vram source FAILED: " + failed + "/" + cases.Length);
            return failed;
        }

        /// <summary>
        /// Settings.PollMs - what a hand-edited "pollMs" in settings.json runs
        /// at - on the values JavaScriptSerializer actually hands it (int,
        /// long, decimal, string, bool, array, object, null), so a value that
        /// would crash the sampling timer or poll back to back cannot come
        /// back unnoticed. The same table as the Linux host's
        /// test_poll_rate_parse, plus numeric strings, which follow macOS.
        /// Windows-only. Returns the failure count.
        /// </summary>
        private static int CheckPollMs(JavaScriptSerializer js, StringBuilder report)
        {
            var cases = new (string Json, int? Expect)[]
            {
                ("1000", 1000), ("2000", 2000), ("2000.7", 2000), ("\"2000\"", 2000), ("\" 500 \"", 500),
                ("250", 250), ("5000", 5000), ("10", 250), ("1", 250), ("0", 250), ("-5", 250),
                ("99999", 5000), ("3600000", 5000), ("99999999999", 5000), ("1e30", 5000),
                ("\"1e3\"", 1000), ("\"fast\"", null), ("\"\"", null), ("true", null), ("false", null),
                ("[1000]", null), ("{}", null), ("null", null), ("\"NaN\"", null), ("\"Infinity\"", null),
            };

            int failed = 0;
            foreach (var c in cases)
            {
                object v = ((Dictionary<string, object>)js.DeserializeObject("{\"p\":" + c.Json + "}"))["p"];
                var got = Settings.PollMs(v);
                if (got == c.Expect)
                {
                    report.AppendLine("  ok   " + c.Json + " -> " + (got?.ToString() ?? "not a number"));
                    continue;
                }
                failed++;
                report.AppendLine("  FAIL " + c.Json + " (" + (v?.GetType().Name ?? "null") + ")  expect " +
                                  (c.Expect?.ToString() ?? "not a number") + "  got " + (got?.ToString() ?? "not a number"));
            }
            report.AppendLine();
            report.AppendLine(failed == 0
                ? "poll rate passed: " + cases.Length + "/" + cases.Length
                : "poll rate FAILED: " + failed + "/" + cases.Length);
            return failed;
        }

        /// <summary>
        /// HardwareMonitor.PickGpuPower - which power sensor a GPU's "power"
        /// comes from - on the sensor sets LibreHardwareMonitor gives real
        /// cards. Above all, that an AMD APU's "GPU Core" and "GPU SoC" rails
        /// are never shown as its power: PickGpuPower has the measurements.
        /// Windows-only. Returns the failure count.
        /// </summary>
        private static int CheckGpuPower(StringBuilder report)
        {
            (string, double?) P(string name, double? w) => (name, w);
            var cases = new (string Name, (string Name, double? Value)[] Sensors, string ExpectName, double? ExpectW)[]
            {
                // XIAO_STUDIO as measured (--sensors, unelevated).
                ("RTX 3090: GPU Package", new[] { P("GPU Package", 279.848) }, "GPU Package", 279.848),
                ("Radeon iGPU (Ryzen 7000), core rail at an impossible 60 W: none",
                    new[] { P("GPU Core", 60), P("GPU SoC", 18) }, null, null),
                ("same iGPU, core rail at a plausible-looking 3 W: still none",
                    new[] { P("GPU Core", 3), P("GPU SoC", 18) }, null, null),
                ("AMD dGPU: GPU PPT, not GPU Core",
                    new[] { P("GPU Core", 150), P("GPU PPT", 220), P("GPU SoC", 20) }, "GPU PPT", 220),
                ("AMD dGPU: GPU Package first",
                    new[] { P("GPU Core", 150), P("GPU PPT", 220), P("GPU SoC", 20), P("GPU Package", 240) }, "GPU Package", 240),
                ("Intel iGPU: GPU Power", new[] { P("GPU Power", 4.2) }, "GPU Power", 4.2),
                ("package reading 0 is no reading, not a cue for the core rail",
                    new[] { P("GPU Package", 0), P("GPU Core", 30) }, null, null),
                ("rails of unknown meaning alone: none",
                    new[] { P("GPU SoC", 18), P("GPU Memory", 9) }, null, null),
                ("null readings: none", new[] { P("GPU Package", null), P("GPU PPT", null) }, null, null),
                ("no power sensors: none", new (string, double?)[0], null, null),
            };

            int failed = 0;
            foreach (var c in cases)
            {
                var got = Sensors.HardwareMonitor.PickGpuPower(c.Sensors);
                if (got.Name == c.ExpectName && got.Watts == c.ExpectW)
                {
                    report.AppendLine("  ok   " + c.Name);
                    continue;
                }
                failed++;
                report.AppendLine("  FAIL " + c.Name);
                report.AppendLine("       expect " + (c.ExpectName ?? "none") + " " + (c.ExpectW?.ToString() ?? "null"));
                report.AppendLine("       got    " + (got.Name ?? "none") + " " + (got.Watts?.ToString() ?? "null"));
            }
            report.AppendLine();
            report.AppendLine(failed == 0
                ? "gpu power passed: " + cases.Length + "/" + cases.Length
                : "gpu power FAILED: " + failed + "/" + cases.Length);
            return failed;
        }

        /// <summary>
        /// Settings - how settings.json is read and when it may be written.
        ///
        /// First the nested blocks (theme, menubar, panel) on hand-edited
        /// values: a block that is not an object, or a field whose JSON type
        /// differs from its default's, keeps the default, as on Linux
        /// (settings.py _merge_nested), so it never reaches the panel.
        ///
        /// Then three real files in a temp folder: a busy settings.json (held
        /// open with no sharing, as an antivirus scan or a sync tool can at
        /// startup) must come through byte for byte, a change made after it
        /// is released included; a corrupt one is kept as .corrupt and then
        /// replaced; a good one loads. Windows-only. Returns the failure count.
        /// </summary>
        private static int CheckSettings(JavaScriptSerializer js, StringBuilder report)
        {
            const string Theme = "{\"base\":\"oceanic\",\"accent\":\"lime\"}";
            const string Menubar = "{\"metrics\":[\"cpu\"],\"graph\":\"levels\",\"text\":true,\"ticks\":true}";
            const string Panel = "{\"pinned\":false}";
            var merge = new (string Json, string Key, string Expect)[]
            {
                ("{\"theme\":\"white\"}", "theme", Theme),
                ("{\"theme\":[\"white\"]}", "theme", Theme),
                ("{\"theme\":null}", "theme", Theme),
                ("{\"theme\":{\"base\":\"white\"}}", "theme", "{\"base\":\"white\",\"accent\":\"lime\"}"),
                ("{\"theme\":{\"base\":[\"white\"],\"accent\":\"red\"}}", "theme", "{\"base\":\"oceanic\",\"accent\":\"red\"}"),
                ("{\"theme\":{\"accent\":null}}", "theme", Theme),
                ("{\"theme\":{\"accent\":7}}", "theme", Theme),
                ("{\"theme\":{\"base\":\"white\",\"extra\":5}}", "theme", "{\"base\":\"white\",\"accent\":\"lime\",\"extra\":5}"),
                ("{\"menubar\":\"cpu\"}", "menubar", Menubar),
                ("{\"menubar\":{\"metrics\":\"cpu\"}}", "menubar", Menubar),
                ("{\"menubar\":{\"graph\":1,\"text\":\"yes\"}}", "menubar", Menubar),
                ("{\"menubar\":{\"metrics\":[\"gpu\",\"ram\"],\"graph\":\"bars\",\"text\":false,\"ticks\":false}}", "menubar",
                    "{\"metrics\":[\"gpu\",\"ram\"],\"graph\":\"bars\",\"text\":false,\"ticks\":false}"),
                ("{\"panel\":5}", "panel", Panel),
                ("{\"panel\":{\"pinned\":1}}", "panel", Panel),
                ("{\"panel\":{\"pinned\":\"true\"}}", "panel", Panel),
                ("{\"panel\":{\"pinned\":true,\"x\":10,\"y\":-20}}", "panel", "{\"pinned\":true,\"x\":10,\"y\":-20}"),
                // No default to compare with: kept, and RestorePanelPlacement checks it.
                ("{\"panel\":{\"x\":\"left\"}}", "panel", "{\"pinned\":false,\"x\":\"left\"}"),
            };

            int failed = 0, total = 0;
            foreach (var c in merge)
            {
                total++;
                var saved = (Dictionary<string, object>)js.DeserializeObject(c.Json);
                string got = js.Serialize(Settings.FromSaved(saved)[c.Key]);
                if (got == c.Expect)
                {
                    report.AppendLine("  ok   " + c.Json + " -> " + c.Key + " " + got);
                    continue;
                }
                failed++;
                report.AppendLine("  FAIL " + c.Json);
                report.AppendLine("       expect " + c.Key + " " + c.Expect);
                report.AppendLine("       got    " + c.Key + " " + got);
            }

            string dir = Path.Combine(Path.GetTempPath(), "manta-settings-check-" + Guid.NewGuid().ToString("N"));
            try
            {
                Directory.CreateDirectory(dir);
                string file = Path.Combine(dir, "settings.json");
                const string Saved = "{\"mode\":\"full\",\"theme\":{\"base\":\"white\",\"accent\":\"red\"}," +
                                     "\"mantaGpu\":{\"id\":\"/gpu-nvidia/0\",\"name\":\"NVIDIA GeForce RTX 3090\"}}";

                void Case(string name, Func<string> run)
                {
                    total++;
                    foreach (var f in Directory.GetFiles(dir)) File.Delete(f);
                    string why;
                    try { why = run(); }
                    catch (Exception ex) { why = Describe(ex); }
                    if (why == null) { report.AppendLine("  ok   " + name); return; }
                    failed++;
                    report.AppendLine("  FAIL " + name);
                    report.AppendLine("       " + why);
                }

                Case("settings.json busy at startup: defaults, and never written that session", () =>
                {
                    File.WriteAllText(file, Saved);
                    byte[] before = File.ReadAllBytes(file);
                    Settings s;
                    using (new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.None))
                    {
                        s = new Settings(file);
                        s.Set("mode", "compact");
                    }
                    // The case that lost the user's settings: a change made
                    // after the other process let go.
                    s.Set("mantaGpu", null);
                    if (!s.Unreadable) return "not flagged as unreadable";
                    if (s.Get<string>("mode") != "compact") return "the in-session change was not kept";
                    if (!File.ReadAllBytes(file).SequenceEqual(before)) return "settings.json was rewritten: " + File.ReadAllText(file);
                    var extra = Directory.GetFiles(dir).Select(Path.GetFileName).Where(n => n != "settings.json").ToArray();
                    return extra.Length == 0 ? null : "left behind: " + string.Join(", ", extra);
                });

                Case("corrupt settings.json: kept as .corrupt, defaults, then saved", () =>
                {
                    File.WriteAllText(file, "{\"mode\":\"full\",");
                    byte[] before = File.ReadAllBytes(file);
                    var s = new Settings(file);
                    if (s.Unreadable) return "a parse error was taken for a busy file";
                    if (s.Get<string>("mode") != "compact") return "not on defaults";
                    if (!File.Exists(file + ".corrupt") || !File.ReadAllBytes(file + ".corrupt").SequenceEqual(before))
                        return "no exact .corrupt copy";
                    s.Set("mode", "full");
                    var back = js.DeserializeObject(File.ReadAllText(file)) as Dictionary<string, object>;
                    return back != null && back.TryGetValue("mode", out var m) && (m as string) == "full" ? null : "the change was not saved";
                });

                Case("good settings.json: loaded", () =>
                {
                    File.WriteAllText(file, Saved);
                    var s = new Settings(file);
                    if (s.Unreadable) return "flagged as unreadable";
                    var gpu = GpuChoice.From(s.Get<object>("mantaGpu"));
                    return s.Get<string>("mode") == "full" && s.Accent() == "red" && gpu != null && gpu.Id == "/gpu-nvidia/0"
                        ? null : "loaded " + js.Serialize(s.All());
                });
            }
            finally
            {
                try { Directory.Delete(dir, true); } catch { }
            }

            report.AppendLine();
            report.AppendLine(failed == 0
                ? "settings passed: " + total + "/" + total
                : "settings FAILED: " + failed + "/" + total);
            return failed;
        }

        /// <summary>
        /// HardwareMonitor.BuildTelemetry - which values the pad's bytes are
        /// encoded from - against protocol/sysmon-v1.md section 3, rule 6: the
        /// readings, not the snapshot's display values. The golden vectors
        /// test the encoder on the values they list; this tests the function
        /// that turns one GPU's and the CPU's and RAM's readings into the
        /// encoder's input. Which readings a poll hands it - the sent GPU's,
        /// unrounded - is checked by "sample to frame" (CheckSampleToFrame).
        ///
        /// Each case but the last is a reading that the snapshot's 0.1
        /// rounding (HardwareMonitor.R1) moves to another byte, so a change
        /// that fed the panel's values to the pad fails here. Its second frame
        /// is what that would send, checked too, so a case cannot quietly stop
        /// telling the two apart. Windows-only. Returns the failure count.
        /// </summary>
        private static int CheckReadingsNotDisplay(StringBuilder report)
        {
            // One GPU's readings as ReadGpu makes them, VRAM in GB from MB. The
            // hot spot is kept apart from the temperature, so byte 9 shows which
            // one was sent.
            Sensors.HardwareMonitor.GpuRead G(double load, double temp, double usedMb, double totalMb) =>
                new Sensors.HardwareMonitor.GpuRead
                {
                    Load = load, Temp = temp, Hotspot = temp + 15, Power = 200, Clock = 2.5,
                    VramUsed = usedMb / 1024.0, VramTotal = totalMb / 1024.0,
                };
            var card = G(35, 52, 6144, 12288);   // 6.0 of 12.0 GB: 50% either way
            var cases = new (string Name, Sensors.HardwareMonitor.GpuRead Gpu, double? CpuLoad, double? CpuTemp,
                             double? MemUsed, double? MemAvail, string Expect, string Shown)[]
            {
                // Modelled on XIAO_STUDIO's Radeon iGPU and its 512 MB carve-out.
                ("Radeon iGPU sent, 19 MB used of its 512 MB carve-out: VRAM 4, not 0 (no data)",
                    G(3, 41, 19, 512), 12, null, 34, 29,
                    "f1 01 01 0c 03 36 04 00 00 29", "f1 01 01 0c 03 36 00 00 00 29"),
                // Modelled on XIAO_STUDIO's RTX 4070 SUPER: shows 3.4 of 12.0 GB.
                ("RTX 4070 SUPER sent, 3511 of 12282 MB: VRAM 29, not 28",
                    G(35, 52, 3511, 12282), 12, null, 34, 29,
                    "f1 01 01 0c 23 36 1d 00 00 34", "f1 01 01 0c 23 36 1c 00 00 34"),
                ("CPU load 63.46 (shows 63.5): 63, not 64",
                    card, 63.46, null, 34, 29,
                    "f1 01 01 3f 23 36 32 00 00 34", "f1 01 01 40 23 36 32 00 00 34"),
                ("RAM 34.44 of 63.16 GB (shows 34.4 of 63.2): 55, not 54",
                    card, 12, null, 34.44, 28.72,
                    "f1 01 01 0c 23 37 32 00 00 34", "f1 01 01 0c 23 36 32 00 00 34"),
                ("GPU load 49.46 (shows 49.5): 49, not 50",
                    G(49.46, 52, 6144, 12288), 12, null, 34, 29,
                    "f1 01 01 0c 31 36 32 00 00 34", "f1 01 01 0c 32 36 32 00 00 34"),
                ("CPU temperature 71.46 C (shows 71.5): 71, not 72",
                    card, 12, 71.46, 34, 29,
                    "f1 01 01 0c 23 36 32 47 00 34", "f1 01 01 0c 23 36 32 48 00 34"),
                ("GPU temperature 64.46 C (shows 64.5): 64, not 65",
                    G(35, 64.46, 6144, 12288), 12, null, 34, 29,
                    "f1 01 01 0c 23 36 32 00 00 40", "f1 01 01 0c 23 36 32 00 00 41"),
                ("no GPU to send: bytes 4, 6 and 9 are 0 (no data)",
                    null, 12, null, 34, 29,
                    "f1 01 01 0c 00 36 00 00 00 00", "f1 01 01 0c 00 36 00 00 00 00"),
            };

            string Head(Telemetry t) => string.Join(" ", SysmonEncoder.Encode(t).Take(10).Select(b => b.ToString("x2")));
            double? R1(double? v) => Sensors.HardwareMonitor.R1(v);

            int failed = 0;
            foreach (var c in cases)
            {
                string got = Head(Sensors.HardwareMonitor.BuildTelemetry(c.Gpu, c.CpuLoad, c.CpuTemp, c.MemUsed, c.MemAvail));
                // What a host that encoded its snapshot would send: the same
                // readings as the panel gets them - cpu.load, cpu.temp,
                // mem.used / mem.total, and the sent gpu's load, temp,
                // vramUsed / vramTotal.
                string shown = Head(new Telemetry
                {
                    CpuLoad = R1(c.CpuLoad),
                    GpuLoad = R1(c.Gpu?.Load),
                    RamPct  = SysmonEncoder.Pct(R1(c.MemUsed), R1(c.MemUsed + c.MemAvail)),
                    VramPct = SysmonEncoder.Pct(R1(c.Gpu?.VramUsed), R1(c.Gpu?.VramTotal)),
                    CpuTemp = R1(c.CpuTemp),
                    GpuTemp = R1(c.Gpu?.Temp),
                });
                if (got == c.Expect && shown == c.Shown)
                {
                    report.AppendLine("  ok   " + c.Name);
                    continue;
                }
                failed++;
                report.AppendLine("  FAIL " + c.Name);
                if (got != c.Expect)
                {
                    report.AppendLine("       expect  " + c.Expect);
                    report.AppendLine("       got     " + got + (got == shown ? "  (the display values' frame)" : ""));
                }
                if (shown != c.Shown)
                    report.AppendLine("       the display values give " + shown + ", not " + c.Shown + ": fix the case");
            }
            report.AppendLine();
            report.AppendLine(failed == 0
                ? "readings, not display values passed: " + cases.Length + "/" + cases.Length
                : "readings, not display values FAILED: " + failed + "/" + cases.Length);
            return failed;
        }

        /// <summary>
        /// HardwareMonitor.Compose - the path Snapshot takes from one poll's
        /// readings to the frame the pad gets and the snapshot's GPU part -
        /// on XIAO_STUDIO's three GPUs. protocol/sysmon-v1.md section 3, rule
        /// 6 asks every host that rounds its snapshot to test exactly this,
        /// "from a sample to the frame it would send": that the frame is the
        /// encoding of the readings of the GPU gpuSel names, not gpus[0]'s,
        /// with nothing rounded on the way.
        ///
        /// Each case checks the frame; that gpuSel picks the expected card;
        /// that snapshot.gpu is that very gpus[] entry and names the same card
        /// as host.gpuName; and the frame the snapshot's own display values
        /// would give (GPU fields from Compose's entry, CPU and RAM rounded as
        /// Snapshot rounds them), which must differ, so a case cannot quietly
        /// stop telling the two apart. Not covered: the sensor reads that
        /// make the sample (ReadGpu, Val) and Snapshot's one call that hands
        /// them to Compose, which need LibreHardwareMonitor's hardware.
        /// Windows-only. Returns the failure count.
        /// </summary>
        private static int CheckSampleToFrame(JavaScriptSerializer js, StringBuilder report)
        {
            Sensors.GpuSlot S(string id, string name, string vendor, bool integrated) =>
                new Sensors.GpuSlot { Id = id, Name = name, Vendor = vendor, Integrated = integrated };
            // As ReadGpu makes them: unrounded, VRAM in GB from MB.
            Sensors.HardwareMonitor.GpuRead G(double load, double temp, double usedMb, double totalMb) =>
                new Sensors.HardwareMonitor.GpuRead
                {
                    Load = load, Temp = temp, Hotspot = temp + 15, Power = 100, Clock = 2.1,
                    VramUsed = usedMb / 1024.0, VramTotal = totalMb / 1024.0,
                };
            GpuChoice C(string id, string name) =>
                GpuChoice.From(new Dictionary<string, object> { { "id", id }, { "name", name } });

            const string Rtx4070 = "NVIDIA GeForce RTX 4070 SUPER", Radeon = "AMD Radeon(TM) Graphics", Rtx3090 = "NVIDIA GeForce RTX 3090";
            // XIAO_STUDIO in DXGI order. Each card's readings give other bytes.
            var slots = new[]
            {
                S("/gpu-nvidia/1", Rtx4070, "nvidia", false),
                S("/gpu-amd/0", Radeon, "amd", true),
                S("/gpu-nvidia/0", Rtx3090, "nvidia", false),
            };
            var reads = new[]
            {
                G(61.2, 49.3, 3511, 12282),    // shows 3.4 of 12.0 GB: VRAM 29, shown 28
                G(3, 41, 20, 512),             // the 512 MB carve-out, shows 0.0 of 0.5 GB: VRAM 4, shown 0 (no data)
                G(49.46, 29.46, 23508, 24576), // load and temperature shown as 49.5 and 29.5: 49 and 29, shown 50 and 30
            };
            // The same CPU and RAM sample in every case: CPU load 63.46 (shows
            // 63.5: 63, not 64), 71.46 C (shows 71.5: 71, not 72), RAM 34.44
            // of 63.16 GB (shows 34.4 of 63.2: 55, not 54).
            const double CpuLoad = 63.46, CpuTemp = 71.46, MemUsed = 34.44, MemAvail = 28.72;
            var none = new Sensors.GpuSlot[0];

            var cases = new (string Name, Sensors.GpuSlot[] Slots, GpuChoice Choice,
                             int Index, string Id, bool Auto, bool Missing, string Expect, string Shown)[]
            {
                ("Radeon iGPU picked (gpus[1]), 20 MB of its 512 MB used: VRAM 4, not 0 (no data)",
                    slots, C("/gpu-amd/0", Radeon), 1, "/gpu-amd/0", false, false,
                    "f1 01 01 3f 03 37 04 47 00 29", "f1 01 01 40 03 36 00 48 00 29"),
                ("RTX 3090 picked (gpus[2]): its bytes, not gpus[0]'s",
                    slots, C("/gpu-nvidia/0", Rtx3090), 2, "/gpu-nvidia/0", false, false,
                    "f1 01 01 3f 31 37 60 47 00 1d", "f1 01 01 40 32 36 60 48 00 1e"),
                ("RTX 3090 saved under the id the 4070 has now: found by name, gpus[2]",
                    slots, C("/gpu-nvidia/1", Rtx3090), 2, "/gpu-nvidia/0", false, false,
                    "f1 01 01 3f 31 37 60 47 00 1d", "f1 01 01 40 32 36 60 48 00 1e"),
                ("Auto: gpus[0], the RTX 4070 SUPER",
                    slots, null, 0, "/gpu-nvidia/1", true, false,
                    "f1 01 01 3f 3d 37 1d 47 00 31", "f1 01 01 40 3d 36 1c 48 00 31"),
                ("saved GPU not found: gpus[0] sent, the choice kept",
                    slots, C("/gpu-nvidia/2", "NVIDIA GeForce RTX 5090"), 0, "/gpu-nvidia/1", false, true,
                    "f1 01 01 3f 3d 37 1d 47 00 31", "f1 01 01 40 3d 36 1c 48 00 31"),
                ("no GPU: gpu all null, bytes 4, 6 and 9 are 0 (no data)",
                    none, C("/gpu-amd/0", Radeon), -1, null, false, false,
                    "f1 01 01 3f 00 37 00 47 00 00", "f1 01 01 40 00 36 00 48 00 00"),
            };

            string Head(Telemetry t) => string.Join(" ", SysmonEncoder.Encode(t).Take(10).Select(b => b.ToString("x2")));
            double? R1(double? v) => Sensors.HardwareMonitor.R1(v);
            // A snapshot entry as the panel gets it: through the serializer.
            Dictionary<string, object> Json(object o) => (Dictionary<string, object>)js.DeserializeObject(js.Serialize(o));

            int failed = 0;
            foreach (var c in cases)
            {
                var poll = Sensors.HardwareMonitor.Compose(c.Slots, reads.Take(c.Slots.Length).ToList(), c.Choice,
                                                           CpuLoad, CpuTemp, MemUsed, MemAvail);
                var sel = poll.Sel;
                var gpu = Json(poll.Gpu);
                string got = Head(poll.Telemetry);
                // What a host that encoded its snapshot would send: the sent
                // gpu entry's load, temp, vramUsed / vramTotal, and cpu.load,
                // cpu.temp, mem.used / mem.total as Snapshot rounds them.
                string shown = Head(new Telemetry
                {
                    CpuLoad = R1(CpuLoad),
                    GpuLoad = Num(gpu, "load"),
                    RamPct  = SysmonEncoder.Pct(R1(MemUsed), R1(MemUsed + MemAvail)),
                    VramPct = SysmonEncoder.Pct(Num(gpu, "vramUsed"), Num(gpu, "vramTotal")),
                    CpuTemp = R1(CpuTemp),
                    GpuTemp = Num(gpu, "temp"),
                });

                var problems = new List<string>();
                if (got != c.Expect)
                {
                    problems.Add("expect  " + c.Expect);
                    problems.Add("got     " + got + (got == shown ? "  (the display values' frame)" : ""));
                }
                if (sel.Index != c.Index || sel.Id != c.Id || sel.Auto != c.Auto || sel.Missing != c.Missing)
                {
                    problems.Add("gpuSel expect index " + c.Index + " id " + (c.Id ?? "null") + " auto " + c.Auto + " missing " + c.Missing);
                    problems.Add("gpuSel got    index " + sel.Index + " id " + (sel.Id ?? "null") + " auto " + sel.Auto + " missing " + sel.Missing);
                }
                var ids = poll.Gpus.Select(g => Json(g)["id"] as string).ToArray();
                if (!ids.SequenceEqual(c.Slots.Select(s => s.Id)))
                    problems.Add("gpus: expect " + string.Join(", ", c.Slots.Select(s => s.Id)) + " in that order, got " + string.Join(", ", ids));
                string want = c.Index >= 0 ? c.Slots[c.Index].Name : null;
                int before = problems.Count;
                if (sel.Index >= 0 && (sel.Index >= poll.Gpus.Length || !ReferenceEquals(poll.Gpu, poll.Gpus[sel.Index])))
                    problems.Add("gpu is not the gpus[] entry gpuSel points at");
                if (gpu["id"] as string != sel.Id || gpu["name"] as string != want || poll.GpuName != want)
                    problems.Add("gpu " + (gpu["id"] ?? "null") + " \"" + (gpu["name"] ?? "null") + "\", host.gpuName \"" +
                                 (poll.GpuName ?? "null") + "\": expect " + (sel.Id ?? "null") + " \"" + (want ?? "null") + "\" in both");
                // Only a right entry says anything about the case itself.
                if (problems.Count == before && shown != c.Shown)
                    problems.Add("the display values give " + shown + ", not " + c.Shown + ": fix the case");

                if (problems.Count == 0)
                {
                    report.AppendLine("  ok   " + c.Name);
                    continue;
                }
                failed++;
                report.AppendLine("  FAIL " + c.Name);
                foreach (var p in problems) report.AppendLine("       " + p);
            }
            report.AppendLine();
            report.AppendLine(failed == 0
                ? "sample to frame passed: " + cases.Length + "/" + cases.Length
                : "sample to frame FAILED: " + failed + "/" + cases.Length);
            return failed;
        }

        /// <summary>Walk up from the exe to find a file in the repo's protocol/ directory.</summary>
        private static string FindProtocolFile(string name)
        {
            var dir = new DirectoryInfo(AppDomain.CurrentDomain.BaseDirectory);
            for (int i = 0; i < 8 && dir != null; i++, dir = dir.Parent)
            {
                string p = Path.Combine(dir.FullName, "protocol", name);
                if (File.Exists(p)) return p;
            }
            return null;
        }
    }
}
