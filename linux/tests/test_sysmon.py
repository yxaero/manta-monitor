"""The encoder against protocol/test-vectors.json - the same golden file the
JS, C#, Swift and Deck encoders are held to."""
import json
import os
import tempfile
import unittest

from manta_monitor import sysmon
from .fake import REPO

VECTORS = os.path.join(REPO, "protocol", "test-vectors.json")


class TestVectors(unittest.TestCase):
    def test_every_vector(self):
        with open(VECTORS, encoding="utf-8") as f:
            vectors = json.load(f)["vectors"]
        self.assertGreater(len(vectors), 5)
        for v in vectors:
            with self.subTest(v["name"]):
                buf = sysmon.encode_sysmon(v["snapshot"])
                self.assertEqual(len(buf), 64)
                self.assertEqual(buf[:10].hex(" "), v["expect"])
                self.assertFalse(any(buf[10:]))

    def test_conformance_runner(self):
        lines = []
        self.assertEqual(sysmon.conformance(VECTORS, out=lines.append), 0)
        self.assertTrue(lines[-1].startswith("protocol conformance passed"))

    def test_bom_vectors_file_passes(self):
        with open(VECTORS, "rb") as f:
            raw = f.read()
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "v.json")
            with open(path, "wb") as f:
                f.write(b"\xef\xbb\xbf" + raw)
            lines = []
            self.assertEqual(sysmon.conformance(path, out=lines.append), 0)
            self.assertEqual(lines[-1], "protocol conformance passed: %d/%d" % (len(lines) - 2, len(lines) - 2))

    def test_nothing_checked_is_not_a_pass(self):
        """The macOS runner's rules (main.swift runConformance): every way of
        checking nothing is a FAIL line and a non-zero count, not 0/0 or a
        traceback - CI and build.sh rely on this runner. `expect` is exactly
        the first 10 bytes: a right prefix that is shorter or longer fails."""
        good = {"name": "nominal", "snapshot": {"cpu": {"load": 42}}, "expect": "f1 01 01 2a 00 00 00 00 00 00"}
        cases = {
            "missing": (None, "no such file"),
            "dir": ("<dir>", "cannot be read"),
            "bad-json": ('{"vectors": [', "not valid JSON"),
            "not-utf8": (b'{"vectors": ["\xff"]}', "not valid JSON"),
            "array": ("[1, 2]", 'no "vectors" array'),
            "no-vectors": ('{"nope": 1}', 'no "vectors" array'),
            "vectors-null": ('{"vectors": null}', 'no "vectors" array'),
            "vectors-object": ('{"vectors": {"a": 1}}', 'no "vectors" array'),
            "empty": ('{"vectors": []}', '"vectors" array is empty'),
            "empty-expect": ({"vectors": [dict(good, expect="")]}, "malformed vector"),
            "blank-expect": ({"vectors": [dict(good, expect="   ")]}, "malformed vector"),
            "no-expect": ({"vectors": [{"name": "x", "snapshot": {}}]}, "malformed vector"),
            "expect-not-str": ({"vectors": [dict(good, expect=["f1"])]}, "malformed vector"),
            "65-bytes": ({"vectors": [dict(good, expect=" ".join(["00"] * 65))]}, "expect lists 65 bytes"),
            "4-bytes": ({"vectors": [dict(good, expect="f1 01 01 2a")]}, "expect lists 4 bytes"),
            "9-bytes": ({"vectors": [dict(good, expect="f1 01 01 2a 00 00 00 00 00")]}, "expect lists 9 bytes"),
            "11-bytes": ({"vectors": [dict(good, expect="f1 01 01 2a 00 00 00 00 00 00 00")]},
                         "expect lists 11 bytes"),
            "no-snapshot": ({"vectors": [{"name": "x", "expect": "f1 01 01"}]}, "malformed vector"),
            "snapshot-null": ({"vectors": [dict(good, snapshot=None)]}, "malformed vector"),
            "not-an-object": ({"vectors": ["f1 01 01"]}, "vector #0"),
            "wrong-bytes": ({"vectors": [dict(good, expect="f1 01 01 2b 00 00 00 00 00 00")]},
                            "want f1 01 01 2b"),
        }
        with tempfile.TemporaryDirectory() as tmp:
            for name, (body, reason) in cases.items():
                with self.subTest(name):
                    path = os.path.join(tmp, name + ".json")
                    if body == "<dir>":
                        path = tmp
                    elif body is not None:
                        data = body if isinstance(body, bytes) else (
                            body if isinstance(body, str) else json.dumps(body)).encode("utf-8")
                        with open(path, "wb") as f:
                            f.write(data)
                    lines = []
                    self.assertGreater(sysmon.conformance(path, out=lines.append), 0)
                    text = "\n".join(lines)
                    self.assertIn("FAIL", text)
                    self.assertIn(reason, text)
                    self.assertTrue(lines[-1].startswith("protocol conformance FAILED"), lines[-1])
            for path in (None, ""):
                lines = []
                self.assertEqual(sysmon.conformance(path, out=lines.append), 1)
                self.assertIn("no path given", lines[0])
            # one good vector beside a malformed one still fails the run
            path = os.path.join(tmp, "mixed.json")
            with open(path, "w", encoding="utf-8") as f:
                json.dump({"vectors": [good, dict(good, name="bad", expect="")]}, f)
            lines = []
            self.assertEqual(sysmon.conformance(path, out=lines.append), 1)
            self.assertEqual(lines[0], "  ok   nominal")
            self.assertEqual(lines[-1], "protocol conformance FAILED: 1 of 2")

    def test_half_up_not_bankers(self):
        self.assertEqual([sysmon.clamp_byte(x) for x in (42.5, 43.5, 0.5, -0.4, 255.4, 1e9, float("nan"))],
                         [43, 44, 1, 0, 255, 255, 0])

    def test_broken_snapshot_is_zeros_not_an_exception(self):
        for s in (None, {}, {"cpu": None, "gpu": "x"}, {"mem": {"used": None, "total": 8}}):
            self.assertEqual(sysmon.encode_sysmon(s)[:10].hex(" "), "f1 01 01 00 00 00 00 00 00 00")
