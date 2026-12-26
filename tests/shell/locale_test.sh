#!/bin/sh
# locale_test.sh
#
# 0110-locale: en_US.UTF-8 enabled in /etc/locale.gen and generated into the image, so
# live-config's `locale-gen --keep-existing` has nothing to compile at boot.
#
# Author: Kayyleb
# Created: 2026-12-19
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
hook=$PWD/config/hooks/live/0110-locale.hook.chroot
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

[ -x "$hook" ] || fail "$hook is not executable"

# Fake locale-gen compiles the enabled lines of the fake root's locale.gen; fake locale -a
# lists them the way glibc does (en_US.utf8).
mkdir "$work/bin"
cat >"$work/bin/locale-gen" <<'SH'
#!/bin/sh
[ "$*" = --keep-existing ] || { echo "locale-gen $*" >>"$VESPER_ROOT/unexpected"; exit 1; }
echo run >>"$VESPER_ROOT/runs"
grep -v '^#' "$VESPER_ROOT/etc/locale.gen" | awk 'NF { split($1, p, "."); print p[1] ".utf8" }' >"$VESPER_ROOT/archive"
SH
cat >"$work/bin/locale" <<'SH'
#!/bin/sh
[ "$*" = -a ] && cat "$VESPER_ROOT/archive" 2>/dev/null
SH
chmod +x "$work/bin/"*

run_hook() {
    PATH="$work/bin:$PATH" VESPER_ROOT=$1 sh "$hook"
}

# Debian's locale.gen: every locale commented out.
root=$work/debian
mkdir -p "$root/etc"
printf '# This file lists locales\n#\n# de_DE.UTF-8 UTF-8\n# en_GB.UTF-8 UTF-8\n# en_US ISO-8859-1\n# en_US.UTF-8 UTF-8\n' >"$root/etc/locale.gen"
run_hook "$root" >/dev/null || fail 'hook failed on Debian locale.gen'
[ "$(grep -v '^#' "$root/etc/locale.gen")" = 'en_US.UTF-8 UTF-8' ] ||
    fail "enabled lines are: $(grep -v '^#' "$root/etc/locale.gen")"
grep -Fxq '# en_US ISO-8859-1' "$root/etc/locale.gen" || fail 'changed another en_US line'
[ "$(cat "$root/archive")" = en_US.utf8 ] || fail 'en_US.UTF-8 not generated'
cp "$root/etc/locale.gen" "$work/once"
run_hook "$root" >/dev/null || fail 'second run failed'
cmp -s "$work/once" "$root/etc/locale.gen" || fail 'second run changed locale.gen'
[ ! -e "$root/locale.gen.vesper" ] && [ ! -e "$root/etc/locale.gen.vesper" ] || fail 'left a temporary file'
[ ! -e "$root/unexpected" ] || fail "unexpected calls: $(cat "$root/unexpected")"
echo 'PASS: enables only en_US.UTF-8, generates it, and a second run changes nothing'

# A locale.gen without the line gets it added, other enabled locales kept.
root=$work/missing
mkdir -p "$root/etc"
printf 'de_DE.UTF-8 UTF-8\n' >"$root/etc/locale.gen"
run_hook "$root" >/dev/null || fail 'hook failed without the line'
[ "$(grep -v '^#' "$root/etc/locale.gen")" = 'de_DE.UTF-8 UTF-8
en_US.UTF-8 UTF-8' ] || fail "missing line: enabled lines are $(grep -v '^#' "$root/etc/locale.gen")"
echo 'PASS: adds the line when locale.gen has none, keeping enabled locales'

# No locales package, or generation that does not produce it: fail the build.
root=$work/none
mkdir -p "$root/etc"
if run_hook "$root" 2>"$work/stderr"; then fail 'accepted a missing locale.gen'; fi
grep -Fq 'locale.gen missing' "$work/stderr" || fail 'no message for a missing locale.gen'
root=$work/broken
mkdir -p "$root/etc"
printf '# en_US.UTF-8 UTF-8\n' >"$root/etc/locale.gen"
cat >"$work/bin/locale" <<'SH'
#!/bin/sh
echo C.utf8
SH
if run_hook "$root" >/dev/null 2>"$work/stderr"; then fail 'accepted an archive without en_US.UTF-8'; fi
grep -Fq 'en_US.UTF-8 was not generated' "$work/stderr" || fail 'no message when generation fails'
echo 'PASS: fails the build without locale.gen or when the locale is not generated'
