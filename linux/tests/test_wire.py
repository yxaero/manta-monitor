"""What the pad is sent: protocol/sysmon-v1.md section 3, rule 6.

The snapshot is rounded to 0.1 for the panel; the frame is encoded from the
readings it was rounded from (gpus.Rounded). The golden vectors hold the
encoder to the values they list. These hold the Linux host to the values it
feeds it, through the real Sensors, GpuReader, MantaLink, Host._publish and
--dump on a fake machine whose readings sit where rounding twice goes wrong.
"""
import contextlib
import io
import json
import os
import struct
from unittest import mock

from manta_monitor import __main__ as cli
from manta_monitor import gpus, sysmon
from manta_monitor.link import MantaLink
from manta_monitor.sensors import Sensors
from . import test_host
from .fake import Clock, TreeCase

MIB, GIB = 1024 ** 2, 1024 ** 3
MEM_TOTAL_KB = 3904000                    # 3.72 GiB, the J1900's: shown 3.7
MEM_USED_KB = 1006633                     # 0.96 GiB, shown 1.0: 25.78 % sent 26, not 27
APU_VRAM = {20: 4, 70: 14, 150: 29, 230: 45, 330: 64, 480: 94}        # MiB of 512 -> byte 6
SHOWN_VRAM = {20: 0, 70: 20, 150: 20, 230: 40, 330: 60, 480: 100}     # the same from 0.1 GB


def stat(n):
    # n polls of 63.46 % busy: busy 6346, idle 3654 per poll - shown 63.5
    line = "%d 0 0 %d 0 0 0 0 0 0" % (6346 * n, 3654 * n)
    return "cpu  %s\ncpu0 %s\n" % (line, line)


class Machine(TreeCase):
    """card0: an AMD APU with a 512 MiB carve-out - the first GPU, so AUTO
    sends it. card1: a discrete AMD card. A CPU at 63.46 % and 55.46 C, RAM
    at 25.78 %, and the Manta's vendor interface. No test methods: the
    TestCases below share it."""
    APU, DGPU = "pci-0000:e5:00.0", "pci-0000:03:00.0"

    def setUp(self):
        super().setUp()
        s = self.sysfile
        d = "class/drm/card0/device/"
        s(d + "uevent", "DRIVER=amdgpu\nPCI_ID=1002:15BF\nPCI_SLOT_NAME=0000:e5:00.0\n")
        s(d + "vendor", "0x1002\n")
        s(d + "device", "0x15bf\n")
        s(d + "gpu_busy_percent", "4\n")
        s(d + "mem_info_vram_total", "%d\n" % (512 * MIB))
        s(d + "gpu_metrics", struct.pack("<HBB", 120, 2, 1) + bytes(116))     # format 2: an APU
        s(d + "hwmon/hwmon7/name", "amdgpu\n")
        s(d + "hwmon/hwmon7/temp1_input", "41460\n")                          # shown 41.5, sent 41
        s(d + "hwmon/hwmon7/temp1_label", "edge\n")
        self.vram(20)
        d = "class/drm/card1/device/"
        s(d + "uevent", "DRIVER=amdgpu\nPCI_ID=1002:73BF\nPCI_SLOT_NAME=0000:03:00.0\n")
        s(d + "vendor", "0x1002\n")
        s(d + "device", "0x73bf\n")
        s(d + "gpu_busy_percent", "57\n")
        s(d + "mem_info_vram_total", "%d\n" % (16 * GIB))
        s(d + "mem_info_vram_used", "%d\n" % int(2.46 * GIB))                # 15.4 %; shown 2.5 of 16
        s(d + "gpu_metrics", struct.pack("<HBB", 120, 1, 1) + bytes(116))
        s(d + "hwmon/hwmon4/name", "amdgpu\n")
        s(d + "hwmon/hwmon4/temp1_input", "62460\n")                          # shown 62.5, sent 62
        s(d + "hwmon/hwmon4/temp1_label", "edge\n")
        s(d + "hwmon/hwmon4/power1_average", "150000000\n")
        s("class/hwmon/hwmon1/name", "coretemp\n")
        s("class/hwmon/hwmon1/temp1_input", "55460\n")                        # shown 55.5, sent 55
        s("class/hwmon/hwmon1/temp1_label", "Package id 0\n")
        s("class/hidraw/hidraw0/device/uevent", "DRIVER=hid-generic\nHID_ID=0003:00001A34:00000833\n")
        s("class/hidraw/hidraw0/device/report_descriptor", b"\x06\x00\xff\x09\x01")
        self.procfile("meminfo", "MemTotal: %d kB\nMemFree: 100000 kB\nMemAvailable: %d kB\n"
                      % (MEM_TOTAL_KB, MEM_TOTAL_KB - MEM_USED_KB))
        self.procfile("uptime", "1000.0 1000.0\n")
        self.polls = 0
        self.procfile("stat", stat(0))
        self.clock = Clock()
        self.writes = []

    def vram(self, mib):
        self.sysfile("class/drm/card0/device/mem_info_vram_used", "%d\n" % (mib * MIB))

    def sensors(self):
        reader = gpus.GpuReader(self.sys, self.proc, pci_ids=(), smi_exe="", amdgpu_ids=(),
                                lspci=lambda a: (None, None), clock=self.clock)
        return Sensors(self.sys, self.proc, gpu_reader=reader, clock=self.clock,
                       disk_usage=lambda m: None)

    def next_poll(self):
        """One poll's worth of CPU time, at 63.46 % busy."""
        self.polls += 1
        self.procfile("stat", stat(self.polls))
        self.clock.advance(1.0)

    def link(self):
        """The shipped sender, armed, writing to a fake hidraw node."""
        l = MantaLink(sys_root=self.sys, dev_root="/dev", opener=lambda p: 7,
                      writer=lambda fd, data: self.writes.append(bytes(data)) or len(data),
                      closer=lambda fd: None, access=lambda p: True)
        l.set_armed(True)
        return l

    def sent(self, l):
        """The frame the link writes on its next round."""
        n = len(self.writes)
        l.tick()
        self.assertEqual(len(self.writes), n + 1)
        f = self.writes[-1]
        self.assertEqual((len(f), f[:3], any(f[10:])), (64, b"\xf1\x01\x01", False))
        return f


class TestTheLinkSendsTheReadings(Machine):
    def setUp(self):
        super().setUp()
        self.src = self.sensors()
        self.src.snapshot()                         # the CPU load's baseline
        self.l = self.link()

    def poll(self, choice=None):
        self.next_poll()
        return self.src.snapshot(choice)

    def send(self, snap):
        self.l.update(snap)
        return self.sent(self.l)

    def test_apu_vram_from_the_cards_own_counters(self):
        # 0.1 GB of a 512 MiB carve-out is 20 points: rounded first, byte 6
        # moved in 20-point steps and was 0 - "no data" - under ~51 MiB.
        for mib, want in APU_VRAM.items():
            with self.subTest(mib=mib):
                self.vram(mib)
                snap = self.poll()
                self.assertEqual(snap["gpuSel"]["id"], self.APU)
                f = self.send(snap)
                self.assertEqual(f[6], want)
                self.assertEqual(f, sysmon.wire_frame(snap))
                shown = json.loads(json.dumps(snap))                  # what the panel gets
                self.assertEqual(shown["gpu"]["vramTotal"], 0.5)
                self.assertEqual(sysmon.encode_sysmon(shown)[6], SHOWN_VRAM[mib])

    def test_x5_readings_are_not_rounded_twice(self):
        snap = self.poll()
        shown = json.loads(json.dumps(snap))
        self.assertEqual((shown["cpu"]["load"], shown["cpu"]["temp"], shown["gpu"]["temp"]), (63.5, 55.5, 41.5))
        self.assertEqual((shown["mem"]["used"], shown["mem"]["total"]), (1.0, 3.7))
        f = self.send(snap)
        self.assertEqual(f[3], 63)                  # cpu 63.46 %: the sysmon-v1.md example
        self.assertEqual(f[4], 4)                   # the APU's busy %
        self.assertEqual(f[5], 26)                  # RAM from /proc/meminfo: 25.78 %, not 1.0/3.7
        self.assertEqual(f[7], 55)                  # package 55.46 C
        self.assertEqual(f[9], 41)                  # APU edge 41.46 C
        self.assertEqual(sysmon.frame_hex(sysmon.encode_sysmon(shown)), "f1 01 01 40 04 1b 00 38 00 2a")
        self.assertEqual(sysmon.frame_hex(f), "f1 01 01 3f 04 1a 04 37 00 29")
        # the readings ride along as an attribute: the JSON has no extra keys
        self.assertEqual(json.loads(json.dumps(snap)), snap)
        self.assertEqual(set(shown["gpu"]), set(shown["gpus"][0]))
        self.assertEqual(len(shown["gpus"][0]), 11)

    def test_a_picked_gpu_sends_its_own_readings(self):
        gl = self.poll()["gpus"]
        snap = self.poll({"id": self.DGPU, "name": gl[1]["name"]})
        self.assertEqual((snap["gpuSel"]["index"], snap["gpuSel"]["missing"]), (1, False))
        self.assertEqual(snap["power"]["gpu"], 150.0)
        f = self.send(snap)
        # `gpu` is a plain copy for display; its readings are found on the
        # gpus[] entry with the same id
        self.assertNotIsInstance(snap["gpu"], gpus.Rounded)
        self.assertEqual((f[4], f[6], f[9]), (57, 15, 62))  # 15.4 % of 16 GB, 62.46 C
        self.assertEqual((f[3], f[5], f[7]), (63, 26, 55))
        # The GTK thread re-resolves the choice (AUTO) while the sender holds
        # the snapshot: the frame follows the `gpu` it sees, with that GPU's
        # own readings, never a mix of the two.
        gpus.apply_selection(snap, snap["gpus"], None)
        f = self.send(snap)
        self.assertEqual((f[4], f[6], f[9]), (4, 4, 41))

    def test_a_snapshot_without_readings_is_sent_as_shown(self):
        # the golden vectors, the simulator: nothing kept, nothing to swap in
        snap = {"cpu": {"load": 63.5}, "mem": {"used": 1.0, "total": 3.7},
                "gpu": {"id": "x", "load": 4, "vramUsed": 0.0, "vramTotal": 0.5, "temp": 41.5},
                "gpus": [{"id": "x"}]}
        self.assertEqual(self.send(snap), sysmon.encode_sysmon(snap))


class TestGuiAndDumpPaths(Machine):
    """The two places a host's frame comes from: the GUI's poll -> _publish
    -> link, and --dump's 'frame:' line."""
    Rec = test_host.TestHostWithJunkSettings.Rec
    host = test_host.TestHostWithJunkSettings.host

    def test_publish_then_tick_writes_the_readings(self):
        src = self.sensors()
        src.snapshot()
        h = self.host({}, visible=False)
        h.link = self.link()
        self.next_poll()
        snap = src.snapshot(h.settings.get("mantaGpu"))
        h._publish(snap)
        f = self.sent(h.link)
        self.assertEqual(f, sysmon.wire_frame(snap))
        self.assertEqual(sysmon.frame_hex(f), "f1 01 01 3f 04 1a 04 37 00 29")
        # a GPU click re-resolves h.latest on the GTK thread; the next frame
        # carries the picked card's own readings
        h._on_set("mantaGpu", {"id": self.DGPU, "name": snap["gpus"][1]["name"]})
        f = self.sent(h.link)
        self.assertEqual((f[4], f[6], f[9]), (57, 15, 62))
        self.assertEqual(f, sysmon.wire_frame(h.latest))

    def test_dump_prints_the_frame_the_link_sends(self):
        src = self.sensors()
        old = os.environ.get("XDG_CONFIG_HOME")
        os.environ["XDG_CONFIG_HOME"] = os.path.join(self.tmp, "xdg")      # no settings.json
        out, err = io.StringIO(), io.StringIO()
        try:
            with mock.patch("manta_monitor.sensors.Sensors", lambda: src), \
                    mock.patch.object(cli.time, "sleep", lambda s: self.next_poll()), \
                    contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                code = cli.main(["--dump", "--once"])
        finally:
            if old is None:
                os.environ.pop("XDG_CONFIG_HOME", None)
            else:
                os.environ["XDG_CONFIG_HOME"] = old
        self.assertEqual(code, 0)
        shown = json.loads(out.getvalue())
        self.assertEqual((shown["cpu"]["load"], shown["gpu"]["vramUsed"]), (63.5, 0.0))
        self.assertEqual([l for l in err.getvalue().splitlines() if l.startswith("frame:")],
                         ["frame: f1 01 01 3f 04 1a 04 37 00 29"])
