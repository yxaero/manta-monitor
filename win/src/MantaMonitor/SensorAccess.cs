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
        public static bool Prompt(bool msrWorking, string cpuName = null)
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

            // One string per paragraph, never hand-wrapped: MessageBox wraps at
            // a width that depends on DPI and font, so a manual line break
            // lands mid-line on some machines and leaves a ragged stub
            // ("HWiNFO - if you" / "already run..."). For the same reason the
            // status rows are short and unpadded - space-padding into columns
            // does not line up in a proportional font.
            var paras = new System.Collections.Generic.List<string>
            {
                "Some sensors need extra access on Windows.",
                "Administrator rights: " + (elevated ? "ON" : "OFF") + Environment.NewLine +
                "    storage temperatures and SMART" + Environment.NewLine +
                "PawnIO driver: " + (driver ? "INSTALLED" : "NOT INSTALLED") + Environment.NewLine +
                "    CPU temperature, power and clocks",
            };

            if (!elevated)
            {
                if (!driver) paras.Add(DriverExplainer);
                else paras.Add("The driver is installed, but it only answers programs running as administrator.");
                paras.Add("Restart Manta Monitor with administrator rights now?");
                var r = MessageBox.Show(Join(paras),
                    "Manta Monitor", MessageBoxButtons.YesNo, MessageBoxIcon.Question);
                if (r != DialogResult.Yes) return false;
                return RestartElevated();
            }

            if (!driver)
            {
                // Elevated, no driver: the one thing left is outside our hands,
                // so the useful move is a direct route to it - not an OK button.
                paras.Add(DriverExplainer);
                // NOT "quit and reopen": a normal launch is not elevated, and
                // PawnIO only answers an administrator, so a plain reopen after
                // installing still shows dashes. ENABLE again lands in the
                // driver-present branch below, which restarts elevated.
                paras.Add("Open the PawnIO download page now? After installing it, click ENABLE again " +
                          "and Manta Monitor will restart with the driver.");
                var r = MessageBox.Show(Join(paras),
                    "Manta Monitor", MessageBoxButtons.YesNo, MessageBoxIcon.Question);
                if (r == DialogResult.Yes) OpenDriverPage();
                return false;
            }

            // Elevated AND the driver is there, yet no CPU temperature. If the
            // driver predates this process, the sensors already tried it at
            // start and a restart would only repeat that - offering one anyway
            // is a loop the user can click round forever. Say so plainly, with
            // the CPU name, since an unrecognised (too new) CPU is the usual
            // cause once the driver is known to be loaded.
            if (DriverPredatesProcess())
            {
                paras.Add("Manta Monitor started with the driver already installed, but this CPU's " +
                          "temperature, power and clock sensors are still not reading, so restarting " +
                          "will not change anything.");
                paras.Add("CPU: " + (string.IsNullOrEmpty(cpuName) ? "unknown" : cpuName.Trim()));
                paras.Add("The usual cause is a CPU too new for the sensor library in this version of " +
                          "Manta Monitor. Less often, Windows blocks the driver - check Windows Security > " +
                          "Device security > Core isolation > Memory integrity.");
                paras.Add("Everything else - CPU and GPU load, GPU temperature, VRAM, memory and network - " +
                          "is still being read.");
                MessageBox.Show(Join(paras), "Manta Monitor", MessageBoxButtons.OK, MessageBoxIcon.Information);
                Log.Info("sensor access: elevated, driver present before start, no CPU sensors; cpu=" + cpuName);
                return false;
            }

            // Driver installed after we started (or its age is unknown): a
            // restart is what binds it.
            paras.Add("The driver is installed but the CPU sensors are not reading yet. If you installed it " +
                      "while Manta Monitor was running, a restart picks it up. If they still show a dash " +
                      "afterwards, Windows is probably blocking the driver - usually Core Isolation > " +
                      "Memory Integrity in Windows Security.");
            paras.Add("Restart Manta Monitor now?");
            var rr = MessageBox.Show(Join(paras),
                "Manta Monitor", MessageBoxButtons.YesNo, MessageBoxIcon.Question);
            if (rr != DialogResult.Yes) return false;
            return RestartElevated();
        }

        /// <summary>
        /// Was the PawnIO driver file in place before this process started? If
        /// so the sensors already had their chance at it. False when the file
        /// cannot be found or dated, so the caller falls back to offering a
        /// restart - the harmless guess.
        /// </summary>
        private static bool DriverPredatesProcess()
        {
            try
            {
                string image;
                using (var k = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Services\PawnIO"))
                    image = k?.GetValue("ImagePath") as string;
                if (string.IsNullOrEmpty(image)) return false;

                // Kernel-style paths: \SystemRoot\..., \??\C:\..., or relative
                // to the Windows directory (System32\drivers\...).
                var win = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
                image = image.Trim('"');
                if (image.StartsWith(@"\??\")) image = image.Substring(4);
                else if (image.StartsWith(@"\SystemRoot\", StringComparison.OrdinalIgnoreCase))
                    image = Path.Combine(win, image.Substring(@"\SystemRoot\".Length));
                else if (!Path.IsPathRooted(image)) image = Path.Combine(win, image);
                if (!File.Exists(image)) return false;

                // A reinstall can keep an old file date, so take the later of
                // created/modified - "installed after we started" wins ties.
                var fileTime = File.GetCreationTimeUtc(image);
                var written = File.GetLastWriteTimeUtc(image);
                if (written > fileTime) fileTime = written;
                var started = Process.GetCurrentProcess().StartTime.ToUniversalTime();
                return fileTime < started;
            }
            catch { return false; }
        }

        /// <summary>PawnIO's own site - we point at it, we never ship it.</summary>
        public const string DriverUrl = "https://pawnio.eu/";

        private const string DriverExplainer =
            "Manta Monitor does not install drivers. PawnIO is a separate, signed, open-source driver, " +
            "also used by LibreHardwareMonitor and HWiNFO. If you already run either of those, it is " +
            "probably installed. Everything else - CPU and GPU load, GPU temperature, VRAM, memory and " +
            "network - is read without it.";

        private static string Join(System.Collections.Generic.IEnumerable<string> paras) =>
            string.Join(Environment.NewLine + Environment.NewLine, paras);

        private static void OpenDriverPage()
        {
            try
            {
                Process.Start(new ProcessStartInfo(DriverUrl) { UseShellExecute = true });
                Log.Info("opened driver page");
            }
            catch (Exception e)
            {
                Log.Warn("could not open driver page: " + e.Message);
                MessageBox.Show("Could not open a browser. The driver is at:" + Environment.NewLine +
                                Environment.NewLine + DriverUrl,
                                "Manta Monitor", MessageBoxButtons.OK, MessageBoxIcon.Information);
            }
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
