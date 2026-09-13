using System;

namespace MantaMonitor
{
    /// <summary>Seven payload values the pad displays. See protocol/sysmon-v1.md.</summary>
    public struct Telemetry
    {
        public double? CpuLoad;
        public double? GpuLoad;
        public double? RamPct;
        public double? VramPct;
        public double? CpuTemp;
        public double? Fps;
        public double? GpuTemp;
    }

    /// <summary>
    /// SYSMON page-0 frame encoder. Normative spec: protocol/sysmon-v1.md.
    ///
    /// Pure and static so ProtocolCheck can hold it to protocol/test-vectors.json,
    /// the same golden file that governs src/manta-link.js and
    /// deck/manta-link/main.py. Three implementations, one set of expected
    /// bytes - which is the only thing that has ever stopped them drifting.
    /// </summary>
    public static class SysmonEncoder
    {
        public const byte ReportId = 0xF1;
        public const int ReportLength = 64;

        /// <summary>
        /// Encode one u8 payload field: 0 means NO DATA, 255 means "at least
        /// 255", rounding half-UP.
        ///
        /// Half-up is load-bearing and easy to get wrong in exactly this
        /// language. Math.Round uses banker's rounding - Math.Round(42.5) is 42,
        /// not 43 - which is the identical trap that made the Python encoder
        /// disagree with the JavaScript one on every .5 boundary, and made a
        /// genuine 0.5% load encode as 0, i.e. "no data". Use Math.Floor(v+0.5).
        /// </summary>
        public static byte ClampByte(double? v)
        {
            if (!v.HasValue) return 0;
            double d = v.Value;
            if (double.IsNaN(d) || double.IsInfinity(d)) return 0;
            double r = Math.Floor(d + 0.5);
            if (r <= 0) return 0;
            if (r >= 255) return 255;
            return (byte)r;
        }

        public static byte[] Encode(Telemetry t)
        {
            var buf = new byte[ReportLength];
            buf[0] = ReportId;
            buf[1] = 0x01;                      // cmd
            buf[2] = 0x01;                      // payload version
            buf[3] = ClampByte(t.CpuLoad);
            buf[4] = ClampByte(t.GpuLoad);
            buf[5] = ClampByte(t.RamPct);
            buf[6] = ClampByte(t.VramPct);
            buf[7] = ClampByte(t.CpuTemp);
            buf[8] = ClampByte(t.Fps);
            buf[9] = ClampByte(t.GpuTemp);
            // bytes 10..63 stay zero (reserved)
            return buf;
        }

        /// <summary>Percentage of a total, or null when the total is absent or zero.</summary>
        public static double? Pct(double? used, double? total)
        {
            if (!used.HasValue || !total.HasValue || Math.Abs(total.Value) < 0.0001) return null;
            return used.Value / total.Value * 100.0;
        }
    }
}
