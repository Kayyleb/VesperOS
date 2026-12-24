#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
makefile=$PWD/Makefile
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
    if ! grep -Fxq "sh tools/run-iso.sh \"$expected\"" "$work/run.out"; then
        printf 'FAIL: make run did not select %s\n' "$expected" >&2
        cat "$work/run.out" >&2
        exit 1
    fi
}

check_iso z-new.iso
echo 'PASS: make run defaults to the newest ISO'
check_iso a-old.iso ISO=a-old.iso
echo 'PASS: make run honors a command-line ISO override'

# make iso, with everything it runs replaced: which vesper-search package goes in.
packages=config/packages.chroot
mkdir -p "iso/$packages" iso/tools iso/bin 'iso/my debs'
for tool in fetch-fluent.sh default-wallpapers.py build-id.sh; do : >"iso/tools/$tool"; done
printf '#!/bin/sh\nls config/packages.chroot >>seen\n' >iso/bin/docker
chmod +x iso/bin/docker
make_iso() {
    : >iso/seen
    (cd iso && PATH="$work/iso/bin:$PATH" make -f "$makefile" iso VESPER_DEB="$1") >"$work/iso.out" 2>&1
}
holds() { # VESPER_DEB CONTENTS: this package, and no other, reaches the build
    if ! make_iso "$1" || [ "$(cat iso/seen)" != "${1##*/}" ] ||
        [ "$(cat "iso/$packages/${1##*/}")" != "$2" ]; then
        printf 'FAIL: make iso VESPER_DEB=%s built with: %s\n' "$1" "$(cat iso/seen)" >&2
        cat "$work/iso.out" >&2
        exit 1
    fi
}
echo old >"iso/$packages/vesper-search_0.1_amd64.deb"
echo trial >"iso/$packages/vesper-search_trial_amd64.deb"
holds "$packages/vesper-search_trial_amd64.deb" trial
holds "$work/iso/$packages/vesper-search_trial_amd64.deb" trial
echo 'PASS: make iso keeps a VESPER_DEB that is already among the packages'
echo new >'iso/my debs/vesper-search_0.2_amd64.deb'
holds 'my debs/vesper-search_0.2_amd64.deb' new
if make_iso missing.deb || [ -s iso/seen ] || [ ! -e "iso/$packages/vesper-search_0.2_amd64.deb" ]; then
    echo 'FAIL: make iso went on without VESPER_DEB, or a missing one took the old package with it' >&2
    exit 1
fi
echo 'PASS: make iso replaces the old package once it has the new one'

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
