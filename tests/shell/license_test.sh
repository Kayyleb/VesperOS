#!/bin/sh
# license_test.sh
#
# The project's license is stated the same way everywhere: LICENSE is the unmodified GPL-3
# text, and what we ship (Plasma packages, vesper-search, the image) says GPL-3.0-or-later.
#
# Author: Kayyleb
# Created: 2026-12-21
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# The text as published at https://www.gnu.org/licenses/gpl-3.0.txt.
want=3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986
got=$(python3 -c 'import hashlib; print(hashlib.sha256(open("LICENSE", "rb").read()).hexdigest())')
[ "$got" = "$want" ] || fail "LICENSE is not the unmodified GPL-3 text"

python3 - <<'PY' || fail "a Plasma package doesn't state the license"
import json, pathlib, sys
files = [f for folder in ("config/includes.chroot", "src")
         for f in sorted(pathlib.Path(folder).rglob("usr/**/metadata.json"))]
bad = [str(f) for f in files
       if json.loads(f.read_text())["KPlugin"].get("License") != "GPL-3.0-or-later"]
if len(files) < 6:
    bad = [f"only {len(files)} metadata.json found"]
print("\n".join(bad), file=sys.stderr, end="\n" if bad else "")
sys.exit(bool(bad))
PY

grep -qx 'license = "GPL-3.0-or-later"' src/vesper-search/Cargo.toml ||
    fail "Cargo.toml doesn't state the license"
# The first Files paragraph is Vesper's own; the crates' follow.
for package in vesper-branding vesper-launcher vesper-search vesper-settings vesper-startup-screen vesper-theme; do
    grep -A 2 -Fx 'Files: *' src/$package/debian/copyright | grep -qx 'License: GPL-3.0-or-later' ||
        fail "the $package package doesn't state its license"
done
# The first paragraph is Vesper's own; a later one gives live-build's license.
sed -n '1,/^$/p' config/includes.chroot/usr/share/doc/vesper/copyright |
    grep -qx 'License: GPL-3.0-or-later' || fail "the image doesn't state Vesper's license"
for f in README.md CONTRIBUTING.md; do
    # shellcheck disable=SC2016 # literal backquotes
    grep -q '`GPL-3.0-or-later`' "$f" || fail "$f doesn't state the license"
done
grep -q 'blob/main/LICENSE">GPL, version 3 or later<' site/index.html ||
    fail "the website doesn't state the license"
# The icons' license and credits are in their package.
for doc in COPYING AUTHORS; do
    grep -qx "$doc" src/vesper-icons-fluent/debian/docs || fail "the icon package leaves out Fluent's $doc"
done

echo "license_test: ok"
