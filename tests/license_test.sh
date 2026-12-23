#!/bin/sh
# The project's license is stated the same way everywhere: LICENSE is the unmodified GPL-3
# text, and what we ship (Plasma packages, vesper-search, the image) says GPL-3.0-or-later.
set -eu

cd "$(dirname "$0")/.."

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
files = sorted(pathlib.Path("config/includes.chroot/usr/share").rglob("metadata.json"))
bad = [str(f) for f in files
       if json.loads(f.read_text())["KPlugin"].get("License") != "GPL-3.0-or-later"]
if not files:
    bad = ["no metadata.json found"]
print("\n".join(bad), file=sys.stderr, end="\n" if bad else "")
sys.exit(bool(bad))
PY

grep -qx 'license = "GPL-3.0-or-later"' src/vesper-search/Cargo.toml ||
    fail "Cargo.toml doesn't state the license"
# The first Files paragraph is Vesper's own; the crates' follow.
grep -A 2 -Fx 'Files: *' src/vesper-search/debian/copyright |
    grep -qx 'License: GPL-3.0-or-later' ||
    fail "the vesper-search package doesn't state its license"
# The first paragraph is Vesper's own; a later one gives live-build's license.
sed -n '1,/^$/p' config/includes.chroot/usr/share/doc/vesper/copyright |
    grep -qx 'License: GPL-3.0-or-later' || fail "the image doesn't state Vesper's license"
for f in README.md CONTRIBUTING.md; do
    # shellcheck disable=SC2016 # literal backquotes
    grep -q '`GPL-3.0-or-later`' "$f" || fail "$f doesn't state the license"
done
grep -q 'blob/main/LICENSE">GPL, version 3 or later<' site/index.html ||
    fail "the website doesn't state the license"
# The icons' license and credits go into the image with them.
# shellcheck disable=SC2016
grep -q '^	\[ -s "/usr/share/doc/fluent-icon-theme/$doc" \]' config/hooks/live/0155-icons.hook.chroot ||
    fail "the icons hook doesn't check for Fluent's license and credits"

echo "license_test: ok"
