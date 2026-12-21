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

# report NAME FIREWALL APPARMOR [LISTENING]: a report with those section bodies around
# other sections.
report() {
	{
		printf '== vesper-boot-profile part 1\n== pressure\ncpu some avg10=0.00\n'
		printf '== firewall\n%s\n' "$2"
		printf '== apparmor\n%s\n' "$3"
		printf '== listening\n%s\n== cpu-times\nps\n' "${4-$good_ls}"
	} >"$work/$1"
}
good_fw='Status: active
Logging: on (low)
Default: deny (incoming), allow (outgoing), deny (routed)
New profiles: skip'
# Loopback only, plus a DHCP client: allowed.
good_ls='udp UNCONN 0 0 127.0.0.53%lo:53 0.0.0.0:*
udp UNCONN 0 0 0.0.0.0%lo:5353 0.0.0.0:*
tcp LISTEN 0 4096 127.0.0.1:631 0.0.0.0:*
tcp LISTEN 0 4096 [::1]:631 [::]:*
udp UNCONN 0 0 0.0.0.0%enp1s0:68 0.0.0.0:*
udp UNCONN 0 0 [fe80::1%enp1s0]:546 [::]:*'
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
grep -Fq '127.0.0.1:631' "$work/out" || fail 'good: listening sockets not printed'

# Over a UART every line ends in CR LF.
awk '{ printf "%s\r\n", $0 }' "$work/good" >"$work/crlf"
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

# A rule that lets connections in.
report allow-rule "$(printf '%s\n\nTo                         Action      From\n--                         ------      ----\n1714:1764/tcp (KDE Connect) ALLOW IN    192.168.0.0/16' "$good_fw")" "$good_aa"
fails allow-rule 'rules that allow incoming connections'
grep -Fq '1714:1764/tcp (KDE Connect) ALLOW IN' "$work/err" || fail 'allow-rule: the rule is not named'
# An outgoing rule is fine.
report allow-out "$(printf '%s\n\nTo                         Action      From\n--                         ------      ----\n53                         ALLOW OUT   Anywhere' "$good_fw")" "$good_aa"
passes allow-out

# KDE Connect listening on every address, as before it was turned off.
report kdeconnect "$good_fw" "$good_aa" "$(printf '%s\nudp UNCONN 0 0 *:1716 *:*\ntcp LISTEN 0 50 *:1716 *:*' "$good_ls")"
fails kdeconnect 'listening on the network'
grep -Fq 'tcp LISTEN 0 50 *:1716' "$work/err" || fail 'kdeconnect: the listener is not named'
if grep -Fq '127.0.0.1:631' "$work/err"; then fail 'kdeconnect: a loopback listener was reported as exposed'; fi
report ipv6 "$good_fw" "$good_aa" 'tcp LISTEN 0 128 [::]:22 [::]:*'
fails ipv6 'listening on the network'
report lan "$good_fw" "$good_aa" 'tcp LISTEN 0 128 192.168.1.5:8080 0.0.0.0:*'
fails lan 'listening on the network'
report dhcp-tcp "$good_fw" "$good_aa" 'tcp LISTEN 0 128 0.0.0.0:68 0.0.0.0:*'
fails dhcp-tcp 'listening on the network'
report quiet "$good_fw" "$good_aa" ''
passes quiet
{
	printf '== firewall\n%s\n== apparmor\n%s\n' "$good_fw" "$good_aa"
} >"$work/no-listening"
fails no-listening 'no listening section'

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
