#!/bin/sh
# pr_name_test.sh
#
# tools/build/pr-name.sh: which titles and branch names of pull requests are right, what it says
# about the others, and that nothing in them runs as a command, here or in the GitHub check.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }
run() { PR_TITLE=$1 PR_BRANCH=$2 sh tools/build/pr-name.sh >"$work/out" 2>&1; }

good() { run "$1" "$2" || fail "refuses '$1' from '$2': $(cat "$work/out")"; }
bad() { # TITLE BRANCH WHAT IT MUST SAY, AND WHAT IT MUST SHOW
	if run "$1" "$2"; then fail "accepts '$1' from '$2'"; fi
	grep -qF "$3" "$work/out" && grep -qF "$4" "$work/out" || fail "'$1' from '$2': $(cat "$work/out")"
}
title='The title doesn'
branch="The branch's name doesn"
right_title='fix #12: The dock hides behind full-screen windows'
right_branch='fix/12-dock-full-screen'

for type in feat fix perf refactor test docs build ci chore; do
	good "$type #7: What changes" "$type/7-what-changes"
	grep -q "^| .*\`$type\`" CONTRIBUTING.md || fail "CONTRIBUTING.md has no type $type"
done
good "$right_title" "$right_branch"
good 'build #164: The search switch "moves" & more; $(it) works' build/164-a
good 'fix #12: Größere Symbole' fix/12-icons2

for wrong in '' 'The dock hides' 'fix: The dock hides' 'fix 12: The dock' 'fix #12 The dock' 'fix #: The dock' 'fix #12:' \
	'fix #12: ' 'fix #12:The dock' 'fix #012: The dock' 'Fix #12: The dock' 'bug #12: The dock' ' fix #12: The dock' \
	'fix #12, #13: The dock' "a line
fix #12: The dock" "fix #12: The dock
another"; do
	bad "$wrong" "$right_branch" "$title" "$right_title"
done
for wrong in '' dock fix/dock fix/12 fix/12- fix/12-Dock fix-12-dock fix/12-dock_hides fix/12-dock- fix/12--dock bug/12-dock \
	fix/#12-dock fix/12-dock/more 'fix/12-$(id)' "fix/12-dock
x"; do
	bad "$right_title" "$wrong" "$branch" "$right_branch"
done
bad 'fix #12: The dock' feat/12-dock 'fix #12, the branch feat/12' 'same type and issue'
bad 'fix #12: The dock' fix/13-dock 'fix #12, the branch fix/13' 'same type and issue'
bad dock dock "$title" "$branch"

# Nothing in them runs, and nothing of it reaches the log as one of GitHub's own commands.
for evil in '$(touch RAN)' '`touch RAN`' '"; touch RAN; "' "'; touch RAN; '" '%s%n' '-n' '::error::RAN' '##[error]RAN' "a
::error::RAN"; do
	bad "$evil" "$evil" "$title" "$branch"
	[ ! -e RAN ] || { rm RAN; fail "ran a command from '$evil'"; }
	if grep -E '^::|##\[' "$work/out"; then fail "a command for GitHub's log: '$evil'"; fi
done

# The check hands both over as variables, runs again when a title is edited, and may only read.
flow=.github/workflows/pr-name.yml
python3 -I - "$flow" <<'PY' || fail "$flow"
import re, sys
text = re.sub(r"^\s*#.*\n", "", open(sys.argv[1]).read(), flags=re.M)
for command in re.findall(r"^\s*(?:- )?run:((?:.*\n)(?:(?: {10,}.*)?\n)*)", text, re.M):
    assert "${{" not in command, f"an expression in a command: {command}"
assert re.search(r"^\s+run: sh tools/build/pr-name\.sh$", text, re.M), "doesn't run the script"
assert "PR_TITLE: ${{ github.event.pull_request.title }}" in text, "no title"
assert "PR_BRANCH: ${{ github.event.pull_request.head.ref }}" in text, "no branch"
assert "\n  pull_request:\n    types: [opened, edited, reopened, synchronize]\n" in text, "when it runs"
assert "persist-credentials: false\n" in text and "continue-on-error" not in text, "how it runs"
assert "pull_request_target" not in text and "secrets" not in text, "strangers' code with the project's rights"
assert re.search(r"^permissions:\n  contents: read\n\n", text, re.M) and "write" not in text, "permissions"
PY
echo 'pr_name_test: ok'
