#!/bin/sh
# build-id.sh: records which commit an image is built from, so a bug report or an ISO can be
# matched to its exact source (docs/plans/sources.md). `make iso` runs it on the build host,
# before the image build: the build container has no git.
#
#   sh tools/build-id.sh [destination]   (default: the includes.chroot path below)
#
# Writes one JSON object: version, build_id (VERSION-DATE-gCOMMIT, with -dirty for a checkout
# with changes), the full commit, and the commit's date in UTC. Nothing about the person or
# the computer building it. The 0200-branding hook copies build_id to os-release.
# Outside a git checkout build_id is VERSION-unknown.
set -eu

cd "$(dirname "$0")/.."
dest=${1:-config/includes.chroot/usr/share/vesper/image.json}
version=$(sed -n 's/^VERSION_ID="\(.*\)"$/\1/p' config/hooks/live/0200-branding.hook.chroot)
case $version in
'' | *[!0-9A-Za-z.~+]*) echo "build-id: no usable VERSION_ID in 0200-branding ('$version')" >&2; exit 1 ;;
esac

# Only this folder's own checkout counts, not one it happens to lie in.
if [ -e .git ] && commit=$(git rev-parse --verify HEAD 2>/dev/null); then
	date=$(TZ=UTC git log -1 --date=format-local:%Y%m%d --format=%cd)
	id=$version-$date-g$(printf '%s' "$commit" | cut -c1-12)
	# Files git doesn't know go into the image too, so they count. File modes don't: `make
	# iso` sets them. What .gitignore names (build output, this file) isn't listed.
	[ -z "$(git -c core.fileMode=false status --porcelain)" ] || id=$id-dirty
else
	commit=unknown
	date=unknown
	id=$version-unknown
fi

mkdir -p "$(dirname "$dest")"
printf '{"version": "%s", "build_id": "%s", "commit": "%s", "date": "%s"}\n' \
	"$version" "$id" "$commit" "$date" >"$dest.part"
mv "$dest.part" "$dest"
echo "build-id: $id"
