#!/usr/bin/env python3
# brave.py
"""Fetch each supplied loopback page and its onload callback, then keep the tabs open."""
# Author: Kayyleb
# Created: 2026-12-17
# License: GPL-3.0-or-later
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import re
import sys
import time
from urllib.parse import urlsplit

if "--version" in sys.argv:
    print("Brave 1.80.0")
    sys.exit(0)

state = Path(os.environ["BENCH_STATE"])
profile = Path(next(a.split("=", 1)[1] for a in sys.argv if a.startswith("--user-data-dir=")))
assert profile.is_dir()
urls = [urlsplit(a) for a in sys.argv[1:] if not a.startswith("--")]
assert [u.path for u in urls] == [f"/page{i:02}.html" for i in range(1, 11)]
for u in urls:
    assert u.scheme == "http" and u.hostname == "127.0.0.1" and u.port == urls[0].port
    conn = HTTPConnection("127.0.0.1", u.port, timeout=5)
    try:
        conn.request("GET", u.path)
        response = conn.getresponse()
        assert response.status == 200
        callback = re.search(rb'fetch\("(/loaded\?p=\d\d)"\)', response.read())[1].decode()
        conn.request("GET", callback)
        response = conn.getresponse()
        response.read()  # SimpleHTTPRequestHandler logs the callback and returns 404.
    finally:
        conn.close()

(state / "browser.json").write_text(json.dumps({"pid": os.getpid(), "profile": str(profile),
                                               "port": urls[0].port}))
while True:
    if os.environ["BENCH_SCENARIO"] == "lost" and (state / "end-browser").exists():
        break
    time.sleep(0.05)
