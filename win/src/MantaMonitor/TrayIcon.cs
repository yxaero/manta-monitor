using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace MantaMonitor
{
    /// <summary>
    /// Live-drawn CPU bar wall, ported from the Electron build's drawTrayIcon.
    /// Unlike that one it renders at the system's actual tray icon size rather
    /// than a fixed 32px, so it stays crisp at 125% and 150% DPI where Windows
    /// asks for 20 and 24 pixels.
    /// </summary>
    public static class TrayIcon
    {
        private static readonly Dictionary<string, Color> Accents = new Dictionary<string, Color>
        {
            { "mono",   Color.FromArgb(242, 245, 250) },
            { "lime",   Color.FromArgb(200, 241,  53) },
            { "orange", Color.FromArgb(255, 122,  26) },
            { "red",    Color.FromArgb(255,  59,  71) },
            { "blue",   Color.FromArgb( 58, 160, 255) },
            { "aqua",   Color.FromArgb( 52, 226, 196) },
            { "violet", Color.FromArgb(167, 139, 255) },
        };

        [DllImport("user32.dll")] private static extern bool DestroyIcon(IntPtr hIcon);

        public static Icon Render(IList<double> history, string accent, bool armed, bool connected)
        {
            int px = Math.Max(16, SystemInformation.SmallIconSize.Width);
            var acc = Accents.TryGetValue(accent ?? "lime", out var c) ? c : Accents["lime"];
            var idle = Color.FromArgb(140, 150, 165);

            using (var bmp = new Bitmap(px, px))
            {
                using (var g = Graphics.FromImage(bmp))
                {
                    g.Clear(Color.Transparent);
                    g.SmoothingMode = SmoothingMode.None;

                    const int bars = 8;
                    float slot = px / (float)bars;
                    float w = Math.Max(1f, slot - Math.Max(1f, px / 16f));
                    float baseline = px - Math.Max(1f, px / 16f);

                    for (int i = 0; i < bars; i++)
                    {
                        double v = 0;
                        int idx = history.Count - bars + i;
                        if (idx >= 0 && idx < history.Count) v = history[idx];
                        float h = (float)Math.Max(px / 16f, v / 100.0 * (baseline - 1));
                        using (var b = new SolidBrush(v > 70 ? acc : idle))
                            g.FillRectangle(b, i * slot, baseline - h, w, h);
                    }

                    if (armed)
                    {
                        float d = Math.Max(4f, px / 3.2f);
                        using (var b = new SolidBrush(connected ? acc : Color.FromArgb(255, 194, 77)))
                        {
                            g.SmoothingMode = SmoothingMode.AntiAlias;
                            g.FillEllipse(b, px - d, 0, d, d);
                        }
                    }
                }

                IntPtr hIcon = bmp.GetHicon();
                try { return (Icon)Icon.FromHandle(hIcon).Clone(); }
                finally { DestroyIcon(hIcon); }
            }
        }
    }
}
