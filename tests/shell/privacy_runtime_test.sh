#!/bin/sh
# privacy_runtime_test.sh
#
# tests/boot/check-privacy.sh: passes a boot report whose firewall is active and denies
# incoming connections and whose kernel has AppArmor on; fails anything else.
#
# Author: Kayyleb
# Created: 2026-12-19
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
check=$PWD/tests/boot/check-privacy.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

[ -x "$check" ] || fail "$check is not executable"

# report NAME FIREWALL APPARMOR [LISTENING [RULES [LATE [KDECONNECTD]]]]: a report with
# those section bodies around other sections. Both samples end as a good one does, unless
# $ended or $ended_late says otherwise.
ended='ss: exit 0' ended_late='ss: exit 0'
report() {
	{
		printf '== vesper-boot-profile part 1\n== pressure\ncpu some avg10=0.00\n'
		printf '== firewall\n%s\n' "$2"
		printf '== firewall-rules\n%s\n' "${5-$good_rules}"
		printf '== apparmor\n%s\n' "$3"
		printf '== listening\n%s\n%s\n== cpu-times\nps\n' "${4-$good_ls}" "$ended"
		printf '== vesper-boot-profile part 2\n== listening-late\n%s\n%s\n' "${6-$good_ls}" "$ended_late"
		printf '== kdeconnectd\n%s\n== vesper-boot-profile done\n' "${7-not running}"
	} >"$work/$1"
}
# As trixie's ufw 0.36.2 and iptables print them.
good_fw='Status: active
Logging: on (low)
Default: deny (incoming), allow (outgoing), disabled (routed)
New profiles: skip'
# Loopback only, plus a DHCP client: allowed.
good_ls='udp UNCONN 0 0 127.0.0.53%lo:53 0.0.0.0:*
udp UNCONN 0 0 0.0.0.0%lo:5353 0.0.0.0:*
tcp LISTEN 0 4096 127.0.0.1:631 0.0.0.0:*
tcp LISTEN 0 4096 [::1]:631 [::]:*
udp UNCONN 0 0 0.0.0.0%enp1s0:68 0.0.0.0:* users:(("NetworkManager",pid=700,fd=26))
udp UNCONN 0 0 [fe80::1%enp1s0]:546 [::]:* users:(("NetworkManager",pid=700,fd=27))'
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
grep -Fq '127.0.0.1:631' "$work/out" || fail 'good: listening sockets not printed'

# Over a UART every line ends in CR LF.
awk '{ printf "%s\r\n", $0 }' "$work/good" >"$work/crlf"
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
	report "$1" "$good_fw" "$good_aa" "$good_ls" "$changed"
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

# On an installed system the service has loaded its profiles.
report disk "$good_fw" "$(printf 'lsm: Yes\napparmor.service: active\nprofiles: 105')"
sh "$check" "$work/disk" installed >"$work/out" 2>&1 || { cat "$work/out" >&2; fail 'disk: should pass'; }
for state in 'inactive 105' 'active 0' 'active' 'failed 0'; do
	report disk "$good_fw" "$(printf 'lsm: Yes\napparmor.service: %s\nprofiles: %s' "${state%% *}" "${state#* }")"
	if sh "$check" "$work/disk" installed >"$work/out" 2>&1; then fail "installed, AppArmor $state: should fail"; fi
	passes disk
done
if sh "$check" "$work/good" live >/dev/null 2>&1; then fail 'took an unknown word for "installed"'; fi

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

# A rule that lets connections in.
report allow-rule "$(printf '%s\n\nTo                         Action      From\n--                         ------      ----\n1714:1764/tcp (KDE Connect) ALLOW IN    192.168.0.0/16' "$good_fw")" "$good_aa"
fails allow-rule 'rules that allow incoming connections'
grep -Fq '1714:1764/tcp (KDE Connect) ALLOW IN' "$work/err" || fail 'allow-rule: the rule is not named'
report limit-rule "$(printf '%s\n\n22/tcp                     LIMIT IN    Anywhere' "$good_fw")" "$good_aa"
fails limit-rule 'rules that allow incoming connections'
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
report dhcp-other "$good_fw" "$good_aa" 'udp UNCONN 0 0 0.0.0.0:68 0.0.0.0:* users:(("backdoor",pid=9,fd=3))'
fails dhcp-other 'listening on the network'
report quiet "$good_fw" "$good_aa" ''
passes quiet
report quiet-late "$good_fw" "$good_aa" "$good_ls" "$good_rules" ''
passes quiet-late
# ss that could not look: as the real one says it, with its 0, with another status, or cut
# off before it said how it ended. In either sample.
for sample in ended ended_late; do
	for end in 'Cannot open netlink socket: Address family not supported by protocol
ss: exit 0' 'ss: Permission denied
ss: exit 1' 'ss: exit 127' ''; do
		ended='ss: exit 0' ended_late='ss: exit 0'
		eval "$sample=\$end"
		report unread "$good_fw" "$good_aa" '' "$good_rules" ''
		case $end in
		*'ss: exit 0') fails unread 'not a list of sockets' ;;
		*) fails unread 'sockets could not be read' ;;
		esac
	done
done
ended='ss: exit 0' ended_late='ss: exit 0'
report odd "$good_fw" "$good_aa" 'tcp LISTEN 0.0.0.0:22'
fails odd 'not a list of sockets'
# KDE Connect as #45's first version had it: started by the system tray, not listening yet
# at the first sample.
report late "$good_fw" "$good_aa" "$good_ls" "$good_rules" 'udp UNCONN 0 0 *:1716 *:* users:(("kdeconnectd",pid=1200,fd=20))'
fails late 'listening on the network (listening-late)'
report daemon "$good_fw" "$good_aa" "$good_ls" "$good_rules" "$good_ls" running
fails daemon "KDE Connect's daemon runs"
report daemon-unknown "$good_fw" "$good_aa" "$good_ls" "$good_rules" "$good_ls" 'unknown: pgrep failed'
fails daemon-unknown "cannot tell whether KDE Connect's daemon runs"
sed '/^== kdeconnectd$/,$d' "$work/good" >"$work/cut"
fails cut 'listening-late section is cut short'
sed '/^== kdeconnectd$/,/^not running$/d' "$work/good" >"$work/no-kdeconnectd"
fails no-kdeconnectd 'no kdeconnectd section'
sed '/^== listening-late$/,/^== kdeconnectd$/d' "$work/good" >"$work/no-late"
fails no-late 'no listening-late section'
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
