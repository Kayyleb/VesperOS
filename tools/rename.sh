#!/bin/sh
# Rename the project everywhere: ./tools/rename.sh NewName
#
# The current name is read from --iso-application in auto/config. Both its
# display form (as written there) and its lowercase id form are replaced, in
# the contents of tracked text files and in tracked file and directory names.
# Path renames go through git mv, so they are staged and a second rename before
# committing still finds them. Untracked files are left alone.
# Needs git and perl (perl-base is part of every Debian system; macOS ships it).
set -eu

valid() {
	case $1 in
	'' | [!A-Za-z]* | *[!A-Za-z0-9]*) return 1 ;;
	esac
}
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

[ $# -eq 1 ] || { echo "usage: $0 NewName" >&2; exit 1; }
new=$1
valid "$new" || { echo "name must be letters and digits, starting with a letter" >&2; exit 1; }

cd "$(dirname "$0")/.."
old=$(sed -n 's/.*--iso-application "\([^"]*\)".*/\1/p' auto/config 2>/dev/null || true)
valid "$old" || { echo "could not read the current name from auto/config" >&2; exit 1; }
[ "$old" != "$new" ] || { echo "already named $new"; exit 0; }

RN_OLD=$old RN_OLD_L=$(lower "$old") RN_NEW=$new RN_NEW_L=$(lower "$new")
export RN_OLD RN_OLD_L RN_NEW RN_NEW_L

# One pass per line, so a replacement is never itself replaced. Paths are
# NUL-separated end to end, so any file name works.
# shellcheck disable=SC2016 # $ENV{...} is perl, not shell
RN_REPL='s/(\Q$ENV{RN_OLD}\E|\Q$ENV{RN_OLD_L}\E)/$1 eq $ENV{RN_OLD} ? $ENV{RN_NEW} : $ENV{RN_NEW_L}/ge'
export RN_REPL

# Contents. perl -i keeps each file's permissions.
git grep -lIz -e "$RN_OLD" -e "$RN_OLD_L" -- . ':(exclude)tests/rename_test.sh' |
	perl -0 -ne 'chomp; push @f, $_; END { exec "perl", "-i", "-pe", $ENV{RN_REPL}, "--", @f if @f }'

# Paths, including directories.
# shellcheck disable=SC2016 # perl code
git ls-files -z -- . ':(exclude)tests/rename_test.sh' | perl -0 -ne '
	use File::Basename qw(dirname);
	use File::Path qw(make_path);
	chomp; my $from = $_; my $to = $from;
	$_ = $to; eval $ENV{RN_REPL}; $to = $_;
	next if $to eq $from;
	make_path(dirname($to));
	system("git", "mv", "--", $from, $to) == 0 or die "git mv failed: $from\n";
	for (my $d = dirname($from); $d ne "." && rmdir $d; $d = dirname($d)) {}
'

echo "Renamed $old to $new. Path renames are staged; review with git status and git diff."
