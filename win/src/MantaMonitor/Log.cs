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
        /// <summary>Past this the log is moved to manta-monitor.log.1 and a new one started.</summary>
        internal const long MaxBytes = 2 * 1024 * 1024;

        private static readonly object Gate = new object();
        private static string _path;

        /// <summary>
        /// Roughly how big the file is: its length at the last check plus what
        /// this process has appended since. Another instance writing the same
        /// folder (a self-check beside the tray app) is not counted, so this
        /// only decides when to LOOK at the real length.
        /// </summary>
        private static long _approxBytes;

        public static string Path => _path;

        public static void Init()
        {
            try
            {
                var dir = AppPaths.Data;
                Directory.CreateDirectory(dir);
                _path = System.IO.Path.Combine(dir, "manta-monitor.log");
                lock (Gate) RotateIfFull();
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
                try
                {
                    // Checked while running too, not just at start: this is a
                    // tray app that stays up for weeks.
                    if (_approxBytes > MaxBytes) RotateIfFull();
                    var text = line + Environment.NewLine;
                    File.AppendAllText(_path, text, Encoding.UTF8);
                    _approxBytes += Encoding.UTF8.GetByteCount(text);
                }
                catch { /* never let a log line take down the app */ }
            }
        }

        /// <summary>
        /// Past MaxBytes, MOVE the log to .1 (replacing the previous .1) so the
        /// next line starts a fresh file. Caller holds Gate.
        ///
        /// This used to File.Copy the log to .1 and carry on appending to the
        /// original, which rotated nothing: the log grew without limit, and
        /// every start past 2 MB wrote another full copy, so the folder held
        /// twice the log. Measured: a 2,263,942-byte log was still there, 511
        /// bytes longer, after each of two runs, with .1 a copy of it.
        /// </summary>
        private static void RotateIfFull()
        {
            try
            {
                var fi = new FileInfo(_path);
                long len = fi.Exists ? fi.Length : 0;
                if (len > MaxBytes)
                {
                    string old = _path + ".1";
                    if (File.Exists(old)) File.Delete(old);
                    File.Move(_path, old);
                    len = 0;
                }
                _approxBytes = len;
            }
            catch (Exception)
            {
                // Held open by something else this instant (a viewer, a
                // scanner): keep appending, and look again after a while
                // rather than on every line.
                _approxBytes = 0;
            }
        }
    }
}
