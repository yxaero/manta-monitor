"""Manta Monitor - native Linux host.

Same architecture as the Windows (.NET + WebView2) and macOS (Swift + WKWebView)
hosts: a small native app that loads the shared panel in ui/ verbatim in a web
view (here WebKit2GTK) and feeds it through the window.monitor surface that
src/preload.js defined. Sensors come straight from procfs/sysfs, no root.

Everything but app.py is GTK-free, so --dump, --conformance and the unit tests
run on a headless box with nothing but Python installed.
"""

VERSION = "0.2.0-beta"
APP_ID = "com.genki.MantaMonitor"
