using System;
using System.Collections.Generic;
using System.IO;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace MantaMonitor
{
    /// <summary>
    /// Flat JSON settings.
    ///
    /// Portable-first: stored beside the exe so the whole app travels on a USB
    /// stick, falling back to %APPDATA% when the folder is read-only (Program
    /// Files, a network share, a locked-down machine).
    ///
    /// Written atomically - temp file then replace - because the Electron
    /// build's plain writeFileSync could truncate on a crash or power loss, and
    /// its constructor then silently reset EVERY setting to defaults with no
    /// log, no backup and no notice. Here a corrupt file is preserved as
    /// .corrupt for support and the failure is logged.
    ///
    /// A file that exists but cannot be OPENED is a different case and is
    /// never written over: see Load.
    /// </summary>
    public sealed class Settings
    {
        private readonly string _path;
        private readonly JavaScriptSerializer _js = new JavaScriptSerializer();
        private Dictionary<string, object> _d;

        /// <summary>
        /// Why settings.json could not be opened at startup, or null. While set,
        /// this session runs on defaults and never writes the file: see Load.
        /// </summary>
        private string _unreadable;

        public Settings() : this(ResolvePath()) { }

        /// <summary>A settings file at a given path - for --check-protocol's settings cases.</summary>
        internal Settings(string path)
        {
            _path = path;
            Load();
        }

        public string Path => _path;

        /// <summary>
        /// True when settings.json existed but could not be opened at startup,
        /// so this session uses defaults and saves nothing.
        /// </summary>
        internal bool Unreadable => _unreadable != null;

        private static string ResolvePath()
        {
            // AppPaths.Data has already probed for writability and fallen back to
            // %APPDATA% if needed, so that decision is made once, not twice.
            return AppPaths.InData("settings.json");
        }

        private static Dictionary<string, object> Defaults() => new Dictionary<string, object>
        {
            { "mode", "compact" },
            { "pollMs", 1000 },
            { "send", false },
            { "theme", new Dictionary<string, object> { { "base", "oceanic" }, { "accent", "lime" } } },
            { "launchAtLogin", false },
            // Force one VID/PID instead of every factory ID in MantaLink.
            // null = all of them. Older builds wrote the pre-factory
            // 0x0079/0x198C here as the default; MantaLink treats that pair
            // as unset, so upgraded installs still find the pad.
            { "mantaVid", null },
            { "mantaPid", null },
            // The GPU sent to the pad: {"id": ..., "name": ...} from the
            // panel's GPU selector, or null for Auto - the first GPU in DXGI
            // order. See GpuChoice and protocol/gpus.md. Present as null so
            // init.settings always carries the key.
            { "mantaGpu", null },
            // Tray appearance. Mirrors the menubar block in src/settings.js so a
            // settings.json is portable between the Electron and .NET hosts.
            // metrics is an ordered subset of TrayIcon.MetricOrder.
            // Where a dragged panel was left. Present so the nested merge above
            // has something to merge into.
            { "panel", new Dictionary<string, object> { { "pinned", false } } },
            { "menubar", new Dictionary<string, object>
                {
                    { "metrics", new object[] { "cpu" } },  // cpu|ram|gpu|temp|net|disk|bat
                    { "graph", "levels" },                  // levels|bars|line|off
                    { "text", true },                       // numbers - tooltip on Windows
                    { "ticks", true },                      // quarter-scale marks
                } },
        };

        /// <summary>
        /// Keys whose value is an object that must be merged key-by-key rather
        /// than replaced. The panel sends these whole, but a hand-edited
        /// settings.json routinely carries only the one field someone changed,
        /// and replacing the object would silently drop the others.
        /// </summary>
        private static readonly string[] Nested = { "theme", "menubar", "panel" };

        /// <summary>
        /// Pauses between attempts to open a settings.json that exists but is
        /// busy: 375 ms in all, then this session gives up on it.
        /// </summary>
        private static readonly int[] OpenRetryMs = { 25, 50, 100, 200 };

        private void Load()
        {
            _d = Defaults();
            if (!File.Exists(_path)) { Log.Info("settings: first run, using defaults (" + _path + ")"); return; }

            // Reading the bytes and parsing them fail for different reasons and
            // must not be handled alike. A file that cannot be OPENED - held
            // with no sharing by an antivirus scan or a sync tool at startup -
            // used to take the corrupt-file path below: defaults for the
            // session, a .corrupt copy that failed on the same lock, and then
            // the first change in the panel saved defaults plus that change
            // over the user's real file, mantaGpu and all. Its content is
            // unknown, not bad, so it is retried briefly and, if still busy,
            // left exactly as it is for this whole session.
            string text;
            try
            {
                text = ReadWithRetry(_path);
            }
            catch (Exception e) when (e is FileNotFoundException || e is DirectoryNotFoundException)
            {
                // Gone between the check and the open: nothing there to keep.
                Log.Info("settings: first run, using defaults (" + _path + ")");
                return;
            }
            catch (Exception e)
            {
                _unreadable = e.Message;
                Log.Error("settings: cannot open " + _path + " (" + e.Message + "); using defaults for this session " +
                          "and not saving any change, so the file is kept as it is - restart the app to read it");
                return;
            }

            try
            {
                var parsed = _js.DeserializeObject(text) as Dictionary<string, object>;
                if (parsed == null) throw new InvalidDataException("not a JSON object");
                _d = FromSaved(parsed);
                Log.Info("settings loaded from " + _path);
            }
            catch (Exception e)
            {
                // Keep the bad file. Silently reverting to defaults is how a
                // user loses their configuration and nobody ever finds out why.
                Log.Error("settings unreadable, using defaults: " + e.Message);
                try { File.Copy(_path, _path + ".corrupt", true); } catch { }
                _d = Defaults();
            }
        }

        /// <summary>
        /// The file's text, retrying an open that fails for an I/O reason
        /// (sharing violation, lock, access denied) for OpenRetryMs. The last
        /// failure is thrown. File.ReadAllText shares for reading only, so a
        /// writer that still has the file open also counts as busy, rather
        /// than being read half-written.
        /// </summary>
        private static string ReadWithRetry(string path)
        {
            for (int attempt = 0; ; attempt++)
            {
                try
                {
                    string text = File.ReadAllText(path);
                    if (attempt > 0) Log.Info("settings: " + path + " was busy, read on attempt " + (attempt + 1));
                    return text;
                }
                catch (Exception e) when ((e is IOException || e is UnauthorizedAccessException) && attempt < OpenRetryMs.Length)
                {
                    System.Threading.Thread.Sleep(OpenRetryMs[attempt]);
                }
            }
        }

        /// <summary>
        /// Defaults overlaid with a parsed settings.json, as Load uses them:
        /// the nested blocks merged field by field (MergeNested) and pollMs
        /// held to what the sampling timer can use (NormalisePollMs). Logs
        /// every value it does not take. Also run by --check-protocol.
        /// </summary>
        internal static Dictionary<string, object> FromSaved(Dictionary<string, object> saved)
        {
            var d = Defaults();
            foreach (var kv in saved)
            {
                if (Array.IndexOf(Nested, kv.Key) >= 0) MergeNested(d, kv.Key, kv.Value);
                else d[kv.Key] = kv.Value;
            }
            NormalisePollMs(d);
            return d;
        }

        /// <summary>
        /// Merge a saved theme / menubar / panel into its default, one level
        /// deep, so a partial object does not wipe the rest. The same rule as
        /// the Linux host (settings.py _merge_nested): a value that is not an
        /// object, or a field whose JSON type differs from its default's
        /// (theme.base: ["white"], menubar.metrics: "cpu", panel.pinned: 1),
        /// keeps the default and is logged, so it never reaches the panel in
        /// init.settings. A null block keeps the default quietly. Fields with
        /// no default (panel.x / panel.y) are kept as saved; their reader
        /// checks them.
        ///
        /// Before, a non-object replaced the default outright - "theme":
        /// "white" went to the panel as a string - and fields were copied
        /// whatever their type.
        /// </summary>
        private static void MergeNested(Dictionary<string, object> d, string key, object saved)
        {
            if (saved == null) return;
            if (!(d.TryGetValue(key, out var existing) && existing is Dictionary<string, object> cur))
            {
                d[key] = saved;   // not reached: every Nested key has an object default
                return;
            }
            if (!(saved is Dictionary<string, object> incoming))
            {
                Log.Warn("settings: \"" + key + "\" is " + A(JsonType(saved)) + ", not an object - using the default");
                return;
            }
            foreach (var f in incoming)
            {
                if (cur.TryGetValue(f.Key, out var want) && want != null && JsonType(f.Value) != JsonType(want))
                {
                    Log.Warn("settings: \"" + key + "." + f.Key + "\" is " + A(JsonType(f.Value)) +
                             ", not " + A(JsonType(want)) + " - using the default");
                    continue;
                }
                cur[f.Key] = f.Value;
            }
        }

        /// <summary>The JSON type of a value as JavaScriptSerializer (or Defaults) holds it.</summary>
        internal static string JsonType(object v)
        {
            switch (v)
            {
                case null: return "null";
                case bool _: return "boolean";
                case string _: return "string";
                case System.Collections.IDictionary _: return "object";
                case System.Collections.IEnumerable _: return "array";
                case int _: case long _: case decimal _: case double _: case float _:
                case short _: case byte _: case uint _: case ulong _: case sbyte _: case ushort _:
                    return "number";
                default: return v.GetType().Name;
            }
        }

        private static string A(string word) => ("aeiou".IndexOf(word[0]) >= 0 ? "an " : "a ") + word;

        public const int PollMsMin = 250, PollMsMax = 5000, PollMsDefault = 1000;

        /// <summary>
        /// pollMs as whole milliseconds held to 250..5000, or null when the
        /// value is not a number at all. The same rule as the macOS
        /// (Settings.pollMs) and Linux (settings.poll_ms) hosts: a JSON number
        /// or a numeric string counts, truncated toward zero; a boolean,
        /// array, object, NaN or infinity does not.
        ///
        /// Not Get&lt;int&gt;: Convert.ChangeType turns true into 1, which is
        /// back-to-back polling, and an integer too big for int into the
        /// fallback rather than the 5000 ceiling.
        /// </summary>
        public static int? PollMs(object v) =>
            PollNumber(v, out double d) ? (int)Math.Max(PollMsMin, Math.Min(PollMsMax, d)) : (int?)null;

        /// <summary>A finite JSON number or numeric string, before the hold.</summary>
        private static bool PollNumber(object v, out double d)
        {
            d = 0;
            switch (v)
            {
                case null:
                case bool _:
                    return false;
                case string s:
                    if (!double.TryParse(s.Trim(), System.Globalization.NumberStyles.Float,
                                         System.Globalization.CultureInfo.InvariantCulture, out d)) return false;
                    break;
                case int _: case long _: case decimal _: case double _: case float _:
                case short _: case byte _: case uint _: case ulong _: case sbyte _: case ushort _:
                    d = Convert.ToDouble(v, System.Globalization.CultureInfo.InvariantCulture);
                    break;
                default:
                    return false;
            }
            return !double.IsNaN(d) && !double.IsInfinity(d);
        }

        /// <summary>
        /// Hold a hand-edited pollMs to what the sampling timer can use, at
        /// load, so init.settings.pollMs (which the panel's POLL RATE buttons
        /// read) is the interval the host actually runs. Unclamped, 0 or a
        /// negative value threw from Timer.Interval and the app never started,
        /// 1 polled LibreHardwareMonitor back to back, and an hour froze the
        /// panel, tray and pad after the first sample. The file keeps the
        /// hand-edited value until any setting is next saved, which writes
        /// this one.
        /// </summary>
        private static void NormalisePollMs(Dictionary<string, object> d)
        {
            d.TryGetValue("pollMs", out var raw);
            int use = PollMs(raw) ?? PollMsDefault;
            if (!(raw is int i && i == use))
            {
                string shown;
                try { shown = new JavaScriptSerializer().Serialize(raw); } catch { shown = raw?.GetType().Name ?? "null"; }
                if (!PollNumber(raw, out double n))
                    Log.Warn("settings: pollMs " + shown + " is not a number of milliseconds, using " + use);
                else if (n < PollMsMin || n > PollMsMax)
                    Log.Warn("settings: pollMs " + shown + " is outside " + PollMsMin + ".." + PollMsMax + " ms, using " + use);
                else
                    Log.Info("settings: pollMs " + shown + " read as " + use + " ms");
            }
            d["pollMs"] = use;
        }

        public object All() => _d;

        public T Get<T>(string key, T fallback = default(T))
        {
            if (!_d.TryGetValue(key, out var v) || v == null) return fallback;

            // Hand back a value that is already the right type untouched.
            //
            // Convert.ChangeType only handles IConvertible, and the nested
            // blocks deserialise to Dictionary<string, object>, which is not.
            // So Get<object>("menubar") threw, was swallowed by the catch, and
            // returned null - meaning TrayIcon.Config.From never saw a single
            // saved value and the tray silently ran on defaults no matter what
            // was chosen in Settings. Same for the panel's saved position.
            if (v is T typed) return typed;

            try { return (T)Convert.ChangeType(v, typeof(T), System.Globalization.CultureInfo.InvariantCulture); }
            catch { return fallback; }
        }

        public string Accent()
        {
            var t = _d.TryGetValue("theme", out var v) ? v as Dictionary<string, object> : null;
            if (t != null && t.TryGetValue("accent", out var a) && a is string s && s.Length > 0) return s;
            return "lime";
        }

        public string Base()
        {
            var t = _d.TryGetValue("theme", out var v) ? v as Dictionary<string, object> : null;
            if (t != null && t.TryGetValue("base", out var b) && b is string s && s.Length > 0) return s;
            return "oceanic";
        }

        /// <summary>
        /// False keeps changes in memory and never writes the file. For a
        /// self-check started beside a running instance: the two may share
        /// this settings.json (same folder, or both in %APPDATA%), and since
        /// Save writes the whole dictionary, whichever saved last would
        /// silently undo the other's changes.
        /// </summary>
        public bool Persist { get; set; } = true;

        public void Set(string key, object value)
        {
            _d[key] = value;
            if (!Persist) return;
            if (_unreadable != null)
            {
                // The file on disk holds settings this session never read.
                // Save writes the whole dictionary - defaults plus this one
                // change - so writing now would replace all of them.
                Log.Warn("settings: \"" + key + "\" not saved - " + _path + " could not be opened at startup, " +
                         "and saving now would replace it with defaults; the change applies until the app quits");
                return;
            }
            Save();
        }

        private void Save()
        {
            try
            {
                string tmp = _path + ".tmp";
                File.WriteAllText(tmp, _js.Serialize(_d));
                // Replace is atomic where supported; fall back for first write
                // or across a filesystem that will not do it.
                if (File.Exists(_path)) File.Replace(tmp, _path, null);
                else File.Move(tmp, _path);
            }
            catch (Exception e)
            {
                Log.Warn("settings save failed: " + e.Message);
            }
        }
    }
}
