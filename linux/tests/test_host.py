"""GTK-free halves of the host: bridge, ui:// scheme, udev rule, tray text, sim."""
import json
import os
import re
import unittest

from manta_monitor import bridge, scheme, udev
from manta_monitor.app import (FILL_CSS, THEME_BG, menubar_prefs, page_zoom, pinned_position, theme_background,
                               tray_text, wait_for)
from manta_monitor.sim import MockSensors
from .fake import REPO, Clock, TreeCase, put


class TestBridge(unittest.TestCase):
    def setUp(self):
        self.js, self.sets, self.sizes = [], [], []
        self.b = bridge.Bridge(self.js.append, lambda: {"platform": "linux", "x": float("nan")},
                               lambda k, v: self.sets.append((k, v)) or {"ok": True},
                               self.sizes.append)

    def test_init_reply_matches_the_promise_id(self):
        self.b.handle({"id": 3, "method": "init", "args": []})
        self.assertEqual(self.js, ['window.__mantaReply(3, {"platform":"linux","x":null})'])

    def test_set_and_resize(self):
        self.b.handle({"id": 4, "method": "set", "args": ["mantaGpu", {"id": "a", "name": "b"}]})
        self.assertEqual(self.sets, [("mantaGpu", {"id": "a", "name": "b"})])
        self.assertEqual(self.js[-1], 'window.__mantaReply(4, {"ok":true})')
        self.b.handle({"id": 0, "method": "resize", "args": [512]})
        self.assertEqual(self.sizes, [512.0])

    def test_zoom(self):
        # The page's devicePixelRatio, which the host sizes the window by.
        zooms = []
        b = bridge.Bridge(self.js.append, dict, lambda k, v: {}, on_zoom=zooms.append)
        for m in ({"id": 0, "method": "zoom", "args": [1.25]}, {"id": 0, "method": "zoom", "args": [2]},
                  {"id": 0, "method": "zoom", "args": ["1.5"]}, {"id": 0, "method": "zoom", "args": [True]},
                  {"id": 0, "method": "zoom", "args": []}, {"id": 0, "method": "zoom"}):
            b.handle(m)
        self.assertEqual(zooms, [1.25, 2.0])
        self.assertEqual(self.js, [])                   # a message, not a call: nothing to reply to
        self.b.handle({"id": 0, "method": "zoom", "args": [1.5]})   # a host that does not listen
        self.assertIn("method: 'zoom', args: [dpr]", bridge.BRIDGE_JS)
        self.assertIn("addEventListener('resize', zoom)", bridge.BRIDGE_JS)
        # On a resize (a zoom change among them) the bridge has the panel
        # measure itself again, through panel.js's global reportHeight(); a
        # rename would silently leave the window a few px off.
        self.assertIn("window.reportHeight()", bridge.BRIDGE_JS)
        with open(os.path.join(REPO, "ui", "panel.js"), encoding="utf-8") as f:
            self.assertRegex(f.read(), r"(?m)^function reportHeight\(\)")

    def test_garbage_does_not_raise(self):
        for m in (None, {}, {"method": 5}, {"id": "x", "method": "set", "args": "no"}, {"id": 9, "method": "nope"}):
            self.b.handle(m)

    def test_emit(self):
        self.b.emit("sample", {"a": 1})
        self.assertEqual(self.js, [])                   # page has not asked for init: no bridge yet
        self.b.handle({"id": 1, "method": "init", "args": []})
        self.b.emit("sample", {"a": [1, float("inf")], "s": " "})
        self.assertEqual(self.js[-1], 'window.__mantaEmit("sample", {"a":[1,null],"s":"\\u2028"})')

    def test_bridge_js_exposes_the_preload_surface(self):
        with open(os.path.join(REPO, "src", "preload.js")) as f:
            preload = f.read()
        for name in ("getInit", "set", "resize", "onSample", "onLink", "onPlacement", "onSensorAccess"):
            self.assertIn(name + ":", preload)
            self.assertIn(name + ":", bridge.BRIDGE_JS)


class TestScheme(TreeCase):
    def test_resolve_stays_inside_ui(self):
        ui = os.path.join(self.tmp, "ui")
        put(self.tmp, "ui/index.html", "<html>")
        put(self.tmp, "ui/assets/manta-logo.png", b"\x89PNG")
        put(self.tmp, "secret.txt", "no")
        self.assertEqual(scheme.resolve(ui, "/index.html"), os.path.realpath(os.path.join(ui, "index.html")))
        self.assertEqual(scheme.resolve(ui, "/"), os.path.realpath(os.path.join(ui, "index.html")))
        self.assertTrue(scheme.resolve(ui, "/assets/manta-logo.png?v=1").endswith("manta-logo.png"))
        for bad in ("/../secret.txt", "/%2e%2e/secret.txt", "/assets/../../secret.txt", "/missing.css"):
            self.assertIsNone(scheme.resolve(ui, bad), bad)
        self.assertEqual(scheme.mime_type("a/b.woff2"), "font/woff2")
        self.assertEqual(scheme.mime_type("panel.JS"), "text/javascript")

    def test_real_ui_is_served(self):
        ui = os.path.join(REPO, "ui")
        for f in ("/index.html", "/panel.js", "/panel.css", "/assets/manta-logo.png", "/assets/fonts/fonts.css"):
            self.assertIsNotNone(scheme.resolve(ui, f), f)


class TestUdev(unittest.TestCase):
    def test_rules_from_the_device_table(self):
        with open(os.path.join(REPO, "protocol", "manta-devices.json"), encoding="utf-8") as f:
            text = udev.rules(json.load(f))
        lines = [l for l in text.splitlines() if l.startswith("SUBSYSTEM")]
        self.assertEqual(lines, [
            'SUBSYSTEM=="hidraw", ATTRS{idVendor}=="1a34", ATTRS{idProduct}=="%s", TAG+="uaccess", MODE="0660"' % p
            for p in ("0833", "0834", "0835", "0836")])


class TestTrayText(unittest.TestCase):
    def test_uses_the_sent_gpu(self):
        s = MockSensors().snapshot({"id": "pci-0000:00:02.0", "name": None})
        self.assertEqual(tray_text(s, ["gpu"]), "GPU -")             # the iGPU has no load reading
        s = MockSensors().snapshot(None)
        self.assertRegex(tray_text(s, ["cpu", "gpu", "ram", "temp"]), r"^CPU \d+%  GPU \d+%  RAM \d+%  \d+°C$")
        self.assertEqual(tray_text(None, ["cpu"]), "")


class TestFillCss(unittest.TestCase):
    def test_page_under_the_card_is_the_footers_colour(self):
        # At 200 % the card can end half a px above the window's bottom edge
        # (441.5 in 442). That device row is the page's, and has to be the
        # footer's colour: the web view's THEME_BG showed there as a line of
        # another colour under the card (D18).
        with open(os.path.join(REPO, "ui", "panel.css"), encoding="utf-8") as f:
            css = f.read()
        foot = re.search(r"\.foot\{[^}]*?background:var\((--[\w-]+)\)", css)
        self.assertIsNotNone(foot, ".foot has no background token")
        self.assertIn("html{background:var(%s)!important}" % foot.group(1), FILL_CSS)
        root = re.search(r":root\{[^}]*\}", css)
        self.assertIn(foot.group(1) + ":", root.group(0))         # a token the page defines up front


class TestSettingReaders(unittest.TestCase):
    """Startup and every poll read theme / menubar / panel. Whatever they
    hold, these return a usable value instead of raising - an exception in
    _apply_background left a blank window that never loaded the panel."""
    JUNK = (None, "white", ["white"], 5, True, {}, {"base": ["white"]}, {"metrics": 5, "text": "x"},
            {"pinned": True, "x": "1", "y": 2}, {"pinned": True, "x": True, "y": 2})

    def test_theme_background(self):
        self.assertEqual(theme_background({"base": "white", "accent": "red"}), THEME_BG["white"])
        self.assertEqual(theme_background({"base": "black"}), THEME_BG["black"])
        self.assertEqual(theme_background({"base": "mauve"}), THEME_BG["oceanic"])
        for v in self.JUNK:
            with self.subTest(v=v):
                self.assertEqual(theme_background(v), THEME_BG["oceanic"])

    def test_menubar_prefs(self):
        self.assertEqual(menubar_prefs({"metrics": ["gpu", "ram"], "text": True}), (True, ["gpu", "ram"]))
        self.assertEqual(menubar_prefs({"metrics": [], "text": False}), (False, ["cpu"]))
        for v in self.JUNK:
            with self.subTest(v=v):
                show, metrics = menubar_prefs(v)
                self.assertIsInstance(metrics, list)
                tray_text(MockSensors().snapshot(), metrics)            # does not raise
                self.assertIsInstance("gpu" in metrics, bool)

    def test_pinned_position(self):
        self.assertEqual(pinned_position({"pinned": True, "x": 10, "y": -20}), (10, -20))
        self.assertIsNone(pinned_position({"pinned": False, "x": 10, "y": 20}))
        for v in self.JUNK:
            with self.subTest(v=v):
                self.assertIsNone(pinned_position(v))


class TestHostWithJunkSettings(TreeCase):
    """The real Host methods, with GTK faked, on settings that skip the load-
    time check (data set directly - as a panel "set" could). Tray mode cannot
    run on the test boxes (no AppIndicator), so this is where its readers are
    covered: _tray_label raised on every poll before bridge.emit, freezing the
    panel; _restore_pin raised in startup."""

    class Rec:
        def __init__(self, **kw):
            self.__dict__.update(kw)
            self.calls = []

    def host(self, junk, visible):
        from manta_monitor import app, gpus
        from manta_monitor import settings as cfg
        h = app.Host.__new__(app.Host)
        h.settings = cfg.Settings(os.path.join(self.tmp, "none.json"), persist=False, log=lambda m: None)
        h.settings.data.update(junk)
        rec = self.Rec
        h.indicator = rec()
        h.indicator.set_label = lambda text, guide: h.indicator.calls.append(text)
        h.win = rec()
        h.win.get_visible = lambda: visible
        h.win.move = lambda x, y: h.win.calls.append((x, y))
        h.link = rec(armed=False, found=False)
        h.link.update = lambda snap: h.link.calls.append(snap)
        h.bridge = rec()
        h.bridge.emit = lambda name, data: h.bridge.calls.append(name)
        h.web = rec()
        h.web.set_background_color = lambda rgba: h.web.calls.append(rgba.s)
        h.shot_dir, h.tray, h.transparent, h.iconified, h.pinned = None, True, False, False, False
        h.latest, h.last_label, h.gpu_watch, h.placement = None, None, gpus.WATCH_ALL, None
        return h

    def test_readers_survive_junk(self):
        from manta_monitor import app, gpus

        class RGBA:
            def parse(self, s):
                self.s = s
                return True
        old = app.Gdk
        app.Gdk = type("Gdk", (), {"RGBA": RGBA})
        try:
            for junk in ({"theme": "white", "menubar": 5, "panel": "x"},
                         {"theme": ["white"], "menubar": {"metrics": 7, "text": True}, "panel": [1]},
                         {"theme": {"base": ["white"]}, "menubar": "gpu", "panel": {"pinned": True, "x": "1"}}):
                with self.subTest(junk=junk):
                    h = self.host(junk, visible=False)
                    h._apply_background()
                    self.assertEqual(h.web.calls, [THEME_BG["oceanic"]])
                    h._restore_pin()                                        # tray shape: reads panel
                    self.assertEqual((h.win.calls, h.pinned), ([], False))
                    snap = MockSensors().snapshot()
                    h._publish(snap)                                        # tray label + watch, every poll
                    self.assertRegex(h.indicator.calls[-1], r"^CPU \d+%$")
                    self.assertEqual(h.gpu_watch, gpus.WATCH_NONE)          # hidden, nothing needs the GPU
                    self.assertEqual(h.link.calls, [snap])
                    h.win.get_visible = lambda: True
                    h._publish(snap)
                    self.assertEqual(h.gpu_watch, gpus.WATCH_ALL)
                    self.assertEqual(h.bridge.calls, ["sample"])            # the panel is updated
            self.assertEqual(self.host({"pollMs": float("inf")}, True)._poll_s(), 1.0)
        finally:
            app.Gdk = old

    def test_init_settings_carry_the_poll_rate_the_sampler_uses(self):
        # panel.js lights a POLL RATE button only when +data-ms ===
        # init.settings.pollMs. A hand-edited "2000" sampled every 2 s but
        # reached the panel as a string, so no button was lit.
        import threading
        from manta_monitor import app
        from manta_monitor import settings as cfg
        old = os.environ.get("XDG_CONFIG_HOME")
        os.environ["XDG_CONFIG_HOME"] = os.path.join(self.tmp, "xdg")    # launchAtLogin is read
        logged = []
        old_log, app.log = app.log, logged.append
        try:
            for saved, ms in (('"2000"', 2000), ('"fast"', 1000), ("2000.0", 2000), ('" 500 "', 500),
                              ("10", 250), ("2000", 2000)):
                with self.subTest(saved=saved):
                    path = put(self.tmp, "s.json", '{"pollMs": %s}' % saved)
                    h = self.host({}, visible=True)
                    h.settings = cfg.Settings(path, persist=False, log=lambda m: None)
                    h.args = type("Args", (), {"sim": True})()
                    h.link.status = lambda: {"found": False}
                    js = []
                    bridge.Bridge(js.append, h._init_payload, h._on_set, lambda px: None).handle(
                        {"id": 1, "method": "init", "args": []})
                    init = json.loads(js[0][len("window.__mantaReply(1, "):-1])
                    self.assertEqual(init["settings"]["pollMs"], ms)
                    self.assertIs(type(init["settings"]["pollMs"]), int)
                    self.assertEqual(h._poll_s(), ms / 1000.0)              # the panel shows what runs
            # a set that is no number keeps the rate, and says so
            h.wake = threading.Event()
            h._on_set("pollMs", "fast")
            self.assertEqual((h.settings.get("pollMs"), h.wake.is_set()), (2000, False))
            self.assertEqual(logged, ["settings: ignored pollMs 'fast', not a number"])
            h._on_set("pollMs", 500)
            self.assertEqual((h.settings.get("pollMs"), h.wake.is_set()), (500, True))
        finally:
            app.log = old_log
            if old is None:
                os.environ.pop("XDG_CONFIG_HOME", None)
            else:
                os.environ["XDG_CONFIG_HOME"] = old


def _rect(x, y, w, h):
    return type("Rect", (), {"x": x, "y": y, "width": w, "height": h})()


class TestHostTiming(TreeCase):
    """Host state that has to follow something that changed under it: the
    GPU choice while a poll was running, the screen under an open panel."""
    Rec = TestHostWithJunkSettings.Rec
    host = TestHostWithJunkSettings.host
    IGPU = {"id": "pci-0000:00:02.0", "name": "Simulated UHD Graphics 770"}

    def test_a_poll_that_started_before_a_click_carries_the_new_choice(self):
        h = self.host({}, visible=True)
        sent = []
        h.bridge.emit = lambda name, data: sent.append(data["gpuSel"]["index"])
        h._publish(MockSensors().snapshot(None))                # AUTO: GPU 0
        stale = MockSensors().snapshot(h.settings.get("mantaGpu"))  # the sampler reads AUTO ...
        h._on_set("mantaGpu", dict(self.IGPU))                  # ... the user picks the iGPU ...
        h._publish(stale)                                       # ... and that poll lands after the click
        self.assertEqual(sent, [0, 1, 1])                       # the panel never goes back to GPU 0
        for snap in h.link.calls[1:]:                           # nor does the pad
            self.assertEqual((snap["gpuSel"]["index"], snap["gpuSel"]["auto"]), (1, False))
            self.assertEqual((snap["gpu"]["name"], snap["host"]["gpuName"]), (self.IGPU["name"],) * 2)
        self.assertEqual(h.latest["power"]["gpu"], None)        # the iGPU's, not the dGPU's
        h._on_set("mantaGpu", None)                             # and back to AUTO the same way
        h._publish(MockSensors().snapshot(dict(self.IGPU)))
        self.assertEqual(sent[-1], 0)
        self.assertTrue(h.latest["gpuSel"]["auto"])

    def screen_host(self, tray, wa):
        from manta_monitor import app
        h = self.host({}, visible=True)
        h.tray, h.notch, h.panel_h, h.panel_req, h.refit_id = tray, "top", 620, 620, 0
        h.sizes, h.pos = [], [0, 0]
        h.box = self.Rec()
        h.box.set_size = lambda w, hh: h.sizes.append((w, hh))
        h.win.get_position = lambda: tuple(h.pos)
        h.win.move = lambda x, y: h.pos.__setitem__(slice(None), [x, y])
        h.wa = wa
        h._workarea = lambda: h.wa
        timers = []
        glib = type("GLib", (), {"timeout_add": staticmethod(lambda ms, fn: timers.append(fn) or len(timers))})
        old, app.GLib = app.GLib, glib
        self.addCleanup(setattr, app, "GLib", old)
        return h, timers

    def test_full_panel_follows_a_screen_change(self):
        # Window shape (stock GNOME): FULL on a 1024-tall screen, then the
        # resolution drops to 600 and comes back.
        h, timers = self.screen_host(False, _rect(0, 0, 1280, 1024))
        h._on_resize(913)
        self.assertEqual((h.panel_h, h.sizes[-1]), (913, (416, 913)))
        h.wa = _rect(0, 0, 1280, 600)
        h._on_screen_changed(None)
        h._on_screen_changed(None)                              # size-changed + monitors-changed
        self.assertEqual((h.panel_h, h.sizes[-1]), (560, (416, 560)))
        self.assertEqual(len(timers), 1)                        # one re-check, not one per signal
        h.wa = _rect(0, 0, 1280, 572)                           # the WM's work area, a moment later
        self.assertFalse(timers[0]())
        self.assertEqual(h.panel_h, 532)
        h.wa = _rect(0, 0, 1280, 1024)
        h._on_screen_changed(None)
        self.assertEqual(h.panel_h, 913)                        # the page's request, not the old cap
        self.assertEqual(h.pos, [0, 0])                         # a plain window is left to the WM
        h.wa = _rect(0, 0, 1280, 1024)
        n = len(h.sizes)
        h._on_resize(465)                                       # COMPACT: under the cap, as asked
        self.assertEqual((h.panel_h, len(h.sizes)), (465, n + 1))

    def test_card_fills_the_window_unless_it_can_be_see_through(self):
        # On an opaque window .drop's margins and rounded corners are a frame
        # of theme colour round the card. Only a composited tray dropdown
        # (and --shot) keeps them; anything else gets the card edge to edge.
        from manta_monitor import app

        class Screen:
            def __init__(self, rgba, comp):
                self.rgba, self.comp = rgba, comp

            def get_rgba_visual(self):
                return object() if self.rgba else None

            def is_composited(self):
                return self.comp

            def get_resolution(self):
                return 96.0
        old = app.Gdk
        self.addCleanup(setattr, app, "Gdk", old)
        for tray, rgba, comp, shot, window, fill in (
                (True, True, True, None, False, False),         # composited tray: see-through
                (True, True, False, None, False, True),         # X without a compositor
                (True, False, True, None, False, True),         # no RGBA visual
                (False, True, True, None, False, True),         # a normal window
                (False, True, True, "/shots", False, False),    # --shot: the dropdown
                (False, True, True, "/shots", True, True)):     # --shot --window
            with self.subTest(tray=tray, rgba=rgba, comp=comp, shot=shot, window=window):
                screen = Screen(rgba, comp)
                app.Gdk = type("Gdk", (), {"Screen": type("S", (), {"get_default": staticmethod(lambda: screen)})})
                h, _ = self.screen_host(tray, _rect(0, 0, 1280, 1024))
                h.shot_dir, h.args = shot, type("Args", (), {"window": window})()
                h._choose_layout()
                self.assertEqual((h.fill, h.panel_w), (fill, 392 if fill else 416))
                if not shot:                                        # --shot sizes its own view
                    h._on_resize(465)
                    self.assertEqual(h.sizes[-1], (h.panel_w, 465))   # the window is the card's width

    def test_open_dropdown_stays_on_a_smaller_screen(self):
        # Tray shape, opened above a bottom panel on 1280x1024 (work area 994).
        h, _ = self.screen_host(True, _rect(0, 0, 1280, 994))
        h.notch = "bottom"
        h._on_resize(913)
        h.pos = [864, 994 - 913]
        h.wa = _rect(0, 0, 1024, 570)                           # 1024x600 with the same panel
        h._on_screen_changed(None)
        self.assertEqual(h.panel_h, 530)
        self.assertEqual(h.pos, [1024 - 416, 570 - 530])        # bottom on the panel, all of it on screen

    def test_dropdown_is_placed_with_the_height_it_will_have(self):
        # The screen shrank while the dropdown was hidden: the next "Show
        # panel" must not place it with the 913 px it had before.
        from manta_monitor import app
        h, _ = self.screen_host(True, _rect(0, 0, 1280, 994))
        h._on_resize(913)
        h.win.get_visible = lambda: False
        wa = _rect(0, 0, 1280, 570)
        mon = type("Mon", (), {"get_workarea": lambda self: wa})()
        ptr = type("Ptr", (), {"get_position": lambda self: (None, 1200, 590)})()
        seat = type("Seat", (), {"get_pointer": lambda self: ptr})()
        disp = type("Disp", (), {"get_monitor_at_point": lambda self, x, y: mon,
                                 "get_default_seat": lambda self: seat})()
        old, app.Gdk = app.Gdk, type("Gdk", (), {"Display": type("D", (), {"get_default": staticmethod(lambda: disp)})})
        try:
            h._place_near_pointer()
        finally:
            app.Gdk = old
        self.assertEqual(h.panel_h, 530)
        self.assertEqual((h.notch, h.pos), ("bottom", [1200 - 416 + 60, 570 - 530]))


class TestFontDpi(TreeCase):
    """WebKitGTK zooms the page by the desktop's font DPI / 96 (Xft.dpi: KDE
    and Xfce font scaling, GNOME Large Text). The panel asks for CSS px; the
    window is sized in GTK px. At 120 dpi a window of 392 x the page's height
    cut the card off on the right, Settings gear included, and at the bottom."""
    Rec = TestHostWithJunkSettings.Rec
    host = TestHostWithJunkSettings.host
    screen_host = TestHostTiming.screen_host

    def test_page_zoom(self):
        for res, z in ((96.0, 1.0), (120.0, 1.25), (144.0, 1.5), (192.0, 2.0), (72.0, 0.75), (110.0, 110 / 96.0),
                       (97.0, 1.0), (98.0, 98 / 96.0),        # WebKit leaves a zoom within 2 % alone
                       (-1.0, 1.0), (0, 1.0), (None, 1.0), ("x", 1.0), (float("nan"), 1.0), (float("inf"), 1.0)):
            with self.subTest(res=res):
                self.assertEqual(page_zoom(res), z)

    def dpi_host(self, res, tray, shot=None, window=False, scale=1):
        """A host whose screen has this font resolution (Gdk.Screen
        get_resolution), composited, on a 1920x1050 work area."""
        from manta_monitor import app
        screen = type("Screen", (), {"get_rgba_visual": lambda s: object(), "is_composited": lambda s: True,
                                     "get_resolution": lambda s: res})()
        old = app.Gdk
        self.addCleanup(setattr, app, "Gdk", old)
        app.Gdk = type("Gdk", (), {"Screen": type("S", (), {"get_default": staticmethod(lambda: screen)})})
        h, _ = self.screen_host(tray, _rect(0, 0, 1920, 1050))
        h.shot_dir, h.args = shot, type("Args", (), {"window": window})()
        h.web.get_scale_factor = lambda: scale
        h._choose_layout()
        return h

    def test_window_at_120_dpi(self):
        for tray, fill, w in ((False, True, 490), (True, False, 520)):
            with self.subTest(tray=tray):
                h = self.dpi_host(120.0, tray)
                self.assertEqual((h.fill, h.zoom, h.page_w, h.panel_w), (fill, 1.25, 392 if fill else 416, w))
                h._on_resize(442)                           # CSS px, as the page measures
                self.assertEqual((h.panel_h, h.sizes), (553, [(w, 553)]))     # 552.5, rounded up
                h._on_zoom(1.25)                            # the page's ratio agrees: nothing moves
                self.assertEqual(len(h.sizes), 1)
                h._on_resize(890)                           # FULL: 1112.5, capped to the work area less 40
                self.assertEqual(h.sizes[-1], (w, 1010))

    def test_widths_round_up(self):
        # 110 dpi: 392 * 1.1458 = 449.2. A 449 px window would cut 0.2 px off
        # the card; 450 holds it (FILL_CSS stretches the card the rest).
        h = self.dpi_host(110.0, False)
        self.assertEqual(h.panel_w, 450)
        self.assertIn("width:auto!important;min-width:392px!important", FILL_CSS)
        h = self.dpi_host(144.0, False)
        self.assertEqual(h.panel_w, 588)

    def test_font_dpi_changed_while_running(self):
        # GNOME Large Text switched on with the panel open: WebKit re-zooms the
        # page, and the bridge passes on the new devicePixelRatio.
        h = self.dpi_host(96.0, False)
        h._on_resize(442)
        self.assertEqual(h.sizes, [(392, 442)])
        h._on_zoom(1.25)
        self.assertEqual((h.zoom, h.sizes[-1]), (1.25, (490, 553)))
        h._on_zoom(1.0)
        self.assertEqual((h.zoom, h.sizes[-1]), (1.0, (392, 442)))

    def test_gdk_scale(self):
        # GDK_SCALE=2 doubles devicePixelRatio and the widget's scale factor
        # alike: GTK px are scaled already, the page is not zoomed.
        h = self.dpi_host(96.0, False, scale=2)
        h._on_resize(442)
        h._on_zoom(2.0)
        self.assertEqual((h.zoom, h.sizes), (1.0, [(392, 442)]))
        h._on_zoom(2.5)                                     # and 120 dpi fonts on top
        self.assertEqual((h.zoom, h.sizes[-1]), (1.25, (490, 553)))

    def test_the_page_corrects_the_guess(self):
        # A WebKitGTK that zooms otherwise than page_zoom guessed: the page's
        # own ratio wins. Junk is ignored.
        h = self.dpi_host(120.0, False)
        h._on_resize(442)
        h._on_zoom(1.0)
        self.assertEqual((h.zoom, h.sizes[-1]), (1.0, (392, 442)))
        for junk in (0.0, -1.0, float("nan"), float("inf")):
            h._on_zoom(junk)
        self.assertEqual((h.zoom, len(h.sizes)), (1.0, 2))

    def test_dropdown_notch_is_placed_in_css_px(self):
        from manta_monitor import app
        h = self.dpi_host(120.0, True)
        h._on_resize(442)
        h.win.get_visible = lambda: False
        wa = _rect(0, 0, 1920, 1050)
        mon = type("Mon", (), {"get_workarea": lambda self: wa})()
        ptr = [1800, 10]
        pointer = type("Ptr", (), {"get_position": lambda self: (None, ptr[0], ptr[1])})()
        seat = type("Seat", (), {"get_pointer": lambda self: pointer})()
        disp = type("Disp", (), {"get_monitor_at_point": lambda self, x, y: mon,
                                 "get_default_seat": lambda self: seat})()
        app.Gdk.Display = type("D", (), {"get_default": staticmethod(lambda: disp)})
        h._place_near_pointer()
        # 60 CSS px (75 GTK) right of the pointer to the window's edge, as at
        # 96 dpi; the notch 356 CSS px in, where it is at 96 dpi.
        self.assertEqual((h.pos, h.placement["notchX"]), ([1800 - 520 + 75, 0], 416 - 60))
        ptr[0] = 1915                                       # at the screen's edge
        h._place_near_pointer()
        self.assertEqual((h.pos, h.placement["notchX"]), ([1920 - 520, 0], 416 - 32))

    def test_shot_sizes_its_view_at_the_zoom(self):
        h = self.dpi_host(120.0, False, shot="/shots", window=True)
        self.assertEqual((h.fill, h.panel_w), (True, 490))
        h._on_zoom(1.5)
        self.assertEqual((h.panel_w, h.sizes), (588, []))  # the --shot steps size the view
        self.assertEqual(h._px(1500), 2250)


class TestTrayWait(unittest.TestCase):
    """Launch at login can start before the desktop's tray watcher exists."""

    def run_wait(self, answers, timeout):
        clock, asked, slept = Clock(), [], []

        def test():
            asked.append(1)
            a = answers.pop(0) if answers else False
            if isinstance(a, Exception):
                raise a
            return a

        def sleep(s):
            slept.append(s)
            clock.advance(s)
        return wait_for(test, timeout, sleep=sleep, clock=clock), len(asked), sum(slept)

    def test_tray_that_appears_late_is_found(self):
        ok, asked, waited = self.run_wait([False, RuntimeError("bus"), False, True], 15.0)
        self.assertEqual((ok, asked, waited), (True, 4, 1.5))

    def test_gives_up_at_the_timeout(self):
        self.assertEqual(self.run_wait([], 15.0), (False, 31, 15.0))

    def test_no_wait_asks_once(self):
        self.assertEqual(self.run_wait([False, True], 0), (False, 1, 0))
        self.assertEqual(self.run_wait([True], 0), (True, 1, 0))


class TestSim(unittest.TestCase):
    def test_two_gpus(self):
        s = MockSensors().snapshot()
        self.assertEqual(len(s["gpus"]), 2)
        self.assertEqual(s["gpuSel"]["index"], 0)
        self.assertEqual(s["host"]["gpuName"], s["gpus"][0]["name"])
        s = MockSensors().snapshot({"id": "pci-0000:00:02.0", "name": None})
        self.assertEqual((s["gpuSel"]["index"], s["gpu"]["vendor"]), (1, "intel"))
        json.dumps(s, allow_nan=False)
