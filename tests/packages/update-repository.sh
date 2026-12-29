#!/bin/sh
# update-repository.sh FOLDER: Vesper's update repository (tools/repo/repository.py) made from the
# packages and sources in FOLDER, signed with a key made for this, served on this computer and
# read by the real apt: what it accepts, what it refuses, and what it finds while an upload is cut
# off. As root in a throwaway trixie container; CI runs it on every build's packages.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
cd "$(dirname "$0")/../.."
fail() { echo "FAIL: update-repository: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8
work=$(mktemp -d)
chmod 755 "$work"
server=
trap 'rm -rf "$work"; rm -f /etc/apt/sources.list.d/test-repository.sources; [ -z "$server" ] || kill "$server"' EXIT
apt-get update -qq
apt-get install -y -qq --no-install-recommends python3 gpg gpg-agent dpkg-dev >"$work/log" 2>&1 || { cat "$work/log"; fail 'the tools'; }
repo() { python3 -IB tools/repo/repository.py "$@" >"$work/said" 2>&1 || { cat "$work/said" >&2; fail "repository.py $*"; }; }

# ---- keys: a main key that only makes the signing key, as the real one ----
export GNUPGHOME="$work/keys"
mkdir -m 700 "$GNUPGHOME"
new_key() { # NAME: prints the signing key
	gpg --batch --quiet --passphrase '' --quick-generate-key "$1 <$1@example.invalid>" ed25519 cert never
	main=$(gpg --batch --with-colons --list-keys "$1" | awk -F: '$1 == "fpr" { print $10; exit }')
	gpg --batch --quiet --passphrase '' --quick-add-key "$main" ed25519 sign 1y
	gpg --batch --with-colons --list-keys "$1" | awk -F: '$1 == "fpr" { key = $10 } END { print key }'
}
key=$(new_key good)
other=$(new_key other)
gpg --batch --export good >"$work/good.gpg"

# ---- a first release ----
# The repository is for amd64; on another kind of computer this tests the packages for all.
mkdir "$work/dist"
for file in "$dir"/vesper-*; do
	case $file in *_all.deb | *_amd64.deb | *.dsc | *.tar.*) cp "$file" "$work/dist/" ;; esac
done
repo add "$work/repo" trixie-testing "$work/dist"
repo release "$work/repo"
repo sign "$work/repo" "$key!"
repo publish "$work/repo" "$work/www"
python3 -I -m http.server --bind 127.0.0.1 --directory "$work/www" 8207 >"$work/requests" 2>&1 &
server=$!
[ "$(dpkg --print-architecture)" = amd64 ] || dpkg --add-architecture amd64
cat >/etc/apt/sources.list.d/test-repository.sources <<END
Types: deb deb-src
URIs: http://127.0.0.1:8207
Suites: trixie-testing
Components: main
Architectures: amd64
Signed-By: $work/good.gpg
END
# update: read this source alone, from the beginning. A warning is a failure.
update() {
	rm -rf /var/lib/apt/lists/127.0.0.1*
	apt-get update -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/test-repository.sources -o Dir::Etc::sourceparts=- \
		-o APT::Get::List-Cleanup=0 -o Acquire::Retries=0 --error-on=any >"$work/log" 2>&1
}
offered() { apt-cache madison "$1" | awk -F'|' '/127\.0\.0\.1.*Packages/ { gsub(/ /, "", $2); print $2; exit }'; }
n=0
until update; do
	n=$((n + 1))
	[ "$n" -lt 10 ] || { cat "$work/log" >&2; fail 'apt does not accept it'; }
	sleep 1
done
grep -q 'by-hash/SHA256' "$work/requests" || fail 'apt does not ask for the lists by their checksums'

mkdir "$work/got"
chmod 777 "$work/got"
for deb in "$work"/dist/*.deb; do
	case $deb in *-dbgsym_*) continue ;; esac
	name=$(dpkg-deb -f "$deb" Package)
	[ "$(offered "$name")" = "$(dpkg-deb -f "$deb" Version)" ] || fail "apt offers $name '$(offered "$name")'"
	(cd "$work/got" && apt-get download -qq "$name" && apt-get source -qq --download-only "$name") >"$work/log" 2>&1 ||
		{ cat "$work/log" >&2; fail "apt cannot fetch $name and its source"; }
	# The name of a downloaded file has "+" and "~" as they are, an epoch there is none.
	cmp "$deb" "$work/got/${deb##*/}" || fail "$name is another file"
	dpkg-deb -f "$deb" Description >"$work/a"
	apt-cache show "$name=$(dpkg-deb -f "$deb" Version)" | sed -n '/^Description:/,/^[^ D]/{s/^Description: //;/^[A-Z][^ ]*:/d;/^$/d;p;}' >"$work/b"
	cmp "$work/a" "$work/b" || fail "$name: its description is another one"
done
for dsc in "$work"/dist/*.dsc; do cmp "$dsc" "$work/got/${dsc##*/}" || fail "${dsc##*/} is another file"; done
echo "update-repository: apt reads and fetches $(ls "$work"/got/*.deb | wc -l) packages and their sources"

# ---- the next release, cut off before the signed list ----
sample=$(ls "$work"/dist/vesper-theme_*_all.deb)
old=$(dpkg-deb -f "$sample" Version)
mkdir "$work/next"
dpkg-deb -R "$sample" "$work/open"
sed -i 's/^Version: .*/Version: 99-1/' "$work/open/DEBIAN/control"
dpkg-deb -b --root-owner-group "$work/open" "$work/next/vesper-theme_99-1_all.deb" >/dev/null
echo code >"$work/next/vesper-theme_99.tar"
size=$(wc -c <"$work/next/vesper-theme_99.tar") sum=$(sha256sum "$work/next/vesper-theme_99.tar" | cut -d' ' -f1)
printf 'Format: 1.0\nSource: vesper-theme\nBinary: vesper-theme\nArchitecture: all\nVersion: 99-1\nMaintainer: T <t@example.invalid>\nChecksums-Sha256:\n %s %s vesper-theme_99.tar\nFiles:\n 0 0 x\n' \
	"$sum" "$size" >"$work/next/vesper-theme_99-1.dsc"
mkdir "$work/second"
cp -R "$work/www/dists" "$work/second/"
repo add "$work/second" trixie-testing "$work/next"
repo release "$work/second"
repo sign "$work/second" "$key!"
cp "$work/www/dists/trixie-testing/InRelease" "$work/before"
repo publish "$work/second" "$work/www"
mv "$work/www/dists/trixie-testing/InRelease" "$work/after"
cp "$work/before" "$work/www/dists/trixie-testing/InRelease"
update || { cat "$work/log" >&2; fail 'a cut-off upload breaks the update'; }
[ "$(offered vesper-theme)" = "$old" ] || fail "cut off, apt offers $(offered vesper-theme)"
cp "$work/after" "$work/www/dists/trixie-testing/InRelease"
update || { cat "$work/log" >&2; fail 'the next release'; }
[ "$(offered vesper-theme)" = 99-1 ] || fail "after the next release, apt offers $(offered vesper-theme)"
echo 'update-repository: a cut-off upload changes nothing, and the rest of it brings the new version'

# ---- what apt must refuse ----
# refused WORDS DAYS-AGO KEY
refused() {
	rm -rf "$work/bad"
	mkdir "$work/bad"
	cp -R "$work/www/dists" "$work/bad/"
	repo release "$work/bad" --now "$(date -u -d "$2 days ago" +%Y-%m-%dT%H:%M:%S)"
	repo sign "$work/bad" "$3!"
	cp "$work/bad/dists/trixie-testing/InRelease" "$work/www/dists/trixie-testing/InRelease"
	if update; then fail "apt accepts it: $1"; fi
	grep -qi "$1" "$work/log" || { cat "$work/log" >&2; fail "apt refuses it for another reason than: $1"; }
}
refused 'expired' 22 "$key"
refused 'not signed\|NO_PUBKEY\|missing key\|Missing key' 0 "$other"
cp "$work/after" "$work/www/dists/trixie-testing/InRelease"
echo '# more' >>"$work/www/dists/trixie-testing/main/binary-amd64/Packages"
for list in "$work"/www/dists/trixie-testing/main/binary-amd64/by-hash/SHA256/*; do echo '# more' >>"$list"; done
if update; then fail 'apt accepts a changed list'; fi
echo 'update-repository: ok'
