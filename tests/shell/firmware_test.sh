#!/bin/sh
# firmware_test.sh
#
# The image's firmware: chosen by a list, not by live-build, and the 0480 hook fails the build
# on anything more or less. Fake dpkg-query; writes only to a temporary directory.
#
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
hook=config/hooks/live/0480-firmware.hook.chroot
list=config/package-lists/firmware.list.chroot
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
failures=0
fail() {
	echo "FAIL: $*" >&2
	failures=$((failures + 1))
}

[ "$(grep -c -- '--firmware-chroot' auto/config)" = 1 ] && grep -q -- '--firmware-chroot false' auto/config ||
	fail 'live-build must not choose the firmware (auto/config)'

# The blocked packages are blocked, and nowhere in the lists.
for package in firmware-b43-installer firmware-b43legacy-installer firmware-marvell-prestera; do
	grep '^Package: ' config/apt/preferences | grep -qw -- "$package" || fail "$package is not blocked during the build"
	! sh tools/build/image-packages.sh | grep -qx -- "$package" || fail "the image asks for $package"
done
grep -qx 'Pin-Priority: -1' config/apt/preferences || fail 'the block must refuse the packages, not only prefer others'
grep -qx 'Pin: release \*' config/apt/preferences || fail 'the block must cover every package source'

# The check runs after the last hook that can change the packages (dpkg --verify and apt-get -s only look).
after=
for other in config/hooks/live/*.hook.chroot; do
	if [ "$other" = "$hook" ]; then
		after=yes
	elif [ -n "$after" ] && sed 's/dpkg --verify//g; s/apt-get -s //g' "$other" | grep -Eq '^[^#]*(apt|apt-get|aptitude|dpkg)[[:space:]]'; then
		fail "$other may change the packages after the firmware check"
	fi
done
[ -n "$after" ] || fail "no $hook"

# What apt installs for a list (standard input): its packages and what they depend on or
# recommend, without the blocked ones. "brings" is from trixie's package index (2026-12-23).
# The hook's own list plays no part, so a package dropped from ours is missing here too.
brings='firmware-libertas firmware-marvell-prestera
firmware-linux firmware-linux-free firmware-linux-nonfree intel-microcode amd64-microcode
firmware-linux-free firmware-carl9170 firmware-ath9k-htc
firmware-linux-nonfree firmware-misc-nonfree firmware-amd-graphics intel-microcode amd64-microcode
firmware-misc-nonfree firmware-nvidia-graphics firmware-intel-graphics firmware-intel-misc firmware-mediatek'
blocked=$(sed -n 's/^Package: //p' config/apt/preferences | tr '\n' ' ')
resolve() {
	{ printf '%s\n' "$brings"; echo; grep '^[a-z]'; } | awk -v blocked=" $blocked " '
		!listed && NF == 0 { listed = 1; next }
		!listed { n[$1] = NF; for (i = 2; i <= NF; i++) needs[$1, i] = $i; next }
		{ queue[++last] = $1 }
		END {
			for (at = 1; at <= last; at++) {
				p = queue[at]
				if (p in seen || index(blocked, " " p " ")) continue
				seen[p] = 1
				print p
				for (i = 2; i <= n[p]; i++) queue[++last] = needs[p, i]
			}
		}' | sort
}
resolve <"$list" >"$work/resolved"
wanted=$(sed -n "/^wanted='/,/'\$/p" "$hook" | sed "s/^wanted=//; s/'//g" | tr ' ' '\n' | sed '/^$/d')
printf '%s\n' "$wanted" | sort | diff - "$work/resolved" >&2 ||
	fail "the hook (<) doesn't want what the package list (>) installs"

# A fake dpkg-query that answers only the exact question: this image, status and name, all
# three patterns. The hook hides dpkg-query's errors, so a wrong question is noted in a file.
mkdir "$work/bin"
cat >"$work/bin/dpkg-query" <<'FAKE'
#!/bin/sh
root=none
[ "${1#--root=}" = "$1" ] || { root=${1#--root=}; shift; }
printf '%s\n' "$@" >"$FAKE_PACKAGES.asked"
printf '%s\n' -W '-f=${db:Status-Status} ${Package}\n' 'firmware-*' '*-firmware*' '*-microcode' |
	cmp -s - "$FAKE_PACKAGES.asked" && [ "$root" = "$FAKE_ROOT" ] || {
	printf '%s\n' "root $root: $*" >>"$FAKE_PACKAGES.wrong"
	exit 2
}
grep -E ' (firmware-.*|.*-firmware.*|.*-microcode)$' "$FAKE_PACKAGES"
FAKE
chmod +x "$work/bin/dpkg-query"
export FAKE_PACKAGES="$work/packages"
n=0
reset() { # a fresh image with the firmware the package list brings
	n=$((n + 1))
	root=$work/root$n
	mkdir -p "$root/usr/lib/firmware/brcm"
	{ sed 's/^/installed /' "$work/resolved"; echo 'installed bash'; echo 'config-files firmware-ivtv'; } >"$FAKE_PACKAGES"
}
run() {
	status=0
	FAKE_ROOT="$root" PATH="$work/bin:$PATH" VESPER_ROOT="$root" sh "$hook" >"$work/out" 2>&1 || status=$?
}
refused() { # WHAT TEXT
	run
	[ "$status" != 0 ] || fail "the hook accepts $1"
	grep -q -- "$2" "$work/out" || fail "the hook doesn't name the problem ($1): $(cat "$work/out")"
}

reset
run
[ "$status" = 0 ] || fail "the hook refuses the chosen firmware: $(cat "$work/out")"
grep -q "$(printf '%s\n' "$wanted" | wc -l | tr -d ' ') packages" "$work/out" || fail 'the hook counts wrong'

# A package dropped from the list. (Those that another one brings anyway don't matter.)
for package in firmware-iwlwifi firmware-sof-signed firmware-linux; do
	reset
	grep -vx -- "$package" "$list" | resolve | sed 's/^/installed /' >"$FAKE_PACKAGES"
	refused "a list without $package" 'is missing'
done
for package in firmware-iwlwifi intel-microcode bluez-firmware; do
	reset
	sed "s/^installed $package\$/not-installed $package/" "$FAKE_PACKAGES" >"$work/new" && mv "$work/new" "$FAKE_PACKAGES"
	refused "an image without $package" "$package is missing"
done
for package in firmware-b43-installer firmware-new-thing dahdi-firmware-nonfree firmware-linux-extra; do
	reset
	echo "installed $package" >>"$FAKE_PACKAGES"
	refused "$package" "$package is installed"
done
for dir in b43 b43legacy; do
	reset
	mkdir "$root/usr/lib/firmware/$dir"
	refused "files in $dir" "/usr/lib/firmware/$dir holds Broadcom firmware"
	# Where /lib is a folder of its own.
	reset
	mkdir -p "$root/lib/firmware/$dir"
	refused "files in /lib's $dir" "$root/lib/firmware/$dir holds Broadcom firmware"
done
[ ! -e "$FAKE_PACKAGES.wrong" ] || fail "the hook asks dpkg-query something else: $(sort -u "$FAKE_PACKAGES.wrong")"

[ "$failures" = 0 ] || exit 1
echo 'firmware_test: ok'
