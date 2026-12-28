#!/bin/sh
# weekly-report.sh
#
# Tells the maintainer how the weekly check against the newest Debian went, in GitHub's issues.
# Usage: weekly-report.sh good|bad ADDRESS-OF-THE-RUN
#
# bad: opens an issue, or adds to the one that is still open, so that a problem that lasts for
# weeks is one issue. good: says so in an open one and closes it; without one it does nothing.
# The issue is found by its title and by who opened it: anybody can open one with that title.
#
# The report job of .github/workflows/build-iso.yml runs it, with gh and its token (GH_TOKEN,
# GH_REPO).
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu

title='The weekly check against the newest Debian fails'
usage() { sed -n 's/^# Usage: /usage: /p' "$0" >&2; exit 2; }
[ $# -eq 2 ] || usage
result=$1
run=$2
case $result in good | bad) ;; *) usage ;; esac

# Not --app github-actions: GitHub then answers with the issues of deleted accounts.
open=$(gh issue list --state open --author 'github-actions[bot]' --limit 200 --json number,title \
	--jq "map(select(.title == \"$title\")) | sort_by(.number) | .[0].number // empty")
case $result$open in
good) echo 'weekly: all is well' ;;
good*) gh issue close "$open" --comment "It passes again: $run" ;;
bad)
	gh issue create --title "$title" --label bug --label 'area: updates' --body "Vesper's packages, windows and login screen were tried with today's Debian 13, and something failed: $run

People who installed Vesper get the same Debian packages with their next updates, so this may be broken for them already, or soon. It can also be a new security advisory for one of the search's Rust crates, or a download that failed.

Look at the run for the job that failed. If Debian changed something, fix it in Vesper's package and publish a new version. The next good run closes this issue."
	;;
bad*) gh issue comment "$open" --body "It still fails: $run" ;;
esac
