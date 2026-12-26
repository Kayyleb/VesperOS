#!/bin/sh
# test-iso.sh
#
# Test ISOs from GitHub's builds, for the owner alone. The repository is public, so anyone
# with a GitHub account can download what a build uploads, and an ISO handed out needs its
# complete source beside it (docs/plans/sources.md). So ordinary builds upload no ISO, and one
# started by hand uploads it encrypted (age) to the public keys in .github/test-iso-keys.txt.
#
#   sh tools/build/test-iso.sh key             make the key pair: the private half stays on this
#                                        computer, the public half goes into that file
#   sh tools/build/test-iso.sh get [RUN]       download and decrypt the ISO of a build started by hand
#                                        (default: the newest that worked)
#   sh tools/build/test-iso.sh encrypt ISO     what the build runs: writes ISO.age
#   sh tools/build/test-iso.sh check-key       what the build runs first: can it encrypt to every key?
#
# Needs age (brew install age, apt install age) and, for get, gh. Losing the private key only
# means building the ISO again.
# Tests set VESPER_TEST_ISO_KEY (the private key's file) and VESPER_TEST_ISO_KEYS (the list).
#
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
set -eu

private=${VESPER_TEST_ISO_KEY:-${XDG_CONFIG_HOME:-$HOME/.config}/vesper/test-iso.key}
public=${VESPER_TEST_ISO_KEYS:-$(dirname "$0")/../../.github/test-iso-keys.txt}
workflow=build-iso.yml

die() {
	echo "test-iso: $*" >&2
	exit 1
}
need() {
	command -v "$1" >/dev/null 2>&1 || die "$1 is not installed (${2:-brew install $1, or apt install $1})"
}

have_key() {
	grep -q '^age1' "$public" 2>/dev/null ||
		die "no public key in $public, so no ISO can be uploaded. Run: sh tools/build/test-iso.sh key"
}

case ${1:-} in
key)
	need age-keygen 'brew install age, or apt install age'
	# A key that is there is kept: only its public half is added if the list lacks it.
	if [ ! -e "$private" ]; then
		mkdir -p "$(dirname "$private")"
		# Under its real name only once it is complete. age-keygen prints the public key.
		rm -f "$private.new"
		(umask 077 && age-keygen -o "$private.new" >/dev/null) || {
			rm -f "$private.new"
			die 'age-keygen failed'
		}
		mv "$private.new" "$private"
	fi
	line=$(age-keygen -y "$private") || die "cannot read the key in $private"
	grep -qxF "$line" "$public" 2>/dev/null || printf '%s\n' "$line" >>"$public"
	echo "The private key is in $private. Never share or commit it."
	echo "The public key is now in $public: commit that file."
	;;
check-key)
	need age
	have_key
	# age reads every key in the list, so one damaged line is found now, not after an hour.
	age --encrypt --recipients-file "$public" </dev/null >/dev/null ||
		die "age can't use the keys in $public (above)"
	;;
encrypt)
	iso=${2:?usage: test-iso.sh encrypt ISO}
	need age
	[ -f "$iso" ] || die "no such file: $iso"
	have_key
	rm -f "$iso.age"
	age --encrypt --recipients-file "$public" --output "$iso.age" "$iso" || {
		rm -f "$iso.age"
		die 'age failed'
	}
	;;
get)
	need age
	need gh
	[ -f "$private" ] || die "no private key at $private (made with: sh tools/build/test-iso.sh key)"
	run=${2:-$(gh run list --workflow "$workflow" --event workflow_dispatch --status success --limit 1 \
		--json databaseId --jq '.[0].databaseId // empty')}
	[ -n "$run" ] || die "no build started by hand yet. Start one: gh workflow run $workflow"
	# The decrypted ISO is for this user only, wherever this runs: age and mv keep to the umask.
	umask 077
	dir=$(mktemp -d ./test-iso.XXXXXX)
	trap 'rm -rf "$dir"' EXIT
	trap 'exit 1' HUP INT TERM
	gh run download "$run" --name vesper-iso-encrypted --dir "$dir" ||
		die "run $run has no encrypted ISO (they are kept for 3 days)"
	set -- "$dir"/*.iso.age
	[ $# -eq 1 ] && [ -f "$1" ] || die "expected one ISO in run $run"
	# Not vesper*.iso: make iso's lb clean removes those.
	iso=test-$run.iso
	# Under its real name only once it is complete: age checks every part as it decrypts.
	age --decrypt --identity "$private" --output "$dir/iso" "$1" ||
		die 'the ISO could not be decrypted: made for another key, or damaged'
	mv "$dir/iso" "$iso"
	echo "$iso"
	;;
*)
	sed -n 's/^#   //p' "$0" >&2
	exit 2
	;;
esac
