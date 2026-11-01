"""hidraw matching and the sender, against a fake /sys/class/hidraw."""
import errno
import threading
import time

from manta_monitor import link
from .fake import TreeCase

VENDOR = b"\x06\x00\xff\x09\x01"
GAMEPAD = b"\x05\x01\x09\x05"


class HidTree(TreeCase):
    def node(self, n, hid_id, descriptor):
        self.sysfile("class/hidraw/hidraw%d/device/uevent" % n,
                     "DRIVER=hid-generic\nHID_ID=%s\nHID_NAME=x\n" % hid_id)
        self.sysfile("class/hidraw/hidraw%d/device/report_descriptor" % n, descriptor)

    def setUp(self):
        super().setUp()
        self.node(0, "0003:0000046D:0000C31C", GAMEPAD)        # a keyboard
        self.node(1, "0003:00001A34:00000833", GAMEPAD)        # the pad's gamepad interface
        self.node(2, "0003:00001A34:00000833", VENDOR)         # the pad's vendor interface
        self.node(3, "0003:00001A34:00000836", VENDOR)         # a dongle
        self.node(4, "0003:00000079:0000198C", VENDOR)         # pre-factory firmware
        self.node(10, "0003:00001A34:00000834", VENDOR)        # numbered past 9


class TestMatch(HidTree):
    def test_factory_ids_vendor_interface_only(self):
        got = link.match_hidraw(self.sys, link.DEVICE_IDS, "/dev")
        self.assertEqual([(n.replace("\\", "/"), i) for n, i in got],
                         [("/dev/hidraw2", "1A34:0833"), ("/dev/hidraw3", "1A34:0836"),
                          ("/dev/hidraw10", "1A34:0834")])

    def test_forced_pair(self):
        got = link.match_hidraw(self.sys, link.device_ids(0x0079, 0x198D), "/dev")
        self.assertEqual(got, [])
        got = link.match_hidraw(self.sys, link.device_ids("0x1A34", "0x0836"), "/dev")
        self.assertEqual([i for _, i in got], ["1A34:0836"])

    def test_legacy_override_means_unset(self):
        self.assertEqual(link.device_ids(0x0079, 0x198C), link.DEVICE_IDS)
        self.assertEqual(link.device_ids(None, None), link.DEVICE_IDS)
        self.assertEqual(link.device_ids(6708, 2099), ((0x1A34, 0x0833),))
        self.assertEqual(link.DEVICE_IDS, ((0x1A34, 0x0833), (0x1A34, 0x0834),
                                           (0x1A34, 0x0835), (0x1A34, 0x0836)))

    def test_parse_hid_id(self):
        self.assertEqual(link.parse_hid_id("A=1\nHID_ID=0003:00001A34:00000835\n"), (0x1A34, 0x0835))
        self.assertIsNone(link.parse_hid_id("HID_NAME=x"))

    def test_unreadable_descriptor_is_still_tried(self):
        self.sysfile("class/hidraw/hidraw5/device/uevent", "HID_ID=0003:00001A34:00000835\n")
        got = link.match_hidraw(self.sys, link.DEVICE_IDS, "/dev")
        self.assertIn("1A34:0835", [i for _, i in got])


class FakeDev:
    def __init__(self, deny=(), broken=()):
        self.deny, self.broken = set(deny), set(broken)
        self.writes, self.closed, self.fds = [], [], {}

    def access(self, path):
        return path.replace("\\", "/").rsplit("/", 1)[-1] not in self.deny

    def open(self, path):
        name = path.replace("\\", "/").rsplit("/", 1)[-1]
        if name in self.deny:
            raise PermissionError(errno.EACCES, "Permission denied", path)
        fd = 100 + len(self.fds)
        self.fds[fd] = name
        return fd

    def write(self, fd, data):
        if self.fds[fd] in self.broken:
            raise OSError(errno.ENODEV, "No such device")
        self.writes.append((self.fds[fd], bytes(data)))
        return len(data)

    def close(self, fd):
        self.closed.append(self.fds[fd])


SNAP = {"cpu": {"load": 42, "temp": 55}, "gpu": {"load": 17, "temp": 61, "vramUsed": 2.4, "vramTotal": 8},
        "gpus": [{"load": 99}], "mem": {"used": 16, "total": 32}, "fps": None}


class TestSender(HidTree):
    def make(self, dev, **kw):
        statuses = []
        l = link.MantaLink(on_status=statuses.append, sys_root=self.sys, dev_root="/dev",
                           opener=dev.open, writer=dev.write, closer=dev.close, access=dev.access, **kw)
        return l, statuses

    def test_disarmed_scans_but_never_opens(self):
        dev = FakeDev()
        l, _ = self.make(dev)
        l.update(SNAP)
        l.tick()
        st = l.status()
        self.assertEqual((st["armed"], st["connected"], st["count"], st["error"]), (False, True, 3, None))
        self.assertEqual(dev.fds, {})

    def test_disarmed_reports_a_missing_udev_rule(self):
        # before the switch is on: the pad is found, and the reason it could
        # not be written to is already in the status
        dev = FakeDev(deny={"hidraw2"})
        l, statuses = self.make(dev)
        l.tick()
        st = l.status()
        self.assertEqual((st["armed"], st["connected"]), (False, True))
        self.assertIn("permission denied on", st["error"])
        self.assertIn("hidraw2", st["error"])
        self.assertEqual(statuses[-1]["error"], st["error"])
        self.assertEqual(dev.fds, {})
        dev.deny.clear()                                       # rule installed, pad replugged
        l.tick()
        self.assertIsNone(l.status()["error"])

    def test_armed_writes_one_frame_per_pad(self):
        dev = FakeDev()
        l, statuses = self.make(dev)
        l.update(SNAP)
        l.set_armed(True)
        l.tick()
        self.assertEqual(sorted(n for n, _ in dev.writes), ["hidraw10", "hidraw2", "hidraw3"])
        frame = dev.writes[0][1]
        self.assertEqual(len(frame), 64)
        self.assertEqual(frame[:10].hex(" "), "f1 01 01 2a 11 32 1e 37 00 3d")
        st = l.status()
        self.assertEqual((st["connected"], st["count"], st["ids"], st["hid"], st["error"]),
                         (True, 3, ["1A34:0833", "1A34:0834", "1A34:0836"], True, None))
        self.assertTrue(statuses[-1]["connected"])
        l.set_armed(False)
        self.assertFalse(l.status()["armed"])
        # the sender thread owns the fds: it closes them on its next round
        l.tick()
        self.assertEqual(sorted(dev.closed), ["hidraw10", "hidraw2", "hidraw3"])
        self.assertEqual(len(dev.writes), 3)

    def test_a_stalled_write_never_blocks_the_panel(self):
        # A pad that NAKs holds a hidraw write for up to the 5 s USB control
        # timeout. status() and set_armed() run on the GTK thread.
        gate, inside = threading.Event(), threading.Event()
        dev = FakeDev()

        def stalled(fd, data):
            inside.set()
            gate.wait(5)
            return dev.write(fd, data)
        l = link.MantaLink(sys_root=self.sys, dev_root="/dev", opener=dev.open, writer=stalled,
                           closer=dev.close, access=dev.access)
        l.update(SNAP)
        l.set_armed(True)
        sender = threading.Thread(target=l.tick)
        sender.start()
        try:
            self.assertTrue(inside.wait(2))
            t0 = time.monotonic()
            self.assertTrue(l.status()["armed"])
            l.set_armed(False)
            st = l.status()
            self.assertLess(time.monotonic() - t0, 0.5)
            self.assertEqual((st["armed"], st["error"]), (False, None))
            self.assertEqual(dev.closed, [])        # never closed under a write in flight
        finally:
            gate.set()
            sender.join(5)
        self.assertEqual(l.status()["armed"], False)
        l.tick()
        self.assertEqual(sorted(dev.closed), ["hidraw10", "hidraw2", "hidraw3"])

    def test_permission_error_is_readable(self):
        dev = FakeDev(deny={"hidraw2", "hidraw3", "hidraw10"})
        l, statuses = self.make(dev)
        l.update(SNAP)
        l.set_armed(True)
        l.tick()
        st = l.status()
        self.assertFalse(st["connected"])
        self.assertIn("permission denied", st["error"])
        self.assertIn("udev", st["error"])
        self.assertEqual(statuses[-1]["error"], st["error"])
        l.set_armed(False)
        self.assertIsNone(l.status()["error"])

    def test_failed_write_drops_the_pad(self):
        dev = FakeDev(broken={"hidraw3"})
        l, _ = self.make(dev)
        l.update(SNAP)
        l.set_armed(True)
        l.tick()
        self.assertEqual(l.status()["count"], 2)
        self.assertIn("hidraw3", dev.closed)

    def test_unplug_closes(self):
        dev = FakeDev()
        l, _ = self.make(dev)
        l.update(SNAP)
        l.set_armed(True)
        l.tick()
        import shutil, os
        shutil.rmtree(os.path.join(self.sys, "class", "hidraw", "hidraw3"))
        l.tick()
        self.assertEqual(l.status()["count"], 2)
        self.assertIn("hidraw3", dev.closed)
