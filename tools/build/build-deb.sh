#!/bin/sh
# build-deb.sh STEP PACKAGE [OUTDIR]: a Vesper package, .deb and source package, in OUTDIR
# (default: .). A package is a folder of src/ with a debian/ folder in it. `make deb` and its
# neighbours run this: files on this computer, the rest in the container of
# tools/build/deb-build.Dockerfile. Only fetch and copyright need the network.
#
#   outside    print what goes into the .orig archive from outside src/PACKAGE
#   files      list in OUTDIR/PACKAGE.files what may go into the source package: what git
#              tracks (in an unpacked archive without .git: everything but hidden files and
#              target/). Stops on a file git doesn't know and on a symbolic link, so a private
#              file is never packed, and leaves out one that was deleted
#   fetch      write the source package's .orig archives: the package's files with what
#              makes them (design/tokens.json, the generators, default-wallpapers/).
#              vesper-search: also the crates of Cargo.lock, downloaded. vesper-icons-fluent and
#              calamares: upstream's own archive, as pinned in tools/build/fetch-*.sh. With
#              ORIG_DIR=folder, take them from that published source package instead, if they
#              hold the same
#   build      add src/PACKAGE/debian, run dpkg-buildpackage, then lintian, whose errors fail
#              the build. A file that config/includes.chroot has too also fails it: that
#              folder is copied over the installed packages
#   rebuild    unpack the finished source package elsewhere, as `apt-get source` does,
#              build it again and compare the .debs byte for byte
#   copyright  (vesper-search) download the crates and write debian/copyright from them
#
# Dates come from debian/changelog, never from the clock or the commit, and file modes are
# set here: the same source always gives the same files.
#
# Author: Kayyleb
# Created: 2026-12-10
# License: GPL-3.0-or-later
set -eu

die() {
	printf 'build-deb: %s\n' "$*" >&2
	exit 1
}

step=${1:-} package=${2:-}
case $step in
outside | files | fetch | build | rebuild | copyright) ;;
*) echo "usage: build-deb.sh outside|files|fetch|build|rebuild|copyright PACKAGE [OUTDIR]" >&2; exit 2 ;;
esac
root=$(cd "$(dirname "$0")/../.." && pwd)
source=$root/src/$package
[ -n "$package" ] && [ -f "$source/debian/changelog" ] || die "no package src/$package/debian"

pin='' # the script that fetches somebody else's archive
outside=''
case $package in
calamares) pin=fetch-calamares.sh ;;
vesper-branding)
	outside='LICENSE design/tokens.json tools/gen/logo.py tools/gen/tokens.py tools/gen/wallpaper.py'
	;;
vesper-icons-fluent) pin=fetch-fluent.sh ;;
vesper-launcher) outside='LICENSE design/tokens.json tools/gen/launcher.py tools/gen/tokens.py' ;;
vesper-startup-screen)
	outside='LICENSE design/tokens.json tools/gen/logo.py tools/gen/startupscreen.py tools/gen/tokens.py tools/gen/wallpaper.py'
	;;
vesper-theme)
	outside='LICENSE default-wallpapers design/tokens.json tools/default-wallpapers.py tools/gen/colorschemes.py
		tools/gen/lookandfeel.py tools/gen/plasmatheme.py tools/gen/tokens.py tools/gen/wallpaper.py'
	;;
vesper-welcome)
	outside='LICENSE design/tokens.json tools/gen/launcher.py tools/gen/logo.py tools/gen/tokens.py tools/gen/wallpaper.py'
	;;
*) outside=LICENSE ;;
esac
if [ "$step" = outside ]; then
	printf '%s\n' "$outside"
	exit
fi

out=${3:-.}
mkdir -p "$out"
out=$(cd "$out" && pwd)

# 0.2.0-1+deb13 is upstream version 0.2.0. Cargo writes a pre-release 0.2.0-rc1, Debian
# 0.2.0~rc1, which apt sorts before 0.2.0. Fluent's release 2026-07-27 is 2026.07.27.
version=$(sed -n "1s/^$package (\(.*\)) .*/\1/p" "$source/debian/changelog")
upstream=${version%-*}
name=${package}_$upstream
[ -n "$version" ] || die "no version in src/$package/debian/changelog"
case $package in
vesper-search)
	theirs=$(sed -n 's/^version = "\(.*\)"$/\1/p' "$source/Cargo.toml" | head -n 1)
	[ "$upstream" = "$(printf %s "$theirs" | sed 's/-/~/')" ] ||
		die "debian/changelog says '$version', Cargo.toml '$theirs'"
	;;
esac
if [ -n "$pin" ]; then
	theirs=$(sed -n 's/^TAG=//p' "$root/tools/build/$pin")
	[ "$upstream" = "$(printf %s "$theirs" | tr - .)" ] ||
		die "debian/changelog says '$version', tools/build/$pin '$theirs'"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
umask 022

# plain PATH: refuse a link, also one among the folders PATH is in, instead of following it:
# what it points to may be a private file of this computer's.
plain() {
	path=$1
	while :; do
		[ ! -L "$root/$path" ] ||
			die "$path is a symbolic link; put what it points to there (debian/links makes links in a package)"
		case $path in
		*/*) path=${path%/*} ;;
		*) break ;;
		esac
	done
}

# copy_files FROM TO: the listed files below FROM (a path in the repository) into TO. With .
# as FROM, all of them but debian/: what src/PACKAGE holds, and the rest at its usual path.
copy_files() {
	[ -s "$out/$package.files" ] || die "no $package.files; run build-deb.sh files first (make deb does)"
	while IFS= read -r file; do
		case $1:$file in
		".:src/$package/debian/"*) continue ;;
		".:src/$package/"*) to=$2/${file#"src/$package/"} ;;
		.:*) to=$2/$file ;;
		"$1:$1/"*) to=$2/${file#"$1"/} ;;
		*) continue ;;
		esac
		plain "$file"
		mkdir -p "$(dirname "$to")"
		cp "$root/$file" "$to"
	done <"$out/$package.files"
}

# pack FOLDER ARCHIVE: a tar of $work/FOLDER whose bytes depend on its contents only.
pack() {
	tar -C "$work" --format=gnu --sort=name --mtime="$orig_date" --owner=0 --group=0 \
		--numeric-owner --mode=u=rwX,go=rX -cf "$work/pack.tar" "$1"
	xz -T1 -6 <"$work/pack.tar" >"$out/$2"
	rm "$work/pack.tar"
}

# published ARCHIVE: ARCHIVE in ORIG_DIR must have the hash that the .dsc there names. A
# repository never takes other bytes under a published name.
published() {
	want=$(sed -n "/^Checksums-Sha256:/,/^[^ ]*:\$/s/^ \([0-9a-f]\{64\}\) [0-9]* $1\$/\1/p" \
		"$ORIG_DIR/$name"-*.dsc | sort -u)
	got=$(sha256sum <"$ORIG_DIR/$1")
	[ "$want" = "${got%% *}" ] || die "$1 in $ORIG_DIR is not the one its .dsc names"
}

# reuse FOLDER ARCHIVE: take ARCHIVE from ORIG_DIR. It must hold what $work/FOLDER does:
# changed code needs a new version.
reuse() {
	published "$2"
	mkdir -p "$work/published"
	tar -C "$work/published" -xf "$ORIG_DIR/$2"
	diff -r "$work/published/$1" "$work/$1" >&2 ||
		die "$2 was published with other contents; raise the version"
	cp "$ORIG_DIR/$2" "$out/$2"
}

# Always downloaded afresh, into a Cargo home of its own: Cargo checks a download against
# Cargo.lock, but would take an edited copy left from an earlier build as it is.
vendor_crates() {
	CARGO_HOME=$work/cargo-home cargo vendor --locked --versioned-dirs \
		--manifest-path "$source/Cargo.toml" "$work/vendor" >/dev/null
	python3 "$root/tools/build/deb-copyright.py" "$work/vendor" >"$work/copyright"
}

case $step in
files)
	# Links first, also those git ignores, for which it would leave files out without a word.
	for want in $outside "src/$package"; do
		plain "$want"
		[ -e "$root/$want" ] || die "$want is missing; $package is made from it"
	done
	# shellcheck disable=SC2086 # one word per path
	(cd "$root" && find $outside "src/$package" \( -name '.*' -o -path "src/$package/target" \) \
		-prune -o -type l -print) >"$work/links"
	while IFS= read -r file; do plain "$file"; done <"$work/links"
	# Bad pictures next: one with a place and time in it must be cleaned before git add.
	[ "$package" != vesper-theme ] || python3 "$root/tools/default-wallpapers.py" --check
	if [ -e "$root/.git" ]; then
		# shellcheck disable=SC2086 # one word per path
		git -C "$root" -c core.quotePath=false ls-files --others --exclude-standard -- \
			$outside "src/$package" >"$work/strays"
		if [ -s "$work/strays" ]; then
			{
				echo "These files are new, and git doesn't know them yet. If they belong in Vesper, run:"
				echo
				sed 's/.*/    git add "&"/' "$work/strays"
				echo
				echo 'and start again. If not, move them out of the project folder.'
			} >&2
			exit 1
		fi
		# shellcheck disable=SC2086
		git -C "$root" -c core.quotePath=false ls-files -- $outside "src/$package" >"$work/tracked"
		while IFS= read -r file; do
			if [ -e "$root/$file" ] || [ -L "$root/$file" ]; then
				printf '%s\n' "$file"
			else
				echo "build-deb: $file was deleted, so $package is built without it" >&2
			fi
		done <"$work/tracked" >"$work/list"
	else
		# shellcheck disable=SC2086
		(cd "$root" && find $outside "src/$package" \( -name '.*' -o -path "src/$package/target" \) \
			-prune -o -type f -print) >"$work/list"
	fi
	while IFS= read -r file; do plain "$file"; done <"$work/list"
	for want in $outside "src/$package/debian"; do
		awk -v want="$want" '$0 == want || index($0, want "/") == 1 { found = 1 } END { exit !found }' \
			"$work/list" || die "git tracks nothing of $want; $package is made from it"
	done
	cp "$work/list" "$out/$package.files"
	;;
copyright)
	[ "$package" = vesper-search ] || die "$package's debian/copyright is written by hand"
	vendor_crates
	cp "$work/copyright" "$source/debian/copyright"
	;;
fetch)
	if [ -n "$pin" ]; then
		archive=$name.orig.tar.gz
		if [ -n "${ORIG_DIR:-}" ]; then
			published "$archive"
			cp "$ORIG_DIR/$archive" "$out/$archive"
		fi
		# Downloads only what isn't there already, and checks it.
		sh "$root/tools/build/$pin" "$out/$archive"
		[ -z "${ORIG_DIR:-}" ] || cmp "$ORIG_DIR/$archive" "$out/$archive" ||
			die "$archive was published with other contents than tools/build/$pin pins"
		exit
	fi
	copy_files . "$work/$package-$upstream"
	# The oldest entry of this upstream version: a new Debian revision must not change
	# the .orig archives.
	orig_date=$(awk -v want="($upstream-" -v name="$package" '
		/^[^ ]/ { ours = $1 == name && index($2, want) == 1 }
		/^ -- / && ours { sub(/^.*>  /, ""); date = $0 }
		END { print date }' "$source/debian/changelog")
	[ -n "$orig_date" ] || die "no date for $upstream in debian/changelog"
	if [ -n "${ORIG_DIR:-}" ]; then how=reuse; else how=pack; fi
	if [ "$package" = vesper-search ]; then
		vendor_crates
		cmp "$work/copyright" "$source/debian/copyright" ||
			die "debian/copyright is out of date; run make deb-copyright"
		$how vendor "$name.orig-vendor.tar.xz"
	fi
	$how "$package-$upstream" "$name.orig.tar.xz"
	;;
build)
	tree=$work/$package-$upstream
	mkdir "$tree"
	for archive in "$out/$name".orig*.tar.*; do
		cp "$archive" "$work/"
		case $archive in
		*.orig-*) tar -C "$tree" -xf "$archive" ;;
		*) tar -C "$tree" --strip-components=1 -xf "$archive" ;;
		esac
	done
	copy_files "src/$package/debian" "$tree/debian"
	# The checkout's modes depend on the person's umask.
	find "$tree/debian" -type d -exec chmod 755 {} +
	find "$tree/debian" -type f -exec chmod 644 {} +
	chmod 755 "$tree/debian/rules"
	(cd "$tree" && dpkg-buildpackage -us -uc)
	lintian --fail-on error --tag-display-limit 0 "$work"/*.changes
	(cd "$root/config/includes.chroot" && find . ! -type d) >"$work/includes"
	for deb in "$work"/*.deb; do
		# Unpacked, so that a path through a link to a folder finds the file behind it, as the
		# copy into the image does.
		payload=$work/payload-${deb##*/}
		dpkg-deb -x "$deb" "$payload"
		absolute=$(find "$payload" -type l -lname '/*' | head -n 3)
		[ -z "$absolute" ] || die "links in packages must be relative: $absolute"
		while IFS= read -r file; do
			if [ -e "$payload/$file" ] || [ -L "$payload/$file" ]; then printf '%s\n' "$file"; fi
		done <"$work/includes" >"$work/both"
		if [ -s "$work/both" ]; then
			cat "$work/both" >&2
			die "config/includes.chroot would overwrite the files above of ${deb##*/}"
		fi
	done
	for file in "$work/$package"[_-]*; do
		[ -d "$file" ] || cp "$file" "$out/"
	done
	;;
rebuild)
	dpkg-source -x "$out/${package}_$version.dsc" "$work/again"
	(cd "$work/again" && dpkg-buildpackage -us -uc -b)
	# Every .deb the build handed over.
	sed -n '/^Checksums-Sha256:/,/^[^ ]/s/^ [0-9a-f]* [0-9]* \(.*\.deb\)$/\1/p' \
		"$out/${package}_${version}_$(dpkg --print-architecture).changes" >"$work/debs"
	[ -s "$work/debs" ] || die "no .deb in the .changes file"
	while IFS= read -r deb; do
		cmp "$out/$deb" "$work/$deb" || die "the source package gives another $deb"
		echo "build-deb: $deb rebuilt from its source package, byte for byte the same"
	done <"$work/debs"
	;;
esac
