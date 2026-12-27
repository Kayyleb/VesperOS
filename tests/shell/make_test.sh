#!/bin/sh
# make_test.sh
#
# The Makefile: every file it and CI name is there, and `make run` starts the newest ISO.
#
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later

set -eu

cd "$(dirname "$0")/../.."
makefile=$PWD/Makefile

# Every script and folder of tests/ and tools/ that the Makefile, CI and tools/build name is there:
# some run only in a build started by hand, or an hour into one. (deb-copyright.py also names
# vesper-search's own tests.)
cat Makefile .github/workflows/*.yml tools/build/*.sh tools/build/*.py tools/build/sourcebundle/*.py |
    grep -oE '(^|[^A-Za-z0-9_/.-])(tests|tools)/[A-Za-z0-9_/.*-]+' | sed -e 's/^[^t]//' -e 's/\.$//' | sort -u |
    {
        count=0
        while IFS= read -r path; do
            count=$((count + 1))
            # shellcheck disable=SC2086 # * stands for any file
            ls -d $path >/dev/null 2>&1 || ls -d src/vesper-search/$path >/dev/null 2>&1 || { echo "FAIL: something names $path, which isn't there" >&2; exit 1; }
        done
        [ "$count" -ge 30 ] || { echo "FAIL: found only $count paths" >&2; exit 1; }
        echo "PASS: all $count paths to tests and tools exist"
    }
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
unset ISO MAKEFLAGS MFLAGS GNUMAKEFLAGS

cd "$work"
# Put the older file first alphabetically so wildcard order cannot pass.
touch -t 200001010000 a-old.iso
touch -t 200001020000 z-new.iso

check_iso() {
    expected=$1
    shift
    make -n -f "$makefile" run "$@" >"$work/run.out"
    if ! grep -Fxq "sh tools/vm/run-iso.sh \"$expected\"" "$work/run.out"; then
        printf 'FAIL: make run did not select %s\n' "$expected" >&2
        cat "$work/run.out" >&2
        exit 1
    fi
}

check_iso z-new.iso
echo 'PASS: make run defaults to the newest ISO'
check_iso a-old.iso ISO=a-old.iso
echo 'PASS: make run honors a command-line ISO override'

mkdir empty
cd empty
if make -f "$makefile" run >"$work/run.out" 2>"$work/run.err"; then
    echo 'FAIL: make run succeeded without an ISO' >&2
    exit 1
fi
if ! grep -Fq 'no .iso here' "$work/run.err"; then
    echo 'FAIL: make run did not report a missing ISO' >&2
    cat "$work/run.err" >&2
    exit 1
fi
echo 'PASS: make run fails with a diagnostic when there is no ISO'
