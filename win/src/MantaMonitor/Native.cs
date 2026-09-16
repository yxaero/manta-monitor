using System;
using System.Runtime.InteropServices;

namespace MantaMonitor
{
    internal static class Native
    {
        [DllImport("kernel32.dll")]
        private static extern ulong GetTickCount64();

        /// <summary>
        /// System uptime in seconds.
        ///
        /// Environment.TickCount is a signed 32-bit millisecond counter, so it
        /// wraps after 24.9 days and goes NEGATIVE - the panel's host line would
        /// have started reporting a negative uptime on any machine left running
        /// for a month, which is ordinary for a desktop PC.
        /// </summary>
        public static double UptimeSeconds() => GetTickCount64() / 1000.0;

        [StructLayout(LayoutKind.Sequential)]
        private struct SYSTEM_POWER_STATUS
        {
            public byte ACLineStatus;        // 0 offline, 1 online, 255 unknown
            public byte BatteryFlag;         // bit 3 charging, bit 7 no battery
            public byte BatteryLifePercent;  // 0-100, or 255 unknown
            public byte SystemStatusFlag;
            public int SecondsLeft;          // -1 / 0xFFFFFFFF when unknown
            public int SecondsFull;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetSystemPowerStatus(out SYSTEM_POWER_STATUS s);

        /// <summary>
        /// Battery state, or null on a machine that has none - which is what the
        /// panel keys off to decide whether to draw a BATTERY section at all.
        ///
        /// LibreHardwareMonitor does expose batteries, but only on some vendors
        /// and only with the driver loaded. GetSystemPowerStatus is always there,
        /// needs no elevation, and is what Windows itself shows in the taskbar,
        /// so charge and time-remaining stay correct even in the unelevated
        /// fallback where there are no sensors at all.
        ///
        /// health, cycles, temp and power are left null: this API does not carry
        /// them, and the alternative (root\WMI BatteryStaticData) is unreliable
        /// across OEMs and would pull in a WMI dependency for two cosmetic rows.
        /// The panel already renders a null field as a dash.
        /// </summary>
        public static object BatteryStatus()
        {
            try
            {
                SYSTEM_POWER_STATUS s;
                if (!GetSystemPowerStatus(out s)) return null;
                // 128 = "no system battery". A desktop reports that, and also
                // reports BatteryLifePercent 255, so either test alone is enough
                // - but a docked laptop with a dead pack reports one and not the
                // other, so both are checked.
                if ((s.BatteryFlag & 128) != 0 || s.BatteryLifePercent > 100) return null;

                bool charging = (s.BatteryFlag & 8) != 0;
                bool external = s.ACLineStatus == 1;
                // Windows reports -1 while it is still learning the discharge
                // rate, and always while charging.
                double? minutes = s.SecondsLeft > 0 ? (double?)Math.Round(s.SecondsLeft / 60.0) : null;

                return new
                {
                    pct = (double?)s.BatteryLifePercent,
                    health = (double?)null,
                    cycles = (int?)null,
                    temp = (double?)null,
                    power = (double?)null,
                    charging,
                    external,
                    minutes,
                };
            }
            catch (Exception e)
            {
                Log.Warn("battery: " + e.Message);
                return null;
            }
        }
    }
}
