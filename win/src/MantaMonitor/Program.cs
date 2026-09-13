using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using MantaMonitor.Sensors;

namespace MantaMonitor
{
    internal static class Program
    {
        private static NotifyIcon _tray;
        private static PanelForm _panel;
        private static Bridge _bridge;
        private static readonly System.Collections.Generic.List<double> TrayHist =
            new System.Collections.Generic.List<double>();

        private static HardwareMonitor _hw;
        private static object _latest;
        private static bool _screenshot;
        private static bool _sim;

        [STAThread]
        private static void Main(string[] args)
        {
            _screenshot = args.Contains("--screenshot");
            _sim = args.Contains("--sim");

            if (args.Contains("--sensors"))
            {
                var hw = new HardwareMonitor();
                hw.Open();
                System.Threading.Thread.Sleep(1200);   // let rate sensors settle
                hw.Snapshot();
                // A WinExe has no reliable stdout, so write the dump to a
                // file next to the exe. Doubles as a support artefact.
                var dumpPath = System.IO.Path.Combine(
                    System.IO.Path.GetDirectoryName(Application.ExecutablePath) ?? ".", "sensors.txt");
                System.IO.File.WriteAllText(dumpPath, hw.Dump());
                Console.WriteLine(dumpPath);
                hw.Dispose();
                return;
            }

            using (var mutex = new Mutex(true, "Genki.MantaMonitor.SingleInstance", out bool first))
            {
                if (!first) return;

                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);
                Log.Init();

                if (!_sim)
                {
                    _hw = new HardwareMonitor();
                    _hw.Open();
                }

                _bridge = new Bridge();
                _panel = new PanelForm();
                _bridge.Send = json => _panel.Post(json);
                _bridge.OnInit = BuildInit;
                _bridge.OnSet = (k, v) => { Log.Info("set " + k + " = " + v); return null; };
                _bridge.OnResize = h => _panel.SetContentHeight(h);

                _tray = new NotifyIcon
                {
                    Icon = TrayIcon.Render(TrayHist, "lime", false, false),
                    Text = "Manta Monitor",
                    Visible = true,
                };
                _tray.MouseClick += (s, e) => { if (e.Button == MouseButtons.Left) TogglePanel(); };
                var menu = new ContextMenuStrip();
                menu.Items.Add("Open panel", null, (s, e) => TogglePanel());
                menu.Items.Add(new ToolStripSeparator());
                menu.Items.Add("Quit Manta Monitor", null, (s, e) => { _tray.Visible = false; Application.Exit(); });
                Application.ApplicationExit += (s, e) => _hw?.Dispose();
                _tray.ContextMenuStrip = menu;

                string uiRoot = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "ui");
                Log.Info("ui root: " + uiRoot + " exists=" + Directory.Exists(uiRoot));
                Log.Info("panel dpi=" + _panel.DeviceDpi + " size=" + _panel.Width + "x" + _panel.Height);

                _panel.Shown += async (s, e) => await StartAsync(uiRoot);
                _panel.Deactivated2 += () => { if (!_screenshot) _panel.Hide(); };

                if (_screenshot) { _panel.Location = new Point(60, 60); _panel.Show(); }
                Application.Run();
            }
        }

        private static async Task StartAsync(string uiRoot)
        {
            try
            {
                await _panel.InitAsync(uiRoot, _bridge);
                Log.Info("webview ready");

                var timer = new System.Windows.Forms.Timer { Interval = 1000 };
                timer.Tick += (s, e) => Tick();
                timer.Start();
                Tick();

                if (_screenshot) await ScreenshotRunAsync();
            }
            catch (Exception ex)
            {
                Log.Error("startup failed: " + ex);
                // The single most likely failure on someone else's machine.
                // WebView2 ships with Windows 11 and reached most Windows 10
                // boxes via Windows Update, but "most" is not "all", and a raw
                // COM HRESULT here would be unactionable.
                if (IsWebView2Missing(ex))
                {
                    var r = MessageBox.Show(
                        "Manta Monitor needs the Microsoft Edge WebView2 runtime, which is not installed on this PC." + Environment.NewLine + Environment.NewLine +
                        "It is a free Microsoft component, already present on Windows 11 and most Windows 10 machines." + Environment.NewLine + Environment.NewLine +
                        "Open the download page now?",
                        "Manta Monitor", MessageBoxButtons.YesNo, MessageBoxIcon.Warning);
                    if (r == DialogResult.Yes)
                    {
                        try { System.Diagnostics.Process.Start("https://go.microsoft.com/fwlink/p/?LinkId=2124703"); }
                        catch (Exception e2) { Log.Warn("could not open download page: " + e2.Message); }
                    }
                }
                else
                {
                    MessageBox.Show("Manta Monitor could not start its panel." + Environment.NewLine + Environment.NewLine + ex.Message +
                                    Environment.NewLine + Environment.NewLine + "Log: " + (Log.Path ?? "(none)"),
                                    "Manta Monitor", MessageBoxButtons.OK, MessageBoxIcon.Error);
                }
                Application.Exit();
            }
        }

        /// <summary>
        /// Is this failure "the WebView2 runtime is not installed"? The SDK
        /// surfaces it as WebView2RuntimeNotFoundException, but that type is not
        /// present in every SDK version, so match defensively by name and
        /// HRESULT rather than catching a type that may not exist.
        /// </summary>
        private static bool IsWebView2Missing(Exception ex)
        {
            for (var e = ex; e != null; e = e.InnerException)
            {
                if (e.GetType().Name.IndexOf("WebView2RuntimeNotFound", StringComparison.OrdinalIgnoreCase) >= 0)
                    return true;
                var com = e as System.Runtime.InteropServices.COMException;
                if (com != null && (uint)com.HResult == 0x80070002) return true;
                if (e.Message.IndexOf("WebView2", StringComparison.OrdinalIgnoreCase) >= 0 &&
                    e.Message.IndexOf("not", StringComparison.OrdinalIgnoreCase) >= 0)
                    return true;
            }
            return false;
        }


        private static void Tick()
        {
            object snap = null;
            double cpuLoad = 0;

            if (_hw != null)
            {
                snap = _hw.Snapshot();
                cpuLoad = ReadCpuLoad(snap);
            }
            if (snap == null)
            {
                snap = MockSensors.Next();
                cpuLoad = MockSensors.LastCpu;
            }

            _latest = snap;
            TrayHist.Add(cpuLoad);
            while (TrayHist.Count > 8) TrayHist.RemoveAt(0);
            _tray.Icon = TrayIcon.Render(TrayHist, "lime", false, false);
            _tray.Text = TrayTooltip(snap);
            _bridge.Emit("sample", snap);
        }

        /// <summary>cpu.load off an anonymous type, without dragging in dynamic.</summary>
        private static double ReadCpuLoad(object snap)
        {
            if (snap == null) return 0;
            var cpu = snap.GetType().GetProperty("cpu")?.GetValue(snap);
            var load = cpu?.GetType().GetProperty("load")?.GetValue(cpu) as double?;
            return load ?? 0;
        }

        private static string TrayTooltip(object snap)
        {
            try
            {
                var cpu = snap.GetType().GetProperty("cpu")?.GetValue(snap);
                var temp = cpu?.GetType().GetProperty("temp")?.GetValue(cpu) as double?;
                var load = cpu?.GetType().GetProperty("load")?.GetValue(cpu) as double?;
                // NotifyIcon.Text is capped at 63 characters.
                return "Manta Monitor  CPU " +
                       (load.HasValue ? Math.Round(load.Value) + "%" : "--") + "  " +
                       (temp.HasValue ? Math.Round(temp.Value) + "°C" : "-- (no driver)");
            }
            catch { return "Manta Monitor"; }
        }

        private static object BuildInit() => new
        {
            settings = new
            {
                mode = "compact",
                pollMs = 1000,
                send = false,
                theme = new { @base = "oceanic", accent = "lime" },
                launchAtLogin = false,
            },
            simulated = _hw == null,
            platform = "win32",
            link = new { armed = false, connected = false, count = 0, hid = true },
            launchAtLogin = false,
            latest = _latest ?? (_hw != null ? _hw.Snapshot() : MockSensors.Next()),
        };

        private static void TogglePanel()
        {
            if (_panel.Visible) { _panel.Hide(); return; }
            var screen = Screen.FromPoint(Cursor.Position);
            var tray = new Rectangle(Cursor.Position.X - 12, screen.WorkingArea.Bottom, 24, 24);
            _panel.PlaceNear(tray, screen.WorkingArea);
            _panel.Show();
            _panel.Activate();
        }

        // Mirrors the Electron build's --screenshot self-check: capture all
        // three views from the real on-screen window (so the region clipping
        // and notch are in the image, not just the web content) and exit.
        private static async Task ScreenshotRunAsync()
        {
            string outDir = Environment.GetEnvironmentVariable("MANTA_SHOT_DIR")
                            ?? Path.GetTempPath();
            Directory.CreateDirectory(outDir);

            async Task Shot(string name, string clickId, int settle)
            {
                if (clickId != null)
                    await _panel.EvalAsync("document.getElementById('" + clickId + "').click()");
                await Task.Delay(settle);
                var b = _panel.Bounds;
                using (var bmp = new Bitmap(b.Width, b.Height, PixelFormat.Format32bppArgb))
                using (var g = Graphics.FromImage(bmp))
                {
                    g.CopyFromScreen(b.Location, Point.Empty, b.Size);
                    string f = Path.Combine(outDir, "manta-" + name + ".png");
                    bmp.Save(f, ImageFormat.Png);
                    Console.WriteLine("SHOT " + f + " size " + b.Width + "x" + b.Height);
                    Log.Info("SHOT " + f);
                }
            }

            await Task.Delay(2500);

            // Are the three web fonts actually loaded? The page links them from
            // fonts.googleapis.com; if that fails the layout falls back to
            // system-ui, whose wider metrics overflow a design tuned to fixed
            // sub-9px sizes with hand-set letter-spacing.
            var fonts = await _panel.EvalAsync(
                "JSON.stringify({" +
                "  rajdhani: document.fonts.check('700 16px Rajdhani')," +
                "  barlow:   document.fonts.check('400 12px Barlow')," +
                "  loaded:   document.fonts.status," +
                "  faces:    document.fonts.size," +
                "  bodyW:    document.body.clientWidth," +
                "  dropW:    document.getElementById('drop').offsetWidth," +
                "  dropH:    document.getElementById('drop').offsetHeight," +
                "  headW:    document.querySelector('.head').scrollWidth" +
                "})");
            Log.Info("fonts/layout: " + fonts);
            Console.WriteLine("FONTS " + fonts);

            await Shot("compact", "m-compact", 1200);
            await Shot("full", "m-full", 1500);
            await Shot("settings", "m-settings", 1000);
            _tray.Visible = false;
            Application.Exit();
        }
    }
}
