#!/bin/sh
# The image's firmware: chosen by a list, not by live-build, and the 0480 hook fails the build
# on anything more or less. Fake dpkg-query; writes only to a temporary directory.
set -eu
cd "$(dirname "$0")/.."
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
	! grep -rh '^[a-z]' config/package-lists | grep -qx -- "$package" || fail "$package is in a package list"
done
grep -qx 'Pin-Priority: -1' config/apt/preferences || fail 'the block must refuse the packages, not only prefer others'
grep -qx 'Pin: release \*' config/apt/preferences || fail 'the block must cover every package source'

# The check runs after the last hook that can change the packages (dpkg --verify only looks).
after=
for other in config/hooks/live/*.hook.chroot; do
	if [ "$other" = "$hook" ]; then
		after=yes
	elif [ -n "$after" ] && sed 's/dpkg --verify//g' "$other" | grep -Eq '^[^#]*(apt|apt-get|aptitude|dpkg)[[:space:]]'; then
		fail "$other may change the packages after the firmware check"
	fi
done
[ -n "$after" ] || fail "no $hook"

# Every listed package is one the hook wants.
wanted=$(sed -n "/^wanted='/,/'\$/p" "$hook" | sed "s/^wanted=//; s/'//g" | tr ' ' '\n' | sed '/^$/d')
for package in $(grep '^[a-z]' "$list"); do
	printf '%s\n' "$wanted" | grep -qx -- "$package" || fail "the hook doesn't check for $package"
done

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
reset() { # a fresh image with exactly the chosen firmware
	n=$((n + 1))
	root=$work/root$n
	mkdir -p "$root/usr/lib/firmware/brcm"
	{ printf '%s\n' "$wanted" | sed 's/^/installed /'; echo 'installed bash'; echo 'config-files firmware-ivtv'; } >"$FAKE_PACKAGES"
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
