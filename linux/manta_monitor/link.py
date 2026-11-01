"""Streams SYSMON frames to a Genki Manta over /dev/hidraw.

Port of the Deck plugin's Pads class (deck/manta-link/main.py) with the
status surface of src/manta-link.js. Linux is the one host that can pick the
vendor interface by its report descriptor - it starts 06 00 FF, usage page
0xFF00 - instead of by a usage page the HID stack reports
(protocol/manta-devices.json, selection rule 3).

write() on a hidraw node is SET_REPORT on the control endpoint when the
interface has no interrupt OUT endpoint (hidraw_send_report falls back by
itself), so the pad's lack of one does not matter here.

Unlike the Deck plugin this does not run as root. /dev/hidraw* is root-only
until the udev rule (install.sh --udev) grants the seat user access, so a
permission error is the expected first-run failure and is reported as a
readable status error rather than a silent "no pad".
"""
import glob
import os
import re
import threading

from .sysmon import wire_frame

# Factory VID/PIDs, protocol/manta-devices.json - the same list as VIDPIDS in
# deck/manta-link/main.py: controller XInput/DInput, dongle XInput/DInput.
DEVICE_IDS = (
    (0x1A34, 0x0833),
    (0x1A34, 0x0834),
    (0x1A34, 0x0835),
    (0x1A34, 0x0836),
)
# Pre-factory firmware's ID. A saved override equal to it is a stale default
# from an older build, not a choice - see "legacy" in manta-devices.json.
LEGACY_ID = (0x0079, 0x198C)
VENDOR_DESCRIPTOR = b"\x06\x00\xff"
SEND_HZ = 1.0

_HID_ID = re.compile(r"^HID_ID=([0-9A-Fa-f]+):([0-9A-Fa-f]+):([0-9A-Fa-f]+)\s*$", re.M)


def _as_id(v):
    """A settings.json VID/PID: a number, or a hex string someone typed."""
    if isinstance(v, bool):
        return None
    if isinstance(v, int):
        return v
    if isinstance(v, str):
        try:
            return int(v, 0)
        except ValueError:
            return None
    return None


def device_ids(vid=None, pid=None):
    """The IDs to match: one forced pair from settings, else every factory ID."""
    vid, pid = _as_id(vid), _as_id(pid)
    if vid and pid and (vid, pid) != LEGACY_ID:
        return ((vid, pid),)
    return DEVICE_IDS


def parse_hid_id(uevent):
    """(vid, pid) from a hidraw parent's uevent 'HID_ID=0003:00001A34:00000833'."""
    m = _HID_ID.search(uevent or "")
    return (int(m.group(2), 16), int(m.group(3), 16)) if m else None


def _denied(node):
    return ("permission denied on %s - install the udev rule "
            "(install.sh --udev), then replug the pad" % node)


def match_hidraw(sys_root="/sys", ids=DEVICE_IDS, dev_root="/dev"):
    """[(devnode, "1A34:0833")] for every Manta vendor interface, node order."""
    nodes = sorted(glob.glob(os.path.join(sys_root, "class", "hidraw", "hidraw*")),
                   key=lambda p: int(re.sub(r"\D", "", os.path.basename(p)) or 0))
    out = []
    for h in nodes:
        try:
            with open(os.path.join(h, "device", "uevent"), encoding="utf-8", errors="replace") as f:
                vp = parse_hid_id(f.read())
        except OSError:
            continue
        if vp not in ids:
            continue
        # The pad's other HID interfaces (gamepad, keyboard) share the VID/PID;
        # only the vendor-defined one takes SYSMON.
        try:
            with open(os.path.join(h, "device", "report_descriptor"), "rb") as f:
                if f.read(3) != VENDOR_DESCRIPTOR:
                    continue
        except OSError:
            pass                  # descriptor unreadable - still try it, as the Deck does
        out.append((os.path.join(dev_root, os.path.basename(h)), "%04X:%04X" % vp))
    return out


class MantaLink:
    """1 Hz sender on its own thread, so a USB write that stalls can never
    freeze the panel.

    A hidraw write to a pad that NAKs blocks for up to the USB control
    timeout (5 s). So every open, write and close of a pad happens on the
    sender thread and never under the lock: status() and set_armed(), which
    the GTK thread calls, only touch the in-memory state the lock guards.
    That also makes the sender the only owner of the fds - set_armed(False)
    leaves the closing to it - so no fd is closed, and its number handed to
    some other file, while a write to it is still in flight.

    Status changes are reported through on_status from the sender thread; the
    GTK host marshals them onto the main loop.
    """

    def __init__(self, on_status=None, vid=None, pid=None, sys_root="/sys", dev_root="/dev",
                 opener=None, writer=None, closer=None, access=None):
        self.ids = device_ids(vid, pid)
        self.on_status = on_status or (lambda st: None)
        self.sys_root, self.dev_root = sys_root, dev_root
        self._open = opener or (lambda p: os.open(p, os.O_WRONLY | getattr(os, "O_CLOEXEC", 0)))
        self._write = writer or os.write
        self._close = closer or os.close
        self._access = access or (lambda p: os.access(p, os.W_OK))
        # Under the lock:
        self.armed = False
        self.error = None
        self.found = []           # [(node, id)] matching right now
        self._sending = []        # ids of the pads open for sending
        # Sender thread only:
        self.fds = {}             # node -> fd
        self._id_of = {}
        self._scan_key = None
        self.latest = None        # swapped whole by update(); read once a tick
        self._lock = threading.Lock()
        self._wake = threading.Event()
        self._stop = threading.Event()
        self._thread = None

    # ── public ───────────────────────────────────────────────────────────────
    def update(self, snapshot):
        self.latest = snapshot

    def status(self):
        with self._lock:
            return self._status()

    def _status(self):
        ids = self._sending if self.armed else [i for _, i in self.found]
        return {"armed": self.armed, "connected": bool(ids), "count": len(ids),
                "ids": sorted(set(ids)), "hid": True, "error": self.error}

    def start(self):
        if self._thread is None:
            self._thread = threading.Thread(target=self._loop, name="manta-link", daemon=True)
            self._thread.start()

    def set_armed(self, on):
        with self._lock:
            self.armed = bool(on)
            if not self.armed:
                self.error = None
        # Armed: the first frame now, not up to a second later. Disarmed: the
        # pads closed now, by the thread that owns them.
        self._wake.set()
        self._emit()

    def stop(self):
        self._stop.set()
        self._wake.set()
        if self._thread:
            self._thread.join(timeout=2)
            if self._thread.is_alive():
                return      # stuck in a write: its fds close with the process
        self._close_all()

    # ── loop ─────────────────────────────────────────────────────────────────
    def _loop(self):
        while not self._stop.is_set():
            try:
                self.tick()
            except Exception as e:               # never let the sender die
                self._set_error("link: %s" % e)
            self._wake.wait(1.0 / SEND_HZ)
            self._wake.clear()

    def scan(self):
        """Re-match only when the hidraw listing changed: a plug or unplug is
        visible in the directory far more cheaply than by re-reading every
        node's uevent and descriptor once a second. Sysfs reads only - it
        never touches the pad itself."""
        key = tuple(sorted(glob.glob(os.path.join(self.sys_root, "class", "hidraw", "hidraw*"))))
        if key != self._scan_key:
            self._scan_key = key
            found = match_hidraw(self.sys_root, self.ids, self.dev_root)
            with self._lock:
                self.found = found
        return self.found

    def tick(self):
        """One round, on the sender thread: scan, then open/write/close with
        the lock released, then publish the outcome under it."""
        with self._lock:
            before, armed = self._status(), self.armed
        found = self.scan()
        if not armed:
            self._close_all()
            # A pad nobody may write to is said so now, while the switch
            # is still off, rather than only after the user turns it on.
            # access() honours the ACL the udev rule's uaccess tag adds.
            err = next((_denied(n) for n, _ in found if not self._access(n)), None)
        else:
            err = self._send(dict(found))
        with self._lock:
            # A switch flipped during this round is the next round's to
            # report; its own error state (None when disarmed) stands.
            if self.armed == armed:
                self.error = err
            self._sending = [self._id_of[n] for n in self.fds]
            changed = before != self._status()
        if changed:
            self._emit()

    def _send(self, found):
        """Open new pads, drop gone ones, write one frame to each. Returns the
        error to show, or None. Runs without the lock."""
        for node in [n for n in self.fds if n not in found]:
            self._close_one(node)
        err = None
        for node, dev_id in found.items():
            if node in self.fds:
                continue
            try:
                self.fds[node] = self._open(node)
                self._id_of[node] = dev_id
            except PermissionError:
                err = _denied(node)
            except OSError as e:
                err = "%s: %s" % (node, e.strerror or e)
        latest = self.latest
        # From the readings, not the snapshot's display rounding
        # (protocol/sysmon-v1.md section 3, rule 6).
        frame = wire_frame(latest) if latest else None
        if frame:
            for node in list(self.fds):
                try:
                    self._write(self.fds[node], frame)
                except OSError as e:
                    # unplugged or mode switch: drop it, the next scan reopens
                    err = "%s: %s" % (node, e.strerror or e)
                    self._close_one(node)
        return err

    # ── helpers (sender thread) ──────────────────────────────────────────────
    def _close_one(self, node):
        fd = self.fds.pop(node, None)
        self._id_of.pop(node, None)
        if fd is not None:
            try:
                self._close(fd)
            except OSError:
                pass

    def _close_all(self):
        for node in list(self.fds):
            self._close_one(node)

    def _set_error(self, msg):
        with self._lock:
            if msg == self.error:
                return
            self.error = msg
        self._emit()

    def _emit(self):
        try:
            self.on_status(self.status())
        except Exception:
            pass
