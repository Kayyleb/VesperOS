#!/bin/sh
# update_screen_test.sh: what the screen shows while updates are installed at a restart
# (src/vesper-defaults/usr/lib/vesper/update-screen), with stand-ins for the journal and the
# screen's size.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir "$work/bin"
# This start's lines of the unit that installs, without date and name: nothing else will do.
cat >"$work/bin/journalctl" <<END
#!/bin/sh
[ "\$*" = '-b -q -o cat -u packagekit-offline-update.service' ] && cat "$work/journal"
END
cat >"$work/bin/stty" <<END
#!/bin/sh
case \$* in size) cat "$work/size" ;; '-echo -isig -ixon') : >"$work/keys-off" ;; *) exit 1 ;; esac
END
# With \$work/end the third pause ends the script, which goes on without end otherwise.
cat >"$work/bin/sleep" <<END
#!/bin/sh
echo "\$*" >>"$work/pauses"
[ ! -e "$work/end" ] || [ "\$(wc -l <"$work/pauses")" -lt 3 ] || kill -KILL "\$PPID"
END
# The script asks process 1 to be quiet by the full name of kill; here nobody is asked.
sed 's,/usr/bin/kill,:,' src/vesper-defaults/usr/lib/vesper/update-screen >"$work/update-screen"
grep -q '^: -s RTMIN+21 1 ' "$work/update-screen" || fail 'it does not ask systemd to be quiet, or this test would ask the real one'
chmod 755 "$work/bin"/*

# show TIMES: run it; every written piece as "ROW COLUMN TEXT" in $work/shown.
show() {
	PATH="$work/bin:$PATH" sh "$work/update-screen" "$1" >"$work/screen" 2>"$work/errors" || fail "exit status $?"
	[ ! -s "$work/errors" ] || { cat "$work/errors" >&2; fail 'it complains'; }
	python3 - "$work/screen" >"$work/shown" <<'PYTHON'
import re
import sys
for row, column, text in re.findall(r'\x1b\[(\d+);(\d+)H\x1b\[\d+m([^\x1b]+)', open(sys.argv[1]).read()):
    print(row, column, text)
PYTHON
}
# has WHAT LINE...: exactly these pieces were written.
has() {
	what=$1; shift
	printf '%s\n' "$@" | cmp -s - "$work/shown" || { cat "$work/shown" >&2; fail "$what"; }
}
stay='Please leave the computer on. It restarts or turns off by itself.'

echo '25 80' >"$work/size"
printf 'writing dummy results\nstatus loading-cache\npercentage 50%%\npercentage 100%%\n' >"$work/journal"
show 1
has 'a percentage from before the real work' '11 32 Installing updates' "13 8 $stay"

# As it was with updates from Debian, Brave and elsewhere.
printf 'status query\nstatus running\nstatus loading-cache\nstatus download\npackage finished\tx-2.all\npercentage 99%%\n' >>"$work/journal"
show 1
has "the download's percentage" '11 32 Installing updates' "13 8 $stay"
printf 'status running\npercentage 0%%\n' >>"$work/journal"
show 1
has 'nothing done yet' '11 30 Installing updates  0%' "13 8 $stay"
printf 'percentage 1%%\nstatus install\n' >>"$work/journal"
show 1
has 'between two percentages' '11 30 Installing updates  1%' "13 8 $stay"

printf 'percentage 4%%\npercentage 8%%\npackage installing\tx-2.all (percentage 99%%)\npercentage 53%%\n' >>"$work/journal"
show 1
has 'the percentage' '11 29 Installing updates  53%' "13 8 $stay"
printf 'percentage 1000000x\nstatus finished\n' >>"$work/journal"
show 1
has 'other lines' '11 29 Installing updates  53%' "13 8 $stay"

: >"$work/journal"
show 1
has 'updates that somebody else installs' '11 32 Installing updates' "13 8 $stay"

# The middle of a large screen; a screen that says nothing, or nonsense, counts as 25 by 80.
echo '67 240' >"$work/size"
show 1
has 'a large screen' '32 112 Installing updates' "34 88 $stay"
for size in '' '0 0' 'x y' '3 20' '25 69'; do
	echo "$size" >"$work/size"
	show 1
	has "a screen of '$size'" '11 32 Installing updates' "13 8 $stay"
done

# It is cleared once, and again only when its size changes.
clears() { python3 -c 'import sys; print(open(sys.argv[1]).read().count("\x1b[2J"))' "$work/screen"; }
echo '25 80' >"$work/size"
rm -f "$work/pauses" "$work/keys-off"
show 3
[ -e "$work/keys-off" ] || fail 'Ctrl+C would end it'
[ "$(cat "$work/pauses")" = "1
1" ] || fail "it looks again without a second in between: $(cat "$work/pauses")"
grep -qF "$(printf '\033[?25l')" "$work/screen" || fail 'the cursor stays'
[ "$(python3 -c 'import re, sys; print(len(re.findall(r"\x1b\[1[13];1H\x1b\[2K", open(sys.argv[1]).read())))' "$work/screen")" = 6 ] ||
	fail 'a longer line before would leave its ends'
[ "$(clears)" = 1 ] || fail "cleared $(clears) times, not once: it flickers"
[ "$(wc -l <"$work/shown")" -eq 6 ] || fail 'it does not write its lines again'
# As the unit starts it, without a number: it never ends by itself.
rm "$work/pauses"
: >"$work/end"
status=0
(PATH="$work/bin:$PATH" sh "$work/update-screen" >"$work/screen"; exit $?) 2>/dev/null || status=$?
[ "$status" = 137 ] && [ "$(wc -l <"$work/pauses")" -eq 3 ] || fail "it ended by itself: $status"
rm "$work/end"

printf '#!/bin/sh\necho "$(($(wc -c <"%s/calls"))) 80"\nprintf 1 >>"%s/calls"\n' "$work" "$work" >"$work/bin/stty"
printf 1234567890 >"$work/calls"
show 3
[ "$(clears)" = 3 ] || fail "cleared $(clears) times at three sizes"

echo 'update_screen_test: ok'
