using System;
using System.Collections.Generic;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using LibreHardwareMonitor.Hardware;
using LibreHardwareMonitor.Hardware.Gpu;
using Microsoft.Win32;

namespace MantaMonitor.Sensors
{
    /// <summary>One display adapter as DXGI reports it.</summary>
    internal sealed class DxgiAdapter
    {
        public int Index;               // EnumAdapters1 index, software adapters included
        public string Description;
        public uint VendorId, DeviceId, SubSysId, Revision;
        public ulong DedicatedVideoMemory;
        public long Luid;
        public bool Software;

        public double DedicatedVideoMb => DedicatedVideoMemory / 1024.0 / 1024.0;

        public override string ToString() => string.Format(
            "dxgi #{0} \"{1}\" VEN_{2:X4}&DEV_{3:X4}&SUBSYS_{4:X8} luid {5:X8}:{6:X8} vram {7:0} MB{8}",
            Index, Description, VendorId, DeviceId, SubSysId,
            (uint)(Luid >> 32), (uint)Luid, DedicatedVideoMb, Software ? " (software, skipped)" : "");
    }

    /// <summary>A GPU in system order: the LHM node, and the DXGI adapter it was matched to.</summary>
    internal sealed class GpuSlot
    {
        public IHardware Hw;
        public DxgiAdapter Dxgi;        // null when DXGI does not list it, or failed
        public string Match;            // luid | pci | name | none - for --sensors
        public string PnpId;            // LHM's DeviceId, for --sensors
        public long? Luid;              // via D3DKMT, for --sensors
        public string Id;
        public string Name;
        public string Vendor;
        public bool Integrated;
        public double? AdapterVramMb;    // the adapter's own pool: its driver's registry entry, else DXGI; set at Open
        public string AdapterVramFrom;  // driver | DXGI, for --sensors
        public string VramDistrust;     // total | used | shared: why LHM's VRAM figures are not used this session, null = used as-is; decided once at Open, see HardwareMonitor.DecideVram
        public string VramDistrustWhy;  // the same with the figures, for --sensors and the log
        public double? LastVramTotalMb; // the last total read, reported while a poll has none (protocol/gpus.md: a property of the card)
    }

    /// <summary>
    /// Puts LibreHardwareMonitor's GPUs in system order: DXGI adapter order.
    /// protocol/gpus.md.
    ///
    /// LibreHardwareMonitor lists GPUs grouped by vendor library - on this
    /// machine the Radeon iGPU first, then each NVIDIA card - which says
    /// nothing about which card the machine is actually using. DXGI's
    /// EnumAdapters1 does: adapter 0 is the one driving the primary display,
    /// the adapter a game gets when it does not choose. So DXGI decides the
    /// order and LibreHardwareMonitor supplies the readings.
    ///
    /// Matching the two, most to least exact:
    ///   luid  - each LHM GPU's PnP instance id opened through D3DKMT gives
    ///           the adapter LUID, which is exactly what DXGI reports. Tells
    ///           two identical cards apart.
    ///   pci   - VEN/DEV (and SUBSYS when it agrees) from the instance id
    ///           against DXGI's ids; identical cards are paired in order.
    ///   name  - adapter name, trademarks and case ignored.
    /// GPUs LHM sees but DXGI does not go after, in LHM order. DXGI adapters
    /// LHM has no node for are left out: with no sensors and no LHM id there
    /// is nothing to show or select.
    /// </summary>
    internal static class GpuOrder
    {
        /// <summary>
        /// Every adapter DXGI lists, software ones included and flagged, or
        /// null when DXGI itself fails (error says why).
        /// </summary>
        public static List<DxgiAdapter> EnumerateDxgi(out string error)
        {
            error = null;
            var list = new List<DxgiAdapter>();
            IDXGIFactory1 factory = null;
            try
            {
                var iid = typeof(IDXGIFactory1).GUID;
                int hr = CreateDXGIFactory1(ref iid, out factory);
                if (hr < 0 || factory == null) { error = "CreateDXGIFactory1 0x" + hr.ToString("X8"); return null; }

                for (uint i = 0; ; i++)
                {
                    hr = factory.EnumAdapters1(i, out IDXGIAdapter1 adapter);
                    if (hr == DXGI_ERROR_NOT_FOUND) break;
                    if (hr < 0 || adapter == null) { error = "EnumAdapters1(" + i + ") 0x" + hr.ToString("X8"); break; }
                    try
                    {
                        if (adapter.GetDesc1(out DXGI_ADAPTER_DESC1 d) < 0) continue;
                        list.Add(new DxgiAdapter
                        {
                            Index = (int)i,
                            Description = (d.Description ?? "").Trim(),
                            VendorId = d.VendorId,
                            DeviceId = d.DeviceId,
                            SubSysId = d.SubSysId,
                            Revision = d.Revision,
                            DedicatedVideoMemory = d.DedicatedVideoMemory.ToUInt64(),
                            Luid = ((long)d.LuidHighPart << 32) | d.LuidLowPart,
                            // "Microsoft Basic Render Driver" is the WARP
                            // rasteriser. It carries the software flag, but
                            // the vendor id is checked too: some builds list
                            // it without the flag, and 0x1414 is never a real
                            // GPU.
                            Software = (d.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) != 0 || d.VendorId == 0x1414,
                        });
                    }
                    finally { Marshal.ReleaseComObject(adapter); }
                }
                return list;
            }
            catch (Exception e)
            {
                // dxgi.dll missing (Server Core, some VMs) or an interop failure.
                error = e.GetType().Name + ": " + e.Message;
                return null;
            }
            finally
            {
                if (factory != null) Marshal.ReleaseComObject(factory);
            }
        }

        /// <summary>
        /// Order the GPUs. Falls back to LHM order when DXGI is unavailable,
        /// which is still a valid list - just not one guaranteed to start with
        /// the display GPU.
        /// </summary>
        public static List<GpuSlot> Build(IList<IHardware> lhmGpus, List<DxgiAdapter> dxgi)
        {
            var pending = lhmGpus.Select(h => new Pending(h)).ToList();
            var ordered = new List<GpuSlot>();

            if (dxgi != null)
            {
                // A GPU whose LUID DXGI also lists will be paired with exactly
                // that adapter, so the looser matches below must not hand it
                // to its identical twin first.
                var dxgiLuids = new HashSet<long>(dxgi.Select(x => x.Luid));
                bool Loose(Pending x) => !(x.Luid.HasValue && dxgiLuids.Contains(x.Luid.Value));

                foreach (var a in dxgi.Where(x => !x.Software))
                {
                    var p = pending.FirstOrDefault(x => x.Luid.HasValue && x.Luid.Value == a.Luid);
                    string how = "luid";
                    if (p == null)
                    {
                        // Same subsystem first, so an identical-chip pair from
                        // two board vendors still pairs up correctly.
                        var byPci = pending.Where(x => Loose(x) && x.Ven == a.VendorId && x.Dev == a.DeviceId).ToList();
                        p = byPci.FirstOrDefault(x => x.SubSys == a.SubSysId) ?? byPci.FirstOrDefault();
                        how = "pci";
                    }
                    if (p == null)
                    {
                        string want = NormalizeName(a.Description);
                        p = pending.FirstOrDefault(x => Loose(x) && NormalizeName(x.Hw.Name) == want);
                        how = "name";
                    }
                    if (p == null) continue;   // DXGI-only adapter: nothing LHM can read

                    pending.Remove(p);
                    ordered.Add(Slot(p, a, how));
                }
            }

            foreach (var p in pending) ordered.Add(Slot(p, null, "none"));
            return ordered;
        }

        private static GpuSlot Slot(Pending p, DxgiAdapter a, string how) => new GpuSlot
        {
            Hw = p.Hw,
            Dxgi = a,
            Match = how,
            PnpId = p.PnpId,
            Luid = p.Luid,
            Id = p.Hw.Identifier.ToString(),
            Name = p.Hw.Name,
            Vendor = VendorOf(p.Hw.HardwareType),
            Integrated = IsIntegrated(p.Hw, a),
        };

        public static string VendorOf(HardwareType t) =>
            t == HardwareType.GpuNvidia ? "nvidia" :
            t == HardwareType.GpuAmd ? "amd" :
            t == HardwareType.GpuIntel ? "intel" : "other";

        /// <summary>
        /// Best effort, per the contract: false when unknown.
        ///
        /// Windows has no cheap "integrated" flag - D3D12's UMA query needs a
        /// device created on every adapter, loading each vendor's driver into
        /// this process just to label a row. Dedicated memory is the practical
        /// tell instead: an APU's carve-out defaults to 512 MB - 1 GB (this
        /// machine's Radeon iGPU reports 512 MB), while no AMD or Intel
        /// discrete card of the last decade has under 2 GB. NVIDIA ships no
        /// x64 Windows iGPU, so it is always false.
        ///
        /// The line sits at 1.5 GB, not 2: DXGI reports a little under the
        /// nominal size (24326 MB for this machine's 24 GB 3090, 486 for the
        /// 512 MB iGPU), so a 2 GB RX 550 reads about 1950-2030 MB and would
        /// have been labelled integrated. An APU set to a 2 GB carve-out now
        /// reads false, which is the contract's "false when unknown".
        /// </summary>
        private static bool IsIntegrated(IHardware h, DxgiAdapter a)
        {
            // LHM's own Intel class split is authoritative where it exists.
            if (h.GetType().Name == "IntelIntegratedGpu") return true;
            if (h.HardwareType != HardwareType.GpuAmd && h.HardwareType != HardwareType.GpuIntel) return false;

            double? mb = a != null ? a.DedicatedVideoMb : (double?)null;
            if (!mb.HasValue)
            {
                var s = h.Sensors.FirstOrDefault(x => x.SensorType == SensorType.SmallData && x.Value.HasValue &&
                    x.Name.IndexOf("GPU Memory Total", StringComparison.OrdinalIgnoreCase) >= 0);
                // An AMD or Intel adapter with no VRAM sensor at all has no
                // VRAM of its own to report.
                if (s == null) return true;
                mb = s.Value;
            }
            return mb.Value < 1536;
        }

        private static readonly Regex Trademarks = new Regex(@"\((R|TM)\)|[\u00AE\u2122]", RegexOptions.IgnoreCase | RegexOptions.Compiled);
        private static readonly Regex Spaces = new Regex(@"\s+", RegexOptions.Compiled);

        private static string NormalizeName(string s) =>
            Spaces.Replace(Trademarks.Replace(s ?? "", " "), " ").Trim().ToUpperInvariant();

        private static readonly Regex PciIds = new Regex(
            @"VEN_([0-9A-F]{4})&DEV_([0-9A-F]{4})(?:&SUBSYS_([0-9A-F]{8}))?",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        /// <summary>An LHM GPU with what it can be matched on, worked out once.</summary>
        private sealed class Pending
        {
            public readonly IHardware Hw;
            public readonly string PnpId;
            public readonly uint? Ven, Dev, SubSys;
            public readonly long? Luid;

            public Pending(IHardware h)
            {
                Hw = h;
                // GenericGpu.DeviceId is the PnP device instance id, e.g.
                // PCI\VEN_10DE&DEV_2204&SUBSYS_40431458&REV_A1\4&1babdf5b&0&0009.
                PnpId = (h as GenericGpu)?.DeviceId;
                if (string.IsNullOrEmpty(PnpId)) return;

                var m = PciIds.Match(PnpId);
                if (m.Success)
                {
                    Ven = Convert.ToUInt32(m.Groups[1].Value, 16);
                    Dev = Convert.ToUInt32(m.Groups[2].Value, 16);
                    if (m.Groups[3].Success) SubSys = Convert.ToUInt32(m.Groups[3].Value, 16);
                }
                Luid = LuidOf(PnpId);
            }
        }

        /// <summary>
        /// The adapter's memory pool in MB as its display driver registered it,
        /// or null: HardwareInformation.qwMemorySize under the device's driver
        /// key (Enum\&lt;instance&gt;\Driver -> Control\Class\&lt;that&gt;). It is the
        /// figure Task Manager and GPU-Z show, and it is read by the PnP
        /// instance, so unlike LibreHardwareMonitor's vendor-API sensors it
        /// cannot be paired with the wrong card. Readable unprivileged.
        ///
        /// On this machine it matches nvidia-smi to the MiB (RTX 3090 24576,
        /// RTX 4070 SUPER 12282) and the Radeon iGPU's 512 MB carve-out, where
        /// DXGI's dedicated-memory figure is a few percent under (24326, 11997,
        /// 486): enough to move the pad's VRAM byte by a point.
        ///
        /// DXGI's figure is passed in as a sanity check: a registry value far
        /// from it is not trusted, and the caller falls back to DXGI.
        /// </summary>
        public static double? DriverVramMb(string pnpId, double? dxgiMb)
        {
            if (string.IsNullOrEmpty(pnpId)) return null;
            try
            {
                using (var en = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Enum\" + pnpId, false))
                {
                    var drv = en?.GetValue("Driver") as string;
                    if (string.IsNullOrEmpty(drv)) return null;
                    using (var cls = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Class\" + drv, false))
                    {
                        if (cls == null) return null;
                        ulong bytes = RegBytes(cls.GetValue("HardwareInformation.qwMemorySize"));
                        if (bytes == 0)
                        {
                            // The 32-bit value saturates near 4 GB (0xFFF00000
                            // here), so it only counts below that.
                            ulong legacy = RegBytes(cls.GetValue("HardwareInformation.MemorySize"));
                            if (legacy < 0xFF000000UL) bytes = legacy;
                        }
                        if (bytes < 16UL * 1024 * 1024) return null;
                        double mb = bytes / 1024.0 / 1024.0;
                        if (dxgiMb.HasValue && dxgiMb.Value > 0 && (mb < dxgiMb.Value * 0.95 || mb > dxgiMb.Value * 1.25))
                            return null;
                        return mb;
                    }
                }
            }
            catch (Exception) { return null; }     // no access, or no such key
        }

        private static ulong RegBytes(object v)
        {
            switch (v)
            {
                case long l: return l > 0 ? (ulong)l : 0;
                case int i: return (uint)i;
                case byte[] b when b.Length >= 8: return BitConverter.ToUInt64(b, 0);
                case byte[] b when b.Length >= 4: return BitConverter.ToUInt32(b, 0);
                default: return 0;
            }
        }

        /// <summary>
        /// The adapter LUID for a PnP instance id, via the display adapter's
        /// device interface path. The path is the instance id with '\' turned
        /// into '#', wrapped in \\?\ ... #{GUID_DISPLAY_DEVICE_ARRIVAL} - the
        /// same name D3DKMT uses for the adapter, and the route LHM takes to
        /// its own D3D sensors.
        /// </summary>
        private static long? LuidOf(string pnpId)
        {
            IntPtr name = IntPtr.Zero;
            try
            {
                name = Marshal.StringToHGlobalUni(@"\\?\" + pnpId.Replace('\\', '#') +
                                                  "#{1ca05180-a699-450a-9a0c-de4fbe3ddd89}");
                var open = new D3DKMT_OPENADAPTERFROMDEVICENAME { pDeviceName = name };
                if (D3DKMTOpenAdapterFromDeviceName(ref open) != 0) return null;
                var close = new D3DKMT_CLOSEADAPTER { hAdapter = open.hAdapter };
                D3DKMTCloseAdapter(ref close);
                return ((long)open.LuidHighPart << 32) | open.LuidLowPart;
            }
            catch (Exception) { return null; }       // gdi32 export absent - pci/name still match
            finally { if (name != IntPtr.Zero) Marshal.FreeHGlobal(name); }
        }

        // ---- interop ------------------------------------------------------

        private const int DXGI_ERROR_NOT_FOUND = unchecked((int)0x887A0002);
        private const uint DXGI_ADAPTER_FLAG_SOFTWARE = 2;

        [DllImport("dxgi.dll")]
        private static extern int CreateDXGIFactory1(ref Guid riid, out IDXGIFactory1 factory);

        [DllImport("gdi32.dll")]
        private static extern int D3DKMTOpenAdapterFromDeviceName(ref D3DKMT_OPENADAPTERFROMDEVICENAME p);

        [DllImport("gdi32.dll")]
        private static extern int D3DKMTCloseAdapter(ref D3DKMT_CLOSEADAPTER p);

        [StructLayout(LayoutKind.Sequential)]
        private struct D3DKMT_OPENADAPTERFROMDEVICENAME
        {
            public IntPtr pDeviceName;
            public uint hAdapter;
            public uint LuidLowPart;
            public int LuidHighPart;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct D3DKMT_CLOSEADAPTER
        {
            public uint hAdapter;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct DXGI_ADAPTER_DESC1
        {
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Description;
            public uint VendorId;
            public uint DeviceId;
            public uint SubSysId;
            public uint Revision;
            public UIntPtr DedicatedVideoMemory;
            public UIntPtr DedicatedSystemMemory;
            public UIntPtr SharedSystemMemory;
            public uint LuidLowPart;
            public int LuidHighPart;
            public uint Flags;
        }

        // COM interop interfaces do not inherit vtables, so each one restates
        // its base interfaces' methods first, in declaration order. Only the
        // methods called here have real signatures; the rest hold their slot.

        [ComImport, Guid("770aae78-f26f-4dba-a829-253c83d1b387"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IDXGIFactory1
        {
            // IDXGIObject
            [PreserveSig] int SetPrivateData(ref Guid name, uint size, IntPtr data);
            [PreserveSig] int SetPrivateDataInterface(ref Guid name, IntPtr unknown);
            [PreserveSig] int GetPrivateData(ref Guid name, ref uint size, IntPtr data);
            [PreserveSig] int GetParent(ref Guid riid, out IntPtr parent);
            // IDXGIFactory
            [PreserveSig] int EnumAdapters(uint index, out IntPtr adapter);
            [PreserveSig] int MakeWindowAssociation(IntPtr hwnd, uint flags);
            [PreserveSig] int GetWindowAssociation(out IntPtr hwnd);
            [PreserveSig] int CreateSwapChain(IntPtr device, IntPtr desc, out IntPtr swapChain);
            [PreserveSig] int CreateSoftwareAdapter(IntPtr module, out IntPtr adapter);
            // IDXGIFactory1
            [PreserveSig] int EnumAdapters1(uint index, out IDXGIAdapter1 adapter);
            [PreserveSig] int IsCurrent();
        }

        [ComImport, Guid("29038f61-3839-4626-91fd-086879011a05"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IDXGIAdapter1
        {
            // IDXGIObject
            [PreserveSig] int SetPrivateData(ref Guid name, uint size, IntPtr data);
            [PreserveSig] int SetPrivateDataInterface(ref Guid name, IntPtr unknown);
            [PreserveSig] int GetPrivateData(ref Guid name, ref uint size, IntPtr data);
            [PreserveSig] int GetParent(ref Guid riid, out IntPtr parent);
            // IDXGIAdapter
            [PreserveSig] int EnumOutputs(uint index, out IntPtr output);
            [PreserveSig] int GetDesc(IntPtr desc);
            [PreserveSig] int CheckInterfaceSupport(ref Guid name, out long umdVersion);
            // IDXGIAdapter1
            [PreserveSig] int GetDesc1(out DXGI_ADAPTER_DESC1 desc);
        }
    }
}
