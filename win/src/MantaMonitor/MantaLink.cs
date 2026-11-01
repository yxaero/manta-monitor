using System;
using System.Collections.Generic;
using System.Linq;
using HidSharp;
using HidSharp.Reports;

namespace MantaMonitor
{
    /// <summary>
    /// Streams telemetry to the Manta over its vendor HID interface.
    ///
    /// Fixed 1 Hz while armed, independent of the UI poll rate (brief section 9),
    /// and stops within one tick when disarmed. One-way, fire-and-forget: no
    /// reads, no ACK. Rescans every tick, so replugging just works and every
    /// connected pad receives the same frame.
    ///
    /// Device selection follows protocol/manta-devices.json rule 2: VID/PID plus
    /// a top-level usage on the vendor page 0xFF00. Windows enumerates each HID
    /// top-level collection as its own interface, so the vendor collection is a
    /// distinct device here - which is why this rule works on Windows and needs
    /// a different one on macOS and Linux.
    /// </summary>
    public sealed class MantaLink : IDisposable
    {
        private const int VendorUsagePage = 0xFF00;

        /// <summary>
        /// Factory VID/PIDs, protocol/manta-devices.json. All are matched; only
        /// the vendor interface of whichever is present is opened.
        /// </summary>
        private static readonly (int Vid, int Pid)[] DeviceIds =
        {
            (0x1A34, 0x0833),   // controller, XInput
            (0x1A34, 0x0834),   // controller, DInput
            (0x1A34, 0x0835),   // dongle, XInput
            (0x1A34, 0x0836),   // dongle, DInput
        };

        /// <summary>
        /// Pre-factory firmware's ID, which older builds of this host wrote into
        /// settings.json as the default. A saved pair equal to it is that stale
        /// default rather than a choice, so it must not pin the link to a device
        /// that no longer exists.
        /// </summary>
        private const int LegacyVid = 0x0079, LegacyPid = 0x198C;

        private readonly (int Vid, int Pid)[] _ids;
        private readonly Dictionary<string, HidStream> _open = new Dictionary<string, HidStream>();
        private readonly Dictionary<string, string> _idOf = new Dictionary<string, string>();
        private readonly Action _onStatusChanged;

        private System.Windows.Forms.Timer _timer;
        private Telemetry _latest;
        private bool _armed;
        private string _lastError;
        private bool _warnedThisState;

        /// <param name="vid">settings.json override; null (or the legacy pair) means every factory ID.</param>
        public MantaLink(Action onStatusChanged, int? vid = null, int? pid = null)
        {
            _onStatusChanged = onStatusChanged;
            _ids = vid.HasValue && pid.HasValue && !(vid == LegacyVid && pid == LegacyPid)
                ? new[] { (vid.Value, pid.Value) }
                : DeviceIds;
        }

        public bool Armed => _armed;
        public int DeviceCount => _open.Count;
        public string LastError => _lastError;

        public object Status() => new
        {
            armed = _armed,
            connected = _open.Count > 0,
            count = _open.Count,
            hid = true,
            error = _lastError,
            ids = _idOf.Values.Distinct().ToArray(),
        };

        public void Update(Telemetry t) => _latest = t;

        public void SetArmed(bool on)
        {
            _armed = on;
            _warnedThisState = false;

            if (_timer != null) { _timer.Stop(); _timer.Dispose(); _timer = null; }

            if (on)
            {
                Tick();                                   // first frame immediately
                _timer = new System.Windows.Forms.Timer { Interval = 1000 };
                _timer.Tick += (s, e) => Tick();
                _timer.Start();
                Log.Info("manta link armed");
            }
            else
            {
                CloseAll();
                // Nothing rescans while sending is off, so an old write
                // failure would otherwise sit under Settings > DEVICE.
                _lastError = null;
                Log.Info("manta link disarmed");
            }
            _onStatusChanged?.Invoke();
        }

        private void Tick()
        {
            if (!_armed) return;

            int before = _open.Count;
            Rescan();

            if (_open.Count > 0)
            {
                var frame = SysmonEncoder.Encode(_latest);
                foreach (var path in _open.Keys.ToList())
                {
                    try
                    {
                        _open[path].Write(frame);
                    }
                    catch (Exception e)
                    {
                        // A write failure is how an unplug or a mode switch
                        // shows up. Log it ONCE per state change rather than at
                        // 1 Hz forever - and, unlike the Electron build, do not
                        // let it masquerade as "no device found".
                        if (!_warnedThisState)
                        {
                            Log.Warn("manta write failed on " + path + ": " + e.Message);
                            _warnedThisState = true;
                        }
                        _lastError = e.Message;
                        Drop(path);
                    }
                }
            }

            if (_open.Count != before) _onStatusChanged?.Invoke();
        }

        private void Rescan()
        {
            IEnumerable<HidDevice> found;
            try
            {
                found = DeviceList.Local.GetHidDevices()
                    .Where(d => _ids.Any(i => i.Vid == d.VendorID && i.Pid == d.ProductID))
                    .Where(IsVendorInterface).ToList();
            }
            catch (Exception e)
            {
                _lastError = e.Message;
                Log.Warn("hid enumerate failed: " + e.Message);
                return;
            }

            var paths = new HashSet<string>(found.Select(d => d.DevicePath));

            // drop anything that vanished
            foreach (var gone in _open.Keys.Where(p => !paths.Contains(p)).ToList())
            {
                Log.Info("manta disconnected: " + gone);
                Drop(gone);
            }

            // open anything new
            foreach (var dev in found)
            {
                if (_open.ContainsKey(dev.DevicePath)) continue;
                try
                {
                    HidStream stream;
                    if (!dev.TryOpen(out stream))
                    {
                        // Commonly another process holds it - the vendor's own
                        // configurator, or a second copy of this app.
                        _lastError = "device busy";
                        continue;
                    }
                    stream.WriteTimeout = 1000;
                    _open[dev.DevicePath] = stream;
                    _idOf[dev.DevicePath] = dev.VendorID.ToString("X4") + ":" + dev.ProductID.ToString("X4");
                    _lastError = null;
                    _warnedThisState = false;
                    Log.Info("manta connected: " + dev.GetFriendlyName() + " @ " + dev.DevicePath);
                }
                catch (Exception e)
                {
                    _lastError = e.Message;
                    Log.Warn("manta open failed: " + e.Message);
                }
            }
        }

        /// <summary>
        /// Vendor-defined usage page 0xFF00. Reading the report descriptor can
        /// throw for devices we have no business touching, so a failure here
        /// means "not ours" rather than propagating.
        /// </summary>
        private static bool IsVendorInterface(HidDevice dev)
        {
            try
            {
                var rd = dev.GetReportDescriptor();
                return rd.DeviceItems.Any(item =>
                    item.Usages.GetAllValues().Any(u => (u >> 16) == VendorUsagePage));
            }
            catch
            {
                return false;
            }
        }

        private void Drop(string path)
        {
            if (!_open.TryGetValue(path, out var s)) return;
            _open.Remove(path);
            _idOf.Remove(path);
            try { s.Dispose(); } catch { }
        }

        private void CloseAll()
        {
            foreach (var p in _open.Keys.ToList()) Drop(p);
        }

        public void Dispose()
        {
            if (_timer != null) { _timer.Stop(); _timer.Dispose(); _timer = null; }
            CloseAll();
        }
    }
}
