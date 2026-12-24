#!/bin/sh
# Usage: tests/boot/boot-smoke.sh ISO OUTDIR [SECONDS [EXPECT_COLOR [DARK_COLOR]]]
# QEMU must stay up for the full duration. With EXPECT_COLOR (#rrggbb), any
# captured frame with >=10% of pixels within 6 per RGB channel qualifies, and
# final.png must qualify too and show the top bar: in its rows 4..27 (the 32 px
# bar) under half the pixels may be bare sky. An idle lock screen shows only the
# wallpaper there, a blank display no sky at all.
# With EXPECT_COLOR, Welcome to Vesper comes first: it opens at login in the live session,
# over the desktop the other checks measure. The guest's boot report says when it was drawn
# and in which mode. Alt+Right and Alt+Left must turn its page (keys reach it at login). One
# KRunner command arms an observer for the installer and starts Welcome again, which must not
# open a second window. Tab and Enter on "Install Vesper" must start calamares and show it
# over Welcome (the screen changes beside Welcome and where Welcome is). The guest ends calamares and waits until
# vesper-install has cleaned up; then Tab and Enter on "Try it first", and Tab and Enter on
# "Start using Vesper" must close Welcome, and only then is baseline.png taken: the empty desktop.
# With EXPECT_COLOR the launcher must dim the desktop, typing "konsole" must change at
# least 2% of the screen (the grid gives way to results), and Escape must restore the
# desktop to 90% of its original sky fraction. Reopen it, launch Konsole (>=8%
# Breeze background), then exit the shell and check desktop recovery again.
# Still on the light desktop (so recovery uses the same baseline), turn on the
# Vesper file-search trial the way a user can: one KRunner command removes the
# switch helper's lock file, arms guest-side observers and opens Vesper Settings;
# then type "file search" and Enter (its File Search page, Back focused). Every read
# of the helper creates its lock file again, so the guest reports on the second UART
# once the page has read which search is in use; only then Tab and Space ("Use
# Vesper's Search"), and Alt+F4. A second observer, armed before the switch, waits
# for the switch to finish (it holds that lock) and reports only if
# vesper-search.service is then enabled and running: checked before any search,
# since a search with Vesper's runner on could start the service by itself. The
# guest then confirms the helper's state and creates a fresh text file. After 5 s
# for indexing, search its name with Meta and press Enter. Replace the opened
# document's contents, save, and verify the exact path in the guest. Only the
# successful comparison emits the per-run acknowledgement on a second UART.
# Close the editor and check desktop recovery, then switch back the same way
# ("Use Baloo") and have the guest confirm Baloo and the disabled, stopped unit
# before changing appearance. The
# CI runs (420 s or longer) start these interactions at the first light frame. All interactions share the boot deadline.
# Restore light after the dark check and verify final.png at the requested end.
# Short diagnostic runs keep their initial observation and then exercise the UI.
# With DARK_COLOR too, once those checks pass the harness switches the desktop to dark
# the way a user can: Escape, then Alt+F2 opens KRunner, Ctrl+A clears it, then it types
# "vesper-appearance --mode dark" and Enter. dark.png (polled every 5 s for up to 90 s)
# must reach >=10% of pixels near DARK_COLOR; one retry if the first attempt does not.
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
        [ "$remaining" -gt 0 ] || fail 'UI checks exceeded the boot duration'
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
                "/": "slash", "~": "shift-grave_accent", ">": "shift-dot",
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
    LC_ALL=C awk -v f="$final_fraction" -v bar="$final_bar" 'BEGIN { exit !(f >= 0.10 && bar < 0.5) }'
}

check_light_frame() {
    LC_ALL=C awk -v f="$final_fraction" 'BEGIN { exit !(f >= 0.10) }' ||
        fail "desktop lost: reached at ${desktop_at}s, but final.png has fraction $final_fraction near $expect_color (lock screen or display off?)"
    LC_ALL=C awk -v f="$final_bar" 'BEGIN { exit !(f < 0.5) }' ||
        fail "desktop lost: final.png top bar rows are $final_bar bare sky (idle lock screen?)"
}

ui_sleep() {
    if [ -n "$ui_deadline" ] && [ "$(( $(date +%s) + $1 ))" -ge "$ui_deadline" ]; then
        fail 'UI checks exceeded the boot duration'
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

# KRunner executes the quoted sh command. The fresh UART file lives in the
# private QEMU workspace so reusing the screenshot directory cannot supply a pass.
run_in_guest() {
    monitor 'sendkey alt-f2' || fail 'sendkey failed'
    ui_sleep 2
    monitor 'sendkey ctrl-a' || fail 'sendkey failed'
    monitor "type sh -c '$1'" || fail 'could not type guest command'
    ui_sleep 2  # Let KRunner update the selected command before Enter.
    if [ -n "${2:-}" ]; then capture "$2" 0; fi  # What was typed.
    monitor 'sendkey ret' || fail 'sendkey failed'
}

# Wait up to $2 s (15 by default) for line $1 on the probe UART.
wait_probe_marker() {
    waited=0
    until tr -d '\r' <probe.log | grep -Fxq "$1"; do
        check_alive
        [ "$waited" -lt "${2:-15}" ] || return 1
        ui_sleep 1
        waited=$((waited + 1))
    done
}

# Runs $1 in the guest until it prints marker $2 on the probe UART: a second try for a
# switch that was still finishing.
guest_confirms() {
    run_in_guest "$1"
    wait_probe_marker "$2" && return 0
    run_in_guest "$1"
    wait_probe_marker "$2"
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

    # Two copies of the observer after a retry do no harm.
    guest_confirms "(timeout 300 sh -c \"until pgrep -x calamares; do sleep 1; done\" && echo installer-$nonce | sudo -n tee /dev/ttyS1) & vesper-welcome; pgrep -xc qml6 | grep -qx 1 && echo single-$nonce | sudo -n tee /dev/ttyS1" "single-$nonce" ||
        fail 'starting Welcome again did not leave exactly one window, or the guest did not answer'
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
        if wait_probe_marker "installer-$nonce" 25; then
            started=yes
            break
        fi
    done
    waited=0
    until capture welcome-installer.png 0; [ -n "$started" ] && installer_shown; do
        [ -n "$started" ] || fail 'Install Vesper in Welcome did not start the installer (welcome-installer.png)'
        [ "$waited" -lt 40 ] || fail "the installer did not show over Welcome within 40s: welcome-installer.png differs from welcome-live.png in $area_change $where"
        ui_sleep 1
        waited=$((waited + 1))
    done
    guest_confirms "sudo -n pkill -x calamares; flock -w 10 $install_lock true && echo ended-$nonce | sudo -n tee /dev/ttyS1" "ended-$nonce" ||
        fail 'the installer did not end, or vesper-install did not clean up after it'
    ui_sleep 2

    finished=
    for attempt in 1 2; do
        if [ "$attempt" = 1 ]; then
            press_keys tab ret  # From "Install Vesper" to "Try it first".
        else
            # A lost key may have opened the installer again or the network settings.
            echo '::warning::closing Welcome needed a second try (welcome-tried.png)'
            run_in_guest 'sudo -n pkill -x calamares; pkill -x kcmshell6; vesper-welcome'
            ui_sleep 3
            # From the first page's heading, the same button again.
            press_keys alt-right alt-left tab tab ret
        fi
        ui_sleep 2
        capture welcome-tried.png 0
        area_changed welcome-tried.png --middle 0.01 || continue  # "Try it first" didn't move on.
        press_keys tab ret  # "Start using Vesper".
        ui_sleep 2
        run_in_guest "flock -w 5 $welcome_lock true && echo finished-$nonce | sudo -n tee /dev/ttyS1"
        if wait_probe_marker "finished-$nonce" 10; then
            finished=yes
            break
        fi
    done
    [ -n "$finished" ] || {
        capture welcome-open.png 0
        fail 'Welcome did not close with Try it first and Start using Vesper (welcome-open.png)'
    }
    # The empty desktop, which every later check compares with.
    for attempt in 1 2 3; do
        ui_sleep 3
        capture baseline.png "$elapsed"
        if light_visible; then
            light_baseline=baseline.png
            return
        fi
    done
    fail "the desktop did not come back after Welcome closed: baseline.png has fraction $final_fraction near $expect_color"
}

if [ -n "$expect_color" ]; then
    nonce=$(python3 -I -c 'import secrets; print(secrets.token_hex(6))') || fail 'cannot generate probe name'
    # Held as long as the installer (vesper-install) or Welcome's window is open.
    install_lock='/run/user/*/vesper-install.lock'
    welcome_lock='/run/user/*/vesper-welcome.lock'
fi

capture shot-0000s.png 0
next=30
while :; do
    check_alive
    elapsed=$(( $(date +%s) - start ))
    if [ "$elapsed" -ge "$next" ] && [ "$next" -le "$duration" ]; then
        capture "$(printf 'shot-%04ds.png' "$next")" "$next"
        next=$((next + 30))
        if [ "$duration" -ge 420 ] && [ -n "$expect_color" ] && light_visible; then
            ui_deadline=$((start + duration))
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

    launcher_start=$(date +%s)
    monitor 'sendkey meta_l' || fail 'sendkey failed'
    wait_launcher open 30 launcher-reopened.png ||
        fail "launcher did not reopen within 30s: launcher-reopened.png fraction $fraction never fell below half of $final_fraction"
    type_text konsole
    ui_sleep 8
    launcher_start=$(date +%s)
    monitor 'sendkey ret' || fail 'sendkey failed'
    wait_launcher launched 30 launcher-launched.png '#232627' ||
        fail "launcher did not launch Konsole within 30s: launcher-launched.png fraction $fraction near #232627 was below 8%"
    reason="$reason, Konsole launched after ${launcher_elapsed}s"

    type_text exit
    launcher_start=$(date +%s)
    monitor 'sendkey ret' || fail 'sendkey failed'
    wait_launcher closed 20 launcher-after.png ||
        fail "desktop did not recover within 20s after Konsole exited: launcher-after.png fraction $fraction did not recover to 90% of $final_fraction"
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

# The switch helper's lock file. Any run of the helper, a read included, creates it.
lockfile='/run/user/*/vesper-file-search.lock'

# Settings didn't open, twice: keep what the guest says about it in settings-probe.log. In a
# subshell: a failure here must not replace the real one.
report_settings() (
    monitor 'sendkey esc' || exit  # Alt+F2 toggles KRunner: close one left open.
    ui_sleep 1
    guest_confirms "(pgrep -af vesper; systemctl --user --failed --no-pager; journalctl --user -b -n 80 --no-pager; echo report-$nonce) 2>&1 | sudo -n tee /dev/ttyS1" "report-$nonce"
    tr -d '\r' <probe.log >artifacts/settings-probe.log
)

# Press the File Search page's switch button by keyboard, then close Settings: $1 names
# the screenshots and the marker, $2 is a guest command started (in the background)
# before Settings opens. One KRunner command removes the lock file, starts $2, opens
# Settings and waits for the lock file to come back: the File Search page read the
# helper (nothing else runs it meanwhile). Settings opens with its search field
# focused; "file search" and Enter open the page with Back focused. Once the guest
# reports that read, Tab moves from Back to the switch button ("Use Vesper's Search"
# with Baloo in use, "Use Baloo" with Vesper's), and Space presses it.
switch_file_search() {
    # Twice: the command is long, and one key lost while it is typed means nothing starts.
    # Settings that really can't open fail both times.
    for attempt in 1 2; do
        run_in_guest "rm -f $lockfile; ${2:+$2 & }vesper-settings & timeout 120 sh -c \"until test -e $lockfile; do sleep 1; done\" && echo page-$1-$nonce | sudo -n tee /dev/ttyS1" "typed-$1.png"
        ui_sleep 2  # KRunner closes.
        wait_window "settings-$1.png" 60 && break
        [ "$attempt" = 1 ] || {
            report_settings || :
            fail "Vesper Settings did not open within 60s, twice (settings-$1.png; typed-$1.png shows what was typed, settings-probe.log what the guest knows)"
        }
        echo "::warning::opening Vesper Settings needed a second try (settings-$1-1.png, typed-$1-1.png)"
        cp "artifacts/settings-$1.png" "artifacts/settings-$1-1.png"
        cp "artifacts/typed-$1.png" "artifacts/typed-$1-1.png"
        monitor 'sendkey esc' || fail 'sendkey failed'  # A KRunner left open.
        ui_sleep 1
    done
    ui_sleep 3
    type_text 'file search'
    ui_sleep 1
    monitor 'sendkey ret' || fail 'sendkey failed'
    wait_probe_marker "page-$1-$nonce" 30 || {
        capture "filesearch-$1.png" 0
        fail "the File Search page did not open or did not read which search is in use within 30s (filesearch-$1.png)"
    }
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

# The probe file wasn't opened and saved: keep what the index, the service and the disk say
# about it in file-probe.log. The file listed under another name: a key was lost while its
# name was typed. In the index, with krunnerrc naming Vesper's search: the launcher didn't
# load it (it once missed the switch's signal). Not in the index: the daemon missed it.
# Neither: the editor didn't save. Tried twice, as keys can be lost here too. In a subshell:
# a failure here must not replace the real one.
report_file_probe() (
    monitor 'sendkey esc' || exit  # Alt+F2 toggles KRunner: close one left open.
    ui_sleep 1
    guest_confirms "(ls -l ~/vesperprobe*; cat ~/$probe; cat ~/.config/krunnerrc; echo index; vesper-search query $probe; vesper-search ctl status; journalctl --user -u vesper-search -n 20 --no-pager; echo report-$nonce) 2>&1 | sudo -n tee /dev/ttyS1" "report-$nonce"
    tr -d '\r' <probe.log >artifacts/file-probe.log
)

# Open the probe file from the launcher by its name. Fails, with $probe_miss saying why, if
# no window shows up.
open_probe_file() {
    launcher_start=$(date +%s)
    monitor 'sendkey meta_l' || fail 'sendkey failed'
    wait_launcher open 20 file-launcher.png || fail 'file probe launcher did not open'
    # An editor left open by a first try looks like the launcher to that check.
    if [ "$attempt" = 2 ]; then ui_sleep 3; fi
    monitor "type $probe" || fail 'could not type probe filename'
    ui_sleep 5
    capture file-results.png 0
    monitor 'sendkey ret' || fail 'sendkey failed'
    ui_sleep 5
    capture file-opened.png 0
    editor_change=$(python3 -I "$harness_dir/frame_color.py" --diff "artifacts/$light_baseline" \
        artifacts/file-opened.png) || fail 'cannot compare editor and desktop frames'
    probe_miss="editor frame differs from desktop in only $editor_change of pixels"
    LC_ALL=C awk -v f="$editor_change" 'BEGIN { exit !(f >= 0.05) }'
}

# Even a plausible application screenshot cannot identify its document: replace its text,
# save, and have the guest look for that text in the file.
edit_probe_file() {
    probe_miss='the launcher did not find the file (file-results.png), or the opened editor did not save the challenge to it (file-probe.log has what the index knew)'
    monitor 'sendkey ctrl-a' || fail 'sendkey failed'
    monitor "type edited-$nonce" || fail 'could not type probe challenge'
    monitor 'sendkey ctrl-s' || fail 'sendkey failed'
    ui_sleep 1
    run_in_guest "grep -Fxq edited-$nonce ~/$probe && echo saved-$nonce | sudo -n tee /dev/ttyS1"
    wait_probe_marker "saved-$nonce"
}

if [ -n "$expect_color" ]; then
    probe=vesperprobe-$nonce.txt
    # Armed before the switch, while Baloo is in use (typing in KRunner can't start
    # Vesper's search): once the switch has written Vesper's runner on (kwriteconfig6
    # writes exactly this line), wait for it to release its lock, so the service step
    # is done, then check the service before anything searches.
    switch_file_search vesper "(timeout 240 sh -c \"until grep -qx vesper-searchEnabled=true ~/.config/krunnerrc; do sleep 1; done; flock -s $lockfile true\" && systemctl --user -q is-enabled vesper-search && systemctl --user -q is-active vesper-search && echo service-$nonce | sudo -n tee /dev/ttyS1)"
    wait_probe_marker "service-$nonce" 30 ||
        fail 'switch failed: after the File Search page switched, vesper-search.service was not enabled and running (checked before any search)'
    # The name is typed twice, so a key lost in one of them fails the test -f and it is
    # typed again: a file under another name would look like a search that missed it.
    guest_confirms "vesper-file-search | grep -Fxq vesper && echo original > ~/$probe && test -f ~/$probe && echo ready-$nonce | sudo -n tee /dev/ttyS1" "ready-$nonce" ||
        fail 'file probe setup failed: the File Search page did not switch to vesper, or the guest did not confirm file creation'
    ui_sleep 5
    # Twice: a shared build machine can freeze for a second, longer than any keyboard buffer
    # lasts, and the name or the text comes out garbled. A launcher that really can't find
    # the file fails both times. A first miss is shown as a warning.
    saved=
    for attempt in 1 2; do
        if [ "$attempt" = 2 ]; then
            echo '::warning::the file check needed a second try (file-results-1.png shows what was typed)'
            cp artifacts/file-results.png artifacts/file-results-1.png
            monitor 'sendkey esc' || fail 'sendkey failed'  # A launcher or KRunner left open.
            ui_sleep 1
        fi
        if open_probe_file && edit_probe_file; then
            saved=yes
            break
        fi
    done
    [ -n "$saved" ] || {
        report_file_probe || :
        fail "file probe failed: $probe_miss"
    }
    monitor 'sendkey alt-f4' || fail 'sendkey failed'
    launcher_start=$(date +%s)
    wait_launcher closed 20 file-after.png || fail 'file probe desktop did not recover after closing editor'
    reason="$reason, indexed file opened and saved"

    switch_file_search baloo
    # Vesper's runner is off now, so typing this in KRunner can't start the service.
    guest_confirms "vesper-file-search | grep -Fxq baloo && systemctl --user is-enabled vesper-search.service | grep -Fxq disabled && systemctl --user is-active vesper-search.service | grep -Fxq inactive && echo baloo-$nonce | sudo -n tee /dev/ttyS1" "baloo-$nonce" ||
        fail 'switch back failed: the File Search page did not switch to baloo, or vesper-search.service is still enabled or running'
    reason="$reason, switched in Settings and back"
fi

if [ -n "$dark_color" ]; then
    switch_start=$(date +%s)
    for attempt in 1 2; do
        check_alive
        printf 'boot-smoke: switching to dark mode, attempt %s\n' "$attempt" >&2
        # Escape first: Alt+F2 toggles KRunner, so close one left open by attempt 1.
        monitor 'sendkey esc' || fail 'sendkey failed'
        ui_sleep 1
        monitor 'sendkey alt-f2' || fail 'sendkey failed'
        ui_sleep 5
        monitor 'sendkey ctrl-a' || fail 'sendkey failed'
        type_text 'vesper-appearance --mode dark'
        # KRunner updates its matches after the typing stops: Enter before that runs the
        # match for an early prefix ("v" is the Virtual Keyboard settings page).
        ui_sleep 2
        monitor 'sendkey ret' || fail 'sendkey failed'
        waited=0
        while [ "$waited" -lt 90 ]; do
            ui_sleep 5
            waited=$((waited + 5))
            capture dark.png 0
            dark_fraction=$(python3 -I "$harness_dir/frame_color.py" artifacts/dark.png "$dark_color") ||
                fail 'cannot measure dark color in dark.png'
            if LC_ALL=C awk -v f="$dark_fraction" 'BEGIN { exit !(f >= 0.10) }'; then
                dark_at=$(( $(date +%s) - switch_start ))
                break 2
            fi
        done
    done
    [ -n "$dark_at" ] ||
        fail "dark mode not reached: dark.png has fraction $dark_fraction near $dark_color after two attempts"
    reason="$reason, dark mode after ${dark_at}s"
fi

if [ -n "$ui_deadline" ]; then
    if [ -n "$dark_color" ]; then
        run_in_guest 'vesper-appearance --mode light'
        launcher_start=$(date +%s)
        wait_launcher closed 30 light-restored.png || fail 'light desktop did not return after dark-mode check'
    fi
    [ "$(date +%s)" -le "$ui_deadline" ] || fail 'UI checks exceeded the boot duration'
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
