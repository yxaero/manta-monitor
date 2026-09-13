using System;
using System.IO;
using System.Text;
using System.Windows.Forms;

namespace MantaMonitor
{
    /// <summary>
    /// Minimal rolling file log. The Electron build had no logging at all -
    /// every failure path was a console.error into a stdout that goes nowhere
    /// in a packaged GUI app, so "my temperatures are blank" was
    /// undiagnosable. Support needs a file.
    /// </summary>
    public static class Log
    {
        private static readonly object Gate = new object();
        private static string _path;

        public static string Path => _path;

        public static void Init()
        {
            try
            {
                var dir = System.IO.Path.Combine(
                    System.IO.Path.GetDirectoryName(Application.ExecutablePath) ?? ".", "logs");
                Directory.CreateDirectory(dir);
                _path = System.IO.Path.Combine(dir, "manta-monitor.log");
                if (File.Exists(_path) && new FileInfo(_path).Length > 2 * 1024 * 1024)
                    File.Copy(_path, _path + ".1", true);
            }
            catch { _path = null; }
            Info("--- start " + Application.ProductVersion + " ---");
        }

        public static void Info(string m) => Write("INFO", m);
        public static void Warn(string m) => Write("WARN", m);
        public static void Error(string m) => Write("ERR ", m);

        private static void Write(string lvl, string msg)
        {
            var line = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss.fff") + " " + lvl + " " + msg;
            System.Diagnostics.Debug.WriteLine(line);
            if (_path == null) return;
            lock (Gate)
            {
                try { File.AppendAllText(_path, line + Environment.NewLine, Encoding.UTF8); }
                catch { /* never let a log line take down the app */ }
            }
        }
    }
}
