#!/bin/sh
# image-packages.sh
#
# Every package the image asks for by name, one per line: the lists in config/package-lists and
# what Vesper's own packages (src/vesper-*/debian/control) depend on or recommend. Of "a | b"
# only the first, which apt takes. make check-packages tries to install them all, and tests look
# here whether something is in the image.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."

# Step by step, not in one pipe: a file that can't be read has to stop this.
listed=$(awk '{ sub(/#.*/, ""); for (i = 1; i <= NF; i++) print $i }' config/package-lists/*.list.chroot)
# A field goes on in the lines that begin with a space; those with a "#" are comments.
asked=$(awk '
	/^#/ { next }
	/^[^ \t]/ { inside = /^(Depends|Recommends):/; sub(/^[^:]*:/, "") }
	inside { print }
' src/vesper-*/debian/control)
[ -n "$listed" ] && [ -n "$asked" ] || { echo 'image-packages: a list is empty' >&2; exit 1; }
{
	printf '%s\n' "$listed"
	printf '%s\n' "$asked" | tr ',' '\n' | sed 's/[|(].*//; s/\${[^}]*}//g' | tr -d ' \t' | grep .
} | LC_ALL=C sort -u
