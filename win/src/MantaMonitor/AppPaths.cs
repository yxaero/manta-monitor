using System;
using System.IO;

namespace MantaMonitor
{
    /// <summary>
    /// Where the app's two kinds of file live.
    ///
    /// Unzipping used to drop 37 items in front of the user. macOS hands them a
    /// single .app because a bundle is a folder Finder presents as one thing;
    /// Windows has no such concept, so the next best is to keep exactly one
    /// thing at the top level and put everything else one level down.
    ///
    /// That splits into:
    ///
    ///   Payload - what shipped. DLLs, ui/, Bridge.js, the licences. Read-only
    ///             in practice, and replaced wholesale by an upgrade.
    ///   Data    - what the app writes. settings.json, the log, the WebView
    ///             cache. Must survive an upgrade, so it is NEVER inside
    ///             Payload.
    ///
    /// Three layouts resolve through the same properties:
    ///
    ///   dev      bin\Release\net48\   - everything flat beside the exe
    ///   folder   Manta Monitor.exe + app\
    ///   single   Manta Monitor.exe alone, payload embedded as resources
    ///
    /// Nothing else in the app needs to know which one it is running in.
    /// </summary>
    internal static class AppPaths
    {
        private static readonly object Gate = new object();
        private static string _payload, _data;

        /// <summary>The folder holding the exe. Always writable-or-not as found.</summary>
        public static string ExeDir => AppDomain.CurrentDomain.BaseDirectory;

        /// <summary>
        /// Shipped payload. app\ when packaged as a folder, else beside the exe.
        ///
        /// In the single-file layout the files are embedded instead, and this
        /// still points at the exe's own folder - callers that can be served
        /// from resources check Bundle.Has first, and the rest degrade to a
        /// path that simply has nothing in it.
        /// </summary>
        public static string Payload
        {
            get
            {
                if (_payload != null) return _payload;
                lock (Gate)
                {
                    if (_payload == null)
                    {
                        string app = Path.Combine(ExeDir, "app");
                        _payload = Directory.Exists(app) ? app : ExeDir;
                    }
                }
                return _payload;
            }
        }

        /// <summary>
        /// Runtime state. data\ beside the exe so the whole thing still travels
        /// on a USB stick, falling back to %APPDATA% when that is not writable
        /// - Program Files, a network share, a locked-down machine.
        /// </summary>
        public static string Data
        {
            get
            {
                if (_data != null) return _data;
                lock (Gate)
                {
                    if (_data == null) _data = ResolveData();
                }
                return _data;
            }
        }

        private static string ResolveData()
        {
            string beside = Path.Combine(ExeDir, "data");
            try
            {
                Directory.CreateDirectory(beside);
                // Probe rather than guess from the path: "is it under Program
                // Files" is not the same question as "can I write here".
                string probe = Path.Combine(beside, ".probe");
                File.WriteAllText(probe, "");
                File.Delete(probe);
                Migrate(beside);
                return beside;
            }
            catch { }

            string roaming = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Manta Monitor");
            try { Directory.CreateDirectory(roaming); } catch { }
            return roaming;
        }

        /// <summary>
        /// Carry a pre-data\ settings.json forward. Earlier builds wrote it
        /// beside the exe; someone upgrading in place would otherwise silently
        /// get defaults back and have to redo their settings.
        /// </summary>
        private static void Migrate(string data)
        {
            try
            {
                string old = Path.Combine(ExeDir, "settings.json");
                string now = Path.Combine(data, "settings.json");
                if (File.Exists(old) && !File.Exists(now)) File.Move(old, now);
            }
            catch { /* best effort - a failed migration must not stop startup */ }
        }

        /// <summary>A file in the shipped payload.</summary>
        public static string InPayload(params string[] parts)
        {
            string p = Payload;
            foreach (var s in parts) p = Path.Combine(p, s);
            return p;
        }

        /// <summary>A file the app writes.</summary>
        public static string InData(string name) => Path.Combine(Data, name);
    }
}
