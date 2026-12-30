#!/bin/sh
# search_version_test.sh
#
# tools/build/deb-version.sh, in a throwaway repository: changed code needs a new version, changed
# packaging a new revision, one is enough for a branch, and what others did on main since
# doesn't count.
#
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    cat "$work/log" >&2
    exit 1
}

# Nothing of the person's git settings, nor of a hook's environment.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
repo=$work/repo
crate=$repo/src/vesper-search
mkdir -p "$repo/tools/build" "$crate/src"
cp tools/build/deb-version.sh tools/build/build-deb.sh "$repo/tools/build/"
echo license >"$repo/LICENSE"
echo one >"$crate/src/main.rs"
g() { git -C "$repo" "$@"; }
commit() {
    g add -A
    g commit -qm "$1"
}
version() {
    { printf 'vesper-search (%s) trixie; urgency=medium\n\n  * x\n\n -- V <v@example.invalid>  date\n\n' "$1"
      cat "$crate/debian/changelog" 2>/dev/null || :; } >"$work/new"
    mkdir -p "$crate/debian" && cp "$work/new" "$crate/debian/changelog"
}
passes() { sh "$repo/tools/build/deb-version.sh" main >"$work/log" 2>&1 || fail "refused $1"; }
refuses() {
    if sh "$repo/tools/build/deb-version.sh" main >"$work/log" 2>&1; then fail "accepted $1"; fi
    grep -Fq "$2" "$work/log" || fail "wrong message for $1"
}
branch() { g checkout -q -B "$1" main; }

g init -q -b main
commit start
branch first && version 0.1.0-1+deb13 && commit package
passes "the first package"
g checkout -q main && g merge -q first
passes "main itself"

branch other && echo doc >"$repo/README" && commit other
passes "a change elsewhere"
branch code && echo two >"$crate/src/main.rs" && commit code
refuses "changed code under the same version" "needs a new version"
grep -Fq src/main.rs "$work/log" || fail "doesn't name the file"
version 0.1.0-2+deb13 && commit revision
refuses "changed code with only a new revision" "needs a new version"
version 0.1.1-1+deb13 && commit upstream
passes "changed code with a new version"
echo three >"$crate/src/main.rs" && commit more
passes "a second change in the same branch"

branch packaging && echo x >"$crate/debian/rules" && commit rules
refuses "changed packaging under the same version" "needs a new revision"
version 0.1.0-2+deb13 && commit revision
passes "changed packaging with a new revision"
branch license && echo more >>"$repo/LICENSE" && commit license
refuses "a changed LICENSE, which is in the .orig" "needs a new version"

# Not only new, but higher than main's newest, in Debian's order; also when the entry for main's
# version was rewritten instead of a new one added.
g checkout -q main
version 0.3.0-2+deb13 && commit "a later version"
rewrite() {
    printf 'vesper-search (%s) trixie; urgency=medium\n\n  * x\n\n -- V <v@example.invalid>  date\n\n' "$1" >"$work/new"
    git -C "$repo" show main:src/vesper-search/debian/changelog | sed 1,6d >>"$work/new"
    cp "$work/new" "$crate/debian/changelog"
}
for how in version rewrite; do
    for lower in 0.2.0-1+deb13 0.3.0~rc1-9+deb13 0.3.0-1+deb13; do
        branch lower && $how $lower && commit lower
        refuses "$how: $lower after 0.3.0-2+deb13" "$lower needs a new revision in debian/changelog, higher than 0.3.0-2+deb13"
        echo four >"$crate/src/main.rs" && commit code
        refuses "$how: changed code, and $lower after 0.3.0-2+deb13" "$lower needs a new version"
    done
    branch higher && $how 0.3.0-10+deb13 && commit higher
    passes "$how: revision 10 after 2"
    echo four >"$crate/src/main.rs" && $how 0.10.0~rc1-1+deb13 && commit higher
    passes "$how: changed code, and 0.10.0~rc1 after 0.3.0"
done
branch broken && echo nonsense >"$crate/debian/changelog" && commit broken
refuses "a changelog without a version" "no version in the first line"
g checkout -q main && g reset -q --hard HEAD~1

# The order itself, and as dpkg has it where there is one.
sed -n '/^higher() {/,/^}/p' tools/build/deb-version.sh >"$work/higher.sh"
# shellcheck source=/dev/null
. "$work/higher.sh"
while read -r low high; do
    higher "$high" "$low" || fail "$high must be higher than $low"
    if higher "$low" "$high"; then fail "$low must not be higher than $high"; fi
    if higher "$low" "$low"; then fail "$low must not be higher than itself"; fi
    if command -v dpkg >/dev/null 2>&1; then
        dpkg --compare-versions "$high" gt "$low" || fail "dpkg disagrees about $low and $high"
    fi
done <<'ORDER'
0.1.0 0.1.0-1+deb13
0.1.0-1+deb13 0.1.0-2+deb13
0.1.0-9+deb13 0.1.0-10+deb13
0.1.0-1+deb13 0.1.0-1+deb14
0.1.0-9+deb13 0.1.1-1+deb13
0.9.0-1+deb13 0.10.0-1+deb13
1.0~rc1-1+deb13 1.0~rc2-1+deb13
1.0~rc9-1+deb13 1.0-1+deb13
1.0~~ 1.0~
1.0-1~ 1.0-1
1.0-0~ 1.0-0
1.0-0~ 1.0
1.0 1.0-0a
0~ 0
0.1.0-1+deb13~1 0.1.0-1+deb13
1.0 1.0a
1.0a 1.0+b
2026.07.27-1+deb13 2026.09.01-1+deb13
9.9 1:0.1
ORDER
if higher 1.0-0 1.0 || higher 1.0 1.0-0 || higher 1.00 1.0; then fail "equal versions, written in other ways"; fi

# main moves on; a branch without changes of its own still passes.
g checkout -q main && g merge -q code
# On main itself CI names the commit main was at before the push.
before=$(g rev-parse HEAD)
echo direct >"$crate/src/main.rs" && commit direct
passes "main compared with itself, which can't see it"
if sh "$repo/tools/build/deb-version.sh" "$before" >"$work/log" 2>&1; then fail "accepted a commit made on main without a new version"; fi
g reset -q --hard "$before"
g checkout -q other
passes "a branch from before main's new version"

# A second package, whose code is an archive that is only named in tools/build/fetch-fluent.sh. Each
# package answers for itself, and one that is fine doesn't hide one that isn't.
icons=$repo/src/vesper-icons-fluent/debian
entry() { printf 'vesper-icons-fluent (%s) trixie; urgency=medium\n\n -- V <v@example.invalid>  date\n\n' "$1"; }
pin() { printf '# %s\nTAG=2026-07-27\nCOMMIT=abc\nSHA256=%s\n' "$1" "$2" >"$repo/tools/build/fetch-fluent.sh"; }
branch icons && mkdir -p "$icons" && entry 2026.07.27-1+deb13 >"$icons/changelog" && pin comment 123 && commit icons
passes "a new second package"
g checkout -q main && g merge -q icons
branch comment && pin "other comment" 123 && commit comment
passes "a new comment in fetch-fluent.sh"
branch pin && pin comment 456 && commit pin
refuses "another archive under the same version" "vesper-icons-fluent 2026.07.27-1+deb13 needs a new version"
{ entry 2026.07.27-2+deb13; entry 2026.07.27-1+deb13; } >"$icons/changelog" && commit revision
refuses "another archive with only a new revision" "needs a new version"
{ entry 2026.09.01-1+deb13; entry 2026.07.27-1+deb13; } >"$icons/changelog" && commit version
passes "another archive with a new version"
cala=$repo/src/calamares/debian
centry() { printf 'calamares (%s) trixie; urgency=medium\n\n -- V <v@example.invalid>  date\n\n' "$1"; }
cpin() { printf 'TAG=%s\nSHA256=%s\n' "$1" "$2" >"$repo/tools/build/fetch-calamares.sh"; }
llama=$repo/src/vesper-llama/debian
g checkout -q main && branch llama && mkdir -p "$llama" && printf 'vesper-llama (1.1.0-1+deb13) trixie; urgency=medium\n\n -- V <v@example.invalid>  date\n\n' >"$llama/changelog" &&
	printf 'TAG=1.1.0\nSHA256=1\n' >"$repo/tools/build/fetch-llama.sh" && commit llama
passes "vesper-llama, new"
g checkout -q main && g merge -q llama && branch lpin
printf 'TAG=1.1.0\nSHA256=2\n' >"$repo/tools/build/fetch-llama.sh" && commit another
refuses "another llama.cpp under the same version" "vesper-llama 1.1.0-1+deb13 needs a new version"
if grep -q 'this writes it' "$work/log"; then fail "names a command that refuses"; fi
g checkout -q main && branch cala && mkdir -p "$cala" && centry 3.3.14-1+deb13 >"$cala/changelog" && cpin 3.3.14 1 && commit cala
passes "calamares, new"
g checkout -q main && g merge -q cala
branch cpin && cpin 3.3.15 2 && commit cpin
refuses "another Calamares under the same version" "calamares 3.3.14-1+deb13 needs a new version"
centry 3.3.15-1+deb13 >"$cala/changelog" && commit cversion
passes "another Calamares with a new version"
branch cpatch && echo x >"$cala/rules" && commit cpatch
refuses "a changed patch" "calamares 3.3.14-1+deb13 needs a new revision"
branch both && echo x >"$icons/rules" && echo four >"$crate/src/main.rs" && commit both
refuses "two changed packages" "vesper-icons-fluent 2026.07.27-1+deb13 needs a new revision"
grep -q 'vesper-search 0.1.1-1+deb13 needs a new version' "$work/log" || fail "names only one of two packages"
branch license2 && echo again >>"$repo/LICENSE" && commit license
refuses "a changed LICENSE" "vesper-search 0.1.1-1+deb13 needs a new version"
if grep -q 'vesper-icons-fluent.*needs' "$work/log"; then fail "LICENSE isn't in the icon package"; fi
if sh "$repo/tools/build/deb-version.sh" nowhere >"$work/log" 2>&1; then fail "accepted a base that isn't there"; fi
echo 'PASS: deb-version.sh'
