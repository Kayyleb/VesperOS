#!/bin/sh
# fluent_icons_test.sh
#
# The Fluent icons: tools/build/fetch-fluent.sh with a fake curl, the pinned version, and what
# src/vesper-icons-fluent/debian changes, tried on a small imitation of upstream's archive.
# Written by Codex, reviewed by Claude; the package's part by Claude.
#
# Author: Kayyleb
# Created: 2026-12-16
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
repo=$PWD
fetch=$repo/tools/build/fetch-fluent.sh
debian=$repo/src/vesper-icons-fluent/debian
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d ' ' -f 1
    else
        shasum -a 256 "$1" | cut -d ' ' -f 1
    fi
}

cd "$work"
mkdir bin cached-bin
printf '%s\n' 'fixture archive bytes' > archive
fixture_sha=$(sha256 archive)
pinned_sha=$(sed -n 's/^SHA256=//p' "$fetch")
commit=$(sed -n 's/^COMMIT=//p' "$fetch")
printf '%s\n' "$pinned_sha" | grep -Eq '^[0-9a-f]{64}$' || fail 'expected a pinned SHA-256'
printf '%s\n' "$commit" | grep -Eq '^[0-9a-f]{40}$' || fail 'expected a pinned commit'
[ "$fixture_sha" != "$pinned_sha" ] || fail 'fixture must differ from the pinned archive'
url=https://codeload.github.com/vinceliuice/Fluent-icon-theme/tar.gz/$commit
sed "s/^SHA256=.*/SHA256=$fixture_sha/" "$fetch" > fetch-fixture.sh

cat > bin/curl <<'SH'
#!/bin/sh
set -eu
printf '%s\n' "$@" >> "$CURL_ARGS"
while [ "$#" -gt 0 ]; do
    if [ "$1" = -o ]; then
        cat "$CURL_BYTES" > "$2"
        exit "$CURL_STATUS"
    fi
    shift
done
exit 2
SH
chmod +x bin/curl
PATH=$work/bin:$PATH
export PATH
export CURL_BYTES="$work/archive"

setup_fetch() {
    mkdir "$1"
    dest=$work/$1/output/requested.tar.gz
    CURL_ARGS=$work/$1/curl.args
    CURL_STATUS=0
    stderr=$work/$1/stderr
    export CURL_ARGS CURL_STATUS
}

check_download() {
    [ -f "$CURL_ARGS" ] || fail "$1 did not call curl"
    awk -v url="$url" -v target="$dest.part" '
        $0 == url { urls++ }
        previous == "-o" && $0 == target { outputs++ }
        { previous = $0 }
        END { exit !(urls == 1 && outputs == 1) }
    ' "$CURL_ARGS" || fail "$1 must download the pinned URL to the requested .part file"
}

check_install() {
    cmp -s archive "$dest" || fail "$1 did not install the downloaded bytes"
    check_no_parts "$1"
}

check_no_parts() {
    parts=$(find "$(dirname "$dest")" -name '*.part' -print) || fail "$1 could not check for .part files"
    [ -z "$parts" ] || fail "$1 left a .part file behind"
}

setup_fetch success
sh "$work/fetch-fixture.sh" "$dest" || fail 'matching download failed'
check_download 'matching download'
check_install 'matching download'
echo 'PASS: matching download installs the pinned URL'

setup_fetch mismatch
if sh "$fetch" "$dest" 2>"$stderr"; then
    fail 'hash mismatch succeeded'
fi
check_download 'mismatched download'
[ ! -e "$dest" ] || fail 'hash mismatch left a destination file'
check_no_parts 'hash mismatch'
grep -Fq "expected $pinned_sha" "$stderr" || fail 'hash mismatch omitted the expected hash'
echo 'PASS: real pin rejects and cleans up mismatched bytes and reports the expected hash'

# Simulate an existing archive with the real pin without stubbing the download checks.
cat > cached-bin/sha256sum <<'SH'
#!/bin/sh
set -eu
[ "$1" = "$CACHED_DEST" ] && cmp -s "$CURL_BYTES" "$1" || exit 1
printf '%s  %s\n' "$CACHED_SHA" "$1"
SH
chmod +x cached-bin/sha256sum
check_cache() {
    PATH="$work/cached-bin:$PATH" CACHED_DEST="$dest" CACHED_SHA="$pinned_sha" \
        sh "$fetch" "$dest" || fail "$1 was rejected"
    [ ! -e "$CURL_ARGS" ] || fail "$1 called curl"
    cmp -s archive "$dest" || fail "$1 was modified"
    check_no_parts "$1"
}

setup_fetch cached
mkdir "$(dirname "$dest")"
cp archive "$dest"
check_cache 'matching cache'
echo 'PASS: a matching archive skips curl'

setup_fetch stale
mkdir "$(dirname "$dest")"
printf '%s\n' 'stale cached bytes' > "$dest"
sh "$work/fetch-fixture.sh" "$dest" || fail 'stale cache replacement failed'
check_download 'stale cache'
check_install 'stale cache replacement'
echo 'PASS: a stale cache is downloaded again and replaced'

setup_fetch curl-failure
# The transfer can fail after writing every byte. A valid hash must not mask curl's exit.
CURL_STATUS=7
if sh "$work/fetch-fixture.sh" "$dest" 2>"$stderr"; then
    fail 'curl failure succeeded'
fi
check_download 'failed transfer'
[ ! -e "$dest" ] || fail 'curl failure left a destination file'
echo 'PASS: a failed transfer exits non-zero without publishing the archive'

if sh "$fetch" >/dev/null 2>&1; then fail 'no destination: must stop'; fi

# The package's version is the pinned release's.
tag=$(sed -n 's/^TAG=//p' "$fetch")
version=$(sed -n '1s/^vesper-icons-fluent (\(.*\)-[0-9]*+deb13) .*/\1/p' "$debian/changelog")
[ -n "$version" ] && [ "$(printf %s "$tag" | tr - .)" = "$version" ] ||
    fail "the package is version '$version', the pinned release '$tag'"

# tools/build/build-deb.sh makes that archive the package's .orig, or takes the published one.
deb=$work/deb
mkdir -p "$deb/tools/build" "$deb/src/vesper-icons-fluent" "$work/published"
cp "$repo/tools/build/build-deb.sh" "$deb/tools/build/"
cp fetch-fixture.sh "$deb/tools/build/fetch-fluent.sh"
cp -R "$debian" "$deb/src/vesper-icons-fluent/"
# On macOS there is no sha256sum.
command -v sha256sum >/dev/null 2>&1 || printf '#!/bin/sh\nshasum -a 256 "$@"\n' > bin/sha256sum
[ ! -e bin/sha256sum ] || chmod +x bin/sha256sum
build_deb() { sh "$deb/tools/build/build-deb.sh" "$1" vesper-icons-fluent "$work/dist" >"$work/deb.log" 2>&1; }
orig=vesper-icons-fluent_$version.orig.tar.gz
export CURL_ARGS="$work/deb.curl" CURL_STATUS=0
build_deb fetch || { cat "$work/deb.log" >&2; fail 'build-deb.sh fetch'; }
cmp archive "dist/$orig" || fail "the .orig isn't upstream's archive as it is"
cp archive "published/$orig"
printf 'Checksums-Sha256:\n %s 1 %s\nFiles:\n' "$fixture_sha" "$orig" > "published/vesper-icons-fluent_$version-1+deb13.dsc"
rm "$CURL_ARGS" "dist/$orig"
export ORIG_DIR="$work/published"
build_deb fetch || { cat "$work/deb.log" >&2; fail 'build-deb.sh fetch with ORIG_DIR'; }
cmp archive "dist/$orig" && [ ! -e "$CURL_ARGS" ] || fail 'ORIG_DIR: must use the published archive, without a download'
echo other > "published/$orig"
if build_deb fetch; then fail 'ORIG_DIR: accepted an archive its .dsc does not name'; fi
grep -q 'is not the one its .dsc names' "$work/deb.log" || fail 'ORIG_DIR: wrong message'
printf 'Checksums-Sha256:\n %s 1 %s\nFiles:\n' "$(sha256 "published/$orig")" "$orig" > "published/vesper-icons-fluent_$version-1+deb13.dsc"
if build_deb fetch; then fail 'ORIG_DIR: accepted a published archive other than the pinned one'; fi
grep -q 'published with other contents' "$work/deb.log" || fail 'ORIG_DIR: wrong message for another pin'
unset ORIG_DIR
sed 's/^TAG=.*/TAG=2026-09-01/' fetch-fixture.sh > "$deb/tools/build/fetch-fluent.sh"
if build_deb fetch; then fail 'accepted a new pin under the old version'; fi
grep -q "tools/build/fetch-fluent.sh '2026-09-01'" "$work/deb.log" || fail 'a new pin: wrong message'
echo 'PASS: the archive becomes the .orig'

# The patches: Breeze's icons as the fallback in the matching brightness, and no icon index
# made during the build. Whether they still apply shows in the real build.
# What it adds runs here, on a small index.theme (macOS' sed -i differs, so it gets its own).
{
    printf 'in_place() { sed "$1" "$2" > "$2.new" && mv "$2.new" "$2"; }\nadded() {\n'
    sed -n -e 's/^+ *sed -i /in_place /' -e 's/^+\([^+]\)/\1/p' -e 's/^in_place /&/p' "$debian/patches/inherit-breeze.patch"
    printf '}\nbright=$1\nTMP_DIR=$2\nadded\n'
} > inherit.bash
mkdir inherit
for case in ':breeze' 'light:breeze' 'dark:breeze-dark'; do
    printf 'Name=Fluent\nInherits=hicolor\nExample=folder\n' > inherit/index.theme
    bash -eu inherit.bash "${case%:*}" inherit || fail "inherit-breeze.patch fails for '${case%:*}'"
    [ "$(cat inherit/index.theme)" = "$(printf 'Name=Fluent\nInherits=%s,hicolor\nExample=folder' "${case#*:}")" ] ||
        fail "inherit-breeze.patch, '${case%:*}': $(grep Inherits inherit/index.theme)"
done
grep -q '^-  gtk-update-icon-cache ' "$debian/patches/no-icon-cache.patch" ||
    fail 'no-icon-cache.patch must take the icon index out of the build'

# debian/rules with stand-ins for dh and for upstream's installer, which leaves a broken link.
if ln -s nowhere "$work/broken" && [ -n "$(find "$work" -name broken -xtype l 2>/dev/null)" ]; then
    mkdir -p "$work/pkg/debian"
    cp "$debian/rules" "$debian/brave-origin.svg" "$work/pkg/debian/"
    cat > "$work/pkg/install.sh" <<'SH'
set -eu
[ $# = 2 ] && [ "$1" = -d ] || { echo "arguments: $*" >&2; exit 1; }
base=$2/.Fluent-base/scalable
mkdir -p "$base/apps" "$2/Fluent"
ln -s ../.Fluent-base/scalable "$2/Fluent/scalable"
echo dolphin > "$base/apps/org.kde.dolphin.svg"
ln -s org.kde.dolphin.svg "$base/apps/files.svg"
ln -s missing.svg "$base/apps/search.svg"
SH
    (cd "$work/pkg" && make -f debian/rules override_dh_auto_install) >"$work/rules.log" 2>&1 ||
        { cat "$work/rules.log" >&2; fail 'debian/rules'; }
    apps=$work/pkg/debian/vesper-icons-fluent/usr/share/icons/Fluent/scalable/apps
    [ "$(ls "$apps" | tr '\n' ' ')" = 'brave-origin.svg files.svg org.kde.dolphin.svg ' ] ||
        fail "debian/rules must drop broken links only and add Brave Origin's icon: $(ls "$apps")"
    cmp -s "$debian/brave-origin.svg" "$apps/brave-origin.svg" || fail "not Vesper's Brave Origin icon"
    echo 'PASS: debian/rules'
else
    echo 'SKIP: debian/rules (needs GNU find; CI has it)'
fi

# GTK's icon index: made at installation, removed with the package, no error without the tool.
cat > "$work/bin/update-icon-caches" <<'SH'
#!/bin/sh
echo "$*" >> "$CACHES"
SH
chmod +x "$work/bin/update-icon-caches"
export CACHES="$work/caches"
themes='/usr/share/icons/Fluent /usr/share/icons/Fluent-dark /usr/share/icons/Fluent-light'
grep -qx 'interest-noawait /usr/sbin/update-icon-caches' "$debian/triggers" ||
    fail "the index must be made when GTK's tool comes after the icons"
for call in 'postinst configure yes' 'postinst triggered yes' 'postinst abort-upgrade no' 'postrm remove yes' 'postrm upgrade no' 'postrm purge no'; do
    # shellcheck disable=SC2086 # three words
    set -- $call
    : > "$CACHES"
    sh "$debian/$1" "$2" || fail "$1 $2 failed"
    if [ "$3" = yes ]; then want=$themes; else want=; fi
    [ "$(cat "$CACHES")" = "$want" ] || fail "$1 $2: icon index of '$(cat "$CACHES")'"
done
for script in 'postinst configure' 'postrm remove'; do
    # shellcheck disable=SC2086
    PATH=/usr/bin:/bin sh "$debian/"$script || fail "$script fails without GTK's tool"
done
echo 'PASS: pinned version, patches and installation scripts'

check_theme() {
    awk -v theme="$2" '
        /^\[/ { icons = ($0 == "[kdeglobals][Icons]") }
        icons && /^Theme=/ { found = ($0 == "Theme=" theme) }
        END { exit !found }
    ' "$1" || fail "generated icon theme must be $2"
}

look_and_feel=$repo/src/vesper-theme/usr/share/plasma/look-and-feel
check_theme "$look_and_feel/org.vesper.desktop.light/contents/defaults" Fluent-light
check_theme "$look_and_feel/org.vesper.desktop/contents/defaults" Fluent-dark
sh "$repo/tools/build/image-packages.sh" >"$work/image-packages" || fail 'image-packages.sh'
if grep -qx papirus-icon-theme "$work/image-packages"; then fail 'Papirus must not be in the image'; fi
echo 'PASS: desktop defaults and package lists'
