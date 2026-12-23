#!/bin/sh
# build-deb.sh files|fetch|build|rebuild|copyright [OUTDIR]: vesper-search's Debian
# package, .deb and source package, in OUTDIR (default: .). `make deb` and its neighbours run
# it: files on this computer, the rest in the container of tools/deb-build.Dockerfile. Only
# fetch and copyright need the network.
#
#   files      list in OUTDIR/files.list what may go into the source package: what git
#              tracks (in an unpacked archive without .git: everything but hidden files and
#              target/). Stops on a file git doesn't know, so a private note is never packed
#   fetch      download the crates of Cargo.lock and write the source package's two .orig
#              archives: the program and the crates. With ORIG_DIR=folder, take both from
#              that published source package instead, if they hold the same
#   build      add src/vesper-search/debian, run dpkg-buildpackage, then lintian, whose
#              errors fail the build
#   rebuild    unpack the finished source package elsewhere, as `apt-get source` does,
#              build it again and compare the .debs byte for byte
#   copyright  download the crates and write debian/copyright from them
#
# Dates come from debian/changelog, never from the clock or the commit, and file modes are
# set here: the same source always gives the same files.
set -eu

die() {
	printf 'build-deb: %s\n' "$*" >&2
	exit 1
}

step=${1:-}
case $step in
files | fetch | build | rebuild | copyright) ;;
*) echo "usage: build-deb.sh files|fetch|build|rebuild|copyright [OUTDIR]" >&2; exit 2 ;;
esac
out=${2:-.}
root=$(cd "$(dirname "$0")/.." && pwd)
crate=$root/src/vesper-search
mkdir -p "$out"
out=$(cd "$out" && pwd)

# 0.2.0-1+deb13 is upstream version 0.2.0. Cargo writes a pre-release 0.2.0-rc1, Debian
# 0.2.0~rc1, which apt sorts before 0.2.0.
version=$(sed -n '1s/^vesper-search (\(.*\)) .*/\1/p' "$crate/debian/changelog")
upstream=${version%-*}
name=vesper-search_$upstream
cargo_version=$(sed -n 's/^version = "\(.*\)"$/\1/p' "$crate/Cargo.toml" | head -n 1)
[ -n "$version" ] && [ "$upstream" = "$(printf %s "$cargo_version" | sed 's/-/~/')" ] ||
	die "debian/changelog says '$version', Cargo.toml '$cargo_version'"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
umask 022

# copy_files FROM TO: the listed files below FROM (a path in the repository) into TO.
copy_files() {
	[ -s "$out/files.list" ] || die "no files.list; run build-deb.sh files first (make deb does)"
	while IFS= read -r file; do
		case $file in "$1"/*) ;; *) continue ;; esac
		to=$2/${file#"$1"/}
		mkdir -p "$(dirname "$to")"
		cp "$root/$file" "$to"
	done <"$out/files.list"
}

# pack FOLDER ARCHIVE: a tar of $work/FOLDER whose bytes depend on its contents only.
pack() {
	tar -C "$work" --format=gnu --sort=name --mtime="$orig_date" --owner=0 --group=0 \
		--numeric-owner --mode=u=rwX,go=rX -cf "$work/pack.tar" "$1"
	xz -T1 -6 <"$work/pack.tar" >"$out/$2"
	rm "$work/pack.tar"
}

# reuse FOLDER ARCHIVE: take ARCHIVE from ORIG_DIR. Its hash must be the one in the .dsc
# there, and it must hold what $work/FOLDER does: a repository never takes other bytes under
# a published name, and changed code needs a new version.
reuse() {
	want=$(sed -n "/^Checksums-Sha256:/,/^[^ ]*:\$/s/^ \([0-9a-f]\{64\}\) [0-9]* $2\$/\1/p" \
		"$ORIG_DIR/$name"-*.dsc | sort -u)
	got=$(sha256sum <"$ORIG_DIR/$2")
	[ "$want" = "${got%% *}" ] || die "$2 in $ORIG_DIR is not the one its .dsc names"
	mkdir -p "$work/published"
	tar -C "$work/published" -xf "$ORIG_DIR/$2"
	diff -r "$work/published/$1" "$work/$1" >&2 ||
		die "$2 was published with other contents; raise the version in Cargo.toml"
	cp "$ORIG_DIR/$2" "$out/$2"
}

# Always downloaded afresh, into a Cargo home of its own: Cargo checks a download against
# Cargo.lock, but would take an edited copy left from an earlier build as it is.
vendor_crates() {
	CARGO_HOME=$work/cargo-home cargo vendor --locked --versioned-dirs \
		--manifest-path "$crate/Cargo.toml" "$work/vendor" >/dev/null
	python3 "$root/tools/deb-copyright.py" "$work/vendor" >"$work/copyright"
}

case $step in
files)
	if [ -e "$root/.git" ]; then
		git -C "$root" -c core.quotePath=false ls-files --others --exclude-standard -- \
			src/vesper-search >"$work/strays"
		if [ -s "$work/strays" ]; then
			cat "$work/strays" >&2
			die "git doesn't track the files above; git add them, or move them away"
		fi
		git -C "$root" -c core.quotePath=false ls-files -- LICENSE src/vesper-search >"$work/list"
	else
		(cd "$root" && find LICENSE src/vesper-search \( -name '.*' -o -path src/vesper-search/target \) \
			-prune -o -type f -print) >"$work/list"
	fi
	cp "$work/list" "$out/files.list"
	;;
copyright)
	vendor_crates
	cp "$work/copyright" "$crate/debian/copyright"
	;;
fetch)
	copy_files src/vesper-search "$work/vesper-search-$upstream"
	rm -r "$work/vesper-search-$upstream/debian"
	cp "$root/LICENSE" "$work/vesper-search-$upstream/"
	vendor_crates
	cmp "$work/copyright" "$crate/debian/copyright" ||
		die "debian/copyright is out of date; run make deb-copyright"
	# The oldest entry of this upstream version: a new Debian revision must not change
	# the .orig archives.
	orig_date=$(awk -v want="($upstream-" '
		/^vesper-search / { ours = index($2, want) == 1 }
		/^ -- / && ours { sub(/^.*>  /, ""); date = $0 }
		END { print date }' "$crate/debian/changelog")
	[ -n "$orig_date" ] || die "no date for $upstream in debian/changelog"
	if [ -n "${ORIG_DIR:-}" ]; then how=reuse; else how=pack; fi
	$how "vesper-search-$upstream" "$name.orig.tar.xz"
	$how vendor "$name.orig-vendor.tar.xz"
	;;
build)
	cp "$out/$name.orig.tar.xz" "$out/$name.orig-vendor.tar.xz" "$work/"
	tree=$work/vesper-search-$upstream
	tar -C "$work" -xf "$work/$name.orig.tar.xz"
	tar -C "$tree" -xf "$work/$name.orig-vendor.tar.xz"
	copy_files src/vesper-search/debian "$tree/debian"
	# The checkout's modes depend on the person's umask.
	find "$tree/debian" -type d -exec chmod 755 {} +
	find "$tree/debian" -type f -exec chmod 644 {} +
	chmod 755 "$tree/debian/rules"
	(cd "$tree" && dpkg-buildpackage -us -uc)
	lintian --fail-on error --tag-display-limit 0 "$work"/*.changes
	for file in "$work"/vesper-search*; do
		[ -d "$file" ] || cp "$file" "$out/"
	done
	;;
rebuild)
	dpkg-source -x "$out/vesper-search_$version.dsc" "$work/again"
	(cd "$work/again" && dpkg-buildpackage -us -uc -b)
	for package in vesper-search vesper-search-dbgsym; do
		deb=${package}_${version}_$(dpkg --print-architecture).deb
		cmp "$out/$deb" "$work/$deb" || die "the source package gives another $deb"
		echo "build-deb: $deb rebuilt from its source package, byte for byte the same"
	done
	;;
esac
