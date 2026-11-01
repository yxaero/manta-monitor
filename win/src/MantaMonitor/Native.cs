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

        [DllImport("ntdll.dll")]
        private static extern int NtQuerySystemInformation(int infoClass, IntPtr buffer, int length, out int returnLength);

        private const int SystemPageFileInformation = 18;
        private const int StatusInfoLengthMismatch = unchecked((int)0xC0000004);

        /// <summary>
        /// Page-file use, in GB (1024^3) summed over every page file: the
        /// Windows counterpart of swap, and the figure the panel's SWAP row
        /// shows. False when it cannot be read; with no page file at all it is
        /// true with 0 of 0, as Linux reports a machine with no swap.
        ///
        /// Not LibreHardwareMonitor's "Virtual Memory" node, which this used
        /// to read. That node is GlobalMemoryStatusEx's ullTotalPageFile /
        /// ullAvailPageFile - the commit charge and commit limit, RAM plus page
        /// file - so a 64 GB PC whose page file held 4 GB showed SWAP 92 GB,
        /// more than its physical memory.
        ///
        /// The numbers are Win32_PageFileUsage's CurrentUsage and
        /// AllocatedBaseSize (what systeminformation's swapused/swaptotal, and
        /// so the Electron build, reported), read from the same kernel query
        /// WMI uses, without WMI: one cheap call per poll, no elevation.
        /// SYSTEM_PAGEFILE_INFORMATION starts NextEntryOffset, TotalSize,
        /// TotalInUse, PeakUsage - four ULONGs, sizes in pages - on both
        /// bitnesses; the file name after them is not needed.
        /// </summary>
        public static bool PageFileUsage(out double usedGb, out double totalGb)
        {
            usedGb = totalGb = 0;
            int size = 1024;
            for (int attempt = 0; attempt < 4; attempt++)
            {
                IntPtr buf = Marshal.AllocHGlobal(size);
                try
                {
                    int status = NtQuerySystemInformation(SystemPageFileInformation, buf, size, out int got);
                    if (status == StatusInfoLengthMismatch)
                    {
                        size = Math.Max(size * 4, got + 256);
                        continue;
                    }
                    if (status != 0) return false;

                    // got == 0: no page file configured.
                    long pages = 0, inUse = 0;
                    int offset = 0;
                    while (got >= offset + 16)
                    {
                        int next = Marshal.ReadInt32(buf, offset);
                        pages += (uint)Marshal.ReadInt32(buf, offset + 4);
                        inUse += (uint)Marshal.ReadInt32(buf, offset + 8);
                        if (next <= 0) break;
                        offset += next;
                    }
                    double page = Environment.SystemPageSize;
                    totalGb = pages * page / (1024.0 * 1024 * 1024);
                    usedGb = inUse * page / (1024.0 * 1024 * 1024);
                    return true;
                }
                finally { Marshal.FreeHGlobal(buf); }
            }
            return false;
        }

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
