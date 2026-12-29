#!/bin/sh
# search_package_test.sh
#
# vesper-search's Debian package, as far as it can be checked without Debian's tools: the
# files in src/vesper-search/debian, debian/rules and tools/build/build-deb.sh with stand-ins for
# cargo, dh, dpkg and lintian. tests/shell/packages_test.sh checks what all packages share, and how
# the Makefile and CI build them. The real build, lintian and the rebuild from source run in
# CI's deb job.
#
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

python3 -I - <<'PY'
import importlib.util
import os
import re
import sys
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
    match = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)(?:~([a-z]+)\.?(\d+))?-([1-9]\d*)\+deb13", version)
    assert match, f"version {version}: want X.Y.Z-N+deb13 or X.Y.Z~rcN-N+deb13"
    assert suite == "trixie", suite
    major, minor, patch, stage, count, revision = match.groups()
    # A pre-release sorts before its release ("~" is above the letters here).
    keys.append((int(major), int(minor), int(patch), stage or "~", int(count or 0), int(revision)))
assert keys == sorted(set(keys), reverse=True), "changelog versions must go up"
assert entries[-1][0] == "0.1.0-1+deb13", "the first package's entry is gone"
assert entries[0][0].rpartition("-")[0] == cargo.replace("-", "~", 1), "changelog and Cargo.toml differ"

# The project's address only, never one of our people's. The crates' own copyright notices are
# copied as they are, addresses included, so those paragraphs of debian/copyright may hold some.
people = set(re.findall(r"^ -- (.*?)  \w", read("changelog"), re.M))
people |= set(re.findall(r"^Maintainer: (.*)$", read("control"), re.M))
assert people == {"Vesper <vesper@example.invalid>"}, people
for path in debian.rglob("*"):
    if path.is_file():
        text = path.read_text(encoding="utf-8", errors="replace")
        if path.name == "copyright":
            text = re.sub(r"^Files: vendor/.*\nCopyright: .*\n(?: .*\n)*", "", text, flags=re.M)
        mail = set(re.findall(r"[\w.+-]+@[\w-]+\.[\w.-]+", text))
        assert mail <= {"vesper@example.invalid"}, f"{path}: {mail}"

assert read("source/format") == "3.0 (quilt)\n"
assert os.access(debian / "rules", os.X_OK), "debian/rules is not executable"

# No conffiles, and nothing that would turn the service on. The two scripts put the launcher's
# stand-in for this search aside and back, and do nothing else.
known = {"changelog", "clean", "control", "copyright", "install", "postrm", "preinst", "rules", "source"}
assert {p.name for p in debian.iterdir() if not p.name.startswith(".")} == known, "files in debian/"
installs = [line.split() for line in read("install").splitlines()]
assert all(target.startswith("usr/") for _, target in installs), installs
standin = "/usr/share/krunner/dbusplugins/vesper-search-missing.desktop"
for script in ("preinst", "postrm"):
    assert f"\nstandin={standin}\n" in read(script), script
    assert "systemctl" not in read(script) and "krunnerrc" not in read(script), script


def entry(path):
    return dict(line.split("=", 1) for line in Path(path).read_text().split("[Desktop Entry]\n")[1].splitlines())


# KRunner knows a search by this name, and people's settings hold it. Off until it is chosen.
ours, theirs = entry(crate / "data/vesper-search.desktop"), entry("src/vesper-launcher" + standin)
for key in ("X-KDE-PluginInfo-Name", "X-KDE-PluginInfo-EnabledByDefault"):
    assert ours[key] == theirs[key], key
assert (ours["X-KDE-PluginInfo-Name"], ours["X-KDE-PluginInfo-EnabledByDefault"]) == ("vesper-search", "false")
assert theirs["X-Plasma-DBusRunner-Service"] == "org.kde.runners.baloo", theirs
rules = read("rules")
# An empty override: dh leaves the step out.
assert re.search(r"^override_dh_installsystemduser:\n(?!\t)", rules + "\n", re.M), "user service scripts"
# Everything in data/ is packaged.
assert {source for source, _ in installs} == {f"data/{p.name}" for p in (crate / "data").iterdir()
                                              if not p.name.startswith(".")} | {
    "debian/target/release/vesper-search"}, installs
assert not re.search(r"dh_strip|noautodbgsym|nostrip", rules), "the symbols must go into -dbgsym"

# Dependencies dpkg-shlibdeps can't find, and the image's Build-Depends.
depends = read("control").partition("\nPackage: ")[2]
assert "\nStatic-Built-Using: ${rust:Static-Built-Using}\n" in depends, "the Rust standard library's source"
for need in ("kde-cli-tools,", "libsqlite3-0 (>= 3.42.0),", "${shlibs:Depends},"):
    assert f"\n {need}" in depends, f"missing dependency {need}"
builds = re.search(r"^Build-Depends:\n((?: .*\n)+)", read("control"), re.M).group(1)
builds = {re.match(r"[\w.+-]+", item.strip()).group() for item in builds.split(",") if item.strip()}
builds = (builds - {"debhelper-compat"}) | {"debhelper", "build-essential", "lintian"}
image = set(Path("tools/build/deb-build.Dockerfile").read_text().split())
assert builds <= image, f"not in tools/build/deb-build.Dockerfile: {builds - image}"

# Exactly the crates of Cargo.lock are in debian/copyright, and every license has a text.
crates = {f"{p['name']}-{p['version']}" for p in lock if p["name"] != "vesper-search"}
copyright_ = read("copyright")
stanzas = dict(re.findall(r"^Files: vendor/(.*)\nCopyright: .*\n(?: .*\n)*License: (.*)$", copyright_, re.M))
listed = {files.removesuffix("/*") for files in stanzas if files.count("/") == 1}
assert listed == crates, f"debian/copyright and Cargo.lock differ, run make deb-copyright: {listed ^ crates}"
used = set()
for terms in re.findall(r"^Copyright: .*\n(?: .*\n)*License: (.*)$", copyright_, re.M):
    used |= set(terms.replace(",", " ").split()) - {"and", "or"}
texts = re.findall(r"^License: (\S+)\n .", copyright_, re.M)
assert set(texts) == used and len(texts) == len(used), set(texts) ^ used

# What a person entered in tools/build/deb-copyright.py is what is in debian/copyright.
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("deb_copyright", "tools/build/deb-copyright.py")
script = importlib.util.module_from_spec(spec)
spec.loader.exec_module(script)
inside = {files: terms for files, terms in stanzas.items() if files.count("/") > 1}
assert set(script.NO_LICENSE_FILE) <= crates, script.NO_LICENSE_FILE
expected = {f"{crate_}/{folder}/{files}": terms for name, folder, files, terms, _ in script.EMBEDDED
            for crate_ in crates if crate_.rpartition("-")[0] == name}
assert inside == expected, f"run make deb-copyright: {set(inside.items()) ^ set(expected.items())}"
PY
echo 'PASS: versions, package files and licenses agree'

# debian/rules, with stand-ins for dh, cargo, rustc and dpkg, and for the one file it includes.
mkdir -p "$work/bin" "$work/pkg/debian/vesper-search/usr/share/doc/vesper-search"
echo 'DEB_VERSION_UPSTREAM = 7.8.9' >"$work/pkg-info.mk"
sed "s|^include /usr/share/dpkg/pkg-info.mk\$|include $work/pkg-info.mk|" \
    src/vesper-search/debian/rules >"$work/pkg/debian/rules"
cat >"$work/bin/dh" <<'FAKE'
#!/bin/sh
echo "dh $*" >>"$CALLS"
FAKE
cat >"$work/bin/cargo" <<'FAKE'
#!/bin/sh
echo "cargo $*" >>"$CALLS"
echo "home=$CARGO_HOME target=$CARGO_TARGET_DIR flags=$RUSTFLAGS" >>"$CALLS"
echo "strip=$CARGO_PROFILE_RELEASE_STRIP debug=$CARGO_PROFILE_RELEASE_DEBUG" >>"$CALLS"
FAKE
cat >"$work/bin/rustc" <<'FAKE'
#!/bin/sh
[ "$*" = '--print target-libdir' ] && echo /rust/lib
FAKE
# The package that has the standard library, and its source, of another name and version.
cat >"$work/bin/dpkg-query" <<'FAKE'
#!/bin/sh
case "$1 $2" in
"-S $OWNED") echo 'libstd-x-dev:arm64: /rust/lib/libstd-0123.rlib' ;;
'-W -f') [ "$4" = libstd-x-dev:arm64 ] && printf '%s' "$3" | sed 's/${source:Package}/rust-x/; s/${source:Version}/1.2+dfsg-3/' ;;
*) exit 1 ;;
esac
FAKE
cat >"$work/bin/dh_gencontrol" <<'FAKE'
#!/bin/sh
echo "dh_gencontrol $*" >>"$CALLS"
FAKE
chmod +x "$work/bin/"*
: >"$work/calls"
export OWNED='/rust/lib/libstd-*.rlib'
pkg=$(cd "$work/pkg" && pwd -P)
for target in build override_dh_auto_build execute_after_dh_installdocs override_dh_gencontrol; do
    (cd "$pkg" && CALLS=$work/calls PATH=$work/bin:$PATH make -f debian/rules "$target") >"$work/log" 2>&1 ||
        { cat "$work/log" >&2; fail "debian/rules $target"; }
done
diff -u - "$work/calls" <<WANT || fail "what debian/rules runs"
dh build
cargo build --release --frozen --offline --config source.crates-io.replace-with='vendored' --config source.vendored.directory='$pkg/vendor'
home=$pkg/debian/cargo-home target=$pkg/debian/target flags=--remap-path-prefix=$pkg=/usr/src/vesper-search
strip=false debug=2
dh_gencontrol -- -Vrust:Static-Built-Using=rust-x (= 1.2+dfsg-3)
WANT
if (cd "$pkg" && OWNED=nothing CALLS=$work/calls PATH=$work/bin:$PATH make -f debian/rules override_dh_gencontrol) \
    >"$work/log" 2>&1; then
    fail "debian/rules accepts a Rust that no package owns"
fi
echo 'vesper-search 7.8.9, part of Vesper.' |
    diff -u - "$pkg/debian/vesper-search/usr/share/doc/vesper-search/README" || fail "the README"
echo 'PASS: debian/rules'

# tools/build/build-deb.sh in a small repository of its own, checked out with umask 077.
umask 077
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE ORIG_DIR
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
tree=$work/tree
crate=$tree/src/vesper-search
out=$work/out
mkdir -p "$tree/tools/build" "$crate/src" "$tree/config/includes.chroot/usr/bin"
cp tools/build/build-deb.sh "$tree/tools/build/"
cp LICENSE "$tree/"
cp -R src/vesper-search/debian src/vesper-search/data "$crate/"
printf '[package]\nname = "vesper-search"\nversion = "0.2.0"\n' >"$crate/Cargo.toml"
echo '# lock' >"$crate/Cargo.lock"
echo 'fn main() {}' >"$crate/src/main.rs"
echo 'print("notices")' >"$tree/tools/build/deb-copyright.py"
echo notices >"$crate/debian/copyright"
printf '/src/vesper-search/target/\n*.log\n.DS_Store\n' >"$tree/.gitignore"
changelog() {
    : >"$crate/debian/changelog"
    day=9
    for version in "$@"; do
        printf 'vesper-search (%s) trixie; urgency=medium\n\n  * x\n\n -- Vesper <vesper@example.invalid>  0%s Feb 2027 00:00:00 +0000\n\n' \
            "$version" "$day" >>"$crate/debian/changelog"
        day=$((day - 1))
    done
}
changelog 0.2.0-2+deb13 0.2.0-1+deb13 0.1.0-1+deb13
git -C "$tree" init -q
git -C "$tree" add -A
# Left out without a word: what .gitignore names.
mkdir "$crate/target" && touch "$crate/target/built" "$crate/build.log" "$crate/debian/.DS_Store"

# The tools: each notes how it was called, and fails if $BREAK names it.
fake() {
    { printf '#!/bin/sh\necho "%s $*" >>"$CALLS"\n[ "$BREAK" != %s ] || exit 1\n' "$1" "$1"; cat; } >"$work/bin/$1"
    chmod +x "$work/bin/$1"
}
rm "$work/bin/dh"
fake cargo <<'FAKE'
case ${CARGO_HOME:-} in '' | *persons-own*) echo "cargo home: ${CARGO_HOME:-}" >>"$CALLS" ;; esac
for last; do :; done
mkdir "$last" && echo crate >"$last/lib.rs"
FAKE
# Packs with whatever tar there is; GNU tar's options are only noted.
fake tar <<'FAKE'
case " $* " in
*' -cf '*) for last; do :; done; exec "$REAL_TAR" -C "$2" -cf "$2/pack.tar" "$last" ;;
esac
exec "$REAL_TAR" "$@"
FAKE
fake xz <<'FAKE'
cat
FAKE
fake dpkg-buildpackage <<'FAKE'
umask >>"$CALLS"
find debian | LC_ALL=C sort | while read -r f; do ls -ld "$f" | cut -c1-10 | tr '\n' ' '; echo "$f"; done >"$MODES"
v=$(sed -n '1s/.*(\(.*\)).*/\1/p' debian/changelog)
echo "${MAIN:-main}" >"../vesper-search_${v}_arm64.deb"
echo "${SYMBOLS:-symbols}" >"../vesper-search-dbgsym_${v}_arm64.deb"
echo source >"../vesper-search_$v.dsc"
{
    printf 'Checksums-Sha1:\n 0a 5 not-this_1_arm64.deb\nChecksums-Sha256:\n'
    printf ' 0123abcd 5 %s\n' "vesper-search-dbgsym_${v}_arm64.deb" "vesper-search_$v.dsc" "vesper-search_${v}_arm64.deb"
    printf 'Files:\n 0a 5 not-this-either_1_arm64.deb\n'
} >"../vesper-search_${v}_arm64.changes"
FAKE
# The payload: a program, a folder and links.
fake dpkg-deb <<'FAKE'
[ "$1" = -x ] && [ -f "$2" ] || exit 2
mkdir -p "$3/usr/bin" "$3/usr/share/real" && : >"$3/usr/bin/vesper-search" && : >"$3/usr/share/real/icon"
ln -s ../../usr/share/real "$3/usr/share/linked"
ln -s nowhere "$3/usr/share/dangling"
[ -z "$ABSOLUTE" ] || ln -s /usr/share/real "$3/usr/share/absolute"
FAKE
# Like the real one, it only fails for an error when told to.
fake lintian <<'FAKE'
echo "E: vesper-search: something"
case " $* $ERRORS " in *' --fail-on error '*' yes '*) exit 2 ;; esac
FAKE
fake dpkg-source <<'FAKE'
[ -f "$2" ] && mkdir "$3" && cp -R "$CRATE/debian" "$3/"
FAKE
fake dpkg <<'FAKE'
echo arm64
FAKE
fake cp <<'FAKE'
case "$BREAK $* " in "cp-changes "*.changes*) exit 1 ;; esac
exec /bin/cp "$@"
FAKE
REAL_TAR=$(command -v tar)
mkdir "$work/tmp"
export REAL_TAR TMPDIR="$work/tmp" MODES="$work/modes" CRATE="$crate" CALLS="$work/calls"
export BREAK='' ERRORS='' ABSOLUTE='' CARGO_HOME="$work/persons-own"
deb() {
    : >"$CALLS"
    PATH=$work/bin:$PATH sh "$tree/tools/build/build-deb.sh" "$1" vesper-search "$out" >"$work/log" 2>&1
}
works() { deb "$1" || { cat "$work/log" >&2; fail "$1: $2"; }; }
refuses() {
    if deb "$1"; then fail "$1 accepted $2"; fi
    [ -z "$3" ] || grep -Fq -- "$3" "$work/log" || { cat "$work/log" >&2; fail "$1: wrong message for $2"; }
}
called() { grep -Fqx -- "$1" "$CALLS" || { cat "$CALLS" >&2; fail "not run: $1"; }; }

# files: only what git tracks, and a stray file stops it.
refuses fetch "a missing file list" "run build-deb.sh files first"
works files "a clean checkout"
(cd "$tree" && find LICENSE src/vesper-search -type f) |
    grep -v -e /target/ -e '\.log$' -e DS_Store | LC_ALL=C sort >"$work/want"
LC_ALL=C sort "$out/vesper-search.files" | diff -u "$work/want" - || fail "the file list"
echo secret >"$crate/my-notes.txt"
refuses files "a file git doesn't know" '    git add "src/vesper-search/my-notes.txt"'
rm "$crate/my-notes.txt"
echo secret >"$crate/debian/notes"
refuses files "a file git doesn't know in debian/" src/vesper-search/debian/notes
rm "$crate/debian/notes"
# A deleted file is left out, and named.
mv "$crate/src/main.rs" "$work/main.rs"
works files "a deleted file"
grep -Fq 'src/vesper-search/src/main.rs was deleted' "$work/log" || fail "files: must name the deleted file"
if grep -F main.rs "$out/vesper-search.files"; then fail "files: lists a deleted file"; fi
works fetch "a deleted file"
mv "$work/main.rs" "$crate/src/"
# A link, tracked or not in git at all, isn't followed: its target may be anything on this computer.
echo secret >"$work/private"
linked() { # WHERE TARGET
    ln -s "$2" "$crate/$1"
    [ ! -e "$tree/.git" ] || git -C "$tree" add -A
    refuses files "a link ($1 to $2)" "src/vesper-search/$1 is a symbolic link"
    rm "$crate/$1"
    [ ! -e "$tree/.git" ] || git -C "$tree" add -A
}
linked src/outside.rs "$work/private"
linked src/inside.rs main.rs
linked src/dangling.rs nowhere
linked debian/README ../../../LICENSE
works files "a checkout without links"
mv "$crate/src/main.rs" "$work/main.rs"
ln -s "$work/private" "$crate/src/main.rs"
refuses fetch "a file that became a link after files ran" "src/main.rs is a symbolic link"
rm "$crate/src/main.rs"
mv "$work/main.rs" "$crate/src/"
# Nor is a linked folder: src/, with the same files elsewhere.
swap() { # a link in place of src/, or the folder back
    if [ -L "$crate/src" ]; then
        rm "$crate/src"
        mv "$work/moved-src" "$crate/src"
    else
        mv "$crate/src" "$work/moved-src"
        ln -s "$work/moved-src" "$crate/src"
    fi
}
works files "a checkout before a folder becomes a link"
swap
refuses fetch "a folder that became a link after files ran" "src/vesper-search/src is a symbolic link"
refuses files "a linked folder" "src/vesper-search/src"
echo /src/vesper-search/src >>"$tree/.gitignore"
refuses files "a linked folder that git ignores" "src/vesper-search/src is a symbolic link"
git -C "$tree" rm -q -r -f --cached src/vesper-search/src
refuses files "a linked folder that git ignores and doesn't track" "src/vesper-search/src is a symbolic link"
swap
printf '/src/vesper-search/target/\n*.log\n.DS_Store\n' >"$tree/.gitignore"
git -C "$tree" add -A
works files "a checkout with its folder back"
# A linked target/, on a bigger disk say, isn't packed anyway.
mv "$crate/target" "$work/moved-target"
ln -s "$work/moved-target" "$crate/target"
echo /src/vesper-search/target >>"$tree/.gitignore"
works files "a linked target/"
rm "$crate/target"
mv "$work/moved-target" "$crate/target"
mv "$tree/.git" "$work/git"
linked src/outside.rs "$work/private"
swap
refuses files "a linked folder in an unpacked archive" "src/vesper-search/src is a symbolic link"
swap
echo 'gitdir: /nonexistent' >"$tree/.git"
refuses files "a checkout git can't read" ""
rm "$tree/.git" "$crate/build.log"
works files "an unpacked archive"
LC_ALL=C sort "$out/vesper-search.files" | diff -u "$work/want" - || fail "the file list without git"
mv "$work/git" "$tree/.git"
works files "a checkout"

# fetch: what goes into the .orig archives, and how.
echo secret >"$crate/late-notes.txt"
works fetch "a listed tree"
rm "$crate/late-notes.txt"
for flag in "--mtime=08 Feb 2027 00:00:00 +0000" --sort=name --owner=0 --group=0 --numeric-owner \
    --mode=u=rwX,go=rX --format=gnu; do
    [ "$(grep -cF -- " $flag " "$CALLS")" = 2 ] || fail "the .orig archives are packed without $flag"
done
[ "$(grep -c '^xz -T1 ' "$CALLS")" = 2 ] || fail "xz's output would depend on the processor"
if grep '^cargo home' "$CALLS"; then fail "crates could come from the person's own Cargo folder"; fi
grep -q '^cargo vendor --locked --versioned-dirs ' "$CALLS" || fail "crates not taken from Cargo.lock"
LC_ALL=C sort >"$work/want" <<'LIST'
vesper-search-0.2.0/Cargo.lock
vesper-search-0.2.0/Cargo.toml
vesper-search-0.2.0/LICENSE
vesper-search-0.2.0/data/org.vesper.Search.service
vesper-search-0.2.0/data/vesper-file-search
vesper-search-0.2.0/data/vesper-search-extract-pdf.socket
vesper-search-0.2.0/data/vesper-search-extract-pdf@.service
vesper-search-0.2.0/data/vesper-search-extract.socket
vesper-search-0.2.0/data/vesper-search-extract@.service
vesper-search-0.2.0/data/vesper-search.desktop
vesper-search-0.2.0/data/vesper-search.service
vesper-search-0.2.0/src/main.rs
LIST
tar -tf "$out/vesper-search_0.2.0.orig.tar.xz" | grep -v '/$' | LC_ALL=C sort | diff -u "$work/want" - ||
    fail "what the program's .orig holds"
[ "$(tar -tf "$out/vesper-search_0.2.0.orig-vendor.tar.xz" | grep -v '/$')" = vendor/lib.rs ] ||
    fail "what the crates' .orig holds"
works fetch "a second time"
grep -q '^cargo vendor' "$CALLS" || fail "crates kept from an earlier build, not checked again"
BREAK=cargo
refuses fetch "a failed download" ""
BREAK=
echo older >"$crate/debian/copyright"
refuses fetch "a debian/copyright that doesn't match the crates" "make deb-copyright"
works copyright "an outdated debian/copyright"
[ "$(cat "$crate/debian/copyright")" = notices ] || fail "debian/copyright not updated"

# build: the checkout's modes don't matter, errors stop it, everything is handed over.
works build "a fetched tree"
called "dpkg-buildpackage -us -uc"
grep -q '^0*22$' "$CALLS" || fail "the person's umask reaches the build"
grep -q '^lintian --fail-on error .*/vesper-search_0.2.0-2+deb13_arm64.changes$' "$CALLS" || fail "lintian not run"
grep -v -e '^drwxr-xr-x debian$' -e '^drwxr-xr-x debian/source$' -e '^-rwxr-xr-x debian/rules$' \
    -e '^-rw-r--r-- debian/' "$MODES" >"$work/odd" || :
[ ! -s "$work/odd" ] || { cat "$work/odd" >&2; fail "modes in debian/"; }
grep -Fqx -- '-rwxr-xr-x debian/rules' "$MODES" || fail "debian/rules is not executable in the build"
if grep DS_Store "$MODES"; then fail "a hidden file in debian/"; fi
for file in "vesper-search_0.2.0-2+deb13_arm64.deb" "vesper-search-dbgsym_0.2.0-2+deb13_arm64.deb" \
    "vesper-search_0.2.0-2+deb13.dsc" "vesper-search_0.2.0-2+deb13_arm64.changes"; do
    [ -s "$out/$file" ] || fail "build doesn't hand over $file"
done
ERRORS=yes
refuses build "an error from lintian" "E: vesper-search"
ERRORS=''
for BREAK in dpkg-buildpackage lintian dpkg-deb cp-changes; do refuses build "a failing $BREAK" ""; done
BREAK=
# config/includes.chroot is copied over the installed packages.
echo other >"$tree/config/includes.chroot/usr/bin/other"
works build "an image with files of its own"
echo older >"$tree/config/includes.chroot/usr/bin/vesper-search"
refuses build "a file the image would overwrite" "./usr/bin/vesper-search"
rm "$tree/config/includes.chroot/usr/bin/vesper-search"
works build "that file moved away"
mkdir -p "$tree/config/includes.chroot/usr/share/linked"
echo mine >"$tree/config/includes.chroot/usr/share/linked/new"
works build "a new file behind a link to a folder"
echo mine >"$tree/config/includes.chroot/usr/share/linked/icon"
refuses build "a file of the package's behind a link to a folder" "./usr/share/linked/icon"
rm "$tree/config/includes.chroot/usr/share/linked/icon"
echo mine >"$tree/config/includes.chroot/usr/share/dangling"
refuses build "a link of the package's" "./usr/share/dangling"
rm "$tree/config/includes.chroot/usr/share/dangling"
ABSOLUTE=yes
refuses build "an absolute link, which this check can't follow" "must be relative"
ABSOLUTE=''

# rebuild: from the finished source package, every .deb compared.
works rebuild "the same packages"
grep -Fq "dpkg-source -x $(cd "$out" && pwd)/vesper-search_0.2.0-2+deb13.dsc " "$CALLS" ||
    fail "not rebuilt from the source package"
called "dpkg-buildpackage -us -uc -b"
export MAIN=other
refuses rebuild "another program" "gives another vesper-search_0.2.0-2+deb13_arm64.deb"
unset MAIN
export SYMBOLS=other
refuses rebuild "other debug symbols" "gives another vesper-search-dbgsym_"
unset SYMBOLS

# ORIG_DIR: a published version's archives are used as they are, or not at all.
published=$work/published
dsc=vesper-search_0.2.0-1+deb13.dsc
mkdir "$published"
for pair in vesper-search-0.2.0:orig vendor:orig-vendor; do
    file=vesper-search_0.2.0.${pair#*:}.tar.xz
    mkdir "$work/unpack"
    tar -C "$work/unpack" -xf "$out/$file"
    # The same contents, in other bytes.
    find "$work/unpack" -exec touch -t 200001010000 {} +
    tar -C "$work/unpack" -cf "$published/$file" "${pair%:*}"
    mv "$work/unpack" "$work/unpacked-${pair#*:}"
    if cmp -s "$published/$file" "$out/$file"; then fail "the test's published archive has the same bytes"; fi
done
python3 -I - "$published" "$dsc" <<'PY'
import hashlib
import sys
from pathlib import Path

folder = Path(sys.argv[1])
sums = "".join(f" {hashlib.sha256(p.read_bytes()).hexdigest()} {p.stat().st_size} {p.name}\n"
               for p in sorted(folder.glob("*.orig*.xz")))
(folder / sys.argv[2]).write_text("Format: 3.0 (quilt)\nChecksums-Sha1:\n aa 1 vesper-search_0.2.0.orig.tar.xz\n"
                                  f"Checksums-Sha256:\n{sums}Files:\n bb 1 vesper-search_0.2.0.orig.tar.xz\n")
PY
export ORIG_DIR=$published
works fetch "a published version"
for file in orig orig-vendor; do
    cmp "$published/vesper-search_0.2.0.$file.tar.xz" "$out/vesper-search_0.2.0.$file.tar.xz" ||
        fail "the published $file archive isn't used"
done
echo 'fn main() { new() }' >"$crate/src/main.rs"
refuses fetch "changed code under a published version" "raise the version"
echo 'fn main() {}' >"$crate/src/main.rs"
echo x >>"$published/vesper-search_0.2.0.orig-vendor.tar.xz"
refuses fetch "a changed published archive" "is not the one its .dsc names"
mv "$published/$dsc" "$work/moved.dsc"
refuses fetch "a published folder without a .dsc" ""
unset ORIG_DIR

# Versions: Cargo's pre-releases are written with ~ in Debian's.
printf '[package]\nname = "vesper-search"\nversion = "0.3.0-rc1"\n' >"$crate/Cargo.toml"
refuses files "a changelog without Cargo.toml's version" "Cargo.toml '0.3.0-rc1'"
changelog '0.3.0~rc1-1+deb13' 0.2.0-1+deb13
works files "a pre-release"
works fetch "a pre-release"
[ -s "$out/vesper-search_0.3.0~rc1.orig.tar.xz" ] || fail "the pre-release's .orig"
echo 'PASS: build-deb.sh, with stand-ins'

# With GNU tar and xz: the same bytes from files with other dates, permissions and order.
if tar --version 2>/dev/null | grep -q 'GNU tar' && command -v xz >/dev/null; then
    rm "$work/bin/tar" "$work/bin/xz"
    works fetch "real archives"
    mv "$out" "$work/first"
    find "$crate" -type f -exec touch -t 200001010000 {} +
    # As with a looser umask (they were made with 077). Whether a file is a program is part of
    # it, and stays: git keeps that too.
    find "$crate" -type f -exec chmod go+rX {} +
    works files "again"
    LC_ALL=C sort -r "$out/vesper-search.files" >"$work/list"
    cp "$work/list" "$out/vesper-search.files"
    umask 022
    works fetch "real archives again"
    for file in orig orig-vendor; do
        cmp "$work/first/vesper-search_0.3.0~rc1.$file.tar.xz" "$out/vesper-search_0.3.0~rc1.$file.tar.xz" ||
            fail "the $file archive isn't reproducible"
    done
    echo 'PASS: reproducible .orig archives'
else
    echo 'SKIP: reproducible .orig archives (needs GNU tar and xz; CI has them)'
fi
