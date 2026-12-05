#!/bin/sh
# Rename the project everywhere: ./tools/rename.sh MyNewName
# Replaces "YourOS" (display name), "youros" (id/file names) and "yourOS" (paths).
set -e
[ -n "$1" ] || { echo "usage: $0 NewName" >&2; exit 1; }
new="$1"
lower=$(printf '%s' "$new" | tr '[:upper:]' '[:lower:]')
cd "$(dirname "$0")/.."
grep -rlE 'YourOS|youros|yourOS' --exclude-dir=.git --exclude=rename.sh . | while read -r f; do
	sed -i "s/YourOS/$new/g; s/youros/$lower/g; s/yourOS/$new/g" "$f"
done
for f in $(find . -name '*youros*' -not -path './.git/*'); do
	mv "$f" "$(printf '%s' "$f" | sed "s/youros/$lower/g")"
done
echo "Renamed to $new. Review with git diff."
