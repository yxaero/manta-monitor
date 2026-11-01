"""Serves ui/ to the web view as manta://ui/... instead of file://.

The reason is the Mac host's (UIScheme.swift): every file:// document gets an
opaque origin, and WebKit refuses a cross-origin image as a CSS mask. The
panel's MANTA wordmark is exactly that - `-webkit-mask:url(assets/manta-logo
.png)` over currentColor - so over file:// it reserves its width and paints
nothing. A custom scheme gives the page a real, stable origin.

This module is the GTK-free half: mapping a request path to a file inside ui/
and a MIME type. app.py wires it to WebKitWebContext.register_uri_scheme.
"""
import os
from urllib.parse import unquote

SCHEME = "manta"
HOST = "ui"
INDEX_URL = "%s://%s/index.html" % (SCHEME, HOST)

TYPES = {
    "html": "text/html", "css": "text/css", "js": "text/javascript",
    "json": "application/json", "png": "image/png", "jpg": "image/jpeg",
    "jpeg": "image/jpeg", "svg": "image/svg+xml", "woff2": "font/woff2",
    "woff": "font/woff", "ttf": "font/ttf", "txt": "text/plain",
}


def resolve(root, uri_path):
    """The file a request path names, or None if it is missing or escapes ui/.

    Resolved and then checked against the root, so a crafted ../ or a symlink
    cannot reach the rest of the install, or the disk.
    """
    rel = unquote(uri_path or "").split("?", 1)[0].split("#", 1)[0].lstrip("/")
    root = os.path.realpath(root)
    full = os.path.realpath(os.path.join(root, rel or "index.html"))
    if not full.startswith(root + os.sep) or not os.path.isfile(full):
        return None
    return full


def mime_type(path):
    return TYPES.get(os.path.splitext(path)[1].lstrip(".").lower(), "application/octet-stream")
