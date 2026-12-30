#!/bin/sh
# boot_color_test.sh
#
# How the boot test looks at screenshots: tests/boot/frame_color.py and what boot-smoke.sh
# makes of it. The cases with a whole startup mostly wait, so groups of them run at the same
# time, each in a folder of its own: as many as there are processors, 12 at most, or
# BOOT_TEST_JOBS. BOOT_TEST_GROUPS="NAME..." runs only those groups.
#
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later

set -eu

cd "$(dirname "$0")/../.."
work=$(mktemp -d)
workers=
# Stopped half way: ends the workers, and each startup with all it began (hmp.py wrote its
# process group down), which would go on writing here.
stop() {
    trap '' HUP INT TERM # A second one would leave the folder.
    if [ -n "$workers" ]; then
        : >"$work/stopped" # For startups that are about to begin.
        kill -KILL $workers 2>/dev/null || :
        for group in "$work"/group-*/pgid; do
            [ ! -s "$group" ] || kill -KILL "-$(cat "$group")" 2>/dev/null || :
        done
        wait 2>/dev/null || :
        sleep 1
    fi
    rm -rf "$work"
}
trap stop 0
trap 'exit 1' HUP INT TERM
export TMPDIR="$work"

python3 -I - "$work" <<'PY'
import struct
import sys
import zlib
from pathlib import Path

work = Path(sys.argv[1])
signature = b"\x89PNG\r\n\x1a\n"

def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

def png(name, width, height, depth, color, raw, interlace=0, palette=b""):
    header = struct.pack(">IIBBBBB", width, height, depth, color, 0, 0, interlace)
    data = zlib.compress(raw)
    mid = len(data) // 2
    (work / name).write_bytes(signature + chunk(b"IHDR", header) + palette
                              + chunk(b"IDAT", data[:mid]) + chunk(b"IDAT", data[mid:])
                              + chunk(b"IEND", b""))

def encode(row, above, channels, kind):
    encoded = bytearray([kind])
    for i, value in enumerate(row):
        a = row[i - channels] if i >= channels else 0
        b = above[i]
        c = above[i - channels] if i >= channels else 0
        p = a + b - c
        nearest = min((a, b, c), key=lambda x: abs(x - p))
        predictor = (0, a, b, (a + b) // 2, nearest)[kind]
        encoded.append((value - predictor) % 256)
    return encoded

target = (236, 238, 241)
for color, channels in [(2, 3), (6, 4)]:
    for kind in range(5):
        raw = bytearray()
        above = bytes(10 * channels)
        for y in range(10):
            row = bytearray()
            for x in range(10):
                # Permute 0..99 so the 37 matches cross row boundaries.
                n = ((10 * y + x) * 17) % 100
                sign = 1 if n % 2 else -1
                rgb = list(target)
                if n < 37:
                    rgb = [v + sign * 6 for v in target]
                else:
                    rgb[n % 3] += sign * 7
                row.extend(rgb)
                if channels == 4:
                    row.append((n * 31) % 256)
            raw.extend(encode(row, above, channels, kind))
            above = row
        png(f"{color}-{kind}.png", 10, 10, 8, color, raw)

(work / "signature.png").write_bytes(b"not PNG!")
png("16-bit.png", 1, 1, 16, 2, bytes(7))
png("interlaced.png", 1, 1, 8, 2, bytes(4), interlace=1)
png("palette.png", 1, 1, 8, 3, bytes(2), palette=chunk(b"PLTE", bytes(target)))
png("unknown-filter.png", 1, 1, 8, 2, bytes([5, *target]))

# 100x40 frames for the boot harness. Every pixel is black except the given number
# of target-colored pixels in rows 0-3, rows 4-27 (the top bar rows boot-smoke
# checks) and rows 28-39, each counted from the start of that band.
def frame(name, above, bar, below, rgb=target):
    pixels = bytearray()
    for count, rows in [(above, 4), (bar, 24), (below, 12)]:
        assert 0 <= count <= rows * 100
        pixels += bytes(rgb) * count + bytes(3 * (rows * 100 - count))
    raw = b"".join(b"\0" + pixels[y * 300:(y + 1) * 300] for y in range(40))
    png(f"{name}.png", 100, 40, 8, 2, raw)

# Overall fraction cutoff is 10% (400 of 4000 pixels); the top bar must be under 99%
# sky (under 2376 of its 2400 pixels), and on the empty desktop at least 80% (1920).
frame("dark", 0, 0, 0)
# Overall 2790/4000.
frame("desktop", 0, 1920, 870)
frame("bands", 400, 1190, 1200)           # for the row ranges
frame("filled-bar", 0, 1919, 871)         # one pixel too many isn't sky
frame("half-desktop", 0, 195, 1200)       # exactly half the final desktop fraction
frame("dim-desktop", 0, 194, 1200)        # one pixel below half, still above 10%
frame("recovered-desktop", 400, 911, 1200)  # exactly 90% of the original sky
frame("partial-desktop", 400, 910, 1200)    # one pixel short, well above 10%
frame("recovered-threshold", 0, 0, 360)
frame("partial-threshold", 0, 0, 359)
frame("konsole-pending", 0, 0, 319, (35, 38, 39))
frame("konsole", 0, 0, 320, (35, 38, 39))
frame("half-threshold", 0, 0, 200)
frame("search-desktop", 0, 114, 1200)      # exactly 80/4000 pixels changed
frame("search-threshold", 0, 0, 119)
frame("search-small", 0, 115, 1200)        # only 79/4000 pixels changed
frame("dim-threshold", 0, 0, 199)
frame("below-threshold", 0, 0, 399)        # overall 399/4000, bar 0
frame("at-threshold", 0, 0, 400)
# The bar's icons are 25 pixels, just enough, in its first and last row: a range that leaves
# one of them out finds too few. With 24 there are too few, unless the range also has a row
# above or below the bar, which are black. Overall "bare-bar" is as much sky as "desktop".
sky_row = bytes(target) * 100
for name, last in [("bare-bar", 12), ("empty-bar", 11)]:
    first_row = bytes(3 * 13) + bytes(target) * 87
    last_row = bytes(3 * last) + bytes(target) * (100 - last)
    below = [bytes(300)] * 7 + [bytes(3 * 85) + bytes(target) * 15] + [sky_row] * 4
    rows = [bytes(300)] * 4 + [first_row] + [sky_row] * 22 + [last_row] + below
    png(f"{name}.png", 100, 40, 8, 2, b"".join(b"\0" + row for row in rows))
frame("lock-screen", 400, 2400, 1200)      # bare wallpaper everywhere
# --diff counts a pixel only when a channel differs from black by more than 24.
frame("diff-24", 400, 2400, 1200, (24, 24, 24))
frame("diff-25", 400, 2400, 1200, (0, 25, 0))
# Each colored pixel is at the tolerance boundary for the test color #27384A.
frame("dark-pending", 0, 0, 399, (45, 50, 80))
frame("dark-desktop", 0, 0, 400, (45, 50, 80))

# Welcome's window. Only the middle of the frame counts (rows 10-29, columns 25-74, 1000
# pixels): the edges change completely in each of these. welcome-live has nothing in the
# middle; the next page changes exactly 1% of it, a moved focus ring one pixel less. The strip
# beside Welcome is rows 4-33, columns 11-23 (390 pixels): the installer changes exactly 20%
# of it (78), and exactly 8% of the middle. Behind Welcome it changes less of the middle: one
# pixel less, or only the main button, which KDE fades when the installer has the focus.
def middle(name, count, edge, beside=None):
    rows = bytearray()
    for y in range(40):
        rows += b"\0"
        for x in range(100):
            inside = 10 <= y < 30 and 25 <= x < 75
            on = ((y - 10) * 50 + x - 25) < count if inside else edge
            if beside is not None and 4 <= y < 34 and 11 <= x < 24:
                on = ((y - 4) * 13 + x - 11) < beside
            rows += bytes(target) if on else bytes(3)
    png(f"{name}.png", 100, 40, 8, 2, bytes(rows))

middle("welcome-live", 0, False)
middle("welcome-focus", 9, True)
middle("welcome-next", 10, True)
middle("installer-behind", 79, True, 390)
middle("installer-faded", 38, True, 390)
middle("installer-thin", 1000, True, 77)
middle("installer", 80, True, 78)
PY

fraction() {
    python3 -I tests/boot/frame_color.py "$1" '#eceef1'
}

for color in 2 6; do
    for filter in 0 1 2 3 4; do
        name="$color-$filter.png"
        actual=$(fraction "$work/$name")
        if [ "$actual" != 0.37 ]; then
            echo "FAIL: $name gave $actual, expected 0.37" >&2
            exit 1
        fi
    done
done
echo 'PASS: all five PNG filters in RGB and RGBA, inclusive per-channel tolerance'

reject() {
    if fraction "$work/$1.png" >"$work/out" 2>"$work/error"; then
        echo "FAIL: accepted $1.png" >&2
        exit 1
    fi
    if ! grep -Fq "$2" "$work/error"; then
        echo "FAIL: $1.png did not report $2" >&2
        cat "$work/error" >&2
        exit 1
    fi
}
reject signature 'bad PNG signature'
reject 16-bit 'depth=16'
reject interlaced 'interlace=1'
reject palette 'color type=3'
reject unknown-filter 'row filter 5'
echo 'PASS: malformed signature and unsupported PNG formats rejected'

rows() {
    python3 -I tests/boot/frame_color.py "$work/desktop.png" '#eceef1' "$@"
}
check_rows() {
    actual=$(python3 -I tests/boot/frame_color.py "$work/$1.png" '#eceef1' "$2" "$3")
    if ! LC_ALL=C awk -v f="$actual" -v matches="$4" -v total="$5" 'BEGIN {
        error = f * total - matches
        exit !(f ~ /^[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$/ && error > -0.001 && error < 0.001)
    }'; then
        echo "FAIL: $1 rows [$2,$3) gave $actual, expected $4/$5" >&2
        exit 1
    fi
}
check_rows bands 4 28 1190 2400
check_rows bands 0 4 400 400
check_rows bands 28 40 1200 1200
check_rows bands 0 40 2790 4000
check_rows bands 3 28 1290 2500
check_rows bands 4 29 1290 2500
# Row 2 of the Up-filtered RGBA fixture needs the decoded row above it.
check_rows 6-2 2 3 2 10
echo 'PASS: row range counts only rows FIRST_ROW <= y < END_ROW'

# Each bad range must fail cleanly: non-zero exit, nothing on stdout, the expected
# message on stderr and no Python traceback.
reject_rows() {
    expected=$1
    shift
    if rows "$@" >"$work/out" 2>"$work/error"; then
        echo "FAIL: accepted rows '$*'" >&2
        exit 1
    fi
    if [ -s "$work/out" ] || grep -q Traceback "$work/error" ||
       ! grep -Fq -- "$expected" "$work/error"; then
        echo "FAIL: rows '$*' did not fail with: $expected" >&2
        cat "$work/out" "$work/error" >&2
        exit 1
    fi
}
reject_rows usage: 4
reject_rows usage: 4 28 40
reject_rows "outside the image's 40 rows" 28 4
reject_rows "outside the image's 40 rows" 4 4
reject_rows "outside the image's 40 rows" 0 41
reject_rows 'rows must be non-negative integers' -1 28
reject_rows 'rows must be non-negative integers' 4 x
reject_rows 'rows must be non-negative integers' 4.0 28
echo 'PASS: malformed, empty, reversed and out-of-range row ranges rejected'

: >"$work/live.iso"
for invalid in '17181b' '#17181' '#17181bf' '#17181g' ''; do
    if sh tests/boot/boot-smoke.sh "$work/live.iso" "$work/invalid" 1 '#eceef1' "$invalid" \
        >"$work/out" 2>"$work/error"; then
        echo "FAIL: accepted DARK_COLOR '$invalid'" >&2
        exit 1
    fi
    grep -q 'result=DARK_COLOR must be #rrggbb$' "$work/error" || { cat "$work/error" >&2; exit 1; }
done
echo 'PASS: malformed DARK_COLOR rejected'

# --diff: the share of pixels with a channel more than 24 apart.
diff_of() {
    python3 -I tests/boot/frame_color.py --diff "$work/$1.png" "$work/$2.png"
}
for case in '2-0 6-4 0.0' 'desktop desktop 0.0' 'dark desktop 0.6975' 'desktop dark 0.6975' \
    'dark dim-desktop 0.3485' 'dark diff-24 0.0' 'dark diff-25 1.0'; do
    set -- $case
    actual=$(diff_of "$1" "$2") || { echo "FAIL: --diff $1 $2 errored" >&2; exit 1; }
    if ! LC_ALL=C awk -v f="$actual" -v expected="$3" \
        'BEGIN { exit !(f ~ /^[0-9]+([.][0-9]+)?$/ && f + 0 == expected + 0) }'; then
        echo "FAIL: --diff $1 $2 reported $actual, expected $3" >&2
        exit 1
    fi
done
for case in '--middle welcome-focus 9 1000' '--middle welcome-next 10 1000' '--middle installer 80 1000' \
    '--middle installer-faded 38 1000' '--middle installer-behind 79 1000' \
    '--beside installer 78 390' '--beside installer-thin 77 390' '--beside welcome-live 0 390'; do
    set -- $case
    actual=$(python3 -I tests/boot/frame_color.py --diff "$work/welcome-live.png" "$work/$2.png" "$1")
    LC_ALL=C awk -v f="$actual" -v n="$3" -v of="$4" 'BEGIN { d = f * of - n; exit !(d < 0.001 && d > -0.001) }' ||
        { echo "FAIL: --diff $1 for $2 reported $actual, expected $3/$4" >&2; exit 1; }
done
if python3 -I tests/boot/frame_color.py --diff "$work/dark.png" "$work/dark.png" --center >"$work/out" 2>&1; then
    echo 'FAIL: --diff accepted an unknown option' >&2
    exit 1
fi
if diff_of desktop 2-0 >"$work/out" 2>"$work/error" ||
    ! grep -q 'frames differ in size' "$work/error"; then
    echo 'FAIL: --diff accepted frames of different sizes' >&2
    exit 1
fi
if diff_of desktop signature >"$work/out" 2>"$work/error" || [ -s "$work/out" ]; then
    echo 'FAIL: --diff accepted a file that is not a PNG' >&2
    exit 1
fi
# --lines: a text console's lines, and 0 for anything else.
python3 -I - "$work" <<'PY'
import struct
import sys
import zlib
from pathlib import Path

def frame(name, height, *lit):
    """200 wide and black, with gray from column 0: (first row, rows, pixels)."""
    rows = [bytes(601)] * height
    for top, count, wide in lit:
        rows[top:top + count] = [b"\0" + b"\xaa" * wide * 3 + bytes(600 - wide * 3)] * count

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    (Path(sys.argv[1]) / (name + ".png")).write_bytes(
        b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 200, height, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(b"".join(rows))) + chunk(b"IEND", b""))

text = [(2, 10, 20), (18, 10, 30), (34, 10, 20)]
frame("lines-none", 400)
frame("lines-three", 400, *text)
frame("lines-cursor", 400, *text, (62, 2, 8))
frame("lines-last", 400, *text, (390, 10, 20))
frame("lines-box", 400, *text, (100, 61, 1))
frame("lines-picture", 400, *text, (100, 60, 60))
PY
for case in 'none 0' 'three 3' 'cursor 3' 'last 4' 'box 0' 'picture 0'; do
    set -- $case
    actual=$(python3 -I tests/boot/frame_color.py --lines "$work/lines-$1.png")
    [ "$actual" = "$2" ] || { echo "FAIL: --lines for $1 says $actual, not $2" >&2; exit 1; }
done
echo 'PASS: --lines counts lines of text, not the cursor, a menu in a box or a picture'
echo 'PASS: --diff reports the changed-pixel share, compares channels strictly above 24, rejects mismatched frames'

ovmf=$work/ovmf
incomplete_ovmf=$work/ovmf-incomplete
mkdir "$work/bin" "$ovmf" "$incomplete_ovmf"
: >"$ovmf/OVMF_CODE_4M.fd"
: >"$ovmf/OVMF_VARS_4M.fd"
: >"$incomplete_ovmf/OVMF_CODE_4M.fd"
BOOT_TEST_MKTEMP=$(command -v mktemp)
BOOT_TEST_PYTHON=$(command -v python3)
BOOT_TEST_WORK=$work # A group of cases sets its own.
export BOOT_TEST_MKTEMP BOOT_TEST_PYTHON BOOT_TEST_WORK

# Keep boot-smoke's hard-coded /tmp workspace under this test's temp directory.
cat >"$work/bin/mktemp" <<'SH'
#!/bin/sh
if [ "$#" -eq 2 ] && [ "$1" = -d ] && [ "$2" = /tmp/vesper-boot.XXXXXXXX ]; then
    set -- -d "$BOOT_TEST_WORK/vesper-boot.XXXXXXXX"
fi
exec "$BOOT_TEST_MKTEMP" "$@"
SH

# Advance only the harness clock. The monitor still uses real I/O deadlines.
cat >"$work/bin/date" <<'SH'
#!/bin/sh
[ "$1" = '+%s' ] || exit 1
read -r now <"$BOOT_TEST_WORK/clock"
echo "$now"
SH
cat >"$work/bin/sleep" <<'SH'
#!/bin/sh
read -r now <"$BOOT_TEST_WORK/clock"
echo "$((now + $1))" >"$BOOT_TEST_WORK/clock"
SH

# Use an anonymous socket pair so the HMP exchange works in sandboxes that
# prohibit binding Unix sockets. Only the monitor's Python invocation uses it: once for each
# request, 200 and more in a startup, so it loads no more than it needs.
cat >"$work/hmp.py" <<'PY'
import os
import socket
import sys

if sys.argv[1] == "launch":
    import signal
    import subprocess
    client, server = socket.socketpair()
    with client, server:
        env = dict(os.environ, BOOT_TEST_HMP_CLIENT=str(client.fileno()),
                   BOOT_TEST_HMP_SERVER=str(server.fileno()))
        # A process group of its own, so that all of it can be stopped.
        os.setpgid(0, 0)
        group = os.path.join(os.environ["BOOT_TEST_WORK"], "pgid")
        with open(group, "w") as file:
            file.write(str(os.getpid()))
        # Either stop() finds the file above, or this finds what stop() wrote before it looked.
        if os.path.exists(os.path.join(os.environ["BOOT_TEST_WORK"], "../stopped")):
            sys.exit("the test was stopped")
        status = subprocess.call(sys.argv[2:], env=env, pass_fds=(client.fileno(), server.fileno()))
        os.unlink(group)
        # A step in the guest may still be running, though its machine is gone.
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        os.killpg(0, signal.SIGTERM)
        sys.exit(status)

class MonitorSocket(socket.socket):
    def connect(self, address):
        assert address == "monitor.sock", address
        self.sendall(b"\n")  # Tell the server to send a new connection's greeting.

    def settimeout(self, seconds):  # Several startups share the computer; see wait_real.
        super().settimeout(seconds * 6)

def monitor_socket(family):
    assert family == socket.AF_UNIX, family
    return MonitorSocket(fileno=os.dup(int(os.environ["BOOT_TEST_HMP_CLIENT"])))

import time
time.sleep = lambda _: None
socket.socket = monitor_socket
sys.argv = sys.argv[1:]
exec(compile(sys.stdin.buffer.read(), "<boot-smoke monitor>", "exec"), {"__name__": "__main__"})
PY
cat >"$work/bin/python3" <<'SH'
#!/bin/sh
if [ "${1-}" = - ]; then
    exec "$BOOT_TEST_PYTHON" -I -S "$BOOT_TEST_WORK/hmp.py" "$@"
fi
exec "$BOOT_TEST_PYTHON" "$@"
SH

cat >"$work/bin/qemu-system-x86_64" <<'PY'
#!/usr/bin/env python3
import os
import re
import shlex
import shutil
import socket
import subprocess
import sys
import time  # real time, for the guest's steps, which are real processes
from pathlib import Path

fixtures = Path(os.environ["BOOT_TEST_WORK"])
(fixtures / "qemu-args").write_text("\n".join(sys.argv[1:]) + "\n")
failure = os.environ["BOOT_TEST_LAUNCHER_FAILURE"]
# The boot report as a real UART delivers it: CRLF line endings.
mode = "--first-login" if failure == "welcome-mode" else "--live --installer --report-shown"
report = ["== vesper-boot-profile part 1", "== marks", "12.00 profile started", "== welcome",
          f"welcome: qml6 /usr/share/vesper/welcome/Main.qml -- {mode}",
          "welcome: not shown" if failure == "welcome-not-shown" else "welcome: shown"]
if os.environ["BOOT_TEST_PROFILE"] != "partial":
    report.append("== vesper-boot-profile done")
Path("artifacts/boot-profile.txt").write_bytes("".join(line + "\r\n" for line in report).encode())
# The harness's own frames before it turns to Welcome: a long run starts at the first light one.
final = os.environ["BOOT_TEST_FINAL"]
frames = ["dark", os.environ["BOOT_TEST_AT_30"]]
if int(os.environ["BOOT_TEST_SECONDS"]) < 420:
    frames.append(final)
dark_after = int(os.environ["BOOT_TEST_DARK_AFTER"])
suffix = "threshold" if final == "at-threshold" else "desktop"

# The guest: the real guest-steps.sh with stand-ins for the programs it runs. What is open
# or switched is a file or a line of krunnerrc, as the stand-ins can see those too.
guest = Path.cwd()
steps = next(arg for arg in sys.argv if arg.startswith("name=opt/org.vesper.boot-steps,file="))
steps = guest / steps.split("file=")[1]
home, guest_bin, runtime = guest / "guest-home", guest / "guest-bin", guest / "guest-run"
config = home / ".config/krunnerrc"
for folder in (config.parent, guest_bin, runtime):
    folder.mkdir(parents=True)
Path("probe.log").touch()
welcome_open, calamares, settings_open, settings_tried, appearance = (
    guest / name for name in ("welcome-open", "calamares-running", "settings-open", "settings-tried", "appearance"))
browser_open = guest / "browser-open"  # It takes the keyboard.
welcome_open.write_text("{welcome-1}")
app_window = guest / "app-window"  # "ID APP PID" and a title: the app in front.
opened_from = guest / "opened-from"  # Whom the launcher asked to open a file.
applications = guest / "applications"
applications.mkdir()
(applications / "org.kde.ark.desktop").write_text("[Desktop Entry]\nCategories=Qt;KDE;Utility;\n")
(applications / "org.kde.kate.desktop").write_text("[Desktop Entry]\nCategories=Qt;KDE;Development;TextEditor;\n")
appearance.write_text("light")
for lock in ("vesper-install", "vesper-welcome"):
    (runtime / f"{lock}.lock").touch()
search_lock = runtime / "vesper-file-search.lock"
for program, body in {
    # Shorter than the limits the steps count in: those must outlast a slow test machine.
    # But where a step is to give up by itself, soon.
    "sleep": """
        [ -e "$GUEST/probe.log" ] || kill "$PPID"
        case $FAILURE in
            installer-no-window | try-closes | welcome-stays | no-window | no-text | text-stays) exec /bin/sleep 0.02 ;;
        esac
        exec /bin/sleep 0.2""",
    "timeout": """
        case "$FAILURE $*" in 'step-hangs '*' newfile') exit 124 ;; esac
        shift
        exec "$@" """,
    "sudo": """
        case "$*" in
            '-n tee /dev/ttyS1') awk '{ printf "%s\\r\\n", $0 }' >>"$GUEST/probe.log" ;;
            '-n pkill -x calamares') pkill -x calamares ;;
            '-n install '*) shift; exec "$@" ;;
            '-n journalctl -b --since='*) cat "$GUEST/kwin-journal" ;;
            '-n journalctl '*) shift; exec "$@" ;;
            *) exit 2 ;;
        esac""",
    "flock": """
        case "$*" in
            *.uart' sudo -n tee /dev/ttyS1') shift; exec "$@" ;;
            '-s -w 60 '*'/vesper-file-search.lock true') [ -f "$4" ] ;;
            '-w 10 '*'/vesper-install.lock true') [ ! -e "$GUEST/calamares-running" ] ;;
            '-w 5 '*'/vesper-welcome.lock true') [ ! -e "$GUEST/welcome-open" ] ;;
            *) exit 2 ;;
        esac""",
    "vesper-welcome": '[ -e "$GUEST/welcome-open" ] || echo "{welcome-$$}" >"$GUEST/welcome-open"',
    # KWin: a script lists the windows, the one in front first; the panels are always there.
    # The session bus: the launcher's calls to open a result.
    "busctl": """
        window() {
            echo "js: $tag $* " | sed "s/ KIND / $kind /" >>"$GUEST/kwin-journal"
            kind=open
        }
        case "$*" in
            *' loadScript ss '*)
                [ "$FAILURE" != kwin-silent ] || { echo 'i -1'; exit; }
                # Each script has a number of its own: two are asked for at the same time.
                echo "$8" >"$GUEST/kwin-tag.$$"
                echo "i $$" ;;
            *' /Scripting/Script'*' org.kde.kwin.Script run')
                read -r tag <"$GUEST/kwin-tag.${4##*Script}"
                kind=active
                if [ -e "$GUEST/app-window" ]; then window "$(cat "$GUEST/app-window")"; fi
                if [ -e "$GUEST/settings-open" ]; then window '{settings} org.vesper.settings.qml 30 KIND Settings'; fi
                if [ -e "$GUEST/calamares-running" ] && [ "$FAILURE" != installer-no-window ]; then
                    window '{installer} calamares 4242 KIND Installer'
                fi
                if [ -e "$GUEST/welcome-open" ]; then
                    window "$(cat "$GUEST/welcome-open") org.vesper.welcome.qml 20 KIND Welcome to Vesper"
                    if [ "$FAILURE" = second-window ]; then window '{more} org.vesper.welcome.qml 21 KIND Welcome to Vesper'; fi
                fi
                kind=shell
                window '{panel} plasmashell 10 KIND'
                echo "js: $tag end" >>"$GUEST/kwin-journal" ;;
            *' unloadScript s '*) ;;
            *' evaluateScript s '*)
                clock=org.kde.plasma.digitalclock
                if [ "$FAILURE" = no-clock ]; then clock=; fi
                echo "s \\"top org.vesper.searchbutton org.kde.plasma.systemtray $clock bottom org.vesper.launcher org.kde.plasma.icontasks \\"" ;;
            '--user monitor '*"interface='org.kde.krunner1',member='Run'")
                rm -f "$GUEST/opened-from"
                # Not after the test: its folder is gone then.
                until [ -e "$GUEST/opened-from" ]; do [ -e "$GUEST/probe.log" ] || exit 0; sleep 1; done
                printf '{"type":"method_call","destination":"%s","member":"Run"}\\n' "$(cat "$GUEST/opened-from")"
                exec /bin/sleep 5 ;;
            *) exit 2 ;;
        esac""",
    "vesper-settings": """
        case $FAILURE in
            settings-never | late-settings | report-lost) echo 'stub-settings: a module is not installed' >&2 ;;
            *) touch "$GUEST/settings-open" ;;
        esac
        touch "$GUEST/settings-tried" """,
    "vesper-appearance": """
        [ "$1" = --mode ] || exit 2
        [ "$FAILURE $2" != 'dark-fails dark' ] || { echo 'stub-appearance: no scheme' >&2; exit 1; }
        printf %s "$2" | tee "$GUEST/appearance" """,  # Its output has no line end.
    "vesper-file-search": """
        [ "$#" = 0 ] || exit 2
        if [ "$FAILURE" = late-switch ] && [ ! -e "$GUEST/read-twice" ]; then
            # Not switched yet, the first two times it is asked.
            if [ -e "$GUEST/read-once" ]; then touch "$GUEST/read-twice"; else touch "$GUEST/read-once"; fi
            echo none
        elif grep -qx vesper-searchEnabled=true "$HOME/.config/krunnerrc"; then
            echo vesper
        else
            # The real one deletes the text of documents when it switches.
            [ "$FAILURE" = text-stays ] || rm -f "$XDG_STATE_HOME/vesper/search/content.sqlite"
            echo baloo
        fi""",
    "systemctl": """
        if grep -qx vesper-searchEnabled=true "$HOME/.config/krunnerrc"; then on=yes; else on=; fi
        case "$FAILURE $*" in
            'not-enabled --user is-enabled vesper-search.service') echo disabled; exit 1 ;;
            'not-active --user is-active vesper-search.service') echo failed; exit 3 ;;
            *' --user is-enabled vesper-search.service') [ -n "$on" ] && echo enabled || { echo disabled; exit 1; } ;;
            *' --user is-active vesper-search.service') [ -n "$on" ] && echo active || { echo inactive; exit 3; } ;;
            *) echo "stub-systemctl $*" ;;
        esac""",
    "pgrep": """
        case "$*" in
            '-x calamares') [ -e "$GUEST/calamares-running" ] && echo 4242 ;;
            '-af '*) echo "stub-pgrep $*" ;;
            *) exit 2 ;;
        esac""",
    "pkill": """
        case "$*" in
            '-x calamares') [ -e "$GUEST/calamares-running" ] && { [ "$FAILURE" = installer-stays ] || rm "$GUEST/calamares-running"; } ;;
            '-x kcmshell6') exit 1 ;;
            '-f /usr/share/vesper/browser/Main.qml') rm "$GUEST/browser-open" ;;
            *) exit 2 ;;
        esac""",
    "vesper-search": """
        texts=$XDG_STATE_HOME/vesper/search/content.sqlite
        case "$*" in
            'ctl content on') mkdir -p "${texts%/*}" && touch "$texts" ;;
            # Read when asked for: finding it before that isn't what the step tries.
            'ctl content now') [ "$FAILURE" = no-text ] || touch "$GUEST/texts-read" ;;
            'query quokka'*)
                if [ -e "$GUEST/texts-read" ] && grep -q "$2" "$HOME/Trip notes.txt"; then
                    printf '%s\n' "$HOME/Trip notes.txt" "    Ask about the $2."
                fi ;;
            *) [ "$FAILURE" = missing-result ] || echo "stub-index $*" ;;
        esac""",
    "journalctl": 'echo "stub-journal $*"',
}.items():
    executable = guest_bin / program
    executable.write_text("#!/bin/sh\n" + body + "\n")
    executable.chmod(0o755)
guest_env = dict(os.environ, HOME=str(home), PATH=f"{guest_bin}:/usr/bin:/bin", GUEST=str(guest),
                 XDG_RUNTIME_DIR=str(runtime), XDG_STATE_HOME=str(home / ".local/state"), VESPER_APPS=str(applications), FAILURE=failure)

def said():
    return (guest / "probe.log").read_text().splitlines()

def wait_real(done):
    """The harness's waits run on the fake clock and are over in moments."""
    # The harness waits 10 s for a key's answer, and here (MonitorSocket) six times as long.
    deadline = time.monotonic() + 50
    while not done() and time.monotonic() < deadline:
        time.sleep(0.05)

def heard(word):
    """Wait until the running step has seen what the screen shows now."""
    wait_real(lambda: krunner.done() or any(line.split()[0] == word for line in said()))

def choose(search):
    config.write_text(f"vesper-searchEnabled={'true' if search == 'vesper' else 'false'}\n")

choose("baloo")

class KRunner:
    """What is typed after Alt+F2, and the commands it starts in the guest."""

    # Failure: the step whose line is garbled, how, and how often.
    garbled = {"first-line-lost": ("welcome", lambda text: text[:-1], 1),
               "line-lost": ("vesper", lambda text: text.replace(" vesper", " vespr"), 1),
               "line-lost-twice": ("newfile", lambda text: "" if text.endswith("2") else text.replace("/tmp/v", "/tmpv"), 2),
               "line-always-lost": ("vesper", lambda text: text.replace(" vesper", " vespe"), 9),
               "report-lost": ("report", lambda text: text.replace(" report", " repot"), 9),
               "number-doubled": ("newfile", lambda text: re.sub(r"v (\d)", r"v \1\1", text), 1)}

    def __init__(self):
        self.open = False
        self.tries = 0
        self.late = None
        self.process = None

    def key(self, key, char, now):
        if key == "alt-f2":  # It toggles.
            if not self.open:
                if self.process and any(line.endswith(" vesper") and line.startswith("page") for line in said()):
                    assert any(re.match(r"(ok|failed) \d+ vesper", line) for line in said()), \
                        "typed while the service was still to be checked"
                self.open, self.opened_at, self.text = True, now, None
            else:
                self.open = False
        elif key == "esc":
            self.open = False
        elif key == "ctrl-a":
            assert now - self.opened_at >= 2
            self.text = ""
        elif key == "ret":
            assert now - self.typed_at >= 1
            self.enter(now)
        else:
            assert char and self.text is not None, key
            self.text += char
            self.typed_at = now

    def enter(self, now):
        text = self.text
        with (fixtures / "guest-lines").open("a") as log:
            print(text, file=log)
        (fixtures / "line-at").write_text(str(now))
        step, garble, times = self.garbled.get(failure, (None, None, 0))
        if step and re.search(rf" {step}\b", text) and self.tries < times:
            self.tries += 1
            text = garble(text)
            if not text:  # Enter itself was lost: KRunner stays open.
                return
        if failure == "begins-late" and " newfile" in text:
            if not self.late:  # Too busy to start it yet.
                self.late, self.open = text, False
                return
            self.run(self.late, now)
        self.run(text, now)

    def run(self, text, now):
        text = text.replace("/sys/f*/q*/by_name/opt/*steps/raw", str(steps))
        try:
            words = shlex.split(text.replace("/tmp/v", str(guest / "v")))
        except ValueError:  # No command: KRunner looks it up on the web.
            browser_open.touch()
            self.open = False
            return
        self.open = False
        settings_tried.unlink(missing_ok=True)
        was_open = welcome_open.exists()
        self.process = subprocess.Popen(words, env=guest_env, cwd=home, stdin=subprocess.DEVNULL)
        # Until it is over, or waits for what the harness does next.
        name = re.search(r" (\w+)(?: \d)?$", words[-1] if words[1] == "-c" else text)
        word = {"welcome": "single", "finish": "open", "apps": "panels", "openvesper": "watching",
                "opentext": "watching", "openbaloo": "watching"}.get(name and name[1])
        words_said = len([line for line in said() if line.split()[0] == word])
        wait_real(lambda: self.done() or settings_tried.exists() or
                  len([line for line in said() if line.split()[0] == word]) > words_said)
        if welcome_open.exists() and not was_open:
            welcome.page = welcome.focus = 0
        if appearance.read_text() == "dark":
            screen.dark_at = screen.dark_at or now
        if "newfile" in words and failure == "late-setup":
            (fixtures / "clock").write_text("598")
        if "vesper" in words and failure == "late-settings":
            (fixtures / "clock").write_text("535")

    def done(self):
        return self.process.poll() is not None

class Welcome:
    """The window as the QML tests describe it: its pages, Tab order and buttons."""

    order = (("heading", "install", "try"), ("heading", "finish", "settings", "back"))
    lost = {"welcome-lost-key": ("alt-right", 1), "install-lost": ("ret", 1), "try-lost": ("tab", 2),
            "finish-lost": ("tab", 3)}

    def __init__(self):
        self.page = self.focus = 0
        self.opened_at = 0
        self.seen = {}

    def open(self):
        return welcome_open.exists() or calamares.exists()

    def start_installer(self, now):
        if failure == "no-installer" or calamares.exists():
            return
        calamares.touch()
        self.opened_at = now
        wait_real(krunner.done)

    def key(self, key, char, now):
        with (fixtures / "welcome-keys").open("a") as log:
            print(key, file=log)
        assert not char, key
        self.seen[key] = self.seen.get(key, 0) + 1
        if failure == "welcome-no-focus" or self.lost.get(failure) == (key, self.seen[key]):
            return
        if calamares.exists():
            return  # The installer has the keyboard.
        order = self.order[self.page]
        if key in ("alt-left", "alt-right"):
            self.page, self.focus = int(key == "alt-right"), 0
        elif key == "tab":
            self.focus = self.focus % (len(order) - 1) + 1
        elif key != "esc":  # Escape does nothing.
            assert key == "ret", key
            action = order[self.focus]
            if action == "install":
                self.start_installer(now)
            elif action == "try" and failure == "try-broken":
                pass
            elif action == "try" and failure == "try-closes":
                welcome_open.unlink()
            elif action in ("try", "back"):
                self.page, self.focus = 1 - self.page, 0
            elif action == "finish":
                if failure != "welcome-stays":
                    welcome_open.unlink()
                wait_real(krunner.done)

    def frame(self, now):
        if calamares.exists():
            if failure in ("installer-behind", "installer-faded", "installer-thin"):
                return failure
            return "installer" if now - self.opened_at >= 3 else "welcome-focus"
        if self.page == 1:
            return "welcome-next"
        return "welcome-focus" if self.seen else "welcome-live"

class Settings:
    """Vesper Settings: its search field, and the File Search page with Back focused."""

    def __init__(self):
        self.reset()
        self.losses = 1 if failure == "search-lost" else 0

    def reset(self):
        self.text, self.page, self.focus = "", False, None

    def open(self):
        return settings_open.exists()

    def key(self, key, char, now):
        if key == "alt-f4":
            assert self.focus == "switched"
            settings_open.unlink()
            self.reset()
            screen.close(now, "settings")
        elif self.page:
            if key == "tab":
                assert any(line.startswith("page ") for line in said()[-1:] + said()[-2:-1]), said()
                self.focus = "switch"
            else:
                assert key == "spc" and self.focus == "switch", key
                choose("baloo" if "=true" in config.read_text() else "vesper")
                self.focus = "switched"
                wait_real(krunner.done)
        elif key == "ctrl-a":
            self.text = ""
        elif key == "ret":
            if self.text == "file search" and failure != "no-page":
                self.page = True
                pages = len([line for line in said() if line.startswith("page ")])
                search_lock.touch()  # The page reads the helper.
                wait_real(lambda: len([line for line in said() if line.startswith("page ")]) > pages)
        elif char == "f" and self.losses:
            self.losses -= 1
        else:
            assert char, key
            self.text += char

def in_one_step(path, text):
    """The guest's programs wait for the file or read it meanwhile, and must not find it empty."""
    new = path.with_name(path.name + ".new")
    new.write_text(text)
    new.replace(path)

class Screen:
    """The desktop with the dock, the launcher and the apps they open."""

    def __init__(self):
        self.launcher = self.konsole = self.editor = self.app = self.closed = None
        self.chip = 0  # The launcher's category; it stays when the launcher closes.
        self.opens = self.launches = self.files = self.dark_at = 0
        self.log_keys = True
        self.exit_text = ""

    def show(self, app, title):
        """KWin knows the window from now on."""
        in_one_step(app_window, f"{{app}} {app} 50 KIND {title}\n")

    def open_app(self, app, word):
        self.app = word
        self.show(app, "An app")
        if (failure, word) != ("grid-other", "grid"):  # The step never names the wrong app.
            heard(word)

    def close(self, now, what):
        app_window.unlink(missing_ok=True)
        self.closed = (now, what)

    def probe(self):
        return next(home.glob("vesperprobe-*.txt"))

    def key(self, key, char, now):
        if self.log_keys and key != "alt-f2":
            with (fixtures / "keys").open("a") as log:
                print(f"sendkey {key}", file=log)
        if key == "meta_l":
            assert not self.launcher
            self.opens += 1
            self.launcher, self.closed = {"opened": now, "text": ""}, None
            if self.probes():
                assert now - self.setup_at >= 5  # Time to index the file.
        elif self.launcher:
            self.launcher_key(key, char, now)
        elif self.editor:
            self.editor_key(key, char, now)
        elif self.konsole:
            self.konsole_key(key, char, now)
        elif self.app:
            assert key == "alt-f4", key
            self.close(now, "app")
            wait_real(krunner.done) if self.app == "grid" else heard(self.app + "closed")
            self.app = None
        elif key == "meta_l-1":
            if failure != "dock-dead":
                self.open_app("org.kde.dolphin", "dock")
        else:
            assert char or key in ("esc", "ret", "ctrl-a", "ctrl-s"), key

    def probes(self):
        return list(home.glob("*probe-*.txt"))

    def launcher_key(self, key, char, now):
        text = self.launcher["text"]
        if key == "esc":
            if text == "konsole" and self.opens == 1:
                assert now - self.launcher["typed"] >= 8
            self.launcher = None
            self.close(now, "closed")
        elif key == "ctrl-a":
            self.launcher["text"] = ""
        elif key == "ret" and self.probes():
            assert now - self.launcher["typed"] >= 5
            self.files += 1
            search = "vesper" if "=true" in config.read_text() else "baloo"
            found = [home / text] if (home / text).is_file() else []
            if search == "vesper" and (guest / "texts-read").exists() and failure != "launcher-no-text":
                found = found or [file for file in home.glob("*.txt") if text in file.read_text()]
            if found and failure != "missing-result":
                self.launcher = None
                if failure == f"stale-{search}":  # The launcher missed the switch.
                    search = "baloo" if search == "vesper" else "vesper"
                if failure != "no-window":
                    self.editor = {"opened": now, "text": found[0].read_text()}
                    self.show("org.kde.kwrite", f"{found[0].name} - KWrite")
                in_one_step(opened_from, {"vesper": "org.vesper.Search", "baloo": "org.kde.runners.baloo"}[search])
                wait_real(krunner.done)
        elif key == "tab":
            if failure == "tab-lost" and not self.chip:
                self.chip = -1
            else:
                self.chip = 1
        elif key == "ret" and not text:
            assert self.chip == 1
            if failure != "grid-dead":
                self.launcher = None
                self.open_app("org.kde.ark" if failure == "grid-other" else "org.kde.kate", "grid")
        elif key == "ret":
            assert now - self.launcher["typed"] >= 8
            self.launches += 1
            if text == "konsole":
                self.launcher, self.konsole = None, {"opened": now}
                if failure == "other-terminal":  # It has Konsole's colors.
                    self.show("org.example.terminal", "A terminal")
                else:
                    self.show("org.kde.konsole", "~ : bash - Konsole")
                    heard("konsole")
        elif key != "ctrl-s":
            assert char and now - self.launcher["opened"] >= 2, key
            if failure == "launch-lost" and self.opens == 2 and char == "s":
                return
            self.launcher.update(text=text + char, typed=now)

    def konsole_key(self, key, char, now):
        if key == "ret":
            if self.exit_text == "exit":
                self.konsole, self.log_keys = None, False
                self.close(now, "after")
                heard("konsoleclosed")
                if failure == "after":
                    self.log_keys = True
            self.exit_text, self.exits = "", True
        elif char:
            if failure == "exit-lost" and char == "t" and not hasattr(self, "exits"):
                return
            self.exit_text += char
        else:
            assert key == "esc", key

    def editor_key(self, key, char, now):
        if key == "ctrl-a":
            assert now - self.editor["opened"] >= 4
            self.editor["text"] = ""
        elif key == "ctrl-s":
            text = self.editor["text"]
            assert text.startswith("edited-")
            target = home / "other.txt" if failure == "wrong-file" else self.probe()
            target.write_text((text[:9] if failure == "lost-keys" and self.files == 1 else text) + "\n")
        elif key == "alt-f4":
            assert re.fullmatch(r"ok \d+ (saved|opentext|openbaloo)", said()[-1]), said()
            self.editor = None
            self.close(now, "editor")
        elif char:
            self.editor["text"] += char
        else:
            assert key == "esc", key

    def frame(self, now):
        if settings.open():
            return "konsole"
        if self.launcher:
            text = self.launcher["text"]
            if text == "konsole" and self.opens == 1:
                # "search": typing changed nothing on screen.
                return {"search": "dim-" + suffix, "small": "search-small",
                        "dismissed": suffix}.get(failure, "search-" + suffix)
            if self.chip == 1 and not text and not self.probes():
                return "search-" + suffix
            blocked = {"open": 1, "reopen": 2}.get(failure) == self.opens
            dim = text or now - self.launcher["opened"] >= 2 and not blocked
            return ("dim-" if dim else "half-") + suffix
        if self.editor or self.app:
            return "konsole"
        if self.konsole:
            shown = now - self.konsole["opened"] >= 4 and failure != "launch"
            return "konsole" if shown else "konsole-pending"
        if appearance.read_text() == "dark":
            return "dark-desktop" if dark_after and now - self.dark_at >= dark_after else "dark-pending"
        if self.closed and (now - self.closed[0] < 6 or failure == self.closed[1]):
            restored = now - self.closed[0] >= 3 and failure != self.closed[1]
            return ("recovered-" if restored else "partial-") + suffix
        if not self.opens:  # The empty desktop once Welcome is closed.
            (fixtures / "desktop-at").write_text(str(now))
        return final

krunner, welcome, settings, screen = KRunner(), Welcome(), Settings(), Screen()
controls = ("meta_l-1", "alt-f2", "alt-f4", "alt-left", "alt-right", "ctrl-a", "ctrl-s", "esc", "meta_l", "ret", "tab")
symbols = {"spc": " ", "minus": "-", "apostrophe": "'", "dot": ".",
           "slash": "/", "shift-grave_accent": "~", "shift-dot": ">",
           "shift-7": "&", "shift-backslash": "|", "semicolon": ";", "equal": "=",
           "shift-8": "*", "shift-9": "(", "shift-0": ")", "shift-apostrophe": '"', "shift-minus": "_"}

def press(key, now):
    char = ""
    if key not in controls:
        char = symbols.get(key, key.removeprefix("shift-").upper() if key.startswith("shift-") else key)
        assert len(char) == 1, key
    if key == "alt-f2" or krunner.open:
        krunner.key(key, char, now)
        if any(re.fullmatch(r"ok \d+ newfile", line) for line in said()) and not hasattr(screen, "setup_at"):
            screen.setup_at = now
    elif not browser_open.exists():
        window = welcome if welcome.open() else settings if settings.open() else screen
        window.key(key, char, now)

prompt = b"\r\n(qemu) "
with socket.socket(fileno=int(os.environ["BOOT_TEST_HMP_SERVER"])) as conn, conn.makefile("rb") as stream:
    for greeting_request in stream:
        assert greeting_request == b"\n", greeting_request
        conn.sendall(b"QEMU test monitor" + prompt)
        command = stream.readline().rstrip(b"\r\n").decode()
        now = int((fixtures / "clock").read_text())
        if command == "quit":
            (fixtures / "quit-at").write_text(str(now))
            break
        if command.startswith("sendkey "):
            press(command.split()[1], now)
        elif command == "screendump frame.png -f png":
            if frames:
                frame = frames.pop(0)
            elif browser_open.exists():
                frame = "konsole"
            else:
                frame = welcome.frame(now) if welcome.open() else screen.frame(now)
            shutil.copyfile(fixtures / f"{frame}.png", "frame.png")
        else:
            raise ValueError(f"unexpected HMP command: {command!r}")
        conn.sendall(prompt)
PY
chmod +x "$work/bin/"*

if PATH="$work/bin:$PATH" OVMF_DIR="$incomplete_ovmf" \
    sh tests/boot/boot-smoke.sh "$work/live.iso" "$work/missing-firmware" 1 \
    >"$work/out" 2>"$work/error"; then
    echo 'FAIL: accepted an OVMF directory with missing VARS firmware' >&2
    exit 1
fi
if ! grep -Fq "result=no readable OVMF CODE/VARS pair in $incomplete_ovmf" "$work/error"; then
    cat "$work/error" >&2
    exit 1
fi
echo 'PASS: rejects an OVMF directory with an incomplete firmware pair'

boot_case() {
    name=$1
    desktop_at_30=$2
    final_frame=$3
    expected_status=$4
    expected_reason=$5
    shift 5
    output=$work/$name
    status=0
    echo 0 >"$work/clock"
    : >"$work/keys"
    : >"$work/welcome-keys"
    : >"$work/guest-lines"
    rm -f "$work/desktop-at"
    PATH="$work/bin:$PATH" OVMF_DIR="$ovmf" \
        BOOT_TEST_AT_30="$desktop_at_30" BOOT_TEST_FINAL="$final_frame" \
        BOOT_TEST_LAUNCHER_FAILURE="${launcher_failure:-}" BOOT_TEST_SECONDS="${boot_seconds:-31}" \
        BOOT_TEST_DARK_AFTER="${dark_after:-0}" BOOT_TEST_PROFILE="${profile:-full}" \
        "$BOOT_TEST_PYTHON" -I "$work/hmp.py" launch \
        sh tests/boot/boot-smoke.sh "$work/live.iso" "$output" "${boot_seconds:-31}" '#eceef1' "$@" \
        >"$work/out" 2>"$work/boot.log" || status=$?
    reason=$(sed -n 's/^boot-smoke: .* result=//p' "$work/boot.log")
    # The guest's boot timing report: a third UART into OUTDIR, asked for both ways.
    for arg in file:artifacts/boot-profile.txt name=opt/org.vesper.boot-profile,string=1 \
        type=11,value=io.systemd.credential:vesper.boot-profile=1 \
        name=opt/org.vesper.boot-steps,file=steps.sh; do
        grep -Fxq -- "$arg" "$work/qemu-args" ||
            { echo "FAIL: $name: QEMU was not given $arg" >&2; exit 1; }
    done
    # It is saved without the UART's carriage returns; cut short after a passing boot, it is
    # a warning.
    grep -Fxq '12.00 profile started' "$output/boot-profile.txt" ||
        { echo "FAIL: $name: boot-profile.txt still has carriage returns, or is missing" >&2; exit 1; }
    warned=no
    if grep -q '^::warning::the guest did not finish its boot report' "$work/out"; then warned=yes; fi
    expected_warning=no
    if [ "$status" -eq 0 ] && [ "${profile:-full}" = partial ]; then expected_warning=yes; fi
    [ "$warned" = "$expected_warning" ] ||
        { echo "FAIL: $name: boot report warning: $warned, expected $expected_warning" >&2; exit 1; }
    # The harness's own timings: QEMU's start on its clock (0 here), the first desktop
    # frame and the result.
    expected_desktop=
    case $desktop_at_30 in desktop|filled-bar|at-threshold) expected_desktop=30 ;; esac
    printf 'qemu_start_epoch=0\ndesktop_at=%s\nresult=%s\n' "$expected_desktop" "$reason" |
        cmp -s - "$output/boot-timing.txt" || {
            echo "FAIL: $name: boot-timing.txt does not record start, desktop and result:" >&2
            cat "$output/boot-timing.txt" >&2
            exit 1
        }
    rm -f "$work/qemu-args"
    if [ "${boot_seconds:-31}" -ge 420 ] && [ "$expected_status" -ne 0 ]; then
        [ ! -e "$output/final.png" ]
    else
        cmp "$work/$final_frame.png" "$output/final.png"
    fi
    if [ "$status" -ne "$expected_status" ] ||
       ! printf '%s\n' "$reason" | grep -Eq "$expected_reason" ||
       ! cmp -s "$work/dark.png" "$output/shot-0000s.png" ||
       ! cmp -s "$work/$desktop_at_30.png" "$output/shot-0030s.png"; then
        printf 'FAIL: %s (expected status %s and reason "%s", got status %s)\n' \
            "$name" "$expected_status" "$expected_reason" "$status" >&2
        cat "$work/boot.log" >&2
        if [ -s "$output/qemu.log" ]; then cat "$output/qemu.log" >&2; fi
        exit 1
    fi
    case $reason in
        pass,*) check_steps ;;
    esac
    : >"$work/keys.expected"
    case $reason in
        'UI checks exceeded their deadline'|'the guest never started "vesper"'*|'Vesper Settings did not open'*|'the File Search page did not open'*|"the top bar or the dock is not Vesper's"*|'searching for Konsole opened '*|'Meta+1 did not '*|'Enter in the launcher'*|'switch failed:'*|'file probe setup failed:'*|'file probe failed:'*|'search inside documents failed:'*|'switch back failed:'*|'pass,'*|'dark mode not reached:'*|'launcher did not '*|'typing did not '*|'launcher dismissed '*|'desktop did not recover '*)
            suffix=desktop
            [ "$final_frame" != at-threshold ] || suffix=threshold
            printf 'sendkey %s\n' meta_l >>"$work/keys.expected"
            if [ "${launcher_failure:-}" = open ]; then
                cmp "$work/half-$suffix.png" "$output/launcher.png"
                [ "$(cat "$work/clock")" -eq $(($(cat "$work/desktop-at") + 30)) ]
                [ ! -e "$output/launcher-search.png" ]
                [ ! -e "$output/launcher-closed.png" ]
            elif [ "${launcher_failure:-}" = search ] || [ "${launcher_failure:-}" = small ] ||
                 [ "${launcher_failure:-}" = dismissed ]; then
                cmp "$work/dim-$suffix.png" "$output/launcher.png"
                case $launcher_failure in
                    search) search_frame=dim-$suffix ;;
                    small) search_frame=search-small ;;
                    dismissed) search_frame=$suffix ;;
                esac
                cmp "$work/$search_frame.png" "$output/launcher-search.png"
                printf 'sendkey %s\n' k o n s o l e >>"$work/keys.expected"
                [ ! -e "$output/launcher-closed.png" ]
            else
                cmp "$work/dim-$suffix.png" "$output/launcher.png"
                cmp "$work/search-$suffix.png" "$output/launcher-search.png"
                printf 'sendkey %s\n' k o n s o l e esc >>"$work/keys.expected"
                if [ "${launcher_failure:-}" = closed ]; then
                    cmp "$work/partial-$suffix.png" "$output/launcher-closed.png"
                    [ "$(cat "$work/clock")" -eq $(($(cat "$work/desktop-at") + 2 + 8 + 20)) ]
                else
                    cmp "$work/recovered-$suffix.png" "$output/launcher-closed.png"
                    check_launch
                fi
            fi ;;
    esac
    if [ "$#" -eq 0 ]; then
        check_keys
    fi
}

# What the guest said in a run that passed, without the steps' output: every step began once,
# in this order, and ended well. A second try may add steps.
check_steps() {
    set -- welcome endinstaller finish apps vesper newfile openvesper saved texts opentext baloo isbaloo openbaloo
    if [ -n "${dark_after:-}" ]; then set -- "$@" dark; fi
    if [ "${boot_seconds:-31}" -ge 420 ]; then set -- "$@" light; fi
    n=0
    for step do
        n=$((n + 1))
        echo "begin $n $step"
        case $step in
            welcome) printf '%s\n' "single $n $step" "installer $n $step" ;;
            finish) echo "open $n $step" ;;
            apps) printf "%s $n $step\n" panels konsole konsoleclosed dock dockclosed 'grid'; ;;
            openvesper | opentext | openbaloo) echo "watching $n $step" ;;
            vesper | baloo) echo "page $n $step" ;;
        esac
        echo "ok $n $step"
    done >"$work/steps.expected"
    grep -v '^[0-9][0-9]*|' "$output/guest-steps.log" | sed 's/^\(grid .*\): org.kde.kate$/\1/' >"$work/steps"
    if [ -z "${more_steps:-}" ]; then diff -u "$work/steps.expected" "$work/steps"; fi
    if grep -v '^[0-9][0-9]*|' "$output/guest-steps.log" | sort | uniq -d | grep .; then
        echo "FAIL: $name: the guest did these twice" >&2
        exit 1
    fi
}

# The first Esc recovery finishes 2 + 8 + 3 = 13 s after the empty desktop appears; then the
# step that watches the apps is started, in 2 + 2 + 2 s.
check_launch() {
    recovered_at=$(($(cat "$work/desktop-at") + 19))
    if [ "${launcher_failure:-}" = no-clock ]; then return; fi
    printf 'sendkey %s\n' meta_l >>"$work/keys.expected"
    if [ "${launcher_failure:-}" = reopen ]; then
        cmp "$work/half-$suffix.png" "$output/launcher-reopened.png"
        [ "$(cat "$work/clock")" -eq $((recovered_at + 30)) ]
        return
    fi
    cmp "$work/dim-$suffix.png" "$output/launcher-reopened.png"
    printf 'sendkey %s\n' k o n s o l e ret >>"$work/keys.expected"
    case ${launcher_failure:-} in
        launch | launch-lost)  # Twice, after Escape and 3 s.
            printf 'sendkey %s\n' esc meta_l k o n s o l e ret >>"$work/keys.expected"
            recovered_at=$((recovered_at + 2 + 8 + 30 + 3)) ;;
    esac
    if [ "${launcher_failure:-}" = launch ]; then
        cmp "$work/konsole-pending.png" "$output/launcher-launched.png"
        [ "$(cat "$work/clock")" -eq $((recovered_at + 2 + 8 + 30)) ]
        return
    fi
    cmp "$work/konsole.png" "$output/launcher-launched.png"
    if [ "${launcher_failure:-}" = other-terminal ]; then return; fi
    printf 'sendkey %s\n' e x i t ret >>"$work/keys.expected"
    case ${launcher_failure:-} in
        after | exit-lost) printf 'sendkey %s\n' e x i t ret >>"$work/keys.expected" ;;
    esac
    if [ "${launcher_failure:-}" = after ]; then
        cmp "$work/partial-$suffix.png" "$output/launcher-after.png"
        [ "$(cat "$work/clock")" -eq $((recovered_at + 2 + 8 + 4 + 20 + 20)) ]
    else
        cmp "$work/recovered-$suffix.png" "$output/launcher-after.png"
    fi
}

# The keys the launcher and Konsole got.
check_keys() {
    diff -u "$work/keys.expected" "$work/keys"
    printf 'PASS: %s\n' "$name"
}

light_pass='^pass, desktop reached at 30s and still showing at the end, Welcome opened at login and started the installer, launcher opened after 2s and closed after 3s, Konsole launched after 4s, dock and app grid opened apps \(org\.kde\.kate\), indexed file opened and saved, file found by its text, in the launcher too, switched in Settings and back'

# Welcome: each lost key is made up for, with a warning where a step was repeated.
welcome_case() {
    failure=$1
    shift
    (more_steps=yes launcher_failure=$failure boot_case "$failure" desktop desktop "$@")
}
warned() { grep -q "^::warning::$1 needed a second try" "$work/out" || { echo "FAIL: no warning: $1" >&2; exit 1; }; }

# A line cut short must not run another step.
steps=$(sed -n "s/^all_steps='\(.*\)'$/\1/p" tests/boot/guest-steps.sh)
[ "$(echo "$steps" | wc -w)" -ge 11 ]
for step in $steps; do
    grep -q "^step_$step() {" tests/boot/guest-steps.sh || { echo "FAIL: no step_$step" >&2; exit 1; }
    for other in $steps; do
        case $other in "$step"?*) echo "FAIL: step $step is the start of $other" >&2; exit 1 ;; esac
    done
done

# A step whose line arrives garbled starts nothing: it is typed again, with a warning, and
# runs once. typed NAME COUNT: how often its line was typed.
typed_again() { grep -q "^::warning::the guest did not start \"$1\" within 15s: typing its line again ($2)" "$work/out"; }
typed() { [ "$(grep -c " $1\( [23]\)*'*\$" "$work/guest-lines")" -eq "$2" ]; }

# What the guest knows goes with a failure: a step's own output, and the services and the journal.
report_has() { grep -Fxq -- "$1" "$output/guest-report.log" || { echo "FAIL: $name: guest-report.log has no: $1" >&2; exit 1; }; }

dark_pass="${light_pass}, dark mode after [0-9]+s$"

# The groups. Each runs by itself, in any order; "work" is its folder.
group_clean() {
boot_case 'desktop stays visible' desktop desktop 0 \
    "${light_pass}$"
if grep '^::warning' "$work/out"; then echo 'FAIL: a clean run warns' >&2; exit 1; fi
[ ! -e "$output/guest-report.log" ]
# The keys Welcome got, without those KRunner had: the order the QML tests fix.
printf '%s\n' alt-right alt-left tab ret tab ret tab ret | diff -u - "$work/welcome-keys"
# Only the first line, which copies the steps from fw_cfg, is longer than 25 characters.
sed 1d "$work/guest-lines" | awk 'length > 25 { print; bad = 1 } END { exit bad }'
}

group_welcome_lost() {
welcome_case welcome-lost-key 0 "${light_pass}$"
welcome_case install-lost 0 "${light_pass}$"
warned 'Install Vesper'
welcome_case try-lost 0 "${light_pass}$"
warned 'closing Welcome'
}

group_welcome_fails() {
welcome_case finish-lost 0 "${light_pass}$"
warned 'closing Welcome'
welcome_case welcome-not-shown 1 '^Welcome did not open at login within 90s'
welcome_case welcome-mode 1 '^Welcome did not open with the live pages and the installer'
welcome_case welcome-no-focus 1 '^Welcome does not have the keyboard at login'
welcome_case second-window 1 '^starting Welcome again did not leave exactly one window\. The guest says: starting Welcome again left 2 Welcome windows, not one'
welcome_case no-installer 1 '^Install Vesper in Welcome did not start the installer'
welcome_case installer-behind 1 '^the installer did not show over Welcome within 40s: .* in 0\.079 of the middle: it is behind Welcome$'
welcome_case installer-faded 1 '^the installer did not show over Welcome within 40s: .* in 0\.038 of the middle: it is behind Welcome$'
welcome_case installer-thin 1 '^the installer did not show over Welcome within 40s: .* in 0\.1974[0-9]* beside Welcome, less than '
}

group_welcome_ends() {
welcome_case installer-no-window 1 '^the window over Welcome is not the installer .* The guest says: calamares opened no window\. Open: org.vesper.welcome.qml \(active: Welcome to Vesper\) '
welcome_case try-closes 1 '^Welcome did not close with Try it first and Start using Vesper .* The guest says: Welcome.s window did not stay open for its Network page'
welcome_case try-broken 1 '^Welcome did not close with Try it first and Start using Vesper'
welcome_case installer-stays 1 '^the installer did not end.* The guest says: vesper-install still holds its lock 10s after'
welcome_case welcome-stays 1 '^Welcome did not close with Try it first and Start using Vesper .* The guest says: Welcome is still open'
}

group_lines_lost() {
(launcher_failure=first-line-lost boot_case 'the first line loses its last key' desktop desktop 0 "${light_pass}$"
 typed_again welcome step-1-welcome-1.png
 typed welcome 2
 cmp "$work/konsole.png" "$output/step-1-welcome-1.png")
(launcher_failure=line-lost boot_case 'the line that opens Settings loses a key' desktop desktop 0 "${light_pass}$"
 typed_again vesper step-5-vesper-1.png
 typed vesper 2
 cmp "$work/desktop.png" "$output/step-5-vesper-1.png")
(launcher_failure=line-lost-twice boot_case 'a line starts its step at the third try' desktop desktop 0 "${light_pass}$"
 typed_again newfile step-6-newfile-2.png
 typed newfile 3)
}

group_lines_late() {
(launcher_failure=number-doubled boot_case "a step's number arrives doubled" desktop desktop 0 "${light_pass}$"
 typed newfile 2)
# check_steps sees that it ran once.
(launcher_failure=begins-late boot_case 'a step begins only when its line is typed again' desktop desktop 0 "${light_pass}$"
 typed newfile 2)
}

group_lines_never() {
(launcher_failure=line-always-lost boot_case 'a step never starts' desktop desktop 1 \
    '^the guest never started "vesper": its line was typed into KRunner three times \(step-5-vesper-\*\.png\)$'
 typed vesper 3
 for try in 1 2 3; do [ -s "$output/step-5-vesper-$try.png" ]; done
 if grep ' 5 ' "$output/guest-steps.log"; then exit 1; fi)
(launcher_failure=step-hangs boot_case 'a step hangs' desktop desktop 1 \
    '^file probe setup failed: .* The guest says: not done after 400s \(guest-report\.log\)$'
 # Its failure ends the wait at once.
 [ "$(cat "$work/clock")" -eq "$(cat "$work/line-at")" ])
(launcher_failure=late-switch boot_case 'the switch is late' desktop desktop 0 "${light_pass}$")
(more_steps=yes launcher_failure=lost-keys boot_case 'keys lost in the edit, all of it again' desktop desktop 0 "${light_pass}$"
 grep -q '^::warning::the file check needed a second try' "$work/out"
 [ -f "$output/file-vesper-results-1.png" ])
}

group_desktop() {
boot_case 'desktop disappears' desktop below-threshold 1 '^desktop lost:'
boot_case 'idle lock screen at the end' desktop lock-screen 1 \
    '^desktop lost: final\.png top bar rows are 1\.0 bare sky'
boot_case 'too little in the top bar at the end' desktop empty-bar 1 \
    '^desktop lost: final\.png top bar rows are 0\.99 bare sky'
boot_case 'just enough in the top bar at the end' desktop bare-bar 0 "${light_pass}$"
(boot_seconds=420 boot_case 'a top bar with a background' filled-bar filled-bar 1 \
    '^the top bar has a background: only 0\.79958[0-9]* of its rows in baseline\.png is bare sky')
boot_case 'desktop never appears' dark dark 1 '^desktop not reached:'
boot_case 'exactly 10% light sky' at-threshold at-threshold 0 \
    "${light_pass}$"
}

group_launcher() {
(launcher_failure=open boot_case 'launcher never dims' desktop desktop 1 \
    '^launcher did not open within 30s: launcher\.png fraction .* never fell below half of ')
(launcher_failure=search boot_case 'typing changes nothing' desktop desktop 1 \
    '^typing did not change the launcher:')
(launcher_failure=small boot_case 'typing changes less than two percent' desktop desktop 1 \
    '^typing did not change the launcher:')
(launcher_failure=dismissed boot_case 'typing dismisses launcher' desktop desktop 1 \
    '^launcher dismissed while typing')
(launcher_failure=closed boot_case 'launcher never closes' desktop desktop 1 \
    '^launcher did not close within 20s: launcher-closed\.png fraction 0\.6275 did not recover to 90% of 0\.6975$')
(launcher_failure=reopen boot_case 'launcher never reopens' desktop desktop 1 \
    '^launcher did not reopen within 30s: launcher-reopened\.png')
(launcher_failure=launch boot_case 'Konsole stays below eight percent' desktop desktop 1 \
    '^launcher did not launch Konsole within 30s, twice: launcher-launched\.png fraction 0\.07975')
(launcher_failure=after boot_case 'desktop only partly recovers after exit' desktop desktop 1 \
    '^desktop did not recover within 20s after Konsole exited, twice: launcher-after\.png fraction 0\.6275')
}

group_konsole() {
(launcher_failure=launch-lost boot_case 'a key lost while searching for Konsole' desktop desktop 0 "${light_pass}$"
 warned 'launching Konsole'
 cmp "$work/dim-desktop.png" "$output/launcher-typed-1.png")
(launcher_failure=exit-lost boot_case 'a key lost in Konsole' desktop desktop 0 "${light_pass}$"
 warned 'closing Konsole')
}

group_windows() {
# What a window is, KWin says, not its colors.
(launcher_failure=no-clock boot_case 'the top bar has no clock' desktop desktop 1 \
    "^the top bar or the dock is not Vesper's.* The guest says: the panels have no org.kde.plasma.digitalclock: ")
(launcher_failure=other-terminal boot_case "another terminal with Konsole's colors" desktop desktop 1 \
    '^searching for Konsole opened another app \(launcher-launched\.png\)'
 cmp "$work/konsole.png" "$output/launcher-launched.png"
 grep -q '^{app} org.example.terminal 50 active ' "$output/guest-report.log" ||
     { echo "FAIL: $name: the guest's report doesn't list the terminal in front:" >&2; cat "$output/guest-report.log" >&2; exit 1; })
(launcher_failure=kwin-silent boot_case 'KWin does not answer' desktop desktop 1 \
    '^starting Welcome again did not leave exactly one window')
(launcher_failure=dock-dead boot_case 'the dock opens nothing' desktop desktop 1 \
    "^Meta\\+1 did not open the dock's first app, the file manager \\(dock-app\\.png\\)")
(launcher_failure=grid-dead boot_case "the launcher's grid opens nothing" desktop desktop 1 \
    "^Enter in the launcher's grid did not open an app of the category")
(launcher_failure=grid-other boot_case "the launcher's grid opens an app of another category" desktop desktop 1 \
    "^Enter in the launcher's grid did not open an app of the category")
(launcher_failure=tab-lost boot_case 'a key lost while choosing a category' desktop desktop 0 "${light_pass}$"
 warned 'choosing a category in the launcher')
}

group_settings() {
(launcher_failure=no-page boot_case 'no File Search page marker' desktop desktop 1 \
    '^the File Search page did not open or did not read')
(launcher_failure=search-lost boot_case "a key lost in Settings' search field" desktop desktop 0 "${light_pass}$"
 warned 'opening the File Search page'
 [ -s "$output/filesearch-vesper-1.png" ])
(launcher_failure=settings-never boot_case 'Settings never opens' desktop desktop 1 \
    '^Vesper Settings did not open within 60s \(settings-vesper\.png\) \(guest-report\.log\)$'
 typed vesper 1
 grep -q '^stub-journal -b -n 80 --no-pager _UID=' "$output/guest-report.log"
 # Its step is still running: what it printed comes from the report step.
 report_has 'stub-settings: a module is not installed'
 grep -q '^--- the guest reported' "$work/boot.log")
# Also when the report starts just before the deadline, and with nothing but the earlier
# answers when even that can't be asked for.
(boot_seconds=420 launcher_failure=late-settings boot_case 'Settings never opens, near the deadline' desktop desktop 1 \
    '^Vesper Settings did not open within 60s \(settings-vesper\.png\) \(guest-report\.log\)$'
 report_has 'stub-settings: a module is not installed'
 [ "$(cat "$work/clock")" -ge 600 ])
(launcher_failure=report-lost boot_case 'the guest gives no report' desktop desktop 1 \
    '^Vesper Settings did not open within 60s \(settings-vesper\.png\) \(guest-report\.log\)$'
 typed report 3
 report_has 'begin 5 vesper')
}

group_search() {
for failure in 'not-enabled disabled and active' 'not-active enabled and failed'; do
    (launcher_failure=${failure%% *} boot_case "$failure before search" desktop desktop 1 \
        "^switch failed: .*not enabled and running .*before any search.* The guest says: vesper-search\\.service is ${failure#* } "
     report_has 'stub-systemctl --user --no-pager --lines=20 status vesper-search.service'
     # The last thing it did: nothing was typed afterwards, and no search made.
     [ "$(tail -n 1 "$work/guest-lines")" = 'sh /tmp/v 5 vesper' ])
done
(launcher_failure=no-window boot_case 'no editor window' desktop desktop 1 \
    '^file probe failed: the launcher did not open the file .* The guest says: the active window does not show vesperprobe-[0-9a-f]{12}\.txt\. Open: none ')
# Both searches know the file: only the one that is switched on may open it.
(launcher_failure=stale-vesper boot_case "the launcher missed the switch to Vesper's search" desktop desktop 1 \
    '^file probe failed: the launcher did not open .* The guest says: the launcher got vesperprobe-[0-9a-f]{12}\.txt from org.kde.runners.baloo, not from org.vesper.Search ')
(launcher_failure=stale-baloo boot_case 'the launcher missed the switch back to Baloo' desktop desktop 1 \
    '^file probe failed: the launcher did not open .* The guest says: the launcher got balooprobe-[0-9a-f]{12}\.txt from org.vesper.Search, not from org.kde.runners.baloo ')
(launcher_failure=missing-result boot_case 'the launcher finds no file' desktop desktop 1 \
    '^file probe failed: the launcher did not open the file from the search in use \(file-vesper-results\.png\)')
(launcher_failure=wrong-file boot_case 'the editor saves another file' desktop desktop 1 \
    '^file probe failed: .* The guest says: vesperprobe-[0-9a-f]{12}\.txt does not hold what was typed'
 report=$output/guest-report.log
 grep -Eq 'vesperprobe-[0-9a-f]{12}\.txt$' "$report"
 report_has original
 report_has 'vesper-searchEnabled=true'
 grep -q '^stub-journal -b -n 80 --no-pager _UID=' "$report"
 grep -Eq '^stub-index query vesperprobe-[0-9a-f]{12}\.txt$' "$report"
 report_has 'stub-index ctl status')
}

group_texts() {
(launcher_failure=no-text boot_case 'no file found by its text' desktop desktop 1 \
    '^search inside documents failed: the guest did not find a file by its text.* The guest says: no file found by its text; status: stub-index ctl status')
(launcher_failure=launcher-no-text boot_case 'the launcher finds no file by its text' desktop desktop 1 \
    '^file probe failed: the launcher did not open the file from the search in use \(file-text-results\.png\)')
(launcher_failure=text-stays boot_case 'the text of documents stays' desktop desktop 1 \
    '^switch back failed: .* The guest says: the text of documents is still there')

(profile=partial boot_case 'boot report cut short' desktop desktop 0 "$light_pass")
(profile=partial launcher_failure=no-window boot_case 'boot report cut short, failing boot' desktop desktop 1 \
    '^file probe failed: the launcher did not open the file ')
}

group_dark() {
dark_after=7 boot_case 'dark after a while' desktop desktop 0 "${light_pass}, dark mode after 1[0-9]s$" '#27384A'
check_keys
cmp "$work/dark-desktop.png" "$output/dark.png"
(dark_after=0 boot_case 'dark never appears' desktop desktop 1 \
    '^dark mode not reached: dark\.png has fraction 0\.09975 near #27384A 90s after vesper-appearance finished' '#27384A'
 check_keys
 cmp "$work/dark-pending.png" "$output/dark.png"
 typed dark 1)
(launcher_failure=dark-fails boot_case 'the switch to dark fails' desktop desktop 1 \
    '^dark mode not reached: .* The guest says: vesper-appearance --mode dark failed' '#27384A'
 check_keys
 report_has 'stub-appearance: no scheme'
 [ ! -e "$output/dark.png" ])
boot_case 'light failure before dark switch' dark dark 1 '^desktop not reached:' '#27384A'
check_keys
[ ! -e "$output/dark.png" ]
}

group_deadline() {
boot_seconds=420 dark_after=1 boot_case 'all UI checks inside CI observation' desktop desktop 0 "$dark_pass" '#27384A'
check_keys
cmp "$work/desktop.png" "$output/baseline.png"
cmp "$work/desktop.png" "$output/light-restored.png"
[ "$(cat "$work/quit-at")" -eq 420 ]
for second in $(seq 0 30 420); do
    [ -s "$output/$(printf 'shot-%04ds.png' "$second")" ]
done

(boot_seconds=420 launcher_failure=late-setup boot_case 'index wait would exceed CI deadline' desktop desktop 1 \
    '^UI checks exceeded their deadline$'
 [ "$(cat "$work/clock")" -eq 598 ]
 [ ! -e "$output/file-vesper-launcher.png" ])
}

all_groups='clean welcome_lost welcome_fails welcome_ends lines_lost lines_late lines_never desktop launcher konsole windows settings search texts dark deadline'
groups=$(echo ${BOOT_TEST_GROUPS:-$all_groups})
[ -n "$groups" ] || { echo 'FAIL: no group of startups was chosen' >&2; exit 1; }
# One that is written but not in the list would never run.
[ "$(sed -n 's/^group_\(.*\)() {.*/\1/p' tests/shell/boot_color_test.sh)" = "$(printf '%s\n' $all_groups)" ] ||
    { echo 'FAIL: all_groups is not the list of the groups' >&2; exit 1; }

# worker: runs groups nobody has begun, one after another. A failure doesn't stop the others.
shared=$work
fixtures=$(ls "$shared")
worker() {
    for group in $groups; do
        mkdir "$shared/group-$group" 2>/dev/null || continue
        set +e
        (
            set -e
            work=$shared/group-$group
            BOOT_TEST_WORK=$work
            TMPDIR=$work
            ovmf=$work/ovmf
            for file in $fixtures; do cp -R "$shared/$file" "$work/"; done
            "group_$group"
        ) >"$shared/$group.said" 2>&1
        echo "$?" >"$shared/$group.status"
        set -e
    done
}

jobs=${BOOT_TEST_JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)}
[ "$jobs" -le 12 ] || jobs=12
while [ "$jobs" -gt 0 ]; do
    worker &
    workers="$workers $!"
    jobs=$((jobs - 1))
done
wait
workers=
failed=
for group in $groups; do
    cat "$shared/$group.said" || :
    if [ "$(cat "$shared/$group.status" 2>/dev/null)" != 0 ]; then
        echo "FAIL: group $group (alone: BOOT_TEST_GROUPS=$group sh tests/shell/boot_color_test.sh)" >&2
        failed="$failed $group"
    fi
done
[ -z "$failed" ] || exit 1
if [ "$groups" = "$all_groups" ]; then groups='every group'; fi
echo "PASS: startups: $groups"
