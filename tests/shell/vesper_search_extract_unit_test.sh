#!/bin/sh
# vesper_search_extract_unit_test.sh
#
# The units of the helper that reads documents: what it may not reach and may not use, that they
# are in the package, and that neither the image nor the package starts them: only the daemon
# does, once search inside documents is on (src/vesper-search/tests/bus_content.rs). That the
# options do what they say is tried with systemd: src/vesper-search/tests/extract_unit.rs, which
# tests/units/extract_unit.sh runs.
#
# Author: Kayyleb
# Created: 2026-12-26
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

data=src/vesper-search/data
fail() {
    echo "FAIL: $*" >&2
    exit 1
}

# missing UNIT, lines on stdin: prints those that the unit doesn't have, once each and exactly.
missing() {
    while IFS= read -r line; do
        [ "$(grep -cxF -- "$line" "$1")" = 1 ] || echo "$line"
    done
}

# units KIND: checks the pair of units for one kind of helper: "extract" for our own readers,
# "extract-pdf" for PDFs. They differ in the helper's name and in what LimitCORE is.
units() {
    service=vesper-search-$1@.service
    socket=vesper-search-$1.socket
    cat >"$work/service" <<LINES
ExecStart=/usr/bin/vesper-search $1-worker
StandardInput=socket
StandardOutput=null
StandardError=null
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
PrivateNetwork=yes
PrivateUsers=yes
PrivatePIDs=yes
LogLevelMax=err
RestrictAddressFamilies=none
InaccessiblePaths=-/run/dbus -/run/user
InaccessiblePaths=-/media -/mnt -/srv
RestrictNamespaces=yes
NoNewPrivileges=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service @sandbox
SystemCallFilter=~@aio
SystemCallFilter=~kill tkill tgkill pidfd_send_signal rt_sigqueueinfo rt_tgsigqueueinfo
MemoryMax=768M
MemorySwapMax=0
TasksMax=4
LimitAS=1G
LimitCPU=60:61
LimitNOFILE=32
LimitFSIZE=0
LimitCORE=$2
RuntimeMaxSec=120
Slice=background.slice
Nice=19
IOSchedulingClass=best-effort
IOSchedulingPriority=7
CollectMode=inactive-or-failed
LINES
    cat >"$work/socket" <<LINES
ListenStream=%t/vesper-search/$1.socket
SocketMode=0600
DirectoryMode=0700
RemoveOnStop=yes
Accept=yes
MaxConnections=2
LINES

    for file in "$data/$service" "$data/$socket"; do
        unit=${file##*.}
        gone=$(missing "$file" <"$work/$unit")
        [ -z "$gone" ] || fail "$file needs, once: $gone"
        # The check itself: a unit without one of the lines, or with one twice, is caught.
        while IFS= read -r line; do
            grep -vxF -- "$line" "$file" >"$work/less"
            [ "$(missing "$work/less" <"$work/$unit")" = "$line" ] || fail "didn't miss $line"
            { cat "$file"; echo "$line"; } >"$work/twice"
            [ "$(missing "$work/twice" <"$work/$unit")" = "$line" ] || fail "took $line twice"
        done <"$work/$unit"
        grep -qxF "data/${file##*/} usr/lib/systemd/user" src/vesper-search/debian/install ||
            fail "${file##*/} isn't in the package"
    done
    # A later line of these would take back what an earlier one gave.
    for key in SystemCallFilter:3 InaccessiblePaths:2 ProtectHome:1 PrivateNetwork:1 PrivateUsers:1 PrivatePIDs:1 Slice:1 IOSchedulingClass:1 RestrictAddressFamilies:1 LimitCPU:1 MemoryMax:1 ExecStart:1; do
        [ "$(grep -c "^${key%:*}=" "$data/$service")" = "${key#*:}" ] || fail "${key%:*} is set more often"
    done
    # A share of nothing, on a busy computer: a harmless file would run out of time.
    ! grep -n '^CPUSchedulingPolicy=' "$data/$service" || fail 'the helper needs processor time of its own'
    echo "PASS: the helper $1 is locked in, limited and in the package"

    if grep -n '^\[Install\]' "$data/$service" "$data/$socket"; then
        fail 'search inside documents is off by default, but its units can be turned on'
    fi
    if grep -rn 'vesper-search-extract' config "$data/vesper-search.service" src/vesper-search/debian/rules; then
        fail 'search inside documents is off by default, but something starts its units'
    fi
    echo 'PASS: only the daemon starts the reading helper'

    if command -v systemd-analyze >/dev/null; then
        [ -d "$work/runtime" ] || mkdir -m 700 "$work/runtime"
        cp "$data/$socket" "$work/"
        sed 's|/usr/bin/vesper-search |/bin/true |' "$data/$service" >"$work/$service"
        XDG_RUNTIME_DIR="$work/runtime" systemd-analyze --user verify "$work/$socket" "$work/$service" >"$work/said" 2>&1 ||
            fail "systemd-analyze: $(cat "$work/said")"
        [ ! -s "$work/said" ] || fail "systemd-analyze: $(cat "$work/said")"
        echo "PASS: systemd-analyze --user verify, $1"
    else
        echo 'SKIP: systemd-analyze is not installed'
    fi
}

units extract 0
# Not 0: when dumps go to a program, as with systemd-coredump, the kernel takes 0 for "all" and 1 for "none".
units extract-pdf 1
