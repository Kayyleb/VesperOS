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
	grep -q 'another file in .* says otherwise' "$work/err" || fail "it says: $(cat "$work/err")"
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

# When: a fake NetworkManager, up or not, online or not, metered or not.
mkdir -p "$root/proc"
printf '#!/bin/sh\n[ "$*" = "is-active --quiet NetworkManager.service" ] && [ "$NM" = yes ]\n' >"$work/bin/systemctl"
printf '#!/bin/sh\n[ "$ONLINE" = yes ]\n' >"$work/bin/nm-online"
printf '#!/bin/sh\n[ -n "$METERED" ] && echo "u $METERED"\n' >"$work/bin/busctl"
chmod +x "$work/bin/systemctl" "$work/bin/nm-online" "$work/bin/busctl"
when() { # EXPECTED UPTIME NM ONLINE METERED
	echo "$2 1000.00" >"$root/proc/uptime"
	code=0
	PATH="$work/bin:$PATH" VESPER_ROOT="$root" NM=$3 ONLINE=$4 METERED=$5 \
		sh src/vesper-updates/usr/lib/vesper/updates-can-run >"$work/out" 2>&1 || code=$?
	[ "$code" = "$1" ] || fail "updates-can-run, $2 s after the start, NetworkManager $3, online $4, metered $5: $code, $(cat "$work/out")"
}
when 1 299.99 yes yes 4
when 0 300.00 yes yes 4
when 0 9000.10 yes yes 2
when 0 9000.10 yes yes 0
when 1 9000.10 yes yes 1
when 1 9000.10 yes yes 3
when 1 9000.10 yes no 4
when 0 9000.10 yes yes ''
when 0 9000.10 no no 1
for unit in apt-daily apt-daily-upgrade; do
	grep -qx 'ExecCondition=/usr/lib/vesper/updates-can-run' "src/vesper-updates/usr/lib/systemd/system/$unit.service.d/10-vesper.conf" ||
		fail "$unit doesn't ask whether it can run"
done
echo 'PASS: online, not metered, and not right after the start'
