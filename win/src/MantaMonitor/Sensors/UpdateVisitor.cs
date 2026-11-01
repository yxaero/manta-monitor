using System;
using LibreHardwareMonitor.Hardware;

namespace MantaMonitor.Sensors
{
    /// <summary>
    /// Forces a refresh of every hardware node and its children, and keeps the
    /// library's per-sensor value history off.
    /// </summary>
    internal sealed class UpdateVisitor : IVisitor
    {
        public void VisitComputer(IComputer computer) => computer.Traverse(this);

        public void VisitHardware(IHardware hardware)
        {
            hardware.Update();
            NoHistory(hardware);
            foreach (var sub in hardware.SubHardware) sub.Accept(this);
        }

        public void VisitSensor(ISensor sensor) { }
        public void VisitParameter(IParameter parameter) { }

        /// <summary>
        /// Every sensor keeps a history of its readings for ValuesTimeWindow,
        /// one day by default in LibreHardwareMonitorLib 0.9.6: an entry per
        /// four changing readings, so a tray app that runs for days grew for
        /// its whole first day before levelling off - about 23 entries per
        /// poll on XIAO_STUDIO, some 30 MB a day at the default 1 s poll and
        /// twice that at 0.5 s. Nothing reads ISensor.Values (the tray keeps
        /// its own 16 samples), so the window is zero, which also empties the
        /// history. Checked on every update rather than once at Open: a sensor
        /// or adapter the library adds later starts at the default.
        /// </summary>
        private static void NoHistory(IHardware hardware)
        {
            foreach (var s in hardware.Sensors)
                if (s.ValuesTimeWindow != TimeSpan.Zero) s.ValuesTimeWindow = TimeSpan.Zero;
        }
    }
}
