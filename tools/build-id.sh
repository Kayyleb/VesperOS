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
# Without a .git here (an unpacked archive) build_id is VERSION-unknown; a git that fails in
# a checkout stops the build. A direct `lb build` needs this script run first too.
#
# Limits: file modes, and what earlier `lb config` runs left in config/{binary,bootstrap,
# chroot,common,source}, don't count. Nor does what is inside the files the build fetches or
# makes (the vesper-search .deb, also one named by VESPER_DEB): those are known by name.
set -eu

cd "$(dirname "$0")/.."
dest=${1:-config/includes.chroot/usr/share/vesper/image.json}
# An ID from an earlier build must not outlive a failure below.
rm -f "$dest"
version=$(sed -n 's/^VERSION_ID="\(.*\)"$/\1/p' config/hooks/live/0200-branding.hook.chroot)
case $version in
'' | *[!0-9A-Za-z.~+]*) echo "build-id: no usable VERSION_ID in 0200-branding ('$version')" >&2; exit 1 ;;
esac

# Files that .gitignore names are left out of git's list, but in config/ they still go into
# the image, and in default-wallpapers/ tools/default-wallpapers.py takes them: .gitignore
# lets .jpg through, not .JPG, which the script takes too. All of them (standard input) except
# the ones the build itself puts there and the hidden files that script skips.
strays() {
	while IFS= read -r file; do
		case $file in
		'' | config/binary | config/bootstrap | config/chroot | config/common | config/source) ;;
		config/package-lists/live.list.chroot) ;;
		config/includes.chroot/usr/share/vesper/image.json) ;;
		config/includes.chroot/usr/src/vesper/fluent-icon-theme.tar.gz) ;;
		config/includes.chroot/usr/src/vesper/fluent-icon-theme.sha256) ;;
		default-wallpapers/.*) ;;
		# Made from default-wallpapers/, where a new or changed picture does count.
		config/includes.chroot/usr/src/vesper/wallpapers/*) ;;
		config/packages.chroot/vesper-search_*.deb) ;;
		config/hooks/normal/* | config/hooks/live/0010-* | config/hooks/live/0050-*)
			# lb config links to live-build's own hooks; a file is somebody's.
			[ -L "$file" ] || printf '!! %s\n' "$file"
			;;
		*) printf '!! %s\n' "$file" ;;
		esac
	done
}

# Only this folder's own checkout counts, not one it happens to lie in. Each git command has
# a line of its own, so that its failure (no git, another owner's folder, a damaged index)
# stops the build with git's own message instead of passing for a clean checkout.
if [ -e .git ]; then
	commit=$(git rev-parse --verify HEAD)
	date=$(TZ=UTC git log -1 --date=format-local:%Y%m%d --format=%cd)
	id=$version-$date-g$(printf '%s' "$commit" | cut -c1-12)
	# Files git doesn't know go into the image too, so they count. File modes don't: `make
	# iso` sets them.
	changes=$(git -c core.fileMode=false status --porcelain --untracked-files=normal)
	ignored=$(git ls-files --others --ignored --exclude-standard -- config default-wallpapers)
	extra=$(printf '%s\n' "$ignored" | strays)
	if [ -n "$changes$extra" ]; then
		id=$id-dirty
		printf '%s\n' 'build-id: this checkout differs from its commit:' "$changes" "$extra" | sed '/^$/d' >&2
	fi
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
