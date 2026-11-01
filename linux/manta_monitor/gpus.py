"""GPUs, per protocol/gpus.md: list every one, send one.

System order on Linux is /sys/class/drm/cardN in numeric N order. Two things
about that directory are easy to get wrong and both were wrong in the Deck
plugin this replaces:

  - it also holds connectors (card0-HDMI-A-1), render nodes (renderD128) and a
    `version` file, none of which are GPUs;
  - a plain sorted() puts card10 before card2.

Readings come from the card's OWN device directory and its OWN hwmon, never
from "whichever amdgpu hwmon enumerated last" - on a machine with two AMD cards
that mixed one card's temperature with the other card's load.

Everything here takes a sysfs root, so tests run against a fake tree.
"""
import glob
import os
import re
import shlex
import shutil
import subprocess
import time

GIB = 1024 ** 3

CARD_RE = re.compile(r"card(\d+)")
# sysfs writes a 4-digit domain, nvidia-smi an 8-digit one: same address.
PCI_RE = re.compile(r"[0-9a-fA-F]{4,8}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]")

VENDORS = {0x10DE: "nvidia", 0x1002: "amd", 0x1022: "amd", 0x8086: "intel"}
SHORT = {"nvidia": "NVIDIA", "amd": "AMD", "intel": "Intel"}

# DRM drivers that register a card but are not a GPU: firmware framebuffers
# left over from boot, software renderers, USB display adapters. The Linux
# counterpart of Windows skipping "Microsoft Basic Render Driver" - and the
# reason it matters is the same: on an NVIDIA box running without modeset,
# simpledrm can stay card0 and would otherwise be "the first GPU".
NOT_GPUS = frozenset({
    "simpledrm", "ofdrm", "efidrm", "vesadrm", "simple-framebuffer",
    "vkms", "vgem", "evdi", "udl", "gud",
})

PCI_IDS = ("/usr/share/misc/pci.ids", "/usr/share/hwdata/pci.ids", "/usr/share/pci.ids")
# libdrm's AMD product table (libdrm-common / libdrm / libdrm-amdgpu), the one
# Mesa names AMD GPUs from.
AMDGPU_IDS = ("/usr/share/libdrm/amdgpu.ids", "/usr/local/share/libdrm/amdgpu.ids")

FIELDS = ("load", "temp", "hotspot", "power", "clock", "vramUsed", "vramTotal")
NULL_GPU = dict({"id": None, "name": None, "vendor": None, "integrated": None},
                **{k: None for k in FIELDS})

SMI_QUERY = ("pci.bus_id,utilization.gpu,temperature.gpu,power.draw,"
             "clocks.gr,memory.used,memory.total")

# Who needs GPU readings this poll - GpuReader.read(watch=...).
WATCH_ALL = "all"        # the panel is open, or --dump: every GPU, every poll
WATCH_SENT = "sent"      # only the GPU being sent: the pad gets it, or the tray shows it
WATCH_NONE = "none"      # nobody: panel hidden, nothing showing a GPU number

# How often an unwatched discrete GPU that the kernel may runtime-suspend is
# read - and at least twice its autosuspend delay, so it can still suspend
# between two reads. See GpuReader.read.
IDLE_READ_S = 30.0


# ── small readers ────────────────────────────────────────────────────────────

def _read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except (OSError, ValueError):
        return None


def _int(path, base=10):
    v = _read(path)
    if v is None:
        return None
    try:
        return int(v, base)
    except ValueError:
        return None


def _uevent(path):
    out = {}
    for line in (_read(path) or "").splitlines():
        k, sep, v = line.partition("=")
        if sep:
            out[k.strip()] = v.strip()
    return out


def _numeric_key(path):
    m = re.search(r"(\d+)$", path)
    return int(m.group(1)) if m else -1


def r1(v):
    return None if v is None else round(v, 1)


def r2(v):
    return None if v is None else round(v, 2)


class Rounded(dict):
    """A snapshot section rounded for display that keeps the readings it was
    rounded from - protocol/sysmon-v1.md section 3, rule 6.

    The panel and --dump show the rounded values; the pad is sent bytes
    computed from the readings (sysmon.wire_frame). Rounding first and
    encoding after moved a byte by one at every .x5, and on an APU's 512 MiB
    carve-out turned VRAM into 20-point steps with 0 ("no data") under about
    51 MiB used.

    `readings` is an attribute, not a key: json.dumps - the panel bridge,
    the init payload, --dump - sees exactly the rounded dict, with no new
    keys. A plain dict(...) copy drops it, so the encoder finds the sent
    GPU's readings in gpus[], never in the `gpu` copy apply_selection makes.
    """
    __slots__ = ("readings",)

    def __init__(self, shown, readings=None):
        dict.__init__(self, shown)
        self.readings = dict(readings) if readings else {}


def norm_pci(addr):
    """'00000000:01:00.0' (nvidia-smi) and '0000:01:00.0' (sysfs) -> one key."""
    dom, bus, devfn = addr.lower().split(":")
    return "%04x:%s:%s" % (int(dom, 16), bus, devfn)


# ── names ────────────────────────────────────────────────────────────────────

_pci_cache = {}


def lookup_pci_ids(vid, did, files=PCI_IDS):
    """(vendor name, device name) from the pci.ids database, or (None, None).

    Scans to the vendor block and stops at the next vendor, so it reads a
    fraction of the 1.3 MB file - and only at discovery, cached per ID pair.
    """
    key = (vid, did, tuple(files))
    if key in _pci_cache:
        return _pci_cache[key]
    result = (None, None)
    v_hex, d_hex = "%04x" % vid, "%04x" % did
    for path in files:
        try:
            fh = open(path, encoding="utf-8", errors="replace")
        except OSError:
            continue
        with fh:
            vendor = None
            for line in fh:
                if not line.strip() or line.startswith("#"):
                    continue
                if not line.startswith("\t"):
                    if vendor is not None:
                        break                      # left our vendor's block
                    if line[:4].lower() == v_hex and line[4:6] == "  ":
                        vendor = line[6:].strip()
                        result = (vendor, None)
                    continue
                if vendor is not None and not line.startswith("\t\t"):
                    if line[1:5].lower() == d_hex and line[5:7] == "  ":
                        result = (vendor, line[7:].strip())
                        break
        if result[1]:
            break
    _pci_cache[key] = result
    return result


def lspci_names(addr, run=subprocess.run):
    """(vendor, device) from `lspci -mm -s <addr>`, for distros whose pci.ids
    lives somewhere this module does not look (lspci knows its own path)."""
    exe = shutil.which("lspci")
    if not exe or not addr:
        return None, None
    try:
        out = run([exe, "-mm", "-s", addr], capture_output=True, text=True, timeout=3).stdout
        f = shlex.split(out.splitlines()[0]) if out.strip() else []
    except (OSError, subprocess.SubprocessError, ValueError, IndexError):
        return None, None
    if len(f) < 4 or re.fullmatch(r"Device [0-9a-fA-F]{4}", f[3]):
        return None, None                           # lspci did not know it either
    return f[2], f[3]


def _short_vendor(vendor_name):
    s = re.split(r"[,(\[]", vendor_name or "")[0].strip()
    suffix = re.compile(r"\s+(Inc|Corporation|Corp|Co|Ltd|Limited|Technology|"
                        r"Technologies|Electronics|Systems)\.?$", re.I)
    while True:
        t = suffix.sub("", s)
        if t == s:
            return s
        s = t


def pretty_name(vendor, vendor_name, device_name):
    """'GA102 [GeForce RTX 3090]' -> 'NVIDIA GeForce RTX 3090'.

    pci.ids puts the marketing name in brackets after the chip codename; that
    is the part a user recognises and what Windows shows for the same card.
    """
    brackets = re.findall(r"\[([^\]]+)\]", device_name)
    core = (brackets[-1] if brackets else device_name).strip()
    short = SHORT.get(vendor) or _short_vendor(vendor_name)
    if short and not core.lower().startswith(short.lower()):
        core = short + " " + core
    return core


_amd_cache = {}


def lookup_amdgpu_ids(did, rev, files=AMDGPU_IDS):
    """'AMD Radeon 780M' from libdrm's amdgpu.ids by (device, revision), or None.

    pci.ids names AMD chips rather than products: 1002:15bf is just "Phoenix1"
    there, covering the 780M, 760M and 740M, and Navi 21 is one line for three
    cards. amdgpu.ids tells them apart by PCI revision and is what Mesa - and
    so every Linux tool that names an AMD GPU - shows. Exact match only, as
    libdrm does: a revision it does not list is not guessed from a neighbour.
    """
    key = (did, rev, tuple(files))
    if key in _amd_cache:
        return _amd_cache[key]
    want = ("%04X" % did, "%02X" % rev)
    name = None
    for path in files:
        try:
            fh = open(path, encoding="utf-8", errors="replace")
        except OSError:
            continue
        with fh:
            for line in fh:                    # "15BF,\tC1,\tAMD Radeon 780M"
                p = [x.strip() for x in line.split(",", 2)]
                if len(p) == 3 and (p[0].upper(), p[1].upper()) == want and p[2]:
                    name = p[2]
                    break
        if name:
            break
    _amd_cache[key] = name
    return name


def gpu_name(vendor, vid, did, addr, driver, pci_ids=PCI_IDS, lspci=lspci_names,
             rev=None, amdgpu_ids=AMDGPU_IDS):
    if vid == 0x1002 and did is not None and rev is not None:
        name = lookup_amdgpu_ids(did, rev, amdgpu_ids)
        if name:
            return name if name.lower().startswith("amd") else "AMD " + name
    vn = dn = None
    if vid is not None and did is not None:
        vn, dn = lookup_pci_ids(vid, did, pci_ids)
    if not dn and addr:
        vn, dn = lspci(addr)
    if dn:
        return pretty_name(vendor, vn, dn)
    if vendor in SHORT:
        return SHORT[vendor] + " GPU"
    return (driver + " GPU") if driver else "GPU"


# ── discovery ────────────────────────────────────────────────────────────────

class Card:
    """Static facts about one GPU, found at discovery; read() adds readings."""

    def __init__(self, **kw):
        self.n = None            # DRM card number; None for an nvidia-smi-only GPU
        self.drm = None          # /sys/class/drm/cardN
        self.dev = None          # its device directory
        self.pci = None
        self.pci_id = (None, None)   # (vendor, device) PCI IDs
        self.revision = None
        self.id = None
        self.name = None
        self.vendor = "other"
        self.integrated = False
        self.driver = None
        self.hwmon = None
        self.temp = None         # hwmon file paths, resolved once
        self.hotspot = None
        self.power = None
        self.energy = None
        self.freq = None
        self.runtime_pm = False  # power/control "auto": the kernel suspends it when idle
        self.idle_s = IDLE_READ_S
        # Carried from scan to scan while the card stays the same card:
        self.vram_total = None   # GB, last known - a property of the card, not a reading
        self.last = None         # last readings, reused between unwatched reads
        self.read_at = None
        self.__dict__.update(kw)


def drm_cards(sys_root="/sys"):
    """[(N, path)] for /sys/class/drm/cardN, numeric order, connectors skipped."""
    base = os.path.join(sys_root, "class", "drm")
    try:
        names = os.listdir(base)
    except OSError:
        return []
    nums = sorted(int(m.group(1)) for m in map(CARD_RE.fullmatch, names) if m)
    return [(n, os.path.join(base, "card%d" % n)) for n in nums]


def _driver(dev, uevent):
    link = os.path.join(dev, "driver")
    if os.path.islink(link):
        return os.path.basename(os.readlink(link))
    return uevent.get("DRIVER")


def _pci_address(dev, uevent):
    base = os.path.basename(os.path.realpath(dev))
    if PCI_RE.fullmatch(base):
        return norm_pci(base)
    slot = uevent.get("PCI_SLOT_NAME", "")
    return norm_pci(slot) if PCI_RE.fullmatch(slot) else None


def _ids(dev, uevent):
    vid, did = _int(os.path.join(dev, "vendor"), 16), _int(os.path.join(dev, "device"), 16)
    if vid is None and "PCI_ID" in uevent:
        try:
            a, b = uevent["PCI_ID"].split(":")
            vid, did = int(a, 16), int(b, 16)
        except ValueError:
            pass
    return vid, did


def _hwmon_dir(dev):
    found = (glob.glob(os.path.join(dev, "hwmon", "hwmon*"))
             or glob.glob(os.path.join(dev, "hwmon[0-9]*")))
    return sorted(found, key=_numeric_key)[0] if found else None


def _hwmon_files(card):
    """Resolve the card's own hwmon nodes once, by label where it has labels."""
    hw = card.hwmon
    if not hw:
        return
    labelled = {}
    for f in glob.glob(os.path.join(hw, "temp*_input")):
        stem = os.path.basename(f)[:-len("_input")]
        label = (_read(os.path.join(hw, stem + "_label")) or "").lower()
        labelled[label or stem] = f
    # edge: amdgpu. pkg: xe on an Arc card, whose package IS the GPU (it is
    # labelled pkg/vram, with no temp1 at all).
    card.temp = (labelled.get("edge") or labelled.get("gpu") or labelled.get("pkg")
                 or labelled.get("temp1"))
    card.hotspot = labelled.get("junction") or labelled.get("hotspot")
    if card.hotspot is None and card.driver == "amdgpu" and "edge" not in labelled:
        # kernels from before amdgpu labelled its sensors: temp2 is junction
        card.hotspot = labelled.get("temp2")
    # An APU's amdgpu power node (labelled PPT) is the whole socket, CPU cores
    # included, not the iGPU's draw: gpus.md "power" wants null for it, as
    # Windows sends for the same chip.
    apu = card.driver == "amdgpu" and card.integrated
    for p in ("power1_average", "power1_input"):
        if not apu and os.path.exists(os.path.join(hw, p)):
            card.power = os.path.join(hw, p)
            break
    if card.power is None and not apu and os.path.exists(os.path.join(hw, "energy1_input")):
        card.energy = os.path.join(hw, "energy1_input")     # i915/xe dGPUs
    for stem in ("freq1", "freq2"):
        f = os.path.join(hw, stem + "_input")
        if os.path.exists(f) and (_read(os.path.join(hw, stem + "_label")) or "sclk") == "sclk":
            card.freq = f
            break


def _amd_is_apu(dev):
    # The metrics table's format revision says which family the SMU speaks:
    # 1 is the discrete layout (gpu_metrics_v1_x), 2 the APU one the Deck
    # uses (deck/README.md) and 3 the APU one SMU 14 brought (Strix Point,
    # Krackan). Only the 4-byte header is read, and only once, at discovery.
    try:
        with open(os.path.join(dev, "gpu_metrics"), "rb") as f:
            head = f.read(4)
        return len(head) == 4 and head[2] >= 2
    except OSError:
        return False


def _asleep(dev):
    # A runtime-suspended dGPU (hybrid laptops) must not be polled: on older
    # kernels reading its nodes wakes it, and nvidia-smi always does, which
    # costs battery every second for a reading of an idle card. Reading
    # runtime_status itself never resumes the device.
    return _read(os.path.join(dev, "power", "runtime_status")) == "suspended"


def _runtime_pm(card):
    """Whether the kernel may runtime-suspend the card, and so how rarely an
    unwatched read has to be for it still to get the chance (GpuReader.read)."""
    if not card.dev:
        return
    card.runtime_pm = _read(os.path.join(card.dev, "power", "control")) == "auto"
    delay = _int(os.path.join(card.dev, "power", "autosuspend_delay_ms"))
    card.idle_s = max(IDLE_READ_S, 2 * delay / 1000.0) if delay and delay > 0 else IDLE_READ_S


def _carry(card, prev):
    """What a rescan keeps from the previous Card for the same card.

    The name and the integrated flag cannot change while the card stays in
    its slot under the same driver, so a rescan reuses them: without a pci.ids
    the name is an lspci subprocess, and an APU check is a read of the metrics
    table - neither belongs in a loop that repeats every 10 s. The readings it
    remembers (last values, VRAM size) carry over with them.
    """
    if prev is None or (prev.pci_id, prev.revision, prev.driver) != (card.pci_id, card.revision, card.driver):
        return False
    card.name, card.integrated = prev.name, prev.integrated
    card.vram_total, card.last, card.read_at = prev.vram_total, prev.last, prev.read_at
    return True


def _probe(sys_root, n, drm, pci_ids, lspci, known, amdgpu_ids=AMDGPU_IDS):
    dev = os.path.join(drm, "device")
    if not os.path.isdir(dev):
        return None
    uevent = _uevent(os.path.join(dev, "uevent"))
    driver = _driver(dev, uevent)
    if driver in NOT_GPUS:
        return None
    addr = _pci_address(dev, uevent)
    vid, did = _ids(dev, uevent)
    vendor = VENDORS.get(vid, "other")
    card = Card(n=n, drm=drm, dev=dev, pci=addr, driver=driver, vendor=vendor, pci_id=(vid, did),
                revision=_int(os.path.join(dev, "revision"), 16),
                id=("pci-" + addr) if addr else "card%d" % n, hwmon=_hwmon_dir(dev))
    if not _carry(card, known.get(card.id)):
        card.name = gpu_name(vendor, vid, did, addr, driver, pci_ids, lspci, card.revision, amdgpu_ids)
        if vendor == "intel":
            # Every Intel iGPU sits on bus 0 (00:02.0); Arc cards sit behind a
            # PCIe port. Better than "i915 means integrated", which Arc breaks.
            card.integrated = bool(addr) and addr.split(":")[1] == "00"
        elif driver == "amdgpu" and not _asleep(dev):
            card.integrated = _amd_is_apu(dev)
    if driver == "amdgpu":
        # A figure the driver keeps (gmc.real_vram_size), not a hardware read:
        # it neither wakes a sleeping card nor holds an awake one up, so it is
        # taken here, sleeping or not.
        total = _int(os.path.join(dev, "mem_info_vram_total"))
        if total:
            card.vram_total = total / GIB
    _runtime_pm(card)
    _hwmon_files(card)
    return card


def discover(sys_root="/sys", proc_root="/proc", pci_ids=PCI_IDS, lspci=lspci_names, known=None,
             amdgpu_ids=AMDGPU_IDS):
    """Every GPU in system order: DRM cards, then NVIDIA GPUs with no DRM card.

    The proprietary driver only registers a DRM card when nvidia-drm is
    loaded. Without it the GPU is still real, so - like Windows appending the
    GPUs LibreHardwareMonitor sees but DXGI does not - it goes after the DRM
    cards, in PCI address order, which is also nvidia-smi's default order.

    known: {id: Card} from the previous scan, whose static facts are reused.
    """
    known = known or {}
    cards = []
    for n, drm in drm_cards(sys_root):
        c = _probe(sys_root, n, drm, pci_ids, lspci, known, amdgpu_ids)
        if c:
            cards.append(c)
    seen = {c.pci for c in cards if c.pci}
    try:
        extra = os.listdir(os.path.join(proc_root, "driver", "nvidia", "gpus"))
    except OSError:
        extra = []
    for a in sorted(norm_pci(x) for x in extra if PCI_RE.fullmatch(x)):
        if a in seen:
            continue
        dev = os.path.join(sys_root, "bus", "pci", "devices", a)
        vid, did = _ids(dev, {})
        vid = vid if vid is not None else 0x10DE
        card = Card(dev=dev, pci=a, id="pci-" + a, driver="nvidia", vendor="nvidia",
                    pci_id=(vid, did), revision=_int(os.path.join(dev, "revision"), 16))
        if not _carry(card, known.get(card.id)):
            card.name = gpu_name("nvidia", vid, did, a, "nvidia", pci_ids, lspci)
        _runtime_pm(card)
        cards.append(card)
    return cards


# ── nvidia-smi ───────────────────────────────────────────────────────────────

def _smi_num(s):
    try:
        return float(s)
    except (TypeError, ValueError):
        return None                      # [N/A], [Not Supported], blank


def parse_nvidia_smi(text):
    """{pci address: readings} from one nvidia-smi --query-gpu call."""
    rows = {}
    for line in (text or "").splitlines():
        p = [x.strip() for x in line.split(",")]
        if len(p) < 7 or not PCI_RE.fullmatch(p[0]):
            continue
        load, temp, power, clock, used, total = map(_smi_num, p[1:7])
        rows[norm_pci(p[0])] = {
            "load": load, "temp": temp, "hotspot": None, "power": power,
            "clock": clock / 1000.0 if clock is not None else None,
            "vramUsed": used / 1024.0 if used is not None else None,      # MiB -> GB
            "vramTotal": total / 1024.0 if total is not None else None,
        }
    return rows


def run_nvidia_smi(exe):
    try:
        r = subprocess.run([exe, "--query-gpu=" + SMI_QUERY, "--format=csv,noheader,nounits"],
                           capture_output=True, text=True, timeout=3)
    except (OSError, subprocess.SubprocessError):
        return None
    return r.stdout if r.returncode == 0 else None


# ── readings ─────────────────────────────────────────────────────────────────

class GpuReader:
    """Discovers the GPU list (re-checked every few seconds, so an eGPU or a
    driver reset shows up) and reads the GPUs once per poll - all of them,
    except a laptop dGPU nobody is watching (read)."""

    RESCAN_S = 10.0
    SMI_BACKOFF_S = 30.0

    def __init__(self, sys_root="/sys", proc_root="/proc", pci_ids=PCI_IDS,
                 smi=None, smi_exe=None, lspci=lspci_names, clock=time.monotonic,
                 amdgpu_ids=AMDGPU_IDS):
        self.sys_root, self.proc_root, self.pci_ids = sys_root, proc_root, pci_ids
        self.amdgpu_ids = amdgpu_ids
        self.lspci = lspci
        self.smi = smi or run_nvidia_smi
        self.smi_exe = smi_exe if smi_exe is not None else shutil.which("nvidia-smi")
        self.clock = clock
        self.cards = []
        self._scanned = None
        self._energy = {}           # id -> (uJ, t)
        self._smi_off_until = 0.0

    def rescan(self):
        self.cards = discover(self.sys_root, self.proc_root, self.pci_ids, self.lspci,
                              known={c.id: c for c in self.cards}, amdgpu_ids=self.amdgpu_ids)
        self._scanned = self.clock()

    def read(self, choice=None, watch=WATCH_ALL):
        """One entry per GPU, system order.

        watch (WATCH_*) is who needs the readings this poll, and it matters
        for one kind of card: a discrete GPU the kernel may runtime-suspend
        (power/control "auto" - every hybrid laptop's dGPU). Skipping it while
        it sleeps is not enough. Each amdgpu sysfs/hwmon read takes a
        runtime-PM reference and ends with mark_last_busy, and nvidia-smi opens
        the device, so a dGPU that woke once - for a game - and is then read
        every second never reaches its 5-10 s autosuspend delay again, and
        drains the battery for as long as the app runs. So unless the panel is
        open, or it is the GPU being sent with something showing it, such a
        card is read only every idle_s and keeps its last readings between.
        """
        now = self.clock()
        if self._scanned is None or now - self._scanned >= self.RESCAN_S:
            self.rescan()
        sent = self._sent_id(choice) if watch == WATCH_SENT else None
        plan = {c.id: self._plan(c, watch, sent, now) for c in self.cards}
        smi = {}
        if self.smi_exe and now >= self._smi_off_until and \
                any(c.driver == "nvidia" and plan[c.id] == "read" for c in self.cards):
            text = self.smi(self.smi_exe)
            if text is None:
                # Hung or failing (a wedged driver can take nvidia-smi seconds
                # to give up). Back off rather than stall every poll.
                self._smi_off_until = now + self.SMI_BACKOFF_S
            smi = parse_nvidia_smi(text)
        return [self._read_card(c, smi, plan[c.id], now) for c in self.cards]

    def _sent_id(self, choice):
        return resolve([{"id": c.id, "name": c.name} for c in self.cards], choice)[1]["id"]

    @staticmethod
    def _plan(c, watch, sent, now):
        """'read' it now, it is 'asleep', or 'keep' its last readings."""
        if c.dev and _asleep(c.dev):
            return "asleep"
        if watch == WATCH_ALL or c.id == sent or c.integrated or not c.runtime_pm:
            return "read"
        return "read" if c.read_at is None or now - c.read_at >= c.idle_s else "keep"

    def _read_card(self, c, smi, plan, now):
        g = {"id": c.id, "name": c.name, "vendor": c.vendor, "integrated": bool(c.integrated)}
        v = dict.fromkeys(FIELDS)
        if plan == "read":
            if c.driver == "nvidia":
                v.update(smi.get(c.pci, {}))
            elif c.dev:
                self._read_sysfs(c, v, now)
            c.last, c.read_at = dict(v), now
        elif plan == "keep" and c.last:
            v.update(c.last)
        # vramTotal is the card's size, not a reading, so it stays while the
        # card sleeps or nvidia-smi is skipped. In protocol/gpus.md null means
        # a shared-memory GPU, and the panel's layout signature includes it:
        # dropping it on every suspend rebuilt the whole full view each time
        # a laptop dGPU slept or woke, sent or not.
        if v["vramTotal"] is not None:
            c.vram_total = v["vramTotal"]
        else:
            v["vramTotal"] = c.vram_total
        g["load"], g["temp"], g["hotspot"] = r1(v["load"]), r1(v["temp"]), r1(v["hotspot"])
        g["power"], g["clock"] = r1(v["power"]), r2(v["clock"])
        g["vramUsed"], g["vramTotal"] = r1(v["vramUsed"]), r1(v["vramTotal"])
        return Rounded(g, v)            # v: the same values unrounded, for the pad

    def _read_sysfs(self, c, v, now):
        dev = c.dev
        busy = _int(os.path.join(dev, "gpu_busy_percent"))
        if busy is not None:
            v["load"] = float(busy)
        used = _int(os.path.join(dev, "mem_info_vram_used"))
        total = _int(os.path.join(dev, "mem_info_vram_total"))
        if total:
            v["vramTotal"] = total / GIB
            v["vramUsed"] = used / GIB if used is not None else None
        t = _int(c.temp) if c.temp else None
        v["temp"] = t / 1000.0 if t is not None else None
        t = _int(c.hotspot) if c.hotspot else None
        v["hotspot"] = t / 1000.0 if t is not None else None
        if c.power:
            p = _int(c.power)
            v["power"] = p / 1e6 if p is not None else None
        elif c.energy:
            v["power"] = self._energy_watts(c, now)
        v["clock"] = self._clock_ghz(c)

    def _energy_watts(self, c, now):
        uj = _int(c.energy)
        prev = self._energy.get(c.id)
        self._energy[c.id] = (uj, now) if uj is not None else None
        if uj is None or not prev or now <= prev[1] or uj < prev[0]:
            return None
        return (uj - prev[0]) / 1e6 / (now - prev[1])

    @staticmethod
    def _clock_ghz(c):
        if c.freq:                                   # amdgpu: hwmon sclk, Hz
            hz = _int(c.freq)
            return hz / 1e9 if hz is not None else None
        if c.drm and c.driver == "i915":
            # act is what the GPU actually runs at (0 while in RC6, a real
            # 0); cur is the requested frequency, for kernels without act.
            for f in ("gt_act_freq_mhz", "gt_cur_freq_mhz"):
                mhz = _int(os.path.join(c.drm, f))
                if mhz is not None:
                    return mhz / 1000.0
        if c.driver == "xe" and c.dev:
            for f in ("act_freq", "cur_freq"):
                mhz = _int(os.path.join(c.dev, "tile0", "gt0", "freq0", f))
                if mhz is not None:
                    return mhz / 1000.0
        if c.dev and c.driver == "amdgpu":
            # No labelled hwmon sclk: the starred DPM level is the current one.
            for line in (_read(os.path.join(c.dev, "pp_dpm_sclk")) or "").splitlines():
                if line.rstrip().endswith("*"):
                    m = re.search(r"(\d+)\s*Mhz", line, re.I)
                    if m:
                        return int(m.group(1)) / 1000.0
        return None


# ── which one goes to the pad ────────────────────────────────────────────────

def normalize_choice(value):
    """The mantaGpu setting as stored: None (Auto) or {"id", "name"}."""
    if not isinstance(value, dict):
        return None
    gid, name = value.get("id"), value.get("name")
    gid = gid if isinstance(gid, str) and gid else None
    name = name if isinstance(name, str) and name else None
    if gid is None and name is None:
        return None
    return {"id": gid, "name": name}


def resolve(gpus, choice):
    """protocol/gpus.md "Setting", steps 1-5. Returns (index, gpuSel)."""
    choice = normalize_choice(choice)
    auto = choice is None
    if not gpus:                                                # step 5
        return -1, {"index": -1, "id": None, "auto": auto, "missing": False}
    index, missing = 0, False
    if not auto:
        # The id counts only with the saved name: ids are PCI slots, so a card
        # moved into the chosen card's slot must not inherit the choice.
        by_id = [i for i, g in enumerate(gpus) if choice["id"] and g.get("id") == choice["id"]
                 and (not choice["name"] or g.get("name") == choice["name"])]
        by_name = [i for i, g in enumerate(gpus) if choice["name"] and g.get("name") == choice["name"]]
        if by_id:                                               # step 2
            index = by_id[0]
        elif len(by_name) == 1:                                 # step 3
            index = by_name[0]
        else:                                                   # step 4
            missing = True    # the saved choice is kept, so it comes back by itself
    return index, {"index": index, "id": gpus[index].get("id"), "auto": auto, "missing": missing}


def apply_selection(snap, gpus, choice):
    """Fill gpus / gpu / gpuSel / host.gpuName, every poll.

    `gpu` stays the one field everything older reads - the SYSMON encoder, the
    tray text, any panel that predates gpus[] - so the tray and the pad can
    never disagree about which GPU they show. (The encoder takes that GPU's
    unrounded readings from its gpus[] entry, matched by id: `gpu` is a plain
    copy for display - sysmon.wire_frame.)
    """
    index, sel = resolve(gpus, choice)
    gpu = dict(gpus[index]) if index >= 0 else dict(NULL_GPU)
    snap["gpus"] = gpus
    snap["gpu"] = gpu
    snap["gpuSel"] = sel
    snap.setdefault("host", {})["gpuName"] = gpu["name"]
    if isinstance(snap.get("power"), dict):
        snap["power"]["gpu"] = gpu["power"]
    return snap
