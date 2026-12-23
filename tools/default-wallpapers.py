#!/usr/bin/env python3
"""Turn the pictures in default-wallpapers/ into Plasma wallpaper packages.

Usage: python3 tools/default-wallpapers.py --out DIR [--source DIR]
       python3 tools/default-wallpapers.py --clean [--source DIR]
       python3 tools/default-wallpapers.py --check [--source DIR]
       python3 tools/default-wallpapers.py --add PHOTO --name NAME [--source DIR]

The build of the vesper-theme package runs the first form. It writes one wallpaper per picture
(src/vesper-theme/wallpapers.sh adds them to the package): "Vesper" from light.*
and dark.*, and one named after each other picture. Without light and dark there is no
"Vesper" here, and the generated moon and ridges (tools/gen/wallpaper.py) stay the default.

--clean removes hidden data (place, time, camera, comments) from the pictures themselves;
--check only says what is wrong. --add (on a Mac) copies any photo in, HEIC too, ready to use. default-wallpapers/README.md is the guide for people.
Python's standard library only.
"""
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
MAX_BYTES = 15 * 1000 * 1000
MIN_SIZE = (1920, 1080)
MAX_SIDE = 16384
PNG = b"\x89PNG\r\n\x1a\n"
# What a picture needs to look right. Everything else that isn't image data is dropped.
PNG_KEEP = {b"IHDR", b"PLTE", b"IDAT", b"IEND", b"tRNS", b"gAMA", b"cHRM", b"sRGB", b"iCCP", b"cICP", b"sBIT", b"pHYs"}
HINT = "run: python3 tools/default-wallpapers.py --clean"
ADD = "use: python3 tools/default-wallpapers.py --add PHOTO --name NAME"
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


def profile_is_personal(data):
    """Whether a color profile names a monitor (Apple's mmod tag: maker, model, serial)."""
    count = struct.unpack(">I", data[128:132])[0] if len(data) >= 132 else 0
    return any(data[132 + 12 * n:136 + 12 * n] == b"mmod" for n in range(min(count, 200)))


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
            try:
                profile = zlib.decompress(body[body.index(b"\0") + 2:])
            except (ValueError, zlib.error):
                raise Bad("the file is damaged") from None
            if profile_is_personal(profile):
                raise Bad(f"its color profile names a monitor and its serial number; {ADD}")
        if kind in PNG_KEEP:
            kept.append(raw)
        else:
            hidden.append(kind.decode("latin-1"))
    return size, kept, hidden


def read_jpeg(data, turned_ok=False):
    kept, hidden, size, profile = [b"\xff\xd8"], [], None, b""
    for marker, body, raw in jpeg_parts(data):
        # Start of frame: every kind but the tables that share its numbers.
        if marker is not None and 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC) and len(body) >= 6:
            size = struct.unpack(">HH", body[1:5])[::-1]
        if marker == 0xE1 and body.startswith(b"Exif\0\0") and not turned_ok:
            upright(body)
        if marker == 0xE2 and body.startswith(b"ICC_PROFILE\0"):
            profile += body[14:]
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
    if profile_is_personal(profile):
        raise Bad(f"its color profile names a monitor and its serial number; {ADD}")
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
    # The last run's packages. Only a folder this script made: they all have metadata.json.
    if options.out.is_dir():
        if any(not (entry / "metadata.json").is_file() for entry in options.out.iterdir()):
            sys.exit(f"default-wallpapers: {options.out} holds something else; not touching it")
        shutil.rmtree(options.out)
    options.out.mkdir(parents=True)
    light, dark = loaded.pop("light", None), loaded.pop("dark", None)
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
