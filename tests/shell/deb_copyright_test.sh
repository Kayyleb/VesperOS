#!/bin/sh
# deb_copyright_test.sh
#
# tools/build/deb-copyright.py on made-up crates: what it writes, and that it stops rather than
# guess. The real crates are read in CI's deb job, which compares the result with the
# committed debian/copyright.
#
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
root=$PWD
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

vendor=$work/vendor
one=$vendor/one-1.0.0
two=$vendor/two-2.0.0
sys=$vendor/sys-3.0.0
bare=$vendor/bare-4.0.0
crate() { printf '[package]\nname = "%s"\n%s\n' "$2" "$3" >"$1/Cargo.toml"; }
reset() {
    rm -rf "${work:?}/vendor"
    mkdir -p "$one/src" "$two" "$sys/lib/m4" "$bare"
    crate "$one" one 'license = "MIT/Apache-2.0"'
    printf 'The MIT License (MIT)\n\nCopyright (c) 2020 Ann <ann@example.test> and others\n\nPermission is hereby granted, free\nof charge.\n' \
        >"$one/LICENSE-MIT"
    # Lower case, indented, and without the final full stop, as Microsoft's crates have it.
    crate "$two" two 'license = "(MIT OR Apache-2.0) AND Unicode-3.0"'
    printf '    MIT License\n\n    Copyright (c) Example Corporation.\n\n    Permission is hereby granted,\n    free of charge\n' \
        >"$two/license-mit"
    printf 'Copyright © 2021 Unicode, Inc.\n\nNOTICE TO USER: read.\n' >"$two/LICENSE-UNICODE"
    crate "$sys" sys 'license = "MIT"
authors = ["Bob <bob@example.test>"]'
    printf 'Permission is hereby granted, free of charge.\n' >"$sys/LICENSE"
    printf '/*\n * Copyright 2015\n * Cat and Dan\n *\n * Redistributions of source code must retain this. DAMAGE.\n */\n' >"$sys/lib/a.c"
    printf 'dnl (C) 2003 Eve <eve at example dot test>\ndnl Copying and distribution of this file, with or without change.\n' >"$sys/lib/m4/x.m4"
    printf 'puts("Copyright (C) 2004 Fay\\n");\n/* Copyright 2015 */\n/* Cat and Dan */\n' >"$sys/lib/b.c"
    crate "$bare" bare 'license = "MIT"'
}
cat >"$work/run.py" <<'PY'
import importlib.util
import sys
from pathlib import Path

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("deb_copyright", sys.argv[1])
script = importlib.util.module_from_spec(spec)
spec.loader.exec_module(script)
script.EMBEDDED = [("sys", "lib", "*", "BSD-3-Clause-Cat, and public-domain", ("Gus",)),
                   ("sys", "lib", "m4/*.m4", "FSFAP", ())]
script.TEXTS = {"BSD-3-Clause-Cat": ("sys", "lib/a.c", "Cat and Dan", "Redistributions", "DAMAGE."),
                "FSFAP": ("sys", "lib/m4/x.m4", "", "Copying and", "change.")}
script.NO_LICENSE_FILE = {"bare-4.0.0": "the bare authors"}
script.main(Path(sys.argv[2]))
PY
copyright() {
    python3 -I "$work/run.py" "$root/tools/build/deb-copyright.py" "$vendor" >"$work/copyright" 2>"$work/err"
}
refuses() {
    if copyright; then fail "accepted $1"; fi
    grep -Fq "$2" "$work/err" || { cat "$work/err" >&2; fail "wrong message for $1"; }
    reset
}

reset
copyright || { cat "$work/err" >&2; fail "deb-copyright"; }
sed -n '/^Files: vendor/,/^License: Apache/p' "$work/copyright" | sed '$d' >"$work/stanzas"
diff -u - "$work/stanzas" <<'WANT' || fail "the crates' paragraphs"
Files: vendor/bare-4.0.0/*
Copyright: the bare authors
License: MIT

Files: vendor/one-1.0.0/*
Copyright: Copyright (c) 2020 Ann <ann@example.test> and others
License: MIT or Apache-2.0

Files: vendor/sys-3.0.0/*
Copyright: Bob
License: MIT

Files: vendor/sys-3.0.0/lib/*
Copyright: Copyright (C) 2004 Fay
 Copyright 2015 Cat and Dan
 Gus
License: BSD-3-Clause-Cat, and public-domain

Files: vendor/sys-3.0.0/lib/m4/*.m4
Copyright: (C) 2003 Eve <eve at example dot test>
License: FSFAP

Files: vendor/two-2.0.0/*
Copyright: Copyright (c) Example Corporation.
 Copyright © 2021 Unicode, Inc.
License: MIT or Apache-2.0, and Unicode-3.0

WANT
grep -A 2 -Fx 'License: MIT' "$work/copyright" | grep -Fxq ' of charge.' || fail "no MIT text"
grep -A 1 -Fx 'License: BSD-3-Clause-Cat' "$work/copyright" |
    grep -Fxq ' Redistributions of source code must retain this. DAMAGE.' || fail "no text from inside a crate"

# Crates under the Apache license alone: a notice of their own, else the named author. The blank
# notice that the license has for others is nobody's.
apache() {
    crate "$one" one "license = \"Apache-2.0\"
$1"
    rm "$one/LICENSE-MIT"
    printf '   Apache License\n\n   Copyright [yyyy] [name of copyright owner]\n   Copyright {yyyy} {name}\n%s' "$2" >"$one/$3"
}
holders() { sed -n '/^Files: vendor\/one-/,/^License: /p' "$work/copyright"; }
expect() { # HOLDER LICENSE WHAT
    copyright || { cat "$work/err" >&2; fail "refused $3"; }
    printf 'Files: vendor/one-1.0.0/*\nCopyright: %s\nLicense: %s\n' "$1" "$2" >"$work/want"
    holders | diff -u "$work/want" - || fail "$3"
    reset
}
apache 'authors = ["Hal <hal@example.test>"]' '' LICENSE-APACHE
expect Hal Apache-2.0 "an Apache-only crate with a named author"
apache 'authors = ["Hal <hal@example.test>"]' '   Copyright The Ida Authors' LICENSE
expect 'Copyright The Ida Authors' Apache-2.0 "an Apache-only crate with a notice"
apache '' '' LICENSE-APACHE
refuses "an Apache-only crate that names nobody" "one-1.0.0: no license file or author found"
apache 'authors = ["Hal"]' '' other
refuses "an Apache-only crate without a license file" "one-1.0.0: no license file or author found"
apache 'authors = ["Hal"]' '' LICENSE
echo 'Do what you want.' >"$one/LICENSE"
refuses "another text called Apache's" "LICENSE is not the Apache-2.0 license"
# Both licenses: MIT's exact notice, and what only Apache's file says.
printf 'Apache License\nCopyright 2020 Ann <ann@example.test> and others\n' >"$one/LICENSE-APACHE"
expect 'Copyright (c) 2020 Ann <ann@example.test> and others' 'MIT or Apache-2.0' "the same notice in both files"
printf 'Apache License\nCopyright 2021 Jo\n' >"$one/LICENSE-APACHE"
expect "$(printf 'Copyright (c) 2020 Ann <ann@example.test> and others\n Copyright 2021 Jo')" 'MIT or Apache-2.0' \
    "another notice in Apache's file"
mv "$one/LICENSE-MIT" "$one/LICENSE"
expect 'Copyright (c) 2020 Ann <ann@example.test> and others' 'MIT or Apache-2.0' "one LICENSE file, MIT's"

# SPDX lines in files must name what their paragraph names.
spdx() { printf '// SPDX-License-Identifier: %s\n' "$1" >"$one/src/lib.rs"; }
for good in MIT 'MIT OR Apache-2.0' '(apache-2.0 OR mit)' '( MIT ) AND(Apache-2.0)' MIT/Apache-2.0 'MIT */ int one; /* a word'; do
    spdx "$good"
    copyright || { cat "$work/err" >&2; fail "refused SPDX $good"; }
done
while IFS='|' read -r bad names; do
    spdx "$bad"
    refuses "SPDX $bad in a crate under MIT or Apache-2.0" "src/lib.rs says $names, its paragraph"
done <<'BAD'
BSD-3-Clause|BSD-3-Clause
MIT AND BSD-3-Clause|BSD-3-Clause
MIT AND ( BSD-3-Clause OR ISC )|BSD-3-Clause
MIT AND(GPL-2.0-only)|GPL-2.0-only
MIT OR GPL-2.0+|GPL-2.0-or-later
Apache-2.0 WITH LLVM-exception|LLVM-exception
MIT-0|MIT-0
MIT */ /* SPDX-License-Identifier: ISC */|ISC
BAD
# What can't be read to its end is refused, not taken for its readable start.
for bad in '?' 'MIT ISC MIT' 'MIT, BSD-3-Clause' 'MIT && GPL-2.0-only' 'MIT GPL-2.0-only' 'MIT AND' 'MIT OR AND ISC' ''; do
    spdx "$bad"
    refuses "SPDX '$bad'" "src/lib.rs says an SPDX line that can't be read ('$bad'), its paragraph"
done
printf '/* SPDX-License-Identifier: BSD-3-Clause */\n' >"$sys/lib/c.c"
copyright || { cat "$work/err" >&2; fail "refused an SPDX line that a longer name covers"; }
printf '/* SPDX-License-Identifier: MIT */\n' >"$sys/lib/c.c"
refuses "an embedded file with another SPDX line" "lib/c.c says MIT"

crate "$one" one 'license = "WTFPL"'
refuses "an unknown license" "unknown license"
crate "$one" one ''
refuses "a crate without a license" "unknown license"
echo 'But not on Sundays.' >>"$two/license-mit"
refuses "a changed license text" "license-mit differs from the other MIT texts"
echo 'Do what you want.' >"$one/LICENSE-MIT"
refuses "another text called MIT" "is not the MIT license"
rm "$one/LICENSE-MIT"
refuses "a crate without a license file" "one-1.0.0: no license file or author found"
rm "$two/license-mit"
refuses "a crate whose only notice is Unicode's" "two-2.0.0: no license file or author found"
mv "$bare" "$vendor/bare-4.0.1"
refuses "a new version of a crate a person read" "bare-4.0.1: no license file"
touch "$one/NOTICE"
refuses "a NOTICE file" "NOTICE is not covered"
mkdir "$one/lib" && touch "$one/lib/COPYING"
refuses "a library inside a crate" "lib/COPYING is not covered"
head -c 30000 /dev/zero >"$one/src/big.c"
refuses "a big C file inside a crate" "src/big.c is not covered"
echo '// This is placed in the public domain.' >"$one/src/lib.rs"
refuses "a file of a crate under another license" "src/lib.rs says public-domain"
printf '# Redistributions of source\n# code must retain this\n' >"$sys/lib/m4/y.m4"
refuses "an embedded file under another license" "lib/m4/y.m4 says BSD-3-Clause"
mv "$sys/lib" "$work/gone"
refuses "an embedded library that is gone" "no lib any more"
rm "$sys/lib/m4/x.m4"
refuses "an embedded file that is gone" "nothing matches lib/m4/*.m4"
sed 's/DAMAGE/HARM/' "$sys/lib/a.c" >"$work/a.c" && cp "$work/a.c" "$sys/lib/a.c"
refuses "an embedded license text that changed" "the BSD-3-Clause-Cat text is not in lib/a.c"
mv "$vendor" "$work/all" && mkdir "$vendor"
refuses "no crates" "no crates in"
echo 'PASS: deb-copyright.py'
