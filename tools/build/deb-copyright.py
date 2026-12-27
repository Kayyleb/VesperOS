#!/usr/bin/env python3
# deb-copyright.py
"""deb-copyright.py VENDOR: print vesper-search's debian/copyright (DEP-5).

VENDOR is what `cargo vendor --versioned-dirs` wrote. The result is committed as
src/vesper-search/debian/copyright, so a new crate or license shows up in review; the
package build fails if it is out of date (`make deb-copyright` updates it).

Copyright notices are copied as they are, mail addresses included: the licenses ask for
"the above copyright notice". The script stops, rather than guess, on a license it doesn't
know, a license text that differs from the others of its name, a crate without a license
file or a named author, a NOTICE file, and a file whose own notice names a license that its
paragraph doesn't.
"""
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later

import re
import sys
import tomllib
from fnmatch import fnmatch
from pathlib import Path

HEAD = """\
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: vesper-search
Source: https://github.com/Kayyleb/VesperOS
Comment:
 Written by tools/build/deb-copyright.py from the crates in vendor/; run make deb-copyright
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

Files:
 tests/office/excel.xlsx
 tests/office/powerpoint.pptx
 tests/office/word.docx
Copyright: Copyright (c) .NET Foundation and Contributors
License: MIT
"""

# Crates that ship no license file, read by a person: the holder to name. A new version is
# read again.
NO_LICENSE_FILE = {
    # MIT says its Cargo.toml; it is part of the sqlite-wasm-rs project.
    "rsqlite-vfs-0.1.1": "the sqlite-wasm-rs authors (the crate itself names nobody)",
}

# Licenses a crate may have, printed in full: the license file's name, where the text
# begins after the copyright notice. Apache-2.0, the other one, is on every Debian system.
FULL = {
    "MIT": ("license-mit", "Permission is hereby granted"),
    "Zlib": ("license-zlib", "This software is provided"),
    "Unicode-3.0": ("license-unicode", "NOTICE TO USER:"),
    "0BSD": ("license-0bsd", "Permission to use, copy, modify"),
    "Unlicense": ("unlicense", "This is free and unencumbered"),
}

# Other people's code inside crates; none of it is compiled. Crate, folder, files (the last
# match counts, as in DEP-5), license, and holders where the files themselves name none.
# D-Bus's COPYING also speaks of programs under the GPL alone; the crate leaves those out
# (tools/, test/) but has the manual page of one.
DBUS = ("libdbus-sys", "vendor/dbus")
EMBEDDED = [
    (*DBUS, "*", "AFL-2.1 or GPL-2.0-or-later", ()),
    (*DBUS, "dbus/dbus-hash.c", "AFL-2.1 or GPL-2.0-or-later, and TCL", ()),
    (*DBUS, "dbus/dbus-sysdeps-win.c", "AFL-2.1 or GPL-2.0-or-later, and LGPL-2.1-or-later", ()),
    (*DBUS, "dbus/dbus-server-launchd.*", "MIT", ()),
    (*DBUS, "dbus/dbus-test-tap.*", "MIT", ()),
    (*DBUS, "dbus/versioninfo.rc.in", "FSFULLR-g10, and AFL-2.1 or GPL-2.0-or-later", ()),
    (*DBUS, "doc/dbus-test-tool.1.xml.in", "GPL-2.0-or-later", ("2015 Collabora Ltd.",)),
    (*DBUS, "doc/dbus-update-activation-environment.1.xml.in", "MIT", ("2015 Collabora Ltd.",)),
    (*DBUS, "cmake/modules/COPYING-CMAKE-SCRIPTS", "BSD-3-Clause-CMake", ("the D-Bus authors",)),
    (*DBUS, "cmake/modules/FindGLIB2.cmake", "BSD-3-Clause-CMake", ()),
    (*DBUS, "cmake/modules/Win32Macros.cmake", "BSD-3-Clause-CMake", ()),
    (*DBUS, "cmake/modules/FindDocBookXSL.cmake", "BSD-3-Clause-Toscano", ()),
    (*DBUS, "m4/a*.m4", "FSFAP", ()),
    (*DBUS, "m4/ax_code_coverage.m4", "LGPL-2.1-or-later", ()),
    (*DBUS, "m4/ld-version-script.m4", "FSFULLR", ()),
    (*DBUS, "m4/visibility.m4", "FSFULLR", ()),
    (*DBUS, "m4/pkg.m4", "GPL-2.0-or-later-with-Autoconf-exception", ()),
    ("libsqlite3-sys", "sqlcipher", "*", "BSD-3-Clause-Zetetic, and public-domain", ("SQLite's authors",)),
    ("libsqlite3-sys", "sqlite3", "*", "public-domain", ("SQLite's authors",)),
    ("sqlite-wasm-rs", "shim", "*", "MIT", ("2005-2020 Rich Felker, et al. (musl)",)),
    ("sqlite-wasm-rs", "sqlite3", "*", "public-domain", ("SQLite's authors",)),
    ("sqlite-wasm-rs", "sqlite3mc", "*",
     "MIT, and BSD-3-Clause-Gay, and CC0-1.0, and CC0-1.0 or Apache-2.0, and public-domain",
     ("SQLite's authors", "Joseph Birr-Pixton (fast-pbkdf2, CC0)",
      "Steve Reid and others (SHA-1), Szymon Stefanek and others (Rijndael), the sqleet"
      " authors (ChaCha20-Poly1305): public domain")),
]

# Texts of EMBEDDED licenses, taken from the crates: crate, file, what comes before the
# text, its first and its last words.
SUCH_DAMAGE = "SUCH DAMAGE."
TEXTS = {
    "BSD-3-Clause-Zetetic": ("libsqlite3-sys", "sqlcipher/LICENSE", "Zetetic LLC",
                             "Redistribution and use", SUCH_DAMAGE),
    "BSD-3-Clause-Gay": ("sqlite-wasm-rs", "sqlite3mc/sqlite3mc_amalgamation.c", "Olivier Gay",
                         "Redistribution and use", SUCH_DAMAGE),
    "BSD-3-Clause-CMake": ("libdbus-sys", "vendor/dbus/cmake/modules/COPYING-CMAKE-SCRIPTS", "",
                           "Redistribution and use", SUCH_DAMAGE),
    "BSD-3-Clause-Toscano": ("libdbus-sys", "vendor/dbus/cmake/modules/FindDocBookXSL.cmake", "Toscano",
                             "Redistribution and use", SUCH_DAMAGE),
    "TCL": ("libdbus-sys", "vendor/dbus/dbus/dbus-hash.c", "Tcl distribution",
            "This software is copyrighted", "specified in this license."),
    "FSFAP": ("libdbus-sys", "vendor/dbus/m4/ax_file_escapes.m4", "LICENSE",
              "Copying and distribution", "warranty."),
    "FSFULLR": ("libdbus-sys", "vendor/dbus/m4/visibility.m4", "",
                "This file is free software", "is preserved."),
    "FSFULLR-g10": ("libdbus-sys", "vendor/dbus/dbus/versioninfo.rc.in", "",
                    "This file is free software", "PARTICULAR PURPOSE."),
    "GPL-2.0-or-later-with-Autoconf-exception": (
        "libdbus-sys", "vendor/dbus/m4/pkg.m4", "", "This program is free software", "rest of that program."),
}

# Texts Debian systems carry, and two that need no copy here.
COMMON = "Debian systems carry the full text in\n/usr/share/common-licenses/"
POINTERS = {
    "GPL-3.0-or-later": """\
This program is free software: you can redistribute it and/or modify it under the terms of
the GNU General Public License as published by the Free Software Foundation, either version
3 of the License, or (at your option) any later version. It comes with no warranty.

""" + COMMON + "GPL-3.",
    "Apache-2.0": COMMON + "Apache-2.0.",
    "CC0-1.0": COMMON + "CC0-1.0.",
    "GPL-2.0-or-later": "Version 2 of the GNU General Public License, or any later version.\n" + COMMON + "GPL-2.",
    "LGPL-2.1-or-later": "Version 2.1 of the GNU Lesser General Public License, or any later\nversion. "
                         + COMMON + "LGPL-2.1.",
    "AFL-2.1": "The Academic Free License, version 2.1. The full text is in the source package:\n"
               "vendor/dbus/COPYING inside the libdbus-sys crate. None of that code is in the program.",
    "public-domain": "Its authors gave it to the public domain, or disclaim copyright. SQLite's:\n"
                     "https://sqlite.org/copyright.html",
}

# Words in a file's own notice, and the license its paragraph must then name.
SIGNS = [
    (r"Permission is hereby granted, free of charge, to any person", "MIT"),
    (r"Redistributions of source code must retain", "BSD-3-Clause"),
    (r"Licensed under the Academic Free License", "AFL-2.1"),
    (r"terms of the GNU (Lesser|Library) General Public License", "LGPL-"),
    (r"terms of the GNU General Public License|\(GPL-2\+\)", "GPL-"),
    (r"CC0 Public Domain Dedication|Creative Commons CC0", "CC0-1.0"),
    (r"Apache Public License 2\.0|Licensed under the Apache License", "Apache-2.0"),
    (r"Mozilla Public License", "MPL-"),
    (r"Copying and distribution of this file, with or without", "FSFAP"),
    (r"gives unlimited permission to copy", "FSFULLR"),
    (r"code from the Tcl distribution", "TCL"),
    (r"placed in the public domain|author disclaims copyright|100% public domain", "public-domain"),
]
SIGNS = [(re.compile(sign, re.I), license_) for sign, license_ in SIGNS]
# The short form: "SPDX-License-Identifier: MIT OR Apache-2.0" (older files write "/").
SPDX = re.compile(r"SPDX-License-Identifier:", re.I)

COMMENT = re.compile(r"^(?:[\s*#/;!]|<!--|dnl\b)+|\s*(?:\*/|-->)\s*$")
TITLES = re.compile(r"(The )?MIT License( \(MIT\))?|UNICODE LICENSE V3|COPYRIGHT AND PERMISSION NOTICE", re.I)
LEGAL = re.compile(r"(licen[cs]e|copying|notice|authors)([-.].*)?", re.I)
NOTICE = re.compile(r"(?:Copyright:?\s+(?:(?:\(c\)|©)\s*)?|(?:@author )?\(c\)\s*)(?:(?:19|20)\d\d|(?<=@author \(c\) )\w).*",
                    re.I)


def fail(message):
    sys.exit(f"deb-copyright: {message}")


def read(path):
    return path.read_text(encoding="utf-8", errors="replace")


def words(text):
    """The text on one line, without the final full stop, which some crates leave out."""
    return " ".join(text.split()).rstrip(".")


def lines(text):
    """The text's lines without comment signs."""
    return [COMMENT.sub("", line).rstrip() for line in text.splitlines()]


def paragraph(text):
    return "\n".join(f" {line.rstrip()}" if line.strip() else " ." for line in text.strip().splitlines())


def names(terms):
    return set(terms.replace(",", " ").split()) - {"and", "or"}


def license_file(crate, name):
    """The crate's file with this license, whatever its name's case."""
    files = {path.name.lower(): path for path in sorted(crate.iterdir()) if path.is_file()}
    start = FULL[name][0] if name in FULL else "license-apache"
    found = [path for lower, path in files.items() if lower.startswith(start)]
    return found[0] if found else files.get("license")


def notice(text):
    """The copyright notice before a license text, as it is."""
    kept = [line.strip() for line in text.splitlines()]
    return [line for line in kept if line and not TITLES.fullmatch(line)]


def apache_notice(text):
    """The copyright lines of an Apache license file, not the blank one it has for others."""
    kept = [line.strip() for line in text.splitlines()]
    return [line for line in kept if line.startswith("Copyright ") and "yyyy" not in line]


def same(line):
    """The notice without its signs, to tell whether two say the same."""
    return re.sub(r"\(c\)|©|copyright|\W", "", line.lower())


def notices(paths):
    """Every dated copyright line in these files, once, in alphabetical order."""
    found = set()
    for path in paths:
        if path.name == "COPYING":
            continue  # its copyright lines are about the license texts
        text = lines(read(path))
        for number, line in enumerate(text):
            match = NOTICE.search(line)
            if not match:
                continue
            # In program output the line ends at an escape or quote; in prose, where it goes on.
            kept = re.split(r'\\|"|; released under| and it is hereby', match.group())[0].strip()
            # A year alone: the names are on the next line.
            if re.fullmatch(r"\D*[\d, -]+", kept):
                kept += " " + text[number + 1].strip()
            found.add(" ".join(kept.split()))
    return sorted(found)


def embedded(crate, name):
    """(files, holders, license) for each EMBEDDED entry of this crate, its files checked."""
    entries = [entry for entry in EMBEDDED if entry[0] == name]
    matched = {number: [] for number in range(len(entries))}
    for folder in sorted({entry[1] for entry in entries}):
        if not (crate / folder).is_dir():
            fail(f"{crate.name}: no {folder} any more; update EMBEDDED")
        for path in sorted(path for path in (crate / folder).rglob("*") if path.is_file()):
            inner = path.relative_to(crate / folder).as_posix()
            last = [number for number, entry in enumerate(entries)
                    if entry[1] == folder and fnmatch(inner, entry[2])]
            if not last:
                fail(f"{crate.name}: {folder}/{inner} is not covered; read it and update EMBEDDED")
            matched[last[-1]].append(path)
    for number, (_, folder, pattern, terms, more) in enumerate(entries):
        paths = matched[number]
        if not paths:
            fail(f"{crate.name}: nothing matches {folder}/{pattern} any more; update EMBEDDED")
        check_signs(crate, paths, terms)
        holders = notices(paths) + list(more)
        if not holders:
            fail(f"{crate.name}: {folder}/{pattern} names nobody; add the holders to EMBEDDED")
        yield f"{folder}/{pattern}", holders, terms


def check_signs(crate, paths, terms):
    """Fail if a file's own notice names a license that isn't in terms."""
    for path in paths:
        if LEGAL.fullmatch(path.name):
            continue
        text = lines(read(path))
        flat = " ".join(" ".join(text).split())
        says = [license_ for sign, license_ in SIGNS if sign.search(flat)]
        for line in text:
            for expression in SPDX.split(line)[1:]:
                # In a comment that ends on the same line, it ends there too.
                expression = expression.split("*/")[0].strip()
                says += spdx_names(expression) or [f"an SPDX line that can't be read ({expression!r})"]
        for license_ in says:
            if not any(f"{name}-".lower().startswith(f"{license_.rstrip('-')}-".lower()) for name in names(terms)):
                fail(f"{crate.name}: {path.relative_to(crate)} says {license_.rstrip('-')},"
                     f" its paragraph {terms!r}; read it and update EMBEDDED")


def spdx_names(expression):
    """The licenses (and exceptions) in an SPDX expression; none unless all of it can be read."""
    found = re.sub(r"[()]", " ", expression.replace("/", " OR ")).split()
    joins = [word.upper() in ("AND", "OR", "WITH") for word in found]
    # Names and joining words by turns, a name first and last.
    if len(found) % 2 == 0 or joins != [number % 2 == 1 for number in range(len(found))]:
        return []
    if not all(re.fullmatch(r"[\w.+-]+", word) for word in found):
        return []
    return [re.sub(r"\+$", "-or-later", name) for name in found[::2]]


def own_files(crate, name):
    """The crate's files outside EMBEDDED; fail on another library's among them."""
    known = {crate / entry[1] for entry in EMBEDDED if entry[0] == name}
    for path in sorted(crate.rglob("*")):
        inner = path.relative_to(crate)
        if not path.is_file() or known.intersection(path.parents):
            continue
        # Small C files are the crate's own build probes.
        if path.name.upper().startswith("NOTICE") or (len(inner.parts) > 1 and (
                LEGAL.fullmatch(path.name)
                or path.suffix in (".c", ".cc", ".cpp") and path.stat().st_size > 20_000)):
            fail(f"{crate.name}: {inner} is not covered; read it and update EMBEDDED")
        yield path


def crate_holders(crate, package, ids, texts):
    """The crate's copyright notices, from its license files, else its named authors."""
    holders = []
    licensed = False
    # Apache's last: the others ask for their notice word for word, so theirs is kept.
    for i in sorted(ids, key=lambda i: i not in FULL):
        path = license_file(crate, i)
        if path is None:
            continue
        if i not in FULL:
            if "Apache License" in read(path):
                licensed = True
                known = [same(line) for line in holders]
                holders += [line for line in apache_notice(read(path)) if same(line) not in known]
            elif len(ids) == 1 or path.name.lower() != "license":
                fail(f"{crate.name}: {path.name} is not the {i} license as we know it")
            continue
        before, start, after = read(path).partition(FULL[i][1])
        if not start:
            fail(f"{crate.name}: {path.name} is not the {i} license as we know it")
        text = start + after
        if words(texts.setdefault(i, text)) != words(text):
            fail(f"{crate.name}: {path.name} differs from the other {i} texts")
        holders += [line for line in notice(before) if line not in holders]
        # Unicode's notice is for its tables; the crate's own must come from elsewhere.
        licensed = licensed or i != "Unicode-3.0"
    if licensed and all("Unicode, Inc" in holder for holder in holders):
        holders = [re.sub(r"\s*<.*>", "", person) for person in package.get("authors", [])] + holders
    if all("Unicode, Inc" in holder for holder in holders):
        if crate.name not in NO_LICENSE_FILE:
            fail(f"{crate.name}: no license file or author found; read it and update NO_LICENSE_FILE")
        holders.append(NO_LICENSE_FILE[crate.name])
    return holders


def main(vendor):
    crates = sorted(path.parent for path in vendor.glob("*/Cargo.toml"))
    if not crates:
        fail(f"no crates in {vendor}")
    texts = {}
    out = [HEAD]
    used = {"GPL-3.0-or-later"}

    def stanza(files, holders, terms):
        out.append(f"Files: {files}\nCopyright: " + "\n ".join(holders) + f"\nLicense: {terms}\n")
        used.update(names(terms))

    for crate in crates:
        package = tomllib.loads(read(crate / "Cargo.toml"))["package"]
        name = package["name"]
        terms = package.get("license", "").replace("/", " OR ")
        ids = [i for i in re.sub(r"[()]", " ", terms).split() if i not in ("AND", "OR")]
        if not ids or [i for i in ids if i not in FULL and i != "Apache-2.0"]:
            fail(f"{crate.name}: unknown license {terms!r}")
        # DEP-5: "(a or b) and c" is written "a or b, and c".
        dep5 = re.sub(r"\((.*)\) AND ", r"\1, AND ", terms)
        dep5 = dep5.replace(" OR ", " or ").replace(" AND ", " and ")
        check_signs(crate, own_files(crate, name), dep5)
        stanza(f"vendor/{crate.name}/*", crate_holders(crate, package, ids, texts), dep5)
        for files, holders, inner_terms in embedded(crate, name):
            stanza(f"vendor/{crate.name}/{files}", holders, inner_terms)
        for license_, (owner, file, after, first, last) in TEXTS.items():
            if owner == name:
                text = "\n".join(lines(read(crate / file)))
                found = re.search(re.escape(after) + r".*?(" + re.escape(first) + r".*?" + re.escape(last) + ")",
                                  text, re.S)
                if not found:
                    fail(f"{crate.name}: the {license_} text is not in {file} any more; update TEXTS")
                texts[license_] = found.group(1)

    for i in sorted(used):
        text = POINTERS.get(i) or texts.get(i) or fail(f"no text found for {i}")
        out.append(f"License: {i}\n{paragraph(text)}\n")
    sys.stdout.write("\n".join(out))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__.splitlines()[0])
    main(Path(sys.argv[1]))
