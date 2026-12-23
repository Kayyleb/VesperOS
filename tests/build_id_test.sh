#!/bin/sh
# tools/build-id.sh in small git repositories of its own, and tests/boot/check-build-id.sh on
# made-up boot reports. Writes only to a temporary directory.
set -eu
cd "$(dirname "$0")/.."
repo=$PWD
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
failures=0
fail() {
	echo "FAIL: $*" >&2
	failures=$((failures + 1))
}
# No settings, hooks or signing from this computer.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 HOME="$work"
export GIT_AUTHOR_NAME='Secret Person' GIT_AUTHOR_EMAIL=secret@example.invalid
export GIT_COMMITTER_NAME='Secret Person' GIT_COMMITTER_EMAIL=secret@example.invalid
# Late on the 14th in New York, the 15th in UTC.
export GIT_AUTHOR_DATE='2027-01-14T23:30:00-0500' GIT_COMMITTER_DATE='2027-01-14T23:30:00-0500'

image=config/includes.chroot/usr/share/vesper/image.json
checkout() { # NAME: a repository with the tool, the version and the .gitignore
	mkdir -p "$work/$1/tools" "$work/$1/config/hooks/live"
	cp tools/build-id.sh "$work/$1/tools/"
	cp config/hooks/live/0200-branding.hook.chroot "$work/$1/config/hooks/live/"
	cp .gitignore "$work/$1/"
}
get() { # DIRECTORY KEY
	python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$work/$1/$image" "$2"
}
make_id() { sh "$work/$1/tools/build-id.sh" >"$work/out" 2>&1 || fail "$1: $(cat "$work/out")"; }

checkout clean
git -C "$work/clean" init -q
git -C "$work/clean" add -A
git -C "$work/clean" commit -q -m one
commit=$(git -C "$work/clean" rev-parse HEAD)
version=$(sed -n 's/^VERSION_ID="\(.*\)"$/\1/p' config/hooks/live/0200-branding.hook.chroot)
want=$version-20270115-g$(printf '%s' "$commit" | cut -c1-12)
make_id clean
[ "$(get clean build_id)" = "$want" ] || fail "clean: $(get clean build_id), expected $want"
[ "$(get clean commit)" = "$commit" ] || fail 'clean: not the full commit'
[ "$(get clean version)" = "$version" ] && [ "$(get clean date)" = 20270115 ] || fail 'clean: version or date'
# Its own output must not make the next run dirty, nor must file modes.
chmod +x "$work/clean/config/hooks/live/0200-branding.hook.chroot"
make_id clean
[ "$(get clean build_id)" = "$want" ] || fail "second run: $(get clean build_id)"
# Nothing about the person, the computer or the folder.
if grep -qi -e secret -e "$(uname -n)" -e "$work" "$work/clean/$image"; then fail 'image.json says who or where'; fi

echo change >>"$work/clean/config/hooks/live/0200-branding.hook.chroot"
make_id clean
[ "$(get clean build_id)" = "$want-dirty" ] || fail "changed file: $(get clean build_id)"
git -C "$work/clean" checkout -q -- config
: >"$work/clean/config/new-file"
make_id clean
[ "$(get clean build_id)" = "$want-dirty" ] || fail "new file: $(get clean build_id)"

# An unpacked archive, also inside someone else's repository.
checkout clean/config/archive
make_id clean/config/archive
[ "$(get clean/config/archive build_id)" = "$version-unknown" ] || fail "archive: $(get clean/config/archive build_id)"

checkout noversion
sed 's/^VERSION_ID=.*/VERSION_ID="0 1"/' config/hooks/live/0200-branding.hook.chroot \
	>"$work/noversion/config/hooks/live/0200-branding.hook.chroot"
if sh "$work/noversion/tools/build-id.sh" >/dev/null 2>&1; then fail 'a version with a space must be refused'; fi
[ ! -e "$work/noversion/$image" ] || fail 'a refused version still wrote a file'

# make iso writes it before the container starts.
awk '/^iso:/ { on = 1; next } /^[^[:space:]#]/ { on = 0 }
	on && /^\tsh tools\/build-id\.sh$/ { id = 1 }
	on && /^\tdocker run / { exit !id }' Makefile || fail 'make iso must run tools/build-id.sh before docker'

# ---- the check on the booted image ----
report() { # OS-RELEASE-ID JSON-ID JSON-COMMIT
	printf '== marks\r\nBUILD_ID="elsewhere"\r\n== image\r\nBUILD_ID="%s"\r\n' "$1"
	printf '{"version": "0.1", "build_id": "%s", "commit": "%s", "date": "20270115"}\r\n== cmdline\r\n' "$2" "$3"
}
check() { sh "$repo/tests/boot/check-build-id.sh" "$work/report" "$commit" >"$work/out" 2>&1; }
other=0123456789abcdef0123456789abcdef01234567
report "$want" "$want" "$commit" >"$work/report"
check || fail "the check refuses a good image: $(cat "$work/out")"
refused() { ! check || fail "the check accepts $1"; }
report "$want-dirty" "$want-dirty" "$commit" >"$work/report"
refused 'a build with changes'
report "$version-20270115-g0123456789ab" "$version-20270115-g0123456789ab" "$other" >"$work/report"
refused 'another commit'
report "$want" "$want" "$other" >"$work/report"
refused 'an image.json for another commit'
report "$want" "$want-dirty" "$commit" >"$work/report"
refused 'an image.json that differs from os-release'
printf '== image\n== cmdline\n' >"$work/report"
refused 'an image without an identity'

[ "$failures" = 0 ] || exit 1
echo 'build_id_test: ok'
