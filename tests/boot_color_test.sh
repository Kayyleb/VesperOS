#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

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

# Use fixtures on both sides of the boot harness's 10% cutoff.
for name, matches in [("dark", 0), ("desktop", 10), ("below-threshold", 9)]:
    pixels = bytes(target) * matches + bytes(3 * (100 - matches))
    png(f"{name}.png", 100, 1, 8, 2, b"\0" + pixels)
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

grub=/private/tmp/claude-501/s/708556092533/scratchpad/m1shots/shot-0060s.png
if [ -f "$grub" ]; then
    actual=$(fraction "$grub")
    LC_ALL=C awk -v f="$actual" 'BEGIN { exit !(f >= 0 && f < 0.10) }' || {
        echo "FAIL: expected GRUB fraction below 0.10, got $actual" >&2
        exit 1
    }
    echo "PASS: GRUB fraction $actual is below 0.10"
fi

firmware_available=false
for suffix in _4M ''; do
    if [ -r "/usr/share/OVMF/OVMF_CODE${suffix}.fd" ] &&
       [ -r "/usr/share/OVMF/OVMF_VARS${suffix}.fd" ]; then
        firmware_available=true
        break
    fi
done
if [ "$firmware_available" = false ]; then
    echo 'SKIP: boot-smoke desktop checks require a readable OVMF CODE/VARS pair in /usr/share/OVMF'
    exit 0
fi

mkdir "$work/bin"
BOOT_TEST_MKTEMP=$(command -v mktemp)
BOOT_TEST_WORK=$work
export BOOT_TEST_MKTEMP BOOT_TEST_WORK

# Keep boot-smoke's hard-coded /tmp workspace under this test's temp directory.
cat >"$work/bin/mktemp" <<'SH'
#!/bin/sh
if [ "$#" -eq 2 ] && [ "$1" = -d ] && [ "$2" = /tmp/vesper-boot.XXXXXXXX ]; then
    set -- -d "$BOOT_TEST_WORK/vesper-boot.XXXXXXXX"
fi
exec "$BOOT_TEST_MKTEMP" "$@"
SH

cat >"$work/bin/qemu-system-x86_64" <<'PY'
#!/usr/bin/env python3
import os
import shutil
import socket
from pathlib import Path

fixtures = Path(os.environ["BOOT_TEST_WORK"])
frames = iter(("dark", os.environ["BOOT_TEST_AT_30"], os.environ["BOOT_TEST_FINAL"]))
prompt = b"\r\n(qemu) "
with socket.socket(socket.AF_UNIX) as server:
    server.bind("monitor.sock")
    server.listen()
    while True:
        conn, _ = server.accept()
        with conn, conn.makefile("rb") as stream:
            conn.sendall(b"QEMU test monitor" + prompt)
            command = stream.readline().rstrip(b"\r\n")
            if command == b"quit":
                break
            if command != b"screendump frame.png -f png":
                raise ValueError(f"unexpected HMP command: {command!r}")
            shutil.copyfile(fixtures / f"{next(frames)}.png", "frame.png")
            conn.sendall(prompt)
PY
chmod +x "$work/bin/mktemp" "$work/bin/qemu-system-x86_64"
: >"$work/live.iso"

boot_case() {
    name=$1
    desktop_at_30=$2
    final_frame=$3
    expected_status=$4
    expected_reason=$5
    output=$work/$name
    status=0
    PATH="$work/bin:$PATH" TMPDIR="$work" BOOT_TEST_AT_30="$desktop_at_30" BOOT_TEST_FINAL="$final_frame" \
        sh tests/boot/boot-smoke.sh "$work/live.iso" "$output" 31 '#eceef1' \
        >"$work/boot.log" 2>&1 || status=$?
    reason=$(sed -n 's/^boot-smoke: .* result=//p' "$work/boot.log")
    if [ "$status" -ne "$expected_status" ] ||
       ! printf '%s\n' "$reason" | grep -Eq "$expected_reason" ||
       ! cmp -s "$work/dark.png" "$output/shot-0000s.png" ||
       ! cmp -s "$work/$desktop_at_30.png" "$output/shot-0030s.png" ||
       ! cmp -s "$work/$final_frame.png" "$output/final.png"; then
        printf 'FAIL: %s (expected status %s and reason "%s", got status %s)\n' \
            "$name" "$expected_status" "$expected_reason" "$status" >&2
        cat "$work/boot.log" >&2
        if [ -s "$output/qemu.log" ]; then cat "$output/qemu.log" >&2; fi
        exit 1
    fi
    printf 'PASS: %s\n' "$name"
}

boot_case 'desktop stays visible' desktop desktop 0 \
    '^pass, desktop reached at 30s and still showing at the end$'
boot_case 'desktop disappears' desktop below-threshold 1 '^desktop lost:'
boot_case 'desktop never appears' dark dark 1 '^desktop not reached:'
