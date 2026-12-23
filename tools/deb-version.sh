#!/bin/sh
# deb-version.sh BASE: fail if this commit changes vesper-search's Debian package without
# giving it a new version. Compared with where the branch left BASE, so one new version is
# enough for a whole pull request. CI runs it with origin/main.
#
# Changed code (what goes into the .orig archives) needs a new upstream version in
# Cargo.toml, Cargo.lock and debian/changelog; a change only in debian/ a new revision there.
# tests/search_package_test.sh checks that these agree and that versions only go up.
set -eu

[ $# = 1 ] || { echo "usage: deb-version.sh BASE" >&2; exit 2; }
cd "$(dirname "$0")/.."
dir=src/vesper-search
base=$(git merge-base "$1" HEAD)

versions() {
	git show "$1:$dir/debian/changelog" | sed -n 's/^vesper-search (\(.*\)) .*/\1/p'
}

if ! git cat-file -e "$base:$dir/debian/changelog" 2>/dev/null; then
	echo "deb-version: $1 has no vesper-search package yet"
	exit 0
fi
code=$(git diff --name-only "$base" HEAD -- LICENSE "$dir" ":(exclude)$dir/debian")
packaging=$(git diff --name-only "$base" HEAD -- "$dir/debian")
old=$(versions "$base")
new=$(versions HEAD | head -n 1)
if [ -n "$code" ] && printf '%s\n' "$old" | sed 's/-[^-]*$//' | grep -Fqx "${new%-*}"; then
	printf '%s\n' "$code" >&2
	echo "deb-version: the files above changed; $new needs a new version in Cargo.toml, Cargo.lock and debian/changelog" >&2
	exit 1
fi
if [ -n "$packaging" ] && printf '%s\n' "$old" | grep -Fqx "$new"; then
	printf '%s\n' "$packaging" >&2
	echo "deb-version: the files above changed; $new needs a new revision in debian/changelog" >&2
	exit 1
fi
echo "deb-version: $new"
