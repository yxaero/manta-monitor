"""install.sh and uninstall.sh, run for real against a throwaway HOME.

Linux only: they are POSIX shell scripts, and uninstall.sh reads /proc. The
tests that install need what install.sh checks for (the GTK 3 and WebKit2GTK
typelibs) and are skipped without them. The uninstall tests stand a small
python script in for the app, so they need neither GTK nor a display.
"""
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

from manta_monitor import VERSION, udev
from .fake import REPO

LINUX = os.path.join(REPO, "linux")
SH = shutil.which("sh")
POSIX = os.name == "posix" and bool(SH) and os.path.isdir("/proc/self")

# The same typelib check install.sh makes.
GTK_CHECK = """
import gi
gi.require_version("Gtk", "3.0")
for v in ("4.1", "4.0"):
    try:
        gi.require_version("WebKit2", v)
        break
    except ValueError:
        pass
else:
    raise SystemExit(1)
"""


def _has_gtk():
    if not POSIX:
        return False
    try:
        return subprocess.run([sys.executable, "-B", "-c", GTK_CHECK], stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=60).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


HAS_GTK = _has_gtk()

# Stands in for the installed app. argv: a file to create once it is ready,
# then how long it takes to act on SIGTERM ("never": it does not). Like the
# real app still starting up, it notes SIGTERM, acts on it later, and on its
# way out recreates the web view's folder in ~/.config/manta-monitor.
FAKE_APP = r'''
import os, signal, sys, time
ready, delay = sys.argv[1], sys.argv[2]
got = []
signal.signal(signal.SIGTERM, lambda *_: got.append(1))
open(ready, "w").close()
while not got:
    time.sleep(0.02)
while delay == "never":
    time.sleep(1)
time.sleep(float(delay))
os.makedirs(os.path.join(os.environ["HOME"], ".config", "manta-monitor", "webkit"), exist_ok=True)
'''


def tree(root):
    """{relative path: bytes} for every file under root."""
    out = {}
    for d, _, files in os.walk(root):
        for n in files:
            p = os.path.join(d, n)
            with open(p, "rb") as f:
                out[os.path.relpath(p, root)] = f.read()
    return out


@unittest.skipUnless(POSIX, "POSIX shell scripts that read /proc")
class ScriptCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="manta-sh-")
        self.home = os.path.join(self.tmp, "home")
        os.makedirs(self.home)
        self.app = os.path.join(self.home, ".local", "share", "manta-monitor")
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith("XDG_") and k not in ("DISPLAY", "WAYLAND_DISPLAY")}
        self.env.update(HOME=self.home, PYTHON=sys.executable, PYTHONDONTWRITEBYTECODE="1",
                        MANTA_UDEV_RULE=os.path.join(self.tmp, "absent.rules"))
        self.procs = []

    def tearDown(self):
        for p in self.procs:
            if p.poll() is None:
                p.kill()
            p.wait()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def run_sh(self, script, *args, env=None):
        return subprocess.run([SH, script] + list(args), env=env or self.env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, universal_newlines=True, timeout=60)

    def leftovers(self):
        """Every path under HOME with 'manta' in it."""
        out = []
        for d, dirs, files in os.walk(self.home):
            for n in dirs + files:
                rel = os.path.relpath(os.path.join(d, n), self.home)
                if "manta" in rel:
                    out.append(rel)
        return sorted(out)


class TestHelp(ScriptCase):
    def test_help_is_the_leading_comment_block(self):
        for name, first, option in (
                ("install.sh", "Manta Monitor for Linux - per-user install. No root needed.", "--udev-print"),
                ("uninstall.sh", "Remove Manta Monitor installed by install.sh.", "--purge")):
            path = os.path.join(LINUX, name)
            r = self.run_sh(path, "--help")
            self.assertEqual(r.returncode, 0, r.stderr)
            with open(path) as f:
                lines = f.read().splitlines()[1:]
            block = []
            for line in lines:
                if not line.startswith("#"):
                    self.assertEqual(line, "set -eu")
                    break
                block.append(line[2:] if line.startswith("# ") else line[1:])
            self.assertEqual(r.stdout.splitlines(), block, name)
            self.assertEqual(block[0], first)
            self.assertIn(option, r.stdout)
            self.assertNotIn("set -eu", r.stdout)


class TestInstall(ScriptCase):
    def test_udev_print_from_a_checkout(self):
        r = self.run_sh(os.path.join(LINUX, "install.sh"), "--udev-print")
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(os.path.join(REPO, "protocol", "manta-devices.json"), encoding="utf-8") as f:
            self.assertEqual(r.stdout, udev.rules(json.load(f)))
        self.assertEqual(self.leftovers(), [])

    def test_missing_files_are_named_instead_of_a_traceback(self):
        # linux/ on its own: no tarball files beside it, no repo around it.
        d = os.path.join(self.tmp, "partial")
        shutil.copytree(os.path.join(LINUX, "manta_monitor"), os.path.join(d, "manta_monitor"),
                        ignore=shutil.ignore_patterns("__pycache__"))
        for f in ("install.sh", "uninstall.sh", "manta-monitor.py"):
            shutil.copy(os.path.join(LINUX, f), d)
        for args in ((), ("--udev-print",), ("--udev",)):
            r = self.run_sh(os.path.join(d, "install.sh"), *args)
            self.assertEqual(r.returncode, 1, args)
            self.assertEqual(r.stdout, "")
            self.assertIn("ui/index.html was not found", r.stderr)
            self.assertIn("release tarball", r.stderr)
            self.assertNotIn("Traceback", r.stderr)
        os.makedirs(os.path.join(d, "ui"))
        open(os.path.join(d, "ui", "index.html"), "w").close()
        r = self.run_sh(os.path.join(d, "install.sh"), "--udev-print")
        self.assertIn("icon.png was not found", r.stderr)
        self.assertEqual(self.leftovers(), [])

    @unittest.skipUnless(HAS_GTK, "install.sh needs the GTK 3 and WebKit2GTK typelibs")
    def test_install_from_a_checkout_then_purge(self):
        r = self.run_sh(os.path.join(LINUX, "install.sh"))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("Installed Manta Monitor %s to %s" % (VERSION, self.app), r.stdout)
        self.assertFalse(os.path.exists(self.app + ".new"))
        self.assertFalse(os.path.exists(self.app + ".old"))
        self.assertTrue(tree(os.path.join(self.app, "ui")) == tree(os.path.join(REPO, "ui")),
                        "the installed ui/ differs from the repo's")
        for mine, repo in (("icon.png", "build/icon.png"), ("manta-devices.json", "protocol/manta-devices.json"),
                           ("INSTALL-LINUX.md", "INSTALL-LINUX.md"), ("manta_monitor/app.py", "linux/manta_monitor/app.py")):
            with open(os.path.join(self.app, mine), "rb") as a, open(os.path.join(REPO, repo), "rb") as b:
                self.assertTrue(a.read() == b.read(), mine)
        launcher = os.path.join(self.home, ".local", "bin", "manta-monitor")
        r = subprocess.run([launcher, "--version"], env=self.env, stdout=subprocess.PIPE,
                           universal_newlines=True, timeout=60)
        self.assertEqual(r.stdout.strip(), "manta-monitor " + VERSION)
        r = self.run_sh(os.path.join(self.app, "uninstall.sh"), "--purge")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.leftovers(), [])

    def failing_cp(self, action):
        """A PATH whose cp runs `action` instead of copying the icon."""
        stub = os.path.join(self.tmp, "stub")
        os.makedirs(stub, exist_ok=True)
        with open(os.path.join(stub, "cp"), "w") as f:
            f.write('#!/bin/sh\ncase "$*" in *icon.png*) %s ;; esac\nexec \'%s\' "$@"\n'
                    % (action, shutil.which("cp")))
        os.chmod(os.path.join(stub, "cp"), 0o755)
        return dict(self.env, PATH=stub + os.pathsep + self.env.get("PATH", ""))

    @unittest.skipUnless(HAS_GTK, "install.sh needs the GTK 3 and WebKit2GTK typelibs")
    def test_a_failed_copy_leaves_no_staging_folder(self):
        install = os.path.join(LINUX, "install.sh")
        env = self.failing_cp('echo "cp: injected failure" >&2; exit 1')
        r = self.run_sh(install, env=env)
        self.assertEqual(r.returncode, 1)
        self.assertIn("injected failure", r.stderr)
        self.assertEqual(self.leftovers(), [])
        # Over an earlier install: that one stays as it was.
        self.assertEqual(self.run_sh(install).returncode, 0)
        before = tree(self.app)
        r = self.run_sh(install, env=env)
        self.assertEqual(r.returncode, 1)
        self.assertFalse(os.path.exists(self.app + ".new"))
        self.assertTrue(tree(self.app) == before, "the earlier install changed")

    @unittest.skipUnless(HAS_GTK, "install.sh needs the GTK 3 and WebKit2GTK typelibs")
    def test_stopped_while_copying_leaves_no_staging_folder(self):
        # The copy goes on afterwards: should the signal be lost, install.sh
        # succeeds and the test fails instead of passing by accident.
        ready = os.path.join(self.tmp, "copying")
        env = self.failing_cp("touch '%s'; sleep 20" % ready)
        p = subprocess.Popen([SH, os.path.join(LINUX, "install.sh")], env=env, start_new_session=True,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.procs.append(p)
        deadline = time.monotonic() + 30
        while not os.path.exists(ready):
            self.assertIsNone(p.poll(), "install.sh ended before the copy")
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.05)
        self.assertTrue(os.path.isdir(self.app + ".new"))
        # To the whole process group, as a terminal sends Ctrl+C's SIGINT -
        # the same trap - but SIGTERM: a test run in the background has
        # SIGINT ignored, and an ignored signal cannot be trapped.
        os.killpg(p.pid, signal.SIGTERM)
        self.assertEqual(p.wait(timeout=15), 1)
        self.assertEqual(self.leftovers(), [])


class TestUninstall(ScriptCase):
    def setUp(self):
        super().setUp()
        os.makedirs(self.app)
        shutil.copy(os.path.join(LINUX, "uninstall.sh"), self.app)
        self.script = os.path.join(self.app, "manta-monitor.py")
        with open(self.script, "w") as f:
            f.write(FAKE_APP)
        self.conf = os.path.join(self.home, ".config", "manta-monitor")
        os.makedirs(self.conf)
        with open(os.path.join(self.conf, "settings.json"), "w") as f:
            f.write('{"mantaGpu": null}')
        os.makedirs(os.path.join(self.home, ".cache", "manta-monitor", "webkit"))

    def start(self, script, delay):
        ready = os.path.join(self.tmp, "ready-%d" % len(self.procs))
        # -B before the script: the script is matched wherever it is in argv.
        p = subprocess.Popen([sys.executable, "-B", script, ready, delay], env=self.env)
        self.procs.append(p)
        deadline = time.monotonic() + 30
        while not os.path.exists(ready):
            self.assertIsNone(p.poll(), "the fake app exited early")
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.02)
        return p

    def uninstall(self, *args, env=None):
        t = time.monotonic()
        r = self.run_sh(os.path.join(self.app, "uninstall.sh"), *args, env=env)
        return r, time.monotonic() - t

    def test_purge_waits_for_a_copy_still_starting_up(self):
        p = self.start(self.script, "1.5")
        r, took = self.uninstall("--purge")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(p.wait(timeout=10), 0)          # it quit on SIGTERM, no SIGKILL needed
        self.assertGreaterEqual(took, 1.4)
        self.assertEqual(r.stderr, "")
        self.assertEqual(self.leftovers(), [])

    def test_a_copy_that_ignores_sigterm_is_killed_after_5_s(self):
        p = self.start(self.script, "never")
        r, took = self.uninstall("--purge")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(p.wait(timeout=10), -signal.SIGKILL)
        self.assertGreaterEqual(took, 4.8)
        self.assertLess(took, 12)
        self.assertNotIn("could not stop", r.stderr)
        self.assertEqual(self.leftovers(), [])

    def test_only_this_installs_copy_is_stopped(self):
        other = os.path.join(self.tmp, "checkout", "manta-monitor.py")
        os.makedirs(os.path.dirname(other))
        shutil.copy(self.script, other)
        mine = self.start(self.script, "0")
        theirs = self.start(other, "0")                   # a copy running from elsewhere
        tail = shutil.which("tail")
        viewer = None
        if tail:                                          # not a python: an editor with the file open
            viewer = subprocess.Popen([tail, "-f", self.script], stdout=subprocess.DEVNULL)
            self.procs.append(viewer)
        r, took = self.uninstall()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(mine.wait(timeout=10), 0)
        self.assertLess(took, 4)
        self.assertIsNone(theirs.poll())
        if viewer:
            self.assertIsNone(viewer.poll())
        self.assertFalse(os.path.exists(self.app))
        # Without --purge the settings stay.
        self.assertTrue(os.path.isfile(os.path.join(self.conf, "settings.json")))

    def test_without_pgrep_it_looks_through_proc(self):
        bin_dir = os.path.join(self.tmp, "bin")
        os.makedirs(bin_dir)
        for tool in ("tr", "sleep", "rm"):
            path = shutil.which(tool)
            if not path:
                self.skipTest(tool + " is not on PATH")
            os.symlink(path, os.path.join(bin_dir, tool))
        p = self.start(self.script, "0.5")
        r, _ = self.uninstall("--purge", env=dict(self.env, PATH=bin_dir))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(p.wait(timeout=10), 0)
        self.assertEqual(self.leftovers(), [])


if __name__ == "__main__":
    unittest.main()
