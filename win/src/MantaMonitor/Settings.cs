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
    /// </summary>
    public sealed class Settings
    {
        private readonly string _path;
        private readonly JavaScriptSerializer _js = new JavaScriptSerializer();
        private Dictionary<string, object> _d;

        public Settings()
        {
            _path = ResolvePath();
            Load();
        }

        public string Path => _path;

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
            // Substring match against a GPU adapter name (see sensors.txt from
            // --sensors). Empty means auto-pick: most dedicated VRAM, vendor as
            // tie-break. Needed on machines with two real discrete GPUs, where
            // that heuristic has no principled way to know which one you mean.
            { "gpuOverride", "" },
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

        private void Load()
        {
            _d = Defaults();
            if (!File.Exists(_path)) { Log.Info("settings: first run, using defaults (" + _path + ")"); return; }
            try
            {
                var parsed = _js.DeserializeObject(File.ReadAllText(_path)) as Dictionary<string, object>;
                if (parsed == null) throw new InvalidDataException("not a JSON object");
                foreach (var kv in parsed)
                {
                    // One level deep, so a partial theme, menubar or panel
                    // object does not wipe the rest.
                    //
                    // TryGetValue, not the indexer. A nested key with no entry
                    // in Defaults threw KeyNotFoundException here, the catch
                    // below treated that as a corrupt file, and EVERY setting
                    // reverted - which is precisely the failure this class was
                    // written to avoid. "panel" was exactly that case: written
                    // the first time the user dragged the panel, and fatal to
                    // their configuration on the very next launch.
                    if (Array.IndexOf(Nested, kv.Key) >= 0 &&
                        kv.Value is Dictionary<string, object> incoming &&
                        _d.TryGetValue(kv.Key, out var existing) &&
                        existing is Dictionary<string, object> cur)
                    {
                        foreach (var tk in incoming) cur[tk.Key] = tk.Value;
                    }
                    else _d[kv.Key] = kv.Value;
                }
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

        public void Set(string key, object value)
        {
            _d[key] = value;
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
