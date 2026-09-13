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
    }
}
