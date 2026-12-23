#!/bin/sh
# deb-version.sh BASE: fail if this commit changes one of Vesper's Debian packages
# (src/PACKAGE/debian) without giving it a new version. Compared with where the branch left
# BASE, so one new version is enough for a whole pull request. CI runs it with origin/main, and
# after a push to main with the commit main was at before.
#
# Changed code (what goes into the .orig archives) needs a new upstream version in
# debian/changelog, and for vesper-search in Cargo.toml and Cargo.lock too; a change only in
# debian/ a new revision there. tests/packages_test.sh checks that these agree and that
# versions only go up.
set -eu

[ $# = 1 ] || { echo "usage: deb-version.sh BASE" >&2; exit 2; }
cd "$(dirname "$0")/.."
base=$(git merge-base "$1" HEAD)
status=0

versions() { # COMMIT PACKAGE
	git show "$1:src/$2/debian/changelog" | sed -n "s/^$2 (\(.*\)) .*/\1/p"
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
	old=$(versions "$base" "$package")
	new=$(versions HEAD "$package" | head -n 1)
	if [ -n "$code" ] && printf '%s\n' "$old" | sed 's/-[^-]*$//' | grep -Fqx "${new%-*}"; then
		printf '%s\n' "$code" >&2
		echo "deb-version: the files above changed; $package $new needs a new version in debian/changelog" >&2
		case $package in
		vesper-search) echo 'deb-version: in Cargo.toml and Cargo.lock too' >&2 ;;
		vesper-icons-fluent) ;;
		*) echo "deb-version: this writes it: sh tools/new-version.sh $package \"What changed\"" >&2 ;;
		esac
		status=1
	elif [ -n "$packaging" ] && printf '%s\n' "$old" | grep -Fqx "$new"; then
		printf '%s\n' "$packaging" >&2
		echo "deb-version: the files above changed; $package $new needs a new revision in debian/changelog" >&2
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
