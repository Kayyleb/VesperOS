#!/bin/sh
# pr-name.sh
#
# Checks that a pull request's title and branch are named as CONTRIBUTING.md says. They come in
# the variables PR_TITLE and PR_BRANCH, never as part of a command: anybody can write anything
# there. Says what is wrong and shows a right one. The "Pull request name" check runs it.
#
#   PR_TITLE='fix #12: The dock hides' PR_BRANCH=fix/12-dock-hides sh tools/build/pr-name.sh
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
export LC_ALL=C

title=${PR_TITLE?PR_TITLE is not set}
branch=${PR_BRANCH?PR_BRANCH is not set}
types='feat|fix|perf|refactor|test|docs|build|ci|chore'

# Shown without what a terminal or GitHub's log could take for a command.
shown() { printf '%s' "$1" | tr -c 'A-Za-z0-9 #:.,/_-' '?' | cut -c 1-100; }
# fits TEXT PATTERN: the whole text, so one good line among several isn't enough.
fits() {
	[ "$(printf '%s' "$1" | wc -l)" -eq 0 ] && printf '%s\n' "$1" | grep -qE "^($2)\$"
}

wrong=
if ! fits "$title" "($types) #[1-9][0-9]*: [^ ].*"; then
	wrong=yes
	echo "The title doesn't fit: $(shown "$title")"
	echo '  It is "type #issue: What changes", such as:'
	echo '  fix #12: The dock hides behind full-screen windows'
fi
if ! fits "$branch" "($types)/[1-9][0-9]*-[a-z0-9]+(-[a-z0-9]+)*"; then
	wrong=yes
	echo "The branch's name doesn't fit: $(shown "$branch")"
	echo '  It is "type/issue-short-name", in small letters, such as:'
	echo '  fix/12-dock-full-screen'
fi
if [ -z "$wrong" ]; then
	of_title=${title%%:*}
	of_branch=${branch%%-*}
	[ "${of_title% #*}/${of_title#*#}" = "$of_branch" ] || {
		wrong=yes
		echo "The title says $of_title, the branch $of_branch: they should have the same type and issue."
	}
fi
[ -n "$wrong" ] || { echo 'The title and the branch are named right.'; exit 0; }
cat <<HELP

Types: $(printf '%s' "$types" | sed 's/|/, /g'). The number is the issue's.
To change the title, press "Edit" beside it; the check then runs again. Renaming a branch can close
its pull request: push the work to a branch with a right name, and open a new one from there.
More: https://github.com/Kayyleb/VesperOS/blob/main/CONTRIBUTING.md#pull-requests
HELP
exit 1
