#!/bin/sh
# Usage: tests/boot/boot-smoke.sh ISO OUTDIR [SECONDS [EXPECT_COLOR [DARK_COLOR]]]
# QEMU must stay up for the full duration. With EXPECT_COLOR (#rrggbb), any
# captured frame with >=10% of pixels within 6 per RGB channel qualifies, and
# final.png must qualify too and show the top bar: in its rows 4..27 (the 32 px
# bar) under half the pixels may be bare sky. An idle lock screen shows only the
# wallpaper there, a blank display no sky at all.
# With EXPECT_COLOR the launcher must dim the desktop, typing "konsole" must change at
# least 2% of the screen (the grid gives way to results), and Escape must restore the
# desktop to 90% of its original sky fraction. Reopen it, launch Konsole (>=8%
# Breeze background), then exit the shell and check desktop recovery again.
# With DARK_COLOR too, once those checks pass the harness switches the desktop to dark
# the way a user can: Escape, then Alt+F2 opens KRunner, Ctrl+A clears it, then it types
# "vesper-appearance --mode dark" and Enter. dark.png (polled every 5 s for up to 90 s)
# must reach >=10% of pixels near DARK_COLOR; one retry if the first attempt does not.
# Without EXPECT_COLOR, final.png must differ in bytes
# from shot-0000s.png and, for runs of at least 60 s, shot-0030s.png (in shorter
# runs the 30 s and final frames are taken moments apart).
# Compare only frames captured by this run, even when reusing OUTDIR.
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

fail() {
    reason=$1
    exit 1
}

alive() {
    kill -0 "$pid" 2>/dev/null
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
    if [ -n "$tmp" ]; then rm -rf "$tmp"; fi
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
    -vga none -device virtio-vga,xres=1280,yres=800 -nic none -display none -no-reboot \
    -monitor unix:monitor.sock,server=on,wait=off -serial file:artifacts/serial.log \
    </dev/null > /dev/null 2>artifacts/qemu.log &
pid=$!
start=$(date +%s)

# Each HMP connection consumes the greeting before sending its command. The
# next prompt marks completion of screendump, even for a slow software guest.
monitor() {
    python3 - "$1" "$pid" <<'PY'
import os
import socket
import sys
import time

command, pid = sys.argv[1], int(sys.argv[2])
deadline = time.monotonic() + 10

def prompt(sock):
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

try:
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
        prompt(sock)
        sock.sendall(command.encode("ascii") + b"\n")
        if command != "quit":
            prompt(sock)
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
    monitor 'screendump frame.png -f png' || {
        check_alive
        fail 'monitor unreachable or screendump did not complete'
    }
    # QEMU may return a prompt after an error. Require a fresh PNG each time.
    signature=$(od -An -N8 -tx1 frame.png 2>/dev/null | tr -d ' \n')
    [ "$signature" = 89504e470d0a1a0a ] || fail 'screendump produced no PNG'
    mv -f frame.png "artifacts/$1" || fail 'cannot save screenshot'
    shots=$((shots + 1))
    if [ -n "$expect_color" ] && { [ -z "$desktop_at" ] || [ "$1" = final.png ]; }; then
        fraction=$(python3 -I "$harness_dir/frame_color.py" "artifacts/$1" "$expect_color") ||
            fail "cannot measure desktop color in $1"
        if [ "$1" = final.png ]; then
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

check_final() {
    reference=$(printf 'shot-%04ds.png' "$1")
    cmp -s artifacts/final.png "artifacts/$reference" &&
        fail "screen stuck: final frame matches the $1 s frame"
    [ "$?" -eq 1 ] || fail 'cannot compare screenshots'
}

capture shot-0000s.png 0
next=30
while :; do
    check_alive
    elapsed=$(( $(date +%s) - start ))
    if [ "$elapsed" -ge "$next" ] && [ "$next" -le "$duration" ]; then
        capture "$(printf 'shot-%04ds.png' "$next")" "$next"
        next=$((next + 30))
    elif [ "$elapsed" -ge "$duration" ]; then
        break
    else
        sleep 1
    fi
done
capture final.png "$elapsed"
if [ -n "$expect_color" ]; then
    [ -n "$desktop_at" ] ||
        fail "desktop not reached: no frame has >=10% pixels near $expect_color (best fraction $best_fraction at $best_shot)"
    LC_ALL=C awk -v f="$final_fraction" 'BEGIN { exit !(f >= 0.10) }' ||
        fail "desktop lost: reached at ${desktop_at}s, but final.png has fraction $final_fraction near $expect_color (lock screen or display off?)"
    LC_ALL=C awk -v f="$final_bar" 'BEGIN { exit !(f < 0.5) }' ||
        fail "desktop lost: final.png top bar rows are $final_bar bare sky (idle lock screen?)"
    reason="pass, desktop reached at ${desktop_at}s and still showing at the end"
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
        sleep 1
    done
}

if [ -n "$expect_color" ]; then
    launcher_start=$(date +%s)
    monitor 'sendkey meta_l' || fail 'sendkey failed'
    wait_launcher open 30 launcher.png ||
        fail "launcher did not open within 30s: launcher.png fraction $fraction never fell below half of $final_fraction"
    open_at=$launcher_elapsed
    type_text konsole
    sleep 8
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
    sleep 8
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

if [ -n "$dark_color" ]; then
    switch_start=$(date +%s)
    for attempt in 1 2; do
        check_alive
        printf 'boot-smoke: switching to dark mode, attempt %s\n' "$attempt" >&2
        # Escape first: Alt+F2 toggles KRunner, so close one left open by attempt 1.
        monitor 'sendkey esc' || fail 'sendkey failed'
        sleep 1
        monitor 'sendkey alt-f2' || fail 'sendkey failed'
        sleep 5
        monitor 'sendkey ctrl-a' || fail 'sendkey failed'
        type_text 'vesper-appearance --mode dark'
        monitor 'sendkey ret' || fail 'sendkey failed'
        waited=0
        while [ "$waited" -lt 90 ]; do
            sleep 5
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
