"""Settings, and the paths the app lives at.

Same keys and defaults as the Windows (Settings.cs) and Mac (Settings.swift)
hosts, so a settings.json means the same thing everywhere. Stored at
$XDG_CONFIG_HOME/manta-monitor/settings.json (default ~/.config).

Written atomically - temp file, fsync, rename - because the panel rewrites the
file on every toggle and a truncated file does not fail to load: it parses as
nothing and silently resets every setting. A file that does not parse is kept
as settings.json.corrupt, as on Windows, so the reason can be found.
"""
import copy
import json
import math
import os
import re
import shutil
import sys

DEFAULTS = {
    "mode": "compact",
    "pollMs": 1000,
    "send": False,
    "theme": {"base": "oceanic", "accent": "lime"},
    "launchAtLogin": False,
    # Force one VID/PID instead of every factory ID (link.py). null = all of
    # them. Older builds wrote the pre-factory 0x0079/0x198C as the default;
    # link.device_ids treats that pair as unset, so upgraded installs still
    # find the pad.
    "mantaVid": None,
    "mantaPid": None,
    # Which GPU the pad receives (protocol/gpus.md). null = Auto, the first
    # GPU in system order; otherwise {"id", "name"} as the panel sends it.
    "mantaGpu": None,
    # Where a dragged (pinned) panel was left. Present so the nested merge
    # below has something to merge into.
    "panel": {"pinned": False},
    "menubar": {"metrics": ["cpu"], "graph": "levels", "text": True, "ticks": True},
}

# Merged key by key rather than replaced: a hand-edited settings.json often
# carries only the one field someone changed.
NESTED = ("theme", "menubar", "panel")

POLL_MS_MIN, POLL_MS_MAX = 250, 5000

HERE = os.path.dirname(os.path.abspath(__file__))


def _json_type(v):
    # bool before int: in Python True is an int, in JSON it is not a number.
    if isinstance(v, bool):
        return "boolean"
    if isinstance(v, (int, float)):
        return "number"
    if isinstance(v, str):
        return "string"
    if isinstance(v, list):
        return "array"
    if isinstance(v, dict):
        return "object"
    return "null"


def _a(word):
    return ("an " if word[0] in "aeiou" else "a ") + word


# A numeric string as the Windows (double.TryParse, NumberStyles.Float) and
# macOS (Double(String)) hosts read one: sign, digits, an optional fraction and
# exponent - ASCII only. float() alone would also take "1_000", "nan",
# "Infinity" and non-ASCII digits, which neither of the other hosts does.
_NUMERIC = re.compile(r"[+-]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?")


def _poll_number(value):
    """A finite JSON number or numeric string as a number, before the clamp; else None."""
    if isinstance(value, bool):                 # True is an int in Python, not in JSON
        return None
    if isinstance(value, str):
        text = value.strip()
        if not _NUMERIC.fullmatch(text):
            return None
        value = float(text)                     # "1e400" -> inf, refused below
    if not isinstance(value, (int, float)):
        return None
    if isinstance(value, float) and not math.isfinite(value):
        return None
    return value


def poll_ms(value):
    """pollMs as whole milliseconds clamped to 250..5000, or None if it is no number.

    The rule the Windows (Settings.PollMs) and macOS (Settings.pollMs) hosts
    use: a JSON number or a numeric string counts, truncated toward zero -
    2000, 2000.7, "2000" and "2e3" all mean 2 s - but "fast", "", [1000],
    true, NaN and infinity (json reads 1e400 as one) are not a poll rate. The
    GUI and --dump both read it through here, so a value one of them
    tolerates cannot crash the other.
    """
    v = _poll_number(value)
    if v is None:
        return None
    return int(max(POLL_MS_MIN, min(POLL_MS_MAX, v)))


def poll_seconds(value):
    """The poll interval in seconds; 1 s (the default) when pollMs is no number."""
    ms = poll_ms(value)
    return (DEFAULTS["pollMs"] if ms is None else ms) / 1000.0


def _xdg(var, default):
    v = os.environ.get(var)
    return v if v and os.path.isabs(v) else os.path.join(os.path.expanduser("~"), default)


def config_dir():
    return os.path.join(_xdg("XDG_CONFIG_HOME", ".config"), "manta-monitor")


def cache_dir():
    return os.path.join(_xdg("XDG_CACHE_HOME", ".cache"), "manta-monitor")


def webkit_data_dir():
    # Not WebKit's default, ~/.local/share/<program name>: that is where
    # install.sh puts the app itself, so every reinstall would wipe the
    # panel's localStorage (its collapsed sections) along with the old copy.
    # Kept beside settings.json instead, and removed with it by --purge.
    return os.path.join(config_dir(), "webkit")


def autostart_file():
    return os.path.join(_xdg("XDG_CONFIG_HOME", ".config"), "autostart", "manta-monitor.desktop")


def _first(paths, probe):
    for p in paths:
        if p and os.path.exists(os.path.join(p, probe) if probe else p):
            return os.path.realpath(p)
    return None


def ui_dir():
    """ui/ beside the package once installed, or the repo's own ui/."""
    return _first([os.environ.get("MANTA_UI_DIR"), os.path.join(HERE, "..", "ui"),
                   os.path.join(HERE, "..", "..", "ui")], "index.html")


def icon_file():
    return _first([os.path.join(HERE, "..", "icon.png"),
                   os.path.join(HERE, "..", "..", "build", "icon.png")], None)


def write_atomic(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


class Settings:
    def __init__(self, path=None, persist=True, log=None):
        self.path = path or os.path.join(config_dir(), "settings.json")
        # --shot and --dump read the user's settings (theme, chosen GPU) but
        # must never write them: a screenshot clicking FULL would otherwise
        # change the mode the real app opens in.
        self.persist = persist
        self.log = log or (lambda m: print("manta-monitor: " + m, file=sys.stderr))
        self.data = self._load()

    def _load(self):
        d = copy.deepcopy(DEFAULTS)
        if not os.path.exists(self.path):
            return d
        try:
            # utf-8-sig: a file saved as "UTF-8 with BOM" (Notepad, PowerShell
            # 5.1's Set-Content / Out-File -Encoding UTF8) starts with EF BB BF.
            # That is still valid JSON to the Windows host (File.ReadAllText)
            # and the Mac's JSONSerialization; read as plain utf-8 it was
            # called corrupt and every setting reverted. Plain utf-8 reads the
            # same either way, and save() still writes no BOM.
            with open(self.path, encoding="utf-8-sig") as f:
                saved = json.load(f)
            if not isinstance(saved, dict):
                raise ValueError("not a JSON object")
        except (OSError, ValueError) as e:
            self.log("settings unreadable, using defaults: %s" % e)
            if self.persist:
                try:
                    shutil.copyfile(self.path, self.path + ".corrupt")
                except OSError:
                    pass
            return d
        for k, v in saved.items():
            if k in NESTED:
                self._merge_nested(d, k, v)
            else:
                d[k] = v
        self._normalise_poll_ms(d)
        return d

    def _normalise_poll_ms(self, d):
        """Hold a hand-edited pollMs to the interval the sampler will use.

        Here, at load, so init.settings.pollMs - which the panel's POLL RATE
        buttons compare with === against 500 / 1000 / 2000 - is the rate the
        host actually runs. Kept as saved, "2000" polled every 2 s while no
        button was lit, and so did "fast" at 1 s. The same as the Windows
        (Settings.NormalisePollMs) and macOS (Settings.load) hosts. The file
        keeps the hand-edited value until any setting is next saved, which
        writes this one.
        """
        raw = d.get("pollMs")
        use = poll_ms(raw)
        if use is None:
            use = DEFAULTS["pollMs"]
        if not (type(raw) is int and raw == use):
            try:
                shown = json.dumps(raw)
            except (TypeError, ValueError):
                shown = repr(raw)
            n = _poll_number(raw)
            if n is None:
                self.log("settings: pollMs %s is not a number of milliseconds, using %d" % (shown, use))
            elif n < POLL_MS_MIN or n > POLL_MS_MAX:
                self.log("settings: pollMs %s is outside %d..%d ms, using %d"
                         % (shown, POLL_MS_MIN, POLL_MS_MAX, use))
            else:
                self.log("settings: pollMs %s read as %d ms" % (shown, use))
        d["pollMs"] = use

    def _merge_nested(self, d, key, saved):
        """Merge a saved theme / menubar / panel object into its default.

        Every reader of these keys calls .get() on them, so a hand-edited
        "theme": "white" copied over the default stopped the GTK host in
        startup - after the window was built but before the panel loaded or
        sampling began: a blank window holding the single-instance id. A value
        that is not an object, or a field whose JSON type differs from its
        default's (theme.base: ["white"], menubar.metrics: "cpu"), keeps the
        default instead and says so. Fields with no default (panel.x/y) are
        kept as saved; their reader checks them.
        """
        if saved is None:
            return
        if not isinstance(saved, dict):
            self.log('settings: "%s" is %s, not an object - using the default'
                     % (key, _a(_json_type(saved))))
            return
        cur = d[key]
        for k, v in saved.items():
            want = cur.get(k)
            if want is not None and _json_type(v) != _json_type(want):
                self.log('settings: "%s.%s" is %s, not %s - using the default'
                         % (key, k, _a(_json_type(v)), _a(_json_type(want))))
                continue
            cur[k] = v

    def get(self, key, fallback=None):
        v = self.data.get(key)
        return fallback if v is None else v

    def all(self):
        return self.data

    def set(self, key, value):
        self.data[key] = value
        self.save()

    def save(self):
        if not self.persist:
            return
        try:
            write_atomic(self.path, json.dumps(self.data, indent=2))
        except OSError as e:
            self.log("settings save failed: %s" % e)


# ── launch at login ──────────────────────────────────────────────────────────

def _desktop_quote(arg):
    # Desktop Entry spec: quote arguments with spaces, and inside quotes escape
    # ", `, $ and \ with a backslash.
    if not any(c in arg for c in ' \t\n"\'\\><~|&;$*?#()`'):
        return arg
    return '"' + "".join("\\" + c if c in '"`$\\' else c for c in arg) + '"'


def launch_command():
    """How autostart should start us: the installed launcher, else this checkout."""
    exe = shutil.which("manta-monitor")
    if exe:
        return [exe]
    return [sys.executable, os.path.realpath(os.path.join(HERE, "..", "manta-monitor.py"))]


def desktop_entry(argv, icon, comment="Hardware monitor for the Genki Manta controller"):
    lines = [
        "[Desktop Entry]",
        "Type=Application",
        "Name=Manta Monitor",
        "Comment=" + comment,
        "Exec=" + " ".join(_desktop_quote(a) for a in argv),
        "Icon=" + (icon or "utilities-system-monitor"),
        "Terminal=false",
        "Categories=System;Monitor;",
        "X-GNOME-Autostart-enabled=true",
    ]
    return "\n".join(lines) + "\n"


def get_launch_at_login(path=None):
    path = path or autostart_file()
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except OSError:
        return False
    return "Hidden=true" not in text and "X-GNOME-Autostart-enabled=false" not in text


def set_launch_at_login(on, path=None, argv=None, icon=None):
    """Write or remove ~/.config/autostart/manta-monitor.desktop."""
    path = path or autostart_file()
    if on:
        write_atomic(path, desktop_entry((argv or launch_command()) + ["--hidden"],
                                         icon if icon is not None else icon_file()))
    else:
        try:
            os.remove(path)
        except FileNotFoundError:
            pass
