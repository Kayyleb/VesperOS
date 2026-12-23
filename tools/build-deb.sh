#!/bin/sh
# build-deb.sh fetch|build|rebuild|copyright [OUTDIR]: vesper-search's Debian package,
# .deb and source package, in OUTDIR (default: .). The Makefile's deb targets run it in the
# container of tools/deb-build.Dockerfile. Only fetch and copyright need the network.
#
#   fetch      vendor the crates of Cargo.lock into OUTDIR/vendor (checksums checked) and
#              write the source package's two .orig archives: the program and the crates
#   build      add src/vesper-search/debian, run dpkg-buildpackage, then lintian, whose
#              errors fail the build
#   rebuild    unpack the finished source package elsewhere, as `apt-get source` does,
#              build it again and compare the .deb byte for byte
#   copyright  vendor the crates and write debian/copyright from them
#
# Dates come from debian/changelog, never from the clock or the commit: the same source
# always gives the same files.
set -eu

step=${1:-}
case $step in
fetch | build | rebuild | copyright) ;;
*) echo "usage: build-deb.sh fetch|build|rebuild|copyright [OUTDIR]" >&2; exit 2 ;;
esac
out=${2:-.}
root=$(cd "$(dirname "$0")/.." && pwd)
crate=$root/src/vesper-search
mkdir -p "$out"
out=$(cd "$out" && pwd)

version=$(sed -n '1s/^vesper-search (\(.*\)) .*/\1/p' "$crate/debian/changelog")
upstream=${version%-*}
name=vesper-search_$upstream
cargo_version=$(sed -n 's/^version = "\(.*\)"$/\1/p' "$crate/Cargo.toml" | head -n 1)
[ -n "$version" ] && [ "$upstream" = "$cargo_version" ] || {
	echo "build-deb: debian/changelog says '$version', Cargo.toml '$cargo_version'" >&2
	exit 1
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
umask 022

# pack FOLDER ARCHIVE: a tar of $work/FOLDER whose bytes depend on its contents only.
pack() {
	tar -C "$work" --format=gnu --sort=name --mtime="$orig_date" --owner=0 --group=0 \
		--numeric-owner --mode=u=rwX,go=rX -cf "$work/pack.tar" "$1"
	xz -T1 -6 <"$work/pack.tar" >"$2"
	rm "$work/pack.tar"
}

vendor_crates() {
	# Vendored again whenever Cargo.lock changes (a copy of it marks what is there).
	vendor=$out/vendor
	if ! cmp -s "$crate/Cargo.lock" "$out/vendor.lock"; then
		rm -rf "$vendor" "$out/vendor.lock"
		cargo vendor --locked --versioned-dirs --manifest-path "$crate/Cargo.toml" "$vendor" >/dev/null
		cp "$crate/Cargo.lock" "$out/vendor.lock"
	fi
	python3 "$root/tools/deb-copyright.py" "$vendor" >"$work/copyright"
}

case $step in
copyright)
	vendor_crates
	cp "$work/copyright" "$crate/debian/copyright"
	;;
fetch)
	vendor_crates
	cmp "$work/copyright" "$crate/debian/copyright" || {
		echo "build-deb: debian/copyright is out of date; run make deb-copyright" >&2
		exit 1
	}
	# The oldest entry of this upstream version: a new Debian revision must not change
	# the .orig archives.
	orig_date=$(awk -v want="($upstream-" '
		/^vesper-search / { match_ = index($2, want) == 1 }
		/^ -- / && match_ { sub(/^.*>  /, ""); date = $0 }
		END { print date }' "$crate/debian/changelog")
	[ -n "$orig_date" ]

	mkdir "$work/vesper-search-$upstream"
	for f in "$crate"/* "$root/LICENSE"; do
		case ${f##*/} in debian | target) continue ;; esac
		cp -R "$f" "$work/vesper-search-$upstream/"
	done
	find "$work/vesper-search-$upstream" -name '.*' -delete
	cp -R "$vendor" "$work/vendor"
	pack "vesper-search-$upstream" "$out/$name.orig.tar.xz"
	pack vendor "$out/$name.orig-vendor.tar.xz"
	;;
build)
	cp "$out/$name.orig.tar.xz" "$out/$name.orig-vendor.tar.xz" "$work/"
	tree=$work/vesper-search-$upstream
	tar -C "$work" -xf "$work/$name.orig.tar.xz"
	tar -C "$tree" -xf "$work/$name.orig-vendor.tar.xz"
	cp -R "$crate/debian" "$tree/debian"
	(cd "$tree" && dpkg-buildpackage -us -uc)
	lintian --fail-on error --tag-display-limit 0 "$work"/*.changes
	find "$work" -maxdepth 1 -type f -exec cp {} "$out/" \;
	;;
rebuild)
	dpkg-source -x "$out/vesper-search_$version.dsc" "$work/again"
	(cd "$work/again" && dpkg-buildpackage -us -uc -b)
	deb=vesper-search_${version}_$(dpkg --print-architecture).deb
	cmp "$out/$deb" "$work/$deb" || {
		echo "build-deb: the source package gives another .deb" >&2
		exit 1
	}
	echo "build-deb: $deb rebuilt from its source package, byte for byte the same"
	;;
esac
