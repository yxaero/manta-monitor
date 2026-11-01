"""Whole-snapshot schema and the procfs/sysfs parsers, on a fake machine."""
import collections
import os

from manta_monitor import sensors
from .fake import Clock, TreeCase

Usage = collections.namedtuple("Usage", "total used free")
GIB = 1024 ** 3

STAT1 = """cpu  100 0 100 800 0 0 0 0 0 0
cpu0 50 0 50 400 0 0 0 0 0 0
cpu1 50 0 50 400 0 0 0 0 0 0
intr 1 2 3
"""
STAT2 = """cpu  200 0 200 1000 0 0 0 0 0 0
cpu0 150 0 50 400 0 0 0 0 0 0
cpu1 50 0 150 500 0 0 0 0 0 0
intr 1 2 3
"""
MEMINFO = """MemTotal:        8000000 kB
MemFree:          500000 kB
MemAvailable:    6000000 kB
Buffers:          100000 kB
Cached:          2000000 kB
SwapCached:            0 kB
Shmem:            200000 kB
SReclaimable:     300000 kB
SwapTotal:       1048576 kB
SwapFree:         524288 kB
"""
CPUINFO = """processor\t: 0
model name\t: Intel(R) Celeron(R) CPU  J1900  @ 1.99GHz
cpu MHz\t\t: 2000.000

processor\t: 1
model name\t: Intel(R) Celeron(R) CPU  J1900  @ 1.99GHz
cpu MHz\t\t: 1000.000
"""


class Machine(TreeCase):
    def setUp(self):
        super().setUp()
        p, s = self.procfile, self.sysfile
        p("stat", STAT1)
        p("meminfo", MEMINFO)
        p("cpuinfo", CPUINFO)
        p("uptime", "302412.50 1000.00\n")
        p("self/mounts", "/dev/sda2 / ext4 rw 0 0\n/dev/sda1 /boot/efi vfat rw 0 0\n"
                         "nas:/vol /mnt/nas nfs rw 0 0\ntmpfs /run tmpfs rw 0 0\n")
        # Bay Trail coretemp: cores, no package sensor
        s("class/hwmon/hwmon0/name", "acpitz\n")
        s("class/hwmon/hwmon0/temp1_input", "27800\n")
        s("class/hwmon/hwmon1/name", "coretemp\n")
        for i, t in ((2, 40000), (3, 44000)):
            s("class/hwmon/hwmon1/temp%d_input" % i, "%d\n" % t)
            s("class/hwmon/hwmon1/temp%d_label" % i, "Core %d\n" % (i - 2))
        s("class/hwmon/hwmon2/name", "nct6775\n")
        s("class/hwmon/hwmon2/fan1_input", "0\n")          # empty header
        s("class/hwmon/hwmon2/fan2_input", "1200\n")
        s("class/hwmon/hwmon2/fan2_label", "cpu fan\n")
        for c, khz in ((0, 1800000), (1, 2200000)):
            s("devices/system/cpu/cpu%d/cpufreq/scaling_cur_freq" % c, "%d\n" % khz)
        s("class/powercap/intel-rapl-0/name", "package-0\n")
        s("class/powercap/intel-rapl-0/energy_uj", "1000000\n")
        s("class/powercap/intel-rapl-0/max_energy_range_uj", "262143328850\n")
        # disks: one SATA SSD, one USB stick, one loop device
        s("block/sda/device/model", "CNCTION 32GB    \n")
        s("block/sda/size", str(32 * GIB // 512) + "\n")
        s("block/sda/removable", "0\n")
        s("block/sda/stat", "100 0 2048 0 50 0 4096 0 0 0 0\n")
        s("class/block/sda1/partition", "1\n")
        s("class/block/sda2/partition", "2\n")
        s("block/sdb/device/model", "Flash Disk\n")
        s("block/sdb/size", str(64 * GIB // 512) + "\n")
        s("block/sdb/removable", "1\n")
        s("block/sdb/stat", "0 0 0 0 0 0 0 0 0 0 0\n")
        s("block/loop0/size", str(4 * GIB // 512) + "\n")
        # network: a live NIC, an unplugged one, and a VPN tunnel
        for name, state, rx in (("enp1s0", "up", 5000000), ("enp2s0", "down", 0), ("tailscale0", "up", 9)):
            if name != "tailscale0":
                os.makedirs(os.path.join(self.sys, "class", "net", name, "device"))
            s("class/net/%s/operstate" % name, state + "\n")
            s("class/net/%s/statistics/rx_bytes" % name, "%d\n" % rx)
            s("class/net/%s/statistics/tx_bytes" % name, "%d\n" % (rx // 10))
        s("class/net/enp1s0/speed", "1000\n")
        # one Intel iGPU
        s("class/drm/card0/device/uevent", "DRIVER=i915\nPCI_ID=8086:0F31\nPCI_SLOT_NAME=0000:00:02.0\n")
        s("class/drm/card0/gt_act_freq_mhz", "0\n")
        self.clock = Clock()

    def make(self):
        # sda's partitions are mounted at fake paths: disk_usage is injected
        sizes = {"/": Usage(30 * GIB, 12 * GIB, 18 * GIB), "/boot/efi": Usage(GIB // 2, GIB // 8, 0)}
        gr = sensors.gpu_mod.GpuReader(self.sys, self.proc, pci_ids=(), smi_exe="", amdgpu_ids=(),
                                       lspci=lambda a: (None, None), clock=self.clock)
        return sensors.Sensors(self.sys, self.proc, gpu_reader=gr, clock=self.clock,
                               disk_usage=lambda m: sizes[m])


class TestSnapshot(Machine):
    def test_schema(self):
        snap = self.make().snapshot()
        self.assertEqual(set(snap), {"simulated", "lhm", "host", "cpu", "gpu", "gpus", "gpuSel", "mem",
                                     "disks", "net", "battery", "fans", "power", "fps", "fpsSvc"})
        self.assertEqual(set(snap["host"]), {"name", "uptime", "cpuName", "gpuName", "memLine", "threadCount"})
        self.assertEqual(set(snap["cpu"]), {"load", "threads", "temp", "power", "clock", "pClock", "eClock"})
        self.assertEqual(set(snap["mem"]), {"total", "used", "cached", "free", "swapUsed", "swapTotal"})
        self.assertIsNone(snap["fps"])
        self.assertIs(snap["simulated"], False)

    def test_first_poll_rates_are_baselines(self):
        snap = self.make().snapshot()
        self.assertIsNone(snap["cpu"]["load"])
        self.assertEqual(snap["cpu"]["threads"], [])
        self.assertIsNone(snap["disks"][0]["read"])

    def test_second_poll(self):
        m = self.make()
        m.snapshot()
        self.procfile("stat", STAT2)
        self.sysfile("class/powercap/intel-rapl-0/energy_uj", "5000000\n")       # +4 J
        self.sysfile("block/sda/stat", "100 0 4096 0 50 0 6144 0 0 0 0\n")     # +1 MiB each way
        self.sysfile("class/net/enp1s0/statistics/rx_bytes", "%d\n" % (5000000 + 2 * 1048576))
        self.clock.advance(2.0)
        s = m.snapshot()
        self.assertEqual(s["cpu"]["load"], 50.0)            # 200 busy of 400
        self.assertEqual(s["cpu"]["threads"], [100, 50])
        self.assertEqual(s["cpu"]["power"], 2.0)
        self.assertEqual(s["power"]["cpu"], 2.0)
        self.assertEqual(s["disks"][0]["read"], 0.5)
        self.assertEqual(s["disks"][0]["write"], 0.5)
        self.assertEqual(s["net"][0]["down"], 1.0)

    def test_host_and_cpu(self):
        s = self.make().snapshot()
        self.assertEqual(s["host"]["cpuName"], "Intel Celeron J1900")
        self.assertEqual(s["host"]["uptime"], 302412.5)
        self.assertEqual(s["host"]["memLine"], "8 GB")
        self.assertEqual(s["cpu"]["temp"], 42.0)            # core average: no package sensor
        self.assertEqual(s["cpu"]["clock"], 2.0)
        self.assertIsNone(s["cpu"]["eClock"])

    def test_memory(self):
        m = self.make().snapshot()["mem"]
        self.assertEqual(m["total"], 7.6)
        self.assertEqual(m["used"], 1.9)                    # total - available
        self.assertEqual(m["free"], 5.7)
        self.assertEqual(m["cached"], 2.1)                  # buffers + cached + reclaimable - shmem
        self.assertEqual((m["swapUsed"], m["swapTotal"]), (0.5, 1.0))

    def test_disks_internal_first_and_virtual_skipped(self):
        d = self.make().snapshot()["disks"]
        self.assertEqual([x["name"] for x in d], ["CNCTION 32GB", "FLASH DISK"])
        self.assertEqual(d[0]["capGB"], 32)
        self.assertEqual(d[0]["usedPct"], 39.8)             # / and /boot/efi together: 12.125 of 30.5
        self.assertIsNone(d[1]["usedPct"])                  # nothing mounted from it
        self.assertIsNone(d[0]["temp"])

    def test_network_physical_and_up_only(self):
        n = self.make().snapshot()["net"]
        self.assertEqual([x["name"] for x in n], ["enp1s0"])
        self.assertEqual(n[0]["speedMbit"], 1000.0)

    def test_fans_listed_once_spinning(self):
        fans = self.make().snapshot()["fans"]
        self.assertEqual(fans, [{"name": "CPU FAN", "rpm": 1200.0}])

    def test_gpu_fields(self):
        s = self.make().snapshot()
        self.assertEqual(len(s["gpus"]), 1)
        self.assertEqual(s["gpu"]["id"], "pci-0000:00:02.0")
        self.assertEqual(s["gpu"]["clock"], 0.0)            # RC6: a real zero
        self.assertEqual(s["host"]["gpuName"], "Intel GPU")
        self.assertEqual(s["gpuSel"], {"index": 0, "id": "pci-0000:00:02.0", "auto": True, "missing": False})

    def test_no_battery_on_a_desktop(self):
        self.assertIsNone(self.make().snapshot()["battery"])

    def test_battery(self):
        b = "class/power_supply/BAT0/"
        for k, v in (("type", "Battery"), ("capacity", "81"), ("status", "Discharging"),
                     ("energy_now", "40000000"), ("energy_full", "50000000"),
                     ("energy_full_design", "57000000"), ("power_now", "10000000"), ("cycle_count", "0")):
            self.sysfile(b + k, v + "\n")
        self.sysfile("class/power_supply/AC/type", "Mains\n")
        self.sysfile("class/power_supply/AC/online", "0\n")
        self.sysfile("class/power_supply/hidpp_battery_0/type", "Battery\n")
        self.sysfile("class/power_supply/hidpp_battery_0/scope", "Device\n")
        bat = self.make().snapshot()["battery"]
        self.assertEqual(bat, {"pct": 81.0, "health": 87.7, "cycles": None, "temp": None, "power": 10.0,
                               "charging": False, "external": False, "minutes": 240})


class TestNames(TreeCase):
    def test_clean_cpu_name(self):
        c = sensors.clean_cpu_name
        self.assertEqual(c("Intel(R) Core(TM) i9-12900K"), "Intel Core i9-12900K")
        self.assertEqual(c("AMD Ryzen 9 7950X3D 16-Core Processor"), "AMD Ryzen 9 7950X3D")
        self.assertEqual(c("AMD Ryzen 7 5700G with Radeon Graphics"), "AMD Ryzen 7 5700G")
        self.assertEqual(c("12th Gen Intel(R) Core(TM) i7-1260P"), "12th Gen Intel Core i7-1260P")
        # the panel picks the Steam Deck's thermal limits by these names
        self.assertEqual(c("AMD Custom APU 0405"), "AMD Custom APU 0405")
        self.assertEqual(c("AMD Custom APU 0932"), "AMD Custom APU 0932")
        self.assertIsNone(c(""))

    def test_cpu_list(self):
        self.assertEqual(sensors._cpu_list("0-3,8,10-11"), {0, 1, 2, 3, 8, 10, 11})
