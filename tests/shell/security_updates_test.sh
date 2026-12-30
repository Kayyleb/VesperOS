#!/bin/sh
# security_updates_test.sh
#
# The command vesper-security-updates, and updates-can-run, which says when, in a folder that stands
# in for the system, with a fake apt-config and other commands. That the updates really come, and only the right ones, is in
# tests/packages/vesper-updates.sh.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
command=$PWD/src/vesper-updates/usr/bin/vesper-security-updates
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
root=$work/root
conf=$root/etc/apt/apt.conf.d
mkdir -p "$conf" "$root/var/lib/apt/periodic" "$root/run" "$work/bin"

# apt-config shell NAME KEY...: what the files in the folder say, the last one wins, and nothing
# for a key that none has.
cat >"$work/bin/apt-config" <<'END'
#!/bin/sh
[ ! -e "$VESPER_ROOT/broken" ] || exit 100
[ "$1" = shell ] || exit 9
shift
while [ $# -gt 0 ]; do
	value=$(cat "$VESPER_ROOT"/etc/apt/apt.conf.d/* 2>/dev/null | sed -n "s/^ *$2 \"\(.*\)\";\$/\1/p" | tail -n 1)
	[ -z "$value" ] || echo "$1='$value'"
	shift 2
done
END
chmod +x "$work/bin/apt-config"
run() { PATH="$work/bin:$PATH" VESPER_ROOT="$root" sh "$command" "$@"; }
is() { [ "$(run | sed -n 1p)" = "security-updates: $1" ] || fail "$2: $(run)"; }

is off 'without any setting'
[ "$(run status | sed -n '2,$p')" = 'last-done: never
restart-needed: no' ] || fail "nothing happened yet: $(run)"
printf '// Debian'"'"'s file\nAPT::Periodic::Update-Package-Lists "1";\napt::periodic::unattended-upgrade "1" ;\nAPT::Periodic::Update-Package-Lists "1"; APT::Periodic::AutocleanInterval "7";\n' >"$conf/20auto-upgrades"
run off
is off 'after off'
[ "$(cat "$conf/20auto-upgrades")" = '// Debian'"'"'s file
APT::Periodic::Update-Package-Lists "1"; APT::Periodic::AutocleanInterval "7";
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Unattended-Upgrade "0";' ] || fail "the file after off: $(cat "$conf/20auto-upgrades")"
run on
is on 'after on'
grep -q 'AutocleanInterval "7"' "$conf/20auto-upgrades" || fail 'another setting is gone'
[ "$(grep -c Unattended-Upgrade "$conf/20auto-upgrades")" = 1 ] || fail 'the setting is there twice'
[ -r "$conf/20auto-upgrades" ] && [ "$(ls "$root/etc/apt")" = apt.conf.d ] || fail "left behind: $(ls "$root/etc/apt")"
case $(ls -l "$conf/20auto-upgrades") in -rw-r--r--*) ;; *) fail 'the file is not for everybody to read' ;; esac
rm "$conf/20auto-upgrades"
run on
is on 'without the file before'

touch "$root/var/lib/apt/periodic/upgrade-stamp" "$root/run/reboot-required"
[ "$(run status | sed -n '2,$p')" = "last-done: $(date +%Y-%m-%d)
restart-needed: yes" ] || fail "after an update: $(run)"
echo 'PASS: on, off, and what it says'

for line in 'APT::Periodic::Enable "0";' 'APT::Periodic::Update-Package-Lists "0";' 'APT::Periodic::Unattended-Upgrade "0";'; do
	echo "$line" >"$conf/99local"
	case $line in *Lists*) is on "$line: what Discover finds still installs" ;; *) is off "$line in a later file" ;; esac
	if run on 2>"$work/err"; then fail "on in spite of $line"; fi
	case $line in *Lists*) says='turns off looking for updates' ;; *) says='says otherwise' ;; esac
	grep -q "another file in .* $says" "$work/err" || fail "it says: $(cat "$work/err")"
done
rm "$conf/99local"
: >"$root/broken"
if run status >"$work/out" 2>"$work/err"; then fail 'a state, though apt-config fails'; fi
[ ! -s "$work/out" ] && grep -q "can't read apt's settings" "$work/err" || fail "apt-config fails: $(cat "$work/out" "$work/err")"
rm "$root/broken"
for wrong in 'on off' 'On' 'status now' '--help'; do
	code=0
	# shellcheck disable=SC2086 # words
	run $wrong >"$work/out" 2>&1 || code=$?
	[ "$code" = 2 ] && grep -q '^usage: ' "$work/out" || fail "$wrong: $code, $(cat "$work/out")"
done
echo 'PASS: other settings, and wrong words'

# A user who isn't root: polkit asks for the password, for this very program and word.
printf '#!/bin/sh\necho 1000\n' >"$work/bin/id"
printf '#!/bin/sh\necho "pkexec $*"\n' >"$work/bin/pkexec"
chmod +x "$work/bin/id" "$work/bin/pkexec"
[ "$(PATH="$work/bin:$PATH" VESPER_ROOT='' sh "$command" off)" = 'pkexec /usr/bin/vesper-security-updates off' ] || fail 'not through pkexec'
policy=src/vesper-updates/usr/share/polkit-1/actions/org.vesper.security-updates.policy
grep -q '"org.freedesktop.policykit.exec.path">/usr/bin/vesper-security-updates<' "$policy" || fail "$policy is for another program"
python3 -I - "$policy" <<'END' || fail "$policy"
import sys
import xml.etree.ElementTree as tree
defaults = tree.parse(sys.argv[1]).find("action/defaults")
assert {d.tag: d.text for d in defaults} == {"allow_any": "auth_admin", "allow_inactive": "auth_admin", "allow_active": "auth_admin_keep"}
END
echo 'PASS: only with an administrator'"'"'s password'

# When: a network after so many looks (never: 99), one that NetworkManager calls metered or not.
mkdir -p "$root/proc"
cat >"$work/bin/ip" <<'END'
#!/bin/sh
case $* in
"route show default")
	echo look >>"$LOOKS"
	[ "$(grep -c . "$LOOKS")" -gt "$UP" ] && [ "$ROUTE" = 4 ] && echo 'default via 10.0.2.2 dev wlan0'
	;;
"-6 route show default")
	[ "$(grep -c . "$LOOKS")" -gt "$UP" ] && [ "$ROUTE" = 6 ] && echo 'default via fe80::2 dev wlan0'
	;;
*) exit 9 ;;
esac
exit 0
END
printf '#!/bin/sh\necho "$1" >>"$LOOKS.slept"\n' >"$work/bin/sleep"
printf '#!/bin/sh\n[ -n "$METERED" ] && echo "u $METERED"\n' >"$work/bin/busctl"
chmod +x "$work/bin/ip" "$work/bin/sleep" "$work/bin/busctl"
when() { # EXPECTED LOOKS UPTIME UP ROUTE METERED [--wait]
	expected=$1 looks=$2 up=$3
	echo "$up 1000.00" >"$root/proc/uptime"
	: >"$work/looks"
	: >"$work/looks.slept"
	code=0
	PATH="$work/bin:$PATH" VESPER_ROOT="$root" LOOKS="$work/looks" UP=$4 ROUTE=$5 METERED=$6 \
		sh src/vesper-updates/usr/lib/vesper/updates-can-run ${7:+"$7"} >"$work/out" 2>&1 || code=$?
	[ "$code" = "$expected" ] && [ "$(grep -c . "$work/looks")" = "$looks" ] ||
		fail "updates-can-run $*: $code after $(grep -c . "$work/looks") looks, $(cat "$work/out")"
	# A second between two looks, and two more if the network came only now: NetworkManager says
	# a little later what kind it is.
	slept=
	while [ "$looks" -gt 1 ]; do slept="${slept}1 " looks=$((looks - 1)); done
	[ -z "$slept" ] || [ "$code$(cat "$work/out")" = '1not now: no network' ] || slept="${slept}2 "
	[ "$(tr '\n' ' ' <"$work/looks.slept")" = "$slept" ] || fail "updates-can-run $*: slept $(cat "$work/looks.slept")"
}
when 1 0 299.99 0 4 4
when 0 1 300.00 0 4 4
when 0 1 9000.10 0 6 2
when 0 1 9000.10 0 4 0
when 1 1 9000.10 0 4 1
when 1 1 9000.10 0 4 3
when 0 1 9000.10 0 4 '' # no NetworkManager
when 1 1 9000.10 99 4 4
when 1 1 9000.10 5 4 4
when 0 6 9000.10 5 4 4 --wait
when 0 31 9000.10 30 6 4 --wait
when 1 31 9000.10 99 4 4 --wait
when 1 4 9000.10 3 4 1 --wait
# The search waits for the network, installing doesn't.
units=src/vesper-updates/usr/lib/systemd/system
grep -qx 'ExecCondition=/usr/lib/vesper/updates-can-run --wait' "$units/apt-daily.service.d/10-vesper.conf" ||
	fail "the search doesn't ask whether it can run, or doesn't wait"
grep -qx 'ExecCondition=/usr/lib/vesper/updates-can-run' "$units/apt-daily-upgrade.service.d/10-vesper.conf" ||
	fail "installing doesn't ask whether it can run, or waits"
echo 'PASS: online, not metered, and not right after the start'

# The notice that a restart is needed: fakes stand for the notification and for Plasma.
cat >"$work/bin/notify-send" <<'END'
#!/bin/sh
for word; do printf '%s\n' "$word"; done >"$SAID"
printf %s "${ANSWER:+$ANSWER
}"
END
printf '#!/bin/sh\necho "$*" >>"$ASKED"\n' >"$work/bin/busctl"
chmod +x "$work/bin/notify-send" "$work/bin/busctl"
for answer in '' restart other; do
	rm -f "$work/asked"
	PATH="$work/bin:$PATH" SAID="$work/said" ASKED="$work/asked" ANSWER=$answer sh src/vesper-updates/usr/lib/vesper/restart-notice ||
		fail "restart-notice, answer '$answer': $?"
	grep -qx -- '--expire-time=0' "$work/said" && grep -qx -- '--action=restart=Restart…' "$work/said" ||
		fail "the notice: $(cat "$work/said")"
	# Only a question, never a restart by itself.
	if [ "$answer" = restart ]; then
		[ "$(cat "$work/asked")" = '--user --quiet call org.kde.LogoutPrompt /LogoutPrompt org.kde.LogoutPrompt promptReboot' ] ||
			fail "the button: $(cat "$work/asked")"
	else
		[ ! -e "$work/asked" ] || fail "asked to restart after '$answer'"
	fi
done
# Plasma's question fails: no second notice, which a failed service would bring.
printf '#!/bin/sh\nexit 1\n' >"$work/bin/busctl"
PATH="$work/bin:$PATH" SAID="$work/said" ANSWER=restart sh src/vesper-updates/usr/lib/vesper/restart-notice ||
	fail "restart-notice fails with Plasma's question"
units=src/vesper-updates/usr/lib/systemd/user
grep -qx 'PathExists=/run/reboot-required' "$units/vesper-restart-notice.path" || fail 'the notice waits for something else'
# Else it comes again and again.
grep -qx 'RemainAfterExit=yes' "$units/vesper-restart-notice.service" || fail 'the notice would come again and again'
# The desktop waits for all path units, so only the notice itself can wait for the desktop.
grep -qx 'After=graphical-session.target' "$units/vesper-restart-notice.service" || fail 'the notice comes before the desktop'
! grep -q '^After=' "$units/vesper-restart-notice.path" || fail 'the path unit waits for what waits for it'
echo 'PASS: one notice that a restart is needed'
