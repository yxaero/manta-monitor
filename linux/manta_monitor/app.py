"""GTK host: the panel window, the tray, and the poll loop.

Two shapes, decided at launch:

  - Tray: an AppIndicator icon with a menu (Show panel, Send to Manta, Quit)
    and the panel as a borderless dropdown that opens next to the pointer and
    hides when it loses focus - the Mac/Windows behaviour. Dragging its header
    pins it in place with a close button, as on Windows.
  - Window: a normal window holding the panel. Used when there is no tray to
    put an icon in - stock GNOME, which needs the AppIndicator extension.
    Closing it quits; there is nowhere else to reach the app from.

Sampling runs on its own thread and the Manta link on another, so neither a
slow nvidia-smi nor a stalled USB write can freeze the panel.
"""
import importlib
import json
import math
import os
import signal
import sys
import threading
import time

from . import APP_ID, gpus as gpu_mod, scheme
from . import settings as cfg
from .bridge import BRIDGE_JS, Bridge
from .link import MantaLink

Gtk = Gdk = GLib = Gio = WebKit2 = AppIndicator = cairo = None    # bound by _import_gi

# The card (.drop in ui/panel.css) is 392 CSS px wide; with .drop's 12 px side
# margins round it the window is 416. The window is sized in GTK px, which are
# CSS px times Host.zoom (page_zoom below).
PANEL_W = 416
CARD_W = 392
# When the window around the card cannot be see-through - a normal window, or
# an X session without a compositor - the card fills it instead: .drop's
# margins and rounded corners on an opaque window are a frame painted round
# the card, and a normal window has no tray icon for the notch to point at.
# The card is as tall as its content, and GTK sizes the window in whole
# logical px: at 200 % the content can end on a half px (441.5 in a 442 px
# window), and the device row left under the footer showed the web view's
# background (THEME_BG), a line of another colour. The page under the card is
# painted in the footer's own colour (.foot's --panelHi) instead. Its width
# follows the window's: at a zoom such as 110 dpi the 450 px window is 392.7
# CSS px, and a 392 px card left a strip of footer colour down the right. Never
# narrower than its own 392, though: for a moment after the font DPI changes
# the window is still the old width at the new zoom (392 GTK px = 313.6 CSS at
# 120 dpi), and a card squeezed into that measured 80 px too tall.
# Host-side stylesheet rather than an edit to ui/, which stays verbatim.
FILL_CSS = ("html{background:var(--panelHi)!important}"
            ".drop{margin:0!important;width:auto!important;min-width:%dpx!important;border-radius:0!important;"
            "max-height:100vh!important}"
            ".notch{display:none!important}") % CARD_W
# How long a --hidden (launch at login) start waits for the desktop's tray.
TRAY_WAIT_S = 15.0
# panel.js BASES[*].bg - the web view's background when the window cannot be
# see-through. FILL_CSS paints the whole page once panel.css is in (the card,
# and the footer's colour under it), so it shows only while the page loads.
THEME_BG = {"oceanic": "#021D48", "black": "#0A0A0A", "white": "#F2F1ED"}

# Same commands install.sh prints.
PKG_HINT = ("Debian/Ubuntu: sudo apt install python3-gi python3-gi-cairo gir1.2-gtk-3.0 gir1.2-webkit2-4.1\n"
            "Fedora:        sudo dnf install python3-gobject gtk3 webkit2gtk4.1\n"
            "Arch:          sudo pacman -S --needed python-gobject gtk3 webkit2gtk-4.1")


def log(msg):
    print("manta-monitor: " + msg, file=sys.stderr, flush=True)


def wait_for(test, timeout_s, step_s=0.5, sleep=time.sleep, clock=time.monotonic):
    """Ask test() until it says yes or timeout_s is up; its last answer."""
    end = clock() + timeout_s
    while True:
        try:
            ok = bool(test())
        except Exception:
            ok = False
        if ok or clock() >= end:
            return ok
        sleep(step_s)


def _tray_namespace(wait_s=0.0):
    """The AppIndicator library to use, or None to run as a window.

    Having the library is not enough. Stock GNOME has no StatusNotifier host
    unless the AppIndicator extension is on, and an indicator with no host is
    an icon nobody can see, on an app with no window - unreachable. So the
    session bus is also asked whether a watcher is there to show it.

    wait_s: how long to keep asking. Launch at login starts the app early in
    the session, often before the tray host (xfce4-panel's SNI plugin, kded,
    GNOME's AppIndicator extension) has registered its watcher, and the shape
    chosen here lasts the whole session. A launch by hand finds the tray
    already up and does not wait.
    """
    import gi
    ns = None
    for name in ("AyatanaAppIndicator3", "AppIndicator3"):
        try:
            gi.require_version(name, "0.1")
            ns = name
            break
        except ValueError:
            continue
    if ns is None:
        return None
    try:
        from gi.repository import Gio as _Gio, GLib as _GLib
        bus = _Gio.bus_get_sync(_Gio.BusType.SESSION, None)
    except Exception:
        return None

    def watcher():
        res = bus.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                            "NameHasOwner", _GLib.Variant("(s)", ("org.kde.StatusNotifierWatcher",)),
                            _GLib.VariantType.new("(b)"), _Gio.DBusCallFlags.NONE, 1000, None)
        return res.unpack()[0]
    return ns if wait_for(watcher, wait_s) else None


def _import_gi(args):
    global Gtk, Gdk, GLib, Gio, WebKit2, AppIndicator, cairo
    import gi
    gi.require_version("Gtk", "3.0")
    gi.require_version("Gdk", "3.0")
    for v in ("4.1", "4.0"):
        try:
            gi.require_version("WebKit2", v)
            break
        except ValueError:
            continue
    else:
        raise ImportError("WebKit2GTK 4.1/4.0 introspection data is not installed")
    tray = None if (args.shot or args.window) else _tray_namespace(TRAY_WAIT_S if args.hidden else 0)
    if tray and "GDK_BACKEND" not in os.environ:
        # A tray dropdown has to open next to its icon, and Wayland does not
        # let a client place its own window; XWayland does. The window shape
        # keeps the native backend, where the compositor places it anyway.
        os.environ["GDK_BACKEND"] = "x11,*"
    from gi.repository import GLib as _GLib
    # Before GTK initialises (importing Gtk does that): WM_CLASS is fixed from
    # the program name then, and the .desktop file's StartupWMClass has to
    # match it for the dock to group the window under the app's icon.
    _GLib.set_prgname("manta-monitor")
    _GLib.set_application_name("Manta Monitor")
    from gi.repository import Gdk as _Gdk, Gio as _Gio, Gtk as _Gtk, WebKit2 as _WebKit2
    _Gdk.set_program_class("manta-monitor")
    Gtk, Gdk, GLib, Gio, WebKit2 = _Gtk, _Gdk, _GLib, _Gio, _WebKit2
    AppIndicator = importlib.import_module("gi.repository." + tray) if tray else None
    try:
        import cairo as _cairo
        cairo = _cairo
    except ImportError:
        cairo = None


def page_zoom(resolution):
    """GTK px per CSS px for the page on a screen of this font resolution
    (Gdk.Screen.get_resolution(): Xft.dpi times GDK_DPI_SCALE).

    WebKitGTK (2.46 and later) zooms the whole page by resolution / 96, so
    that text follows the desktop's font scaling - GNOME Large Text, KDE and
    Xfce font DPI, Xft.dpi in ~/.Xresources - unless that is within 2 % of 1.
    At 120 dpi the 392 px card is 490 GTK px wide, and a window sized as if
    the two were the same cut its right side off, Settings gear included.
    This is the guess the window opens with; the page's own devicePixelRatio
    (Host._on_zoom) has the last word.
    """
    try:
        z = float(resolution) / 96.0
    except (TypeError, ValueError):
        return 1.0
    return z if math.isfinite(z) and z > 0 and abs(z - 1.0) > 0.02 else 1.0


_PanelBox = None


def panel_box(w, h):
    """A container whose preferred size is exactly what the panel asked for.

    A WebKitWebView's natural height is its current document height, which
    for this page is the view's own height - so a window sized from it can
    grow when the panel asks for more and never shrink back (measured: asked
    for 535, stayed 620). Reporting the panel's figure instead lets the
    non-resizable window follow it both ways.
    """
    global _PanelBox
    if _PanelBox is None:
        class PanelBox(Gtk.Bin):
            def __init__(self, w, h):
                super().__init__()
                self.w, self.h = w, h

            def set_size(self, w, h):
                if (w, h) != (self.w, self.h):
                    self.w, self.h = w, h
                    self.queue_resize()

            def do_get_preferred_width(self):
                return self.w, self.w

            def do_get_preferred_height(self):
                return self.h, self.h

            def do_get_preferred_width_for_height(self, _h):
                return self.w, self.w

            def do_get_preferred_height_for_width(self, _w):
                return self.h, self.h

            def do_size_allocate(self, alloc):
                self.set_allocation(alloc)
                child = self.get_child()
                if child is not None and child.get_visible():
                    child.size_allocate(alloc)
        _PanelBox = PanelBox
    return _PanelBox(w, h)


# Readers for the nested settings. Settings._load already keeps the default
# for a theme / menubar / panel that is not an object, but these run on every
# poll, so they take whatever they are given rather than trusting that: an
# exception here would end startup or the poll before the panel is updated.

def theme_background(theme):
    """THEME_BG for the saved theme; oceanic's for anything unreadable."""
    base = theme.get("base") if isinstance(theme, dict) else None
    return THEME_BG.get(base, THEME_BG["oceanic"]) if isinstance(base, str) else THEME_BG["oceanic"]


def menubar_prefs(mb):
    """(show the label, metrics) from the menubar setting."""
    mb = mb if isinstance(mb, dict) else {}
    metrics = mb.get("metrics")
    return bool(mb.get("text", True)), (metrics if isinstance(metrics, list) and metrics else ["cpu"])


def pinned_position(panel):
    """(x, y) where a pinned panel was left, or None."""
    if not isinstance(panel, dict) or not panel.get("pinned"):
        return None
    x, y = panel.get("x"), panel.get("y")
    if any(isinstance(v, bool) or not isinstance(v, int) for v in (x, y)):
        return None
    return x, y


def tray_text(snap, metrics):
    """The menubar metrics as indicator label text ("CPU 12%  GPU 3%").

    GPU is snapshot.gpu - the GPU being sent - so the tray and the pad always
    show the same one (protocol/gpus.md)."""
    if not snap:
        return ""
    cpu, gpu, mem = snap.get("cpu") or {}, snap.get("gpu") or {}, snap.get("mem") or {}
    net = (snap.get("net") or [None])[0] or {}
    disk = (snap.get("disks") or [None])[0] or {}
    bat = snap.get("battery") or {}

    def pct(v):
        return "%d%%" % round(v) if v is not None else "-"

    out = []
    for m in metrics:
        if m == "cpu":
            out.append("CPU " + pct(cpu.get("load")))
        elif m == "gpu":
            out.append("GPU " + pct(gpu.get("load")))
        elif m == "ram":
            t, u = mem.get("total"), mem.get("used")
            out.append("RAM " + pct(u / t * 100 if t and u is not None else None))
        elif m == "temp":
            t = cpu.get("temp")
            out.append("%d°C" % round(t) if t is not None else "-°C")
        elif m == "net":
            out.append("NET %.1f MB/s" % ((net.get("down") or 0) + (net.get("up") or 0)))
        elif m == "disk":
            out.append("DISK %.0f MB/s" % ((disk.get("read") or 0) + (disk.get("write") or 0)))
        elif m == "bat" and snap.get("battery"):
            out.append("BAT " + pct(bat.get("pct")))
    return "  ".join(out)


class Host:
    SHOTS = (("panel", None), ("full", "m-full"), ("settings", "m-settings"))
    # Decided at startup by _choose_layout; these are the tray dropdown's.
    fill = False
    page_w = PANEL_W            # the window's width in CSS px
    panel_w = PANEL_W           # and in GTK px: page_w at the page's zoom
    zoom = 1.0                  # GTK px per CSS px (page_zoom, _on_zoom)

    def __init__(self, app, args):
        self.app, self.args = app, args
        self.shot_dir = os.path.abspath(args.shot) if args.shot else None
        self.tray = AppIndicator is not None
        self.settings = cfg.Settings(persist=self.shot_dir is None, log=log)
        self.ui_root = cfg.ui_dir()
        self.icon = cfg.icon_file()
        if args.sim:
            from .sim import MockSensors
            self.source = MockSensors()
        else:
            from .sensors import Sensors
            self.source = Sensors()
        self.link = MantaLink(on_status=lambda st: GLib.idle_add(self._on_link, st),
                              vid=self.settings.get("mantaVid"), pid=self.settings.get("mantaPid"))
        self.latest = None
        # Who needs GPU readings (gpus.WATCH_*). Decided on the GTK thread,
        # read by the sampler; a str swap needs no lock.
        self.gpu_watch = gpu_mod.WATCH_ALL
        self.web = self.win = self.indicator = self.menu_send = None
        self.panel_h = 620
        self.panel_req = self.panel_h       # what the page last asked for (CSS px), before the cap
        self.refit_id = 0
        self.transparent = False
        self.notch = "top"
        self.placement = None
        self.pinned = False
        self.iconified = False
        self.shown_at = 0.0
        self.activated = False
        self.last_label = None
        self.last_link_error = None
        self.shots = list(self.SHOTS)
        self.shots_taken = 0
        self.stop = threading.Event()
        self.wake = threading.Event()

    # ── lifecycle ────────────────────────────────────────────────────────────
    def startup(self, app):
        self._choose_layout()
        self._build_web()
        if self.shot_dir:
            os.makedirs(self.shot_dir, exist_ok=True)
            self.off = Gtk.OffscreenWindow()
            self.off.add(self.box)
            self.box.set_size(self.panel_w, self._px(1500))
            self.off.show_all()
            app.hold()                        # an offscreen window does not keep the app alive
            # Sampling settles first: the trace charts need a few points, and
            # the first CPU/disk/net readings are only baselines.
            GLib.timeout_add(4500, self._shot_next)
            GLib.timeout_add_seconds(60, self._shot_timeout)
        else:
            self._build_window()
            if self.tray:
                self._build_tray()
                app.hold()                    # no visible window is not a reason to exit
            self._restore_pin()
        self.web.load_uri(scheme.INDEX_URL)
        threading.Thread(target=self._sample_loop, name="sampler", daemon=True).start()
        if not self.shot_dir:
            # The link scans for pads even while disarmed, so the panel can
            # say a pad is there before sending is switched on.
            self.link.start()
            self.link.set_armed(bool(self.settings.get("send", False)))

    def activate(self, app):
        if self.shot_dir:
            return
        first, self.activated = not self.activated, True
        if first and self.args.hidden:
            if not self.tray:
                self.win.show_all()
                self.win.iconify()
            return
        self.show_panel()                       # also what a second launch does

    def quit(self, *_):
        self.stop.set()
        self.wake.set()
        self._save_pin()
        self.app.quit()
        return False

    def shutdown(self):
        self.stop.set()
        self.wake.set()
        self.link.stop()

    def _choose_layout(self):
        """The card on a see-through window (a tray dropdown with a
        compositor, and --shot), or the card filling the window (FILL_CSS)
        everywhere else. --shot --window renders the second. Also the
        page's zoom the window opens with (page_zoom)."""
        screen = Gdk.Screen.get_default()
        if self.shot_dir:
            self.fill = bool(getattr(self.args, "window", False))
        else:
            self.fill = not (self.tray and screen is not None and screen.get_rgba_visual() is not None
                             and screen.is_composited())
        self.zoom = page_zoom(screen.get_resolution()) if screen is not None else 1.0
        self.page_w = CARD_W if self.fill else PANEL_W
        self.panel_w = self._px(self.page_w)

    def _px(self, css):
        """CSS px as whole GTK px, rounded up: a window a fraction short of
        the page cuts its edge off, a fraction over is the page's background
        (transparent, or the footer's colour under FILL_CSS). Less 0.01 for
        float noise (392 * 1.25 is 490, not 491)."""
        return int(math.ceil(css * self.zoom - 0.01))

    # ── web view ─────────────────────────────────────────────────────────────
    def _build_web(self):
        # --shot runs ephemeral: it must leave nothing behind in the user's
        # WebKit data directory.
        if self.shot_dir:
            ctx = WebKit2.WebContext.new_ephemeral()
        else:
            ctx = WebKit2.WebContext.new_with_website_data_manager(WebKit2.WebsiteDataManager(
                base_data_directory=cfg.webkit_data_dir(), base_cache_directory=cfg.cache_dir()))
        ctx.register_uri_scheme(scheme.SCHEME, self._serve)
        sec = ctx.get_security_manager()
        sec.register_uri_scheme_as_secure(scheme.SCHEME)
        sec.register_uri_scheme_as_cors_enabled(scheme.SCHEME)

        ucm = WebKit2.UserContentManager()
        ucm.connect("script-message-received::monitor", self._on_message)
        ucm.register_script_message_handler("monitor")
        ucm.add_script(WebKit2.UserScript(BRIDGE_JS, WebKit2.UserContentInjectedFrames.TOP_FRAME,
                                          WebKit2.UserScriptInjectionTime.START, None, None))
        if self.fill:
            ucm.add_style_sheet(WebKit2.UserStyleSheet(
                FILL_CSS, WebKit2.UserContentInjectedFrames.TOP_FRAME,
                WebKit2.UserStyleLevel.USER, None, None))

        web = WebKit2.WebView(web_context=ctx, user_content_manager=ucm)
        s = web.get_settings()
        s.set_enable_developer_extras(bool(os.environ.get("MANTA_DEVTOOLS")))
        if os.environ.get("MANTA_DEBUG"):
            s.set_enable_write_console_messages_to_stdout(True)
        web.connect("context-menu", lambda *_: True)          # no Reload / Back on right-click
        self.box = panel_box(self.panel_w, self.panel_h)
        self.box.add(web)
        self.web = web
        self.bridge = Bridge(self._run_js, self._init_payload, self._on_set,
                             self._on_resize, self._on_drag, log, on_zoom=self._on_zoom)

    def _serve(self, req):
        path = scheme.resolve(self.ui_root, req.get_path()) if self.ui_root else None
        if path is None:
            req.finish_error(GLib.Error.new_literal(Gio.io_error_quark(), "not found: " + req.get_uri(),
                                                    int(Gio.IOErrorEnum.NOT_FOUND)))
            return
        with open(path, "rb") as f:
            data = f.read()
        req.finish(Gio.MemoryInputStream.new_from_bytes(GLib.Bytes.new(data)), len(data),
                   scheme.mime_type(path))

    def _on_message(self, _ucm, res):
        # 4.0 hands over a WebKitJavascriptResult, newer bindings a JSCValue.
        try:
            v = res.get_js_value() if hasattr(res, "get_js_value") else res
            msg = json.loads(v.to_json(0))
        except Exception as e:
            log("bridge: unreadable message: %s" % e)
            return
        self.bridge.handle(msg)

    def _run_js(self, js):
        if self.web is None:
            return
        if hasattr(self.web, "evaluate_javascript"):            # WebKitGTK 2.40+
            self.web.evaluate_javascript(js, -1, None, None, None, None, None)
        else:
            self.web.run_javascript(js, None, None, None)

    # ── panel window ─────────────────────────────────────────────────────────
    def _build_window(self):
        if self.tray:
            win = Gtk.Window(type=Gtk.WindowType.TOPLEVEL)
            win.set_decorated(False)
            win.set_skip_taskbar_hint(True)
            win.set_skip_pager_hint(True)
            win.set_keep_above(True)
            win.set_type_hint(Gdk.WindowTypeHint.UTILITY)
            win.connect("focus-out-event", self._on_focus_out)
            win.connect("delete-event", lambda *_: self.hide_panel() or True)
            win.connect("key-press-event", self._on_key)
            # The card draws its own rounded corners; with a compositor the
            # window around it is see-through, as on macOS. Without one the
            # card fills the window (_choose_layout).
            self.transparent = not self.fill
            if self.transparent:
                win.set_visual(win.get_screen().get_rgba_visual())
                win.set_app_paintable(True)
                if cairo:
                    win.connect("draw", self._clear)
            self.app.add_window(win)
        else:
            win = Gtk.ApplicationWindow(application=self.app)
            win.connect("delete-event", lambda *_: self.quit() or True)
            win.connect("window-state-event", self._on_state)
        win.set_title("Manta Monitor")
        # The web view's size request alone sizes the window. No default size:
        # on a non-resizable GTK 3 window that acts as a minimum, and the
        # window then never shrinks to the panel's own height.
        win.set_resizable(False)
        if self.icon:
            try:
                win.set_icon_from_file(self.icon)
            except Exception:
                pass
        win.add(self.box)
        self.win = win
        # The page reports only its own height changes (and its zoom,
        # _on_zoom); a resolution, scaling or monitor change moves the cap
        # under it.
        screen = win.get_screen()
        for sig in ("monitors-changed", "size-changed"):
            screen.connect(sig, self._on_screen_changed)
        self._apply_background()

    @staticmethod
    def _clear(_w, cr):
        cr.set_source_rgba(0, 0, 0, 0)
        cr.set_operator(cairo.OPERATOR_SOURCE)
        cr.paint()
        cr.set_operator(cairo.OPERATOR_OVER)
        return False

    def _apply_background(self):
        rgba = Gdk.RGBA()
        if self.shot_dir or self.transparent:
            rgba.parse("rgba(0,0,0,0)")
        else:
            rgba.parse(theme_background(self.settings.get("theme")))
        self.web.set_background_color(rgba)

    def _visible(self):
        if self.shot_dir:
            return True
        if not self.win or not self.win.get_visible():
            return False
        return self.tray or not self.iconified

    def show_panel(self):
        if self.shot_dir or not self.win:
            return
        if self.tray and not self.pinned:
            self._place_near_pointer()          # fits the height to that monitor first
        else:
            self._fit_height()
        self.win.show_all()
        if not self.tray:
            self.win.deiconify()
        self.win.present()
        self.shown_at = time.monotonic()
        if self.gpu_watch != gpu_mod.WATCH_ALL:
            # A GPU left unread while the panel was hidden is read now, not a
            # poll from now.
            self.gpu_watch = gpu_mod.WATCH_ALL
            self.wake.set()
        if self.placement:
            self.bridge.emit("placement", self.placement)
        if self.latest:
            self.bridge.emit("sample", self.latest)

    def hide_panel(self):
        if self.tray and self.win:
            self.win.hide()

    def _pointer(self):
        _, x, y = Gdk.Display.get_default().get_default_seat().get_pointer().get_position()
        return x, y

    def _workarea(self):
        disp = Gdk.Display.get_default()
        mon = None
        if self.win is not None and self.win.get_window() is not None:
            mon = disp.get_monitor_at_window(self.win.get_window())
        mon = mon or disp.get_primary_monitor() or disp.get_monitor(0)
        return mon.get_workarea() if mon else None

    def _place_near_pointer(self):
        """Open against the panel the icon lives in.

        AppIndicator never says where its icon is, but the menu item that was
        just clicked is right next to it, so the pointer is a good stand-in -
        the same fallback the Windows host uses when the shell gives no icon
        rectangle. Top half of the screen: drop down; bottom half: open up.
        """
        px, py = self._pointer()
        disp = Gdk.Display.get_default()
        mon = disp.get_monitor_at_point(px, py)
        wa = mon.get_workarea()
        self._fit_height(wa)
        top = py < wa.y + wa.height / 2
        x = max(wa.x, min(px - self.panel_w + self._px(60), wa.x + wa.width - self.panel_w))
        y = wa.y if top else wa.y + wa.height - self.panel_h
        self.win.move(x, y)
        self.notch = "top" if top else "bottom"
        # The notch is placed by the page, in CSS px.
        self.placement = {"notch": self.notch, "notchX": int(max(32, min(self.page_w - 32, (px - x) / self.zoom))),
                          "pinned": False}

    def _on_focus_out(self, *_):
        # The grace period covers the focus shuffle as the indicator menu that
        # opened the panel closes.
        if self.tray and not self.pinned and time.monotonic() - self.shown_at > 0.4:
            self.hide_panel()
        return False

    def _on_key(self, _w, ev):
        if ev.keyval == Gdk.KEY_Escape and not self.pinned:
            self.hide_panel()
            return True
        return False

    def _on_state(self, _w, ev):
        self.iconified = bool(ev.new_window_state & Gdk.WindowState.ICONIFIED)
        if not self.iconified and self.gpu_watch != gpu_mod.WATCH_ALL:
            self.gpu_watch = gpu_mod.WATCH_ALL          # restored: read every GPU now
            self.wake.set()
        if not self.iconified and self.latest:
            self.bridge.emit("sample", self.latest)
        return False

    # ── pinning (tray shape) ─────────────────────────────────────────────────
    def _on_drag(self):
        if not self.win:
            return
        px, py = self._pointer()
        self.win.begin_move_drag(1, px, py, Gtk.get_current_event_time())
        if self.tray and not self.pinned:
            # As on Windows: a panel dragged off the tray stays where it was
            # put, with a close button, until it is closed.
            self.pinned = True
            self.placement = {"notch": "none", "notchX": 0, "pinned": True}
            self.bridge.emit("placement", self.placement)

    def _save_pin(self):
        if self.tray and self.pinned and self.win and self.settings.persist:
            x, y = self.win.get_position()
            self.settings.set("panel", {"pinned": True, "x": x, "y": y})

    def _restore_pin(self):
        pos = pinned_position(self.settings.get("panel"))
        if not (self.tray and pos):
            return
        x, y = pos
        wa = self._workarea()
        # An unplugged second monitor must not strand the panel off-screen.
        if wa and wa.x - self.panel_w < x < wa.x + wa.width and wa.y - 40 < y < wa.y + wa.height:
            self.pinned = True
            self.placement = {"notch": "none", "notchX": 0, "pinned": True}
            self.win.move(x, y)

    def _unpin(self):
        self.pinned = False
        self.settings.set("panel", {"pinned": False})
        self.hide_panel()

    # ── tray ─────────────────────────────────────────────────────────────────
    def _build_tray(self):
        ind = AppIndicator.Indicator.new("manta-monitor", self.icon or "utilities-system-monitor",
                                         AppIndicator.IndicatorCategory.HARDWARE)
        ind.set_status(AppIndicator.IndicatorStatus.ACTIVE)
        ind.set_title("Manta Monitor")
        menu = Gtk.Menu()
        show = Gtk.MenuItem.new_with_label("Show panel")
        show.connect("activate", lambda *_: self.show_panel())
        send = Gtk.CheckMenuItem.new_with_label("Send to Manta")
        send.set_active(bool(self.settings.get("send", False)))
        self.send_handler = send.connect("toggled", lambda item: self._on_set("send", item.get_active()))
        quit_item = Gtk.MenuItem.new_with_label("Quit Manta Monitor")
        quit_item.connect("activate", self.quit)
        for item in (show, send, Gtk.SeparatorMenuItem(), quit_item):
            menu.append(item)
        menu.show_all()
        ind.set_menu(menu)
        ind.set_secondary_activate_target(show)       # middle-click, where supported
        self.indicator, self.menu_send = ind, send

    def _sync_menu(self):
        if self.menu_send is not None and self.menu_send.get_active() != self.link.armed:
            self.menu_send.handler_block(self.send_handler)
            self.menu_send.set_active(self.link.armed)
            self.menu_send.handler_unblock(self.send_handler)

    def _tray_label(self):
        if self.indicator is None:
            return
        show, metrics = menubar_prefs(self.settings.get("menubar"))
        text = tray_text(self.latest, metrics) if show else ""
        if text != self.last_label:
            self.last_label = text
            self.indicator.set_label(text, "")

    # ── data ─────────────────────────────────────────────────────────────────
    def _poll_s(self):
        return cfg.poll_seconds(self.settings.get("pollMs"))

    def _watching_gpus(self):
        """Who needs GPU readings now (gpus.GpuReader.read). GTK thread only:
        it asks the window whether it is showing."""
        if self._visible():
            return gpu_mod.WATCH_ALL
        show, metrics = menubar_prefs(self.settings.get("menubar"))
        on_tray = self.indicator is not None and show and "gpu" in metrics
        # Sending with no pad plugged in sends nothing, so it watches nothing.
        if on_tray or (self.link.armed and self.link.found):
            return gpu_mod.WATCH_SENT
        return gpu_mod.WATCH_NONE

    def _sample_loop(self):
        while not self.stop.is_set():
            t0 = time.monotonic()
            try:
                snap = self.source.snapshot(self.settings.get("mantaGpu"), self.gpu_watch)
            except Exception as e:
                log("sample: %s" % e)
                snap = None
            if snap is not None:
                GLib.idle_add(self._publish, snap)
            self.wake.wait(max(0.05, self._poll_s() - (time.monotonic() - t0)))
            self.wake.clear()

    def _publish(self, snap):
        # Re-resolved against the choice in force now: a poll that started
        # before a GPU click is published after it, and resolved against the
        # choice it started with it would hand the old GPU back to the pad
        # and the panel for one poll. Same thread as _on_set, so a published
        # sample never carries a choice older than the last click.
        gpu_mod.apply_selection(snap, snap.get("gpus") or [], self.settings.get("mantaGpu"))
        self.latest = snap
        self.link.update(snap)
        self._tray_label()
        watch, self.gpu_watch = self.gpu_watch, self._watching_gpus()     # for the next poll
        if watch != self.gpu_watch and os.environ.get("MANTA_DEBUG"):
            log("gpu readings: %s" % self.gpu_watch)
        # A hidden panel is not re-rendered: on a slow box the web view's
        # layout is the most expensive thing this app does each second.
        # (WATCH_ALL is exactly "the panel is showing".)
        if self.gpu_watch == gpu_mod.WATCH_ALL:
            self.bridge.emit("sample", snap)
        return False

    def _on_link(self, st):
        self.bridge.emit("link", st)
        self._sync_menu()
        if st.get("error") != self.last_link_error:
            self.last_link_error = st.get("error")
            if st.get("error"):
                log("manta link: " + st["error"])
        return False

    def _init_payload(self):
        return {
            "settings": self.settings.all(),
            "simulated": bool(self.args.sim),
            "platform": "linux",
            # Linux only, additive: false when running as a plain window (no
            # tray on this desktop), so the panel can leave out the TRAY
            # settings that would configure an icon nobody sees.
            "tray": self.tray,
            "link": self.link.status(),
            "launchAtLogin": cfg.get_launch_at_login(),
            "placement": self.placement,
            "latest": self.latest,
        }

    def _on_set(self, key, value):
        s = self.settings
        if key == "send":
            on = bool(value)
            s.set("send", on)
            if not self.shot_dir:
                self.link.set_armed(on)
            self._sync_menu()
        elif key == "pollMs":
            ms = cfg.poll_ms(value)
            if ms is not None:
                s.set("pollMs", ms)
                self.wake.set()
            else:
                log("settings: ignored pollMs %r, not a number" % (value,))
        elif key == "theme" and isinstance(value, dict):
            s.set("theme", value)
            if self.win is not None:
                self._apply_background()
        elif key == "mode":
            s.set("mode", "full" if value == "full" else "compact")
        elif key == "mantaGpu":
            choice = gpu_mod.normalize_choice(value)
            s.set("mantaGpu", choice)
            if self.latest:
                # Re-resolved against the last poll now, so the MANTA tag
                # moves on the click instead of up to a poll later. The pad
                # gets it with its next frame.
                gpu_mod.apply_selection(self.latest, self.latest.get("gpus") or [], choice)
                self.link.update(self.latest)
                self._tray_label()
                self.bridge.emit("sample", self.latest)
        elif key == "launchAtLogin":
            on = bool(value)
            if s.persist:
                try:
                    cfg.set_launch_at_login(on)
                except OSError as e:
                    log("launch at login: %s" % e)
            s.set("launchAtLogin", on)
        elif key == "menubar" and isinstance(value, dict):
            s.set("menubar", value)
            self._tray_label()
        elif key == "pinned":
            if not value:
                self._unpin()
        elif key == "sensorAccess":
            pass        # Windows elevation; nothing on Linux needs it
        else:
            log("set %s ignored" % key)
        return s.all()

    def _on_resize(self, h):
        if self.shot_dir:
            return                      # --shot sizes the view itself, below
        self.panel_req = h
        self._fit_height()

    def _on_zoom(self, dpr):
        """The page's devicePixelRatio, sent by the bridge as the page starts
        and whenever it changes. It is the widget's scale factor (GDK_SCALE)
        times the zoom WebKitGTK gives the page for the font DPI, so it is
        what page_zoom guessed - and right where that guess is not: another
        WebKitGTK release, or the font DPI changed while the app runs (GNOME
        Large Text switched on), which re-zooms the page under the window."""
        try:
            z = dpr / max(1, self.web.get_scale_factor())
        except (TypeError, AttributeError):
            return
        if not (math.isfinite(z) and z > 0) or abs(z - self.zoom) < 1e-4:
            return
        if os.environ.get("MANTA_DEBUG"):
            log("page zoom %.4g (was %.4g)" % (z, self.zoom))
        self.zoom = z
        if self.shot_dir:
            self.panel_w = self._px(self.page_w)       # --shot sizes its view from it
        else:
            self._refit()

    def _fit_height(self, wa=None):
        """The window at the page's last request, capped to the work area
        (wa, or the one the window is on) less 40 px, and as wide as the
        page at its zoom. The page measures in CSS px; GTK in its own."""
        wa = wa if wa is not None else self._workarea()
        limit = (wa.height - 40) if wa else 1000
        w = self._px(self.page_w)
        h = int(min(max(self._px(self.panel_req), 120), max(limit, 120)))
        if os.environ.get("MANTA_DEBUG"):
            log("panel height %d (window %d), width %d" % (h, self.panel_h, w))
        if (w, h) == (self.panel_w, self.panel_h):
            return
        old, self.panel_h, self.panel_w = self.panel_h, h, w
        self.box.set_size(w, h)                # the non-resizable window follows
        if self.win is None:
            return
        if self.tray and self.win.get_visible() and not self.pinned and self.notch == "bottom":
            # Opened above a bottom panel, it grows upwards: hold the bottom
            # edge still rather than letting the card slide under the panel.
            x, y = self.win.get_position()
            self.win.move(x, y + old - h)

    def _on_screen_changed(self, *_):
        self._refit()
        # Once more a second later: the window manager publishes the new
        # work area (_NET_WORKAREA) after the screen change that GTK reports.
        if not self.refit_id:
            self.refit_id = GLib.timeout_add(1000, self._refit_later)

    def _refit_later(self):
        self.refit_id = 0
        self._refit()
        return False

    def _refit(self):
        """The cap again after a resolution, scaling or monitor change. A
        FULL panel kept its old height: on a smaller screen its bottom, the
        SEND TO MANTA switch included, was off-screen until COMPACT/FULL was
        clicked. An open dropdown is also kept on the screen it now has."""
        self._fit_height()
        if self.tray and self.win.get_visible() and not self.pinned:
            wa = self._workarea()
            if wa:
                x, y = self.win.get_position()
                self.win.move(max(wa.x, min(x, wa.x + wa.width - self.panel_w)),
                              max(wa.y, min(y, wa.y + wa.height - self.panel_h)))

    # ── --shot ───────────────────────────────────────────────────────────────
    def _eval(self, js, done):
        """Run js and hand its numeric result to done(value or None)."""
        def finish(web, res, _data=None):
            try:
                if hasattr(web, "evaluate_javascript_finish"):
                    v = web.evaluate_javascript_finish(res)
                else:
                    v = web.run_javascript_finish(res).get_js_value()
                done(v.to_double())
            except Exception as e:
                log("shot: %s" % e)
                done(None)
        if hasattr(self.web, "evaluate_javascript"):
            self.web.evaluate_javascript(js, -1, None, None, None, finish, None)
        else:
            self.web.run_javascript(js, None, finish, None)

    def _shot_next(self):
        if not self.shots:
            self.quit()
            return False
        name, click = self.shots.pop(0)
        if click:
            self._run_js("document.getElementById(%s).click()" % json.dumps(click))
        # Measure inside a tall view first: .drop is max-height:calc(100vh -
        # 21px) (100vh when filled), so measured in a short one it reports
        # the view, not the card (the Mac host's --shot learned this the same
        # way). 1500 CSS px, in GTK px at the page's zoom.
        self.box.set_size(self.panel_w, self._px(1500))
        GLib.timeout_add(1500 if click else 300, self._shot_measure, name)
        return False

    def _shot_measure(self, name):
        def sized(h):
            # The dropdown: scrollHeight leaves out .drop's margins (9 + 12),
            # and a few px more to spare. A filled window is the card's height
            # rounded up to a whole px, as the page asks for it: spare px there
            # would be footer-coloured (FILL_CSS) and the shot taller than the
            # window it shows. CSS px, sized in GTK px as the window is.
            h = min((h or 1476) + (0 if self.fill else 24), 1500)
            self.box.set_size(self.panel_w, self._px(h))
            GLib.timeout_add(800, self._shot_take, name)
        self._eval("Math.ceil(document.querySelector('.drop').getBoundingClientRect().height - 0.01)"
                   if self.fill else "(document.querySelector('.drop')||document.body).scrollHeight", sized)
        return False

    def _shot_take(self, name):
        self.web.get_snapshot(WebKit2.SnapshotRegion.VISIBLE, WebKit2.SnapshotOptions.TRANSPARENT_BACKGROUND,
                              None, self._shot_saved, name)
        return False

    def _shot_saved(self, web, res, name):
        path = os.path.join(self.shot_dir, name + ".png")
        try:
            surface = web.get_snapshot_finish(res)
            surface.write_to_png(path)
            self.shots_taken += 1
            print("SHOT %s %dx%d" % (path, surface.get_width(), surface.get_height()), flush=True)
        except Exception as e:
            print("SHOT FAILED %s: %s" % (name, e), flush=True)
        GLib.timeout_add(200, self._shot_next)

    def _shot_timeout(self):
        print("SHOT FAILED: timed out", flush=True)
        self.quit()
        return False


def run(args):
    if not os.environ.get("DISPLAY") and not os.environ.get("WAYLAND_DISPLAY"):
        # GTK's own answer is a one-line warning and exit 1, which reads like
        # a crash on the headless boxes this also gets run on over ssh.
        log("no graphical session to show the panel in. Over ssh or on a server use\n"
            "  manta-monitor --dump [--once]          readings as JSON\n"
            "  xvfb-run -a manta-monitor --shot DIR   the panel as PNG files")
        return 1
    try:
        _import_gi(args)
    except (ImportError, ValueError) as e:
        log("%s\nThe panel needs GTK 3 and WebKit2GTK for Python:\n%s" % (e, PKG_HINT))
        return 1
    if not cfg.ui_dir():
        log("the panel files (ui/index.html) were not found next to the app")
        return 1
    # --shot is NON_UNIQUE so it renders even beside a running copy instead of
    # handing its arguments to that copy and exiting.
    flags = Gio.ApplicationFlags.NON_UNIQUE if args.shot else Gio.ApplicationFlags.FLAGS_NONE
    app = Gtk.Application(application_id=APP_ID, flags=flags)
    host = Host(app, args)
    app.connect("startup", host.startup)
    app.connect("activate", host.activate)
    for sig in (signal.SIGINT, signal.SIGTERM):
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, sig, host.quit)
    status = app.run([sys.argv[0]])
    host.shutdown()
    if args.shot:
        return 0 if host.shots_taken == len(Host.SHOTS) else 1
    return status
