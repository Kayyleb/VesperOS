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
		printf '== firewall-rules\n%s\n' "${4-$good_rules}"
		printf '== apparmor\n%s\n' "$3"
		printf '== listening\ntcp LISTEN 0 50 *:1716 *:*\n== cpu-times\nps\n'
	} >"$work/$1"
}
# As trixie's ufw 0.36.2 and iptables print them.
good_fw='Status: active
Logging: on (low)
Default: deny (incoming), allow (outgoing), disabled (routed)
New profiles: skip'
good_rules='ipv4 -P INPUT DROP
ipv4 -A INPUT -j ufw-before-logging-input
ipv4 -A INPUT -j ufw-before-input
ipv4 -A INPUT -j ufw-after-input
ipv4 -A INPUT -j ufw-after-logging-input
ipv4 -A INPUT -j ufw-reject-input
ipv4 -A INPUT -j ufw-track-input
ipv6 -P INPUT DROP
ipv6 -A INPUT -j ufw6-before-logging-input
ipv6 -A INPUT -j ufw6-before-input
ipv6 -A INPUT -j ufw6-after-input
ipv6 -A INPUT -j ufw6-after-logging-input
ipv6 -A INPUT -j ufw6-reject-input
ipv6 -A INPUT -j ufw6-track-input'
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

report allow "$(printf 'Status: active\nDefault: allow (incoming), allow (outgoing), deny (routed)')" "$good_aa"
fails allow 'does not deny incoming'

# ufw's settings say deny, but the kernel lets traffic in: ufw status alone can't tell.
# rules NAME SED MESSAGE: the good rules changed by SED must fail with MESSAGE.
rules() {
	changed=$(printf '%s\n' "$good_rules" | sed "$2")
	[ "$changed" != "$good_rules" ] || fail "$1: the change did nothing"
	report "$1" "$good_fw" "$good_aa" "$changed"
	fails "$1" "$3"
}
rules accept4 's/^ipv4 -P INPUT DROP/ipv4 -P INPUT ACCEPT/' 'does not drop incoming IPv4'
rules accept6 's/^ipv6 -P INPUT DROP/ipv6 -P INPUT ACCEPT/' 'does not drop incoming IPv6'
rules flushed4 '/^ipv4 .*ufw-before-input/d' "IPv4 traffic does not go through ufw's rules"
rules flushed6 '/^ipv6 .*ufw6-before-input/d' "IPv6 traffic does not go through ufw's rules"
rules no-ipv6 's/^ipv6 .*/ipv6 ip6tables: not found/' 'does not drop incoming IPv6'
rules hole 's/^ipv4 -P INPUT DROP/&\
ipv4 -A INPUT -p tcp -m tcp --dport 22 -j ACCEPT/' "rules besides ufw's own"
grep -v -e '^== firewall-rules' -e '^ipv[46] ' "$work/good" >"$work/no-rules"
fails no-rules 'no firewall-rules section'
# A section printed twice: the first one counts.
{ cat "$work/good"; printf '== firewall\nStatus: inactive\n'; } >"$work/twice"
passes twice

report no-lsm "$good_fw" "$(printf 'lsm: No - disabled at boot.\napparmor.service: inactive')"
fails no-lsm 'AppArmor is not enabled'

# ufw not installed or not run as root: no status line at all.
report error 'ERROR: You need to be root to run this script' "$good_aa"
fails error 'the firewall is not active'

# "Status: active" in a later section doesn't count for the firewall.
{
	printf '== firewall\nStatus: inactive\n== firewall-rules\n%s\n== apparmor\n%s\n' "$good_rules" "$good_aa"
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
