"""Simulated machine for --sim: random-walk readings, TWO GPUs.

Two because that is what Milestone 2 is about - the GPU list, the MANTA tag on
the one being sent and the selector in Settings only appear with more than one,
and most test boxes (the J1900 included) have a single iGPU.

The pair is deliberately unequal: a discrete card with every reading, and an
Intel iGPU with the gaps a real one has (no load, temperature, power or VRAM
total without root), so the screenshots show how nulls render too.
"""
import random
import socket
import time

from . import gpus as gpu_mod


def _clamp(v, lo, hi):
    return max(lo, min(hi, v))


class MockSensors:
    def __init__(self, seed=7):
        self.r = random.Random(seed)
        self.cpu, self.dgpu, self.igpu = 22.0, 14.0, 30.0
        self.t0 = time.monotonic()

    def _walk(self, v, bias, step, lo, hi):
        return _clamp(v + (self.r.random() - bias) * step, lo, hi)

    def snapshot(self, choice=None, watch=None):
        # watch (who is looking, gpus.WATCH_*) only saves real hardware work;
        # simulated GPUs cost nothing to read.
        r = self.r
        self.cpu = self._walk(self.cpu, 0.45, 14, 3, 99)
        self.dgpu = self._walk(self.dgpu, 0.47, 18, 0, 99)
        self.igpu = self._walk(self.igpu, 0.5, 30, 0, 100)
        cpu, g = self.cpu, self.dgpu
        gpus = [
            {"id": "pci-0000:03:00.0", "name": "Simulated Radeon RX 7800 XT",
             "vendor": "amd", "integrated": False,
             "load": round(g, 1), "temp": round(38 + g * 0.4, 1), "hotspot": round(44 + g * 0.5, 1),
             "power": round(22 + g * 1.9, 1), "clock": round(1.4 + g / 120.0, 2),
             "vramUsed": round(2.1 + g / 22.0, 1), "vramTotal": 16.0},
            {"id": "pci-0000:00:02.0", "name": "Simulated UHD Graphics 770",
             "vendor": "intel", "integrated": True,
             "load": None, "temp": None, "hotspot": None, "power": None,
             "clock": round(0.3 + self.igpu / 80.0, 2), "vramUsed": None, "vramTotal": None},
        ]
        snap = {
            "simulated": True,
            "lhm": True,
            "host": {"name": socket.gethostname(), "uptime": time.monotonic() - self.t0 + 93784,
                     "cpuName": "SIMULATED CPU", "gpuName": None, "memLine": "32 GB",
                     "threadCount": 16},
            "cpu": {"load": round(cpu, 1),
                    "threads": [int(_clamp(cpu + (r.random() - 0.5) * 40, 0, 100)) for _ in range(16)],
                    "temp": round(44 + cpu * 0.35, 1), "power": round(18 + cpu * 0.9, 1),
                    "clock": round(3.2 + cpu / 90.0, 2), "pClock": None, "eClock": None},
            "mem": {"total": 32.0, "used": round(11 + cpu / 12.0, 1), "cached": 6.2, "free": 13.4,
                    "swapUsed": 0.4, "swapTotal": 8.0},
            "disks": [{"name": "SIMULATED NVME", "temp": 41.0, "read": round(g * 3, 1),
                       "write": round(cpu * 2, 1), "usedPct": 58.0, "capGB": 2000, "smart": None}],
            "net": [{"name": "eth0", "down": round(g / 9.0, 2), "up": round(cpu / 30.0, 2),
                     "speedMbit": 1000.0, "state": "up"}],
            "battery": None,
            "fans": [],
            "power": {"system": None, "cpu": round(18 + cpu * 0.9, 1), "gpu": None},
            "fps": None,
            "fpsSvc": False,
        }
        return gpu_mod.apply_selection(snap, gpus, choice)
