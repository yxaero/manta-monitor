#!/usr/bin/env python3
"""Manta Monitor for Linux - entry point.

    python3 manta-monitor.py [--sim] [--dump [--once]] [--shot DIR] ...

Runs from the repo checkout (it finds ../ui) or from an install made by
install.sh, where ~/.local/bin/manta-monitor execs this file.
"""
import os
import sys

if sys.version_info < (3, 9):
    sys.stderr.write("manta-monitor needs Python 3.9 or newer (this is %d.%d)\n" % sys.version_info[:2])
    sys.exit(1)

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))

from manta_monitor.__main__ import main  # noqa: E402

sys.exit(main())
