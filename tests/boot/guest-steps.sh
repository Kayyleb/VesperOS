#!/bin/sh
# guest-steps.sh
#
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
#   WORD NUMBER STEP           something on the way ("single", "page"); it may add ": text"
#   NUMBER| ...                its output and, if it failed, what the guest knows about it
#   ok NUMBER STEP             or: failed NUMBER STEP: why
# A line that arrived garbled does nothing: the step must be known, and its number the next
# one. Typed again because its "begin" came late, it does nothing either. No step's name is
# the start of another's, so a line cut short can't run the wrong one.
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later

all_steps=' welcome endinstaller reopen finish apps vesper newfile openvesper saved texts opentext baloo isbaloo openbaloo dark light report '

# shellcheck disable=SC2154  # nonce: see above.
probe=vesperprobe-$nonce.txt
baloo_probe=balooprobe-$nonce.txt
text_probe='Trip notes.txt'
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

# KWin's own list of the open windows, one a line: ID APP PID KIND TITLE. KIND is active, open
# or, for Plasma's own (the desktop, the panels), shell. APP is the name of the app's desktop
# file. A KWin script can list them; what it prints goes to the journal.
windows() {
    script=$(mktemp "$XDG_RUNTIME_DIR/windows.XXXXXX") || return 1
    tag=${script##*/}
    cat >"$script" <<JS
for (const w of workspace.windowList()) {
    const kind = !w.normalWindow && !w.dialog ? "shell" : w === workspace.activeWindow ? "active" : "open";
    console.info("$tag", w.internalId, w.desktopFileName || w.resourceClass || "-", w.pid, kind, w.caption);
}
console.info("$tag", "end");
JS
    id=$(kwin /Scripting org.kde.kwin.Scripting loadScript ss "$script" "$tag" | sed -n 's/^i \([0-9]*\)$/\1/p')
    if [ -n "$id" ]; then
        kwin "/Scripting/Script$id" org.kde.kwin.Script run >/dev/null
        kwin /Scripting org.kde.kwin.Scripting unloadScript s "$tag" >/dev/null
    fi
    rm -f "$script"
    if [ -z "$id" ] || ! wait_for 5 listed; then
        echo 'KWin did not list its windows' >&2
        return 1
    fi
    printf '%s\n' "$list" | sed -n "/$tag end\$/d; s/^.*$tag //p"
}

kwin() {
    busctl --user call org.kde.KWin "$@"
}

# As root: the live user can't always read the journal.
listed() {
    list=$(sudo -n journalctl -b --since=-2min -o cat --no-pager | grep -F "$tag ")
    case $list in *"$tag end"*) ;; *) return 1 ;; esac
}

# What a failure says about them.
window_names() {
    windows | awk '
        $4 != "shell" {
            app = $2 " (" $4
            $1 = $2 = $3 = $4 = ""
            sub(/^ */, "")
            sub(/ *$/, "")
            printf "%s%s: %s)", separator, app, $0
            separator = ", "
        }
        END { if (!separator) printf "none" }'
}

# The active window is one of app $1.
is_active() {
    [ "$(windows | awk '$4 == "active" { print $2 }')" = "$1" ]
}

# App $1 has no window. (No list is no answer.)
is_closed() {
    open=$(windows) || return 1
    printf '%s\n' "$open" | awk -v app="$1" '$2 == app { found = 1 } END { exit found }'
}

welcome=org.vesper.welcome.qml

# The IDs of Welcome's windows.
welcome_ids() {
    windows | awk -v app="$welcome" '$2 == app { print $1 }'
}

# Remember Welcome's window for step_finish; there must be exactly one.
one_welcome() {
    ids=$(welcome_ids)
    [ "$(printf '%s\n' "$ids" | grep -c .)" -eq 1 ] && printf '%s\n' "$ids" >"$file.welcome"
}

installer_runs() {
    pgrep -x calamares >/dev/null
}

# A window of the calamares process itself.
installer_window() {
    pids=$(pgrep -x calamares | tr '\n' ' ')
    windows | awk -v pids=" $pids" '$4 != "shell" && index(pids, " " $3 " ") { found = 1 } END { exit !found }'
}

# Welcome started again must raise the open window, not open a second one. Then wait for the
# installer, which the harness starts from Welcome by keyboard.
step_welcome() {
    timeout 20 vesper-welcome || die "vesper-welcome, started again, did not raise the open window and exit"
    one_welcome || die "starting Welcome again left $(printf '%s\n' "$ids" | grep -c .) Welcome windows, not one"
    say single
    wait_for 120 installer_runs || die 'calamares did not start'
    say installer
    wait_for 40 installer_window || die "calamares opened no window. Open: $(window_names)"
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
    wait_for 20 one_welcome || die "Welcome did not open again. Open: $(window_names)"
}

# "Try it first" was pressed: the same Welcome window must still be open, and have the
# keyboard. The harness presses "Start using Vesper" only when this says so, and only that may
# close it. (The live session's Welcome has two pages, and the harness saw it leave the first.)
step_finish() {
    wait_for 10 is_active "$welcome" && [ "$(welcome_ids)" = "$(cat "$file.welcome")" ] ||
        die "Welcome's window did not stay open for its Network page. Open: $(window_names)"
    say open
    wait_for 15 is_closed "$welcome" || die 'Welcome is still open'
    [ -e "$XDG_RUNTIME_DIR/vesper-welcome.lock" ] || die 'Welcome never took its lock'
    flock -w 5 "$XDG_RUNTIME_DIR/vesper-welcome.lock" true || die 'Welcome closed, but still holds its lock'
}

# Say $1 once the active window is one of app $2, and $1closed once that app has none.
watch_app() {
    wait_for 100 is_active "$2" || die "the active window is not $2's. Open: $(window_names)"
    say "$1"
    wait_for 60 is_closed "$2" || die "$2 did not close. Open: $(window_names)"
    say "${1}closed"
}

# An app of the Development category has the active window: sets $app. (Tests set VESPER_APPS.)
development_app() {
    app=$(windows | awk '$4 == "active" { print $2 }')
    grep -Eqs '^Categories=(.*;)?Development(;|$)' "${VESPER_APPS:-/usr/share/applications}/$app.desktop"
}

# KDE's accessibility helper, as its service runs it: sets $helper to its process.
kaccess_runs() {
    helper=$(systemctl --user show -P MainPID plasma-kaccess.service)
    [ "${helper:-0}" != 0 ] || die "$1, the accessibility helper does not run"
    program=$(readlink "${VESPER_PROC:-/proc}/$helper/exe")
    [ "$program" = /usr/lib/vesper/kaccess/kaccess ] || die "$1, the accessibility helper is $program"
}

# The panels hold what Vesper puts in them, and KDE's accessibility helper works. Then watch the apps that the harness opens by
# keyboard, each in its own way: Konsole from the launcher's search, the file manager from the
# dock (Meta+1, its first app) and whatever comes first under Development in the launcher's
# grid. One step for all, so that no KRunner comes between them.
step_apps() {
    widgets=$(busctl --user call org.kde.plasmashell /PlasmaShell org.kde.PlasmaShell evaluateScript s \
        'panels().forEach(panel => print(panel.location + " " + panel.widgets().map(widget => widget.type).join(" ") + " "))')
    for widget in org.vesper.searchbutton org.kde.plasma.systemtray org.kde.plasma.digitalclock \
        org.vesper.launcher org.kde.plasma.icontasks; do
        case $widgets in *" $widget "*) ;; *) die "the panels have no $widget: $widgets" ;; esac
    done
    # As System Settings after "Apply" on its Accessibility page: KDE's helper starts anew
    # (kaccess-again, vesper-defaults).
    kaccess_runs 'At login'
    before=$helper
    timeout 15 kaccess || die "kaccess ended with $?"
    kaccess_runs 'After a change of its settings'
    [ "$helper" != "$before" ] || die 'the accessibility helper did not start anew after a change of its settings'
    say panels
    watch_app konsole org.kde.konsole
    watch_app dock org.kde.dolphin
    wait_for 60 development_app || die "no Development app has the active window. Open: $(window_names)"
    say grid "$app"
    wait_for 60 is_closed "$app" || die "$app did not close. Open: $(window_names)"
}

# Open Settings and wait until its File Search page has read which search is in use: every
# run of the switch helper, a read included, creates its lock file again (nothing else runs
# it meanwhile).
open_settings() {
    lock=$XDG_RUNTIME_DIR/vesper-file-search.lock
    rm -f "$lock"
    vesper-settings &
    wait_for 180 test -e "$lock" || die 'the File Search page did not read which search is in use'
    wait_for 10 is_active org.vesper.settings.qml || die "Settings is not the active window. Open: $(window_names)"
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
    # The second is for Baloo, later: it has until then to index it.
    for name in "$probe" "$baloo_probe"; do
        echo original >~/"$name" && [ -f ~/"$name" ] || die "can't write $name"
    done
}

shows_file() {
    windows | awk -v name="$1" '$4 == "active" && index($0, name) { found = 1 } END { exit !found }'
}

# The harness searches for file $2 in the launcher and opens it. Both searches would find it,
# so see on the session bus whom the launcher asks to open the result: only $1 may be.
opened_by() {
    timeout 100 busctl --user monitor --json=short \
        --match "type='method_call',interface='org.kde.krunner1',member='Run'" >"$state/opened" &
    monitor=$!
    sleep 1
    kill -0 "$monitor" || die "can't watch the session bus"
    say watching
    wait_for 60 test -s "$state/opened" || die "the launcher opened no result for $2"
    wait_for 20 shows_file "$2" || die "the active window does not show $2. Open: $(window_names)"
    kill "$monitor"
    asked=$(sed -n 's/.*"destination":"\([^"]*\)".*/\1/p' "$state/opened" | sort -u | tr '\n' ' ')
    asked=${asked% }
    [ "$asked" = "$1" ] || die "the launcher got $2 from ${asked:-nobody known}, not from $1"
}

step_openvesper() {
    opened_by org.vesper.Search "$probe"
}

step_openbaloo() {
    opened_by org.kde.runners.baloo "$baloo_probe"
}

step_saved() {
    wait_for 10 grep -Fxq "edited-$nonce" ~/"$probe" || die "$probe does not hold what was typed in the editor"
}

texts=${XDG_STATE_HOME:-$HOME/.local/state}/vesper/search/content.sqlite

finds_text() {
    vesper-search query "quokka$nonce" | grep -qx "$HOME/$text_probe"
}

# Search inside documents: a file found by a word that is only in its text.
step_texts() {
    [ ! -e "$texts" ] || die 'there is a text index, though search inside documents was never on'
    echo "Ask about the quokka$nonce. Pack sunscreen, a hat and the tickets, then water the plants." \
        >~/"$text_probe" || die "can't write $text_probe"
    vesper-search ctl content on || die "can't turn search inside documents on"
    vesper-search ctl content now || die "can't have documents read now"
    wait_for 60 finds_text || die "no file found by its text; status: $(vesper-search ctl status 2>&1)"
    [ -e "$texts" ] || die 'the text index is not where it is looked for'
}

# The same in the launcher, which shows the text around the word (file-text-results.png).
step_opentext() {
    opened_by org.vesper.Search "$text_probe"
}

no_texts() {
    [ ! -e "$texts" ]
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
    wait_for 15 no_texts || die 'the text of documents is still there'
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
    echo '$ windows'
    windows 2>&1
    for command in \
        'pgrep -af "vesper|qml6|calamares|krunner|plasmashell"' \
        'systemctl --user --no-pager --failed' \
        'systemctl --user --no-pager --lines=20 status vesper-search.service' \
        'cat ~/.config/krunnerrc' \
        'ls -l ~/vesperprobe*' \
        "cat ~/$probe" \
        "vesper-search query $probe" \
        'vesper-search ctl status' \
        "sudo -n journalctl -b -n 80 --no-pager _UID=$(id -u)"; do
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
timeout 400 sh "$file" run "$number" "$step" >"$state/log" 2>&1
status=$?
if [ "$status" -ne 0 ] && [ "$step" != report ]; then diagnose >>"$state/log"; fi
# Not sed: it leaves out the line end that the last line may lack.
LC_ALL=C awk -v number="$number" '{ print number "| " $0 }' "$state/log" | send
case $status in
    0) say ok ;;
    124) say failed 'not done after 400s' ;;
    *) say failed "$(cat "$state/why" 2>/dev/null || echo "ended with status $status")" ;;
esac
