using System;
using System.Diagnostics;
using System.IO;
using System.Windows.Forms;
using Microsoft.Win32;

namespace MantaMonitor
{
    /// <summary>
    /// The "why are my CPU temperatures dashes" story, and the one action that
    /// can change it.
    ///
    /// Two DIFFERENT things gate the missing sensors, and conflating them is how
    /// you end up promising something a UAC prompt cannot deliver:
    ///
    ///   Administrator rights  -> storage temperatures and SMART (raw disk
    ///                            handles). Restarting elevated is enough.
    ///   PawnIO kernel driver  -> CPU package temperature, power and clocks
    ///                            (MSR reads). Elevation alone does NOT help;
    ///                            the driver has to be installed.
    ///
    /// We deliberately do not bundle the driver installer - it lives inside
    /// LibreHardwareMonitor.exe, which this app no longer ships, and its
    /// redistribution terms are unresolved. So the honest offer is: restart with
    /// admin rights (which we can do), and point at the driver (which the user
    /// installs themselves, or already has via HWiNFO or LibreHardwareMonitor).
    /// </summary>
    public static class SensorAccess
    {
        public static bool IsElevated()
        {
            try
            {
                using (var id = System.Security.Principal.WindowsIdentity.GetCurrent())
                {
                    var p = new System.Security.Principal.WindowsPrincipal(id);
                    return p.IsInRole(System.Security.Principal.WindowsBuiltInRole.Administrator);
                }
            }
            catch { return false; }
        }

        /// <summary>Is the PawnIO driver present? Checked, never installed.</summary>
        public static bool IsDriverPresent()
        {
            try
            {
                using (var k = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Services\PawnIO"))
                    if (k != null) return true;
            }
            catch { }
            try
            {
                foreach (var root in new[]
                {
                    Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
                    Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86),
                })
                {
                    if (string.IsNullOrEmpty(root)) continue;
                    if (File.Exists(Path.Combine(root, "PawnIO", "PawnIOLib.dll"))) return true;
                }
            }
            catch { }
            return false;
        }

        /// <summary>
        /// Explain the current state and offer the one thing we can actually do.
        /// Returns true if a restart was launched.
        /// </summary>
        public static bool Prompt(bool msrWorking)
        {
            bool elevated = IsElevated();
            bool driver = IsDriverPresent();

            if (msrWorking && elevated)
            {
                MessageBox.Show(
                    "Full sensor access is already enabled." + Environment.NewLine + Environment.NewLine +
                    "CPU temperature, power and storage sensors are all being read.",
                    "Manta Monitor", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return false;
            }

            var lines = new System.Collections.Generic.List<string>
            {
                "Some sensors need extra access on Windows.",
                "",
                (elevated ? "  [on]  " : "  [off] ") + "Administrator rights  -  storage temperatures and SMART",
                (driver  ? "  [on]  " : "  [off] ") + "PawnIO driver         -  CPU temperature, power and clocks",
                "",
            };

            if (!driver)
            {
                lines.Add("Manta Monitor does not install drivers. PawnIO is a separate, signed,");
                lines.Add("open-source driver, also used by LibreHardwareMonitor and HWiNFO - if you");
                lines.Add("already run either of those, it is probably installed.");
                lines.Add("");
            }

            if (elevated)
            {
                lines.Add("Everything else - CPU and GPU load, GPU temperature, VRAM, memory and");
                lines.Add("network - is already being read and needs no special access.");
                MessageBox.Show(string.Join(Environment.NewLine, lines),
                    "Manta Monitor", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return false;
            }

            lines.Add("Restart Manta Monitor with administrator rights now?");
            var r = MessageBox.Show(string.Join(Environment.NewLine, lines),
                "Manta Monitor", MessageBoxButtons.YesNo, MessageBoxIcon.Question);
            if (r != DialogResult.Yes) return false;

            return RestartElevated();
        }

        private static bool RestartElevated()
        {
            try
            {
                var psi = new ProcessStartInfo(Application.ExecutablePath, "--replacing")
                {
                    UseShellExecute = true,
                    Verb = "runas",              // triggers the UAC prompt
                    WorkingDirectory = Path.GetDirectoryName(Application.ExecutablePath) ?? ".",
                };
                Process.Start(psi);
                Log.Info("restarting elevated");
                return true;
            }
            catch (System.ComponentModel.Win32Exception e) when (e.NativeErrorCode == 1223)
            {
                // ERROR_CANCELLED - the user declined UAC. Not an error; say so
                // and carry on, rather than leaving them with silent dashes.
                Log.Info("elevation declined by user");
                MessageBox.Show(
                    "Manta Monitor will keep running without administrator rights." + Environment.NewLine + Environment.NewLine +
                    "Storage temperatures will show a dash. Everything else is unaffected.",
                    "Manta Monitor", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return false;
            }
            catch (Exception e)
            {
                Log.Warn("elevated restart failed: " + e.Message);
                MessageBox.Show("Could not restart with administrator rights." + Environment.NewLine +
                                Environment.NewLine + e.Message,
                                "Manta Monitor", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return false;
            }
        }
    }
}
