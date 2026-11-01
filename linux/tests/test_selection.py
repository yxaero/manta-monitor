"""The mantaGpu resolution rule, protocol/gpus.md "Setting" steps 1-5."""
import json
import os
import tempfile
import unittest

from manta_monitor import gpus
from .fake import REPO

# Shared with the Windows, macOS and JavaScript resolvers. Every tree that has
# these tests has protocol/ too: the release tarball carries neither (see
# linux/build.sh), so a missing file here is a broken checkout, not a release.
VECTORS = os.path.join(REPO, "protocol", "gpu-selection-vectors.json")


def golden_cases(path):
    """The "cases" array of a gpu-selection vectors file.

    gpus.md: a missing or unreadable file, or a missing or empty "cases"
    array, fails every runner. Each of those raises AssertionError here, so
    test_golden_vectors fails - never skips, never passes having run the loop
    zero times - and the linux-host CI job goes red instead of green.
    """
    try:
        with open(path, encoding="utf-8-sig") as f:
            doc = json.load(f)
    except FileNotFoundError:
        raise AssertionError("%s: no such file - the golden mantaGpu cases were not checked" % path)
    except (OSError, ValueError) as e:      # a directory, no permission, not UTF-8, not JSON
        raise AssertionError("%s cannot be read as JSON (%s) - the golden mantaGpu cases were not checked"
                             % (path, e))
    cases = doc.get("cases") if isinstance(doc, dict) else None
    if not isinstance(cases, list):
        raise AssertionError('%s has no "cases" array' % path)
    if not cases:
        raise AssertionError('%s: "cases" array is empty - no golden cases checked' % path)
    return cases


def gpu(gid, name, load=None, power=None):
    g = dict(gpus.NULL_GPU)
    g.update(id=gid, name=name, vendor="nvidia", integrated=False, load=load, power=power)
    return g


TWINS = [gpu("pci-0000:01:00.0", "NVIDIA GeForce RTX 3090", 10),
         gpu("pci-0000:02:00.0", "NVIDIA GeForce RTX 3090", 20)]
MIXED = [gpu("pci-0000:00:02.0", "Intel UHD Graphics 770", 1),
         gpu("pci-0000:03:00.0", "AMD Radeon RX 7800 XT", 2, power=150.0)]


def snap():
    return {"host": {"name": "box", "gpuName": "stale name from startup"}, "power": {"cpu": 1.0, "gpu": None}}


class TestResolve(unittest.TestCase):
    def test_1_auto_sends_the_first(self):
        for choice in (None, {}, "not a dict", {"id": None, "name": None}):
            i, sel = gpus.resolve(MIXED, choice)
            self.assertEqual((i, sel), (0, {"index": 0, "id": "pci-0000:00:02.0", "auto": True, "missing": False}))

    def test_2_id_wins(self):
        i, sel = gpus.resolve(TWINS, {"id": "pci-0000:02:00.0", "name": "NVIDIA GeForce RTX 3090"})
        self.assertEqual((i, sel["id"], sel["auto"], sel["missing"]), (1, "pci-0000:02:00.0", False, False))

    def test_2_id_alone_is_not_trusted(self):
        # the chosen RX 7800 XT was pulled and the 3090 now sits in its slot:
        # same PCI address, different card - not the user's choice
        swapped = [MIXED[0], gpu("pci-0000:03:00.0", "NVIDIA GeForce RTX 3090", 5)]
        i, sel = gpus.resolve(swapped, {"id": "pci-0000:03:00.0", "name": "AMD Radeon RX 7800 XT"})
        self.assertEqual((i, sel["auto"], sel["missing"]), (0, False, True))
        # cards swapped slots: the name finds the chosen card in its new slot
        moved = [MIXED[0], gpu("pci-0000:03:00.0", "NVIDIA GeForce RTX 3090"),
                 gpu("pci-0000:04:00.0", "AMD Radeon RX 7800 XT")]
        i, sel = gpus.resolve(moved, {"id": "pci-0000:03:00.0", "name": "AMD Radeon RX 7800 XT"})
        self.assertEqual((i, sel["missing"]), (2, False))
        # a saved id with no name still matches by id
        i, sel = gpus.resolve(MIXED, {"id": "pci-0000:03:00.0", "name": None})
        self.assertEqual((i, sel["missing"]), (1, False))

    def test_3_unique_name_when_the_id_moved(self):
        # card moved to another slot: new PCI address, same model
        i, sel = gpus.resolve(MIXED, {"id": "pci-0000:04:00.0", "name": "AMD Radeon RX 7800 XT"})
        self.assertEqual((i, sel["missing"]), (1, False))
        i, sel = gpus.resolve(MIXED, {"id": None, "name": "AMD Radeon RX 7800 XT"})
        self.assertEqual((i, sel["missing"]), (1, False))

    def test_3_identical_names_cannot_be_told_apart(self):
        i, sel = gpus.resolve(TWINS, {"id": "pci-0000:09:00.0", "name": "NVIDIA GeForce RTX 3090"})
        self.assertEqual((i, sel["auto"], sel["missing"]), (0, False, True))

    def test_4_missing_falls_back_to_first(self):
        i, sel = gpus.resolve(MIXED, {"id": "pci-0000:05:00.0", "name": "Gone GPU"})
        self.assertEqual(sel, {"index": 0, "id": "pci-0000:00:02.0", "auto": False, "missing": True})

    def test_5_no_gpus(self):
        i, sel = gpus.resolve([], None)
        self.assertEqual((i, sel), (-1, {"index": -1, "id": None, "auto": True, "missing": False}))
        i, sel = gpus.resolve([], {"id": "pci-0000:01:00.0", "name": "x"})
        self.assertEqual((i, sel["auto"], sel["id"]), (-1, False, None))

    def test_golden_vectors(self):
        # No skip: a renamed, deleted, unreadable or emptied golden file fails
        # (golden_cases), so the resolver is never silently left unchecked.
        for c in golden_cases(VECTORS):
            with self.subTest(c["name"]):
                # the id a string, the name a string or null (a GPU with no name)
                for p in c["gpus"]:
                    self.assertTrue(isinstance(p, list) and len(p) == 2 and isinstance(p[0], str)
                                    and (p[1] is None or isinstance(p[1], str)),
                                    "%r is not an [id, name] pair" % (p,))
                lst = [{"id": gid, "name": name} for gid, name in c["gpus"]]
                i, sel = gpus.resolve(lst, c["choice"])
                self.assertEqual(sel, c["expect"])
                self.assertEqual(i, c["expect"]["index"])

    def test_nothing_checked_is_not_a_pass(self):
        """Every way of checking nothing fails test_golden_vectors."""
        bad = {
            "missing": (None, "no such file"),
            "dir": ("<dir>", "cannot be read"),
            "bad-json": ('{"cases": [', "cannot be read"),
            "not-utf8": (b'{"cases": ["\xff"]}', "cannot be read"),
            "array": ("[1, 2]", 'no "cases" array'),
            "no-cases": ('{"nope": 1}', 'no "cases" array'),
            "cases-null": ('{"cases": null}', 'no "cases" array'),
            "cases-object": ('{"cases": {"a": 1}}', 'no "cases" array'),
            "empty": ('{"cases": []}', '"cases" array is empty'),
        }
        with tempfile.TemporaryDirectory() as tmp:
            for name, (body, reason) in bad.items():
                with self.subTest(name):
                    path = os.path.join(tmp, name + ".json")
                    if body == "<dir>":
                        path = tmp
                    elif body is not None:
                        with open(path, "wb") as f:
                            f.write(body if isinstance(body, bytes) else body.encode("utf-8"))
                    with self.assertRaises(AssertionError) as cm:
                        golden_cases(path)
                    self.assertIn(reason, str(cm.exception))
            # a BOM is not a reason to fail: a file with one still loads its cases
            one = {"name": "auto", "gpus": [["a", "A"]], "choice": None,
                   "expect": {"index": 0, "id": "a", "auto": True, "missing": False}}
            path = os.path.join(tmp, "bom.json")
            with open(path, "wb") as f:
                f.write(b"\xef\xbb\xbf" + json.dumps({"cases": [one]}).encode("utf-8"))
            self.assertEqual(golden_cases(path), [one])


class TestApply(unittest.TestCase):
    def test_fields_follow_the_selection(self):
        s = gpus.apply_selection(snap(), MIXED, {"id": "pci-0000:03:00.0", "name": "AMD Radeon RX 7800 XT"})
        self.assertIs(s["gpus"], MIXED)
        self.assertEqual(s["gpu"], MIXED[1])
        self.assertIsNot(s["gpu"], MIXED[1])            # a copy: editing one never edits the list
        self.assertEqual(s["host"]["gpuName"], "AMD Radeon RX 7800 XT")
        self.assertEqual(s["power"]["gpu"], 150.0)
        self.assertEqual(s["gpuSel"]["index"], 1)

    def test_gpu_name_recomputed_every_poll(self):
        s = snap()
        gpus.apply_selection(s, MIXED, None)
        self.assertEqual(s["host"]["gpuName"], "Intel UHD Graphics 770")
        gpus.apply_selection(s, MIXED, {"id": "pci-0000:03:00.0", "name": None})
        self.assertEqual(s["host"]["gpuName"], "AMD Radeon RX 7800 XT")

    def test_empty_is_all_null(self):
        s = gpus.apply_selection(snap(), [], {"id": "x", "name": "y"})
        self.assertEqual(s["gpus"], [])
        self.assertTrue(all(v is None for v in s["gpu"].values()))
        self.assertEqual(set(s["gpu"]), set(gpus.NULL_GPU))
        self.assertIsNone(s["host"]["gpuName"])
        self.assertEqual(s["gpuSel"]["index"], -1)

    def test_the_encoder_reads_the_sent_gpu(self):
        from manta_monitor.sysmon import encode_sysmon
        s = gpus.apply_selection(snap(), MIXED, {"id": "pci-0000:03:00.0", "name": None})
        self.assertEqual(encode_sysmon(s)[4], 2)        # gpu% of the AMD card, not gpus[0]
        gpus.apply_selection(s, MIXED, None)
        self.assertEqual(encode_sysmon(s)[4], 1)

    def test_normalize_choice(self):
        n = gpus.normalize_choice
        self.assertIsNone(n(None))
        self.assertIsNone(n({"id": "", "name": ""}))
        self.assertEqual(n({"id": "a", "name": "b", "extra": 1}), {"id": "a", "name": "b"})
        self.assertEqual(n({"id": 5, "name": "b"}), {"id": None, "name": "b"})
