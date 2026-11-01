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
import re
import struct
import time

import decky  # type: ignore

# Factory VID/PIDs (protocol/manta-devices.json), in the uppercase-hex form used
# in the hidraw uevent HID_ID: controller XInput/DInput, dongle XInput/DInput.
VIDPIDS = (
    "00001A34:00000833",
    "00001A34:00000834",
    "00001A34:00000835",
    "00001A34:00000836",
)
SEND_HZ = 1.0
SYS = "/sys"                     # test_protocol.py points this at a fake tree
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


def drm_cards():
    """Device directories of /sys/class/drm/cardN, in numeric N order.

    protocol/gpus.md's "first GPU on the system". The directory also holds
    connectors (card0-DP-1) and render nodes, and a plain sorted() puts card10
    before card2.
    """
    base = os.path.join(SYS, "class", "drm")
    try:
        names = os.listdir(base)
    except OSError:
        return []
    nums = sorted(int(n[4:]) for n in names if re.fullmatch(r"card\d+", n))
    return [os.path.join(base, "card%d" % n, "device") for n in nums]


# ── sensors (sysfs / procfs — all present on the Deck's Van Gogh APU) ────────

class Sensors:
    def __init__(self):
        self.prev_stat = None
        self.prev_energy = None          # (uj, ts) for RAPL power
        self.hw_cpu_temp = None          # resolved hwmon paths
        self.cpu_temp_src = None         # which hwmon it came from
        self.hw_gpu_temp = None
        self.hw_gpu_power = None
        self.hw_fan = None
        self.drm = None
        self.gpu_metrics_path = None
        self.rapl = None
        self.rapl_fd = None              # held open — see discover()
        self._last_gm = None             # last good metrics table read
        self.discover()

    def discover(self):
        # Measured on SteamOS 6.18.42-valve2: there is NO k10temp on the Deck.
        # The plan assumed k10temp/temp1_input for CPU temperature and it simply
        # does not exist, which would have left cpuTemp at "—" forever. Van Gogh
        # is a single package, so the amdgpu "edge" sensor is the honest die
        # temperature for both halves; acpitz is the last resort. k10temp is
        # still preferred first so this keeps working on a non-Deck AMD host.
        cands = {}
        for m in glob.glob(os.path.join(SYS, "class", "hwmon", "hwmon*")):
            name = read_file(os.path.join(m, "name"))
            if not name:
                continue
            if name in ("k10temp", "acpitz") and os.path.exists(os.path.join(m, "temp1_input")):
                cands.setdefault(name, os.path.join(m, "temp1_input"))
            # The fan the plan called one of the two sensors a handheld
            # obviously wants. It exists; nothing was reading it.
            if name == "steamdeck_hwmon" and os.path.exists(os.path.join(m, "fan1_input")):
                self.hw_fan = os.path.join(m, "fan1_input")

        # Every GPU field comes from ONE card: the first DRM card, in numeric
        # order, that amdgpu drives - and that card's own hwmon. Load and VRAM
        # used to come from the first card with a metrics table while
        # temperature and power came from whichever amdgpu hwmon enumerated
        # LAST, so on a PC with two AMD GPUs the pad could show one card's load
        # beside the other card's temperature. The Deck has one APU, where
        # both rules land on the same card and nothing changes.
        #
        # Card numbering is not stable and is not always 0: a Steam machine with
        # a discrete card, or simply a different probe order, puts amdgpu on
        # card1. The metrics table was hardcoded to card0 once, so on any such
        # host it silently fell back to the spiky gpu_busy_percent path the
        # table exists to replace.
        for c in drm_cards():
            gm = os.path.join(c, "gpu_metrics")
            if os.path.exists(gm) or os.path.exists(os.path.join(c, "gpu_busy_percent")):
                self.drm = c
                self.gpu_metrics_path = gm if os.path.exists(gm) else None
                break
        card_hwmons = sorted(glob.glob(os.path.join(self.drm, "hwmon", "hwmon*"))) if self.drm else []
        for m in card_hwmons:
            if read_file(os.path.join(m, "name")) != "amdgpu":
                continue
            if os.path.exists(os.path.join(m, "temp1_input")):
                self.hw_gpu_temp = os.path.join(m, "temp1_input")
                # an APU's edge sensor doubles as the CPU fallback below
                cands.setdefault("amdgpu", self.hw_gpu_temp)
            for p in ("power1_average", "power1_input"):
                if os.path.exists(os.path.join(m, p)):
                    self.hw_gpu_power = os.path.join(m, p)
                    break
            break

        for src in ("k10temp", "amdgpu", "acpitz"):
            if src in cands:
                self.hw_cpu_temp, self.cpu_temp_src = cands[src], src
                break
        for r in glob.glob(os.path.join(SYS, "class", "powercap", "*")):
            n = read_file(os.path.join(r, "name"))
            if n in ("package-0", "psys") and os.path.exists(os.path.join(r, "energy_uj")):
                self.rapl = os.path.join(r, "energy_uj")
                break
        # energy_uj is -r-------- (root only) on this kernel — confirmed by the
        # probe. Open the descriptor once, now, while we still have privilege;
        # re-opening by path each tick would break the moment the backend drops
        # to a lower-privileged context.
        if self.rapl:
            try:
                self.rapl_fd = os.open(self.rapl, os.O_RDONLY)
            except OSError as e:
                log.warning(f"rapl open failed ({e}) - cpuPower will be unavailable")
                self.rapl_fd = None

        log.info(f"sensors: cpu_temp={self.hw_cpu_temp} (src={self.cpu_temp_src}) "
                 f"gpu_temp={self.hw_gpu_temp} gpu_power={self.hw_gpu_power} "
                 f"fan={self.hw_fan} drm={self.drm} metrics={self.gpu_metrics_path} rapl={self.rapl} "
                 f"rapl_fd={'open' if self.rapl_fd is not None else 'none'}")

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
        if self.rapl_fd is None:
            return None
        try:
            # pread from the retained fd rather than open() by path
            uj = int(os.pread(self.rapl_fd, 32, 0).split(b"\n")[0])
        except (OSError, ValueError):
            return None
        now = time.monotonic()
        prev, self.prev_energy = self.prev_energy, (uj, now)
        if prev and now > prev[1] and uj >= prev[0]:
            return (uj - prev[0]) / 1e6 / (now - prev[1])
        return None

    def snapshot(self):
        # ORDER MATTERS. The metrics table must be read before any other amdgpu
        # sysfs node. Measured on Van Gogh, 8 reads a second apart:
        #   gpu_metrics alone ............ 39,36,36,37,37,30,45,42   0 zeros
        #   gpu_busy_percent/hwmon first . 35, 0, 0, 0,32, 0,99,31   4 zeros + a bogus 99
        #   gpu_metrics first ............ 38,35,30,28,23,34,47,37   0 zeros
        # Touching gpu_busy_percent or the amdgpu hwmon nodes disturbs the SMU
        # table sampling, so the panel showed 0% and 100% at random even though
        # the table itself is stable. Read it first, and when it works do not
        # read the redundant nodes at all — it supplies temp, power and load.
        gm = gpu_metrics(self.gpu_metrics_path)
        if gm:
            self._last_gm = gm
        else:
            gm = self._last_gm

        s = {
            "cpu": self.cpu_load(),
            "ram": self.mem_pct(),
            "cpuTemp": None, "gpuTemp": None, "gpu": None,
            "vram": None, "cpuPower": self.cpu_power(), "gpuPower": None,
            "fanRpm": None, "socketPower": None,
        }

        if gm:
            for k in ("gpu", "gpuPower", "cpuPower", "gpuTemp", "cpuTemp"):
                if gm.get(k) is not None:
                    s[k] = gm[k]
            s["socketPower"] = gm.get("socketPower")
        else:
            # No metrics table (older kernel, or a discrete card): fall back to
            # the per-node sysfs values, spiky as gpu_busy_percent is.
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

        # Fan is a different hwmon (steamdeck_hwmon) and does not disturb amdgpu.
        if self.hw_fan:
            s["fanRpm"] = read_int(self.hw_fan)
        if self.drm:
            used = read_int(os.path.join(self.drm, "mem_info_vram_used"))
            total = read_int(os.path.join(self.drm, "mem_info_vram_total"))
            if used is not None and total:
                s["vram"] = 100.0 * used / total
        return s


# ── AMD GPU metrics table ────────────────────────────────────────────────────
# Measured against SteamOS's own overlay on Van Gogh, and the sysfs sources the
# plugin used before were all wrong for an APU:
#
#   gpu_busy_percent  is an instantaneous GRBM sample. Ten reads 200 ms apart:
#                     49 0 0 100 0 0 99 0 0 73. Polled once a second it is a
#                     coin flip — it reported 99% while the overlay said 29%.
#   power1_average    is labelled slowPPT: the whole-APU package budget, not the
#                     GPU. It read 7.1 W while real GPU draw was 1.0 W.
#   RAPL package-0    is likewise the whole socket, so cpuPower read ~6 W
#                     against the overlay's 1.5 W.
#
# The metrics table carries pre-averaged, correctly-attributed values and is
# what MangoHud itself uses on APUs. Offsets verified by dumping the struct and
# matching fields against the overlay, not by trusting the header layout.
# Format revision 2 is the APU table (v2_1..v2_4 share this prefix).

_U16_INVALID = 0xFFFF


def gpu_metrics(path):
    """Averaged GPU/CPU figures from the amdgpu metrics table, or None."""
    if not path:
        return None
    try:
        with open(path, "rb") as f:
            d = f.read()
        if len(d) < 48:
            return None
        _size, fmt_rev, _content = struct.unpack_from("<HBB", d, 0)
        if fmt_rev != 2:                      # not the APU layout
            return None
        t_gfx, t_soc = struct.unpack_from("<HH", d, 4)
        gfx_act = struct.unpack_from("<H", d, 28)[0]
        sock_w, cpu_w, _soc_w, gfx_w = struct.unpack_from("<HHHH", d, 40)
        # The SMU sometimes hands back a table that has not been populated:
        # every field reads 0, including average_socket_power, which cannot be
        # zero on a running APU. Observed roughly one read in three at 1 Hz, and
        # it made the panel flick between a correct 34% and a bogus 0%. Treat a
        # zero socket power as "no sample yet" so the caller reuses the last
        # good one rather than publishing a zero.
        if sock_w == 0 or sock_w == _U16_INVALID:
            return None
        ok = lambda v: v != _U16_INVALID
        return {
            "gpuTemp": t_gfx / 100.0 if ok(t_gfx) else None,
            "cpuTemp": t_soc / 100.0 if ok(t_soc) else None,
            "gpu": float(gfx_act) if ok(gfx_act) and gfx_act <= 100 else None,
            "gpuPower": gfx_w / 1000.0 if ok(gfx_w) else None,
            "cpuPower": cpu_w / 1000.0 if ok(cpu_w) else None,
            "socketPower": sock_w / 1000.0 if ok(sock_w) else None,
        }
    except (OSError, struct.error, ValueError):
        return None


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

    def prune(self, keep=3, max_age=3600):
        """Delete stale MangoHud logs.

        FPS_DIR is under /tmp, which on SteamOS is tmpfs — these files are held
        in RAM. MangoHud writes a fresh CSV per game launch at log_interval=100
        (~36k lines an hour) and nothing ever removed them, so a handheld with
        16 GB of shared memory slowly gave it away to dead logs between reboots.
        Only the newest few are ever read.
        """
        try:
            files = glob.glob(os.path.join(FPS_DIR, "*.csv"))
        except OSError:
            return
        now = time.time()
        for f in sorted(files, key=os.path.getmtime, reverse=True)[keep:]:
            try:
                if now - os.path.getmtime(f) > max_age:
                    os.unlink(f)
            except OSError:
                pass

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
            if path != self.path or not self.cols:
                # Only latch self.path once the header actually parsed. The old
                # code set it first, so if the header was not yet flushed — the
                # normal case for the first moment of a fresh log — cols stayed
                # None and `path != self.path` was false ever after. FPS then
                # stayed dead for the lifetime of that file, with no error.
                cols = None
                with open(path) as f:
                    for ln in f.read(4096).split("\n"):
                        low = ln.lower()
                        if "fps" in low and "frametime" in low:
                            cols = [c.strip().lower() for c in ln.split(",")]
                            break
                if not cols:
                    return None            # retry on the next tick
                self.path, self.cols = path, cols
            ifps = self.cols.index("fps") if "fps" in self.cols else None
            ift = self.cols.index("frametime") if "frametime" in self.cols else None
            rows = []
            # Only the last 120 samples are used below; at log_interval=100ms a
            # 32 KB tail is a few thousand lines, so parsing all of them every
            # second was ~95% wasted float() calls.
            for ln in tail[-150:]:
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
        self._scan_key = None     # set of hidraw dirs the cache was built from
        self._scan_hit = []

    def matching_nodes(self):
        # This runs every tick, sending or not. Re-reading uevent and
        # report_descriptor for every hidraw node once a second is pure waste:
        # the answer only changes when a device is plugged or unplugged, and
        # that is visible far more cheaply as a change in the directory listing.
        key = tuple(sorted(glob.glob(os.path.join(SYS, "class", "hidraw", "hidraw*"))))
        if key == self._scan_key:
            return list(self._scan_hit)
        hits = self._scan(key)
        self._scan_key, self._scan_hit = key, hits
        return list(hits)

    def _scan(self, key):
        nodes = []
        for h in key:
            uevent = (read_file(os.path.join(h, "device", "uevent")) or "").upper()
            if not any(v in uevent for v in VIDPIDS):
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
        self.last_prune = 0.0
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
                if time.monotonic() - self.last_prune > 600:
                    self.last_prune = time.monotonic()
                    self.mango.prune()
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
