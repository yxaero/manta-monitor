using System;
using System.Drawing;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using Microsoft.Win32;

namespace MantaMonitor
{
    /// <summary>Win32 odds and ends: real tray-icon bounds, and launch at login.</summary>
    public static class Shell
    {
        // ── tray icon rectangle ─────────────────────────────────────────────
        [StructLayout(LayoutKind.Sequential)]
        private struct NOTIFYICONIDENTIFIER
        {
            public int cbSize;
            public IntPtr hWnd;
            public uint uID;
            public Guid guidItem;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct RECT { public int Left, Top, Right, Bottom; }

        [DllImport("shell32.dll", SetLastError = true)]
        private static extern int Shell_NotifyIconGetRect(ref NOTIFYICONIDENTIFIER id, out RECT rect);

        /// <summary>
        /// Where the tray icon actually is on screen.
        ///
        /// NotifyIcon does not expose this, so the panel was being positioned
        /// from the mouse cursor - which is right only if the user clicked the
        /// icon, and wrong for every other route in (the context menu, a second
        /// instance, a keyboard activation). Shell_NotifyIconGetRect is the
        /// supported answer; it needs the owning HWND and icon id, which live in
        /// NotifyIcon's private fields.
        ///
        /// Returns null if anything is unavailable - the icon is hidden in the
        /// overflow flyout, or the internals changed - so callers must keep a
        /// fallback.
        /// </summary>
        public static Rectangle? TrayIconBounds(NotifyIcon icon)
        {
            try
            {
                var t = typeof(NotifyIcon);
                var windowField = t.GetField("window", BindingFlags.NonPublic | BindingFlags.Instance);
                var idField = t.GetField("id", BindingFlags.NonPublic | BindingFlags.Instance);
                if (windowField == null || idField == null) return null;

                var window = windowField.GetValue(icon) as NativeWindow;
                if (window == null || window.Handle == IntPtr.Zero) return null;

                var nid = new NOTIFYICONIDENTIFIER
                {
                    hWnd = window.Handle,
                    uID = Convert.ToUInt32(idField.GetValue(icon)),
                    guidItem = Guid.Empty,
                };
                nid.cbSize = Marshal.SizeOf(nid);

                if (Shell_NotifyIconGetRect(ref nid, out RECT r) != 0) return null;   // S_OK == 0
                var rect = Rectangle.FromLTRB(r.Left, r.Top, r.Right, r.Bottom);
                return rect.Width > 0 && rect.Height > 0 ? rect : (Rectangle?)null;
            }
            catch (Exception e)
            {
                Log.Warn("tray bounds unavailable: " + e.Message);
                return null;
            }
        }

        // ── launch at login ─────────────────────────────────────────────────
        private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
        private const string ValueName = "Manta Monitor";

        /// <summary>
        /// HKCU Run, not a scheduled task or an all-users key: this is a
        /// portable app, so it must not need admin and must not leave anything
        /// behind that a standard user cannot remove themselves.
        /// </summary>
        public static bool GetLaunchAtLogin()
        {
            try
            {
                using (var k = Registry.CurrentUser.OpenSubKey(RunKey))
                    return k?.GetValue(ValueName) != null;
            }
            catch (Exception e) { Log.Warn("read run key: " + e.Message); return false; }
        }

        public static void SetLaunchAtLogin(bool on)
        {
            try
            {
                using (var k = Registry.CurrentUser.OpenSubKey(RunKey, true))
                {
                    if (k == null) return;
                    if (on) k.SetValue(ValueName, "\"" + Application.ExecutablePath + "\"");
                    else k.DeleteValue(ValueName, false);
                }
                Log.Info("launch at login -> " + on);
            }
            catch (Exception e) { Log.Warn("write run key: " + e.Message); }
        }
    }
}
