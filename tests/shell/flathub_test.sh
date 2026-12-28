#!/bin/sh
# flathub_test.sh
#
# The hook that adds Flathub to the image (0300-flathub), with stand-ins for flatpak and sleep:
# it tries again after a network problem, and stops the build when Flathub, its address or its
# signing key is missing.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
hook=$PWD/config/hooks/live/0300-flathub.hook.chroot
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

mkdir "$work/bin"
# Fails FAILS times, as without a network, then writes what flatpak 1.16 does. EDIT changes it.
cat >"$work/bin/flatpak" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$CASE/calls"
[ "$(wc -l <"$CASE/calls")" -gt "$FAILS" ] || {
	echo "error: Can't load uri: Could not resolve hostname" >&2
	exit 1
}
repo=$VESPER_ROOT/var/lib/flatpak/repo
mkdir -p "$repo"
cat >"$repo/config" <<'CONFIG'
[core]
repo_version=1
mode=bare-user-only

[remote "flathub"]
url=https://dl.flathub.org/repo/
xa.title=Flathub
gpg-verify=true
gpg-verify-summary=true

[remote "other"]
url=https://other.invalid/repo/
gpg-verify=true
CONFIG
echo key >"$repo/flathub.trustedkeys.gpg"
cd "$repo"
eval "$EDIT"
SH
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"$CASE/sleeps"\n' >"$work/bin/sleep"
chmod +x "$work/bin/flatpak" "$work/bin/sleep"

# run NAME FAILS [EDIT]: the hook in an empty image, with its exit code in $code.
run() {
	export CASE="$work/$1"
	mkdir "$CASE"
	: >"$CASE/sleeps"
	code=0
	FAILS=$2 EDIT=${3:-} VESPER_ROOT=$CASE/image PATH=$work/bin:$PATH sh "$hook" >"$CASE/out" 2>&1 || code=$?
}
calls() { wc -l <"$CASE/calls" | tr -d ' '; }
waits() { wc -l <"$CASE/sleeps" | tr -d ' '; }

run fine 0
[ "$code" = 0 ] || fail "with Flathub there: $code, $(cat "$CASE/out")"
[ "$(cat "$CASE/calls")" = 'remote-add --system --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo' ] ||
	fail "it ran: $(cat "$CASE/calls")"
[ "$(waits)" = 0 ] || fail 'it waited though nothing was wrong'

run hiccup 3
[ "$code" = 0 ] || fail "after three failures, then an answer: $code, $(cat "$CASE/out")"
[ "$(calls)/$(waits)" = 4/3 ] || fail "after three failures: $(calls) tries, $(waits) waits"

run offline 99
[ "$code" != 0 ] || fail 'the build goes on without Flathub'
[ "$(calls)/$(waits)" = 4/3 ] || fail "without a network: $(calls) tries, $(waits) waits"
grep -q "^0300-flathub: can't add Flathub" "$CASE/out" || fail "it doesn't say what is wrong: $(cat "$CASE/out")"
grep -q 'Could not resolve hostname' "$CASE/out" || fail "flatpak's own message is lost"

# It says it worked, but something is missing. The other remote's lines must not count.
n=0
while IFS='|' read -r edit message; do
	n=$((n + 1))
	run "wrong-$n" 0 "$edit"
	[ "$code" != 0 ] || fail "the build goes on after: $edit"
	grep -Fq "$message" "$CASE/out" || fail "after '$edit' it says: $(cat "$CASE/out")"
done <<'CASES'
rm config|can't read
sed '/flathub"/,/^$/{/^gpg-verify=true/d;}' config >c; mv c config|without gpg-verify=true
grep -v '^gpg-verify-summary' config >c; mv c config|without gpg-verify-summary=true
sed 's,//dl.flathub.org,//mirror.invalid,' config >c; mv c config|without url=https://dl.flathub.org/repo/
sed 's/"flathub"/"else"/' config >c; mv c config|without url=
rm flathub.trustedkeys.gpg|without its signing key
: >flathub.trustedkeys.gpg|without its signing key
CASES
[ "$n" = 7 ] || fail "$n of 7 cases ran"

echo 'PASS: the Flathub hook'
