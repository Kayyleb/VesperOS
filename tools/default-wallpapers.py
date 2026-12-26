#!/usr/bin/env python3
# default-wallpapers.py
"""Turn the pictures in default-wallpapers/ into Plasma wallpaper packages.

Usage: python3 tools/default-wallpapers.py --out DIR [--source DIR]
       python3 tools/default-wallpapers.py --clean [--source DIR]
       python3 tools/default-wallpapers.py --check [--source DIR]
       python3 tools/default-wallpapers.py --add PHOTO --name NAME [--source DIR]

The build of the vesper-theme package runs the first form. It writes one wallpaper per picture
(src/vesper-theme/wallpapers.sh adds them to the package): "Vesper" from light.*
and dark.*, and one named after each other picture. Without light and dark there is no
"Vesper" here, and the generated moon and ridges (tools/gen/wallpaper.py) stay the default.

--clean removes hidden data (place, time, camera, comments) from the pictures themselves. It
also swaps the color profile for this script's own copy of the same color space (sRGB or
Display P3): a profile has free text in it, and a monitor's or camera's own is refused.
--check only says what is wrong. --add (on a Mac) copies any photo in, HEIC too, ready to use. default-wallpapers/README.md is the guide for people.
Python's standard library only.
"""
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
import argparse
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "default-wallpapers"
MARKER = ".made-by-default-wallpapers"  # in --out: the packages the last run made, one per line
MAX_BYTES = 15 * 1000 * 1000
MIN_SIZE = (1920, 1080)
MAX_SIDE = 16384
PNG = b"\x89PNG\r\n\x1a\n"
# What a picture needs to look right. Everything else that isn't image data is dropped.
PNG_KEEP = {b"IHDR", b"PLTE", b"IDAT", b"IEND", b"tRNS", b"gAMA", b"cHRM", b"sRGB", b"iCCP", b"cICP", b"sBIT", b"pHYs"}
HINT = "run: python3 tools/default-wallpapers.py --clean"
MAX_PROFILE = 1 << 20  # unpacked; those of sRGB and Display P3 are a few kB
ADD = "use: python3 tools/default-wallpapers.py --add PHOTO --name NAME"
PROFILE_TEXT = "notes in its color profile"
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9 _-]*")
NAME_HELP = "use letters, digits, spaces, - and _ in the name"


class Bad(Exception):
    """A picture that can't be used, with the reason for its owner."""


def png_chunks(data):
    at = len(PNG)
    while at < len(data):
        if at + 12 > len(data):
            raise Bad("the file is cut off")
        length, kind = struct.unpack(">I4s", data[at:at + 8])
        end = at + 12 + length
        if end > len(data):
            raise Bad("the file is cut off")
        body = data[at + 8:end - 4]
        if zlib.crc32(kind + body) != struct.unpack(">I", data[end - 4:end])[0]:
            raise Bad("the file is damaged")
        yield kind, body, data[at:end]
        at = end
        if kind == b"IEND":
            if data[at:].strip(b"\0"):
                yield b"trailing data", b"", b""
            return
    raise Bad("the file is cut off")


def jpeg_parts(data):
    """(marker, body, raw) for every part; image data comes as (None, b"", raw)."""
    at = 2
    while True:
        if data[at:at + 1] != b"\xff":
            raise Bad("the file is damaged" if at < len(data) else "the file is cut off")
        while data[at + 1:at + 2] == b"\xff":  # padding
            at += 1
        if data[at + 1:at + 2] == b"\xd9":  # the end; anything after it isn't this picture
            yield 0xD9, b"", b"\xff\xd9"
            if data[at + 2:].strip(b"\0"):
                yield 0xFE, b"trailing data", b""
            return
        if at + 4 > len(data):
            raise Bad("the file is cut off")
        marker = data[at + 1]
        length = struct.unpack(">H", data[at + 2:at + 4])[0]
        end = at + 2 + length
        if length < 2 or end > len(data):
            raise Bad("the file is cut off")
        yield marker, data[at + 4:end], data[at:end]
        at = end
        if marker == 0xDA:  # one scan's data, up to the next marker that isn't part of it
            stop = at
            while True:
                stop = data.find(b"\xff", stop)
                if stop < 0 or stop + 1 >= len(data):
                    raise Bad("the file is cut off")
                if data[stop + 1] != 0 and not 0xD0 <= data[stop + 1] <= 0xD7 and data[stop + 1] != 0xFF:
                    break
                stop += 1 if data[stop + 1] == 0xFF else 2
            yield None, b"", data[at:stop]
            at = stop


def orientation(exif):
    """The EXIF orientation (1: upright), or 1 when there is none."""
    tiff = exif[6:]
    order = {b"II": "<", b"MM": ">"}.get(tiff[:2])
    if not order:
        return 1
    try:
        at = struct.unpack(order + "I", tiff[4:8])[0]
        for n in range(struct.unpack(order + "H", tiff[at:at + 2])[0]):
            entry = tiff[at + 2 + 12 * n:at + 14 + 12 * n]
            if struct.unpack(order + "H", entry[:2])[0] == 0x0112:
                return struct.unpack(order + "H", entry[8:10])[0]
    except struct.error:
        pass
    return 1


def upright(exif):
    if orientation(exif) not in (0, 1):
        raise Bad(f"it is stored turned; {ADD}")


# The color spaces a picture may use, by red, green and blue as ICC profiles hold them (XYZ
# under D50 light). Both have sRGB's brightness curve.
SPACES = {
    "sRGB": ((0.4361, 0.2225, 0.0139), (0.3851, 0.7169, 0.0971), (0.1431, 0.0606, 0.7141)),
    "Display P3": ((0.5151, 0.2412, -0.0011), (0.2920, 0.6922, 0.0419), (0.1571, 0.0666, 0.7841)),
}
CURVE = (2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045)


def srgb_curve(x):
    gamma, a, b, c, d = CURVE
    return (a * x + b) ** gamma if x >= d else c * x


def s15(*values):
    return struct.pack(f">{len(values)}i", *(round(value * 65536) for value in values))


def own_profile(name):
    """A small ICC profile (version 4) for one of SPACES, the same bytes every time."""
    def text(words):
        return b"mluc" + struct.pack(">IIIHHII", 0, 1, 12, 0x656E, 0x5553, 2 * len(words), 28) + words.encode("utf-16-be")

    white = s15(0.9642, 1.0, 0.8249)
    curve = b"para" + struct.pack(">IHH", 0, 3, 0) + s15(*CURVE)
    adapted = b"sf32" + bytes(4) + s15(1.04788, 0.02292, -0.05022, 0.02959, 0.99048, -0.01707, -0.00925, 0.01508, 0.75168)
    red, green, blue = (b"XYZ " + bytes(4) + s15(*xyz) for xyz in SPACES[name])
    tags = {b"desc": text(name), b"cprt": text("No copyright, use freely"), b"wtpt": b"XYZ " + bytes(4) + white,
            b"chad": adapted, b"rXYZ": red, b"gXYZ": green, b"bXYZ": blue, b"rTRC": curve, b"gTRC": curve, b"bTRC": curve}
    at, table, body, places = 132 + 12 * len(tags), b"", b"", {}
    for tag, data in tags.items():
        if data not in places:
            places[data] = at + len(body)
            body += data + bytes(-len(data) % 4)
        table += tag + struct.pack(">II", places[data], len(data))
    header = (struct.pack(">I4sI", at + len(body), b"", 0x04300000) + b"mntrRGB XYZ " + struct.pack(">6H", 2026, 1, 1, 0, 0, 0)
              + b"acsp" + bytes(28) + white)
    return header.ljust(128, b"\0") + struct.pack(">I", len(tags)) + table + body


def curve_value(data, x):
    """What an ICC brightness curve makes of x (0 to 1)."""
    if data[:4] == b"para":
        kind = struct.unpack(">H", data[8:10])[0]
        count = (1, 3, 4, 5, 7)[kind]
        gamma, a, b, c, d, e, f = [value / 65536 for value in struct.unpack(f">{count}i", data[12:12 + 4 * count])] + [
            1, 0, 0, 0, 0, 0][count - 1:]
        if kind in (1, 2):  # these start where a * x + b does
            d, e, f = -b / a, c if kind == 2 else 0, c if kind == 2 else 0
            c = 0
        return (a * x + b) ** gamma + e if x >= d else c * x + f
    if data[:4] != b"curv":
        raise ValueError
    count = struct.unpack(">I", data[8:12])[0]
    if count == 0:
        return x
    points = struct.unpack(f">{count}H", data[12:12 + 2 * count])
    if count == 1:
        return x ** (points[0] / 256)
    at = min(int(x * (count - 1)), count - 2)
    return (points[at] + (x * (count - 1) - at) * (points[at + 1] - points[at])) / 65535


def standard_profile(data):
    """Our own profile for the color space this one describes. Any other space is refused: a
    monitor's or camera's own profile tells which one it is, by name or by its colors."""
    try:
        if data[16:24] != b"RGB XYZ " or len(data) > MAX_PROFILE:
            raise ValueError
        tags = {}
        for n in range(min(struct.unpack(">I", data[128:132])[0], 100)):
            tag, at, length = struct.unpack(">4sII", data[132 + 12 * n:144 + 12 * n])
            tags[tag] = data[at:at + length]
        if any(tag.startswith((b"A2B", b"D2B")) for tag in tags):  # its real colors are in a table
            raise ValueError
        colors = [value / 65536 for tag in (b"rXYZ", b"gXYZ", b"bXYZ") for value in struct.unpack(">3i", tags[tag][8:20])]
        for tag in (b"rTRC", b"gTRC", b"bTRC"):
            if any(abs(curve_value(tags[tag], x / 20) - srgb_curve(x / 20)) > 0.003 for x in range(21)):
                raise ValueError
        for name, space in SPACES.items():
            if all(abs(a - b) < 0.002 for a, b in zip(colors, sum(space, ()))):
                return own_profile(name)
    except (ValueError, KeyError, IndexError, ArithmeticError, TypeError, struct.error):
        pass
    raise Bad(f"its color profile is not sRGB or Display P3 (it may even name your monitor); {ADD}. "
              "Without a Mac: convert it to sRGB in a photo program (GIMP: Image, Color Management) and save it again")


def unpack(data):
    """The color profile in a PNG, which could unpack to something enormous."""
    opened = zlib.decompressobj()
    try:
        profile = opened.decompress(data[data.index(b"\0") + 2:], MAX_PROFILE + 1)
    except (ValueError, zlib.error):
        raise Bad("the file is damaged") from None
    if len(profile) <= MAX_PROFILE and not opened.eof:
        raise Bad("the file is damaged")
    return profile


def read_png(data):
    kept, hidden, size = [PNG], [], None
    for kind, body, raw in png_chunks(data):
        if kind == b"IHDR" and len(body) == 13:
            size = struct.unpack(">II", body[:8])
        if kind == b"acTL":
            raise Bad("it is an animation")
        if kind == b"eXIf":
            upright(b"Exif\0\0" + body)
        if kind == b"iCCP":
            ours = standard_profile(unpack(body))
            # Compared unpacked: another zlib may pack the same bytes differently.
            if body.split(b"\0")[0] != b"ICC profile" or unpack(body) != ours:
                hidden.append(PROFILE_TEXT)
                body = b"ICC profile\0\0" + zlib.compress(ours, 9)
                raw = struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
        if kind in PNG_KEEP:
            kept.append(raw)
        else:
            hidden.append(kind.decode("latin-1"))
    return size, kept, hidden


def read_jpeg(data, turned_ok=False):
    kept, hidden, size, profile, place = [b"\xff\xd8"], [], None, {}, None
    for marker, body, raw in jpeg_parts(data):
        # Start of frame: every kind but the tables that share its numbers.
        if marker is not None and 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC) and len(body) >= 6:
            size = struct.unpack(">HH", body[1:5])[::-1]
        if marker == 0xE1 and body.startswith(b"Exif\0\0") and not turned_ok:
            upright(body)
        if marker == 0xE2 and body.startswith(b"ICC_PROFILE\0"):
            # It comes in numbered pieces; ours goes where the first one was.
            if len(body) < 14 or body[12] in profile:
                raise Bad("the file is damaged")
            profile[body[12]] = body[14:]
            place = len(kept) if place is None else place
            continue
        elif marker == 0xE0 and body.startswith(b"JFIF\0") and len(body) >= 14:
            if body[12] and body[13]:  # a small copy, which can show what was cropped away
                hidden.append("thumbnail")
                raw = b"\xff\xe0\0\x10" + body[:12] + b"\0\0"
        elif marker == 0xEE and body.startswith(b"Adobe"):
            pass  # how its colors are stored
        elif marker is not None and (0xE0 <= marker <= 0xEF or marker == 0xFE):
            name = re.sub(r"[^\x20-\x7e]", "", body.split(b"\0")[0][:24].decode("latin-1"))
            hidden.append("comment" if marker == 0xFE and body != b"trailing data" else name or "unknown data")
            continue
        kept.append(raw)
    if profile:
        theirs = b"".join(profile[number] for number in sorted(profile))
        ours = standard_profile(theirs)
        if theirs != ours or list(profile) != [1]:
            hidden.append(PROFILE_TEXT)
        kept.insert(place, b"\xff\xe2" + struct.pack(">H", len(ours) + 16) + b"ICC_PROFILE\0\1\1" + ours)
    return size, kept, hidden


def read(path):
    """(extension, width, height, names of hidden data, the picture without it)."""
    data = path.read_bytes()
    if data.startswith(PNG):
        extension, (size, kept, hidden) = "png", read_png(data)
    elif data.startswith(b"\xff\xd8"):
        extension, (size, kept, hidden) = "jpg", read_jpeg(data)
    else:
        raise Bad(f"it is not a JPG or PNG picture, whatever its name says; {ADD}")
    if not size:
        raise Bad("its size can't be read")
    if not all(0 < side <= MAX_SIDE for side in size):
        raise Bad(f"it is {size[0]} x {size[1]}")
    return extension, size[0], size[1], hidden, b"".join(kept)


def add(photo, name, source):
    """Copy any photo macOS can open into the folder: upright, sRGB, just big enough to fill a
    4K screen, nothing hidden. The photo itself isn't touched."""
    if not shutil.which("sips"):
        sys.exit("default-wallpapers: --add needs macOS. Elsewhere, save an upright JPG with an sRGB profile, "
                 "at most 15 MB, and use --clean")
    if not NAME.fullmatch(name):
        sys.exit(f"default-wallpapers: {name}: {NAME_HELP}")
    taken = [path.name for path in pictures(source) if identity(path) == identity(Path(name + ".jpg"))]
    if taken:
        sys.exit(f"default-wallpapers: there is a {taken[0]} already; take it away first")

    def sips(*words):
        done = subprocess.run(["sips", *map(str, words)], capture_output=True, text=True)
        if done.returncode or "Error" in done.stderr:
            sys.exit(f"default-wallpapers: macOS can't convert {photo.name}: {(done.stderr or done.stdout).strip()}")
        return done.stdout

    with tempfile.TemporaryDirectory() as folder:
        copy = Path(folder) / "photo.jpg"
        srgb = "/System/Library/ColorSync/Profiles/sRGB Profile.icc"
        sips("-s", "format", "jpeg", "-s", "formatOptions", "best", "--matchTo", srgb, photo, "--out", copy)
        # sips keeps "show me turned" next to the pixels: turn the pixels, then drop the note.
        turned = max([orientation(body) for marker, body, _ in jpeg_parts(copy.read_bytes())
                      if marker == 0xE1 and body.startswith(b"Exif\0\0")], default=1)
        if turned in (3, 6, 8):
            sips("-r", {3: 180, 6: 90, 8: 270}[turned], copy)
        elif turned not in (0, 1):
            sys.exit(f"default-wallpapers: {photo.name} is stored mirrored; open it in Preview, flip it and save")
        size, kept, _ = read_jpeg(copy.read_bytes(), turned_ok=True)
        copy.write_bytes(b"".join(kept))
        scale = max(3840 / size[0], 2160 / size[1])
        if scale < 1:
            sips("--resampleWidth", round(size[0] * scale), copy)
            copy.write_bytes(b"".join(read_jpeg(copy.read_bytes(), turned_ok=True)[1]))
        source.mkdir(exist_ok=True)
        shutil.copyfile(copy, source / f"{name}.jpg")
    _, width, height, _, _ = read(source / f"{name}.jpg")
    print(f"default-wallpapers: added {name}.jpg, {width} x {height}, upright and with nothing hidden in it")
    print(f'Next, so that Vesper is built with it, run:\n\n    git add "{os.path.relpath(source / (name + ".jpg"))}"')


def pictures(source):
    """The picture files, by name. Anything else but the README is an error."""
    found = []
    for path in sorted(source.iterdir()) if source.is_dir() else []:
        if path.name.startswith(".") or path.name == "README.md":
            continue
        if not path.is_file() or path.is_symlink() or path.suffix.lower() not in (".jpg", ".jpeg", ".png"):
            sys.exit(f"default-wallpapers: {path.name}: only .jpg and .png files belong here; {ADD}")
        if not NAME.fullmatch(path.stem):
            sys.exit(f"default-wallpapers: {path.name}: {NAME_HELP}")
        found.append(path)
    return found


def identity(path):
    return re.sub(r"[ _-]+", "-", path.stem.lower()).strip("-")


def load(source):
    """{identity: (path, extension, width, height, hidden, data)}, checked."""
    loaded, wrong = {}, []
    for path in pictures(source):
        name = identity(path)
        try:
            if path.stat().st_size > MAX_BYTES:
                raise Bad(f"it is over {MAX_BYTES // 1000000} MB; make it smaller (3840 pixels wide is enough), or {ADD}")
            if name in loaded:
                raise Bad(f"there is also {loaded[name][0].name}; keep one")
            picture = read(path)
            if name in ("light", "dark") and (picture[1] < MIN_SIZE[0] or picture[2] < MIN_SIZE[1]):
                raise Bad(f"it is {picture[1]} x {picture[2]}; a default needs at least {MIN_SIZE[0]} x {MIN_SIZE[1]}")
            loaded[name] = (path, *picture)
        except Bad as reason:
            wrong.append(f"default-wallpapers: {path.name}: {reason}")
    if wrong:
        sys.exit("\n".join(wrong))
    return loaded


def package(out, identifier, name, light, dark=None):
    for sub, picture in (("images", light), ("images_dark", dark)):
        if picture:
            _, extension, width, height, _, data = picture
            folder = out / identifier / "contents" / sub
            folder.mkdir(parents=True)
            (folder / f"{width}x{height}.{extension}").write_bytes(data)
    metadata = {"KPlugin": {"Authors": [{"Name": "Vesper project"}], "Id": identifier, "Name": name}}
    (out / identifier / "metadata.json").write_text(json.dumps(metadata, indent=4) + "\n")


def start(out, packages):
    """Empty the output folder of the last run's packages, and list this run's in it. Only what
    is on that list is deleted: a folder with anything else in it is somebody's."""
    out.mkdir(parents=True, exist_ok=True)
    marker = out / MARKER
    listed = set(marker.read_text().split("\n")) - {""} if marker.is_file() else set()
    inside = {entry.name for entry in out.iterdir()} - {MARKER}
    if inside - listed:
        sys.exit(f"default-wallpapers: {out} holds something this script didn't make "
                 f"({', '.join(sorted(inside - listed))}); not touching it. If it can go, delete it and run this again")
    for name in inside:
        shutil.rmtree(out / name)
    marker.write_text("".join(f"{name}\n" for name in packages))


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--source", type=Path, default=SOURCE)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--clean", action="store_true")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--add", type=Path, metavar="PHOTO")
    parser.add_argument("--name", help="what to call the picture --add copies: light, dark or any other name")
    options = parser.parse_args()
    if options.add:
        if not options.name or not options.add.is_file():
            parser.error("--add needs a photo that exists, and --name")
        add(options.add, options.name, options.source)
        return
    loaded = load(options.source)
    if options.clean:
        for path, _, _, _, hidden, data in loaded.values():
            if hidden:
                path.write_bytes(data)
                print(f"{path.name}: removed {', '.join(sorted(set(hidden)))}")
        return
    dirty = [f"default-wallpapers: {picture[0].name} holds hidden data ({', '.join(sorted(set(picture[4])))}); {HINT}"
             for picture in loaded.values() if picture[4]]
    if dirty:
        sys.exit("\n".join(dirty))
    if options.check:
        return
    if not options.out:
        parser.error("--out is needed (or --check, --clean, --add)")
    light, dark = loaded.pop("light", None), loaded.pop("dark", None)
    start(options.out, ([] if not (light or dark) else ["Vesper"]) + [f"Vesper-{name}" for name in loaded])
    if light or dark:
        package(options.out, "Vesper", "Vesper", light or dark, dark or light)
    for name, picture in loaded.items():
        words = [word[:1].upper() + word[1:] for word in re.split(r"[ _-]+", picture[0].stem) if word]
        package(options.out, f"Vesper-{name}", " ".join(words), picture)
    default = "default-wallpapers/" if light or dark else "the generated moon and ridges"
    print(f"default-wallpapers: the default is {'from ' if light or dark else ''}{default}; "
          f"{len(loaded)} more to choose from")


if __name__ == "__main__":
    main()
