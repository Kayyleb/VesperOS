#!/bin/sh
# Check the privacy defaults in a booted image, from the guest's boot report
# (/usr/lib/vesper/boot-profile, which the CI boot test saves as boot-shots/boot-profile.txt).
# Usage: check-privacy.sh REPORT
#
# Fails unless the report's first "== firewall" section (`ufw status verbose`, run as root
# in the guest) says the firewall is active and denies incoming connections, the kernel's
# rules ("== firewall-rules", IPv4 and IPv6) drop what ufw's chains don't accept, and its
# "== apparmor" section says the kernel has AppArmor on. The live session doesn't load
# AppArmor profiles (Debian skips them on a live system's overlay), so profiles are
# reported, not checked. Listening sockets are printed for the log.
set -eu

[ "$#" -eq 1 ] || { echo 'usage: check-privacy.sh REPORT' >&2; exit 2; }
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
else
	bad 'the report has no apparmor section'
fi

if [ -n "$failed" ]; then
	printf '%s\n' '--- firewall' "${firewall-}" '--- firewall-rules' "${rules-}" '--- apparmor' "${apparmor-}" >&2
	exit 1
fi
echo 'check-privacy: firewall active, incoming IPv4 and IPv6 dropped by the kernel; AppArmor on in the kernel'
printf '%s\n' "$apparmor"
if listening=$(section listening); then
	printf 'Listening sockets:\n%s\n' "$listening"
fi
