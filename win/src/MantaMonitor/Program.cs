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
        /// <summary>
        /// Per-metric tray history, oldest first, capped at TrayIcon.HistoryDepth.
        /// Every selectable metric is recorded whether or not it is currently
        /// shown, so switching one on in Settings draws a populated graph instead
        /// of sixteen seconds of empty.
        /// </summary>
        private static readonly System.Collections.Generic.Dictionary<string, System.Collections.Generic.List<double>> TrayHist =
            new System.Collections.Generic.Dictionary<string, System.Collections.Generic.List<double>>();

        private static TrayIcon.Config _menubar = new TrayIcon.Config();
        private static TrayReading _reading;

        private static HardwareMonitor _hw;
        private static object _latest;
        private static bool _screenshot;
        private static bool _showPanel;
        private static bool _sim;
        private static MantaLink _link;
        private static Settings _settings;
        private static System.Windows.Forms.Timer _sampleTimer;

        /// <summary>
        /// Deliberately empty but for the two calls.
        ///
        /// Install() registers the resolver that finds every shipped DLL, so it
        /// has to run before the JIT compiles a method that references one.
        /// Keeping this frame free of anything but mscorlib, and marking Run as
        /// NoInlining, is what guarantees that ordering.
        /// </summary>
        [STAThread]
        private static void Main(string[] args)
        {
            Bundle.Install();
            Run(args);
        }

        [System.Runtime.CompilerServices.MethodImpl(
            System.Runtime.CompilerServices.MethodImplOptions.NoInlining)]
        private static void Run(string[] args)
        {
            _screenshot = args.Contains("--screenshot");
            // --show-panel opens the panel and leaves it open, doing nothing
            // else. The panel is otherwise only reachable by clicking the tray,
            // which makes it impossible to test: --screenshot drives its own
            // clicks and so cannot be used to measure anything that interacts.
            _showPanel = args.Contains("--show-panel");
            _sim = args.Contains("--sim");

            // --send-test: arm the link with a known frame and hold it briefly.
            // Mirrors deck/probe.sh --send. The pad should read CPU 42% /
            // 55 C / GPU 17%; the screen is the ground truth, since a write can
            // succeed while the firmware ignores the report.
            if (args.Contains("--send-test"))
            {
                Log.Init();
                var report = new System.Text.StringBuilder();
                var link = new MantaLink(null);
                link.Update(new Telemetry
                {
                    CpuLoad = 42, GpuLoad = 17, RamPct = 50,
                    VramPct = 30, CpuTemp = 55, GpuTemp = 61, Fps = null,
                });
                link.SetArmed(true);
                for (int i2 = 0; i2 < 12; i2++)
                {
                    System.Threading.Thread.Sleep(250);
                    Application.DoEvents();      // the link runs on a WinForms timer
                }
                var st = link.Status();
                report.AppendLine("devices open : " + link.DeviceCount);
                report.AppendLine("last error   : " + (link.LastError ?? "(none)"));
                report.AppendLine("frame        : " + BitConverter.ToString(
                    SysmonEncoder.Encode(new Telemetry
                    {
                        CpuLoad = 42, GpuLoad = 17, RamPct = 50,
                        VramPct = 30, CpuTemp = 55, GpuTemp = 61,
                    }), 0, 10).Replace("-", " ").ToLowerInvariant());
                report.AppendLine(link.DeviceCount > 0
                    ? "RESULT: wrote to " + link.DeviceCount + " interface(s) - CHECK THE PAD SCREEN"
                    : "RESULT: no vendor interface found");
                link.Dispose();
                System.IO.File.WriteAllText(AppPaths.InData("send-test.txt"), report.ToString());
                Console.WriteLine(report.ToString());
                return;
            }
            if (args.Contains("--check-protocol"))
            {
                Environment.ExitCode = ProtocolCheck.Run();
                return;
            }

            if (args.Contains("--sensors"))
            {
                // With the saved mantaGpu, so the dump's GPU list says which
                // card this machine's settings actually send.
                var hw = new HardwareMonitor { GpuChoice = GpuChoice.From(new Settings().Get<object>("mantaGpu")) };
                hw.Open();
                System.Threading.Thread.Sleep(1200);   // let rate sensors settle
                hw.Snapshot();
                // A WinExe has no reliable stdout, so write the dump to a
                // file next to the exe. Doubles as a support artefact.
                var dumpPath = AppPaths.InData("sensors.txt");
                System.IO.File.WriteAllText(dumpPath, hw.Dump());
                Console.WriteLine(dumpPath);
                hw.Dispose();
                return;
            }

            // --snapshot: one poll written to data\snapshot.json, then exit.
            // A test hook for the GPU list and the mantaGpu resolution: the
            // setting is read from settings.json exactly as a launch reads it,
            // and --sim swaps in the simulated two-GPU source. The SYSMON frame
            // the pad would get is printed and logged beside it, so the GPU
            // bytes (4, 6, 9) can be checked against the GPU gpuSel names.
            if (args.Contains("--snapshot"))
            {
                Log.Init();
                var choice = GpuChoice.From(new Settings().Get<object>("mantaGpu"));
                object snap;
                string frame = null;
                if (_sim)
                {
                    MockSensors.Choice = choice;
                    snap = MockSensors.Next();
                }
                else
                {
                    var hw = new HardwareMonitor { GpuChoice = choice };
                    hw.Open();
                    System.Threading.Thread.Sleep(1200);   // let rate sensors settle
                    hw.Snapshot();
                    snap = hw.Snapshot();
                    frame = BitConverter.ToString(SysmonEncoder.Encode(hw.LastTelemetry), 0, 10)
                        .Replace("-", " ").ToLowerInvariant();
                    hw.Dispose();
                }
                var snapPath = AppPaths.InData("snapshot.json");
                System.IO.File.WriteAllText(snapPath, new System.Web.Script.Serialization.JavaScriptSerializer().Serialize(snap));
                Log.Info("--snapshot: " + snapPath + (frame != null ? " frame " + frame : ""));
                Console.WriteLine(snapPath);
                if (frame != null) Console.WriteLine("frame " + frame);
                return;
            }

            // --replacing marks the elevated copy launched by SensorAccess. The
            // outgoing instance is still shutting down at that moment, so a
            // plain "already running, exit" check would have the user accept a
            // UAC prompt and then watch nothing happen.
            bool replacing = args.Contains("--replacing");
            // The two self-checks take a mutex of their own. Under the normal
            // one, --screenshot exited without a single capture whenever the
            // app was already running - which, on a machine that actually uses
            // it, is nearly always. Running beside that instance is what the
            // two guards below (settings kept in memory, link not re-armed)
            // make safe.
            bool selfCheck = _screenshot || _showPanel;
            string mutexName = selfCheck ? SelfCheckMutex : SingleInstanceMutex;
            // Before the instance check, so a copy that stands down says so in
            // the log instead of leaving no trace at all.
            Log.Init();
            using (var mutex = new Mutex(true, mutexName, out bool first))
            {
                // "first" is createdNew. It is also false when the mutex exists
                // but nobody owns it - its owner died, or another copy has it
                // open only to look (NormalInstanceRunning) - so try to take it
                // before standing down rather than trusting it alone.
                if (!first)
                {
                    TimeSpan wait = TimeSpan.Zero;
                    if (replacing)
                    {
                        wait = TimeSpan.FromSeconds(15);
                        Log.Info("replacing the running instance - waiting for it to exit");
                    }
                    else if (selfCheck)
                    {
                        // Two self-checks at once would overlap their panels on
                        // screen, so the second one queues behind the first - a
                        // --screenshot run takes about 10 s - rather than racing it.
                        wait = TimeSpan.FromSeconds(SelfCheckWaitSeconds);
                        Log.Info("another self-check is running - waiting up to " + SelfCheckWaitSeconds + " s for it to finish");
                    }
                    first = Acquire(mutex, wait);
                }
                if (!first)
                {
                    if (replacing)
                        Log.Warn("previous instance did not exit within 15s");
                    else if (selfCheck)
                    {
                        // A self-check that checked nothing is not a pass. This
                        // used to return here with exit code 0, no log line and
                        // no screenshots, which a script reads as success.
                        string why = "self-check NOT RUN: another self-check (--screenshot or --show-panel) " +
                                     "still held " + SelfCheckMutex + " after " + SelfCheckWaitSeconds + " s" + OtherCopies();
                        Log.Error(why);
                        Console.WriteLine(why);
                        Environment.ExitCode = SelfCheckNotRunExitCode;
                    }
                    else
                        Log.Info("already running - this copy exits");
                    return;
                }

                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);

                _settings = new Settings();
                // A self-check run from the user's own folder reads the same
                // settings.json as the instance already running there, and the
                // self-check's mode clicks would rewrite it under that
                // instance's feet. Which folder the other instance uses is not
                // knowable from here, so any running instance is reason enough.
                if (selfCheck && NormalInstanceRunning())
                {
                    _settings.Persist = false;
                    Log.Info("self-check beside a running instance: settings changes stay in memory");
                }

                // Before the first poll, so the first sample already sends the
                // saved GPU instead of gpus[0] for one tick. The simulated
                // source gets it too: it is also the fallback when a real poll
                // fails.
                var gpuChoice = GpuChoice.From(_settings.Get<object>("mantaGpu"));
                MockSensors.Choice = gpuChoice;
                if (!_sim)
                {
                    _hw = new HardwareMonitor { GpuChoice = gpuChoice };
                    _hw.Open();
                }

                _menubar = TrayIcon.Config.From(_settings);

                _link = new MantaLink(() =>
                {
                    _bridge?.Emit("link", _link.Status());
                    RefreshTrayIcon();
                }, _settings.Get<int?>("mantaVid"), _settings.Get<int?>("mantaPid"));

                _bridge = new Bridge();
                _panel = new PanelForm();
                _panel.SetBase(_settings.Base());
                _bridge.Send = json => _panel.Post(json);
                _bridge.OnInit = BuildInit;
                _bridge.OnSet = (k, v) =>
                {
                    Log.Info("IPC set: " + k + " = " + v);
                    switch (k)
                    {
                        case "send":
                            _settings.Set("send", Convert.ToBoolean(v));
                            _link.SetArmed(Convert.ToBoolean(v));
                            break;
                        case "pollMs":
                            // The same parse and 250..5000 hold as Settings.Load,
                            // so a value from the page and one from the file are
                            // treated alike. Not a number: keep the current rate.
                            var ms = Settings.PollMs(v);
                            if (ms == null) { Log.Warn("pollMs " + v + " is not a number - ignored"); break; }
                            _settings.Set("pollMs", ms.Value);
                            if (_sampleTimer != null) _sampleTimer.Interval = ms.Value;
                            break;
                        case "theme":
                            _settings.Set("theme", v);
                            _panel.SetBase(_settings.Base());
                            RefreshTrayIcon();
                            break;
                        case "mode":
                            _settings.Set("mode", Convert.ToString(v));
                            break;
                        case "mantaGpu":
                            // null for Auto, or {id, name} from the panel's GPU
                            // selector (a Dictionary, via JavaScriptSerializer).
                            // Stored as parsed, so a malformed value cannot sit
                            // in settings.json as a "choice" that never matches.
                            var gpu = GpuChoice.From(v);
                            Log.Info("mantaGpu -> " + (gpu?.ToString() ?? "auto"));   // the line above shows only a type name
                            _settings.Set("mantaGpu", gpu?.ToSetting());
                            MockSensors.Choice = gpu;
                            if (_hw != null) _hw.GpuChoice = gpu;
                            // Poll now rather than up to pollMs later, so the
                            // panel's sent-GPU tag moves as the user clicks.
                            Tick();
                            break;
                        case "sensorAccess":
                            // The ENABLE button in Settings. The panel sends this
                            // key; until now nothing handled it and the button
                            // silently did nothing.
                            if (SensorAccess.Prompt(_hw != null && _hw.MsrAvailable, _hw?.CpuName))
                            {
                                _tray.Visible = false;
                                Application.Exit();      // the elevated copy takes over
                            }
                            else
                            {
                                PushSensorAccess();
                            }
                            break;
                        case "launchAtLogin":
                            var on = Convert.ToBoolean(v);
                            Shell.SetLaunchAtLogin(on);
                            _settings.Set("launchAtLogin", on);
                            break;
                        case "pinned":
                            // The page's unpin control. Pinning itself happens
                            // on the drag, not here.
                            if (!Convert.ToBoolean(v))
                            {
                                _panel.Unpin();
                                _settings.Set("panel", new System.Collections.Generic.Dictionary<string, object>
                                    { { "pinned", false } });
                                _panel.Hide();
                            }
                            break;
                        case "menubar":
                            // The panel sends the whole object. Store it, then
                            // re-read through TrayIcon.Config so an unknown metric
                            // id or graph name from a hand-edited settings.json is
                            // rejected here rather than at draw time.
                            _settings.Set("menubar", v);
                            _menubar = TrayIcon.Config.From(_settings);
                            RefreshTrayIcon();
                            if (_tray != null) _tray.Text = TrayTooltip();
                            break;
                        default:
                            Log.Info("set " + k + " = " + v + " (ignored)");
                            break;
                    }
                    return _settings.All();
                };
                _bridge.OnResize = h => _panel.SetContentHeight(h);
                _bridge.OnDrag = () => { Log.Info("drag requested by page"); _panel.BeginDrag(); };

                _tray = new NotifyIcon
                {
                    Icon = TrayIcon.Render(_menubar, TrayHist, _settings.Accent(), false, false),
                    Text = "Manta Monitor",
                    Visible = true,
                };
                _tray.MouseClick += (s, e) => { if (e.Button == MouseButtons.Left) TogglePanel(); };
                var menu = new ContextMenuStrip();
                menu.Items.Add("Open panel", null, (s, e) => TogglePanel());
                menu.Items.Add(new ToolStripSeparator());
                menu.Items.Add("Quit Manta Monitor", null, (s, e) => { _tray.Visible = false; Application.Exit(); });
                Application.ApplicationExit += (s, e) =>
                {
                    // Stop handing work to a monitor that is about to go away:
                    // a poll in flight would otherwise touch a disposed Computer.
                    _closing = true;
                    _sampleTimer?.Stop();
                    _link?.Dispose();
                    _hw?.Dispose();
                };
                _tray.ContextMenuStrip = menu;

                string uiRoot = AppPaths.InPayload("ui");
                Log.Info("ui root: " + uiRoot + " exists=" + Directory.Exists(uiRoot));
                Log.Info("panel dpi=" + _panel.DeviceDpi + " size=" + _panel.Width + "x" + _panel.Height);

                // A dropdown closes when you click away; a window the user
                // deliberately dragged somewhere does not.
                _panel.Deactivated2 += () =>
                {
                    if (!_screenshot && !_showPanel && !_panel.IsPinned) _panel.Hide();
                };
                _panel.Pinned += SavePanelPlacement;

                // Realize the window handle WITHOUT showing the panel. WebView2
                // needs a handle to initialise, and - the bug this replaces -
                // startup was hanging off _panel.Shown, which only fired in
                // screenshot mode. In normal use the sampling timer never
                // started, the tray icon never updated, and an armed link never
                // sent a frame: the app did nothing until the panel was first
                // opened by hand.
                _panel.CreateControl();
                var _h = _panel.Handle;

                if (_screenshot) { _panel.Location = new Point(60, 60); _panel.Show(); }

                // Queued so it runs once the message loop is pumping, which the
                // async continuations inside StartAsync need.
                _panel.BeginInvoke((Action)(async () => await StartAsync(uiRoot)));
                Application.Run();

                // Hand the mutex over cleanly. Disposing it does not release
                // it, so without this every exit abandons it and the next
                // owner's wait sees AbandonedMutexException (Acquire takes
                // that too, since a killed copy cannot release anything).
                try { mutex.ReleaseMutex(); }
                catch (ApplicationException) { }
            }
        }

        private const string SingleInstanceMutex = "Genki.MantaMonitor.SingleInstance";
        private const string SelfCheckMutex = "Genki.MantaMonitor.SelfCheck";

        /// <summary>How long a self-check queues behind another before giving up.</summary>
        private const int SelfCheckWaitSeconds = 30;

        /// <summary>
        /// Exit code of a --screenshot / --show-panel run that did nothing
        /// because another self-check held the lock throughout the wait.
        /// --check-protocol uses 1 for a failed check, and so does
        /// --screenshot for a capture that fails its EDGE check.
        /// </summary>
        private const int SelfCheckNotRunExitCode = 3;

        /// <summary>
        /// Take a named mutex this process did not get at creation, waiting up
        /// to <paramref name="wait"/>. An abandoned mutex - its owner was
        /// killed, or exited without releasing it - is ours as well: WaitOne
        /// reports that by throwing, and before this the --replacing wait
        /// crashed on exactly that when the outgoing instance exited.
        /// </summary>
        private static bool Acquire(Mutex mutex, TimeSpan wait)
        {
            try { return mutex.WaitOne(wait); }
            catch (AbandonedMutexException)
            {
                Log.Warn("the previous holder of the instance lock exited without releasing it - taking it over");
                return true;
            }
        }

        /// <summary>The other running copies of this exe, for the log line of a copy that stands down.</summary>
        private static string OtherCopies()
        {
            try
            {
                var me = System.Diagnostics.Process.GetCurrentProcess();
                var others = System.Diagnostics.Process.GetProcessesByName(me.ProcessName)
                    .Where(p => p.Id != me.Id)
                    .Select(p =>
                    {
                        string path;
                        try { path = p.MainModule.FileName; }
                        catch { path = "?"; }   // an elevated copy refuses an unelevated look
                        return "PID " + p.Id + " " + path;
                    })
                    .ToList();
                return others.Count == 0 ? "" : " (running: " + string.Join("; ", others) + ")";
            }
            catch (Exception e) { return " (could not list running copies: " + e.Message + ")"; }
        }

        /// <summary>Is a normal (tray) instance running in this session?</summary>
        private static bool NormalInstanceRunning()
        {
            try
            {
                if (!Mutex.TryOpenExisting(SingleInstanceMutex, out var m)) return false;
                m.Dispose();
                return true;
            }
            // An elevated instance's mutex refuses a non-elevated open, but
            // it exists, and that is all this asks.
            catch (UnauthorizedAccessException) { return true; }
            catch (Exception e) { Log.Warn("instance check: " + e.Message); return true; }
        }

        private static async Task StartAsync(string uiRoot)
        {
            try
            {
                await _panel.InitAsync(uiRoot, _bridge);
                Log.Info("webview ready");
                RestorePanelPlacement();

                // Settings.Load has already held pollMs to 250..5000; parsed
                // again here so this line cannot throw whatever the dictionary
                // holds - Timer.Interval rejects 0 and below, and that took the
                // whole app down with "could not start its panel".
                int pollMs = Settings.PollMs(_settings.Get<object>("pollMs")) ?? Settings.PollMsDefault;
                Log.Info("sampling every " + pollMs + " ms");
                var timer = new System.Windows.Forms.Timer { Interval = pollMs };
                _sampleTimer = timer;
                timer.Tick += (s, e) => Tick();
                timer.Start();
                Tick();

                // Restore the armed state so the link survives a restart - but
                // not in a self-check. It may be running beside the real
                // instance, and two processes writing SYSMON frames to one pad
                // interleave them. The SEND toggle still arms it on request.
                Log.Info("boot send=" + _settings.Get<bool>("send", false));
                if (!_sim && !_screenshot && !_showPanel && _settings.Get<bool>("send", false)) _link.SetArmed(true);
                PushSensorAccess();

                if (_showPanel)
                {
                    TogglePanel();
                    Log.Info("--show-panel: panel open, staying up");
                }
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
            // Poll off the UI thread.
            //
            // LibreHardwareMonitor's Accept() walks every sensor on every
            // adapter and measured 120-155 ms on this machine. Run on the UI
            // thread at 1 Hz that is a 150 ms freeze every second, and because a
            // window drag is a modal message loop that still pumps timers, it
            // landed right in the middle of dragging - which is exactly what
            // "not smooth to drag" was.
            //
            // One poll at a time: LibreHardwareMonitor is not reentrant, and a
            // slow tick must drop its turn rather than queue another.
            if (_sampling || _closing) return;
            _sampling = true;

            var __sw = System.Diagnostics.Stopwatch.StartNew();
            Task.Run(() =>
            {
                object snapshot = null;
                double cpu = 0;
                try
                {
                    var hw = _hw;
                    if (hw != null && !_closing)
                    {
                        snapshot = hw.Snapshot();
                        cpu = ReadCpuLoad(snapshot);
                    }
                }
                catch (Exception ex) { Log.Warn("sample: " + ex.Message); }
                if (snapshot == null)
                {
                    snapshot = MockSensors.Next();
                    cpu = MockSensors.LastCpu;
                }
                return new SampleResult { Snap = snapshot, Cpu = cpu };
            }).ContinueWith(t =>
            {
                _sampling = false;
                if (_closing || t.IsFaulted || t.Result == null) return;
                Publish(t.Result.Snap, t.Result.Cpu, System.Diagnostics.Stopwatch.StartNew(), __sw.ElapsedMilliseconds);
            }, System.Threading.CancellationToken.None,
               TaskContinuationOptions.None,
               TaskScheduler.FromCurrentSynchronizationContext());
        }

        private sealed class SampleResult
        {
            public object Snap;
            public double Cpu;
        }

        private static bool _sampling;
        private static bool _closing;

        /// <summary>Everything that has to happen on the UI thread, once a poll lands.</summary>
        private static void Publish(object snap, double cpuLoad, System.Diagnostics.Stopwatch __sw, long pollMs)
        {
            _latest = snap;
            _reading = ReadTray(snap, cpuLoad);
            PushTrayHistory(_reading);
            if (_panel == null || !_panel.IsMoving)
            {
                RefreshTrayIcon();
                _tray.Text = TrayTooltip();
            }
            if (_link != null && _hw != null) _link.Update(_hw.LastTelemetry);

            // Mid-drag, stop pushing work into the modal move loop. The pad keeps
            // receiving telemetry above; only the two expensive cosmetic updates
            // - redrawing the tray icon and re-rendering the page - are skipped,
            // and they resume on the next tick once the drag ends.
            if (_panel != null && _panel.IsMoving) return;

            _bridge.Emit("sample", snap);
            // Now measures the UI-thread half only; the poll itself is off-thread
            // and is allowed to be slow.
            if (pollMs > 400) Log.Info("sensor poll took " + pollMs + " ms (off-thread)");
            if (__sw.ElapsedMilliseconds > 120)
                Log.Warn("slow publish: " + __sw.ElapsedMilliseconds + " ms on the UI thread");
        }

        /// <summary>cpu.load off an anonymous type, without dragging in dynamic.</summary>
        private static double ReadCpuLoad(object snap)
        {
            if (snap == null) return 0;
            var cpu = snap.GetType().GetProperty("cpu")?.GetValue(snap);
            var load = cpu?.GetType().GetProperty("load")?.GetValue(cpu) as double?;
            return load ?? 0;
        }

        private static object Get(object o, string name) =>
            o?.GetType().GetProperty(name)?.GetValue(o);

        private static double? Num(object o, string name)
        {
            var v = Get(o, name);
            if (v == null) return null;
            try { return Convert.ToDouble(v, System.Globalization.CultureInfo.InvariantCulture); }
            catch { return null; }
        }

        private static object First(object array)
        {
            if (!(array is System.Collections.IEnumerable e)) return null;
            foreach (var x in e) return x;
            return null;
        }

        /// <summary>
        /// Pull the tray's seven metrics out of the snapshot.
        ///
        /// This reflects over an anonymous type, which the HID path deliberately
        /// avoids by carrying LastTelemetry alongside. The tray does it anyway:
        /// it runs once a second rather than per frame, and the mock sensors emit
        /// the same shape but no telemetry, so reflection is the one route that
        /// serves both without duplicating the snapshot into a second type.
        /// </summary>
        private static TrayReading ReadTray(object snap, double cpuLoad)
        {
            var r = new TrayReading { CpuLoad = cpuLoad };
            if (snap == null) return r;
            try
            {
                r.CpuTemp = Num(Get(snap, "cpu"), "temp");
                // snapshot.gpu is the GPU being sent to the pad, not gpus[0],
                // so the tray and the pad always show the same card.
                r.GpuLoad = Num(Get(snap, "gpu"), "load");

                var mem = Get(snap, "mem");
                double? used = Num(mem, "used"), total = Num(mem, "total");
                if (used.HasValue && total.HasValue && total.Value > 0)
                    r.RamPct = used.Value / total.Value * 100;

                // Index 0 is the busiest adapter and the first disk - the
                // snapshot sorts net by throughput and the panel's hero row reads
                // the same entry, so the tray and the panel cannot disagree.
                var net = First(Get(snap, "net"));
                if (net != null) r.NetMBs = (Num(net, "down") ?? 0) + (Num(net, "up") ?? 0);

                var disk = First(Get(snap, "disks"));
                if (disk != null) r.DiskMBs = (Num(disk, "read") ?? 0) + (Num(disk, "write") ?? 0);

                r.BatPct = Num(Get(snap, "battery"), "pct");
            }
            catch (Exception e) { Log.Warn("tray read: " + e.Message); }
            return r;
        }

        /// <summary>
        /// Record every selectable metric, not only the shown ones, so switching
        /// one on in Settings draws a populated graph rather than sixteen seconds
        /// of empty. A metric with no sensor is skipped rather than pushed as a
        /// zero, which would draw a real reading of nothing.
        /// </summary>
        private static void PushTrayHistory(TrayReading r)
        {
            foreach (var id in TrayIcon.MetricOrder)
            {
                var v = TrayIcon.Read(r, id);
                if (!v.HasValue) continue;
                if (!TrayHist.TryGetValue(id, out var list))
                    TrayHist[id] = list = new System.Collections.Generic.List<double>();
                list.Add(v.Value);
                while (list.Count > TrayIcon.HistoryDepth) list.RemoveAt(0);
            }
        }

        /// <summary>Tell the panel what sensor access we actually have.</summary>
        private static void PushSensorAccess()
        {
            _bridge?.Emit("sensorAccess", new
            {
                available = _hw != null && _hw.MsrAvailable,
                elevated = SensorAccess.IsElevated(),
                driver = SensorAccess.IsDriverPresent(),
                error = _hw != null ? _hw.LastError : null,
            });
        }

        /// <summary>
        /// Remember where a pinned panel was left, so it reopens there rather
        /// than jumping back to the tray corner on the next launch.
        /// </summary>
        private static void SavePanelPlacement()
        {
            try
            {
                _settings.Set("panel", new System.Collections.Generic.Dictionary<string, object>
                {
                    { "pinned", _panel.IsPinned },
                    { "x", _panel.Left },
                    { "y", _panel.Top },
                });
            }
            catch (Exception e) { Log.Warn("panel placement save: " + e.Message); }
        }

        /// <summary>
        /// Put a previously pinned panel back where it was, if that spot is
        /// still on a screen - an unplugged second monitor would otherwise
        /// strand it off-canvas with no way to get it back.
        /// </summary>
        private static void RestorePanelPlacement()
        {
            try
            {
                var p = _settings.Get<object>("panel") as System.Collections.Generic.Dictionary<string, object>;
                if (p == null || !p.TryGetValue("pinned", out var pin) || !Convert.ToBoolean(pin)) return;
                if (!p.TryGetValue("x", out var xo) || !p.TryGetValue("y", out var yo)) return;

                var pt = new System.Drawing.Point(Convert.ToInt32(xo), Convert.ToInt32(yo));
                var onScreen = Screen.AllScreens.Any(sc =>
                    sc.WorkingArea.IntersectsWith(new Rectangle(pt, _panel.Size)));
                if (!onScreen) { Log.Info("pinned panel was off-screen; falling back to the tray"); return; }

                _panel.RestorePinned(pt);
            }
            catch (Exception e) { Log.Warn("panel placement restore: " + e.Message); }
        }

        private static void RefreshTrayIcon()
        {
            if (_tray == null) return;
            var old = _tray.Icon;
            _tray.Icon = TrayIcon.Render(_menubar, TrayHist, _settings != null ? _settings.Accent() : "lime",
                _link != null && _link.Armed,
                _link != null && _link.DeviceCount > 0);
            // Icon.Clone() yields a finalizable native handle. GC does keep up
            // at 1 Hz - measured, GDI count stayed flat - but relying on a
            // finalizer for a handle we replace every second is needless.
            try { if (old != null) old.Dispose(); } catch { }
        }

        /// <summary>
        /// Windows has no menu-bar text, so the panel's VALUES toggle routes the
        /// selected metrics here instead - the tooltip is the only place the
        /// notification area will show a number.
        ///
        /// NotifyIcon.Text is capped at 63 characters and THROWS above it, so the
        /// list is filled to that budget and the rest dropped. Metrics are added
        /// in the order the user picked them, so what survives is what they put
        /// first.
        /// </summary>
        private static string TrayTooltip()
        {
            const int Cap = 63;
            try
            {
                var sb = new System.Text.StringBuilder("Manta Monitor");
                if (_menubar != null && _menubar.Text)
                {
                    foreach (var id in _menubar.Ids)
                    {
                        string part = "  " + TrayIcon.LabelOf(id) + " " + TrayIcon.TextOf(_reading, id);
                        if (sb.Length + part.Length > Cap) break;
                        sb.Append(part);
                    }
                }
                return sb.ToString();
            }
            catch { return "Manta Monitor"; }
        }

        private static object BuildInit() => new
        {
            settings = _settings.All(),
            simulated = _hw == null,
            platform = "win32",
            link = _link != null ? _link.Status() : (object)new { armed = false, connected = false, count = 0, hid = true },
            launchAtLogin = Shell.GetLaunchAtLogin(),
            placement = _panel != null ? _panel.Placement() : null,
            latest = _latest ?? (_hw != null ? _hw.Snapshot() : MockSensors.Next()),
        };

        private static void TogglePanel()
        {
            if (_panel.Visible) { _panel.Hide(); return; }
            // Real icon rectangle where the shell gives us one. The cursor is
            // correct only when the user clicked the icon - not for the context
            // menu, a second instance, or keyboard activation.
            var anchor = Shell.TrayIconBounds(_tray)
                         ?? new Rectangle(Cursor.Position.X - 12, Cursor.Position.Y - 12, 24, 24);
            var screen = Screen.FromRectangle(anchor);
            var tray = anchor;
            _panel.PlaceNear(tray, screen.WorkingArea);
            _panel.Show();
            _panel.Activate();
        }

        // Mirrors the Electron build's --screenshot self-check: capture all
        // three views from the real on-screen window (so the region clipping
        // and notch are in the image, not just the web content) and exit.
        // Each capture is also checked for a strip under the footer (EDGE).
        private static async Task ScreenshotRunAsync()
        {
            string outDir = Environment.GetEnvironmentVariable("MANTA_SHOT_DIR")
                            ?? Path.GetTempPath();
            Directory.CreateDirectory(outDir);
            int edgeBad = 0;

            async Task Shot(string name, string clickId, int settle)
            {
                if (clickId != null)
                    await _panel.EvalAsync("document.getElementById('" + clickId + "').click()");
                await Task.Delay(settle);
                string foot = await _panel.EvalAsync("getComputedStyle(document.querySelector('.foot')).backgroundColor");
                var b = _panel.Bounds;
                using (var bmp = new Bitmap(b.Width, b.Height, PixelFormat.Format32bppArgb))
                using (var g = Graphics.FromImage(bmp))
                {
                    g.CopyFromScreen(b.Location, Point.Empty, b.Size);
                    string f = Path.Combine(outDir, "manta-" + name + ".png");
                    bmp.Save(f, ImageFormat.Png);
                    Console.WriteLine("SHOT " + f + " size " + b.Width + "x" + b.Height);
                    Log.Info("SHOT " + f);
                    if (!BottomEdgeOk(name, bmp, foot)) edgeBad++;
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
                "  headW:    document.querySelector('.head').scrollWidth," +
                // Which families actually get used, as opposed to merely
                // declared. check() reporting a face as absent is expected when
                // nothing on the page renders in it - the browser never fetches
                // a font it has no text for - so the useful question is whether
                // any element resolves to it at all.
                "  usedBy:   (function(){var o={};" +
                "    document.querySelectorAll('*').forEach(function(e){" +
                "      var t=0; e.childNodes.forEach(function(c){ if(c.nodeType===3 && c.data.trim()) t++; });" +
                "      if(!t) return;" +
                "      var f=getComputedStyle(e).fontFamily.split(',')[0].trim();" +
                "      if(f.charCodeAt(0)===34) f=f.slice(1,-1);" +
                "      o[f]=(o[f]||0)+1;});" +
                "    return o;})()" +
                "})");
            Log.Info("fonts/layout: " + fonts);
            Console.WriteLine("FONTS " + fonts);

            await Shot("compact", "m-compact", 1200);
            await Shot("full", "m-full", 1500);
            await Shot("settings", "m-settings", 1000);
            // Like a failed --check-protocol. 3 stays "not run".
            if (edgeBad > 0) Environment.ExitCode = 1;
            _tray.Visible = false;
            Application.Exit();
        }

        /// <summary>
        /// D18, nothing of another colour round the card: in a --screenshot
        /// capture, the card's last row inside the window region must be the
        /// footer's own colour. A line of the backdrop there is the region
        /// running past the page's card (see PanelForm.PostCardHeight). A screen copy
        /// also shows whatever covers the panel, so look at the PNG before
        /// blaming the layout for a BAD.
        /// </summary>
        private static bool BottomEdgeOk(string name, Bitmap bmp, string footCss)
        {
            var c = System.Text.RegularExpressions.Regex.Matches(footCss ?? "", @"\d+");
            var row = _panel.BottomCardRow();
            if (c.Count < 3 || row.Y < 0 || row.Y >= bmp.Height || row.Right > bmp.Width)
            {
                string why = "EDGE " + name + ": not checked (footer colour " + footCss + ", row " + row + ", capture "
                             + bmp.Width + "x" + bmp.Height + ")";
                Console.WriteLine(why);
                Log.Warn(why);
                return false;
            }
            int r = int.Parse(c[0].Value), g = int.Parse(c[1].Value), b = int.Parse(c[2].Value);
            int off = 0;
            Color other = Color.Empty;
            for (int x = row.Left; x < row.Right; x++)
            {
                var p = bmp.GetPixel(x, row.Y);
                if (Math.Max(Math.Abs(p.R - r), Math.Max(Math.Abs(p.G - g), Math.Abs(p.B - b))) <= 2) continue;
                if (off++ == 0) other = p;
            }
            string line = "EDGE " + name + " last card row y=" + row.Y + ": " + (row.Width - off) + "/" + row.Width
                          + " px in the footer's #" + r.ToString("X2") + g.ToString("X2") + b.ToString("X2")
                          + (off == 0 ? " - ok" : " - BAD, e.g. #" + other.R.ToString("X2") + other.G.ToString("X2") + other.B.ToString("X2"));
            Console.WriteLine(line);
            if (off == 0) Log.Info(line);
            else Log.Warn(line);
            return off == 0;
        }
    }
}
