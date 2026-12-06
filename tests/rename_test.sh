#!/bin/sh

unset CDPATH
LC_ALL=C
export LC_ALL

script_dir=${0%/*}
[ "$script_dir" != "$0" ] || script_dir=.
project_root=$(cd -P "$script_dir/.." && pwd -P) || exit 1

# Keep inherited Git settings from directing fixture commands to another repo.
git_vars=$(git rev-parse --local-env-vars) || exit 1
for git_var in $git_vars; do
    unset "$git_var"
done
GIT_CONFIG_NOSYSTEM=1
GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM GIT_CONFIG_GLOBAL

test_root=$(mktemp -d "${TMPDIR:-/tmp}/rename-test.XXXXXXXX") || exit 1
trap 'rm -rf "$test_root"' 0
trap 'exit 1' HUP INT TERM
TMPDIR=$(cd -P "$test_root" && pwd -P) || exit 1
export TMPDIR

make_fixture() {
    fixture=$(mktemp -d "$TMPDIR/case.XXXXXXXX") &&
        cd "$fixture" &&
        git init -q --template= &&
        git config --local user.name 'Rename Test' &&
        git config --local user.email 'rename-test@example.invalid' &&
        mkdir tools auto &&
        cp -p "$project_root/tools/rename.sh" tools/rename.sh &&
        [ -x tools/rename.sh ] &&
        printf '%s\n' '--iso-application "YourOS"' '--iso-volume "OtherOS"' \
            '--image-name "youros"' >auto/config
}

commit_fixture() {
    git add -- . && git commit -qm 'Create rename fixture'
}

rename_project() {
    "$fixture/tools/rename.sh" "$@"
}

has_bytes() {
    actual=$(git hash-object --no-filters -- "$1") &&
        expected=$(printf '%b' "$2" | git hash-object --stdin) &&
        [ "$actual" = "$expected" ]
}

fixture_paths() {
    find . -path './.git' -prune -o -print
}

check_unchanged() {
    git diff --quiet HEAD -- &&
        git diff --cached --quiet HEAD -- &&
        [ "$(fixture_paths)" = "$before_paths" ] &&
        has_bytes 'YourOS-untracked' 'YourOS youros\n'
}

expect_unchanged() {
    expected_result=$1
    shift
    printf 'YourOS youros\n' >YourOS-tracked &&
        commit_fixture &&
        printf 'YourOS youros\n' >YourOS-untracked &&
        before_paths=$(fixture_paths) || return 1

    if rename_project "$@"; then
        [ "$expected_result" = success ] || return 1
    else
        [ "$expected_result" = failure ] || return 1
    fi
    check_unchanged
}

bad_config() {
    case $1 in
        missing) rm auto/config ;;
        absent) printf '%s\n' '--iso-volume "YourOS"' >auto/config ;;
        invalid) printf '%s\n' '--iso-application "9YourOS"' >auto/config ;;
    esac && expect_unchanged failure VesperOS
}

case_text() {
    printf 'YourOS youros yourOS YOUROS YourOSYourOS\n' >branding &&
        commit_fixture &&
        (cd "$TMPDIR" && rename_project VesperOS) &&
        has_bytes branding 'VesperOS vesperos yourOS YOUROS VesperOSVesperOS\n' &&
        has_bytes auto/config '--iso-application "VesperOS"\n--iso-volume "OtherOS"\n--image-name "vesperos"\n'
}

case_paths() {
    mkdir -p a/youros-dir/YourOS-subdir &&
        printf 'YourOS youros\n' >a/youros-dir/YourOS-subdir/file &&
        printf 'palette\n' >'YourOS Dark.colors' &&
        printf 'mixed\n' >yourOS.txt &&
        commit_fixture &&
        rename_project VesperOS &&
        has_bytes a/vesperos-dir/VesperOS-subdir/file 'VesperOS vesperos\n' &&
        has_bytes 'VesperOS Dark.colors' 'palette\n' &&
        has_bytes yourOS.txt 'mixed\n' &&
        [ ! -d a/youros-dir ] && [ ! -f 'YourOS Dark.colors' ]
}

case_untracked() {
    mkdir youros-dir &&
        printf 'YourOS\n' >youros-dir/tracked &&
        commit_fixture &&
        printf 'YourOS youros\n' >youros-dir/YourOS-untracked &&
        rename_project VesperOS &&
        has_bytes vesperos-dir/tracked 'VesperOS\n' &&
        has_bytes youros-dir/YourOS-untracked 'YourOS youros\n' &&
        [ ! -f youros-dir/tracked ] && [ ! -f vesperos-dir/VesperOS-untracked ]
}

case_rename_test_excluded() {
    mkdir tests &&
        printf 'YourOS youros\n' >tests/rename_test.sh &&
        printf 'YourOS youros\n' >tests/YourOS_other.sh &&
        commit_fixture &&
        rename_project VesperOS &&
        has_bytes tests/rename_test.sh 'YourOS youros\n' &&
        has_bytes tests/VesperOS_other.sh 'VesperOS vesperos\n' &&
        [ ! -f tests/YourOS_other.sh ]
}

case_binary() {
    printf 'YourOS\000youros\n' >YourOS.bin &&
        commit_fixture &&
        rename_project VesperOS &&
        has_bytes VesperOS.bin 'YourOS\000youros\n' &&
        [ ! -f YourOS.bin ]
}

case_permissions() {
    cp -p tools/rename.sh YourOS-launcher &&
        printf '#!/bin/sh\n# YourOS youros\n' >YourOS-launcher &&
        [ -x YourOS-launcher ] &&
        commit_fixture &&
        rename_project Nova9 &&
        [ -x Nova9-launcher ] &&
        has_bytes Nova9-launcher '#!/bin/sh\n# Nova9 nova9\n'
}

case_overlapping_replacement() {
    printf 'YourOS\nyouros\n' >YourOS-youros &&
        commit_fixture &&
        rename_project XyourosY &&
        has_bytes XyourosY-xyourosy 'XyourosY\nxyourosy\n' &&
        [ ! -f YourOS-youros ]
}

case_literal_markers() {
    printf 'YourOS youros @@RENAME_D@@ @@RENAME_L@@\n' >branding &&
        commit_fixture &&
        rename_project VesperOS &&
        has_bytes branding 'VesperOS vesperos @@RENAME_D@@ @@RENAME_L@@\n'
}

case_quoted_path() {
    tab=$(printf '\t') &&
        printf 'YourOS youros\n' >"YourOS${tab}notes" &&
        commit_fixture &&
        rename_project VesperOS &&
        has_bytes "VesperOS${tab}notes" 'VesperOS vesperos\n' &&
        [ ! -f "YourOS${tab}notes" ]
}

case_second_rename() {
    printf 'YourOS youros\n' >YourOS.txt &&
        commit_fixture &&
        rename_project VesperOS &&
        has_bytes VesperOS.txt 'VesperOS vesperos\n' &&
        rename_project Nova &&
        has_bytes auto/config '--iso-application "Nova"\n--iso-volume "OtherOS"\n--image-name "nova"\n' &&
        has_bytes Nova.txt 'Nova nova\n' &&
        [ ! -f VesperOS.txt ]
}

failed=0
run_case() {
    name=$1
    shift
    if (make_fixture && "$@") >"$TMPDIR/case.log" 2>&1; then
        printf 'ok %s\n' "$name"
    else
        printf 'FAIL %s\n' "$name"
        failed=1
    fi
}

run_case 'rejects zero arguments without changes' expect_unchanged failure
run_case 'rejects extra arguments without changes' expect_unchanged failure VesperOS extra
run_case 'rejects an empty name without changes' expect_unchanged failure ''
run_case 'rejects a leading digit without changes' expect_unchanged failure 9Nova
run_case 'rejects a hyphen without changes' expect_unchanged failure Nova-OS
run_case 'rejects an underscore without changes' expect_unchanged failure Nova_OS
run_case 'rejects a space without changes' expect_unchanged failure 'Nova OS'
run_case 'rejects a non-ASCII letter without changes' expect_unchanged failure "$(printf '\303\211Nova')"
run_case 'rejects a missing config without changes' bad_config missing
run_case 'rejects a config without an application name without changes' bad_config absent
run_case 'rejects an invalid current name without changes' bad_config invalid
run_case 'accepts the current name without changes' expect_unchanged success YourOS
run_case 'updates tracked text case-sensitively from another directory' case_text
run_case 'renames tracked files and nested directories and removes empty old directories' case_paths
run_case 'leaves untracked paths and contents intact' case_untracked
run_case 'preserves the tracked rename test while renaming and rewriting another test' case_rename_test_excluded
run_case 'renames a tracked binary path and preserves its bytes' case_binary
run_case 'preserves executable permissions and accepts a digit after the first letter' case_permissions
run_case 'does not replace text introduced by either substitution' case_overlapping_replacement
run_case 'preserves literal substitution markers in tracked text' case_literal_markers
run_case 'renames a tracked path containing a tab' case_quoted_path
run_case 'renames again without staging the first rename' case_second_rename

exit "$failed"
