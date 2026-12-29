# frame_color.py
"""Print the fraction of a QEMU PNG within 6 per RGB channel of #rrggbb.

Usage: frame_color.py FRAME.png '#rrggbb' [FIRST_ROW END_ROW]
With rows, only pixel rows FIRST_ROW <= y < END_ROW are counted.

       frame_color.py --diff A.png B.png [--middle | --beside]
prints the fraction of pixels that differ by more than 24 in any RGB channel between
two frames of the same size. With --middle, only the middle half of the width and of the
height counts: where a window opens, without the panels and their clock. With --beside,
only a strip left of the middle counts (11% to 24% of the width, 12% to 86% of the height):
on a 1280x800 screen Welcome doesn't reach it, and the installer's step list fills it.

       frame_color.py --question FRAME.png
prints what Vesper's startup screen shows (src/vesper-startup-screen, vesper.script) on a
screen of at most 1600x900: "none" if it isn't there or asks nothing, else "asks N", N being
the dots in the field, one for each letter typed (22 at most), and "asks N note" if there is
a line below the field: Caps Lock is on, or the passphrase was wrong.
"""
# Author: Kayyleb
# Created: 2026-12-06
# License: GPL-3.0-or-later

import re
import struct
import sys
import zlib
from pathlib import Path


def read_png(path):
    with path.open("rb") as stream:
        if stream.read(8) != b"\x89PNG\r\n\x1a\n":
            raise ValueError("bad PNG signature")
        header = None
        compressed = bytearray()
        while True:
            prefix = stream.read(8)
            if len(prefix) != 8:
                raise ValueError("missing or truncated PNG chunk")
            size, kind = struct.unpack(">I4s", prefix)
            data = stream.read(size)
            if len(data) != size or stream.read(4) != struct.pack(">I", zlib.crc32(kind + data)):
                raise ValueError(f"incomplete or corrupt {kind!r} chunk")
            if kind == b"IHDR":
                if size != 13 or header is not None:
                    raise ValueError("invalid IHDR")
                width, height, depth, color, compression, filtering, interlace = struct.unpack(
                    ">IIBBBBB", data
                )
                if depth != 8 or color not in (2, 6) or interlace != 0:
                    raise ValueError(
                        "expected non-interlaced 8-bit RGB or RGBA PNG "
                        f"(got depth={depth}, color type={color}, interlace={interlace})"
                    )
                if not width or not height or compression or filtering:
                    raise ValueError("invalid PNG dimensions or unsupported compression/filter method")
                header = width, height, 3 if color == 2 else 4
            elif header is None:
                raise ValueError("expected IHDR first")
            elif kind == b"IDAT":
                compressed.extend(data)
            elif kind == b"IEND":
                break
            elif kind != b"PLTE" and kind[:1].isupper():
                raise ValueError(f"unsupported critical PNG chunk {kind!r}")

    return (*header, zlib.decompress(compressed))


def paeth(left, above, corner):
    guess = left + above - corner
    a = abs(guess - left)
    b = abs(guess - above)
    c = abs(guess - corner)
    if a <= b and a <= c:
        return left
    return above if b <= c else corner


def unfilter(kind, row, previous, channels):
    if kind == 0:
        return
    if kind == 1:  # Sub
        for i in range(channels, len(row)):
            row[i] = (row[i] + row[i - channels]) & 255
    elif kind == 2:  # Up
        for i, above in enumerate(previous):
            row[i] = (row[i] + above) & 255
    elif kind == 3:  # Average
        for i, above in enumerate(previous):
            left = row[i - channels] if i >= channels else 0
            row[i] = (row[i] + (left + above) // 2) & 255
    elif kind == 4:  # Paeth
        for i in range(channels):
            row[i] = (row[i] + previous[i]) & 255
        for i in range(channels, len(row)):
            predictor = paeth(row[i - channels], previous[i], previous[i - channels])
            row[i] = (row[i] + predictor) & 255
    else:
        raise ValueError(f"unsupported PNG row filter {kind}")


def pixel_rows(path):
    """Yield (width, height) first, then each unfiltered row as (r, g, b) tuples."""
    width, height, channels, raw = read_png(path)
    stride = width * channels
    if len(raw) != height * (stride + 1):
        raise ValueError("PNG pixel data length disagrees with IHDR")
    yield width, height
    previous = bytearray(stride)
    for offset in range(0, len(raw), stride + 1):
        row = bytearray(raw[offset + 1 : offset + 1 + stride])
        unfilter(raw[offset], row, previous, channels)
        yield list(zip(row[0::channels], row[1::channels], row[2::channels]))
        previous = row


def diff_fraction(first, second, area=None):
    rows_a, rows_b = pixel_rows(first), pixel_rows(second)
    size = next(rows_a)
    if next(rows_b) != size:
        raise ValueError("frames differ in size")
    width, height = size
    left, right, top, bottom = 0, width, 0, height
    if area == "--middle":
        left, right, top, bottom = width // 4, width - width // 4, height // 4, height - height // 4
    elif area == "--beside":
        left, right, top, bottom = (width * 11 // 100, width * 24 // 100, height * 12 // 100, height * 86 // 100)
    changed = 0
    for y, (row_a, row_b) in enumerate(zip(rows_a, rows_b)):
        if top <= y < bottom:
            changed += sum(max(abs(a - b) for a, b in zip(pa, pb)) > 24
                           for pa, pb in zip(row_a[left:right], row_b[left:right]))
    return changed / ((right - left) * (bottom - top))


def question(path):
    rows = pixel_rows(path)
    width, height = next(rows)
    if width < 400 or height < 480 or width / 1600 >= 1.3 and height / 900 >= 1.3:
        return "none"
    rows = list(rows)
    # Where vesper.script puts them: the field, 320 by 44, and the note 62 below its top.
    middle, top = width // 2, int(height * 0.4 + 118)

    def near(pixel, color):
        return max(abs(a - b) for a, b in zip(pixel, color)) <= 3
    back = rows[2][2]
    field = rows[top + 8][middle - 140]
    line = rows[top + 8]
    # A lighter field on a plain dark background, and nothing beside it.
    if not (max(back) < 60 and 8 <= field[0] - back[0] <= 30
            and all(near(line[x], field) for x in range(middle - 150, middle + 150))
            and all(near(line[x], back) for x in [*range(2, middle - 165), *range(middle + 165, width - 2)])):
        return "none"
    dots = 0
    bright = False
    for pixel in rows[top + 22][middle - 150:middle + 150]:
        dots += min(pixel) > 150 and not bright
        bright = min(pixel) > 150
    note = any(min(pixel) > 150 for row in rows[top + 60:top + 84] for pixel in row)
    return f"asks {dots}" + " note" * note


def color_fraction(path, color, rows=None):
    if not re.fullmatch(r"#[0-9a-fA-F]{6}", color):
        raise ValueError("expected color in #rrggbb format")
    red, green, blue = bytes.fromhex(color[1:])
    rmin, rmax = red - 6, red + 6
    gmin, gmax = green - 6, green + 6
    bmin, bmax = blue - 6, blue + 6
    width, height, channels, raw = read_png(path)
    stride = width * channels
    if len(raw) != height * (stride + 1):
        raise ValueError("PNG pixel data length disagrees with IHDR")
    first, end = (0, height) if rows is None else rows
    if not 0 <= first < end <= height:
        raise ValueError(f"rows {first}..{end} outside the image's {height} rows")
    previous = bytearray(stride)
    matches = 0
    for y, offset in enumerate(range(0, len(raw), stride + 1)):
        row = bytearray(raw[offset + 1 : offset + 1 + stride])
        unfilter(raw[offset], row, previous, channels)
        if y >= end:
            break
        if y < first:
            previous = row
            continue
        pixels = zip(row[0::channels], row[1::channels], row[2::channels])
        matches += sum(rmin <= r <= rmax and gmin <= g <= gmax and bmin <= b <= bmax
                       for r, g, b in pixels)
        previous = row
    return matches / (width * (end - first))


if __name__ == "__main__":
    if sys.argv[1:2] == ["--diff"] and (len(sys.argv) == 4 or sys.argv[4:] in (["--middle"], ["--beside"])):
        try:
            print(diff_fraction(Path(sys.argv[2]), Path(sys.argv[3]), area=sys.argv[4] if len(sys.argv) == 5 else None))
        except (OSError, ValueError, zlib.error) as error:
            sys.exit(f"{sys.argv[2]} vs {sys.argv[3]}: {error}")
        sys.exit(0)
    if sys.argv[1:2] == ["--question"] and len(sys.argv) == 3:
        try:
            print(question(Path(sys.argv[2])))
        except (OSError, ValueError, zlib.error) as error:
            sys.exit(f"{sys.argv[2]}: {error}")
        sys.exit(0)
    if len(sys.argv) not in (3, 5):
        sys.exit("usage: frame_color.py FRAME.png '#rrggbb' [FIRST_ROW END_ROW]")
    try:
        rows = None
        if len(sys.argv) == 5:
            if not all(re.fullmatch(r"[0-9]+", a) for a in sys.argv[3:]):
                raise ValueError("rows must be non-negative integers")
            rows = (int(sys.argv[3]), int(sys.argv[4]))
        print(color_fraction(Path(sys.argv[1]), sys.argv[2], rows))
    except (OSError, ValueError, zlib.error) as error:
        sys.exit(f"{sys.argv[1]}: {error}")
