#!/usr/bin/env python3
"""deb-copyright.py VENDOR: print vesper-search's debian/copyright (DEP-5).

VENDOR is what `cargo vendor --versioned-dirs` wrote. The result is committed as
src/vesper-search/debian/copyright, so a new crate or license shows up in review; the
package build fails if it is out of date (`make deb-copyright` updates it).

It stops, rather than guess, on a license it doesn't know, a license text that differs from
the others of its name, a NOTICE file, and a copy of someone else's code inside a crate that
isn't in EMBEDDED.
"""

import re
import sys
import tomllib
from pathlib import Path

HEAD = """\
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: vesper-search
Source: https://github.com/Kayyleb/VesperOS
Comment:
 Written by tools/deb-copyright.py from the crates in vendor/; run make deb-copyright
 after changing Cargo.lock.
 .
 vendor/ holds every crate of Cargo.lock, also those for other systems (Windows, WebAssembly)
 and code inside crates that isn't used: the program links Debian's own SQLite and D-Bus.
 .
 The program also holds the Rust standard library, Copyright (c) The Rust Project
 Contributors, used here under the Apache License 2.0
 (/usr/share/common-licenses/Apache-2.0).

Files: *
Copyright: 2026 Kayyleb and Vesper contributors
License: GPL-3.0-or-later
"""

# Texts Debian systems carry, and those of EMBEDDED, which are not in the program.
POINTERS = {
    "GPL-3.0-or-later": """\
This program is free software: you can redistribute it and/or modify it under the terms of
the GNU General Public License as published by the Free Software Foundation, either version
3 of the License, or (at your option) any later version. It comes with no warranty.

Debian systems carry the full text in /usr/share/common-licenses/GPL-3.""",
    "Apache-2.0": """\
Debian systems carry the full text of the Apache License, version 2.0, in
/usr/share/common-licenses/Apache-2.0.""",
    "AFL-2.1": "The full text is in vendor/dbus/COPYING inside the crate.",
    "GPL-2.0-or-later": """\
Debian systems carry the full text of the GNU General Public License, version 2, in
/usr/share/common-licenses/GPL-2.""",
    "BSD-3-Clause": "The full text is in sqlcipher/LICENSE inside the crate.",
    "public-domain": "SQLite's authors gave it to the public domain: https://sqlite.org/copyright.html",
}

# Other people's code inside crates: crate, folder, copyright, license. Not compiled.
EMBEDDED = [
    ("libdbus-sys", "vendor/dbus", "2002-2024 Red Hat, Inc., CodeFactory AB and others (each file says)",
     "AFL-2.1 or GPL-2.0-or-later"),
    ("libsqlite3-sys", "sqlcipher", "2008-2024 Zetetic LLC, and SQLite's authors",
     "BSD-3-Clause and public-domain"),
    ("libsqlite3-sys", "sqlite3", "SQLite's authors", "public-domain"),
    ("sqlite-wasm-rs", "shim", "2011 Valentin Ochs and others (each file says)", "MIT"),
    ("sqlite-wasm-rs", "sqlite3", "SQLite's authors", "public-domain"),
    ("sqlite-wasm-rs", "sqlite3mc", "2006-2026 Ulrich Telle and others (each part says)",
     "MIT and public-domain"),
]

# Texts printed in full: the crate file's name and where the license itself begins, after
# the copyright notice.
FULL = {
    "MIT": ("LICENSE-MIT", "Permission is hereby granted"),
    "Zlib": ("LICENSE-ZLIB", "This software is provided"),
    "Unicode-3.0": ("LICENSE-UNICODE", "NOTICE TO USER:"),
}
TITLES = re.compile(r"(The )?MIT License( \(MIT\))?|UNICODE LICENSE V3|COPYRIGHT AND PERMISSION NOTICE", re.I)
LEGAL = re.compile(r"(licen[cs]e|copying|notice|authors)([-.].*)?", re.I)


def fail(message):
    sys.exit(f"deb-copyright: {message}")


def words(text):
    return " ".join(text.split())


def paragraph(text):
    return "\n".join(f" {line.rstrip()}" if line.strip() else " ." for line in text.strip().splitlines())


def license_file(crate, name):
    stem = FULL[name][0]
    found = sorted(crate.glob(stem + "*"))
    if not found and (crate / "LICENSE").is_file():
        found = [crate / "LICENSE"]
    return found[0] if found else None


def notice(text):
    """The copyright notice before a license text, on one line, without mail addresses."""
    lines = [line for line in text.splitlines() if not TITLES.fullmatch(line.strip())]
    line = re.sub(r"\s*<[^<>\s]+@[^<>\s]+>", "", words("\n".join(lines)))
    return re.sub(r"^Copyright\s*(\(c\)|©)?\s*", "", line, flags=re.I)


def check_embedded(crate, name):
    """Fail on legal files or C libraries below the crate's top that EMBEDDED doesn't cover.

    Small C files are the crate's own build probes."""
    known = [crate / folder for owner, folder, *_ in EMBEDDED if owner == name]
    for folder in known:
        if not folder.is_dir():
            fail(f"{crate.name}: no {folder.relative_to(crate)} any more; update EMBEDDED")
    for path in sorted(crate.rglob("*")):
        inner = path.relative_to(crate)
        if not path.is_file() or any(folder in path.parents for folder in known):
            continue
        if path.name.upper().startswith("NOTICE") or (len(inner.parts) > 1 and (
                LEGAL.fullmatch(path.name)
                or path.suffix in (".c", ".cc", ".cpp") and path.stat().st_size > 20_000)):
            fail(f"{crate.name}: {inner} is not covered; read it and update EMBEDDED")


def main(vendor):
    crates = sorted(path.parent for path in vendor.glob("*/Cargo.toml"))
    if not crates:
        fail(f"no crates in {vendor}")
    texts = {}
    out = [HEAD]
    used = {"GPL-3.0-or-later"}

    def stanza(files, holders, terms):
        out.append(f"Files: {files}\nCopyright: " + "\n ".join(holders) + f"\nLicense: {terms}\n")
        used.update(set(terms.replace(",", " ").split()) - {"and", "or"})

    for crate in crates:
        package = tomllib.loads((crate / "Cargo.toml").read_text(encoding="utf-8"))["package"]
        name = package["name"]
        check_embedded(crate, name)
        terms = package.get("license", "").replace("/", " OR ")
        ids = [i for i in re.sub(r"[()]", " ", terms).split() if i not in ("AND", "OR")]
        unknown = [i for i in ids if i not in FULL and i != "Apache-2.0"]
        if not ids or unknown:
            fail(f"{crate.name}: unknown license {terms!r}")
        holders = []
        for i in ids:
            path = license_file(crate, i) if i in FULL else None
            if path is None:
                continue
            before, start, after = path.read_text(encoding="utf-8").partition(FULL[i][1])
            if not start:
                fail(f"{crate.name}: {path.name} is not the {i} license as we know it")
            text = start + after
            if words(texts.setdefault(i, text)) != words(text):
                fail(f"{crate.name}: {path.name} differs from the other {i} texts")
            if notice(before) and notice(before) not in holders:
                holders.append(notice(before))
        if not [h for h in holders if "Unicode" not in h]:
            people = [re.sub(r"\s*<.*>", "", a) for a in package.get("authors", [])]
            holders.insert(0, ", ".join(people) or f"the {name} authors (https://crates.io/crates/{name})")
        # DEP-5: "(a or b) and c" is written "a or b, and c".
        dep5 = re.sub(r"\((.*)\) AND ", r"\1, AND ", terms)
        dep5 = dep5.replace(" OR ", " or ").replace(" AND ", " and ")
        stanza(f"vendor/{crate.name}/*", holders, dep5)
        for owner, folder, holder, inner_terms in EMBEDDED:
            if owner == name:
                stanza(f"vendor/{crate.name}/{folder}/*", [holder], inner_terms)

    for i in sorted(used):
        text = POINTERS.get(i) or texts.get(i) or fail(f"no text found for {i}")
        out.append(f"License: {i}\n{paragraph(text)}\n")
    sys.stdout.write("\n".join(out))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__.splitlines()[0])
    main(Path(sys.argv[1]))
