#!/bin/sh
# tests/boot/check-privacy.sh: passes a boot report whose firewall is active and denies
# incoming connections and whose kernel has AppArmor on; fails anything else.
set -eu

cd "$(dirname "$0")/.."
check=$PWD/tests/boot/check-privacy.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

[ -x "$check" ] || fail "$check is not executable"

# report NAME FIREWALL APPARMOR: a report with those section bodies around other sections.
report() {
	{
		printf '== vesper-boot-profile part 1\n== pressure\ncpu some avg10=0.00\n'
		printf '== firewall\n%s\n' "$2"
		printf '== apparmor\n%s\n' "$3"
		printf '== listening\ntcp LISTEN 0 50 *:1716 *:*\n== cpu-times\nps\n'
	} >"$work/$1"
}
good_fw='Status: active
Logging: on (low)
Default: deny (incoming), allow (outgoing), deny (routed)
New profiles: skip'
good_aa='lsm: Yes
apparmor.service: inactive
profiles: 0'

# passes NAME / fails NAME MESSAGE: run the check on report NAME.
passes() {
	sh "$check" "$work/$1" >"$work/out" 2>"$work/err" ||
		{ cat "$work/err" >&2; fail "$1: should pass"; }
}
fails() {
	if sh "$check" "$work/$1" >"$work/out" 2>"$work/err"; then fail "$1: should fail"; fi
	grep -Fq "$2" "$work/err" || { cat "$work/err" >&2; fail "$1: no message \"$2\""; }
}

report good "$good_fw" "$good_aa"
passes good
grep -Fq 'firewall active' "$work/out" || fail 'good: no summary line'
grep -Fq '*:1716' "$work/out" || fail 'good: listening sockets not printed'

# Over a UART every line ends in CR LF.
sed 's/$/\r/' "$work/good" >"$work/crlf"
passes crlf

report inactive 'Status: inactive' "$good_aa"
fails inactive 'the firewall is not active'

report allow "$(printf 'Status: active\nDefault: allow (incoming), allow (outgoing), disabled (routed)')" "$good_aa"
fails allow 'does not deny incoming'

report no-lsm "$good_fw" "$(printf 'lsm: No - disabled at boot.\napparmor.service: inactive')"
fails no-lsm 'AppArmor is not enabled'

# ufw not installed or not run as root: no status line at all.
report error 'ERROR: You need to be root to run this script' "$good_aa"
fails error 'the firewall is not active'

# "Status: active" in a later section doesn't count for the firewall.
{
	printf '== firewall\nStatus: inactive\n== apparmor\n%s\n' "$good_aa"
	printf '== listening\nStatus: active\nDefault: deny (incoming)\n'
} >"$work/elsewhere"
fails elsewhere 'the firewall is not active'

printf '== vesper-boot-profile part 1\n== apparmor\n%s\n' "$good_aa" >"$work/no-firewall"
fails no-firewall 'no firewall section'

printf '== firewall\n%s\n' "$good_fw" >"$work/no-apparmor"
fails no-apparmor 'no apparmor section'

: >"$work/empty"
fails empty 'no firewall section'

fails missing 'no report at'

status=0
sh "$check" >/dev/null 2>&1 || status=$?
[ "$status" -eq 2 ] || fail "no arguments: exit $status, not 2"

echo 'privacy runtime check: ok'
