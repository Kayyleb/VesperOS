#!/bin/sh
# check-privacy.sh
#
# Check the privacy defaults in a booted image, from the guest's boot report
# (/usr/lib/vesper/boot-profile, which the CI boot test saves as boot-shots/boot-profile.txt).
# Usage: check-privacy.sh REPORT [installed]
# "installed": the report is from an installed system, where AppArmor's profiles must be loaded.
#
# Fails unless the report's first "== firewall" section (`ufw status verbose`, run as root
# in the guest) says the firewall is active and denies incoming connections, the kernel's
# rules ("== firewall-rules", IPv4 and IPv6) drop what ufw's chains don't accept, and its
# "== apparmor" section says the kernel has AppArmor on. The live session doesn't load
# AppArmor profiles (Debian skips them on a live system's overlay), so profiles are
# reported, not checked. Nothing may listen on a non-loopback address, apart from DHCP
# clients, at either of two samples (`ss -Htulnp`: "== listening" about 20 s after the
# desktop appears, "== listening-late" 100 s later, for services that start slowly), and
# KDE Connect's daemon must not run ("== kdeconnectd"): nobody has allowed it. A sample that
# couldn't be taken fails too: ss must have ended well ("ss: exit 0") and printed nothing but
# sockets (it can exit with 0 after "Cannot open netlink socket").
#
# Author: Kayyleb
# Created: 2026-12-19
# License: GPL-3.0-or-later
set -eu

case $#:${2-} in
1: | 2:installed) ;;
*) echo 'usage: check-privacy.sh REPORT [installed]' >&2; exit 2 ;;
esac
report=$1
[ -f "$report" ] || { echo "check-privacy: no report at $report" >&2; exit 1; }

# The body of the first section named $1, without carriage returns (it came over a UART).
section() {
	tr -d '\r' <"$report" | awk -v name="== $1" '
		$0 == name { inside = 1; seen = 1; next }
		inside && /^== / { exit }
		inside { print }
		END { exit !seen }
	'
}

failed=
bad() {
	echo "check-privacy: $*" >&2
	failed=1
}

if firewall=$(section firewall); then
	printf '%s\n' "$firewall" | grep -qx 'Status: active' || bad 'the firewall is not active'
	printf '%s\n' "$firewall" | grep -q '^Default: deny (incoming)' ||
		bad 'the firewall does not deny incoming connections by default'
	# The image ships no rules that let connections in (KDE Connect's are added only when
	# its user allows them).
	if allowed=$(printf '%s\n' "$firewall" | grep -E ' (ALLOW|LIMIT) (IN|FWD)( |$)'); then
		bad "the firewall has rules that allow incoming connections:
$allowed"
	fi
else
	bad 'the report has no firewall section'
fi

if rules=$(section firewall-rules); then
	for v in 4 6; do
		printf '%s\n' "$rules" | grep -qx "ipv$v -P INPUT DROP" ||
			bad "the kernel does not drop incoming IPv$v traffic by default"
		chain=ufw-before-input
		[ "$v" = 4 ] || chain=ufw6-before-input
		printf '%s\n' "$rules" | grep -qx "ipv$v -A INPUT -j $chain" ||
			bad "incoming IPv$v traffic does not go through ufw's rules"
		# INPUT holds only ufw's own jumps: anything else could let traffic in before them.
		extra=$(printf '%s\n' "$rules" | grep "^ipv$v -A INPUT " | grep -Ev '^ipv[46] -A INPUT -j ufw6?-[a-z-]+$' || :)
		[ -z "$extra" ] || bad "rules besides ufw's own in INPUT:
$extra"
	done
else
	bad 'the report has no firewall-rules section'
fi

if apparmor=$(section apparmor); then
	printf '%s\n' "$apparmor" | grep -qx 'lsm: Yes' || bad 'AppArmor is not enabled in the kernel'
	if [ "${2-}" = installed ]; then
		printf '%s\n' "$apparmor" | grep -qx 'apparmor.service: active' || bad 'AppArmor is not running'
		printf '%s\n' "$apparmor" | grep -qxE 'profiles: [1-9][0-9]*' || bad 'AppArmor has no profiles loaded'
	fi
else
	bad 'the report has no apparmor section'
fi

# Nothing may listen on a non-loopback address: the firewall would block it, but a
# default install shouldn't offer anything to the network at all. DHCP clients (UDP 68 and
# 546, of NetworkManager or a DHCP program) are expected. `ss -Htulnp` columns: netid,
# state, queues, local address:port, peer, process. The section after the list must be there
# too: without it, the list may have been cut short.
for s in listening listening-late; do
	if ! listening=$(section "$s"); then
		bad "the report has no $s section"
		continue
	fi
	tr -d '\r' <"$report" | awk -v name="== $s" '
		inside && /^== / { ended = 1; exit }
		$0 == name { inside = 1 }
		END { exit !ended }' || bad "the $s section is cut short"
	[ "$(printf '%s\n' "$listening" | tail -n 1)" = 'ss: exit 0' ] || bad "the $s sockets could not be read (no \"ss: exit 0\")"
	listening=$(printf '%s\n' "$listening" | grep -v '^ss: exit 0$' || :)
	odd=$(printf '%s\n' "$listening" | awk 'NF && !($1 ~ /^(tcp|udp)$/ && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ && $5 ~ /:[0-9]+$/ && NF >= 6)')
	[ -z "$odd" ] || bad "not a list of sockets ($s):
$odd"
	exposed=$(printf '%s\n' "$listening" | awk '
		NF < 5 { next }
		{
			local = $5; port = local; sub(/.*:/, "", port); addr = substr(local, 1, length(local) - length(port) - 1)
			if (addr ~ /^127\./ || addr == "[::1]" || addr ~ /%lo$/) next
			if ($1 == "udp" && (port == "68" || port == "546") && $7 ~ /^users:\(\("(NetworkManager|dhclient|dhcpcd)"/) next
			print
		}')
	[ -z "$exposed" ] || bad "listening on the network ($s):
$exposed"
	sockets="${sockets-}$s:
${listening:-(none)}
"
done

# It would be up by the second sample however it was started: by autostart, or over D-Bus
# by Plasma's system tray.
if kdeconnectd=$(section kdeconnectd); then
	case $kdeconnectd in
	'not running') ;;
	running) bad "KDE Connect's daemon runs though nobody allowed it" ;;
	*) bad "cannot tell whether KDE Connect's daemon runs: $kdeconnectd" ;;
	esac
else
	bad 'the report has no kdeconnectd section'
fi

if [ -n "$failed" ]; then
	printf '%s\n' '--- firewall' "${firewall-}" '--- firewall-rules' "${rules-}" '--- apparmor' "${apparmor-}" >&2
	exit 1
fi
echo 'check-privacy: firewall active, incoming IPv4 and IPv6 dropped by the kernel; AppArmor on in the kernel; nothing listening on the network'
printf '%s\n' "$apparmor"
printf 'Sockets, %s' "$sockets"
