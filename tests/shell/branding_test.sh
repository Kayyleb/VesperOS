#!/bin/sh
# branding_test.sh
#
# The os-release of the vesper-branding package (src/vesper-branding) and the image's 0200
# hook, on small made-up systems. tests/packages/vesper-branding.sh installs, updates and
# removes the real package in CI.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
package=$PWD/src/vesper-branding
hook=$PWD/config/hooks/live/0200-branding.hook.chroot
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

# What tools read from it (os-release(5)): KEY=value lines a shell can source.
theirs=$package/usr/share/vesper/os-release
(
	# shellcheck source=/dev/null
	. "$theirs"
	[ "$ID:$ID_LIKE:$LOGO:$VERSION_CODENAME" = vesper:debian:vesper:trixie ] || fail "os-release: $ID, $ID_LIKE, $LOGO"
	case "$PRETTY_NAME" in "Vesper $VERSION_ID "*) ;; *) fail "PRETTY_NAME $PRETTY_NAME, VERSION_ID $VERSION_ID" ;; esac
	[ "$VERSION" = "$VERSION_ID" ] || fail "VERSION $VERSION, VERSION_ID $VERSION_ID"
)
if grep -vE '^[A-Z_]+=("[^"$`\\]*"|[a-z0-9.-]+)$' "$theirs"; then fail 'the lines above of os-release'; fi
if grep '^BUILD_ID=' "$theirs"; then fail 'BUILD_ID belongs to an image, not to the package'; fi
if [ ! -x "$package/usr/lib/vesper/write-os-release" ]; then fail 'write-os-release is not executable'; fi

# A system with the package's files, an os-release of before and an image.json with this ID.
system() { # NAME [BUILD_ID]
	root="$work/$1 system"
	mkdir -p "$root/etc" "$root/usr/lib" "$root/usr/share/vesper"
	cp -R "$package/usr/." "$root/usr/"
	echo 'ID=before' >"$root/usr/lib/os-release"
	ln -s ../usr/lib/os-release "$root/etc/os-release"
	if [ $# = 2 ]; then
		printf '{"version": "0.1", "build_id": "%s", "commit": "x", "date": "1"}\n' "$2" >"$root/usr/share/vesper/image.json"
	fi
}
# A stand-in for sync, which notes what it was given and what that and the file it is to
# replace hold at that moment (macOS' own takes no file).
mkdir "$work/syncs"
cat >"$work/syncs/sync" <<'FAKE'
#!/bin/sh
{ echo "sync $1"; cat "$1"; echo "beside it:"; cat "${1%/*}/os-release"; } >>"$SYNCED"
FAKE
chmod +x "$work/syncs/sync"
export SYNCED="$work/synced"
inode() { ls -i "$1" | awk '{ print $1 }'; }
write() { PATH="$work/syncs:$PATH" VESPER_ROOT="$root" sh "$root/usr/lib/vesper/write-os-release" >"$work/log" 2>&1; }
# is [BUILD_ID]: os-release is Vesper's, with exactly this line after it, and nothing is left over.
is() {
	{ cat "$root/usr/share/vesper/os-release"; [ $# = 0 ] || printf 'BUILD_ID="%s"\n' "$1"; } |
		cmp - "$root/usr/lib/os-release" || fail "$root: $(cat "$root/usr/lib/os-release")"
	[ "$(ls "$root/usr/lib" | tr '\n' ' ')" = 'os-release vesper ' ] || fail "left over: $(ls "$root/usr/lib")"
}

id=0.1-20260101-g0123456789ab-dirty
system image "$id"
(umask 077 && write) || fail "$(cat "$work/log")"
is "$id"
[ -n "$(find "$root/usr/lib/os-release" -perm 644)" ] || fail 'not everybody can read os-release'
write
is "$id"
# Always a new file in one step, never the old one emptied and filled, and on the disk before
# it takes the old one's place: a program may read it, or the power go, at any moment.
before=$(inode "$root/usr/lib/os-release")
: >"$SYNCED"
write
[ "$(inode "$root/usr/lib/os-release")" != "$before" ] || fail 'os-release was written over, not replaced'
{ echo "sync $root/usr/lib/os-release.vesper-new"; cat "$root/usr/lib/os-release"; echo "beside it:"
    cat "$root/usr/lib/os-release"; } | cmp - "$SYNCED" || fail 'the finished file is not flushed before it is renamed'
# An update of the package: its new version, and still the commit of the image.
sed 's/0\.1/0.2/' "$theirs" >"$root/usr/share/vesper/os-release"
write
is "$id"
grep -qx 'VERSION_ID="0.2"' "$root/usr/lib/os-release" || fail 'an update kept the old version'
# Without an image.json, and with one that isn't what tools/build/build-id.sh writes, there is no
# line, and never one that a shell would run.
rm "$root/usr/share/vesper/image.json"
write
is
# shellcheck disable=SC2016 # to be left unexpanded
for bad in '' '$(touch x)' 'a b' '`id`'; do
	system "bad $(printf %s "$bad" | tr -dc a-z)" "$bad"
	write || fail "stopped on [$bad]"
	is
done
# It can't be written: the old one stays whole.
system unwritable "$id"
rm "$root/usr/share/vesper/os-release"
if write; then fail 'no error without the package'\''s os-release'; fi
grep -qx ID=before "$root/usr/lib/os-release" || fail 'a failure broke os-release'
echo 'PASS: write-os-release'

# preinst, on a system of its own: Debian's file is copied, so the system keeps the very file
# it has until Vesper's replaces it. An update leaves the copy alone.
os="$work/debian/os-release"
mkdir "$work/debian"
sed "s#^os=/usr/lib/os-release\$#os='$os'#" "$package/debian/preinst" >"$work/preinst"
grep -Fqx "os='$os'" "$work/preinst" || fail 'preinst has no line os=/usr/lib/os-release'
printf '#!/bin/sh\necho "divert $*" >>"$SYNCED"\n' >"$work/syncs/dpkg-divert"
chmod +x "$work/syncs/dpkg-divert"
preinst() { PATH="$work/syncs:$PATH" sh "$work/preinst" "$@" || fail "preinst $*"; }
echo ID=debian >"$os"
before=$(inode "$os")
: >"$SYNCED"
preinst install
[ -f "$os" ] && [ "$(inode "$os")" = "$before" ] || fail 'after preinst the system has no os-release, or another one'
echo ID=debian | cmp - "$os.debian" || fail "preinst did not keep Debian's os-release"
printf 'sync %s\nID=debian\nbeside it:\nID=debian\n' "$os.debian.new" >"$work/want"
sed 1d "$SYNCED" | cmp - "$work/want" || fail "the copy of Debian's file is not flushed before it is renamed"
echo ID=vesper >"$os"
preinst upgrade 0.1.0-1+deb13
echo ID=debian | cmp - "$os.debian" || fail "an update put Vesper's os-release in place of Debian's"
[ "$(ls "$work/debian" | tr '\n' ' ')" = 'os-release os-release.debian ' ] || fail "preinst left $(ls "$work/debian")"
echo 'PASS: preinst'

# The hook, with a stand-in for dpkg-divert.
mkdir "$work/bin"
cat >"$work/bin/dpkg-divert" <<'FAKE'
#!/bin/sh
[ "$1 $3 $4" = '--root --listpackage /usr/lib/os-release' ] && [ -d "$2" ] || exit 2
echo "$OWNER"
FAKE
chmod +x "$work/bin/dpkg-divert"
run() { VESPER_ROOT="$root" OWNER="$owner" PATH="$work/bin:$PATH" sh "$hook" >"$work/log" 2>&1; }
refuses() { # WHAT MESSAGE
	if run; then fail "the hook accepts $1"; fi
	grep -Fq "$2" "$work/log" || fail "the hook on $1: $(cat "$work/log")"
	[ ! -e "$root/etc/hostname" ] || fail "the hook went on after $1"
}
owner=vesper-branding
system good "$id"
run || fail "the hook refuses a good image: $(cat "$work/log")"
is "$id"
[ "$(cat "$root/etc/hostname")" = vesper ] || fail 'the hostname'
run || fail "the hook refuses its own result: $(cat "$work/log")"
is "$id"
system no-json
refuses 'an image without image.json' 'no build_id in'
system empty ''
refuses 'an empty build_id' 'no build_id in'
system no-icon "$id"
rm "$root/usr/share/icons/hicolor/scalable/apps/vesper.svg"
refuses 'a missing logo' 'the icon vesper.svg is missing'
system no-logo "$id"
grep -v '^LOGO=' "$theirs" >"$root/usr/share/vesper/os-release"
refuses 'os-release without its logo' 'no LOGO=vesper'
system etc "$id"
# live-build leaves a plain copy of Debian's in the link's place.
rm "$root/etc/os-release"
echo ID=debian >"$root/etc/os-release"
run || fail "the hook refuses live-build's copy of os-release: $(cat "$work/log")"
is "$id"
[ "$(readlink "$root/etc/os-release")" = ../usr/lib/os-release ] || fail "the hook doesn't put the /etc/os-release link back"
system no-package "$id"
rm "$root/usr/lib/vesper/write-os-release"
refuses 'an image without the package' '(package vesper-branding)'
for owner in '' LOCAL base-files; do
	system "divert$owner" "$id"
	refuses "a diversion by [$owner]" "diverted by '$owner'"
done
echo 'PASS: the 0200 hook'
