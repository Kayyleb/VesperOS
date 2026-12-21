#!/bin/sh
# Check the privacy defaults in a booted image, from the guest's boot report
# (/usr/lib/vesper/boot-profile, which the CI boot test saves as boot-shots/boot-profile.txt).
# Usage: check-privacy.sh REPORT
#
# Fails unless the report's first "== firewall" section (`ufw status verbose`, run as root
# in the guest) says the firewall is active and denies incoming connections, and its
# "== apparmor" section says the kernel has AppArmor on. The live session doesn't load
# AppArmor profiles (Debian skips them on a live system's overlay), so profiles are
# reported, not checked. Nothing may listen on a non-loopback address (the "== listening"
# section, `ss -Htuln`), apart from DHCP clients.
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
	# The image ships no rules that let connections in (KDE Connect's are added only when
	# its user allows them).
	if allowed=$(printf '%s\n' "$firewall" | grep -E ' ALLOW (IN|FWD)( |$)'); then
		bad "the firewall has rules that allow incoming connections:
$allowed"
	fi
else
	bad 'the report has no firewall section'
fi

if apparmor=$(section apparmor); then
	printf '%s\n' "$apparmor" | grep -qx 'lsm: Yes' || bad 'AppArmor is not enabled in the kernel'
else
	bad 'the report has no apparmor section'
fi

# Nothing may listen on a non-loopback address: the firewall would block it, but a
# default install shouldn't offer anything to the network at all (KDE Connect starts at
# login only once its user allows it). DHCP clients (UDP 68 and 546) are expected. `ss -Htuln`
# columns: netid, state, queues, local address:port, peer.
if listening=$(section listening); then
	exposed=$(printf '%s\n' "$listening" | awk '
		NF < 5 { next }
		{
			local = $5; port = local; sub(/.*:/, "", port); addr = substr(local, 1, length(local) - length(port) - 1)
			if (addr ~ /^127\./ || addr == "[::1]" || addr ~ /%lo$/) next
			if ($1 == "udp" && (port == "68" || port == "546")) next
			print
		}')
	[ -z "$exposed" ] || bad "listening on the network:
$exposed"
else
	bad 'the report has no listening section'
fi

if [ -n "$failed" ]; then
	printf '%s\n' '--- firewall' "${firewall-}" '--- apparmor' "${apparmor-}" >&2
	exit 1
fi
echo 'check-privacy: firewall active, denies incoming; AppArmor on in the kernel; nothing listening on the network'
printf '%s\n' "$apparmor"
printf 'Listening sockets:\n%s\n' "${listening:-(none)}"
