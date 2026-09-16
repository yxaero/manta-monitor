using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace MantaMonitor
{
    /// <summary>
    /// Everything the tray needs from a sample, pulled out of the snapshot once
    /// per tick so nothing below here reflects over an anonymous type.
    /// Every field is nullable: "no sensor" and "zero" are different states and
    /// the graph draws them differently.
    /// </summary>
    public struct TrayReading
    {
        public double? CpuLoad, RamPct, GpuLoad, CpuTemp, NetMBs, DiskMBs, BatPct;
    }

    /// <summary>
    /// Live-drawn tray icon, ported from the Electron build's drawTrayIcon.
    ///
    /// Two deliberate departures from the macOS original, both forced by the
    /// notification area:
    ///
    ///  - Everything renders into a SQUARE. macOS has a variable-width
    ///    NSStatusItem, so there bars and line grow wider as metrics are added.
    ///    Windows gives a fixed SystemInformation.SmallIconSize and squashes
    ///    anything else to fit, so instead the square is split into one
    ///    horizontal band per metric. levels needs no such change - it was
    ///    already a fixed square that thins its columns.
    ///
    ///  - There is no text beside the icon. Windows has no equivalent of
    ///    NSStatusItem.title, so the VALUES toggle routes numbers into the
    ///    tooltip instead (see Program.TrayTooltip).
    ///
    /// Unlike the Electron build it renders at the system's actual tray icon
    /// size rather than a fixed 32px, so it stays crisp at 125% and 150% DPI
    /// where Windows asks for 20 and 24 pixels.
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

        /// <summary>Neutral backing, so a short column reads as "low" not "no data".</summary>
        private static readonly Color Track = Color.FromArgb(150, 155, 168);

        /// <summary>Matches the italic MANTA wordmark's slant.</summary>
        private static readonly double Tilt = Math.Tan(17 * Math.PI / 180);

        /// <summary>How many samples the history styles look back over.</summary>
        public const int HistoryDepth = 16;

        /// <summary>The order the panel's buttons are in, and the order drawn left to right.</summary>
        public static readonly string[] MetricOrder = { "cpu", "ram", "gpu", "temp", "net", "disk", "bat" };

        private sealed class Metric
        {
            public string Label;
            public Color? Color;     // null = follow the accent
            public bool AutoScale;   // throughput has no ceiling: range against its own peak
            public Func<TrayReading, double?> Value;
            public Func<TrayReading, string> Text;
        }

        private static readonly Dictionary<string, Metric> Metrics = new Dictionary<string, Metric>
        {
            { "cpu",  new Metric { Label = "CPU",  Color = null,
                        Value = r => r.CpuLoad,  Text = r => N(r.CpuLoad, "%") } },
            { "ram",  new Metric { Label = "RAM",  Color = System.Drawing.Color.FromArgb( 58, 160, 255),
                        Value = r => r.RamPct,   Text = r => N(r.RamPct, "%") } },
            { "gpu",  new Metric { Label = "GPU",  Color = System.Drawing.Color.FromArgb(167, 139, 255),
                        Value = r => r.GpuLoad,  Text = r => N(r.GpuLoad, "%") } },
            // Temperature needs a floor as well as a ceiling: 30-100 C spans the
            // column, or an idle 35 C machine would show a third of a bar filled
            // and read as load.
            { "temp", new Metric { Label = "TEMP", Color = System.Drawing.Color.FromArgb(255, 122,  26),
                        Value = r => r.CpuTemp.HasValue ? (double?)((r.CpuTemp.Value - 30) / 70 * 100) : null,
                        Text = r => N(r.CpuTemp, "°") } },
            { "net",  new Metric { Label = "NET",  Color = System.Drawing.Color.FromArgb( 52, 226, 196), AutoScale = true,
                        Value = r => r.NetMBs,   Text = r => F1(r.NetMBs, "M") } },
            { "disk", new Metric { Label = "DISK", Color = System.Drawing.Color.FromArgb(255, 194,  77), AutoScale = true,
                        Value = r => r.DiskMBs,  Text = r => N(r.DiskMBs, "M") } },
            { "bat",  new Metric { Label = "BATT", Color = System.Drawing.Color.FromArgb( 90, 220, 130),
                        Value = r => r.BatPct,   Text = r => N(r.BatPct, "%") } },
        };

        private static string N(double? v, string suffix) =>
            v.HasValue ? Math.Round(v.Value).ToString("0") + suffix : "--";
        private static string F1(double? v, string suffix) =>
            v.HasValue ? v.Value.ToString("0.0") + suffix : "--";

        public static bool Known(string id) => id != null && Metrics.ContainsKey(id);
        public static double? Read(TrayReading r, string id) =>
            Metrics.TryGetValue(id, out var m) ? m.Value(r) : null;
        public static string LabelOf(string id) =>
            Metrics.TryGetValue(id, out var m) ? m.Label : (id ?? "").ToUpperInvariant();
        public static string TextOf(TrayReading r, string id) =>
            Metrics.TryGetValue(id, out var m) ? m.Text(r) : "--";

        /// <summary>Tray appearance, read from settings with every field defaulted.</summary>
        public sealed class Config
        {
            public List<string> Ids = new List<string> { "cpu" };
            public string Graph = "levels";
            public bool Text = true;
            public bool Ticks = true;

            public static Config From(Settings s)
            {
                var c = new Config();
                var raw = s?.Get<object>("menubar") as Dictionary<string, object>;
                if (raw == null) return c;

                if (raw.TryGetValue("metrics", out var m) && m is System.Collections.IEnumerable seq &&
                    !(m is string))
                {
                    var list = seq.Cast<object>()
                        .Select(x => Convert.ToString(x))
                        .Where(Known)
                        .Distinct()
                        .ToList();
                    // An empty selection would draw an empty icon, which reads as
                    // a crash rather than as a choice.
                    if (list.Count > 0) c.Ids = list;
                }
                if (raw.TryGetValue("graph", out var g) && g is string gs &&
                    (gs == "levels" || gs == "bars" || gs == "line" || gs == "off")) c.Graph = gs;
                if (raw.TryGetValue("text", out var t)) c.Text = ToBool(t, true);
                if (raw.TryGetValue("ticks", out var k)) c.Ticks = ToBool(k, true);
                return c;
            }

            private static bool ToBool(object v, bool fallback)
            {
                if (v is bool b) return b;
                try { return Convert.ToBoolean(v); } catch { return fallback; }
            }
        }

        [DllImport("user32.dll")] private static extern bool DestroyIcon(IntPtr hIcon);

        /// <summary>
        /// history maps a metric id to its recent raw values, oldest first -
        /// percentages for most, MB/s for the throughput pair, which Series then
        /// auto-ranges. levels reads only the newest sample.
        /// </summary>
        public static Icon Render(Config cfg, IDictionary<string, List<double>> history,
                                  string accent, bool armed, bool connected)
        {
            cfg = cfg ?? new Config();
            history = history ?? new Dictionary<string, List<double>>();
            int sq = Math.Max(16, SystemInformation.SmallIconSize.Width);
            var acc = Accents.TryGetValue(accent ?? "lime", out var c) ? c : Accents["lime"];

            var buf = new byte[sq * sq * 4];     // BGRA, straight alpha, all transparent

            if (cfg.Graph == "off") { if (!DrawLogo(buf, sq, acc)) DrawLevels(buf, sq, cfg, history, acc); }
            else if (cfg.Graph == "levels") DrawLevels(buf, sq, cfg, history, acc);
            else DrawBands(buf, sq, cfg, history, acc);

            if (armed) DrawPip(buf, sq, connected ? acc : Color.FromArgb(255, 194, 77));

            using (var bmp = new Bitmap(sq, sq, PixelFormat.Format32bppArgb))
            {
                var data = bmp.LockBits(new Rectangle(0, 0, sq, sq),
                                        ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
                try
                {
                    // Stride can exceed width*4, so copy one row at a time rather
                    // than assuming the buffer is contiguous.
                    for (int y = 0; y < sq; y++)
                        Marshal.Copy(buf, y * sq * 4, data.Scan0 + y * data.Stride, sq * 4);
                }
                finally { bmp.UnlockBits(data); }

                IntPtr hIcon = bmp.GetHicon();
                try { return (Icon)Icon.FromHandle(hIcon).Clone(); }
                finally { DestroyIcon(hIcon); }
            }
        }

        // ── pixel helpers ──────────────────────────────────────────────────
        // Px overwrites, Blend composites. Matching the Electron build exactly:
        // the columns are painted with Px so a fill replaces its own track, and
        // the scale ticks are darkened in with Blend so they read against both.

        private static void Px(byte[] b, int sq, int x, int y, Color c, double alpha)
        {
            if (x < 0 || y < 0 || x >= sq || y >= sq) return;
            int a = (int)Math.Round(Math.Max(0, Math.Min(255, alpha)));
            int i = (y * sq + x) * 4;
            b[i] = c.B; b[i + 1] = c.G; b[i + 2] = c.R; b[i + 3] = (byte)a;
        }

        private static void Blend(byte[] b, int sq, int x, int y, Color c, double alpha)
        {
            if (x < 0 || y < 0 || x >= sq || y >= sq) return;
            int i = (y * sq + x) * 4;
            double sa = Math.Max(0, Math.Min(255, alpha)) / 255.0, da = b[i + 3] / 255.0;
            double oa = sa + da * (1 - sa);
            if (oa <= 0) return;
            b[i]     = (byte)Math.Round((c.B * sa + b[i]     * da * (1 - sa)) / oa);
            b[i + 1] = (byte)Math.Round((c.G * sa + b[i + 1] * da * (1 - sa)) / oa);
            b[i + 2] = (byte)Math.Round((c.R * sa + b[i + 2] * da * (1 - sa)) / oa);
            b[i + 3] = (byte)Math.Round(oa * 255);
        }

        /// <summary>
        /// One metric's history normalised to 0-100. Throughput has no natural
        /// ceiling, so it is auto-ranged against its own recent peak - floored at
        /// 8 MB/s, or an idle link would amplify its own noise to full scale.
        /// Everything else arrives as a percentage already.
        /// </summary>
        private static List<double> Series(IDictionary<string, List<double>> history, string id)
        {
            if (!history.TryGetValue(id, out var raw) || raw == null || raw.Count == 0)
                return new List<double>();
            bool auto = Metrics.TryGetValue(id, out var m) && m.AutoScale;
            double peak = auto ? Math.Max(8, raw.Max()) : 100;
            if (peak <= 0) peak = 100;
            return raw.Select(x => Math.Max(0, Math.Min(100, x / peak * 100))).ToList();
        }

        private static Color ColorOf(string id, Color acc) =>
            Metrics.TryGetValue(id, out var m) && m.Color.HasValue ? m.Color.Value : acc;

        // ── levels: one leaning column per metric ──────────────────────────

        private static void DrawLevels(byte[] buf, int sq, Config cfg,
                                       IDictionary<string, List<double>> history, Color acc)
        {
            int n = Math.Max(1, cfg.Ids.Count);
            // A 17 degree shear already costs about 30% of the width, so the
            // separation between columns is kept to a single pixel and the rest
            // goes to the bars themselves.
            const int gap = 1;
            double top = 1, bottom = sq - 2;
            if (bottom <= top) return;
            double cy = (top + bottom) / 2;
            double lean = (bottom - top) * Tilt;
            double avail = sq - Math.Ceiling(lean);
            int colW = Math.Max(1, (int)Math.Floor((avail - (n - 1) * gap) / n));
            double used = n * colW + (n - 1) * gap;
            double ox0 = (sq - used) / 2;

            for (int mi = 0; mi < cfg.Ids.Count; mi++)
            {
                string id = cfg.Ids[mi];
                Color col = ColorOf(id, acc);
                var series = Series(history, id);
                // An empty series means the sensor gave nothing, so the column
                // stays at zero and only the track shows - which is the honest
                // rendering of "no data", and distinct from a real 0%.
                double pct = series.Count > 0 ? Math.Max(0, Math.Min(100, series[series.Count - 1])) : 0;
                double fillTop = bottom - (pct / 100) * (bottom - top);
                double ox = ox0 + mi * (colW + gap);

                for (int y = (int)top; y <= (int)bottom; y++)
                {
                    double dx = (cy - y) * Tilt;
                    double xa = ox + dx, xb = xa + colW;
                    bool filled = y >= fillTop;
                    Color rgb = filled ? col : Track;
                    double alpha = filled ? (pct > 70 ? 255 : 205) : 70;
                    for (int x = (int)Math.Floor(xa); x < (int)Math.Ceiling(xb); x++)
                    {
                        double cov = Math.Min(x + 1, xb) - Math.Max(x, xa);
                        // Coverage antialiasing along the lean: at 16px an
                        // integer-stepped slant reads as a rendering bug rather
                        // than as a deliberate angle.
                        if (cov > 0) Px(buf, sq, x, y, rgb, alpha * cov);
                    }
                }

                // Quarter scale: a dark notch reads as a tick against the grey
                // track and against a coloured fill alike.
                //
                // Not below 20px though. At 100% scaling Windows asks for a
                // 16px icon, which leaves a 13px column - three dark rows out
                // of thirteen stops reading as a scale and starts reading as
                // stripes, which is most of why this looked worse than the
                // macOS item. 20px is the 125% size, where there is room.
                if (!cfg.Ticks || sq < 20) continue;
                foreach (int q in new[] { 25, 50, 75 })
                {
                    int y = (int)Math.Round(bottom - (q / 100.0) * (bottom - top));
                    double dx = (cy - y) * Tilt;
                    double xa = ox + dx, xb = xa + colW;
                    for (int x = (int)Math.Floor(xa); x < (int)Math.Ceiling(xb); x++)
                    {
                        double cov = Math.Min(x + 1, xb) - Math.Max(x, xa);
                        if (cov > 0) Blend(buf, sq, x, y, Color.Black, 105 * cov);
                    }
                }
            }
        }

        // ── bars / line: one full-width horizontal band per metric ─────────

        private static void DrawBands(byte[] buf, int sq, Config cfg,
                                      IDictionary<string, List<double>> history, Color acc)
        {
            int n = Math.Max(1, cfg.Ids.Count);
            int gapY = n > 1 ? 1 : 0;
            // Below about 3px a band cannot show a shape, only a smear. Rather
            // than draw seven unreadable slivers, the band height is floored and
            // whatever does not fit is dropped - the first metrics listed win,
            // which is the order the panel shows them in.
            int bandH = Math.Max(3, (sq - (n - 1) * gapY) / n);
            int fits = Math.Max(1, (sq + gapY) / (bandH + gapY));

            for (int mi = 0; mi < cfg.Ids.Count && mi < fits; mi++)
            {
                string id = cfg.Ids[mi];
                Color col = ColorOf(id, acc);
                int y0 = mi * (bandH + gapY);
                int y1 = Math.Min(sq - 1, y0 + bandH - 1);
                if (y1 <= y0) break;

                var series = Series(history, id);
                if (cfg.Graph == "line") DrawLine(buf, sq, series, col, y0, y1);
                else DrawBars(buf, sq, series, col, y0, y1);
            }
        }

        private static void DrawBars(byte[] buf, int sq, List<double> series, Color col, int y0, int y1)
        {
            const int bars = 8;
            float slot = sq / (float)bars;
            int barW = Math.Max(1, (int)Math.Floor(slot) - (slot >= 3 ? 1 : 0));
            int span = y1 - y0;

            for (int bi = 0; bi < bars; bi++)
            {
                // Right-aligned so the newest sample is always the rightmost bar,
                // even before the history has filled up.
                int idx = series.Count - bars + bi;
                double v = idx >= 0 && idx < series.Count ? series[idx] : 0;
                v = Math.Max(0, Math.Min(100, v));
                int h = Math.Max(1, (int)Math.Round(v / 100.0 * span));
                int xs = (int)Math.Round(bi * slot);
                for (int x = xs; x < xs + barW; x++)
                    for (int y = y1 - h; y <= y1; y++)
                        Px(buf, sq, x, y, col, v > 70 ? 255 : 175);
            }
        }

        private static void DrawLine(byte[] buf, int sq, List<double> series, Color col, int y0, int y1)
        {
            // Pad the left with zeros so a fresh history draws from the left edge
            // rather than stretching two samples across the whole band.
            var vals = new List<double>(HistoryDepth);
            int take = Math.Min(HistoryDepth, series.Count);
            for (int i = 0; i < HistoryDepth - take; i++) vals.Add(0);
            for (int i = series.Count - take; i < series.Count; i++)
                vals.Add(Math.Max(0, Math.Min(100, series[i])));

            int span = y1 - y0;
            for (int x = 0; x < sq; x++)
            {
                double t = sq > 1 ? x / (double)(sq - 1) * (vals.Count - 1) : 0;
                int i0 = (int)Math.Floor(t), i1 = Math.Min(vals.Count - 1, i0 + 1);
                double v = vals[i0] + (vals[i1] - vals[i0]) * (t - i0);
                int y = y1 - (int)Math.Round(v / 100.0 * span);
                // Solid 1px cap over a translucent body, so the trace stays
                // legible where the fill is too short to read on its own.
                for (int yy = y; yy <= y1; yy++) Px(buf, sq, x, yy, col, yy == y ? 255 : 80);
            }
        }

        // ── armed / connected pip ──────────────────────────────────────────

        private static void DrawPip(byte[] buf, int sq, Color col)
        {
            float r = Math.Max(1.5f, sq / 8f);
            double cx = sq - r - 0.5, cy = r + 0.5;
            int lo = (int)Math.Floor(cx - r - 2), hi = (int)Math.Ceiling(cx + r + 2);
            int tlo = (int)Math.Floor(cy - r - 2), thi = (int)Math.Ceiling(cy + r + 2);

            for (int y = tlo; y <= thi; y++)
                for (int x = lo; x <= hi; x++)
                {
                    double d = Math.Sqrt((x - cx) * (x - cx) + (y - cy) * (y - cy));
                    // Punch a transparent halo first so the pip still reads when
                    // a full-height column runs behind it.
                    if (d <= r + 1.2) Px(buf, sq, x, y, Color.Black, 0);
                    double cov = Math.Max(0, Math.Min(1, r + 0.5 - d));
                    if (cov > 0) Px(buf, sq, x, y, col, 255 * cov);
                }
        }

        // ── graph off: the Manta M ─────────────────────────────────────────

        // The wordmark's leading M, from the same asset the panel masks. The
        // glyph ends at 504/1956 of the artwork - measured, not eyeballed. A
        // vertical crop alone cannot isolate it: at the top the M's right stem
        // spans x 428-503 while the following A's leg spans 460-532, so the two
        // overlap in column projection. The M's trailing edge is a straight line
        // though - 503 at the cap, 413 at the baseline, the font's italic angle -
        // so a shear cut along it separates them exactly. Fractions, so a
        // re-exported logo at another resolution still crops correctly.
        private const double LogoCrop = 504.0 / 1956.0;
        private const double LogoEdgeTop = 503.0 / 504.0;
        private const double LogoEdgeBase = 413.0 / 504.0;
        private const double LogoPad = 0.03;    // keep the stroke's own antialiased edge
        private const double LogoScale = 0.7;   // drawn at 70% of the square's height

        private static Bitmap _logo;
        private static bool _logoTried;

        private static Bitmap Logo()
        {
            if (_logoTried) return _logo;
            _logoTried = true;
            try
            {
                // BaseDirectory, not Application.ExecutablePath: the same root
                // Program.cs hands WebView2, so the icon and the panel can never
                // disagree about where ui/ is.
                string p = AppPaths.InPayload("ui", "assets", "manta-logo.png");
                if (!File.Exists(p)) { Log.Warn("tray: logo missing at " + p); return null; }
                // Copy out of the stream: Image.FromFile would hold the file open
                // for the life of the process.
                using (var fs = File.OpenRead(p))
                using (var img = Image.FromStream(fs))
                    _logo = new Bitmap(img);
            }
            catch (Exception e) { Log.Warn("tray: logo unreadable: " + e.Message); }
            return _logo;
        }

        /// <summary>Returns false if the asset is unusable, so the caller can fall back.</summary>
        private static bool DrawLogo(byte[] buf, int sq, Color acc)
        {
            var src = Logo();
            if (src == null || src.Width < 8 || src.Height < 1) return false;
            try
            {
                int h = Math.Max(4, (int)Math.Round(sq * LogoScale));
                int mw = Math.Max(1, (int)Math.Round(src.Width * LogoCrop));
                int w = Math.Max(1, (int)Math.Round(mw * (double)h / src.Height));
                if (w > sq) { w = sq; }

                using (var tmp = new Bitmap(w, h, PixelFormat.Format32bppArgb))
                {
                    using (var g = Graphics.FromImage(tmp))
                    {
                        g.Clear(Color.Transparent);
                        g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                        g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                        g.DrawImage(src, new Rectangle(0, 0, w, h),
                                    new Rectangle(0, 0, mw, src.Height), GraphicsUnit.Pixel);
                    }

                    var d = tmp.LockBits(new Rectangle(0, 0, w, h),
                                         ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
                    try
                    {
                        var row = new byte[w * 4];
                        int ox = (sq - w) / 2, oy = (sq - h) / 2;
                        for (int y = 0; y < h; y++)
                        {
                            Marshal.Copy(d.Scan0 + y * d.Stride, row, 0, w * 4);
                            double t = h > 1 ? y / (double)(h - 1) : 0;
                            double edge = (LogoEdgeTop + (LogoEdgeBase - LogoEdgeTop) * t + LogoPad) * w;
                            for (int x = 0; x < w && x < edge; x++)
                            {
                                byte a = row[x * 4 + 3];
                                // The asset is white, so its alpha is the mask and
                                // the colour comes from the accent - exactly as the
                                // panel's CSS mask does it.
                                if (a != 0) Px(buf, sq, ox + x, oy + y, acc, a);
                            }
                        }
                    }
                    finally { tmp.UnlockBits(d); }
                }
                return true;
            }
            catch (Exception e) { Log.Warn("tray: logo draw failed: " + e.Message); return false; }
        }
    }
}
