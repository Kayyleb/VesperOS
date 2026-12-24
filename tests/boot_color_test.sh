#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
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

# Overall fraction cutoff is 10% (400 of 4000 pixels); the top bar must be under half
# sky (under 1200 of its 2400 pixels).
frame("dark", 0, 0, 0)
# Overall 2790/4000; bar 1190/2400 = 0.4958. Counting row 3 or row 28 as bar would
# give 1290/2500 = 0.516 and fail, so the row range is checked exactly.
frame("desktop", 400, 1190, 1200)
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
# Exactly half the bar is sky, including both boundary rows. Dropping rows 4
# and 27 together must not turn this rejection into a pass.
sky_row = b"\0" + bytes(target) * 100
black_row = bytes(301)
png("bar-half.png", 100, 40, 8, 2,
    black_row * 4 + sky_row * 6 + black_row * 12 + sky_row * 6 + black_row * 12)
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
check_rows desktop 4 28 1190 2400
check_rows desktop 0 4 400 400
check_rows desktop 28 40 1200 1200
check_rows desktop 0 40 2790 4000
check_rows desktop 3 28 1290 2500
check_rows desktop 4 29 1290 2500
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
echo 'PASS: --diff reports the changed-pixel share, compares channels strictly above 24, rejects mismatched frames'

ovmf=$work/ovmf
incomplete_ovmf=$work/ovmf-incomplete
mkdir "$work/bin" "$ovmf" "$incomplete_ovmf"
: >"$ovmf/OVMF_CODE_4M.fd"
: >"$ovmf/OVMF_VARS_4M.fd"
: >"$incomplete_ovmf/OVMF_CODE_4M.fd"
BOOT_TEST_MKTEMP=$(command -v mktemp)
BOOT_TEST_PYTHON=$(command -v python3)
BOOT_TEST_WORK=$work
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
cat "$BOOT_TEST_WORK/clock"
SH
cat >"$work/bin/sleep" <<'SH'
#!/bin/sh
read -r now <"$BOOT_TEST_WORK/clock"
echo "$((now + $1))" >"$BOOT_TEST_WORK/clock"
SH

# Use an anonymous socket pair so the HMP exchange works in sandboxes that
# prohibit binding Unix sockets. Only the monitor's Python invocation uses it.
cat >"$work/hmp.py" <<'PY'
import os
import socket
import subprocess
import sys

if sys.argv[1] == "launch":
    client, server = socket.socketpair()
    with client, server:
        env = dict(os.environ, BOOT_TEST_HMP_CLIENT=str(client.fileno()),
                   BOOT_TEST_HMP_SERVER=str(server.fileno()))
        sys.exit(subprocess.call(sys.argv[2:], env=env,
                                 pass_fds=(client.fileno(), server.fileno())))


class MonitorSocket(socket.socket):
    def connect(self, address):
        assert address == "monitor.sock", address
        self.sendall(b"\n")  # Tell the server to send a new connection's greeting.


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
    exec "$BOOT_TEST_PYTHON" -I "$BOOT_TEST_WORK/hmp.py" "$@"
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
from pathlib import Path

fixtures = Path(os.environ["BOOT_TEST_WORK"])
(fixtures / "qemu-args").write_text("\n".join(sys.argv[1:]) + "\n")
# The boot report as a real UART delivers it: CRLF line endings.
launcher_failure = os.environ["BOOT_TEST_LAUNCHER_FAILURE"]
mode = "--first-login" if launcher_failure == "welcome-mode" else "--live --installer --report-shown"
report = ["== vesper-boot-profile part 1", "== marks", "12.00 profile started", "== welcome",
          f"welcome: qml6 /usr/share/vesper/welcome/Main.qml -- {mode}",
          "welcome: not shown" if launcher_failure == "welcome-not-shown" else "welcome: shown"]
if os.environ["BOOT_TEST_PROFILE"] != "partial":
    report.append("== vesper-boot-profile done")
Path("artifacts/boot-profile.txt").write_bytes("".join(line + "\r\n" for line in report).encode())
# The harness's own frames before it turns to Welcome: a long run starts at the first light one.
frames = ["dark", os.environ["BOOT_TEST_AT_30"]]
if int(os.environ["BOOT_TEST_SECONDS"]) < 420:
    frames.append(os.environ["BOOT_TEST_FINAL"])
dark_on = int(os.environ["BOOT_TEST_DARK_ON"])
suffix = "threshold" if os.environ["BOOT_TEST_FINAL"] == "at-threshold" else "desktop"
phase = None
opens = 0
typed = b""
attempt = 0
submitted = 0
probe_phase = None
probe_text = ""
choice = "baloo"
seen_pages = set()
import time  # real time, for the wait on the page marker
confirm_attempt = 0
settings_missed = False
tries = 1
home = Path.cwd() / "guest-home"
home.mkdir()
Path("probe.log").touch()
# Run the actual guest shell commands, substituting the trial switch and UART.
guest_bin = Path.cwd() / "guest-bin"
guest_bin.mkdir()
runtime = Path("guest-run/1000")
runtime.mkdir(parents=True)
config = home / ".config/krunnerrc"
config.parent.mkdir()


def set_choice(value):
    config.write_text("vesper-searchEnabled=" + ("true" if value == "vesper" else "false") + "\n")


set_choice(choice)
# Welcome and the installer: a file each while they are open, as their locks in the real guest.
welcome_open, calamares = Path("welcome-open"), Path("calamares-running")
welcome_open.touch()
for lock in ("vesper-install", "vesper-welcome"):
    (runtime / f"{lock}.lock").touch()
for program, body in {
    "vesper-settings": """
        [ "$BOOT_TEST_LAUNCHER_FAILURE" != no-page ] || exit 0
        until [ -e page-opened ]; do sleep 1; done
        touch guest-run/1000/vesper-file-search.lock""",
    "sleep": 'exec /bin/sleep 0.02',
    "vesper-welcome": "[ $# = 0 ] && touch welcome-open",
    "pgrep": """
        case "$*" in
            '-x calamares') [ -e calamares-running ] ;;
            '-xc qml6') if [ "$BOOT_TEST_LAUNCHER_FAILURE" = second-window ]; then echo 2; else echo 1; fi ;;
            *) exit 2 ;;
        esac""",
    "pkill": """
        case "$*" in
            '-x calamares') [ -e calamares-running ] && { [ "$BOOT_TEST_LAUNCHER_FAILURE" = installer-stays ] || rm calamares-running; } ;;
            '-x kcmshell6') exit 1 ;;
            *) exit 2 ;;
        esac""",
    "timeout": """
        case "$BOOT_TEST_LAUNCHER_FAILURE $*" in 'no-page '*vesper-file-search*|'no-installer '*) exit 1 ;; esac
        # The real limit, capped at 60 s: opening Settings and typing in it can take more
        # than 15 s on a slow runner, and the page marker's wait must outlast that.
        exec "$BOOT_TEST_PYTHON" -I -c 'import subprocess, sys
sys.exit(subprocess.run(sys.argv[2:], timeout=min(float(sys.argv[1]), 60)).returncode)' "$@" """,
    "flock": """
        case "$*" in
            '-s guest-run/1000/vesper-file-search.lock true') [ -f "$2" ] ;;
            '-w 10 guest-run/1000/vesper-install.lock true') [ ! -e calamares-running ] ;;
            '-w 5 guest-run/1000/vesper-welcome.lock true') [ ! -e welcome-open ] ;;
            *) exit 2 ;;
        esac""",
    "vesper-file-search": '[ "$#" = 0 ] && echo "$CHOICE"',
    "systemctl": """
        case "$*" in
            '--user -q is-enabled vesper-search') [ "$BOOT_TEST_LAUNCHER_FAILURE" != not-enabled ] ;;
            '--user -q is-active vesper-search') [ "$BOOT_TEST_LAUNCHER_FAILURE" != not-active ] ;;
            '--user is-enabled vesper-search.service')
                if [ "$SERVICE_STATE" = active ]; then echo enabled; else echo disabled; exit 1; fi ;;
            '--user is-active vesper-search.service')
                echo "$SERVICE_STATE"
                [ "$SERVICE_STATE" = active ] || exit 3 ;;
            *) exit 1 ;;
        esac""",
    "vesper-search": '[ "$BOOT_TEST_LAUNCHER_FAILURE" = missing-result ] || echo "stub-index $*"',
    "journalctl": 'echo "stub-journal $*"',
    "sudo": """
        case "$*" in
            '-n tee /dev/ttyS1') cat >>probe.log ;;
            '-n pkill -x calamares') pkill -x calamares ;;
            *) exit 2 ;;
        esac"""
}.items():
    executable = guest_bin / program
    executable.write_text("#!/bin/sh\n" + body + "\n")
    executable.chmod(0o755)
guest_env = dict(os.environ, HOME=str(home), PATH=str(guest_bin) + ":/usr/bin:/bin")


def character(key):
    chars = {"spc": " ", "minus": "-", "apostrophe": "'", "dot": ".",
             "slash": "/", "shift-grave_accent": "~", "shift-dot": ">",
             "shift-7": "&", "shift-backslash": "|", "semicolon": ";", "equal": "=",
             "shift-8": "*", "shift-9": "(", "shift-0": ")", "shift-apostrophe": '"'}
    char = chars.get(key, key.removeprefix("shift-").upper() if key.startswith("shift-") else key)
    assert len(char) == 1, key
    return char


def guest_command(text):
    shell, opt, script = shlex.split(text)
    assert (shell, opt) == ("sh", "-c")
    return ["sh", "-c", script.replace("/run/user/", "guest-run/")]


def run_guest(text, ready=True):
    active = (choice == "vesper") == ready
    # A retry sees the runner/service still in their previous state the first time.
    observed = choice if ready else ("baloo" if choice == "vesper" else "vesper")
    env = dict(guest_env, CHOICE=observed, SERVICE_STATE="active" if active else "inactive")
    return subprocess.run(guest_command(text), env=env).returncode


def lines():
    return Path("probe.log").read_text().splitlines()


def markers():  # Those of the later checks.
    return [m for m in lines() if m.split("-")[0] not in ("single", "installer", "ended", "finished")]


class Welcome:
    """The window as the QML tests describe it: its pages, Tab order and buttons."""

    order = (("heading", "install", "try"), ("heading", "finish", "settings", "back"))
    lost = {"welcome-lost-key": ("alt-right", 1), "install-lost": ("ret", 1), "try-lost": ("tab", 2),
            "finish-lost": ("tab", 3)}

    def __init__(self):
        self.page = self.focus = 0
        self.typing = None
        self.opened_at = 0
        self.seen = {}

    def open(self):
        return welcome_open.exists() or calamares.exists()

    def done(self):  # The guest has confirmed that it is closed: the later checks begin.
        return any(m.startswith("finished-") for m in lines())

    def guest(self):
        was_open = welcome_open.exists()
        status = subprocess.run(guest_command(self.typing), env=guest_env).returncode
        if welcome_open.exists() and not was_open:
            self.page = self.focus = 0
        self.typing = None
        return status

    def start_installer(self, now):
        if launcher_failure == "no-installer" or calamares.exists():
            return
        calamares.touch()
        self.opened_at = now
        # The observer is real processes, the harness's wait runs on the fake clock.
        deadline = time.monotonic() + 20
        while not any(m.startswith("installer-") for m in lines()) and time.monotonic() < deadline:
            time.sleep(0.05)

    def key(self, key, now, typed):
        with (fixtures / "welcome-keys").open("a") as log:
            print(key if not typed else "typed", file=log)
        if key == "alt-f2":
            self.typing, self.krunner_at = "", now
            return
        if self.typing is not None:
            if typed:
                self.typing += typed
                self.typed_at = now
            elif key == "ctrl-a":
                assert now - self.krunner_at >= 2
                self.typing = ""
            else:
                assert key == "ret" and now - self.typed_at >= 1, key
                self.guest()
            return
        assert not typed, key
        self.seen[key] = self.seen.get(key, 0) + 1
        if launcher_failure == "welcome-no-focus" or self.lost.get(launcher_failure) == (key, self.seen[key]):
            return
        if calamares.exists():
            return  # The installer has the keyboard.
        order = self.order[self.page]
        if key in ("alt-left", "alt-right"):
            self.page, self.focus = int(key == "alt-right"), 0
        elif key == "tab":
            self.focus = self.focus % (len(order) - 1) + 1
        else:
            assert key == "ret", key
            action = order[self.focus]
            if action == "install":
                self.start_installer(now)
            elif action == "try" and launcher_failure == "try-broken":
                pass
            elif action in ("try", "back"):
                self.page, self.focus = 1 - self.page, 0
            elif action == "finish" and launcher_failure != "welcome-stays":
                welcome_open.unlink()

    def frame(self, now):
        if calamares.exists():
            if launcher_failure in ("installer-behind", "installer-faded", "installer-thin"):
                return launcher_failure
            return "installer" if now - self.opened_at >= 3 else "welcome-focus"
        if self.page == 1:
            return "welcome-next"
        return "welcome-focus" if self.seen else "welcome-live"


welcome = Welcome()


prompt = b"\r\n(qemu) "
with socket.socket(fileno=int(os.environ["BOOT_TEST_HMP_SERVER"])) as conn, conn.makefile("rb") as stream:
    for greeting_request in stream:
        assert greeting_request == b"\n", greeting_request
        conn.sendall(b"QEMU test monitor" + prompt)
        command = stream.readline().rstrip(b"\r\n")
        if command == b"quit":
            (fixtures / "quit-at").write_text((fixtures / "clock").read_text())
            break
        now = int((fixtures / "clock").read_text())
        if command.startswith(b"sendkey ") and not welcome.done():
            key = command.split()[1].decode()
            typed_key = len(command.split()) == 3
            welcome.key(key, now, character(key) if typed_key else "")
            conn.sendall(prompt)
            continue
        if command.startswith(b"sendkey "):
            key = command.split()[1].decode()
            if phase == "after" and key == "alt-f2" and probe_phase in (None, "editor-closed"):
                probe_phase, probe_time, probe_text = "open-settings", now, ""
                confirm_attempt = 0
            if attempt and probe_phase == "done" and key == "alt-f2" and dark_on == attempt:
                probe_phase, probe_time, probe_text = "restore", now, ""
            if probe_phase and probe_phase not in ("done", "restored"):
                if len(command.split()) == 3:
                    assert command.split()[2] == b"20"
                    probe_text += character(key)
                    last_typed = now
                # Not opened, or the edit wasn't confirmed: all of it once more.
                elif key == "esc" and probe_phase in ("search", "editor", "verified") and tries == 1:
                    assert launcher_failure in ("missing-result", "wrong-file", "lost-keys", "no-window")
                    tries = 2
                    probe_phase, probe_time, probe_text = "index", now - 5, ""
                elif key == "ctrl-a":
                    assert probe_phase in ("open-settings", "confirm", "verify", "editor", "report-typing", "restore")
                    assert now - probe_time >= (5 if probe_phase == "editor" else 2)
                    probe_text = ""
                elif key == "ret" and probe_phase == "open-settings" and "; echo report-" in probe_text:
                    assert launcher_failure == "settings-never"
                    assert run_guest(probe_text) == 0
                    probe_phase = "settings-reported"
                elif key == "ret" and probe_phase == "open-settings" and (
                        launcher_failure == "settings-never" or
                        launcher_failure == "settings-lost" and not settings_missed):
                    settings_missed = True  # A key was lost: nothing starts.
                    probe_phase = "settings-missed"
                elif key == "esc" and probe_phase == "settings-missed":
                    probe_phase = "settings-again"
                elif key == "alt-f2" and probe_phase == "settings-again":
                    probe_phase, probe_time = "open-settings", now
                elif key == "ret" and probe_phase == "open-settings":
                    nonce, = re.search(r"page-(?:vesper|baloo)-([0-9a-f]{12})\b", probe_text).groups()
                    Path("page-opened").unlink(missing_ok=True)
                    # The observer remains live until Space changes krunnerrc.
                    opener = subprocess.Popen(guest_command(probe_text), env=guest_env)
                    probe_phase, probe_text = "settings", ""
                elif probe_phase == "settings":
                    if key == "ret":
                        assert probe_text == "file search"
                        Path("page-opened").touch()
                        # The harness's 30 s wait runs on the fake clock and is over in
                        # moments, while the guest command is real processes (slower to
                        # start on Linux): wait here, in real time, for the page's marker,
                        # as the real page reads the helper before the harness looks.
                        if launcher_failure != "no-page":
                            deadline = time.monotonic() + 20
                            while (not any(m.startswith("page-") and m.endswith(nonce) and m not in seen_pages
                                           for m in markers()) and time.monotonic() < deadline):
                                time.sleep(0.05)
                            seen_pages.update(m for m in markers() if m.startswith("page-"))
                        probe_phase = "file-page"
                    else:
                        probe_text += " " if key == "spc" else key
                elif probe_phase == "file-page":
                    assert key == "tab"
                    prefix = [] if choice == "baloo" else [f"{m}-{nonce}" for m in
                                                            ("page-vesper", "service", "ready", "saved")]
                    target = "vesper" if choice == "baloo" else "baloo"
                    assert markers() == prefix + [f"page-{target}-{nonce}"], markers()
                    assert opener.wait(timeout=5) == 0
                    probe_phase = "switch-focused"
                elif probe_phase == "switch-focused":
                    assert key == "spc"
                    choice = "vesper" if choice == "baloo" else "baloo"
                    set_choice(choice)
                    probe_phase = "switched"
                elif probe_phase == "switched":
                    assert key == "alt-f4"
                    probe_phase, pressed = "settings-closed", now
                elif probe_phase == "settings-closed":
                    assert key == "alt-f2"
                    if choice == "vesper":
                        assert markers() == [f"page-vesper-{nonce}", f"service-{nonce}"], markers()
                    probe_phase, probe_time = "confirm", now
                elif key == "ret" and probe_phase == "confirm":
                    assert now - last_typed >= 1
                    confirm_attempt += 1
                    if launcher_failure == "retry" and confirm_attempt == 1:
                        # The service hasn't caught up yet. The first guest check
                        # must actually fail, leaving the UART without its marker.
                        assert run_guest(probe_text, ready=False) != 0
                        probe_phase = "settings-closed"
                    elif choice == "vesper":
                        assert run_guest(probe_text) == 0
                        path = home / f"vesperprobe-{nonce}.txt"
                        assert path.read_text() == "original\n"
                        assert markers() == [f"{m}-{nonce}" for m in ("page-vesper", "service", "ready")]
                        probe_phase, probe_time, probe_text = "index", now, ""
                        if launcher_failure == "late-setup":
                            (fixtures / "clock").write_text("418")
                    else:
                        assert run_guest(probe_text) == 0
                        assert markers() == [f"{m}-{nonce}" for m in
                                             ("page-vesper", "service", "ready", "saved", "page-baloo", "baloo")]
                        (fixtures / "switch-back-confirmed").touch()
                        probe_phase = "done"
                elif key == "meta_l":
                    assert probe_phase == "index" and now - probe_time >= 5
                    probe_phase = "search"
                elif key == "ret" and probe_phase == "search":
                    assert probe_text == path.name and now - search_at >= 5
                    probe_phase, probe_time, probe_text = "editor", now, path.read_text()
                elif key == "ctrl-s":
                    assert probe_phase == "editor" and probe_text == "edited-" + nonce
                    if launcher_failure != "missing-result":
                        target = home / "other.txt" if launcher_failure == "wrong-file" else path
                        lost = launcher_failure == "lost-keys" and tries == 1
                        target.write_text((probe_text[:9] if lost else probe_text) + "\n")
                    probe_phase, probe_text = "saved", ""
                elif key == "alt-f2" and probe_phase == "saved":
                    probe_phase, probe_time = "verify", now
                elif key == "ret" and probe_phase == "verify":
                    assert now - last_typed >= 1
                    run_guest(probe_text)
                    probe_phase = "verified"
                    (fixtures / "verified-at").write_text(str(now))
                # A missed or unsaved file: the harness asks the guest what it knows.
                elif key == "esc" and probe_phase in ("editor", "verified"):
                    assert launcher_failure in ("missing-result", "wrong-file", "no-window"), launcher_failure
                    probe_phase = "report"
                elif key == "alt-f2" and probe_phase == "report":
                    probe_phase, probe_time = "report-typing", now
                elif key == "ret" and probe_phase == "report-typing":
                    assert now - last_typed >= 1
                    assert run_guest(probe_text) == 0
                    probe_phase = "reported"
                elif key == "ret" and probe_phase == "restore":
                    assert now - last_typed >= 1
                    assert shlex.split(probe_text) == ["sh", "-c", "vesper-appearance --mode light"]
                    probe_phase = "restored"
                elif key == "alt-f4":
                    assert probe_phase == "verified" and markers() == [
                        f"{m}-{nonce}" for m in ("page-vesper", "service", "ready", "saved")]
                    probe_phase, pressed = "editor-closed", now
                else:
                    assert key == "alt-f2" and probe_phase in ("open-settings", "restore"), (key, probe_phase)
                if probe_phase == "search" and key == "meta_l":
                    search_at = now
                conn.sendall(prompt)
                continue
            with (fixtures / "keys").open("ab") as log:
                log.write(command + b"\n")
            if command == b"sendkey meta_l":
                opens += 1
                phase, pressed, typed = "open", now, b""
            elif phase == "open":
                if command == b"sendkey esc":
                    phase, pressed = "closed", now
                elif command == b"sendkey ret":
                    assert opens == 2 and typed == b"konsole" and now - last_key == 8
                    phase, pressed, typed = "launched", now, b""
                else:
                    assert now - pressed >= 2
                    typed += command.split()[1]
                    last_key = now
            elif phase == "launched":
                if command == b"sendkey ret":
                    assert typed == b"exit"
                    phase, pressed = "after", now
                else:
                    typed += command.split()[1]
            elif command == b"sendkey ret":
                attempt += 1
                submitted = int((fixtures / "clock").read_text())
        elif command == b"screendump frame.png -f png":
            if frames:
                frame = frames.pop(0)
            elif welcome.open():
                frame = welcome.frame(now)
            elif probe_phase in ("settings-missed", "restored"):
                frame = os.environ["BOOT_TEST_FINAL"]
            elif probe_phase in ("settings", "file-page", "switched"):
                frame = "konsole"
            elif probe_phase == "search":
                frame = "dim-" + suffix
            elif probe_phase == "editor":
                frame = {"missing-result": "dim-" + suffix,
                         "no-window": suffix}.get(launcher_failure, "konsole")
            elif attempt:
                elapsed = int((fixtures / "clock").read_text()) - submitted
                with (fixtures / "polls").open("a") as log:
                    print(attempt, elapsed, file=log)
                frame = "dark-desktop" if attempt == dark_on else "dark-pending"
            elif phase == "open" and typed:
                assert typed == b"konsole" and now - last_key == 8, (typed, now - last_key)
                # "search": typing changed nothing on screen.
                frame = {"search": "dim-" + suffix, "small": "search-small",
                         "dismissed": suffix}.get(launcher_failure, "search-" + suffix)
            elif phase == "open":
                blocked = "open" if opens == 1 else "reopen"
                dim = now - pressed >= 2 and launcher_failure != blocked
                frame = ("dim-" if dim else "half-") + suffix
            elif phase == "launched":
                frame = "konsole" if now - pressed >= 4 and launcher_failure != "launch" else "konsole-pending"
            elif phase in ("closed", "after"):
                restored = now - pressed >= 3 and launcher_failure != phase
                frame = ("recovered-" if restored else "partial-") + suffix
            else:
                # The empty desktop once Welcome is closed.
                (fixtures / "desktop-at").write_text(str(now))
                frame = os.environ["BOOT_TEST_FINAL"]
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
    rm -f "$work/switch-back-confirmed"
    echo 0 >"$work/clock"
    : >"$work/keys"
    : >"$work/welcome-keys"
    rm -f "$work/desktop-at"
    : >"$work/polls"
    PATH="$work/bin:$PATH" OVMF_DIR="$ovmf" \
        BOOT_TEST_AT_30="$desktop_at_30" BOOT_TEST_FINAL="$final_frame" \
        BOOT_TEST_LAUNCHER_FAILURE="${launcher_failure:-}" BOOT_TEST_SECONDS="${boot_seconds:-31}" \
        BOOT_TEST_DARK_ON="${dark_on_attempt:-0}" BOOT_TEST_PROFILE="${profile:-full}" \
        "$BOOT_TEST_PYTHON" -I "$work/hmp.py" launch \
        sh tests/boot/boot-smoke.sh "$work/live.iso" "$output" "${boot_seconds:-31}" '#eceef1' "$@" \
        >"$work/out" 2>"$work/boot.log" || status=$?
    reason=$(sed -n 's/^boot-smoke: .* result=//p' "$work/boot.log")
    # The guest's boot timing report: a third UART into OUTDIR, asked for both ways.
    for arg in file:artifacts/boot-profile.txt name=opt/org.vesper.boot-profile,string=1 \
        type=11,value=io.systemd.credential:vesper.boot-profile=1; do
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
    if [ "$desktop_at_30" = desktop ] || [ "$desktop_at_30" = at-threshold ]; then expected_desktop=30; fi
    printf 'qemu_start_epoch=0\ndesktop_at=%s\nresult=%s\n' "$expected_desktop" "$reason" |
        cmp -s - "$output/boot-timing.txt" || {
            echo "FAIL: $name: boot-timing.txt does not record start, desktop and result:" >&2
            cat "$output/boot-timing.txt" >&2
            exit 1
        }
    rm -f "$work/qemu-args"
    if [ "$expected_reason" = '^UI checks exceeded the boot duration$' ]; then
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
        pass,*) [ -f "$work/switch-back-confirmed" ] ;;
    esac
    : >"$work/keys.expected"
    case $reason in
        'UI checks exceeded the boot duration'|'Vesper Settings did not open'*|'the File Search page did not open'*|'switch failed:'*|'file probe failed:'*|'pass,'*|'dark mode not reached:'*|'launcher did not '*|'typing did not '*|'launcher dismissed '*|'desktop did not recover '*)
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
        check_switch ''
    fi
}

# The first Esc recovery finishes 2 + 8 + 3 = 13 s after the empty desktop appears.
check_launch() {
    recovered_at=$(($(cat "$work/desktop-at") + 13))
    printf 'sendkey %s\n' meta_l >>"$work/keys.expected"
    if [ "${launcher_failure:-}" = reopen ]; then
        cmp "$work/half-$suffix.png" "$output/launcher-reopened.png"
        [ "$(cat "$work/clock")" -eq $((recovered_at + 30)) ]
        return
    fi
    cmp "$work/dim-$suffix.png" "$output/launcher-reopened.png"
    printf 'sendkey %s\n' k o n s o l e ret >>"$work/keys.expected"
    if [ "${launcher_failure:-}" = launch ]; then
        cmp "$work/konsole-pending.png" "$output/launcher-launched.png"
        [ "$(cat "$work/clock")" -eq $((recovered_at + 2 + 8 + 30)) ]
        return
    fi
    cmp "$work/konsole.png" "$output/launcher-launched.png"
    printf 'sendkey %s\n' e x i t ret >>"$work/keys.expected"
    if [ "${launcher_failure:-}" = after ]; then
        cmp "$work/partial-$suffix.png" "$output/launcher-after.png"
        [ "$(cat "$work/clock")" -eq $((recovered_at + 2 + 8 + 4 + 20)) ]
    else
        cmp "$work/recovered-$suffix.png" "$output/launcher-after.png"
    fi
}

# Expected dark frame (empty if no switch), then five-second polls per attempt.
check_switch() {
    dark_frame=$1
    shift
    : >"$work/polls.expected"
    : >"$work/attempts.expected"
    attempt=0
    for polls do
        attempt=$((attempt + 1))
        printf 'boot-smoke: switching to dark mode, attempt %s\n' "$attempt" >>"$work/attempts.expected"
        printf 'sendkey %s\n' esc alt-f2 ctrl-a v e s p e r minus a p p e a r a n c e \
            spc minus minus m o d e spc d a r k ret >>"$work/keys.expected"
        poll=1
        while [ "$poll" -le "$polls" ]; do
            printf '%s %s\n' "$attempt" "$((poll * 5))" >>"$work/polls.expected"
            poll=$((poll + 1))
        done
    done
    sed -n '/^boot-smoke: switching to dark mode/p' "$work/boot.log" >"$work/attempts"
    for log in keys polls attempts; do
        diff -u "$work/$log.expected" "$work/$log"
    done
    if [ -n "$dark_frame" ]; then
        cmp "$work/$dark_frame.png" "$output/dark.png"
    elif [ -e "$output/dark.png" ]; then
        echo "FAIL: unexpected dark.png in $name" >&2
        exit 1
    fi
    printf 'PASS: %s\n' "$name"
}

light_pass='^pass, desktop reached at 30s and still showing at the end, Welcome opened at login and started the installer, launcher opened after 2s and closed after 3s, Konsole launched after 4s, indexed file opened and saved, switched in Settings and back'
boot_case 'desktop stays visible' desktop desktop 0 \
    "${light_pass}$"
if grep -q 'second try' "$work/out"; then echo 'FAIL: a clean run warns about a second try' >&2; exit 1; fi
# The keys Welcome got, without the KRunner commands: the order the QML tests fix.
awk '$0 == "alt-f2" { typing = 1 } !typing { print } typing && $0 == "ret" { typing = 0 }' "$work/welcome-keys" >"$work/pressed"
printf '%s\n' alt-right alt-left tab ret tab ret tab ret | diff -u - "$work/pressed"

# Welcome: each lost key is made up for, with a warning where a step was repeated.
welcome_case() {
    failure=$1
    shift
    (launcher_failure=$failure boot_case "$failure" desktop desktop "$@")
}
warned() { grep -q "^::warning::$1 needed a second try" "$work/out" || { echo "FAIL: no warning: $1" >&2; exit 1; }; }
welcome_case welcome-lost-key 0 "${light_pass}$"
welcome_case install-lost 0 "${light_pass}$"
warned 'Install Vesper'
welcome_case try-lost 0 "${light_pass}$"
warned 'closing Welcome'
welcome_case finish-lost 0 "${light_pass}$"
warned 'closing Welcome'
welcome_case welcome-not-shown 1 '^Welcome did not open at login within 90s'
welcome_case welcome-mode 1 '^Welcome did not open with the live pages and the installer'
welcome_case welcome-no-focus 1 '^Welcome does not have the keyboard at login'
welcome_case second-window 1 '^starting Welcome again did not leave exactly one window'
welcome_case no-installer 1 '^Install Vesper in Welcome did not start the installer'
welcome_case installer-behind 1 '^the installer did not show over Welcome within 40s: .* in 0\.079 of the middle: it is behind Welcome$'
welcome_case installer-faded 1 '^the installer did not show over Welcome within 40s: .* in 0\.038 of the middle: it is behind Welcome$'
welcome_case installer-thin 1 '^the installer did not show over Welcome within 40s: .* in 0\.1974[0-9]* beside Welcome, less than '
welcome_case try-broken 1 '^Welcome did not close with Try it first and Start using Vesper'
welcome_case installer-stays 1 '^the installer did not end'
welcome_case welcome-stays 1 '^Welcome did not close with Try it first and Start using Vesper'
(launcher_failure=retry boot_case 'guest checks succeed on retry' desktop desktop 0 "${light_pass}$")
(launcher_failure=lost-keys boot_case 'keys lost in the edit, all of it again' desktop desktop 0 "${light_pass}$"
 grep -q '^::warning::the file check needed a second try' "$work/out"
 [ -f "$output/file-results-1.png" ])
boot_case 'desktop disappears' desktop below-threshold 1 '^desktop lost:'
boot_case 'idle lock screen at the end' desktop lock-screen 1 \
    '^desktop lost: final\.png top bar rows are 1\.0 bare sky'
boot_case 'top bar half sky at the end' desktop bar-half 1 \
    '^desktop lost: final\.png top bar rows are 0\.5 bare sky'
boot_case 'desktop never appears' dark dark 1 '^desktop not reached:'
boot_case 'exactly 10% light sky' at-threshold at-threshold 0 \
    "${light_pass}$"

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
    '^launcher did not launch Konsole within 30s: launcher-launched\.png fraction 0\.07975')
(launcher_failure=after boot_case 'desktop only partly recovers after exit' desktop desktop 1 \
    '^desktop did not recover within 20s after Konsole exited: launcher-after\.png fraction 0\.6275')

(launcher_failure=no-page boot_case 'no File Search page marker' desktop desktop 1 \
    '^the File Search page did not open or did not read')
(launcher_failure=settings-lost boot_case 'the command that opens Settings lost a key' desktop desktop 0 "${light_pass}$"
 grep -q '^::warning::opening Vesper Settings needed a second try (settings-vesper-1.png, typed-vesper-1.png)' "$work/out"
 cmp "$work/desktop.png" "$output/settings-vesper-1.png"
 [ -s "$output/typed-vesper-1.png" ] && [ ! -e "$output/settings-probe.log" ])
(launcher_failure=settings-never boot_case 'Settings never opens' desktop desktop 1 \
    '^Vesper Settings did not open within 60s, twice'
 grep -Fxq 'stub-journal --user -b -n 80 --no-pager' "$output/settings-probe.log")
for failure in not-enabled not-active; do
    (launcher_failure=$failure boot_case "$failure before search" desktop desktop 1 \
        '^switch failed: .*not enabled and running .*before any search')
done
(launcher_failure=no-window boot_case 'no editor window' desktop desktop 1 '^file probe failed: editor frame')
for failure in missing-result wrong-file; do
    (launcher_failure=$failure boot_case "$failure" desktop desktop 1 '^file probe failed:'
     # The 15 s wait, then Esc (1 s) and the report through KRunner (2 s and 2 s).
     [ "$(cat "$work/clock")" -eq $(( $(cat "$work/verified-at") + 15 + 5 )) ]
     report=$output/file-probe.log
     grep -Eq 'vesperprobe-[0-9a-f]{12}\.txt$' "$report"
     grep -Fxq original "$report"
     grep -Fxq 'vesper-searchEnabled=true' "$report"
     grep -Fxq 'stub-journal --user -u vesper-search -n 20 --no-pager' "$report"
     if [ "$failure" = missing-result ]; then
         if grep -q stub-index "$report"; then exit 1; fi
     else
         grep -Eq '^stub-index query vesperprobe-[0-9a-f]{12}\.txt$' "$report"
         grep -Fxq 'stub-index ctl status' "$report"
     fi)
done

(profile=partial boot_case 'boot report cut short' desktop desktop 0 "$light_pass")
(profile=partial launcher_failure=no-window boot_case 'boot report cut short, failing boot' desktop desktop 1 \
    '^file probe failed: editor frame')

dark_pass="${light_pass}, dark mode after [0-9]+s$"
dark_on_attempt=1 boot_case 'dark on first attempt' desktop desktop 0 "$dark_pass" '#27384A'
check_switch dark-desktop 1
dark_on_attempt=2 boot_case 'dark on retry' desktop desktop 0 "$dark_pass" '#27384A'
check_switch dark-desktop 18 1
dark_on_attempt=0 boot_case 'dark never appears' desktop desktop 1 \
    '^dark mode not reached: dark\.png has fraction 0\.09975 near #27384A after two attempts$' '#27384A'
check_switch dark-pending 18 18
boot_case 'light failure before dark switch' dark dark 1 '^desktop not reached:' '#27384A'
check_switch ''

boot_seconds=420 dark_on_attempt=1 boot_case 'all UI checks inside CI observation' desktop desktop 0 "$dark_pass" '#27384A'
check_switch dark-desktop 1
cmp "$work/desktop.png" "$output/baseline.png"
cmp "$work/desktop.png" "$output/light-restored.png"
[ "$(cat "$work/quit-at")" -eq 420 ]
for second in $(seq 0 30 420); do
    [ -s "$output/$(printf 'shot-%04ds.png' "$second")" ]
done

(boot_seconds=420 launcher_failure=late-setup boot_case 'index wait would exceed CI deadline' desktop desktop 1 \
    '^UI checks exceeded the boot duration$'
 [ "$(cat "$work/clock")" -eq 418 ]
 [ ! -e "$output/file-launcher.png" ])
