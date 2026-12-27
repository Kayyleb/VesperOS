#!/bin/sh
# time_test.sh
#
# The image sets its clock from the network: one time service is in the package lists, no second.
#
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later

set -eu

cd "$(dirname "$0")/../.."

awk '
    { sub(/#.*/, "") }
    {
        for (i = 1; i <= NF; i++) {
            if ($i == "systemd-timesyncd") count++
            if ($i ~ /^(chrony|ntpsec|ntp|openntpd)$/) {
                printf "FAIL: %s:%d lists conflicting NTP client %s\n", FILENAME, FNR, $i
                conflict = 1
            }
        }
    }
    END {
        if (count != 1)
            printf "FAIL: expected exactly one uncommented systemd-timesyncd entry, found %d\n", count
        if (count != 1 || conflict) exit 1
    }
' config/package-lists/*.list.chroot >&2

echo 'PASS: chroot package lists contain systemd-timesyncd exactly once and no conflicting NTP clients'
