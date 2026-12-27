#!/usr/bin/env python3
# publish.py
"""Copy what the install test leaves to where everyone can see it, unless a secret is in it.

Usage: publish.py SECRETS FROM TO
SECRETS has one secret a line. A file of FROM that holds one is not copied: a note takes its
place. The boot report's packed parts (NAME.gz.b64, the journal is one) are unpacked to look
into them, and a report with one that can't be is not copied either. Then this fails, and
says which files, never what is in them. Pictures can't be read: install-test.sh takes none
while a secret could be on the screen.
"""
# Author: Kayyleb
# Created: 2026-12-24
# License: GPL-3.0-or-later
import base64
import gzip
import re
import shutil
import sys
from pathlib import Path

PACKED = re.compile(rb"^== \S+\.gz\.b64\n(.*?)(?:^== |\Z)", re.M | re.S)


def readable(path):
    """Everything there is to read in a file."""
    data = path.read_bytes()
    parts = [path.name.encode(), data]
    for match in PACKED.finditer(data):
        parts.append(gzip.decompress(base64.b64decode(b"".join(match[1].split()), validate=True)))
    return parts


def main():
    secrets = [line.encode() for line in Path(sys.argv[1]).read_text().split()] if Path(sys.argv[1]).exists() else []
    source, target = Path(sys.argv[2]), Path(sys.argv[3])
    withheld = []
    for path in sorted(source.iterdir()):
        why = ""
        try:
            if any(secret in part for part in readable(path) for secret in secrets):
                why = "the passphrase or password is in it"
        except (OSError, ValueError, EOFError):
            why = "a packed part can't be looked into"
        if why:
            withheld.append(path.name)
            (target / path.name).with_suffix(".txt").write_text(f"Kept back: {why}.\n")
        else:
            shutil.copyfile(path, target / path.name)
    if withheld:
        sys.exit("publish: kept back: " + ", ".join(withheld))


if __name__ == "__main__":
    main()
