#!/bin/sh
# vesper-ai.sh FOLDER: install the AI package in FOLDER with only what it depends on, run its
# commands as an ordinary person with Debian's Python, and remove it again. No model is downloaded:
# a proxy that isn't there stands for a computer without a connection. As root in a throwaway
# trixie container; CI's deb job runs it.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-ai_*_all.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
apt-get update -qq
apt-get install -y -qq --no-install-recommends "$deb" </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }
[ -z "$(dpkg --verify vesper-ai)" ] || fail "files differ from the package's"
[ "$(dpkg-deb --ctrl-tarfile "$deb" | tar -t | sort | tr '\n' ' ')" = './ ./control ./md5sums ' ] ||
	fail 'conffiles or maintainer scripts'
bad=$(dpkg-query -L vesper-ai | grep -v -e '^/usr' -e '^/\.$' || :)$(dpkg-query -L vesper-ai | grep '^/usr/local' || :)
[ -z "$bad" ] || fail "unexpected files: $bad"

vesper-ai-tier --files-only | tail -n 1 | grep -Eqx 'recommended: (off|basic|standard|performance|plus)' || fail 'vesper-ai-tier recommends nothing'

# The models belong to a person.
code=0
vesper-ai-models list >"$work/said" 2>&1 || code=$?
[ "$code" = 1 ] && grep -q 'without sudo' "$work/said" || fail "as root: $code, $(cat "$work/said")"
useradd -m person
person() { runuser -u person -- env -u XDG_DATA_HOME HOME=/home/person https_proxy=http://127.0.0.1:9 vesper-ai-models "$@"; }
[ "$(person list | cut -d : -f 1 | tr '\n' ' ')" = 'basic standard performance plus ' ] || fail "the tiers: $(person list)"
! [ -e /home/person/.local ] || fail 'a look at the list leaves something behind'
code=0
person get basic >"$work/said" 2>&1 || code=$?
[ "$code" = 3 ] && grep -q 'there is no connection to the server' "$work/said" || fail "without a connection: $code, $(cat "$work/said")"
# That looks the same without certificates to check a server with, so they are looked for here.
[ "$(python3 -Ic 'import ssl; print(len(ssl.create_default_context().get_ca_certs()) > 50)')" = True ] || fail 'Python finds no certificates'
person remove || fail 'nothing to remove is no mistake'

sh "$(dirname "$0")/upgrade.sh" "$deb"

apt-get purge -y -qq vesper-ai </dev/null >/dev/null 2>&1
left=$(find /usr/bin /usr/share/vesper -iname '*vesper*' 2>/dev/null || :)
[ -z "$left" ] || fail "left behind after removal: $left"
rm -r "$work"
echo 'vesper-ai: ok'
