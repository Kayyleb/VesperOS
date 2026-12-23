#!/bin/sh
# tools/deb-version.sh, in a throwaway repository: changed code needs a new version, changed
# packaging a new revision, one is enough for a branch, and what others did on main since
# doesn't count.
set -eu
cd "$(dirname "$0")/.."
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
mkdir -p "$repo/tools" "$crate/src"
cp tools/deb-version.sh tools/build-deb.sh "$repo/tools/"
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
passes() { sh "$repo/tools/deb-version.sh" main >"$work/log" 2>&1 || fail "refused $1"; }
refuses() {
    if sh "$repo/tools/deb-version.sh" main >"$work/log" 2>&1; then fail "accepted $1"; fi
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

# main moves on; a branch without changes of its own still passes.
g checkout -q main && g merge -q code
g checkout -q other
passes "a branch from before main's new version"
if sh "$repo/tools/deb-version.sh" nowhere >"$work/log" 2>&1; then fail "accepted a base that isn't there"; fi
echo 'PASS: deb-version.sh'
