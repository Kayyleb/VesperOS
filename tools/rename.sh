#!/bin/sh
# Rename the project everywhere: ./tools/rename.sh NewName
#
# The current name is read from --iso-application in auto/config. Both its
# display form (as written there) and its lowercase id form are replaced, in
# the contents of tracked text files and in tracked file and directory names.
# Untracked files are left alone. Works with GNU and BSD (macOS) tools.
set -eu

valid() {
	case $1 in
	'' | [!A-Za-z]* | *[!A-Za-z0-9]*) return 1 ;;
	esac
}
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

[ $# -eq 1 ] || { echo "usage: $0 NewName" >&2; exit 1; }
new=$1
valid "$new" || { echo "name must be letters and digits, starting with a letter" >&2; exit 1; }

cd "$(dirname "$0")/.."
old=$(sed -n 's/.*--iso-application "\([^"]*\)".*/\1/p' auto/config)
valid "$old" || { echo "could not read the current name from auto/config" >&2; exit 1; }
[ "$old" != "$new" ] || { echo "already named $new"; exit 0; }

old_l=$(lower "$old")
new_l=$(lower "$new")
# Placeholders keep the two passes from rewriting each other's output,
# for example when the new name contains the old one.
subst="s/$old/@@RENAME_D@@/g; s/$old_l/@@RENAME_L@@/g; s/@@RENAME_D@@/$new/g; s/@@RENAME_L@@/$new_l/g"

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

# Contents. Writing back through cat keeps each file's permissions.
git grep -lI -e "$old" -e "$old_l" | while IFS= read -r f; do
	sed "$subst" "$f" >"$tmp"
	cat "$tmp" >"$f"
done

# Paths, including directories.
git ls-files | grep -E "$old|$old_l" | while IFS= read -r f; do
	to=$(printf '%s\n' "$f" | sed "$subst")
	mkdir -p "$(dirname "$to")"
	mv "$f" "$to"
	rmdir -p "$(dirname "$f")" 2>/dev/null || true
done

echo "Renamed $old to $new. Review with git status and git diff."
