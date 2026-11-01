"""Linux sensors from procfs/sysfs, no root.

Produces the snapshot the Windows host (HardwareMonitor.Snapshot) and the Mac
host (Sensors.swift) produce, in the same units: % for load, degC, W, GHz,
GB for memory and VRAM, MB/s for disk and network. A reading the machine does
not offer is None - never a plausible-looking 0, which the panel would draw as
a real value.

Budget: this runs at 1 Hz on a 4-core Bay Trail Celeron. Per tick it reads a
few dozen small sysfs files; anything that needs a directory walk (disks,
mounts, hwmon chips, GPUs) is resolved at discovery and refreshed on a slow
cadence instead.
"""
import glob
import os
import re
import shutil
import socket
import time

from . import gpus as gpu_mod

GIB = 1024 ** 3
MIB = 1024 ** 2

_read = gpu_mod._read
_int = gpu_mod._int
_numeric_key = gpu_mod._numeric_key
r1, r2 = gpu_mod.r1, gpu_mod.r2


def r4(v):
    return None if v is None else round(v, 4)


def clean_cpu_name(s):
    """'Intel(R) Celeron(R) CPU  J1900  @ 1.99GHz' -> 'Intel Celeron J1900'.

    /proc/cpuinfo carries trademark marks, a nominal clock and filler words the
    Windows host never shows (LibreHardwareMonitor strips the same), and the
    panel prints the name in a section header with no room to spare.
    """
    if not s:
        return None
    s = re.sub(r"\((?:R|TM|tm|r)\)", "", s)
    s = re.sub(r"\s+@\s*[\d.]+\s*[GM]Hz", "", s)
    s = re.sub(r"\b\d+-Core Processor\b", "", s)
    s = re.sub(r"\s+with Radeon .*$", "", s)
    s = re.sub(r"\b(?:CPU|Processor)\b", "", s)
    return " ".join(s.split()) or None


def _cpu_list(text):
    """'0-3,8,10-11' -> {0,1,2,3,8,10,11}."""
    out = set()
    for part in (text or "").split(","):
        a, _, b = part.strip().partition("-")
        if a.isdigit():
            out.update(range(int(a), int(b) + 1) if b.isdigit() else [int(a)])
    return out


class Sensors:
    DISK_RESCAN_S = 10.0
    USAGE_RESCAN_S = 5.0

    def __init__(self, sys_root="/sys", proc_root="/proc", gpu_reader=None,
                 clock=time.monotonic, disk_usage=shutil.disk_usage):
        self.sys = sys_root
        self.proc = proc_root
        self.clock = clock
        self.disk_usage = disk_usage
        self.gpus = gpu_reader or gpu_mod.GpuReader(sys_root, proc_root)
        self.hostname = socket.gethostname()
        self.cpu_name = self._cpu_name()
        self.thread_count = os.cpu_count() or 0
        self.mem_line = None

        self._prev_cpu = None
        self._prev_rapl = None
        self._rapl_denied = False
        self._prev_disk = {}
        self._prev_net = {}
        self._disks = []
        self._disk_scan = None
        self._usage = {}
        self._usage_scan = None
        self._fans_seen = set()

        self._cpu_temp, self._cpu_temp_mode = self._find_cpu_temp()
        self._rapl = self._find_rapl()
        self._freq_files, self._p_cores, self._e_cores = self._find_cpufreq()
        self._fans = self._find_fans()

    # ── discovery ────────────────────────────────────────────────────────────
    def _cpu_name(self):
        info = _read(os.path.join(self.proc, "cpuinfo")) or ""
        for key in ("model name", "Model", "Hardware", "cpu model"):
            m = re.search(r"^%s\s*:\s*(.+)$" % re.escape(key), info, re.M)
            if m:
                return clean_cpu_name(m.group(1))
        return None

    def _hwmons(self):
        """[(name, dir)] in hwmon numeric order."""
        dirs = glob.glob(os.path.join(self.sys, "class", "hwmon", "hwmon*"))
        return [(_read(os.path.join(d, "name")), d) for d in sorted(dirs, key=_numeric_key)]

    def _find_cpu_temp(self):
        """CPU temperature source, mirroring Windows' preference for the
        package sensor and falling back to the core average.

        Not acpitz: that is a motherboard zone on most desktops and reads a
        constant 27.8 C on many, which is worse than a dash.
        """
        hw = self._hwmons()

        def labelled(d):
            out = {}
            for f in sorted(glob.glob(os.path.join(d, "temp*_input"))):
                stem = os.path.basename(f)[:-len("_input")]
                out[_read(os.path.join(d, stem + "_label")) or stem] = f
            return out

        core = [labelled(d) for n, d in hw if n == "coretemp"]
        pkgs = [f for t in core for k, f in t.items() if k.startswith("Package id")]
        if pkgs:
            return pkgs, "max"
        cores = [f for t in core for k, f in t.items() if k.startswith("Core ")]
        if cores:
            return cores, "avg"          # Bay Trail and other Atoms: no package sensor
        for name, prefer in (("k10temp", ("Tdie", "Tctl", "temp1")),
                             ("zenpower", ("Tdie", "Tctl", "temp1")),
                             ("cpu_thermal", ("temp1",)), ("soc_thermal", ("temp1",)),
                             ("cpu-thermal", ("temp1",))):
            for n, d in hw:
                if n == name:
                    t = labelled(d)
                    for k in prefer:
                        if k in t:
                            return [t[k]], "max"
        return [], None

    def _find_rapl(self):
        out = []
        for d in sorted(glob.glob(os.path.join(self.sys, "class", "powercap", "*"))):
            if re.fullmatch(r"package-\d+", _read(os.path.join(d, "name")) or "") and \
                    os.path.exists(os.path.join(d, "energy_uj")):
                out.append((os.path.join(d, "energy_uj"),
                            _int(os.path.join(d, "max_energy_range_uj"))))
        return out

    def _find_cpufreq(self):
        base = os.path.join(self.sys, "devices", "system", "cpu")
        files = {}
        for d in glob.glob(os.path.join(base, "cpu[0-9]*")):
            f = os.path.join(d, "cpufreq", "scaling_cur_freq")
            if os.path.exists(f):
                files[_numeric_key(d)] = f
        # Intel hybrid parts (Alder Lake on) list their P and E cores here,
        # which lets the panel draw the two clock rows the Mac host fills.
        p = _cpu_list(_read(os.path.join(self.sys, "devices", "cpu_core", "cpus")))
        e = _cpu_list(_read(os.path.join(self.sys, "devices", "cpu_atom", "cpus")))
        return files, p, e

    def _find_fans(self):
        # GPU fans belong to the GPU's own hwmon and are not system cooling.
        skip = {"amdgpu", "radeon", "nouveau", "i915", "xe"}
        out = []
        for name, d in self._hwmons():
            if name in skip:
                continue
            for f in sorted(glob.glob(os.path.join(d, "fan*_input")), key=lambda p: _numeric_key(p[:-6])):
                stem = os.path.basename(f)[:-len("_input")]
                label = _read(os.path.join(d, stem + "_label")) or "FAN %s" % stem[3:]
                out.append((f, label))
        return out

    # ── CPU ──────────────────────────────────────────────────────────────────
    def _cpu_load(self):
        cur = {}
        for line in (_read(os.path.join(self.proc, "stat")) or "").splitlines():
            if not line.startswith("cpu"):
                break
            f = line.split()
            try:
                v = [int(x) for x in f[1:9]]      # user..steal; guest is inside user
            except ValueError:
                continue
            total = sum(v)
            cur[f[0]] = (total - v[3] - v[4], total)          # busy = minus idle, iowait
        prev, self._prev_cpu = self._prev_cpu, cur
        if not prev:
            return None, []

        def pct(k):
            if k not in prev or k not in cur:
                return None
            db, dt = cur[k][0] - prev[k][0], cur[k][1] - prev[k][1]
            return db / dt * 100 if dt > 0 else None

        threads = []
        for k in sorted((k for k in cur if k != "cpu"), key=lambda k: int(k[3:])):
            p = pct(k)
            threads.append(int(round(p)) if p is not None else 0)
        return pct("cpu"), threads

    def _cpu_temp_c(self):
        vals = [v / 1000.0 for v in (_int(f) for f in self._cpu_temp) if v is not None]
        if not vals:
            return None
        return max(vals) if self._cpu_temp_mode == "max" else sum(vals) / len(vals)

    def _cpu_power(self, now):
        # RAPL is root-only on every current distro (CVE-2020-8694), so this is
        # usually None. Stop trying after the first refusal rather than
        # raising and catching once a second for the life of the app.
        if not self._rapl or self._rapl_denied:
            return None
        total = 0
        for path, _ in self._rapl:
            try:
                with open(path) as f:
                    total += int(f.read())
            except PermissionError:
                self._rapl_denied = True
                return None
            except (OSError, ValueError):
                return None
        prev, self._prev_rapl = self._prev_rapl, (total, now)
        if not prev or now <= prev[1]:
            return None
        delta = total - prev[0]
        if delta < 0:                     # counter wrapped
            rng = sum(m or 0 for _, m in self._rapl)
            if not rng:
                return None
            delta += rng
        return delta / 1e6 / (now - prev[1])

    def _cpu_clocks(self):
        khz = {i: _int(f) for i, f in self._freq_files.items()}
        khz = {i: v for i, v in khz.items() if v}

        def avg(ids):
            vals = [khz[i] for i in ids if i in khz]
            return sum(vals) / len(vals) / 1e6 if vals else None

        if not khz:
            # No cpufreq (many VMs): the kernel's own per-core figure.
            mhz = [float(m) for m in re.findall(r"^cpu MHz\s*:\s*([\d.]+)",
                                                _read(os.path.join(self.proc, "cpuinfo")) or "", re.M)]
            return (sum(mhz) / len(mhz) / 1000 if mhz else None), None, None
        if self._p_cores and self._e_cores:
            return avg(khz), avg(self._p_cores), avg(self._e_cores)
        return avg(khz), None, None

    # ── memory ───────────────────────────────────────────────────────────────
    def _memory(self):
        kv = {}
        for line in (_read(os.path.join(self.proc, "meminfo")) or "").splitlines():
            k, _, rest = line.partition(":")
            parts = rest.split()
            if parts and parts[0].isdigit():
                kv[k] = int(parts[0]) * 1024
        total = kv.get("MemTotal")
        if not total:
            return {"total": None, "used": None, "cached": None, "free": None,
                    "swapUsed": None, "swapTotal": None}
        avail = kv.get("MemAvailable", kv.get("MemFree", 0))
        used = total - avail
        # Page cache the kernel can drop. Shmem is counted inside Cached but is
        # not reclaimable and is already in `used`; counting it twice drew the
        # cache bar past the end of the meter.
        cached = kv.get("Buffers", 0) + kv.get("Cached", 0) + kv.get("SReclaimable", 0) - kv.get("Shmem", 0)
        cached = max(0, min(cached, total - used))
        if self.mem_line is None:
            self.mem_line = "%d GB" % round(total / GIB)
        swap_t = kv.get("SwapTotal")
        return gpu_mod.Rounded({
            "total": r1(total / GIB), "used": r1(used / GIB), "cached": r1(cached / GIB),
            "free": r1(avail / GIB),
            "swapUsed": r1((swap_t - kv.get("SwapFree", 0)) / GIB) if swap_t is not None else None,
            "swapTotal": r1(swap_t / GIB) if swap_t is not None else None,
        }, {"used": used / GIB, "total": total / GIB})      # the pad's RAM %, unrounded

    # ── storage ──────────────────────────────────────────────────────────────
    SKIP_BLOCK = re.compile(r"(loop|ram|zram|dm-|md|sr|fd|nbd|mtdblock|zd|bcache)\d*|mmcblk\d+(boot|rpmb)\d*")

    def _scan_disks(self):
        """Physical drives: internal first, then largest, at most four.

        Same order as the Mac host and for the same reason: an external drive
        listed first would take the row that is labelled with the boot drive.
        """
        base = os.path.join(self.sys, "block")
        found = []
        try:
            names = os.listdir(base)
        except OSError:
            names = []
        for name in names:
            d = os.path.join(base, name)
            # Virtual block devices (loop, dm, md, zram) have no device link.
            if self.SKIP_BLOCK.fullmatch(name) or not os.path.exists(os.path.join(d, "device")):
                continue
            sectors = _int(os.path.join(d, "size")) or 0
            gb = sectors * 512 / GIB
            if gb < 1:
                continue
            model = (_read(os.path.join(d, "device", "model")) or
                     _read(os.path.join(d, "device", "name")) or name)
            external = (_read(os.path.join(d, "removable")) == "1" or
                        "/usb" in os.path.realpath(d))
            temp = (glob.glob(os.path.join(d, "device", "hwmon*", "temp1_input")) +
                    glob.glob(os.path.join(d, "device", "hwmon", "hwmon*", "temp1_input")))
            found.append({"dev": name, "name": " ".join(model.split()), "gb": gb,
                          "internal": not external, "temp": temp[0] if temp else None})
        found.sort(key=lambda x: (not x["internal"], -x["gb"]))
        return found[:4]

    def _disk_of(self, block, depth=0):
        """Whole-disk names behind a block device: sda2 -> sda, dm-0 -> its slaves."""
        d = os.path.join(self.sys, "class", "block", block)
        if os.path.exists(os.path.join(d, "partition")):
            # A partition's sysfs entry sits inside its disk's. If that link
            # cannot be followed, the kernel's naming still can: sda2,
            # nvme0n1p2, mmcblk0p1.
            parent = os.path.basename(os.path.dirname(os.path.realpath(d)))
            if not os.path.isdir(os.path.join(self.sys, "block", parent)):
                m = re.fullmatch(r"(.*\d)p\d+|(.*\D)\d+", block)
                parent = (m.group(1) or m.group(2)) if m else block
            return {parent}
        slaves = glob.glob(os.path.join(d, "slaves", "*"))
        if slaves and depth < 4:
            out = set()
            for s in slaves:
                out |= self._disk_of(os.path.basename(s), depth + 1)
            return out
        return {block}

    def _used_pct(self):
        """{disk: used %} over every local filesystem mounted from that disk.

        Only /dev-backed mounts: a network mount is not on any of these drives,
        and statting one that has gone away can hang the poll.
        """
        totals, seen = {}, set()
        for line in (_read(os.path.join(self.proc, "self", "mounts")) or "").splitlines():
            f = line.split()
            if len(f) < 2 or not f[0].startswith("/dev/") or f[0] in seen:
                continue
            seen.add(f[0])
            mount = f[1].replace("\\040", " ")
            block = os.path.basename(os.path.realpath(f[0]))
            try:
                u = self.disk_usage(mount)
            except OSError:
                continue
            for disk in self._disk_of(block):
                t = totals.setdefault(disk, [0, 0])
                t[0] += u.used
                t[1] += u.total
        return {k: v[0] / v[1] * 100 for k, v in totals.items() if v[1] > 0}

    def _disk_rows(self, now):
        if self._disk_scan is None or now - self._disk_scan >= self.DISK_RESCAN_S:
            self._disks, self._disk_scan = self._scan_disks(), now
        if self._usage_scan is None or now - self._usage_scan >= self.USAGE_RESCAN_S:
            self._usage, self._usage_scan = self._used_pct(), now
        rows, prev = [], {}
        for d in self._disks:
            st = (_read(os.path.join(self.sys, "block", d["dev"], "stat")) or "").split()
            rd = wr = None
            if len(st) >= 7:
                cur = (int(st[2]) * 512, int(st[6]) * 512)          # sectors are always 512 here
                p = self._prev_disk.get(d["dev"])
                if p and now > p[2]:
                    rd = max(0, cur[0] - p[0]) / (now - p[2]) / MIB
                    wr = max(0, cur[1] - p[1]) / (now - p[2]) / MIB
                prev[d["dev"]] = (cur[0], cur[1], now)
            t = _int(d["temp"]) if d["temp"] else None
            rows.append({
                "name": d["name"].upper(),
                "temp": r1(t / 1000.0) if t is not None else None,
                "read": r1(rd), "write": r1(wr),
                "usedPct": r1(self._usage.get(d["dev"])),
                "capGB": int(round(d["gb"])),
                "smart": None,
            })
        self._prev_disk = prev          # a drive that went away drops its baseline
        return rows

    # ── network ──────────────────────────────────────────────────────────────
    def _network(self, now):
        """Physical interfaces that are up, busiest-ever first.

        Ordered by lifetime bytes rather than this second's rate: the panel
        rebuilds its network section whenever the order changes, and a rate
        sort flips it every time two links trade places.
        """
        base = os.path.join(self.sys, "class", "net")
        rows, prev = [], {}
        try:
            names = os.listdir(base)
        except OSError:
            names = []
        for name in names:
            d = os.path.join(base, name)
            # No device link = virtual: lo, bridges, veth, tun, wg, tailscale.
            if not os.path.exists(os.path.join(d, "device")):
                continue
            if _read(os.path.join(d, "operstate")) != "up":
                continue
            rx = _int(os.path.join(d, "statistics", "rx_bytes"))
            tx = _int(os.path.join(d, "statistics", "tx_bytes"))
            if rx is None or tx is None:
                continue
            down = up = 0.0
            p = self._prev_net.get(name)
            if p and now - p[2] > 0.05:
                # 64-bit counters, but a driver reset can still make them go
                # backwards: read that as zero, not as a negative rate.
                down = max(0, rx - p[0]) / (now - p[2]) / MIB
                up = max(0, tx - p[1]) / (now - p[2]) / MIB
            prev[name] = (rx, tx, now)
            speed = _int(os.path.join(d, "speed"))
            rows.append(((rx + tx), {"name": name, "down": r4(down), "up": r4(up),
                                     "speedMbit": float(speed) if speed and speed > 0 else None,
                                     "state": "up"}))
        self._prev_net = prev
        rows.sort(key=lambda r: -r[0])
        return [r[1] for r in rows]

    # ── battery, fans ────────────────────────────────────────────────────────
    def _battery(self):
        base = os.path.join(self.sys, "class", "power_supply")
        bat, external = None, False
        for d in sorted(glob.glob(os.path.join(base, "*"))):
            kind = _read(os.path.join(d, "type"))
            if kind == "Battery" and bat is None and _read(os.path.join(d, "scope")) != "Device":
                bat = d                   # scope=Device is a mouse or a headset
            elif kind in ("Mains", "USB", "USB_C", "USB_PD") and _read(os.path.join(d, "online")) == "1":
                external = True
        if bat is None:
            return None
        g = lambda k: _int(os.path.join(bat, k))
        pct = g("capacity")
        status = _read(os.path.join(bat, "status")) or ""
        full, design, now_e = g("energy_full"), g("energy_full_design"), g("energy_now")
        if full is None:
            full, design, now_e = g("charge_full"), g("charge_full_design"), g("charge_now")
        power = g("power_now")
        watts = power / 1e6 if power is not None else None
        if watts is None and g("current_now") is not None and g("voltage_now") is not None:
            watts = g("current_now") * g("voltage_now") / 1e12
        minutes = None
        if status == "Discharging":
            # energy (uWh) over power (uW), or charge (uAh) over current (uA)
            rate = power if g("energy_now") is not None else g("current_now")
            if now_e and rate:
                minutes = round(now_e / rate * 60)
        temp = g("temp")
        cycles = g("cycle_count")
        return {
            "pct": float(pct) if pct is not None else None,
            "health": r1(full / design * 100) if full and design else None,
            # 0 is what firmware without a counter reports, not a new pack
            "cycles": cycles if cycles else None,
            "temp": r1(temp / 10.0) if temp is not None else None,
            "power": r1(abs(watts)) if watts is not None else None,
            "charging": status == "Charging",
            "external": external or status in ("Charging", "Full", "Not charging"),
            "minutes": minutes,
        }

    def _fan_rows(self):
        rows = []
        for f, label in self._fans:
            rpm = _int(f)
            # A header with nothing plugged in reads 0 forever; list a fan
            # once it has ever spun, so a fan in zero-RPM mode keeps its row.
            if rpm:
                self._fans_seen.add(f)
            if f in self._fans_seen:
                rows.append({"name": label.upper(), "rpm": float(rpm) if rpm is not None else None})
        return rows

    # ── snapshot ─────────────────────────────────────────────────────────────
    def _uptime(self):
        v = (_read(os.path.join(self.proc, "uptime")) or "").split()
        try:
            return float(v[0])
        except (IndexError, ValueError):
            return None

    def snapshot(self, choice=None, watch=gpu_mod.WATCH_ALL):
        """choice: the mantaGpu setting. watch: who needs GPU readings this
        poll (gpus.WATCH_*), which lets an unwatched laptop dGPU power down."""
        now = self.clock()
        load, threads = self._cpu_load()
        temp = self._cpu_temp_c()
        clock, p_clock, e_clock = self._cpu_clocks()
        cpu_power = self._cpu_power(now)
        snap = {
            "simulated": False,
            # Windows: elevated sensor access. Nothing here needs elevation, so
            # the panel's "needs admin" banner has nothing to ask for.
            "lhm": True,
            "host": {
                "name": self.hostname,
                "uptime": self._uptime(),
                "cpuName": self.cpu_name,
                "gpuName": None,                 # apply_selection: every poll
                "memLine": None,
                "threadCount": self.thread_count,
            },
            # Shown to 0.1; the pad gets bytes from the readings themselves
            # (gpus.Rounded, protocol/sysmon-v1.md section 3 rule 6).
            "cpu": gpu_mod.Rounded({
                "load": r1(load), "threads": threads,
                "temp": r1(temp), "power": r1(cpu_power),
                "clock": r2(clock), "pClock": r2(p_clock), "eClock": r2(e_clock),
            }, {"load": load, "temp": temp}),
            "mem": self._memory(),
            "disks": self._disk_rows(now),
            "net": self._network(now),
            "battery": self._battery(),
            "fans": self._fan_rows(),
            "power": {"system": None, "cpu": r1(cpu_power), "gpu": None},
            "fps": None,              # no capture backend on Linux yet
            "fpsSvc": False,
        }
        snap["host"]["memLine"] = self.mem_line
        return gpu_mod.apply_selection(snap, self.gpus.read(choice, watch), choice)
