"""Command line. Only the GUI and --shot import GTK; the rest runs anywhere."""
import argparse
import json
import os
import sys
import time

from . import VERSION


def _parser():
    p = argparse.ArgumentParser(
        prog="manta-monitor",
        description="Manta Monitor: hardware monitor panel and Genki Manta telemetry link.")
    p.add_argument("--version", action="version", version="manta-monitor " + VERSION)
    p.add_argument("--sim", action="store_true",
                   help="simulated readings with two GPUs instead of this machine's sensors")
    p.add_argument("--dump", action="store_true",
                   help="print the snapshot as JSON every poll, and on stderr the "
                        "frame the Manta would be sent (no GUI)")
    p.add_argument("--once", action="store_true", help="with --dump: print one snapshot and exit")
    p.add_argument("--conformance", metavar="VECTORS",
                   help="run protocol/test-vectors.json through the encoder; exit 1 on failure")
    p.add_argument("--shot", metavar="DIR",
                   help="render the panel offscreen to DIR/panel.png (and full.png, settings.png), then exit")
    p.add_argument("--window", action="store_true",
                   help="run as a normal window even when a tray is available "
                        "(with --shot: render the panel as that window shows it)")
    p.add_argument("--hidden", action="store_true",
                   help="start with the panel hidden in the tray (used by launch at login)")
    return p


def _stdout_gone(stream=None):
    """Point stdout (or `stream`) at /dev/null: its reader closed the pipe
    (| head -n 1).

    Catching the BrokenPipeError is not enough. The line that failed is still
    in sys.stdout's buffer, Python flushes it once more at shutdown, that
    flush hits the same closed pipe, and the process prints "Exception
    ignored on flushing sys.stdout" and exits 120 - a failure under
    set -o pipefail. With the descriptor on /dev/null that flush succeeds.
    The recipe in the Python docs (signal, "Note on SIGPIPE").
    """
    try:
        fd = (sys.stdout if stream is None else stream).fileno()
        devnull = os.open(os.devnull, os.O_WRONLY)
        if devnull != fd:
            os.dup2(devnull, fd)
            os.close(devnull)
    except (OSError, ValueError, AttributeError):
        pass                                    # no real file: a test's StringIO, or None


def _say(line, stream=None):
    """print one line now, to stdout or `stream`; False once the reader has
    gone away."""
    stream = sys.stdout if stream is None else stream
    try:
        print(line, file=stream, flush=True)
        return True
    except BrokenPipeError:
        _stdout_gone(stream)
        return False


def dump(args):
    from .link import MantaLink
    from .settings import Settings, poll_seconds
    from .sysmon import frame_hex, wire_frame
    settings = Settings(persist=False)
    if args.sim:
        from .sim import MockSensors
        src = MockSensors()
    else:
        from .sensors import Sensors
        src = Sensors()
    link = MantaLink(vid=settings.get("mantaVid"), pid=settings.get("mantaPid"))
    # The GUI's own parser: a pollMs it runs with ("fast" -> 1 s) must not
    # crash the headless CLI.
    poll = poll_seconds(settings.get("pollMs"))
    # Rates (CPU load, disk and network throughput, power from energy
    # counters) are deltas between two reads, so the first snapshot is only a
    # baseline. --once takes it, waits one poll, and prints the second.
    src.snapshot(settings.get("mantaGpu"))
    try:
        while True:
            time.sleep(poll)
            snap = src.snapshot(settings.get("mantaGpu"))
            # Disarmed, a tick only scans and checks write access - it never
            # opens a pad - so this shows what the app would find, including
            # a missing udev rule, without sending anything.
            link.tick()
            # The bytes the pad would get for this snapshot, as the link
            # computes them: from the readings, not the rounded values the
            # JSON shows (protocol/sysmon-v1.md section 3, rule 6). On stderr,
            # so stdout stays one JSON object per line.
            frame = "frame: " + frame_hex(wire_frame(snap))
            snap["__link"] = link.status()
            # Nobody left to read (| head -n 1): done, and that is success.
            if not _say(json.dumps(snap, sort_keys=True)):
                return 0
            if sys.stderr is not None:       # None when started with 2>&-
                _say(frame, sys.stderr)      # a closed pipe only loses this line
            if args.once:
                return 0
    except KeyboardInterrupt:
        return 0


def main(argv=None):
    args = _parser().parse_args(argv)
    if args.conformance is not None:            # "" too: a FAIL line, not the GUI
        from .sysmon import conformance
        # A closed pipe only silences the report: every vector still runs and
        # the exit code is still the verdict.
        return 1 if conformance(args.conformance, out=_say) else 0
    if args.dump:
        return dump(args)
    try:
        from .app import run
    except ImportError as e:
        print("manta-monitor: %s" % e, file=sys.stderr)
        return 1
    return run(args)


if __name__ == "__main__":
    sys.exit(main())
