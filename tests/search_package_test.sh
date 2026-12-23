#!/bin/sh
# vesper-search's Debian package, as far as it can be checked without Debian's tools: the
# files in src/vesper-search/debian, tools/build-deb.sh's first step with stand-ins for
# cargo, tar and xz, tools/deb-copyright.py on made-up crates, and how the Makefile and CI
# use them. The real build, lintian and the rebuild from source run in CI's deb job.
set -eu
cd "$(dirname "$0")/.."
root=$PWD
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

python3 -I - <<'PY'
import os
import re
import subprocess
import tomllib
from pathlib import Path

crate = Path("src/vesper-search")
debian = crate / "debian"


def read(name):
    return (debian / name).read_text(encoding="utf-8")


# Version: upstream's is Cargo's, the revision ends in +deb13, above the images' 0.1.0.
cargo = tomllib.loads((crate / "Cargo.toml").read_text())["package"]["version"]
lock = tomllib.loads((crate / "Cargo.lock").read_text())["package"]
assert [p["version"] for p in lock if p["name"] == "vesper-search"] == [cargo], "Cargo.lock's version"
entries = re.findall(r"^vesper-search \((\S+)\) (\S+); urgency=\w+$", read("changelog"), re.M)
assert len(entries) == read("changelog").count("vesper-search ("), "a malformed changelog entry"
keys = []
for version, suite in entries:
    match = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)-([1-9]\d*)\+deb13", version)
    assert match, f"version {version}: want X.Y.Z-N+deb13"
    assert suite == "trixie", suite
    keys.append(tuple(map(int, match.groups())))
assert keys == sorted(set(keys), reverse=True), "changelog versions must go up"
assert keys[-1] == (0, 1, 0, 1), "the first package's entry is gone"
assert entries[0][0].rpartition("-")[0] == cargo, "changelog and Cargo.toml differ"

# The project's address only, never a person's.
people = set(re.findall(r"^ -- (.*?)  \w", read("changelog"), re.M))
people |= set(re.findall(r"^Maintainer: (.*)$", read("control"), re.M))
assert people == {"Vesper <vesper@example.invalid>"}, people
for path in debian.rglob("*"):
    if path.is_file():
        mail = set(re.findall(r"[\w.+-]+@[\w-]+\.[\w.-]+", path.read_text(encoding="utf-8")))
        assert mail <= {"vesper@example.invalid"}, f"{path}: {mail}"

assert read("source/format") == "3.0 (quilt)\n"
assert os.access(debian / "rules", os.X_OK), "debian/rules is not executable"

# No conffiles, no maintainer scripts, and nothing that would turn the service on.
known = {"changelog", "clean", "control", "copyright", "install", "rules", "source"}
assert {p.name for p in debian.iterdir() if not p.name.startswith(".")} == known, "files in debian/"
installs = [line.split() for line in read("install").splitlines()]
assert all(target.startswith("usr/") for _, target in installs), installs
rules = read("rules")
assert re.search(r"^override_dh_installsystemduser:\n(?!\t)", rules + "\n", re.M), "user service hook"
# Everything in data/ is packaged.
assert {source for source, _ in installs} == {f"data/{p.name}" for p in (crate / "data").iterdir()
                                              if not p.name.startswith(".")} | {
    "debian/target/release/vesper-search"}, installs
assert "--release --frozen --offline" in rules, "the build could use the network"
assert "--remap-path-prefix=$(CURDIR)/=" in rules, "the build folder's path would be in the binary"

# Dependencies dpkg-shlibdeps can't find, and the image's Build-Depends.
depends = read("control").partition("\nPackage: ")[2]
for need in ("kde-cli-tools,", "libsqlite3-0 (>= 3.42.0),", "${shlibs:Depends},"):
    assert f"\n {need}" in depends, f"missing dependency {need}"
builds = re.search(r"^Build-Depends:\n((?: .*\n)+)", read("control"), re.M).group(1)
builds = {re.match(r"[\w.+-]+", item.strip()).group() for item in builds.split(",") if item.strip()}
builds = (builds - {"debhelper-compat"}) | {"debhelper", "build-essential", "lintian"}
image = set(Path("tools/deb-build.Dockerfile").read_text().split())
assert builds <= image, f"not in tools/deb-build.Dockerfile: {builds - image}"

# Exactly the crates of Cargo.lock are in debian/copyright, and every license has a text.
crates = {f"{p['name']}-{p['version']}" for p in lock if p["name"] != "vesper-search"}
copyright_ = read("copyright")
listed = re.findall(r"^Files: vendor/([^/\n]+)/\*$", copyright_, re.M)
assert len(listed) == len(set(listed)) and set(listed) == crates, (
    f"debian/copyright and Cargo.lock differ, run make deb-copyright: {set(listed) ^ crates}")
used = set()
for terms in re.findall(r"^Copyright: .*\n(?: .*\n)*License: (.*)$", copyright_, re.M):
    used |= set(terms.replace(",", " ").split()) - {"and", "or"}
texts = re.findall(r"^License: (\S+)\n .", copyright_, re.M)
assert set(texts) == used and len(texts) == len(used), set(texts) ^ used

# The Makefile: only vendoring has the network.
plan = subprocess.run(["make", "-n", "deb", "deb-rebuild", "deb-copyright"], text=True,
                      capture_output=True, check=True).stdout
steps = {m.group(2): "--network none" in m.group(1)
         for m in re.finditer(r"^docker run (.*) sh tools/build-deb.sh (\w+) dist$", plan, re.M)}
assert steps == {"fetch": False, "build": True, "rebuild": True, "copyright": False}, steps

# CI builds, rebuilds and uploads both; the ISO job installs that .deb.
workflow = Path(".github/workflows/build-iso.yml").read_text()
job = re.search(r"^  deb:\n(.*?)^  \S", workflow, re.M | re.S).group(1)
assert job.index("run: make deb\n") < job.index("run: make deb-rebuild\n") < job.index("name: vesper-search-deb")
source = job.partition("name: vesper-search-source")[2]
for pattern in ("dist/*.dsc", "dist/*.tar.xz"):
    assert pattern in source, f"CI doesn't upload {pattern}"
assert "if-no-files-found: error" in source
assert 'make iso VESPER_DEB="$(ls dist/vesper-search_*_amd64.deb)"' in workflow
PY
echo 'PASS: versions, package files, licenses, Makefile and CI agree'

# tools/build-deb.sh fetch, in a copy with a second revision in the changelog.
tree=$work/tree
mkdir -p "$tree/tools" "$tree/src/vesper-search/src" "$work/bin"
cp tools/build-deb.sh "$tree/tools/"
cp LICENSE "$tree/"
cp -R src/vesper-search/debian src/vesper-search/Cargo.toml src/vesper-search/Cargo.lock \
    src/vesper-search/data "$tree/src/vesper-search/"
crate=$tree/src/vesper-search
mkdir "$crate/target"
touch "$crate/src/main.rs" "$crate/src/.hidden" "$crate/target/built"
version=$(sed -n 's/^version = "\(.*\)"$/\1/p' "$crate/Cargo.toml" | head -n 1)
cat >"$crate/debian/changelog" <<LOG
vesper-search ($version-2+deb13) trixie; urgency=medium

  * Packaging only.

 -- Vesper <vesper@example.invalid>  Wed, 03 Feb 2027 00:00:00 +0000

vesper-search ($version-1+deb13) trixie; urgency=medium

  * New.

 -- Vesper <vesper@example.invalid>  Tue, 02 Feb 2027 00:00:00 +0000

vesper-search (0.0.9-1+deb13) trixie; urgency=medium

  * Old.

 -- Vesper <vesper@example.invalid>  Mon, 01 Feb 2027 00:00:00 +0000
LOG
echo 'print("notices")' >"$tree/tools/deb-copyright.py"
cat >"$work/bin/cargo" <<'FAKE'
#!/bin/sh
echo "cargo $*" >>"$CALLS"
[ ! -e "$BREAK" ] || exit 1
for last; do :; done
mkdir "$last" && echo crate >"$last/lib.rs"
FAKE
cat >"$work/bin/tar" <<'FAKE'
#!/bin/sh
echo "tar $*" >>"$CALLS"
for last; do :; done
(cd "$2" && find "$last" -type f | LC_ALL=C sort) >"$2/pack.tar"
FAKE
printf '#!/bin/sh\ncat\n' >"$work/bin/xz"
chmod +x "$work/bin/"*
fetch() {
    : >"$work/calls"
    CALLS=$work/calls BREAK=$work/break PATH=$work/bin:$PATH \
        sh "$tree/tools/build-deb.sh" fetch "$work/out" >"$work/log" 2>&1
}

if fetch; then fail "fetch accepted a debian/copyright that doesn't match the crates"; fi
grep -Fq 'make deb-copyright' "$work/log" || fail "no hint about make deb-copyright"
[ ! -e "$work/out/vesper-search_$version.orig.tar.xz" ] || fail "packed after a failed check"
echo notices >"$crate/debian/copyright"
fetch || { cat "$work/log" >&2; fail "fetch"; }
if grep -q '^cargo' "$work/calls"; then fail "vendored again with the same Cargo.lock"; fi
[ "$(grep -c -- '--mtime=Tue, 02 Feb 2027 00:00:00 +0000 ' "$work/calls")" = 2 ] ||
    fail "the .orig archives are not dated by the version's first entry"
LC_ALL=C sort >"$work/want" <<LIST
vesper-search-$version/Cargo.lock
vesper-search-$version/Cargo.toml
vesper-search-$version/LICENSE
vesper-search-$version/data/org.vesper.Search.service
vesper-search-$version/data/vesper-search.desktop
vesper-search-$version/data/vesper-search.service
vesper-search-$version/src/main.rs
LIST
diff -u "$work/want" "$work/out/vesper-search_$version.orig.tar.xz" || fail "what the program's .orig holds"
echo vendor/lib.rs | diff -u - "$work/out/vesper-search_$version.orig-vendor.tar.xz" ||
    fail "what the crates' .orig holds"

# A changed Cargo.lock vendors again; a failed download isn't taken for a finished one.
echo '# changed' >>"$crate/Cargo.lock"
touch "$work/break"
if fetch; then fail "a failed cargo vendor passed"; fi
[ ! -e "$work/out/vendor.lock" ] || fail "a failed cargo vendor counts as done"
rm "$work/break"
fetch || fail "fetch after a failed one"
grep -q '^cargo vendor --locked --versioned-dirs ' "$work/calls" || fail "crates not vendored again"

sed 's/^version = .*/version = "9.9.9"/' src/vesper-search/Cargo.toml >"$crate/Cargo.toml"
if fetch; then fail "accepted a changelog without Cargo.toml's version"; fi
grep -Fq "Cargo.toml '9.9.9'" "$work/log" || fail "no message about the versions"
echo 'PASS: build-deb.sh fetch'

# tools/deb-copyright.py on made-up crates.
vendor=$work/vendor
reset() {
    rm -rf "$vendor"
    mkdir -p "$vendor/one-1.0.0/src" "$vendor/two-2.0.0"
    printf '[package]\nname = "one"\nlicense = "MIT/Apache-2.0"\n' >"$vendor/one-1.0.0/Cargo.toml"
    printf 'The MIT License (MIT)\n\nCopyright (c) 2020 Ann <ann@example.test> and others\n\nPermission is hereby granted, free\nof charge.\n' \
        >"$vendor/one-1.0.0/LICENSE-MIT"
    printf '[package]\nname = "two"\nauthors = ["Bob <bob@example.test>"]\nlicense = "(MIT OR Apache-2.0) AND Unicode-3.0"\n' \
        >"$vendor/two-2.0.0/Cargo.toml"
    printf 'Permission is hereby granted,\nfree of charge.\n' >"$vendor/two-2.0.0/LICENSE-MIT"
    printf 'Copyright © 2021 Unicode, Inc.\n\nNOTICE TO USER: read.\n' >"$vendor/two-2.0.0/LICENSE-UNICODE"
}
copyright() {
    python3 "$root/tools/deb-copyright.py" "$vendor" >"$work/copyright" 2>"$work/err"
}
refuses() {
    if copyright; then fail "deb-copyright accepted $1"; fi
    grep -Fq "$2" "$work/err" || { cat "$work/err" >&2; fail "wrong message for $1"; }
    reset
}

reset
copyright || { cat "$work/err" >&2; fail "deb-copyright"; }
sed -n '/^Files: vendor/,/^License: Apache/p' "$work/copyright" | sed '$d' >"$work/stanzas"
diff -u - "$work/stanzas" <<'WANT' || fail "deb-copyright's paragraphs"
Files: vendor/one-1.0.0/*
Copyright: 2020 Ann and others
License: MIT or Apache-2.0

Files: vendor/two-2.0.0/*
Copyright: Bob
 2021 Unicode, Inc.
License: MIT or Apache-2.0, and Unicode-3.0

WANT
grep -A 2 -Fx 'License: MIT' "$work/copyright" | grep -Fxq ' of charge.' || fail "no MIT text"

sed 's/MIT/WTFPL/' "$vendor/one-1.0.0/Cargo.toml" >"$work/toml" && cp "$work/toml" "$vendor/one-1.0.0/Cargo.toml"
refuses "an unknown license" "unknown license"
printf '[package]\nname = "one"\n' >"$vendor/one-1.0.0/Cargo.toml"
refuses "a crate without a license" "unknown license"
echo 'But not on Sundays.' >>"$vendor/two-2.0.0/LICENSE-MIT"
refuses "a changed license text" "differs from the other MIT texts"
echo 'Do what you want.' >"$vendor/one-1.0.0/LICENSE-MIT"
refuses "another text called MIT" "is not the MIT license"
touch "$vendor/one-1.0.0/NOTICE"
refuses "a NOTICE file" "NOTICE is not covered"
mkdir "$vendor/one-1.0.0/lib" && touch "$vendor/one-1.0.0/lib/COPYING"
refuses "a library inside a crate" "lib/COPYING is not covered"
head -c 30000 /dev/zero >"$vendor/one-1.0.0/src/big.c"
refuses "a big C file inside a crate" "src/big.c is not covered"
printf '[package]\nname = "libdbus-sys"\nlicense = "MIT"\n' >"$vendor/one-1.0.0/Cargo.toml"
refuses "an embedded library that is gone" "no vendor/dbus any more"
rm -rf "$vendor/one-1.0.0" "$vendor/two-2.0.0"
refuses "no crates" "no crates in"
echo 'PASS: deb-copyright.py'
