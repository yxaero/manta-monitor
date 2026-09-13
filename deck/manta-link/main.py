"""Manta Link — Decky backend.

Streams Steam Deck telemetry to Genki Manta controllers over USB HID,
per PC数据对接说明.md v0x01 + SYSMON_EXPAND_CN.md §3 (GPU temp at byte 9):

    [0]=0xF1 [1]=0x01 [2]=0x01 [3]=cpu% [4]=gpu% [5]=ram% [6]=vram%
    [7]=cpuTemp [8]=fps (0 = no data, 255 = >=255) [9]=gpuTemp [10..63]=0

Runs as root (Decky "root" flag): /dev/hidraw* and RAPL need it.
Single writer to the pads — never game-side code. Sensors: sysfs/procfs.
FPS: tail of MangoHud per-frame CSV logs in /tmp/manta-fps (tmpfs).
Missing data is None/0-per-protocol — never invented.
"""
import asyncio
import glob
import json
import math
import os
import time

import decky  # type: ignore

VIDPID = "00000079:0000198C"          # uppercase-hex form used in hidraw uevent HID_ID
SEND_HZ = 1.0
FPS_DIR = "/tmp/manta-fps"
USER_HOME = getattr(decky, "DECKY_USER_HOME", "/home/deck")
SETTINGS = os.path.join(getattr(decky, "DECKY_PLUGIN_SETTINGS_DIR", "/tmp"), "manta-link.json")

log = decky.logger


def read_file(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return None


def read_int(path):
    v = read_file(path)
    try:
        return int(v)
    except (TypeError, ValueError):
        return None


def clamp_byte(v):
    """Encode one SYSMON u8 field. 0 = no data, 255 = ">= 255".

    Rounds half-UP, per protocol/sysmon-v1.md. Python's built-in round() is
    banker's rounding (half-to-even), so round(42.5) == 42 while JavaScript's
    Math.round(42.5) == 43 - which meant the Deck and Windows encoders sent
    different bytes for the same sensor reading on every .5 boundary.
    Caught by protocol/test-vectors.json.
    """
    if v is None:
        return 0
    try:
        if v != v:                       # NaN
            return 0
        return max(0, min(255, int(math.floor(v + 0.5))))
    except (TypeError, ValueError):
        return 0


def encode_sysmon(s):
    """Encode one SYSMON page-0 frame from a Deck snapshot dict.

    Pure and module-level so deck/manta-link/test_protocol.py exercises the
    exact code the plugin ships, rather than a copy that can drift from it.
    Held to the same golden vectors as the Windows encoder in
    src/manta-link.js. Normative spec: protocol/sysmon-v1.md
    """
    return bytes([
        0xF1, 0x01, 0x01,
        clamp_byte(s.get("cpu")), clamp_byte(s.get("gpu")),
        clamp_byte(s.get("ram")), clamp_byte(s.get("vram")),
        clamp_byte(s.get("cpuTemp")), clamp_byte(s.get("fps")),
        clamp_byte(s.get("gpuTemp")),
    ] + [0] * 54)


# ── sensors (sysfs / procfs — all present on the Deck's Van Gogh APU) ────────

class Sensors:
    def __init__(self):
        self.prev_stat = None
        self.prev_energy = None          # (uj, ts) for RAPL power
        self.hw_cpu_temp = None          # resolved hwmon paths
        self.hw_gpu_temp = None
        self.hw_gpu_power = None
        self.drm = None
        self.rapl = None
        self.discover()

    def discover(self):
        for m in glob.glob("/sys/class/hwmon/hwmon*"):
            name = read_file(os.path.join(m, "name"))
            if name == "k10temp" and not self.hw_cpu_temp:
                self.hw_cpu_temp = os.path.join(m, "temp1_input")
            if name == "amdgpu":
                if os.path.exists(os.path.join(m, "temp1_input")):
                    self.hw_gpu_temp = os.path.join(m, "temp1_input")
                for p in ("power1_average", "power1_input"):
                    if os.path.exists(os.path.join(m, p)):
                        self.hw_gpu_power = os.path.join(m, p)
                        break
        for c in glob.glob("/sys/class/drm/card*/device"):
            if os.path.exists(os.path.join(c, "gpu_busy_percent")):
                self.drm = c
                break
        for r in glob.glob("/sys/class/powercap/*"):
            n = read_file(os.path.join(r, "name"))
            if n in ("package-0", "psys") and os.path.exists(os.path.join(r, "energy_uj")):
                self.rapl = os.path.join(r, "energy_uj")
                break
        log.info(f"sensors: cpu_temp={self.hw_cpu_temp} gpu_temp={self.hw_gpu_temp} "
                 f"gpu_power={self.hw_gpu_power} drm={self.drm} rapl={self.rapl}")

    def cpu_load(self):
        line = read_file("/proc/stat")
        if not line:
            return None
        parts = line.split("\n")[0].split()[1:8]
        vals = [int(x) for x in parts]
        total, idle = sum(vals), vals[3] + vals[4]
        if self.prev_stat:
            dt, di = total - self.prev_stat[0], idle - self.prev_stat[1]
            self.prev_stat = (total, idle)
            if dt > 0:
                return 100.0 * (dt - di) / dt
            return None
        self.prev_stat = (total, idle)
        return None

    def mem_pct(self):
        info = read_file("/proc/meminfo")
        if not info:
            return None
        kv = {}
        for ln in info.split("\n"):
            k, _, rest = ln.partition(":")
            kv[k] = rest.strip().split()[0] if rest.strip() else "0"
        try:
            total, avail = int(kv["MemTotal"]), int(kv["MemAvailable"])
            return 100.0 * (total - avail) / total
        except (KeyError, ValueError, ZeroDivisionError):
            return None

    def cpu_power(self):
        if not self.rapl:
            return None
        uj, now = read_int(self.rapl), time.monotonic()
        if uj is None:
            return None
        prev, self.prev_energy = self.prev_energy, (uj, now)
        if prev and now > prev[1] and uj >= prev[0]:
            return (uj - prev[0]) / 1e6 / (now - prev[1])
        return None

    def snapshot(self):
        s = {
            "cpu": self.cpu_load(),
            "ram": self.mem_pct(),
            "cpuTemp": None, "gpuTemp": None, "gpu": None,
            "vram": None, "cpuPower": self.cpu_power(), "gpuPower": None,
        }
        t = read_int(self.hw_cpu_temp) if self.hw_cpu_temp else None
        if t is not None:
            s["cpuTemp"] = t / 1000.0
        t = read_int(self.hw_gpu_temp) if self.hw_gpu_temp else None
        if t is not None:
            s["gpuTemp"] = t / 1000.0
        p = read_int(self.hw_gpu_power) if self.hw_gpu_power else None
        if p is not None:
            s["gpuPower"] = p / 1e6
        if self.drm:
            s["gpu"] = read_int(os.path.join(self.drm, "gpu_busy_percent"))
            used = read_int(os.path.join(self.drm, "mem_info_vram_used"))
            total = read_int(os.path.join(self.drm, "mem_info_vram_total"))
            if used is not None and total:
                s["vram"] = 100.0 * used / total
        return s


# ── FPS from MangoHud per-frame CSV logs ─────────────────────────────────────

class MangoTail:
    """Reads the newest CSV in FPS_DIR. Column layout is parsed from the
    header line (versions differ). Stale file (>3 s untouched) -> no data."""

    def __init__(self):
        self.path = None
        self.cols = None

    def newest(self):
        files = glob.glob(os.path.join(FPS_DIR, "*.csv"))
        return max(files, key=os.path.getmtime) if files else None

    def sample(self):
        path = self.newest()
        if not path:
            return None
        try:
            if time.time() - os.path.getmtime(path) > 3:
                return None
            with open(path, "rb") as f:
                f.seek(0, os.SEEK_END)
                size = f.tell()
                f.seek(max(0, size - 32768))
                tail = f.read().decode("utf-8", "replace").split("\n")
            if path != self.path:
                self.path, self.cols = path, None
                with open(path) as f:
                    for ln in f.read(4096).split("\n"):
                        low = ln.lower()
                        if "fps" in low and "frametime" in low:
                            self.cols = [c.strip().lower() for c in ln.split(",")]
                            break
            if not self.cols:
                return None
            ifps = self.cols.index("fps") if "fps" in self.cols else None
            ift = self.cols.index("frametime") if "frametime" in self.cols else None
            rows = []
            for ln in tail:
                p = ln.split(",")
                if len(p) < len(self.cols):
                    continue
                try:
                    rows.append((float(p[ifps]) if ifps is not None else None,
                                 float(p[ift]) if ift is not None else None))
                except ValueError:
                    continue
            if not rows:
                return None
            recent = rows[-120:]
            fps_vals = [r[0] for r in recent[-60:] if r[0] is not None and r[0] > 0]
            ft_vals = sorted(r[1] for r in recent if r[1] is not None and r[1] > 0)
            out = {}
            if fps_vals:
                out["fps"] = sum(fps_vals) / len(fps_vals)
            if ft_vals:
                # frametime is ms in current MangoHud; auto-detect µs just in case
                p99 = ft_vals[min(len(ft_vals) - 1, int(len(ft_vals) * 0.99))]
                scale = 1000.0 if ft_vals[len(ft_vals) // 2] < 500 else 1e6
                out["low1"] = scale / p99 if p99 > 0 else None
            return out or None
        except OSError:
            return None

    def setup_config(self):
        """Create MangoHud config for the deck user if absent; never clobber."""
        cfg_dir = os.path.join(USER_HOME, ".config", "MangoHud")
        cfg = os.path.join(cfg_dir, "MangoHud.conf")
        want = f"output_folder={FPS_DIR}\nautostart_log=1\nlog_interval=100\n"
        os.makedirs(FPS_DIR, exist_ok=True)
        os.chmod(FPS_DIR, 0o777)          # game runs as deck user, we run as root
        if not os.path.exists(cfg):
            os.makedirs(cfg_dir, exist_ok=True)
            with open(cfg, "w") as f:
                f.write("# created by Manta Link\n" + want)
            return "created"
        txt = read_file(cfg) or ""
        if "output_folder" in txt:
            return "exists (left untouched — check output_folder matches " + FPS_DIR + ")"
        with open(cfg, "a") as f:
            f.write("\n# added by Manta Link\n" + want)
        return "appended"


# ── Manta pads over hidraw (root) ────────────────────────────────────────────

class Pads:
    def __init__(self):
        self.fds = {}    # /dev/hidrawN -> fd

    def matching_nodes(self):
        nodes = []
        for h in glob.glob("/sys/class/hidraw/hidraw*"):
            uevent = (read_file(os.path.join(h, "device", "uevent")) or "").upper()
            if VIDPID not in uevent:
                continue
            # prefer the vendor-defined interface: descriptor starts 06 00 FF
            try:
                with open(os.path.join(h, "device", "report_descriptor"), "rb") as f:
                    head = f.read(3)
                if head != b"\x06\x00\xff":
                    continue
            except OSError:
                pass  # descriptor unreadable — still try it
            nodes.append("/dev/" + os.path.basename(h))
        return nodes

    def send(self, buf):
        nodes = self.matching_nodes()
        for dev in list(self.fds):
            if dev not in nodes:
                try:
                    os.close(self.fds.pop(dev))
                except OSError:
                    pass
        for dev in nodes:
            if dev not in self.fds:
                try:
                    self.fds[dev] = os.open(dev, os.O_WRONLY)
                except OSError as e:
                    log.warning(f"open {dev}: {e}")
                    continue
            try:
                os.write(self.fds[dev], buf)
            except OSError:
                try:
                    os.close(self.fds.pop(dev))
                except OSError:
                    pass
        return len(self.fds)

    def close(self):
        for fd in self.fds.values():
            try:
                os.close(fd)
            except OSError:
                pass
        self.fds = {}


# ── plugin ───────────────────────────────────────────────────────────────────

class Plugin:
    async def _main(self):
        self.sensors = Sensors()
        self.mango = MangoTail()
        self.pads = Pads()
        self.sending = False
        self.latest = {}
        self.pad_count = 0
        try:
            with open(SETTINGS) as f:
                self.sending = bool(json.load(f).get("send", False))
        except (OSError, ValueError):
            pass
        self.task = asyncio.create_task(self.loop())
        log.info(f"manta-link up, send={self.sending}")

    async def loop(self):
        while True:
            try:
                s = self.sensors.snapshot()
                fps = self.mango.sample()
                s["fps"] = fps.get("fps") if fps else None
                s["low1"] = fps.get("low1") if fps else None
                self.latest = s
                if self.sending:
                    buf = encode_sysmon(s)
                    self.pad_count = self.pads.send(buf)
                else:
                    self.pad_count = len(self.pads.matching_nodes())
            except Exception as e:
                log.exception(f"loop: {e}")
            await asyncio.sleep(1.0 / SEND_HZ)

    # ── frontend API ──
    async def get_status(self):
        return {
            "sending": self.sending,
            "pads": self.pad_count,
            "telemetry": self.latest,
        }

    async def set_send(self, enabled: bool):
        self.sending = bool(enabled)
        if not self.sending:
            self.pads.close()
        try:
            os.makedirs(os.path.dirname(SETTINGS), exist_ok=True)
            with open(SETTINGS, "w") as f:
                json.dump({"send": self.sending}, f)
        except OSError:
            pass
        return self.sending

    async def setup_mangohud(self):
        return self.mango.setup_config()

    async def _unload(self):
        self.task.cancel()
        self.pads.close()
        log.info("manta-link unloaded")
