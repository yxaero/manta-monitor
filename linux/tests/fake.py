"""Fake sysfs/procfs trees for the tests.

Plain files and directories only, no symlinks, so the suite runs on Windows
too. The code under test falls back from symlink targets (device, driver) to
the uevent fields the kernel also publishes, which is what these trees use.
"""
import os
import shutil
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))


def put(root, rel, content=""):
    path = os.path.join(root, *rel.split("/"))
    os.makedirs(os.path.dirname(path), exist_ok=True)
    mode = "wb" if isinstance(content, bytes) else "w"
    with open(path, mode) as f:
        f.write(content)
    return path


def mkdir(root, rel):
    path = os.path.join(root, *rel.split("/"))
    os.makedirs(path, exist_ok=True)
    return path


class TreeCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="manta-test-")
        self.sys = os.path.join(self.tmp, "sys")
        self.proc = os.path.join(self.tmp, "proc")
        os.makedirs(self.sys)
        os.makedirs(self.proc)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def sysfile(self, rel, content=""):
        return put(self.sys, rel, content)

    def procfile(self, rel, content=""):
        return put(self.proc, rel, content)


class Clock:
    """Injected monotonic clock: tests decide how much time a poll took."""

    def __init__(self, t=1000.0):
        self.t = t

    def __call__(self):
        return self.t

    def advance(self, dt):
        self.t += dt
