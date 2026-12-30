#!/bin/sh
# time_test.sh
#
# The image sets its clock from the network: it asks for one time service, and no second.
#
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later

set -eu

cd "$(dirname "$0")/../.."

packages=$(sh tools/build/image-packages.sh)
printf '%s\n' "$packages" | grep -qx systemd-timesyncd || { echo 'FAIL: systemd-timesyncd is not in the image' >&2; exit 1; }
if printf '%s\n' "$packages" | grep -xE 'chrony|ntpsec|ntp|openntpd' >&2; then
    echo 'FAIL: a second NTP client' >&2
    exit 1
fi

echo 'PASS: the image asks for systemd-timesyncd and no other NTP client'
