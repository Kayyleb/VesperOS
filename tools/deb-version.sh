#!/bin/sh
# deb-version.sh BASE: fail if this commit changes one of Vesper's Debian packages
# (src/PACKAGE/debian) without giving it a new version. Compared with where the branch left
# BASE, so one new version is enough for a whole pull request. CI runs it with origin/main, and
# after a push to main with the commit main was at before.
#
# Changed code (what goes into the .orig archives) needs a higher upstream version in
# debian/changelog, and for vesper-search in Cargo.toml and Cargo.lock too; a change only in
# debian/ a higher revision there. Higher in Debian's order (0.9 < 0.10, 1.0~rc1 < 1.0) than
# the newest one in BASE: apt installs nothing else over it. tests/packages_test.sh checks that
# the files agree.
set -eu

[ $# = 1 ] || { echo "usage: deb-version.sh BASE" >&2; exit 2; }
cd "$(dirname "$0")/.."
base=$(git merge-base "$1" HEAD)
status=0

version() { # COMMIT PACKAGE: the newest one
	git show "$1:src/$2/debian/changelog" | sed -n "1s/^$2 (\(.*\)) .*/\1/p"
}

# higher NEW OLD: is version NEW higher, as dpkg --compare-versions has it (Debian Policy
# 5.6.12)? Written out, because this also runs where there is no dpkg.
higher() {
	python3 -I - "$1" "$2" <<'PY'
import re
import sys


def key(part):
    """Text and numbers by turns; "~" sorts before the end, letters before other signs."""
    pairs = [([-1 if c == "~" else ord(c) + 256 * (not c.isalpha()) for c in text] + [0], int(number or 0))
             for text, number in re.findall(r"(\D*)(\d*)", part)]
    while pairs and pairs[-1] == ([0], 0):
        pairs.pop()
    return pairs + [([0], 0)]


def order(version):
    epoch, colon, rest = version.rpartition(":")
    upstream, dash, revision = rest.rpartition("-")
    return int(epoch or 0), key(upstream if dash else rest), key(revision if dash else "")


sys.exit(order(sys.argv[1]) <= order(sys.argv[2]))
PY
}

# Fluent's .orig archive isn't in git, only which one it is.
pin() { git show "$1:tools/fetch-fluent.sh" | grep -E '^(TAG|COMMIT|SHA256)='; }

check() {
	package=$1 dir=src/$1
	if ! git cat-file -e "$base:$dir/debian/changelog" 2>/dev/null; then
		echo "deb-version: $package is new"
		return
	fi
	outside=$(sh tools/build-deb.sh outside "$package")
	# shellcheck disable=SC2086 # one word per path
	code=$(git diff --name-only "$base" HEAD -- $outside "$dir" ":(exclude)$dir/debian")
	if [ "$package" = vesper-icons-fluent ] && [ "$(pin "$base")" != "$(pin HEAD)" ]; then
		code=tools/fetch-fluent.sh
	fi
	packaging=$(git diff --name-only "$base" HEAD -- "$dir/debian")
	old=$(version "$base" "$package")
	new=$(version HEAD "$package")
	if [ -z "$old" ] || [ -z "$new" ]; then
		echo "deb-version: no version in the first line of $dir/debian/changelog" >&2
		status=1
	elif [ -n "$code" ] && ! higher "${new%-*}" "${old%-*}"; then
		printf '%s\n' "$code" >&2
		echo "deb-version: the files above changed; $package $new needs a new version in debian/changelog, higher than $old" >&2
		case $package in
		vesper-search) echo 'deb-version: in Cargo.toml and Cargo.lock too' >&2 ;;
		vesper-icons-fluent) ;;
		*) echo "deb-version: this writes it: sh tools/new-version.sh $package \"What changed\"" >&2 ;;
		esac
		status=1
	elif [ -n "$packaging" ] && ! higher "$new" "$old"; then
		printf '%s\n' "$packaging" >&2
		echo "deb-version: the files above changed; $package $new needs a new revision in debian/changelog, higher than $old" >&2
		status=1
	else
		echo "deb-version: $package $new"
	fi
}

for changelog in src/*/debian/changelog; do
	package=${changelog#src/}
	check "${package%%/*}"
done
exit $status
