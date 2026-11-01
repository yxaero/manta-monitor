"""Settings file: defaults, nested merge, corruption, atomic writes, autostart."""
import json
import os

from manta_monitor import settings as cfg
from .fake import TreeCase, put


class TestSettings(TreeCase):
    def path(self):
        return os.path.join(self.tmp, "cfg", "settings.json")

    def test_defaults_match_the_other_hosts(self):
        s = cfg.Settings(self.path(), log=lambda m: None)
        d = s.all()
        self.assertEqual((d["mode"], d["pollMs"], d["send"], d["launchAtLogin"]), ("compact", 1000, False, False))
        self.assertEqual(d["theme"], {"base": "oceanic", "accent": "lime"})
        self.assertEqual(d["menubar"], {"metrics": ["cpu"], "graph": "levels", "text": True, "ticks": True})
        self.assertEqual(d["panel"], {"pinned": False})
        for k in ("mantaVid", "mantaPid", "mantaGpu"):
            self.assertIn(k, d)
            self.assertIsNone(d[k])
        self.assertNotIn("gpuOverride", d)
        self.assertFalse(os.path.exists(self.path()))          # reading never writes

    def test_nested_merge_and_round_trip(self):
        put(self.tmp, "cfg/settings.json", json.dumps({"theme": {"accent": "red"}, "pollMs": 2000,
                                                        "mantaGpu": {"id": "pci-0000:01:00.0", "name": "X"}}))
        s = cfg.Settings(self.path(), log=lambda m: None)
        self.assertEqual(s.get("theme"), {"base": "oceanic", "accent": "red"})
        self.assertEqual(s.get("mantaGpu"), {"id": "pci-0000:01:00.0", "name": "X"})
        s.set("mantaGpu", None)
        with open(self.path()) as f:
            saved = json.load(f)
        self.assertIsNone(saved["mantaGpu"])
        self.assertEqual(saved["pollMs"], 2000)
        self.assertFalse(os.path.exists(self.path() + ".tmp"))

    def test_corrupt_file_is_kept(self):
        put(self.tmp, "cfg/settings.json", '{"theme": {"base": "bl')
        msgs = []
        s = cfg.Settings(self.path(), log=msgs.append)
        self.assertEqual(s.get("mode"), "compact")
        self.assertTrue(os.path.exists(self.path() + ".corrupt"))
        self.assertTrue(msgs)

    def test_utf8_bom_is_valid_json_not_corrupt(self):
        # Notepad "UTF-8 with BOM" / PowerShell 5.1 Set-Content -Encoding UTF8.
        # The Windows and Mac hosts read past the BOM; so must this one.
        body = {"mantaGpu": {"id": "pci-0000:00:02.0", "name": "Simulated UHD Graphics 770"},
                "pollMs": 2000, "mode": "full", "theme": {"base": "white", "accent": "orange"}}
        put(self.tmp, "cfg/settings.json", b"\xef\xbb\xbf" + json.dumps(body).encode("utf-8"))
        msgs = []
        s = cfg.Settings(self.path(), log=msgs.append)
        self.assertEqual(msgs, [])
        self.assertEqual(s.get("mantaGpu"), body["mantaGpu"])
        self.assertEqual((s.get("pollMs"), s.get("mode"), s.get("theme")), (2000, "full", body["theme"]))
        self.assertFalse(os.path.exists(self.path() + ".corrupt"))
        s.set("send", True)                                     # the next toggle keeps them
        with open(self.path(), "rb") as f:
            raw = f.read()
        self.assertFalse(raw.startswith(b"\xef\xbb\xbf"))      # written back as plain utf-8
        saved = json.loads(raw.decode("utf-8"))
        self.assertEqual((saved["mantaGpu"], saved["pollMs"], saved["send"]), (body["mantaGpu"], 2000, True))

    def test_nested_key_that_is_not_an_object_keeps_the_default(self):
        # "theme": "white" copied over the default stopped the GTK host in
        # startup with a blank window (AttributeError in _apply_background).
        for theme, menubar, panel in (("white", 5, "pinned"), (["white"], "cpu", [1, 2]),
                                      (True, ["cpu"], 3.5)):
            with self.subTest(theme=theme):
                put(self.tmp, "cfg/settings.json", json.dumps(
                    {"theme": theme, "menubar": menubar, "panel": panel, "pollMs": 2000}))
                msgs = []
                s = cfg.Settings(self.path(), log=msgs.append)
                self.assertEqual(s.get("theme"), cfg.DEFAULTS["theme"])
                self.assertEqual(s.get("menubar"), cfg.DEFAULTS["menubar"])
                self.assertEqual(s.get("panel"), cfg.DEFAULTS["panel"])
                self.assertEqual(s.get("pollMs"), 2000)                  # the rest still loads
                self.assertEqual(len(msgs), 3)
                self.assertRegex(msgs[0], r'"theme" is an? \w+, not an object')
                self.assertFalse(os.path.exists(self.path() + ".corrupt"))
        put(self.tmp, "cfg/settings.json", json.dumps({"theme": None, "menubar": None}))
        msgs = []
        s = cfg.Settings(self.path(), log=msgs.append)
        self.assertEqual((s.get("theme"), s.get("menubar")), (cfg.DEFAULTS["theme"], cfg.DEFAULTS["menubar"]))
        self.assertEqual(msgs, [])

    def test_nested_field_of_the_wrong_type_keeps_its_default(self):
        put(self.tmp, "cfg/settings.json", json.dumps({
            "theme": {"base": ["white"], "accent": "red"},
            "menubar": {"metrics": "cpu", "text": False, "graph": 3},
            "panel": {"pinned": True, "x": 10, "y": 20}}))
        msgs = []
        s = cfg.Settings(self.path(), log=msgs.append)
        self.assertEqual(s.get("theme"), {"base": "oceanic", "accent": "red"})
        self.assertEqual(s.get("menubar"), {"metrics": ["cpu"], "graph": "levels", "text": False, "ticks": True})
        self.assertEqual(s.get("panel"), {"pinned": True, "x": 10, "y": 20})   # no default for x/y: kept
        self.assertEqual(len(msgs), 3)
        self.assertTrue(any('"theme.base" is an array, not a string' in m for m in msgs), msgs)

    # Windows ProtocolCheck.CheckPollMs's table (Settings.PollMs), as JSON
    # text, so the three hosts read a hand-edited pollMs the same way. Then
    # the strings float() takes but .NET's double.TryParse and Swift's
    # Double(String) do not.
    POLL_TABLE = (
        ("1000", 1000), ("2000", 2000), ("2000.7", 2000), ('"2000"', 2000), ('" 500 "', 500),
        ("250", 250), ("5000", 5000), ("10", 250), ("1", 250), ("0", 250), ("-5", 250),
        ("99999", 5000), ("3600000", 5000), ("99999999999", 5000), ("1e30", 5000),
        ('"1e3"', 1000), ('"fast"', None), ('""', None), ("true", None), ("false", None),
        ("[1000]", None), ("{}", None), ("null", None), ('"NaN"', None), ('"Infinity"', None),
        # Linux additions
        ('"2000.7"', 2000), ('"+2e3"', 2000), ('".5e4"', 5000), ('"-1"', 250), ("1e400", None),
        ('"1e400"', None), ('"1_000"', None), ('"inf"', None), ('"nan"', None),
        ('"\\uff12\\uff10\\uff10\\uff10"', None), ('"0x10"', None), ('"2000ms"', None),
    )

    def test_poll_rate_parse(self):
        # One parser for the GUI and --dump (a hand-edited value the GUI ran
        # with used to crash --dump with a traceback).
        for text, ms in self.POLL_TABLE:
            value = json.loads('{"p": %s}' % text)["p"]
            with self.subTest(json=text):
                self.assertEqual(cfg.poll_ms(value), ms)
                self.assertIs(type(cfg.poll_ms(value)), type(ms))     # an int, never 2000.0
                self.assertEqual(cfg.poll_seconds(value), (1000 if ms is None else ms) / 1000.0)
        for value in (float("inf"), float("nan"), True):
            self.assertIsNone(cfg.poll_ms(value))

    def test_hand_edited_poll_rate_is_normalised_at_load(self):
        # init.settings is settings.all(), and the panel lights a POLL RATE
        # button only when its data-ms === init.settings.pollMs: kept as
        # saved, "2000" polled every 2 s with no button lit.
        for text, ms in self.POLL_TABLE:
            with self.subTest(json=text):
                put(self.tmp, "cfg/settings.json", '{"pollMs": %s, "mode": "full"}' % text)
                msgs = []
                s = cfg.Settings(self.path(), log=msgs.append)
                want = 1000 if ms is None else ms
                self.assertIs(type(s.all()["pollMs"]), int)
                self.assertEqual(s.all()["pollMs"], want)
                self.assertEqual(s.get("mode"), "full")                 # the rest still loads
                if text == str(want):
                    self.assertEqual(msgs, [])                           # already right: quiet
                else:
                    self.assertEqual(len(msgs), 1, msgs)
                    self.assertIn("pollMs %s " % json.dumps(json.loads(text)), msgs[0])
                    self.assertRegex(msgs[0], r"using %d$|read as %d ms$" % (want, want))
                self.assertFalse(os.path.exists(self.path() + ".corrupt"))
        put(self.tmp, "cfg/settings.json", '{"pollMs": "fast"}')
        msgs = []
        cfg.Settings(self.path(), log=msgs.append)
        self.assertEqual(msgs, ['settings: pollMs "fast" is not a number of milliseconds, using 1000'])
        put(self.tmp, "cfg/settings.json", '{"pollMs": 10}')
        msgs = []
        cfg.Settings(self.path(), log=msgs.append)
        self.assertEqual(msgs, ["settings: pollMs 10 is outside 250..5000 ms, using 250"])
        put(self.tmp, "cfg/settings.json", '{"pollMs": "2000"}')
        msgs = []
        cfg.Settings(self.path(), log=msgs.append)
        self.assertEqual(msgs, ['settings: pollMs "2000" read as 2000 ms'])

    def test_normalised_poll_rate_is_written_only_by_the_next_save(self):
        put(self.tmp, "cfg/settings.json", '{"pollMs": "2000"}')
        s = cfg.Settings(self.path(), log=lambda m: None)
        with open(self.path()) as f:
            self.assertEqual(json.load(f)["pollMs"], "2000")            # loading never writes
        s.set("mode", "full")
        with open(self.path()) as f:
            self.assertEqual(json.load(f)["pollMs"], 2000)
        put(self.tmp, "cfg/settings.json", '{"pollMs": "2000"}')
        s = cfg.Settings(self.path(), persist=False, log=lambda m: None)   # --shot / --dump
        s.set("mode", "full")
        with open(self.path()) as f:
            self.assertEqual(json.load(f)["pollMs"], "2000")

    def test_read_only_never_writes(self):
        s = cfg.Settings(self.path(), persist=False, log=lambda m: None)
        s.set("mode", "full")
        self.assertEqual(s.get("mode"), "full")
        self.assertFalse(os.path.exists(self.path()))


class TestAutostart(TreeCase):
    def test_write_and_remove(self):
        path = os.path.join(self.tmp, "autostart", "manta-monitor.desktop")
        self.assertFalse(cfg.get_launch_at_login(path))
        cfg.set_launch_at_login(True, path, argv=["/home/a b/.local/bin/manta-monitor"], icon="/x/icon.png")
        with open(path) as f:
            text = f.read()
        self.assertIn('Exec="/home/a b/.local/bin/manta-monitor" --hidden\n', text)
        self.assertIn("Icon=/x/icon.png\n", text)
        self.assertTrue(cfg.get_launch_at_login(path))
        cfg.set_launch_at_login(False, path)
        self.assertFalse(os.path.exists(path))
        cfg.set_launch_at_login(False, path)                    # idempotent

    def test_quote(self):
        self.assertEqual(cfg._desktop_quote("/usr/bin/x"), "/usr/bin/x")
        self.assertEqual(cfg._desktop_quote('/a "b"/$x'), '"/a \\"b\\"/\\$x"')

    def test_xdg_dirs(self):
        old = {k: os.environ.get(k) for k in ("XDG_CONFIG_HOME", "XDG_CACHE_HOME")}
        os.environ["XDG_CONFIG_HOME"] = os.path.join(self.tmp, "xdg")
        os.environ["XDG_CACHE_HOME"] = os.path.join(self.tmp, "cache")
        try:
            self.assertEqual(cfg.config_dir(), os.path.join(self.tmp, "xdg", "manta-monitor"))
            self.assertEqual(cfg.autostart_file(),
                             os.path.join(self.tmp, "xdg", "autostart", "manta-monitor.desktop"))
            self.assertEqual(cfg.cache_dir(), os.path.join(self.tmp, "cache", "manta-monitor"))
            # web storage beside the settings - never in ~/.local/share/manta-monitor,
            # which install.sh replaces wholesale on every reinstall
            self.assertEqual(cfg.webkit_data_dir(), os.path.join(self.tmp, "xdg", "manta-monitor", "webkit"))
        finally:
            for k, v in old.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v
