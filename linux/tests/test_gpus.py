"""GPU discovery and readings against fake /sys/class/drm trees."""
import os
import struct
import unittest

from manta_monitor import gpus
from .fake import Clock, TreeCase, mkdir, put

GIB = 1024 ** 3

PCI_IDS = """\
# fake pci.ids: same layout as the real file
1002  Advanced Micro Devices, Inc. [AMD/ATI]
\t15bf  Phoenix1
\t73bf  Navi 21 [Radeon RX 6800/6800 XT / 6900 XT]
\t\t1002 0e3a  Radeon RX 6900 XT
10de  NVIDIA Corporation
\t2204  GA102 [GeForce RTX 3090]
\t2786  AD104 [GeForce RTX 4070]
1af4  Red Hat, Inc.
\t1050  Virtio 1.0 GPU
8086  Intel Corporation
\t0f31  Atom Processor Z36xxx/Z37xxx Series Graphics & Display
\t56a0  DG2 [Arc A770]
C 03  Display controller
\t00  VGA compatible controller
"""

SMI = """\
00000000:01:00.0, 37, 61, 215.32, 1650, 4096, 24576
00000000:0A:00.0, 3, 35, 18.50, 210, 512, 12282
"""

# libdrm's amdgpu.ids, same layout as /usr/share/libdrm/amdgpu.ids
AMDGPU_IDS = """\
# List of AMDGPU IDs
#
# Syntax:
# device_id,\trevision_id,\tproduct_name        <-- single tab after comma

1.0.0
15BF,\t00,\tAMD Radeon 780M
15BF,\tC5,\tAMD Radeon 740M
163F,\tAE,\tAMD Custom GPU 0405
73BF,\tC0,\tAMD Radeon RX 6900 XT
73BF,\tC1,\tAMD Radeon RX 6800 XT
"""


def gpu_metrics(fmt_rev):
    # metrics_table_header: u16 size, u8 format_revision, u8 content_revision
    return struct.pack("<HBB", 120, fmt_rev, 1) + bytes(116)


class DrmTree(TreeCase):
    def setUp(self):
        super().setUp()
        self.ids = put(self.tmp, "pci.ids", PCI_IDS)
        s = self.sysfile
        # card0: Intel iGPU on i915 - clock only, as on the J1900
        s("class/drm/card0/device/uevent",
          "DRIVER=i915\nPCI_CLASS=30000\nPCI_ID=8086:0F31\nPCI_SLOT_NAME=0000:00:02.0\n")
        s("class/drm/card0/device/vendor", "0x8086\n")
        s("class/drm/card0/device/device", "0x0f31\n")
        s("class/drm/card0/gt_act_freq_mhz", "350\n")
        s("class/drm/card0/gt_cur_freq_mhz", "400\n")
        # connectors and render nodes live in the same directory
        s("class/drm/card0-HDMI-A-1/status", "disconnected\n")
        mkdir(self.sys, "class/drm/card0-HDMI-A-1/device")
        mkdir(self.sys, "class/drm/renderD128/device")
        s("class/drm/version", "drm 1.1.0 20060810\n")
        # card1: AMD discrete card with its own hwmon
        d = "class/drm/card1/device/"
        s(d + "uevent", "DRIVER=amdgpu\nPCI_ID=1002:73BF\nPCI_SLOT_NAME=0000:03:00.0\n")
        s(d + "vendor", "0x1002\n")
        s(d + "device", "0x73bf\n")
        s(d + "gpu_busy_percent", "12\n")
        s(d + "mem_info_vram_used", str(int(1.5 * GIB)) + "\n")
        s(d + "mem_info_vram_total", str(16 * GIB) + "\n")
        s(d + "gpu_metrics", gpu_metrics(1))
        h = d + "hwmon/hwmon4/"
        s(h + "name", "amdgpu\n")
        s(h + "temp1_input", "45000\n"); s(h + "temp1_label", "edge\n")
        s(h + "temp2_input", "52000\n"); s(h + "temp2_label", "junction\n")
        s(h + "temp3_input", "60000\n"); s(h + "temp3_label", "mem\n")
        s(h + "power1_average", "31200000\n")
        s(h + "freq1_input", "1200000000\n"); s(h + "freq1_label", "sclk\n")
        s(h + "freq2_input", "1000000000\n"); s(h + "freq2_label", "mclk\n")
        # card2: NVIDIA on the proprietary driver - readings via nvidia-smi
        d = "class/drm/card2/device/"
        s(d + "uevent", "DRIVER=nvidia\nPCI_ID=10DE:2204\nPCI_SLOT_NAME=0000:01:00.0\n")
        s(d + "vendor", "0x10de\n")
        s(d + "device", "0x2204\n")
        # card3: a firmware framebuffer left over from boot - not a GPU
        s("class/drm/card3/device/uevent", "DRIVER=simpledrm\n")
        # card10: an AMD APU. Numbered after card2 - a string sort puts it first.
        d = "class/drm/card10/device/"
        s(d + "uevent", "DRIVER=amdgpu\nPCI_ID=1002:15BF\nPCI_SLOT_NAME=0000:e5:00.0\n")
        s(d + "vendor", "0x1002\n")
        s(d + "device", "0x15bf\n")
        s(d + "gpu_busy_percent", "4\n")
        s(d + "gpu_metrics", gpu_metrics(2))
        s(d + "hwmon/hwmon7/name", "amdgpu\n")
        s(d + "hwmon/hwmon7/temp1_input", "41000\n")
        s(d + "hwmon/hwmon7/temp1_label", "edge\n")
        s(d + "hwmon/hwmon7/power1_input", "9100000\n")
        self.smi_calls = 0

    def smi(self, exe):
        self.smi_calls += 1
        return SMI

    def reader(self, **kw):
        kw.setdefault("smi", self.smi)
        kw.setdefault("smi_exe", "/usr/bin/nvidia-smi")
        # No amdgpu.ids unless a test brings one: the box running these has a
        # real one, which would rename the fake cards.
        kw.setdefault("amdgpu_ids", (os.path.join(self.tmp, "none.ids"),))
        return gpus.GpuReader(self.sys, self.proc, pci_ids=(self.ids,),
                              lspci=lambda addr: (None, None), **kw)

    def by_id(self, rows):
        return {g["id"]: g for g in rows}


class TestOrder(DrmTree):
    def test_numeric_order_and_non_gpus_skipped(self):
        self.assertEqual([n for n, _ in gpus.drm_cards(self.sys)], [0, 1, 2, 3, 10])
        rows = self.reader().read()
        self.assertEqual([g["id"] for g in rows],
                         ["pci-0000:00:02.0", "pci-0000:03:00.0", "pci-0000:01:00.0", "pci-0000:e5:00.0"])

    def test_names_vendor_integrated(self):
        g = self.by_id(self.reader().read())
        self.assertEqual(g["pci-0000:00:02.0"]["name"],
                         "Intel Atom Processor Z36xxx/Z37xxx Series Graphics & Display")
        self.assertEqual(g["pci-0000:03:00.0"]["name"], "AMD Radeon RX 6800/6800 XT / 6900 XT")
        self.assertEqual(g["pci-0000:01:00.0"]["name"], "NVIDIA GeForce RTX 3090")
        self.assertEqual(g["pci-0000:e5:00.0"]["name"], "AMD Phoenix1")
        self.assertEqual([g[k]["vendor"] for k in sorted(g)], ["intel", "nvidia", "amd", "amd"])
        self.assertTrue(g["pci-0000:00:02.0"]["integrated"])       # bus 00
        self.assertFalse(g["pci-0000:03:00.0"]["integrated"])      # metrics rev 1 = dGPU
        self.assertTrue(g["pci-0000:e5:00.0"]["integrated"])       # metrics rev 2 = APU
        self.assertFalse(g["pci-0000:01:00.0"]["integrated"])

    def test_amd_names_from_libdrm_by_revision(self):
        # pci.ids says "Phoenix1" and "RX 6800/6800 XT / 6900 XT"; libdrm's
        # table names the product, told apart by PCI revision.
        ids = put(self.tmp, "amdgpu.ids", AMDGPU_IDS)
        self.sysfile("class/drm/card10/device/revision", "0xc5\n")
        self.sysfile("class/drm/card1/device/revision", "0xc1\n")
        g = self.by_id(self.reader(amdgpu_ids=(ids,)).read())
        self.assertEqual(g["pci-0000:e5:00.0"]["name"], "AMD Radeon 740M")
        self.assertEqual(g["pci-0000:03:00.0"]["name"], "AMD Radeon RX 6800 XT")
        self.assertEqual(g["pci-0000:01:00.0"]["name"], "NVIDIA GeForce RTX 3090")    # AMD only
        # a revision libdrm does not list is not guessed: pci.ids it is
        self.sysfile("class/drm/card1/device/revision", "0xcf\n")
        g = self.by_id(self.reader(amdgpu_ids=(ids,)).read())
        self.assertEqual(g["pci-0000:03:00.0"]["name"], "AMD Radeon RX 6800/6800 XT / 6900 XT")
        self.assertEqual(gpus.lookup_amdgpu_ids(0x163F, 0xAE, (ids,)), "AMD Custom GPU 0405")
        self.assertIsNone(gpus.lookup_amdgpu_ids(0x163F, 0xAE, (os.path.join(self.tmp, "none.ids"),)))

    def test_smu14_apu_metrics_is_integrated(self):
        # Strix Point / Krackan publish gpu_metrics_v3_0: format revision 3
        self.sysfile("class/drm/card10/device/gpu_metrics", gpu_metrics(3))
        self.assertTrue(self.by_id(self.reader().read())["pci-0000:e5:00.0"]["integrated"])

    def test_every_entry_has_the_protocol_fields(self):
        for g in self.reader().read():
            self.assertEqual(set(g), {"id", "name", "vendor", "integrated", "load", "temp", "hotspot",
                                      "power", "clock", "vramUsed", "vramTotal"})


class TestReadings(DrmTree):
    def test_amdgpu_reads_its_own_card(self):
        g = self.by_id(self.reader().read())
        amd = g["pci-0000:03:00.0"]
        self.assertEqual((amd["load"], amd["temp"], amd["hotspot"], amd["power"], amd["clock"]),
                         (12.0, 45.0, 52.0, 31.2, 1.2))
        self.assertEqual((amd["vramUsed"], amd["vramTotal"]), (1.5, 16.0))
        apu = g["pci-0000:e5:00.0"]
        # the APU's numbers come from the APU, not from card1's hwmon - and no
        # power: its PPT node (9.1 W here) is the whole socket (gpus.md "power")
        self.assertEqual((apu["load"], apu["temp"], apu["hotspot"], apu["power"]), (4.0, 41.0, None, None))

    def test_intel_clock_only(self):
        intel = self.by_id(self.reader().read())["pci-0000:00:02.0"]
        self.assertEqual(intel["clock"], 0.35)                     # gt_act, not gt_cur
        for k in ("load", "temp", "hotspot", "power", "vramUsed", "vramTotal"):
            self.assertIsNone(intel[k], k)

    def test_intel_falls_back_to_cur_freq(self):
        os.remove(os.path.join(self.sys, "class", "drm", "card0", "gt_act_freq_mhz"))
        self.assertEqual(self.by_id(self.reader().read())["pci-0000:00:02.0"]["clock"], 0.4)

    def test_nvidia_matched_by_pci_address(self):
        nv = self.by_id(self.reader().read())["pci-0000:01:00.0"]
        self.assertEqual((nv["load"], nv["temp"], nv["power"], nv["clock"]), (37.0, 61.0, 215.3, 1.65))
        self.assertEqual((nv["vramUsed"], nv["vramTotal"], nv["hotspot"]), (4.0, 24.0, None))
        self.assertEqual(self.smi_calls, 1)

    def test_no_nvidia_smi_means_name_only(self):
        nv = self.by_id(self.reader(smi_exe="").read())["pci-0000:01:00.0"]
        self.assertEqual(nv["name"], "NVIDIA GeForce RTX 3090")
        self.assertTrue(all(nv[k] is None for k in gpus.FIELDS))
        self.assertEqual(self.smi_calls, 0)

    @unittest.skipIf(os.name == "nt", "the fake tree needs PCI addresses, with ':', as file names")
    def test_nvidia_without_drm_card_is_appended(self):
        self.procfile("driver/nvidia/gpus/0000:0a:00.0/information", "Model: x\n")
        self.sysfile("bus/pci/devices/0000:0a:00.0/vendor", "0x10de\n")
        self.sysfile("bus/pci/devices/0000:0a:00.0/device", "0x2786\n")
        rows = self.reader().read()
        self.assertEqual(rows[-1]["id"], "pci-0000:0a:00.0")
        self.assertEqual(rows[-1]["name"], "NVIDIA GeForce RTX 4070")
        self.assertEqual(rows[-1]["load"], 3.0)
        self.assertEqual(len(rows), 5)

    def test_suspended_card_is_not_polled(self):
        # asleep from the start: no live readings, but its size is known -
        # mem_info_vram_total is a figure the driver keeps, safe to read
        self.sysfile("class/drm/card1/device/power/runtime_status", "suspended\n")
        amd = self.by_id(self.reader().read())["pci-0000:03:00.0"]
        self.assertEqual(amd["name"], "AMD Radeon RX 6800/6800 XT / 6900 XT")
        self.assertEqual(amd["vramTotal"], 16.0)
        self.assertTrue(all(amd[k] is None for k in gpus.FIELDS if k != "vramTotal"))

    def test_vram_total_survives_sleep_and_smi_backoff(self):
        # The panel's layout signature includes vramTotal: flipping it to null
        # on each suspend rebuilt the full view every time a dGPU slept.
        clock = Clock()
        out = [SMI]
        r = self.reader(clock=clock, smi=lambda exe: out[0])
        g = self.by_id(r.read())
        self.assertEqual((g["pci-0000:03:00.0"]["vramTotal"], g["pci-0000:01:00.0"]["vramTotal"]), (16.0, 24.0))
        for card in ("card1", "card2"):
            self.sysfile("class/drm/%s/device/power/runtime_status" % card, "suspended\n")
        clock.advance(1)
        g = self.by_id(r.read())
        for gid, total in (("pci-0000:03:00.0", 16.0), ("pci-0000:01:00.0", 24.0)):
            self.assertEqual(g[gid]["vramTotal"], total, gid)
            self.assertIsNone(g[gid]["vramUsed"], gid)
            self.assertIsNone(g[gid]["load"], gid)
        # awake again, but nvidia-smi failing and backing off: size still known
        self.sysfile("class/drm/card2/device/power/runtime_status", "active\n")
        out[0] = None
        clock.advance(gpus.GpuReader.RESCAN_S)                 # and through a rescan
        nv = self.by_id(r.read())["pci-0000:01:00.0"]
        self.assertEqual((nv["vramTotal"], nv["load"]), (24.0, None))

    def test_smi_failure_backs_off(self):
        clock = Clock()
        calls = []
        r = self.reader(smi=lambda exe: calls.append(1), clock=clock)   # returns None = failed
        r.read()
        clock.advance(1)
        r.read()
        self.assertEqual(len(calls), 1)
        clock.advance(gpus.GpuReader.SMI_BACKOFF_S)
        r.read()
        self.assertEqual(len(calls), 2)

    def test_energy_counter_power(self):
        # i915/xe discrete cards publish energy, not power
        d = "class/drm/card0/device/hwmon/hwmon9/"
        self.sysfile(d + "name", "i915\n")
        self.sysfile(d + "energy1_input", "1000000\n")
        clock = Clock()
        r = self.reader(clock=clock)
        self.assertIsNone(self.by_id(r.read())["pci-0000:00:02.0"]["power"])
        self.sysfile(d + "energy1_input", "13000000\n")              # +12 J
        clock.advance(2.0)
        self.assertEqual(self.by_id(r.read())["pci-0000:00:02.0"]["power"], 6.0)

    def test_unlabelled_amdgpu_temp2_is_junction(self):
        h = "class/drm/card1/device/hwmon/hwmon4/"
        for f in ("temp1_label", "temp2_label", "temp3_label"):
            os.remove(os.path.join(self.sys, *(h + f).split("/")))
        os.remove(os.path.join(self.sys, *(h + "temp3_input").split("/")))
        amd = self.by_id(self.reader().read())["pci-0000:03:00.0"]
        self.assertEqual((amd["temp"], amd["hotspot"]), (45.0, 52.0))

    def test_pp_dpm_sclk_fallback(self):
        h = "class/drm/card1/device/hwmon/hwmon4/"
        os.remove(os.path.join(self.sys, *(h + "freq1_input").split("/")))
        self.sysfile("class/drm/card1/device/pp_dpm_sclk", "0: 500Mhz\n1: 2105Mhz *\n2: 2500Mhz\n")
        self.assertEqual(self.by_id(self.reader().read())["pci-0000:03:00.0"]["clock"], 2.1)

    def test_xe_arc_card(self):
        # Arc on xe: off bus 0, temperature labelled pkg (no temp1), clock
        # from the GT's freq0 directory
        d = "class/drm/card11/device/"
        self.sysfile(d + "uevent", "DRIVER=xe\nPCI_ID=8086:56A0\nPCI_SLOT_NAME=0000:04:00.0\n")
        self.sysfile(d + "hwmon/hwmon9/name", "xe\n")
        self.sysfile(d + "hwmon/hwmon9/temp2_input", "48000\n")
        self.sysfile(d + "hwmon/hwmon9/temp2_label", "pkg\n")
        self.sysfile(d + "hwmon/hwmon9/temp3_input", "55000\n")
        self.sysfile(d + "hwmon/hwmon9/temp3_label", "vram\n")
        self.sysfile(d + "tile0/gt0/freq0/act_freq", "2100\n")
        arc = self.by_id(self.reader().read())["pci-0000:04:00.0"]
        self.assertEqual((arc["name"], arc["vendor"], arc["integrated"]), ("Intel Arc A770", "intel", False))
        self.assertEqual((arc["temp"], arc["clock"], arc["load"], arc["vramTotal"]), (48.0, 2.1, None, None))

    def test_rescan_reuses_names(self):
        # no pci.ids: names come from lspci, once per card, not every rescan
        calls, clock = [], Clock()
        r = gpus.GpuReader(self.sys, self.proc, pci_ids=(os.path.join(self.tmp, "none.ids"),),
                           smi=self.smi, smi_exe="", clock=clock, amdgpu_ids=(),
                           lspci=lambda addr: calls.append(addr) or (None, None))
        first = r.read()
        self.assertEqual(len(calls), 4)
        clock.advance(gpus.GpuReader.RESCAN_S)
        again = r.read()
        self.assertEqual(len(calls), 4)
        self.assertEqual([(g["id"], g["name"], g["integrated"]) for g in again],
                         [(g["id"], g["name"], g["integrated"]) for g in first])
        # a different card in the same slot is named afresh
        self.sysfile("class/drm/card1/device/device", "0x15bf\n")
        clock.advance(gpus.GpuReader.RESCAN_S)
        r.read()
        self.assertEqual(calls[4:], ["0000:03:00.0"])

    def test_no_drm_at_all(self):
        self.assertEqual(gpus.GpuReader(os.path.join(self.tmp, "nowhere"), self.proc).read(), [])


class TestIdleDgpu(DrmTree):
    """A laptop dGPU that woke once must be left to suspend again: reads keep
    resetting its autosuspend timer, so unwatched it is read only every
    idle_s, never inside its autosuspend delay."""

    def setUp(self):
        super().setUp()
        for card in ("card0", "card1", "card2"):          # the iGPU has runtime PM too
            self.sysfile("class/drm/%s/device/power/control" % card, "auto\n")
            self.sysfile("class/drm/%s/device/power/autosuspend_delay_ms" % card, "5000\n")
            self.sysfile("class/drm/%s/device/power/runtime_status" % card, "active\n")
        self.clock = Clock()
        self.r = self.reader(clock=self.clock)

    def busy(self, pct, mhz):
        self.sysfile("class/drm/card1/device/gpu_busy_percent", "%d\n" % pct)
        self.sysfile("class/drm/card0/gt_act_freq_mhz", "%d\n" % mhz)

    def read(self, watch, choice=None, dt=1.0):
        self.clock.advance(dt)
        g = self.by_id(self.r.read(choice, watch))
        return g["pci-0000:03:00.0"]["load"], g["pci-0000:00:02.0"]["clock"]

    def test_unwatched_dgpu_is_not_reread_within_its_delay(self):
        self.assertEqual(self.read(gpus.WATCH_NONE), (12.0, 0.35))      # first sight: read once
        self.assertEqual(self.smi_calls, 1)
        self.busy(80, 500)
        # 1 s and 6 s later (past the 5 s delay, inside idle_s): last values,
        # no sysfs read, no nvidia-smi - while the iGPU is read every poll
        self.assertEqual(self.read(gpus.WATCH_NONE), (12.0, 0.5))
        self.busy(81, 600)
        self.assertEqual(self.read(gpus.WATCH_NONE, dt=5.0), (12.0, 0.6))
        self.assertEqual(self.smi_calls, 1)
        self.assertGreaterEqual(gpus.IDLE_READ_S, 2 * 5.0)
        self.assertEqual(self.read(gpus.WATCH_NONE, dt=gpus.IDLE_READ_S), (81.0, 0.6))
        self.assertEqual(self.smi_calls, 2)

    def test_panel_open_reads_every_poll(self):
        self.read(gpus.WATCH_NONE)
        self.busy(70, 350)
        self.assertEqual(self.read(gpus.WATCH_ALL), (70.0, 0.35))
        self.busy(71, 350)
        self.assertEqual(self.read(gpus.WATCH_ALL), (71.0, 0.35))
        self.assertEqual(self.smi_calls, 3)

    def test_the_sent_gpu_is_read_every_poll(self):
        dgpu = {"id": "pci-0000:03:00.0", "name": None}
        self.read(gpus.WATCH_SENT, dgpu)
        self.busy(60, 350)
        self.assertEqual(self.read(gpus.WATCH_SENT, dgpu), (60.0, 0.35))
        # Auto sends card0, the iGPU: then the dGPU is unwatched again
        self.busy(61, 350)
        self.assertEqual(self.read(gpus.WATCH_SENT, None), (60.0, 0.35))
        # the sent NVIDIA card gets nvidia-smi every poll; unsent, it does not
        nv = {"id": "pci-0000:01:00.0", "name": None}
        n = self.smi_calls
        self.read(gpus.WATCH_SENT, nv)
        self.read(gpus.WATCH_SENT, nv)
        self.assertEqual(self.smi_calls, n + 2)
        self.read(gpus.WATCH_SENT, None)
        self.assertEqual(self.smi_calls, n + 2)

    def test_without_runtime_pm_it_is_read_every_poll(self):
        # power/control "on": the kernel never suspends it, reads cost nothing
        self.sysfile("class/drm/card1/device/power/control", "on\n")
        self.read(gpus.WATCH_NONE)
        self.busy(55, 350)
        self.assertEqual(self.read(gpus.WATCH_NONE), (55.0, 0.35))

    def test_idle_interval_outlasts_a_long_delay(self):
        self.sysfile("class/drm/card1/device/power/autosuspend_delay_ms", "20000\n")
        self.read(gpus.WATCH_NONE)
        self.busy(44, 350)
        self.assertEqual(self.read(gpus.WATCH_NONE, dt=gpus.IDLE_READ_S + 1), (12.0, 0.35))
        self.assertEqual(self.read(gpus.WATCH_NONE, dt=40.0 - gpus.IDLE_READ_S), (44.0, 0.35))

    def test_last_values_survive_a_rescan(self):
        self.read(gpus.WATCH_NONE)
        self.busy(33, 350)
        self.assertEqual(self.read(gpus.WATCH_NONE, dt=gpus.GpuReader.RESCAN_S), (12.0, 0.35))


class TestNames(TreeCase):
    def test_pretty_names(self):
        p = gpus.pretty_name
        self.assertEqual(p("nvidia", "NVIDIA Corporation", "AD104 [GeForce RTX 4070]"), "NVIDIA GeForce RTX 4070")
        self.assertEqual(p("intel", "Intel Corporation", "DG2 [Arc A770]"), "Intel Arc A770")
        self.assertEqual(p("other", "Red Hat, Inc.", "Virtio 1.0 GPU"), "Red Hat Virtio 1.0 GPU")
        self.assertEqual(p("other", "ASPEED Technology, Inc.", "ASPEED Graphics Family"),
                         "ASPEED Graphics Family")

    def test_lookup_stops_at_vendor_block(self):
        ids = put(self.tmp, "pci.ids", PCI_IDS)
        self.assertEqual(gpus.lookup_pci_ids(0x8086, 0x56a0, (ids,)), ("Intel Corporation", "DG2 [Arc A770]"))
        # 0x00 under vendor 0x10de does not exist; the class section must not match
        self.assertEqual(gpus.lookup_pci_ids(0x10DE, 0x0000, (ids,)), ("NVIDIA Corporation", None))

    def test_fallbacks(self):
        missing = (os.path.join(self.tmp, "none.ids"),)
        self.assertEqual(gpus.gpu_name("amd", 0x1002, 0x1234, "0000:03:00.0", "amdgpu", missing,
                                       lambda a: ("Advanced Micro Devices, Inc. [AMD/ATI]", "Navi 48 [Radeon RX 9070 XT]")),
                         "AMD Radeon RX 9070 XT")
        self.assertEqual(gpus.gpu_name("amd", 0x1002, 0x1234, "0000:03:00.0", "amdgpu", missing,
                                       lambda a: (None, None)), "AMD GPU")
        self.assertEqual(gpus.gpu_name("other", None, None, None, "virtio_gpu", missing,
                                       lambda a: (None, None)), "virtio_gpu GPU")


class TestSmiParse(TreeCase):
    def test_parse(self):
        rows = gpus.parse_nvidia_smi(
            "00000000:01:00.0, [N/A], 61, [Not Supported], 1650, 4096, 24576\n"
            "garbage line\n"
            "\n"
            "00000001:02:00.0, 5, 40, 20.0, 300, 100, 8192\n")
        self.assertEqual(set(rows), {"0000:01:00.0", "0001:02:00.0"})
        a = rows["0000:01:00.0"]
        self.assertIsNone(a["load"])
        self.assertIsNone(a["power"])
        self.assertEqual(a["temp"], 61.0)
        self.assertEqual(a["vramTotal"], 24.0)
        self.assertEqual(gpus.parse_nvidia_smi(None), {})
