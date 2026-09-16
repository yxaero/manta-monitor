using System;
using System.Collections.Generic;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;

namespace MantaMonitor
{
    /// <summary>
    /// Finds the payload, wherever the packager put it.
    ///
    /// Two shipping layouts, one binary:
    ///
    ///   folder  Manta Monitor.exe + app\   - dependencies on disk in app\
    ///   single  Manta Monitor.exe          - dependencies embedded as
    ///                                        resources named payload/...
    ///
    /// Build with -p:Bundle=single to embed; otherwise app\ is used. Install()
    /// must run before anything touches a type from a shipped DLL, which is why
    /// Program.Main does nothing else first.
    ///
    /// Managed assemblies are loaded with Assembly.Load(byte[]) rather than
    /// merged with ILMerge/ILRepack. That matters: merging rewrites assembly
    /// identity, and LibreHardwareMonitorLib finds its own kernel driver through
    /// its own embedded resources. Loading each assembly whole leaves it intact.
    /// </summary>
    internal static class Bundle
    {
        private const string Prefix = "payload/";

        private static Assembly Self => typeof(Bundle).Assembly;

        private static readonly Dictionary<string, Assembly> Loaded =
            new Dictionary<string, Assembly>(StringComparer.OrdinalIgnoreCase);

        /// <summary>
        /// Normalised relative path -> the resource name as actually embedded.
        ///
        /// Both spellings are needed: MSBuild's %(RecursiveDir) produces
        /// backslashes, so a nested file embeds as payload/ui\assets\x.png,
        /// while every caller asks for "ui/assets/x.png".
        /// </summary>
        private static Dictionary<string, string> _map;

        private static Dictionary<string, string> Map
        {
            get
            {
                if (_map != null) return _map;
                var m = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                try
                {
                    foreach (var n in Self.GetManifestResourceNames())
                    {
                        if (!n.StartsWith(Prefix, StringComparison.OrdinalIgnoreCase)) continue;
                        m[Norm(n.Substring(Prefix.Length))] = n;
                    }
                }
                catch { }
                return _map = m;
            }
        }

        private static string Norm(string s) => s == null ? null : s.Replace('\\', '/');

        /// <summary>True when this build carries its payload inside the exe.</summary>
        public static bool Embedded => Map.Count > 0;

        /// <summary>relPath uses forward slashes, e.g. "ui/index.html".</summary>
        public static bool Has(string relPath) => relPath != null && Map.ContainsKey(Norm(relPath));

        /// <summary>Open an embedded payload file, or null if not carried.</summary>
        public static Stream Open(string relPath) =>
            relPath != null && Map.TryGetValue(Norm(relPath), out var actual)
                ? Self.GetManifestResourceStream(actual)
                : null;

        public static byte[] Read(string relPath)
        {
            using (var s = Open(relPath))
            {
                if (s == null) return null;
                using (var ms = new MemoryStream())
                {
                    s.CopyTo(ms);
                    return ms.ToArray();
                }
            }
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool SetDllDirectory(string path);

        public static void Install()
        {
            AppDomain.CurrentDomain.AssemblyResolve += Resolve;

            // WebView2Loader.dll is native, so the CLR's probing path does not
            // apply to it and it cannot be loaded from a resource stream. Point
            // the Windows loader at wherever it actually is.
            try
            {
                string dir = Embedded ? ExtractNative() : AppPaths.Payload;
                if (dir != null) SetDllDirectory(dir);
            }
            catch { /* WebView2 reports its own failure with an actionable dialog */ }

            // A single-file build still has to hand over the licences it is
            // redistributing under - MIT for the libraries, SIL OFL for the
            // fonts. Written once, beside the settings.
            if (Embedded)
            {
                ExtractDoc("LICENSE");
                ExtractDoc("THIRD-PARTY-NOTICES.md");
            }
        }

        private static void ExtractDoc(string name)
        {
            try
            {
                string dest = AppPaths.InData(name);
                if (File.Exists(dest)) return;
                var bytes = Read(name);
                if (bytes != null) File.WriteAllBytes(dest, bytes);
            }
            catch { /* not worth failing a launch over */ }
        }

        private static Assembly Resolve(object sender, ResolveEventArgs e)
        {
            string simple;
            try { simple = new AssemblyName(e.Name).Name; }
            catch { return null; }
            if (string.IsNullOrEmpty(simple)) return null;

            lock (Loaded)
            {
                if (Loaded.TryGetValue(simple, out var cached)) return cached;

                Assembly a = null;
                try
                {
                    string file = simple + ".dll";
                    if (Has(file))
                    {
                        a = Assembly.Load(Read(file));
                    }
                    else
                    {
                        // Satellite resource assemblies ask for <name>.resources
                        // and legitimately do not exist; returning null lets the
                        // runtime fall back to the neutral culture.
                        string onDisk = Path.Combine(AppPaths.Payload, file);
                        if (File.Exists(onDisk)) a = Assembly.LoadFrom(onDisk);
                    }
                }
                catch (Exception ex)
                {
                    // Before Log.Init this goes nowhere, which is correct: a
                    // failure this early has no log file to go to yet.
                    try { Log.Warn("resolve " + simple + ": " + ex.Message); } catch { }
                    a = null;
                }

                Loaded[simple] = a;     // negative results cached too
                return a;
            }
        }

        /// <summary>
        /// Write the embedded native loader out once, into the data folder.
        ///
        /// This is the one thing the single-file layout cannot keep inside the
        /// exe: Windows has no LoadLibrary-from-memory, and hand-rolling a PE
        /// loader to avoid one 166 KB file would be a poor trade.
        /// </summary>
        private static string ExtractNative()
        {
            const string name = "WebView2Loader.dll";
            if (!Has(name)) return null;

            var bytes = Read(name);
            string dest = AppPaths.InData(name);
            try
            {
                // Rewrite only when missing or a different size, so an upgrade
                // replaces it but an ordinary launch does not touch the disk.
                if (!File.Exists(dest) || new FileInfo(dest).Length != bytes.Length)
                    File.WriteAllBytes(dest, bytes);
            }
            catch (IOException)
            {
                // Locked because another copy of us has it mapped. The file on
                // disk is the one we would have written, so carry on.
            }
            return Path.GetDirectoryName(dest);
        }
    }
}
