#!/bin/sh
# The 0470-network-claims hook: every enabled timer and autostart entry must be known, and
# nothing in the image may add a request the privacy page doesn't mention. Runs against a
# fake root with a fake dpkg-query.
set -eu

cd "$(dirname "$0")/.."
hook=$PWD/config/hooks/live/0470-network-claims.hook.chroot
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

[ -x "$hook" ] || fail 'the hook is not executable'
mkdir "$work/bin"
cat >"$work/bin/dpkg-query" <<'EOF'
#!/bin/sh
[ "$*" = "--root=$VESPER_ROOT -W -f=\${db:Status-Status} network-manager-config-connectivity-debian" ] || exit 9
[ -n "${FAKE_CONNECTIVITY:-}" ] || exit 1
printf '%s' "$FAKE_CONNECTIVITY"
EOF
chmod +x "$work/bin/dpkg-query"

# A tree like the built image: the timers and autostart entries CI's boot reported.
new_root() {
	root=$work/$1
	mkdir -p "$root/etc/systemd/system/timers.target.wants" "$root/etc/systemd/user/timers.target.wants" \
		"$root/etc/systemd/user/plasma-core.target.wants" "$root/usr/lib/systemd/system/timers.target.wants" \
		"$root/etc/xdg/autostart" "$root/etc/apt/apt.conf.d" "$root/etc/NetworkManager/conf.d" "$root/etc/skel"
	for t in apt-daily apt-daily-upgrade dpkg-db-backup e2scrub_all fstrim logrotate man-db \
		snapper-boot snapper-cleanup snapper-timeline fwupd-refresh; do
		ln -s "/usr/lib/systemd/system/$t.timer" "$root/etc/systemd/system/timers.target.wants/$t.timer"
	done
	ln -s /dev/null "$root/etc/systemd/system/fwupd-refresh.timer"
	ln -s ../systemd-tmpfiles-clean.timer "$root/usr/lib/systemd/system/timers.target.wants/systemd-tmpfiles-clean.timer"
	for t in drkonqi-coredump-cleanup drkonqi-sentry-postman; do
		ln -s "/usr/lib/systemd/user/$t.timer" "$root/etc/systemd/user/timers.target.wants/$t.timer"
	done
	ln -s /usr/lib/systemd/user/drkonqi-sentry-postman.timer \
		"$root/etc/systemd/user/plasma-core.target.wants/drkonqi-sentry-postman.timer"
	for e in at-spi-dbus-bus baloo_file calamares-desktop-icon gmenudbusmenuproxy kaccess kglobalacceld kup-daemon \
		orca-autostart org.kde.discover.notifier org.kde.kdeconnect.daemon org.kde.plasma-fallback-session-restore \
		org.kde.plasmashell org.kde.xwaylandvideobridge org.vesper.welcome.qml pam_kwallet_init \
		polkit-kde-authentication-agent-1 powerdevil xdg-user-dirs xembedsniproxy; do
		printf '[Desktop Entry]\nType=Application\n' >"$root/etc/xdg/autostart/$e.desktop"
	done
	printf 'APT::Periodic::Update-Package-Lists "0";\n// APT::Periodic::Unattended-Upgrade "1";\n' >"$root/etc/apt/apt.conf.d/20periodic"
	printf '[main]\nplugins=ifupdown,keyfile\n\n[connectivity]\n#uri=http://example.org\nuri=\n\n[device]\nuri=unrelated\n' \
		>"$root/etc/NetworkManager/NetworkManager.conf"
	printf '[Global]\nFeedbackLevel=0\n' >"$root/etc/xdg/PlasmaUserFeedback"
	printf '[DrKonqi]\nSentry=false\n' >"$root/etc/xdg/drkonqirc"
}

run_hook() {
	PATH="$work/bin:$PATH" VESPER_ROOT="$root" FAKE_CONNECTIVITY="${connectivity:-}" sh "$hook" >"$work/out" 2>&1
}

new_root good
before=$(find "$root" | sort | cksum)
run_hook || { cat "$work/out" >&2; fail 'rejected an image like ours'; }
grep -q '32 timers and autostart entries, all known' "$work/out" || fail "unexpected output: $(cat "$work/out")"
[ "$before" = "$(find "$root" | sort | cksum)" ] || fail 'the hook changed the image'
# Our own entry must be known under the name it ships with.
for f in config/includes.chroot/etc/xdg/autostart/*.desktop; do
	[ -e "$root/etc/xdg/autostart/${f##*/}" ] || fail "${f##*/} is not in this test's image"
done
echo 'PASS: the timers and autostart entries of our image are all known'

# reject NAME TEXT: the hook must fail on $root and say TEXT.
reject() {
	if run_hook; then fail "$1: accepted"; fi
	grep -qF -- "$2" "$work/out" || { cat "$work/out" >&2; fail "$1: did not say [$2]"; }
	echo "PASS: rejects $1"
}
n=0
for place in etc/systemd/system/timers.target.wants usr/lib/systemd/system/multi-user.target.wants \
	etc/systemd/user/default.target.wants usr/lib/systemd/user/timers.target.requires \
	usr/local/lib/systemd/system/timers.target.upholds; do
	n=$((n + 1))
	new_root "timer$n"
	mkdir -p "$root/$place"
	ln -s /nowhere/phone-home.timer "$root/$place/phone-home.timer"
	scope=${place#*systemd/}
	reject "an unknown timer in $place" "${scope%%/*}/phone-home.timer starts by itself"
done
# The scope counts: a user timer isn't known because a system one of that name is.
new_root scope
ln -s /nowhere "$root/etc/systemd/user/timers.target.wants/fstrim.timer"
reject 'a known name in the other scope' 'user/fstrim.timer starts by itself'
new_root unmasked
rm "$root/etc/systemd/system/fwupd-refresh.timer"
reject 'the firmware timer when it is not masked' 'system/fwupd-refresh.timer starts by itself'
new_root entry
: >"$root/etc/xdg/autostart/org.example.sync.desktop"
reject 'an unknown autostart entry' 'autostart/org.example.sync.desktop starts by itself'
new_root skel
mkdir -p "$root/etc/skel/.config/autostart"
: >"$root/etc/skel/.config/autostart/sync.desktop"
reject 'an autostart entry for new users' 'autostart/sync.desktop starts by itself'
new_root norow
rm "$root/etc/xdg/autostart/org.kde.discover.notifier.desktop"
reject 'a row of the privacy page with nothing behind it' 'org.kde.discover.notifier.desktop is a row'
new_root periodic
printf 'APT::Periodic::Update-Package-Lists "1";\n' >"$root/etc/apt/apt.conf.d/20auto-upgrades"
reject 'daily downloads by apt' 'apt downloads by itself'
new_root nm
printf '[connectivity]\nuri=http://network-test.debian.org/nm\n' >"$root/etc/NetworkManager/conf.d/20-connectivity.conf"
reject "NetworkManager's connectivity check" 'connectivity check'
new_root package
connectivity=installed
reject "the package that turns it on" 'network-manager-config-connectivity-debian is installed'
connectivity=
new_root feedback
printf '[Global]\nFeedbackLevel=64\n' >"$root/etc/xdg/PlasmaUserFeedback"
reject "KDE's usage data" 'usage data or automatic crash reports'
new_root sentry
mkdir -p "$root/etc/skel/.config"
printf '[DrKonqi]\nSentry=true\n' >"$root/etc/skel/.config/drkonqirc"
reject 'automatic crash reports' 'usage data or automatic crash reports'
root=$work/empty
mkdir "$root"
reject 'an empty tree' 'is this the image?'
