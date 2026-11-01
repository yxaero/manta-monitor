"""The headless command line: --dump and --conformance, run in-process.

--dump reads the user's settings.json, so these point XDG_CONFIG_HOME at a
throwaway folder and stub out the one-poll wait.
"""
import contextlib
import io
import json
import os
import subprocess
import sys
import unittest
from unittest import mock

from manta_monitor import __main__ as cli
from manta_monitor import sysmon
from .fake import REPO, TreeCase, put

LAUNCHER = os.path.join(REPO, "linux", "manta-monitor.py")


class ClosedPipe(io.StringIO):
    """stdout whose reader has gone away: every write is EPIPE."""

    def write(self, s):
        raise BrokenPipeError(32, "Broken pipe")

IGPU = {"id": "pci-0000:00:02.0", "name": "Simulated UHD Graphics 770"}       # sim.py's second GPU


class TestDump(TreeCase):
    def setUp(self):
        super().setUp()
        self.old = os.environ.get("XDG_CONFIG_HOME")
        os.environ["XDG_CONFIG_HOME"] = os.path.join(self.tmp, "xdg")
        self.settings = os.path.join(self.tmp, "xdg", "manta-monitor", "settings.json")

    def tearDown(self):
        if self.old is None:
            os.environ.pop("XDG_CONFIG_HOME", None)
        else:
            os.environ["XDG_CONFIG_HOME"] = self.old
        super().tearDown()

    def dump(self, content):
        put(self.tmp, "xdg/manta-monitor/settings.json", content)
        out, err, slept = io.StringIO(), io.StringIO(), []
        with mock.patch.object(cli.time, "sleep", slept.append), \
                contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = cli.main(["--sim", "--dump", "--once"])
        return code, json.loads(out.getvalue()), slept, err.getvalue()

    def test_a_poll_rate_the_gui_tolerates_does_not_crash_dump(self):
        # was: ValueError / TypeError / OverflowError traceback, exit 1
        for value in ('"fast"', "[1000]", "true", "1e400", "NaN", "{}"):
            with self.subTest(value=value):
                code, snap, slept, _ = self.dump('{"pollMs": %s}' % value)
                self.assertEqual(code, 0)
                self.assertEqual(slept, [1.0])                       # the GUI's fallback, 1 s
                self.assertIn("gpuSel", snap)
        code, _, slept, err = self.dump('{"pollMs": "2000"}')
        self.assertEqual((code, slept), (0, [2.0]))
        self.assertIn('pollMs "2000" read as 2000 ms', err)             # normalised at load, said once
        code, _, slept, _ = self.dump('{"pollMs": "2e3"}')                # as Windows and macOS read it
        self.assertEqual((code, slept), (0, [2.0]))
        self.assertFalse(os.path.exists(self.settings + ".tmp"))        # --dump never writes
        with open(self.settings) as f:
            self.assertEqual(json.load(f), {"pollMs": "2e3"})

    def test_bom_settings_keep_the_chosen_gpu(self):
        code, snap, _, err = self.dump(b"\xef\xbb\xbf" + json.dumps({"mantaGpu": IGPU}).encode("utf-8"))
        self.assertEqual(code, 0)
        self.assertEqual((snap["gpuSel"]["index"], snap["gpuSel"]["auto"]), (1, False))
        self.assertEqual(snap["gpu"]["name"], IGPU["name"])
        self.assertNotIn("unreadable", err)
        self.assertFalse(os.path.exists(self.settings + ".corrupt"))

    def test_bad_nested_settings_still_dump(self):
        code, snap, _, err = self.dump('{"theme": "white", "menubar": [1], "panel": 3, "mantaGpu": %s}'
                                       % json.dumps(IGPU))
        self.assertEqual((code, snap["gpuSel"]["index"]), (0, 1))
        self.assertIn('"theme" is a string, not an object', err)

    def test_dump_prints_the_frame_on_stderr(self):
        # the documented headless check shows what the pad would get; stdout
        # stays one JSON object per line
        code, snap, _, err = self.dump("{}")
        self.assertEqual(code, 0)
        frames = [l for l in err.splitlines() if l.startswith("frame:")]
        self.assertEqual(len(frames), 1)
        self.assertRegex(frames[0], r"^frame: f1 01 01( [0-9a-f]{2}){7}$")
        # the simulator keeps no unrounded readings: its frame is the JSON's
        self.assertEqual(frames[0], "frame: " + sysmon.frame_hex(sysmon.encode_sysmon(snap)))
        code, snap, _, err = self.dump(json.dumps({"mantaGpu": IGPU}))      # the GPU it sends
        self.assertEqual(snap["gpuSel"]["index"], 1)
        self.assertIn("frame: " + sysmon.frame_hex(sysmon.encode_sysmon(snap)), err)

    def test_a_closed_pipe_ends_dump_quietly(self):
        # without --once: the first line the reader cannot take ends the loop
        put(self.tmp, "xdg/manta-monitor/settings.json", "{}")
        err, slept = io.StringIO(), []
        with mock.patch.object(cli.time, "sleep", slept.append), \
                contextlib.redirect_stdout(ClosedPipe()), contextlib.redirect_stderr(err):
            code = cli.main(["--sim", "--dump"])
        self.assertEqual((code, slept, err.getvalue()), (0, [1.0], ""))


@unittest.skipUnless(os.name == "posix", "a POSIX pipe: Windows reports a closed pipe as EINVAL, not EPIPE")
class TestClosedPipeProcess(TreeCase):
    """The real process, as `manta-monitor --dump | head -n 1` runs it.

    Catching BrokenPipeError in the loop is not the whole job: Python flushes
    stdout again at shutdown, and if that flush hits the closed pipe too the
    process prints "Exception ignored on flushing sys.stdout" and exits 120.
    Only a real pipe and a real interpreter exit show that.
    """

    def setUp(self):
        super().setUp()
        self.env = dict(os.environ, XDG_CONFIG_HOME=os.path.join(self.tmp, "xdg"),
                        XDG_CACHE_HOME=os.path.join(self.tmp, "cache"))

    def spawn(self, *argv, stdout, stderr=subprocess.PIPE):
        p = subprocess.Popen([sys.executable, "-B", LAUNCHER] + list(argv), env=self.env,
                             stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr)
        self.addCleanup(self.reap, p)                   # --dump never ends on its own
        return p

    @staticmethod
    def reap(p):
        if p.poll() is None:
            p.kill()
        p.wait()
        for f in (p.stdout, p.stderr):
            if f:
                f.close()

    def finish(self, p):
        out, err = p.communicate(timeout=60)
        self.out = (out or b"").decode("utf-8", "replace")
        return p.returncode, (err or b"").decode("utf-8", "replace")

    def test_dump_into_head(self):
        p = self.spawn("--sim", "--dump", stdout=subprocess.PIPE)
        try:
            first = p.stdout.readline()                 # head -n 1 ...
        finally:
            p.stdout.close()                            # ... then exits
        self.assertIn("gpuSel", json.loads(first.decode("utf-8")))
        # the next poll's line hits the closed pipe: exit 0, and stderr has
        # the first poll's frame line and nothing else ("Exception ignored")
        code, err = self.finish(p)
        self.assertEqual(code, 0)
        self.assertRegex(err, r"^frame: f1 01 01( [0-9a-f]{2}){7}\n$")

    def test_dump_with_stderr_closed(self):
        # 2> a reader that has gone: the frame line is lost, the JSON is not
        w = self.closed_pipe()
        try:
            p = self.spawn("--sim", "--dump", "--once", stdout=subprocess.PIPE, stderr=w)
        finally:
            os.close(w)
        self.assertEqual(self.finish(p), (0, ""))
        self.assertIn("gpuSel", json.loads(self.out))

    def closed_pipe(self):
        r, w = os.pipe()
        os.close(r)                                     # the reader is gone before a line is written
        return w

    def test_conformance_keeps_its_verdict(self):
        good = os.path.join(REPO, "protocol", "test-vectors.json")
        bad = put(self.tmp, "bad.json", '{"vectors": []}')
        for path, want in ((good, 0), (bad, 1)):
            with self.subTest(path=path):
                w = self.closed_pipe()
                try:
                    p = self.spawn("--conformance", path, stdout=w)
                finally:
                    os.close(w)
                self.assertEqual(self.finish(p), (want, ""))


class TestConformanceCli(TreeCase):
    def run_cli(self, *argv):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = cli.main(list(argv))
        return code, out.getvalue()

    def test_golden_file_passes(self):
        code, text = self.run_cli("--conformance", os.path.join(REPO, "protocol", "test-vectors.json"))
        self.assertEqual(code, 0)
        self.assertRegex(text.splitlines()[-1], r"^protocol conformance passed: ([1-9]\d*)/\1$")

    def test_nothing_to_check_exits_1(self):
        empty = put(self.tmp, "empty.json", '{"vectors": []}')
        for path in (empty, os.path.join(self.tmp, "missing.json"), ""):
            with self.subTest(path=path):
                code, text = self.run_cli("--conformance", path)
                self.assertEqual(code, 1)
                self.assertIn("  FAIL vectors file read", text)
