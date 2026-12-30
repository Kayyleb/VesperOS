#!/bin/sh
# vesper-llama.sh FOLDER: install the llama.cpp package in FOLDER with only what it depends on (ggml comes
# from Debian's backports), see that its one program starts and what it can't do, and remove it. No
# model is loaded: there is none, and the smallest is 0.6 GB. As root in a throwaway trixie container;
# CI's deb job runs it.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-llama_*.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
echo 'deb http://deb.debian.org/debian trixie-backports main' >/etc/apt/sources.list.d/backports.list
apt-get update -qq

# Once Debian has it for this release, its package brings the security fixes, and ours goes.
theirs=$(apt-cache policy llama.cpp | awk '$1 == "Candidate:" { print $2 }')
[ -z "$theirs" ] || fail "Debian 13 has llama.cpp $theirs now: use that and drop src/vesper-llama (docs/plans/updates.md)"

apt-get install -y -qq --no-install-recommends "$deb" </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }
[ -z "$(dpkg --verify vesper-llama)" ] || fail "files differ from the package's"
[ "$(dpkg-deb --ctrl-tarfile "$deb" | tar -t | sort | tr '\n' ' ')" = './ ./control ./md5sums ' ] ||
	fail 'conffiles or maintainer scripts'
server=/usr/libexec/vesper-llama-server
files=$(dpkg-query -L vesper-llama | while IFS= read -r file; do [ -d "$file" ] || echo "$file"; done | grep -v '^/usr/share/doc/')
[ "$files" = "$server" ] || fail "other files than the server: $files"
ldd "$server" >"$work/libraries"
! grep 'not found' "$work/libraries" || fail 'libraries are missing'
! grep -i 'ssl\|curl' "$work/libraries" || fail 'it is built with HTTPS'

# It says its version, and finds ggml's part for this processor.
version=$(dpkg-deb -f "$deb" Version)
"$server" --version >"$work/said" 2>&1 || { cat "$work/said" >&2; fail "it doesn't start"; }
grep -q "^version: ${version%-*} " "$work/said" || fail "it says it is: $(cat "$work/said")"
"$server" --list-devices >"$work/said" 2>&1 || { cat "$work/said" >&2; fail 'it finds no ggml'; }
grep -q '^Available devices:' "$work/said" || fail "it lists: $(cat "$work/said")"
# The options that vesper-ai counts on.
"$server" --help >"$work/said" 2>&1 || fail '--help'
for option in --offline --alias --no-ui --no-slots --load-mode --cache-ram --reasoning --embeddings --pooling 'UNIX socket'; do
	grep -qe "$option" "$work/said" || fail "it has no $option any more"
done
# It can't start other programs, whatever it is told.
for option in --connect '--tools all'; do
	# shellcheck disable=SC2086 # two words
	timeout 60 "$server" --offline --model /nothing.gguf --host "$work/no.sock" $option >"$work/said" 2>&1 || :
	grep -q 'subprocess support disabled\|subprocess is not enabled' "$work/said" || fail "$option: $(cat "$work/said")"
done
# Without a model it ends.
code=0
timeout 60 "$server" --offline --model /nothing.gguf --host "$work/it.sock" >"$work/said" 2>&1 || code=$?
[ "$code" != 0 ] && [ "$code" != 124 ] || fail "without a model: $code, $(cat "$work/said")"

sh "$(dirname "$0")/upgrade.sh" "$deb"

apt-get purge -y -qq vesper-llama </dev/null >/dev/null 2>&1
[ ! -e "$server" ] || fail 'left behind after removal'
echo 'vesper-llama: ok'
