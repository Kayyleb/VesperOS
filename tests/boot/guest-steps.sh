#!/bin/sh
# The boot test's commands inside the guest. boot-smoke.sh passes this file to QEMU
# (-fw_cfg), and types one short line into KRunner for each step:
#
#   sh /tmp/v NUMBER STEP [TRY]
#
# KRunner runs it in the user's own session, so the apps a step opens are started as a user's
# are. (The first line also copies the file from fw_cfg, which only root can read, to /tmp/v.)
# The harness puts "nonce=..." above the first line. Nothing here is part of the image.
#
# A step answers on the second serial port, one line each:
#   begin NUMBER STEP          it runs now, and will not be started again
#   WORD NUMBER STEP           something on the way ("single", "page")
#   NUMBER| ...                its output and, if it failed, what the guest knows about it
#   ok NUMBER STEP             or: failed NUMBER STEP: why
# A line that arrived garbled does nothing: the step must be known, and its number the next
# one. Typed again because its "begin" came late, it does nothing either. No step's name is
# the start of another's, so a line cut short can't run the wrong one.

all_steps=' welcome endinstaller reopen closed vesper newfile saved baloo isbaloo dark light report '

# shellcheck disable=SC2154  # nonce: see above.
probe=vesperprobe-$nonce.txt
file=$0

# On a lock, so two steps' lines never mix.
send() {
    flock "$file.uart" sudo -n tee /dev/ttyS1 >/dev/null
}

say() {
    printf '%s %s %s%s\n' "$1" "$number" "$step" "${2:+: $2}" | send
}

die() {
    printf '%s\n' "$1" >"$state/why"
    exit 1
}

# Try "$@" once a second, $1 seconds at most.
wait_for() {
    left=$1
    shift
    until "$@"; do
        [ "$left" -gt 0 ] || return 1
        left=$((left - 1))
        sleep 1
    done
}

installer_runs() {
    pgrep -x calamares >/dev/null
}

# Welcome started again must raise the open window, not open a second one. Then wait for the
# installer, which the harness starts from Welcome by keyboard.
step_welcome() {
    timeout 20 vesper-welcome || die "vesper-welcome, started again, did not raise the open window and exit"
    windows=$(pgrep -xc qml6)
    [ "$windows" = 1 ] || die "starting Welcome again left $windows windows (qml6), not one"
    say single
    wait_for 120 installer_runs || die 'calamares did not start'
}

# End the installer, and wait until vesper-install has cleaned up after it.
step_endinstaller() {
    sudo -n pkill -x calamares || echo 'calamares was not running'
    [ -e "$XDG_RUNTIME_DIR/vesper-install.lock" ] || die 'vesper-install never took its lock'
    flock -w 10 "$XDG_RUNTIME_DIR/vesper-install.lock" true || die 'vesper-install still holds its lock 10s after calamares was ended'
}

# Welcome on its first page again, with whatever a lost key opened closed.
step_reopen() {
    sudo -n pkill -x calamares
    pkill -x kcmshell6
    vesper-welcome &
}

step_closed() {
    [ -e "$XDG_RUNTIME_DIR/vesper-welcome.lock" ] || die 'Welcome never took its lock'
    flock -w 5 "$XDG_RUNTIME_DIR/vesper-welcome.lock" true || die 'Welcome is still open'
}

# Open Settings and wait until its File Search page has read which search is in use: every
# run of the switch helper, a read included, creates its lock file again (nothing else runs
# it meanwhile).
open_settings() {
    lock=$XDG_RUNTIME_DIR/vesper-file-search.lock
    rm -f "$lock"
    vesper-settings &
    wait_for 180 test -e "$lock" || die 'the File Search page did not read which search is in use'
    say page
}

# After the page's switch to Vesper's search, check its service before anything searches: a
# search with Vesper's runner on could start it by itself. kwriteconfig6 writes exactly this
# line; the switch holds its lock until the service step is done.
step_vesper() {
    open_settings
    wait_for 40 grep -qx vesper-searchEnabled=true ~/.config/krunnerrc || die "the page did not switch: krunnerrc doesn't turn Vesper's search on"
    flock -s -w 60 "$lock" true || die 'the switch to Vesper still holds its lock after 60s'
    enabled=$(systemctl --user is-enabled vesper-search.service)
    active=$(systemctl --user is-active vesper-search.service)
    [ "$enabled/$active" = enabled/active ] || die "vesper-search.service is ${enabled:-unknown} and ${active:-unknown}"
}

search_is() {
    [ "$(vesper-file-search)" = "$1" ]
}

step_newfile() {
    wait_for 15 search_is vesper || die "vesper-file-search says '$(vesper-file-search 2>&1)', not vesper"
    echo original >~/"$probe" && [ -f ~/"$probe" ] || die "can't write $probe"
}

step_saved() {
    wait_for 10 grep -Fxq "edited-$nonce" ~/"$probe" || die "$probe does not hold what was typed in the editor"
}

step_baloo() {
    open_settings
}

baloo_again() {
    now=$(vesper-file-search)
    enabled=$(systemctl --user is-enabled vesper-search.service)
    active=$(systemctl --user is-active vesper-search.service)
    [ "$now/$enabled/$active" = baloo/disabled/inactive ]
}

step_isbaloo() {
    wait_for 15 baloo_again || die "vesper-file-search says '$now', and vesper-search.service is ${enabled:-unknown} and ${active:-unknown}"
}

step_dark() {
    vesper-appearance --mode dark || die 'vesper-appearance --mode dark failed'
}

step_light() {
    vesper-appearance --mode light || die 'vesper-appearance --mode light failed'
}

# Only what the guest knows: for a failure that the harness saw on the screen.
step_report() {
    diagnose
}

# The probe file listed under another name: a key was lost while it was searched for. In the
# index, with krunnerrc naming Vesper's search: the launcher didn't load it. Not in the index:
# the daemon missed it. Neither: the editor didn't save.
# The earlier steps' own output comes too: one of them may still be running, and what an app
# that doesn't start prints there (a missing QML module) is not in the journal.
diagnose() {
    printf '\n'
    earlier=1
    while [ "$earlier" -lt "$number" ]; do
        printf '$ step %s\n' "$earlier"
        tail -n 40 "$file.$earlier/log"
        printf '\n'
        earlier=$((earlier + 1))
    done
    for command in \
        'pgrep -af "vesper|qml6|calamares|krunner|plasmashell"' \
        'systemctl --user --no-pager --failed' \
        'systemctl --user --no-pager --lines=20 status vesper-search.service' \
        'cat ~/.config/krunnerrc' \
        'ls -l ~/vesperprobe*' \
        "cat ~/$probe" \
        "vesper-search query $probe" \
        'vesper-search ctl status' \
        'journalctl --user -b -n 80 --no-pager'; do
        printf '$ %s\n' "$command"
        timeout 10 sh -c "$command" 2>&1
    done
}

# The step itself, started below.
if [ "$1" = run ]; then
    number=$2
    step=$3
    state=$file.$number
    "step_$step"
    exit
fi

number=$1
step=$2
state=$file.$number
case $number in '' | *[!0-9]*) exit 2 ;; esac
case $all_steps in *" $step "*) ;; *) exit 2 ;; esac
[ "$number" -eq 1 ] || [ -d "$file.$((number - 1))" ] || exit 2
mkdir "$state" 2>/dev/null || exit 2
# KRunner looks a line that is no command up on the web: close the browser that a garbled try
# opened (in the live session, the window that installs it).
if [ -n "${3:-}" ]; then pkill -f /usr/share/vesper/browser/Main.qml; fi
say begin

# Apps it opened go on running when it ends. A step that hangs is ended.
timeout 300 sh "$file" run "$number" "$step" >"$state/log" 2>&1
status=$?
if [ "$status" -ne 0 ] && [ "$step" != report ]; then diagnose >>"$state/log"; fi
# Not sed: it leaves out the line end that the last line may lack.
LC_ALL=C awk -v number="$number" '{ print number "| " $0 }' "$state/log" | send
case $status in
    0) say ok ;;
    124) say failed 'not done after 300s' ;;
    *) say failed "$(cat "$state/why" 2>/dev/null || echo "ended with status $status")" ;;
esac
