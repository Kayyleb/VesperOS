#!/bin/sh
# boot-smoke.sh
#
# Usage: tests/boot/boot-smoke.sh ISO OUTDIR [SECONDS [EXPECT_COLOR [DARK_COLOR]]]
# QEMU must stay up for the full duration. With EXPECT_COLOR (#rrggbb), any
# captured frame with >=10% of pixels within 6 per RGB channel qualifies, and
# final.png must qualify too and show the top bar: in its rows 4..27 (the 32 px
# bar) at least 1% of the pixels must be something else than bare sky: its icons and clock
# (about 4%). An idle lock screen shows only the wallpaper there, a blank display no sky at all.
# Where the test needs the guest to run something, it types one short line into KRunner that
# names a step of guest-steps.sh, which QEMU hands to the guest as a file (-fw_cfg). The
# steps run in the user's session and answer on the second UART; see that file's top, and
# start_step below. OUTDIR/guest-steps.log keeps all they said, OUTDIR/guest-report.log what
# the guest knew about a failed one. Text is typed as text only where typing it is what is
# tested (the launcher's and Settings' search fields, an editor, a terminal), with a second try and a
# warning, since a key can get lost on a busy machine.
# With EXPECT_COLOR, Welcome to Vesper comes first: it opens at login in the live session,
# over the desktop the other checks measure. The guest's boot report says when it was drawn
# and in which mode. Alt+Right and Alt+Left must turn its page (keys reach it at login). A
# step starts Welcome again, which must not open a second window, and waits for the
# installer. Tab and Enter on "Install Vesper" must start calamares and show its window
# over Welcome (the screen changes beside Welcome and where Welcome is). The guest ends calamares and waits until
# vesper-install has cleaned up. Tab and Enter on "Try it first" must leave the same window
# open on its other page, and only Tab and Enter on "Start using Vesper" close it; then
# baseline.png is taken: the empty desktop. Its top bar must have no background of its own:
# at least 80% of the same rows is bare sky (asked when SECONDS is 420 or more, as in CI).
# Which app a window belongs to is KWin's word (the guest asks it), never the colors of a
# frame alone: those say that something shows, and that the desktop is back.
# With EXPECT_COLOR the launcher must dim the desktop, typing "konsole" must change at
# least 2% of the screen (the grid gives way to results), and Escape must restore the
# desktop to 90% of its original sky fraction. The guest checks the panels' widgets. Reopen
# the launcher, launch Konsole (>=8%
# Breeze background, and the active window is Konsole's), then exit the shell and check
# desktop recovery again. Meta+1 must open the dock's first app, the file manager, and Tab and
# Enter in the launcher the first app under Development in its grid.
# Still on the light desktop (so recovery uses the same baseline), turn on the
# Vesper file-search trial the way a user can: a step opens Vesper Settings;
# then type "file search" and Enter (its File Search page, Back focused). Once the page has
# read which search is in use, the step says so; only then Tab and Space ("Use
# Vesper's Search"), and Alt+F4. The same step then waits
# for the switch to finish and passes only if
# vesper-search.service is enabled and running: checked before any search,
# since a search with Vesper's runner on could start the service by itself. The next step
# confirms the helper's state and creates a fresh text file. After 5 s
# for indexing, search its name with Meta and press Enter: the launcher must ask Vesper's
# search to open it (the guest watches the session bus; Baloo knows the file too). Replace the opened
# document's contents, save, and have the guest look for them in that exact file. Then turn on
# search inside documents and open another file by a word that is only in its text.
# Close the editor and check desktop recovery, then switch back the same way
# ("Use Baloo") and have the guest confirm Baloo and the disabled, stopped unit. Another
# file must then open from Baloo. The
# CI runs (420 s or longer) start these interactions at the first light frame. All interactions
# share a deadline 180 s after SECONDS: a slow machine, or a few second tries, may take longer.
# Restore light after the dark check and verify final.png at the requested end.
# Short diagnostic runs keep their initial observation and then exercise the UI.
# With DARK_COLOR too, once those checks pass a step switches the desktop to dark
# (vesper-appearance --mode dark, in the user's session). dark.png (polled every 5 s for up
# to 90 s) must reach >=10% of pixels near DARK_COLOR.
# Without EXPECT_COLOR, final.png must differ in bytes
# from shot-0000s.png and, for runs of at least 60 s, shot-0030s.png (in shorter
# runs the 30 s and final frames are taken moments apart).
# Compare only frames captured by this run, even when reusing OUTDIR.
# The guest writes a boot timing report (vesper-boot-profile.service, asked for by a
# fw_cfg entry and an SMBIOS credential) to its third UART, OUTDIR/boot-profile.txt;
# OUTDIR/boot-timing.txt records when QEMU started (epoch seconds), the first frame
# showing the desktop (seconds after that, 30 s cadence) and the result.
# The guest has a network card on a network that leads nowhere (restrict=on: DHCP only), so
# programs that listen once a network is up do it here, where check-privacy.sh sees them.
#
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later
accel=none
firmware=none
duration=${3-420}
expect_color=${4-}
dark_color=${5-}
dark_at=
desktop_at=
best_fraction=-1
best_shot=
final_fraction=
final_bar=
elapsed=0
shots=0
reason='unexpected error'
tmp=
pid=
start=
qemu_start=
ui_deadline=
ui_running=
light_baseline=final.png
step=
step_number=0
guest_word=

fail() {
    reason=$1
    exit 1
}

alive() {
    kill -0 "$pid" 2>/dev/null
}

# The guest's terminal layer sends the boot report with CRLF line endings: save it as it was
# written. An incomplete one after a passing boot is a warning, not a failure: the desktop
# works, but the measurement (and the checks that read it) went missing.
finish_profile() {
    profile=artifacts/boot-profile.txt
    if [ -f "$profile" ]; then
        tr -d '\r' <"$profile" >boot-profile.lf && cat boot-profile.lf >"$profile"
    fi
    [ "$status" -eq 0 ] || return 0
    grep -qx '== vesper-boot-profile done' "$profile" 2>/dev/null ||
        echo '::warning::the guest did not finish its boot report (boot-profile.txt)'
}

finish() {
    status=$?
    trap - 0
    trap '' HUP INT TERM
    if [ -n "$start" ]; then elapsed=$(( $(date +%s) - start )); fi
    if [ -n "$pid" ]; then
        kill -KILL "$pid" 2>/dev/null || :
        wait "$pid" 2>/dev/null || :
    fi
    finish_profile
    if [ -n "$tmp" ] && [ -s "$tmp/probe.log" ]; then
        tr -d '\r' <"$tmp/probe.log" >"$out/guest-steps.log" || :
    fi
    if [ -n "$tmp" ]; then rm -rf "$tmp"; fi
    if [ -n "$qemu_start" ]; then
        printf 'qemu_start_epoch=%s\ndesktop_at=%s\nresult=%s\n' "$qemu_start" "$desktop_at" "$reason" \
            >"$out/boot-timing.txt" || :
    fi
    printf 'boot-smoke: accel=%s firmware=%s duration=%ss shots=%s result=%s\n' \
        "$accel" "$firmware" "$elapsed" "$shots" "$reason" >&2
    exit "$status"
}
trap finish 0
trap 'fail "interrupted (HUP)"' HUP
trap 'fail "interrupted (INT)"' INT
trap 'fail "interrupted (TERM)"' TERM

[ "$#" -ge 2 ] && [ "$#" -le 5 ] || fail 'usage: boot-smoke.sh ISO OUTDIR [SECONDS [EXPECT_COLOR [DARK_COLOR]]]'
if [ "$#" -ge 4 ]; then
    case $expect_color in
        '#'[[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]]) ;;
        *) fail 'EXPECT_COLOR must be #rrggbb' ;;
    esac
    if [ "$#" -eq 5 ]; then
        case $dark_color in
            '#'[[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]][[:xdigit:]]) ;;
            *) fail 'DARK_COLOR must be #rrggbb' ;;
        esac
    fi
    harness_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd) || fail 'cannot locate frame_color.py'
fi
case $duration in ''|*[!0-9]*) fail 'SECONDS must be a positive integer';; esac
[ "$duration" -gt 0 ] 2>/dev/null || fail 'SECONDS must be a positive integer in range'
[ -f "$1" ] && [ -r "$1" ] || fail 'ISO must be a readable regular file'
case $1 in /*) iso=$1;; *) iso=$PWD/$1;; esac
[ -n "$2" ] || fail 'OUTDIR must be a directory path'
case $2 in /*) out=$2;; *) out=$PWD/$2;; esac
mkdir -p "$out" || fail 'cannot create OUTDIR'
command -v qemu-system-x86_64 >/dev/null || fail 'qemu-system-x86_64 missing'
command -v python3 >/dev/null || fail 'python3 missing'
# OVMF_DIR overrides Debian's firmware folder (tests point it at stub files).
ovmf_dir=${OVMF_DIR:-/usr/share/OVMF}
for suffix in _4M ''; do
    code=$ovmf_dir/OVMF_CODE${suffix}.fd
    vars=$ovmf_dir/OVMF_VARS${suffix}.fd
    if [ -r "$code" ] && [ -r "$vars" ]; then firmware=$code; break; fi
done
[ "$firmware" != none ] || fail "no readable OVMF CODE/VARS pair in $ovmf_dir"

tmp=$(mktemp -d /tmp/vesper-boot.XXXXXXXX) || fail 'cannot create temporary directory'
cd "$tmp" || fail 'cannot enter temporary directory'
cp "$vars" vars.fd && chmod u+w vars.fd || fail 'cannot prepare writable firmware variables'
# Simple relative names also avoid QEMU option and HMP quoting of user paths.
ln -s "$iso" live.iso && ln -s "$out" artifacts || fail 'cannot link ISO or OUTDIR'
# The guest's steps, with a word only this run knows.
nonce=$(python3 -I -c 'import secrets; print(secrets.token_hex(6))') || fail 'cannot generate a nonce'
: >steps.sh
if [ -n "$expect_color" ]; then
    { echo "nonce=$nonce" && cat "$harness_dir/guest-steps.sh"; } >steps.sh || fail 'cannot prepare guest-steps.sh'
fi
if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    accel=kvm
    set -- -enable-kvm -cpu host
else
    accel=tcg
    printf '%s\n' 'boot-smoke: warning: /dev/kvm unavailable, using TCG' >&2
    set -- -accel tcg
fi

qemu-system-x86_64 "$@" -machine q35 -m 4096 -smp 2 \
    -drive "if=pflash,format=raw,readonly=on,file=$firmware" \
    -drive if=pflash,format=raw,file=vars.fd -cdrom live.iso -boot order=d \
    -vga none -device virtio-vga,xres=1280,yres=800 -device virtio-keyboard-pci -display none -no-reboot \
    -netdev user,id=net0,restrict=on -device virtio-net-pci,netdev=net0,romfile= \
    -monitor unix:monitor.sock,server=on,wait=off -serial file:artifacts/serial.log -serial file:probe.log \
    -serial file:artifacts/boot-profile.txt -fw_cfg name=opt/org.vesper.boot-profile,string=1 \
    -fw_cfg name=opt/org.vesper.boot-steps,file=steps.sh \
    -smbios type=11,value=io.systemd.credential:vesper.boot-profile=1 \
    </dev/null > /dev/null 2>artifacts/qemu.log &
pid=$!
start=$(date +%s)
qemu_start=$start

# Keys go to the virtio keyboard once the guest has loaded its driver, and to the PS/2 one
# before. PS/2 holds 16 bytes, about 6 keys, and drops the rest when a busy machine stalls
# for a moment (it lost 9 in a row in CI); virtio holds 64 events.

# Each HMP connection consumes the greeting before sending its command. The
# next prompt marks completion of screendump, even for a slow software guest.
monitor_raw() {
    remaining=0
    if [ -n "$ui_deadline" ]; then
        remaining=$((ui_deadline - $(date +%s)))
        [ "$remaining" -gt 0 ] || fail 'UI checks exceeded their deadline'
    fi
    python3 - "$1" "$pid" "$remaining" <<'PY'
import os
import socket
import sys
import time

command, pid, budget = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
expires = time.monotonic() + budget if budget else float("inf")

def prompt(sock, deadline):
    tail = b""
    while not tail.endswith(b"\n(qemu) "):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("timed out waiting for HMP prompt")
        sock.settimeout(remaining)
        chunk = sock.recv(4096)
        if not chunk:
            raise ConnectionError("monitor closed")
        tail = (tail + chunk)[-32:]

def send(command):
    deadline = min(time.monotonic() + 10, expires)
    with socket.socket(socket.AF_UNIX) as sock:
        while True:
            try:
                sock.connect("monitor.sock")
                break
            except (FileNotFoundError, ConnectionRefusedError):
                os.kill(pid, 0)
                if time.monotonic() >= deadline:
                    raise TimeoutError("monitor socket unavailable")
                time.sleep(0.1)
        prompt(sock, deadline)
        sock.sendall(command.encode("ascii") + b"\n")
        if command != "quit":
            prompt(sock, deadline)

try:
    if command.startswith("type "):
        keys = {" ": "spc", "-": "minus", "'": "apostrophe", ".": "dot",
                "/": "slash", "_": "shift-minus", "~": "shift-grave_accent", ">": "shift-dot",
                "&": "shift-7", "|": "shift-backslash", ";": "semicolon", "=": "equal",
                "*": "shift-8", "(": "shift-9", ")": "shift-0", '"': "shift-apostrophe"}
        for char in command[5:]:
            if char.isupper():
                key = "shift-" + char.lower()
            elif char.islower() or char.isdigit():
                key = char
            else:
                key = keys[char]
            send(f"sendkey {key} 20")
            time.sleep(0.04)  # Release each key, including Shift, before the next.
    else:
        send(command)
except OSError as error:
    sys.exit(f"HMP: {error}")
PY
}

check_alive() {
    alive && return
    if [ "$shots" -eq 0 ]; then fail 'QEMU exited during startup (see qemu.log)'; fi
    fail 'QEMU exited early (see qemu.log and serial.log)'
}

capture() {
    check_alive
    monitor_raw 'screendump frame.png -f png' || {
        check_alive
        fail 'monitor unreachable or screendump did not complete'
    }
    # QEMU may return a prompt after an error. Require a fresh PNG each time.
    signature=$(od -An -N8 -tx1 frame.png 2>/dev/null | tr -d ' \n')
    [ "$signature" = 89504e470d0a1a0a ] || fail 'screendump produced no PNG'
    mv -f frame.png "artifacts/$1" || fail 'cannot save screenshot'
    shots=$((shots + 1))
    measure_light=
    case $1 in
        final.png|baseline.png) measure_light=yes ;;
        shot-*) if [ "$duration" -ge 420 ] && [ -z "$ui_running" ]; then measure_light=yes; fi ;;
    esac
    if [ -n "$expect_color" ] && { [ -z "$desktop_at" ] || [ -n "$measure_light" ]; }; then
        fraction=$(python3 -I "$harness_dir/frame_color.py" "artifacts/$1" "$expect_color") ||
            fail "cannot measure desktop color in $1"
        if [ -n "$measure_light" ]; then
            final_fraction=$fraction
            final_bar=$(python3 -I "$harness_dir/frame_color.py" "artifacts/$1" "$expect_color" 4 28) ||
                fail "cannot measure the top bar in $1"
        fi
        if [ -n "$desktop_at" ]; then
            :
        elif LC_ALL=C awk -v f="$fraction" 'BEGIN { exit !(f >= 0.10) }'; then
            desktop_at=$2
        elif LC_ALL=C awk -v f="$fraction" -v best="$best_fraction" 'BEGIN { exit !(f > best) }'; then
            best_fraction=$fraction
            best_shot=$1
        fi
    fi
}

# Keep the original 30 s cadence while the UI checks are using the monitor.
# Screenshot commands use monitor_raw so scheduled captures cannot recurse.
capture_due() {
    while [ "$next" -le "$duration" ] && [ "$(( $(date +%s) - start ))" -ge "$next" ]; do
        capture "$(printf 'shot-%04ds.png' "$next")" "$next"
        next=$((next + 30))
    done
}

monitor() {
    if [ -n "$ui_running" ]; then capture_due; fi
    monitor_raw "$1"
}

check_final() {
    reference=$(printf 'shot-%04ds.png' "$1")
    cmp -s artifacts/final.png "artifacts/$reference" &&
        fail "screen stuck: final frame matches the $1 s frame"
    [ "$?" -eq 1 ] || fail 'cannot compare screenshots'
}

light_visible() {
    LC_ALL=C awk -v f="$final_fraction" -v bar="$final_bar" 'BEGIN { exit !(f >= 0.10 && bar < 0.99) }'
}

check_light_frame() {
    LC_ALL=C awk -v f="$final_fraction" 'BEGIN { exit !(f >= 0.10) }' ||
        fail "desktop lost: reached at ${desktop_at}s, but final.png has fraction $final_fraction near $expect_color (lock screen or display off?)"
    LC_ALL=C awk -v f="$final_bar" 'BEGIN { exit !(f < 0.99) }' ||
        fail "desktop lost: final.png top bar rows are $final_bar bare sky (idle lock screen?)"
}

ui_sleep() {
    if [ -n "$ui_deadline" ] && [ "$(( $(date +%s) + $1 ))" -ge "$ui_deadline" ]; then
        fail 'UI checks exceeded their deadline'
    fi
    if [ -n "$ui_running" ]; then
        sleep_end=$(( $(date +%s) + $1 ))
        until_shot=$((start + next - $(date +%s)))
        if [ "$until_shot" -le "$1" ]; then
            if [ "$until_shot" -gt 0 ]; then sleep "$until_shot"; fi
            capture_due
            remaining_sleep=$((sleep_end - $(date +%s)))
            if [ "$remaining_sleep" -gt 0 ]; then sleep "$remaining_sleep"; fi
            return
        fi
    fi
    sleep "$1"
}

# Wait up to $2 s until the running step says $1: a word on its way, or "ok" at its end. Stops
# at once if the step fails, with $guest_word saying why; on a timeout $guest_word is empty.
# $guest_text is what it added to its word.
# The UART file is in the private workspace, so reusing OUTDIR cannot supply an answer.
step_says() {
    waited=0
    guest_text=
    while :; do
        guest_word=$(awk -v word="$1" -v step=" $step_number $step" '
            { sub(/\r$/, "") }
            $0 == word step { said = 1 }
            index($0, word step ": ") == 1 { said = 1; print substr($0, length(word step ": ") + 1); exit }
            index($0, "failed" step ": ") == 1 { failed = 1; print substr($0, length("failed" step ": ") + 1) }
            END { exit said ? 0 : failed ? 2 : 1 }' probe.log)
        case $? in
            0) guest_text=$guest_word; guest_word=; return ;;
            2) return 1 ;;
        esac
        check_alive
        [ "$waited" -lt "$2" ] || return 1
        ui_sleep 1
        waited=$((waited + 1))
    done
}

# Start step $1 of guest-steps.sh by typing its line into KRunner. A key lost while it is typed
# means that nothing starts: with no "begin" from the guest, type it again, three times at
# most. A step that did begin ignores its line when it comes again, so none runs twice.
# The try's number at the end tells the guest to close what the garbled line may have opened.
start_step() {
    step=$1
    step_number=$((step_number + 1))
    for try in 1 2 3; do
        line="sh /tmp/v $step_number $step"
        if [ "$try" -gt 1 ]; then
            line="$line $try"
            monitor 'sendkey esc' || fail 'sendkey failed'  # Alt+F2 toggles KRunner: close one left open.
            ui_sleep 1
        fi
        # Only root can read fw_cfg: /sys/firmware/qemu_fw_cfg/by_name/opt/org.vesper.boot-steps/raw,
        # in fewer keys.
        if [ "$step_number" -eq 1 ]; then
            line="sh -c 'sudo -n install /sys/f*/q*/by_name/opt/*steps/raw /tmp/v;$line'"
        fi
        monitor 'sendkey alt-f2' || fail 'sendkey failed'
        ui_sleep 2
        monitor 'sendkey ctrl-a' || fail 'sendkey failed'
        monitor "type $line" || fail 'could not type into KRunner'
        ui_sleep 2  # Let KRunner update the selected command before Enter.
        monitor 'sendkey ret' || fail 'sendkey failed'
        if step_says begin 15; then return; fi
        shot=step-$step_number-$step-$try.png
        capture "$shot" 0
        if [ "$try" -lt 3 ]; then
            echo "::warning::the guest did not start \"$step\" within 15s: typing its line again ($shot)"
        fi
    done
    fail "the guest never started \"$step\": its line was typed into KRunner three times (step-$step_number-$step-*.png)"
}

# What the guest knows about the step that failed: its output, the services and the journal.
# A step still running can't say: ask with another one, also when the run's time is up. If that
# fails too, keep all that the guest said. In subshells, as a failure here must not replace the
# real one.
guest_report() (
    ui_deadline=
    if [ -z "$guest_word" ]; then
        ( start_step report && step_says ok 60 ) || :
        step_number=$((step_number + 1))
    fi
    tr -d '\r' <probe.log | sed -n "s/^$step_number| //p" >artifacts/guest-report.log
    [ -s artifacts/guest-report.log ] || tr -d '\r' <probe.log >artifacts/guest-report.log
    { echo '--- the guest reported (guest-report.log):'; cat artifacts/guest-report.log; echo '---'; } >&2
)

# End the run: $1 is what the test saw, then what the guest says about it.
step_failed() {
    rm -f artifacts/guest-report.log
    guest_report || :
    report=
    if [ -s artifacts/guest-report.log ]; then report=' (guest-report.log)'; fi
    fail "$1${guest_word:+. The guest says: $guest_word}$report"
}

# Whether part of the screen in frame $1 differs from Welcome's first page
# (welcome-live.png) in at least $3 of its pixels: --middle, where Welcome is, or
# --beside, left of it (frame_color.py). From CI's frames at 1280x800, with the logo as it
# is now: the next page changes 7% of the middle and nothing beside it, a focus ring 0.5%
# of the middle; the main button 4%, when KDE fades it because another window has the
# focus; the installer, which is wider, 15% of the middle (11% while it is still blank)
# and 30% beside it (more where windows have shadows); the empty desktop at most 10%
# beside it, where Welcome's shadow was.
area_changed() {
    area_change=$(python3 -I "$harness_dir/frame_color.py" --diff artifacts/welcome-live.png \
        "artifacts/$1" "$2") || fail "cannot compare $1 and welcome-live.png"
    LC_ALL=C awk -v f="$area_change" -v min="$3" 'BEGIN { exit !(f >= min) }'
}

# The installer is there (beside Welcome) and above Welcome (in the middle, by more than
# Welcome's faded button: an installer with the focus may still be behind it).
installer_shown() {
    area_changed welcome-installer.png --beside 0.2 || { where='beside Welcome, less than the 20% its step list changes'; return 1; }
    area_changed welcome-installer.png --middle 0.08 || { where='of the middle: it is behind Welcome'; return 1; }
}

# Press $1 (Alt+Right or Alt+Left) until frame $2 shows Welcome's $3 page: next or first.
# Either way the page's heading has the focus afterwards. Pressing it once more changes
# nothing, as there are only two pages.
turn_page() {
    for _ in 1 2; do
        monitor "sendkey $1" || fail 'sendkey failed'
        ui_sleep 2
        capture "$2" 0
        if area_changed "$2" --middle 0.01; then page=next; else page=first; fi
        [ "$page" != "$3" ] || return 0
    done
    return 1
}

press_keys() {
    for key in "$@"; do monitor "sendkey $key" || fail 'sendkey failed'; done
}

# The live session's Welcome window, from login to closing it. See the top of this file.
check_welcome() {
    waited=0
    until tr -d '\r' <artifacts/boot-profile.txt 2>/dev/null | grep -qx 'welcome: shown'; do
        check_alive
        [ "$waited" -lt 90 ] || {
            capture welcome-missing.png 0
            fail 'Welcome did not open at login within 90s of the desktop (boot-profile.txt, section welcome; welcome-missing.png)'
        }
        ui_sleep 1
        waited=$((waited + 1))
    done
    tr -d '\r' <artifacts/boot-profile.txt | grep -q '^welcome: .*Main\.qml -- --live --installer' ||
        fail 'Welcome did not open with the live pages and the installer (boot-profile.txt, section welcome)'
    ui_sleep 2
    capture welcome-live.png 0
    turn_page alt-right welcome-network.png next ||
        fail 'Welcome does not have the keyboard at login: Alt+Right did not turn its page (welcome-network.png)'
    turn_page alt-left welcome-back.png first ||
        fail 'Alt+Left did not bring back the first page of Welcome (welcome-back.png)'

    start_step welcome
    step_says single 40 || step_failed 'starting Welcome again did not leave exactly one window'
    ui_sleep 2  # KRunner closes, and Welcome has the focus again.
    started=
    for attempt in 1 2; do
        # Start over from the first page's heading. These may fail: a slow installer could
        # be opening by now.
        if [ "$attempt" = 2 ]; then
            echo '::warning::Install Vesper needed a second try (welcome-installer-1.png)'
            capture welcome-installer-1.png 0
            turn_page alt-right welcome-network.png next || :
            turn_page alt-left welcome-back.png first || :
        fi
        press_keys tab ret
        if step_says installer 25; then
            started=yes
            break
        fi
    done
    waited=0
    until capture welcome-installer.png 0; [ -n "$started" ] && installer_shown; do
        [ -n "$started" ] || step_failed 'Install Vesper in Welcome did not start the installer (welcome-installer.png)'
        [ "$waited" -lt 40 ] || fail "the installer did not show over Welcome within 40s: welcome-installer.png differs from welcome-live.png in $area_change $where"
        ui_sleep 1
        waited=$((waited + 1))
    done
    step_says ok 45 || step_failed 'the window over Welcome is not the installer (welcome-installer.png)'
    start_step endinstaller
    step_says ok 30 || step_failed 'the installer did not end, or vesper-install did not clean up after it'
    ui_sleep 2

    finished=
    for attempt in 1 2; do
        if [ "$attempt" = 1 ]; then
            press_keys tab ret  # From "Install Vesper" to "Try it first".
        else
            # A lost key may have opened the installer again or the network settings.
            echo '::warning::closing Welcome needed a second try (welcome-tried.png)'
            start_step reopen
            step_says ok 30 || :
            ui_sleep 2
            # From the first page's heading, the same button again.
            press_keys alt-right alt-left tab tab ret
        fi
        ui_sleep 2
        capture welcome-tried.png 0
        area_changed welcome-tried.png --middle 0.01 || continue  # "Try it first" didn't move on.
        # The same window must still be there: only the next button may close it.
        start_step finish
        step_says open 20 || continue
        press_keys tab ret  # "Start using Vesper".
        if step_says ok 40; then  # The guest gives up sooner, and says why.
            finished=yes
            break
        fi
    done
    [ -n "$finished" ] || {
        capture welcome-open.png 0
        step_failed 'Welcome did not close with Try it first and Start using Vesper (welcome-open.png)'
    }
    # The empty desktop, which every later check compares with.
    for attempt in 1 2 3; do
        ui_sleep 3
        capture baseline.png "$elapsed"
        if light_visible; then
            [ "$duration" -lt 420 ] || LC_ALL=C awk -v bar="$final_bar" 'BEGIN { exit !(bar >= 0.8) }' ||
                fail "the top bar has a background: only $final_bar of its rows in baseline.png is bare sky"
            light_baseline=baseline.png
            return
        fi
    done
    fail "the desktop did not come back after Welcome closed: baseline.png has fraction $final_fraction near $expect_color"
}

capture shot-0000s.png 0
next=30
while :; do
    check_alive
    elapsed=$(( $(date +%s) - start ))
    if [ "$elapsed" -ge "$next" ] && [ "$next" -le "$duration" ]; then
        capture "$(printf 'shot-%04ds.png' "$next")" "$next"
        next=$((next + 30))
        if [ "$duration" -ge 420 ] && [ -n "$expect_color" ] && light_visible; then
            ui_deadline=$((start + duration + 180))
            ui_running=yes
            check_welcome
            break
        fi
    elif [ "$elapsed" -ge "$duration" ]; then
        break
    else
        sleep 1
    fi
done
if [ "$light_baseline" = final.png ]; then capture final.png "$elapsed"; fi
if [ -n "$expect_color" ]; then
    [ -n "$desktop_at" ] ||
        fail "desktop not reached: no frame has >=10% pixels near $expect_color (best fraction $best_fraction at $best_shot)"
    check_light_frame
    if [ "$duration" -ge 420 ] && [ "$light_baseline" = final.png ]; then
        fail 'desktop did not settle in time for UI checks'
    fi
    if [ "$light_baseline" = final.png ]; then
        ui_running=yes
        check_welcome
    fi
    reason="pass, desktop reached at ${desktop_at}s and still showing at the end, Welcome opened at login and started the installer"
else
    check_final 0
    if [ "$next" -gt 30 ] && [ "$duration" -ge 60 ]; then check_final 30; fi
    reason=pass
fi

# Type text through HMP sendkey, one key per call (US layout, the characters below).
type_text() {
    text=$1
    while [ -n "$text" ]; do
        rest=${text#?}
        char=${text%"$rest"}
        text=$rest
        case $char in
            [a-z0-9]) key=$char ;;
            -) key=minus ;;
            ' ') key=spc ;;
            *) fail "cannot type '$char'" ;;
        esac
        monitor "sendkey $key" || fail 'sendkey failed'
    done
}

# Measure each transition from its keypress, including screenshot processing time.
wait_launcher() {
    phase=$1
    limit=$2
    shot=$3
    color=${4:-$expect_color}
    while :; do
        capture "$shot" 0
        fraction=$(python3 -I "$harness_dir/frame_color.py" "artifacts/$shot" "$color") ||
            fail "cannot measure $color in $shot"
        launcher_elapsed=$(( $(date +%s) - launcher_start ))
        [ "$launcher_elapsed" -le "$limit" ] || return 1
        if LC_ALL=C awk -v f="$fraction" -v base="$final_fraction" -v phase="$phase" \
            'BEGIN {
                if (phase == "open") exit !(f < base / 2)
                if (phase == "launched") exit !(f >= 0.08)
                # Allow roundoff at the exact 90% boundary.
                exit !(f + 1e-12 >= 0.9 * base)
            }'; then
            return 0
        fi
        [ "$launcher_elapsed" -lt "$limit" ] || return 1
        ui_sleep 1
    done
}

# Close the app that has the keyboard: $1 names the screenshots, $2 is the guest's word that it
# is closed.
close_app() {
    ui_sleep 2  # It draws itself.
    capture "$1.png" 0
    monitor 'sendkey alt-f4' || fail 'sendkey failed'
    launcher_start=$(date +%s)
    step_says "$2" 20 || step_failed "Alt+F4 did not close the app ($1.png)"
    wait_launcher closed 20 "$1-closed.png" || fail "desktop did not recover within 20s after closing the app ($1-closed.png)"
}

if [ -n "$expect_color" ]; then
    launcher_start=$(date +%s)
    monitor 'sendkey meta_l' || fail 'sendkey failed'
    wait_launcher open 30 launcher.png ||
        fail "launcher did not open within 30s: launcher.png fraction $fraction never fell below half of $final_fraction"
    open_at=$launcher_elapsed
    type_text konsole
    ui_sleep 8
    capture launcher-search.png 0
    search_fraction=$(python3 -I "$harness_dir/frame_color.py" artifacts/launcher-search.png "$expect_color") ||
        fail 'cannot measure desktop color in launcher-search.png'
    LC_ALL=C awk -v f="$search_fraction" -v base="$final_fraction" 'BEGIN { exit !(f < base / 2) }' ||
        fail "launcher dismissed while typing: launcher-search.png fraction $search_fraction"
    # Typing hides the app grid (results replace it), a large part of the screen; the
    # typed text alone is well under 1%. No change: the keys never reached the field.
    search_change=$(python3 -I "$harness_dir/frame_color.py" --diff artifacts/launcher.png \
        artifacts/launcher-search.png) || fail 'cannot compare launcher.png and launcher-search.png'
    LC_ALL=C awk -v f="$search_change" 'BEGIN { exit !(f >= 0.02) }' ||
        fail "typing did not change the launcher: launcher-search.png differs from launcher.png in $search_change of pixels (search field without keyboard focus?)"
    launcher_start=$(date +%s)
    monitor 'sendkey esc' || fail 'sendkey failed'
    wait_launcher closed 20 launcher-closed.png ||
        fail "launcher did not close within 20s: launcher-closed.png fraction $fraction did not recover to 90% of $final_fraction"
    reason="$reason, launcher opened after ${open_at}s and closed after ${launcher_elapsed}s"

    start_step apps
    step_says panels 20 || step_failed "the top bar or the dock is not Vesper's"
    ui_sleep 2  # KRunner closes.
    # Twice, as a key can be lost while the name is typed.
    for attempt in 1 2; do
        if [ "$attempt" = 2 ]; then
            echo '::warning::launching Konsole needed a second try (launcher-typed-1.png, launcher-launched-1.png)'
            cp artifacts/launcher-typed.png artifacts/launcher-typed-1.png
            cp artifacts/launcher-launched.png artifacts/launcher-launched-1.png
            monitor 'sendkey esc' || fail 'sendkey failed'  # The launcher, left open.
            ui_sleep 3
        fi
        launcher_start=$(date +%s)
        monitor 'sendkey meta_l' || fail 'sendkey failed'
        wait_launcher open 30 launcher-reopened.png ||
            fail "launcher did not reopen within 30s: launcher-reopened.png fraction $fraction never fell below half of $final_fraction"
        type_text konsole
        ui_sleep 8
        capture launcher-typed.png 0
        launcher_start=$(date +%s)
        monitor 'sendkey ret' || fail 'sendkey failed'
        if wait_launcher launched 30 launcher-launched.png '#232627'; then break; fi
        [ "$attempt" = 1 ] ||
            fail "launcher did not launch Konsole within 30s, twice: launcher-launched.png fraction $fraction near #232627 was below 8%"
    done
    reason="$reason, Konsole launched after ${launcher_elapsed}s"
    step_says konsole 20 || step_failed 'searching for Konsole opened another app (launcher-launched.png)'

    for attempt in 1 2; do
        if [ "$attempt" = 2 ]; then
            echo '::warning::closing Konsole needed a second try (launcher-after-1.png)'
            cp artifacts/launcher-after.png artifacts/launcher-after-1.png
        fi
        type_text exit
        launcher_start=$(date +%s)
        monitor 'sendkey ret' || fail 'sendkey failed'
        if wait_launcher closed 20 launcher-after.png; then break; fi
        [ "$attempt" = 1 ] ||
            fail "desktop did not recover within 20s after Konsole exited, twice: launcher-after.png fraction $fraction did not recover to 90% of $final_fraction"
    done
    step_says konsoleclosed 20 || step_failed 'Konsole did not close (launcher-after.png)'

    monitor 'sendkey meta_l-1' || fail 'sendkey failed'
    step_says dock 30 || {
        capture dock-app.png 0
        step_failed "Meta+1 did not open the dock's first app, the file manager (dock-app.png)"
    }
    close_app dock-app dockclosed

    launcher_start=$(date +%s)
    monitor 'sendkey meta_l' || fail 'sendkey failed'
    wait_launcher open 30 launcher-grid.png || fail 'launcher did not open for its app grid within 30s (launcher-grid.png)'
    ui_sleep 1
    capture launcher-grid.png 0
    # Twice, if the key is lost. (Never once it worked: the next category is another one.)
    for attempt in 1 2; do
        monitor 'sendkey tab' || fail 'sendkey failed'
        ui_sleep 2
        capture launcher-category.png 0
        category_change=$(python3 -I "$harness_dir/frame_color.py" --diff artifacts/launcher-grid.png \
            artifacts/launcher-category.png) || fail 'cannot compare launcher-grid.png and launcher-category.png'
        if LC_ALL=C awk -v f="$category_change" 'BEGIN { exit !(f >= 0.02) }'; then break; fi
        [ "$attempt" = 1 ] ||
            fail "Tab did not choose a category in the launcher: launcher-category.png differs from launcher-grid.png in $category_change of pixels"
        echo '::warning::choosing a category in the launcher needed a second try'
    done
    monitor 'sendkey ret' || fail 'sendkey failed'
    step_says grid 45 || {
        capture grid-app.png 0
        step_failed "Enter in the launcher's grid did not open an app of the category (launcher-category.png, grid-app.png)"
    }
    grid_app=$guest_text
    close_app grid-app ok
    reason="$reason, dock and app grid opened apps ($grid_app)"
fi

# Wait up to $2 s for a window over the desktop: $1 differs from the light baseline in
# at least 5% of pixels.
wait_window() {
    waited=0
    while :; do
        capture "$1" 0
        window_change=$(python3 -I "$harness_dir/frame_color.py" --diff "artifacts/$light_baseline" \
            "artifacts/$1") || fail "cannot compare $1 and the desktop"
        LC_ALL=C awk -v f="$window_change" 'BEGIN { exit !(f >= 0.05) }' && return 0
        [ "$waited" -lt "$2" ] || return 1
        ui_sleep 1
        waited=$((waited + 1))
    done
}

# Press the File Search page's switch button by keyboard, then close Settings: $1 is the step
# that opens it (vesper or baloo: what to switch to) and names the screenshots. Settings opens
# with its search field focused; "file search" and Enter open the page with Back focused.
# Once the guest says that the page has read which search is in use, Tab moves from Back to
# the switch button ("Use Vesper's Search" with Baloo in use, "Use Baloo" with Vesper's),
# and Space presses it.
switch_file_search() {
    start_step "$1"
    ui_sleep 2  # KRunner closes.
    wait_window "settings-$1.png" 60 ||
        step_failed "Vesper Settings did not open within 60s (settings-$1.png)"
    ui_sleep 3
    for attempt in 1 2; do
        if [ "$attempt" = 2 ]; then
            echo "::warning::opening the File Search page needed a second try (filesearch-$1-1.png)"
            capture "filesearch-$1-1.png" 0
            monitor 'sendkey ctrl-a' || fail 'sendkey failed'  # What the field holds.
        fi
        type_text 'file search'
        ui_sleep 1
        monitor 'sendkey ret' || fail 'sendkey failed'
        if step_says page 30; then break; fi
        [ "$attempt" = 1 ] && [ -z "$guest_word" ] || {
            capture "filesearch-$1.png" 0
            step_failed "the File Search page did not open or did not read which search is in use within 30s, twice (filesearch-$1.png)"
        }
    done
    ui_sleep 2  # The page shows what it read.
    capture "filesearch-$1.png" 0
    monitor 'sendkey tab' || fail 'sendkey failed'
    monitor 'sendkey spc' || fail 'sendkey failed'
    ui_sleep 10  # The switch, and the service starting or stopping.
    capture "filesearch-$1-done.png" 0
    monitor 'sendkey alt-f4' || fail 'sendkey failed'
    launcher_start=$(date +%s)
    wait_launcher closed 20 "settings-$1-closed.png" ||
        fail "desktop did not recover within 20s after closing Vesper Settings (settings-$1-closed.png)"
}

# Open a file from the launcher by its name or a word in its text, $2, while step $1 watches
# which search opens it.
# Fails, with $probe_miss saying why, if no window shows it or the other search did.
open_probe_file() {
    frames=file-${1#open}  # The screenshots' names: file-vesper-..., file-text-..., file-baloo-...
    start_step "$1"
    step_says watching 20 || step_failed 'file probe failed: nothing watches which search opens the file'
    ui_sleep 1  # KRunner closes.
    launcher_start=$(date +%s)
    monitor 'sendkey meta_l' || fail 'sendkey failed'
    wait_launcher open 20 "$frames-launcher.png" || fail 'file probe launcher did not open'
    # An editor left open by a first try looks like the launcher to that check.
    if [ "$attempt" = 2 ]; then ui_sleep 3; fi
    monitor "type $2" || fail 'could not type probe filename'
    ui_sleep 5
    capture "$frames-results.png" 0
    monitor 'sendkey ret' || fail 'sendkey failed'
    probe_miss="the launcher did not open the file from the search in use ($frames-results.png)"
    step_says ok 40 || { capture "$frames-opened.png" 0; return 1; }
    ui_sleep 4  # The editor loads the file.
    capture "$frames-opened.png" 0
    editor_change=$(python3 -I "$harness_dir/frame_color.py" --diff "artifacts/$light_baseline" \
        "artifacts/$frames-opened.png") || fail 'cannot compare editor and desktop frames'
    probe_miss="editor frame differs from desktop in only $editor_change of pixels ($frames-opened.png)"
    LC_ALL=C awk -v f="$editor_change" 'BEGIN { exit !(f >= 0.05) }'
}

# Even a plausible application screenshot cannot identify its document: replace its text,
# save, and have the guest look for that text in the file.
edit_probe_file() {
    probe_miss="the launcher did not find the file ($frames-results.png), or the opened editor did not save the challenge to it"
    monitor 'sendkey ctrl-a' || fail 'sendkey failed'
    monitor "type edited-$nonce" || fail 'could not type probe challenge'
    monitor 'sendkey ctrl-s' || fail 'sendkey failed'
    ui_sleep 1
    start_step saved
    step_says ok 25
}

# Open the file found by $1 with step $2 watching, run $3 (if given) on it, and close the
# editor. Twice: a shared build machine can freeze for a second, longer than any keyboard buffer
# lasts, and the name or the text comes out garbled. A text may also take longer than the 30 ms
# that a search waits for it. A launcher that really can't find
# the file fails both times. A first miss is shown as a warning.
probe_file() {
    opened=
    for attempt in 1 2; do
        if [ "$attempt" = 2 ]; then
            echo "::warning::the file check needed a second try ($frames-results-1.png shows what was typed)"
            cp "artifacts/$frames-results.png" "artifacts/$frames-results-1.png"
            monitor 'sendkey esc' || fail 'sendkey failed'  # A launcher or KRunner left open.
            ui_sleep 1
        fi
        if open_probe_file "$2" "$1" && ${3:-:}; then
            opened=yes
            break
        fi
    done
    [ -n "$opened" ] || step_failed "file probe failed: $probe_miss"
    monitor 'sendkey alt-f4' || fail 'sendkey failed'
    launcher_start=$(date +%s)
    wait_launcher closed 20 "$frames-after.png" || fail 'file probe desktop did not recover after closing editor'
}

if [ -n "$expect_color" ]; then
    # The step was started before the switch, while Baloo is in use, so typing its line in
    # KRunner could not start Vesper's search; and nothing is typed until it has checked the service.
    switch_file_search vesper
    step_says ok 60 ||
        step_failed 'switch failed: after the File Search page switched, vesper-search.service was not enabled and running (checked before any search)'
    start_step newfile
    step_says ok 40 ||
        step_failed 'file probe setup failed: the File Search page did not switch to vesper, or the guest did not create the file'
    ui_sleep 5
    probe_file "vesperprobe-$nonce.txt" openvesper edit_probe_file
    reason="$reason, indexed file opened and saved"
    start_step texts
    step_says ok 90 || step_failed 'search inside documents failed: the guest did not find a file by its text'
    probe_file sunscreen opentext
    reason="$reason, file found by its text, in the launcher too"

    switch_file_search baloo
    # Vesper's runner is off now, so typing this in KRunner can't start the service.
    step_says ok 10 || step_failed 'the guest did not finish after the File Search page opened'
    start_step isbaloo
    step_says ok 60 ||
        step_failed 'switch back failed: the File Search page did not switch to baloo, or vesper-search.service is still enabled or running, or the text of documents is still there'
    # The launcher itself must have changed back, not only the settings.
    probe_file "balooprobe-$nonce.txt" openbaloo
    reason="$reason, switched in Settings and back"
fi

if [ -n "$dark_color" ]; then
    switch_start=$(date +%s)
    start_step dark
    step_says ok 60 || step_failed 'dark mode not reached: vesper-appearance did not finish'
    waited=0
    while [ "$waited" -lt 90 ]; do
        ui_sleep 5
        waited=$((waited + 5))
        capture dark.png 0
        dark_fraction=$(python3 -I "$harness_dir/frame_color.py" artifacts/dark.png "$dark_color") ||
            fail 'cannot measure dark color in dark.png'
        if LC_ALL=C awk -v f="$dark_fraction" 'BEGIN { exit !(f >= 0.10) }'; then
            dark_at=$(( $(date +%s) - switch_start ))
            break
        fi
    done
    [ -n "$dark_at" ] ||
        step_failed "dark mode not reached: dark.png has fraction $dark_fraction near $dark_color 90s after vesper-appearance finished"
    reason="$reason, dark mode after ${dark_at}s"
fi

if [ -n "$ui_deadline" ]; then
    if [ -n "$dark_color" ]; then
        start_step light
        step_says ok 60 || step_failed 'light mode did not come back: vesper-appearance did not finish'
        launcher_start=$(date +%s)
        wait_launcher closed 30 light-restored.png || fail 'light desktop did not return after dark-mode check'
    fi
    [ "$(date +%s)" -le "$ui_deadline" ] || fail 'UI checks exceeded their deadline'
    ui_deadline=
    while [ "$(( $(date +%s) - start ))" -lt "$duration" ]; do
        check_alive
        capture_due
        sleep 1
    done
    capture_due
    elapsed=$(( $(date +%s) - start ))
    capture final.png "$elapsed"
    check_light_frame
fi

check_alive
monitor quit || fail 'could not quit QEMU through monitor'
start=  # Exclude the shutdown grace period from the measured boot duration.
grace=0
while alive && [ "$grace" -lt 10 ]; do
    sleep 1
    grace=$((grace + 1))
done
if alive; then kill -KILL "$pid" 2>/dev/null || :; fi
wait "$pid" 2>/dev/null || :
pid=
exit 0
