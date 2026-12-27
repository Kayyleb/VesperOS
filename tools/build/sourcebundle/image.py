# image.py
"""Reading the ISO: its files, and the system in its squashfs."""
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
import hashlib
import os
import re
import subprocess
import tempfile
from pathlib import Path

from .common import START, Failure, code_kind, run, sha256, shown, text_of

class File:
    """One entry of the system: kind is R (file), D (folder), S (link) or another letter."""
    __slots__ = ('kind', 'size', 'digest', 'code', 'data', 'target')

    def __init__(self, kind, size=0, target=None):
        self.kind, self.size, self.target = kind, size, target
        self.digest = self.data = None
        self.code = ''  # what code_kind says


ENTRY = re.compile(rb'((?:[^\\ ]|\\.)*) ([A-Za-z]) ?(.*)', re.DOTALL)
DATA_FOLLOWS = b'# START OF DATA - DO NOT MODIFY\n'
# Files whose contents are needed later; of all others only the checksum is.
KEEP = re.compile(r'/var/lib/dpkg/(status|diversions|info/[^/]+\.list)|/usr/lib/firmware/(amd|intel)-ucode/.*|/usr/share/misc/intel-microcode[^/]*'
                  r'|/var/lib/apt/lists/[^/]*|/boot/initrd[^/]*'
                  r'|/usr/share/vesper/image\.json|/usr/lib/os-release')


def read_table(stream):
    """The first half of unsquashfs -pf: {path: File}, and [(offset, path)] of the contents."""
    files, contents, links, line = {}, [], [], b''
    for part in stream:
        line += part
        # A line break inside a name is written as a backslash and a line break.
        if line.endswith(b'\\\n') and re.search(rb'(?<!\\)(\\\\)*\\\n$', line):
            continue
        entry, line = line, b''
        if entry == DATA_FOLLOWS:
            stream.readline()
            break
        if entry.startswith(b'#'):
            continue
        match = ENTRY.fullmatch(entry[:-1])
        if not match:
            raise Failure(f'unsquashfs wrote a line this tool cannot read: {entry[:200]!r}')
        name, kind, rest = match.groups()
        path = '/' + text_of(re.sub(rb'\\(.)', rb'\1', name, flags=re.DOTALL)).strip('/')
        kind = kind.decode()
        if kind == 'R':
            _, _, _, _, size, offset, _ = rest.split(b' ')
            files[path] = File('R', int(size))
            contents.append((int(offset), path))
        elif kind == 'L':  # a second name of a file in the table
            links.append((path, '/' + text_of(re.sub(rb'\\(.)', rb'\1', rest, flags=re.DOTALL)).strip('/')))
        elif kind == 'S':
            files[path] = File('S', target=text_of(rest.split(b' ', 4)[4]))
        elif kind != 'x':  # x: an extended attribute of an entry listed anyway
            files[path] = File(kind)
    for path, other in links:
        if other not in files:
            raise Failure(f'unsquashfs lists {shown(path)} as another name of {shown(other)}, which is not there')
        files[path] = files[other]
    return files, sorted(contents)


def read_system(squashfs):
    """{path: File} of the system in a squashfs, each file read once."""
    with tempfile.TemporaryFile() as errors:
        try:
            process = subprocess.Popen(['unsquashfs', '-pf', '-', str(squashfs)], stdout=subprocess.PIPE,
                                       stderr=errors, bufsize=1 << 20)
        except FileNotFoundError:
            raise Failure('unsquashfs is not installed (make sources runs this in a container that has it)') from None
        with process:
            stream = process.stdout
            files, contents = read_table(stream)
            position = 0
            for offset, path in contents:
                file = files[path]
                if file.size and offset != position:
                    raise Failure(f'unsquashfs wrote {shown(path)} out of order')
                position += file.size
                sha = hashlib.sha256()
                keep = [] if KEEP.fullmatch(path) else None
                left, start = file.size, b''
                while left:
                    block = stream.read(min(left, 1 << 20))
                    if not block:
                        raise Failure(f'the system ends in the middle of {shown(path)}: {last_words(errors)}')
                    start = start or block[:START]
                    left -= len(block)
                    sha.update(block)
                    if keep is not None:
                        keep.append(block)
                file.digest = sha.hexdigest()
                file.data = b''.join(keep) if keep is not None else None
                file.code = code_kind(path, start)
        if process.returncode:
            raise Failure(f'unsquashfs failed: {last_words(errors)}')
    if not files:
        raise Failure('the system in the ISO is empty')
    return files


def last_words(file):
    file.seek(0)
    return file.read().decode(errors='replace').strip()[-600:] or 'no reason given'


def unpack_iso(iso, work):
    """Unpack the ISO into work/iso. Returns that folder and the ISO's checksum, which is the same
    before and after, so that both are of one file."""
    before = sha256(iso)
    run('xorriso', '-osirrox', 'on', '-indev', str(iso.resolve()), '-extract', '/', str(work / 'iso'))
    # Folders come out as they were on the ISO, read-only.
    for folder, _, _ in os.walk(work):
        os.chmod(folder, 0o700)
    tree = Path(work / 'iso')
    if not (tree / 'live/filesystem.squashfs').is_file():
        raise Failure(f'{iso.name} has no live/filesystem.squashfs: is it a Vesper ISO?')
    if sha256(iso) != before:
        raise Failure(f'{iso.name} changed while it was read; run this again when nothing writes it')
    return tree, before


class Paths:
    """Real places of paths, following links to folders (/lib is usr/lib)."""

    def __init__(self, files):
        self.files, self.known = files, {'/': '/'}

    def real(self, path, depth=0):
        """The path with its folder's links followed, the last name left alone."""
        parent, name = os.path.split(os.path.normpath(path))
        return os.path.join(self.folder(parent, depth), name) if name else '/'

    def folder(self, path, depth=0):
        if path not in self.known:
            place = self.real(path, depth)
            entry = self.files.get(place)
            if entry and entry.kind == 'S' and depth < 40:
                place = self.folder(os.path.normpath(os.path.join(os.path.dirname(place), entry.target)), depth + 1)
            self.known[path] = place
        return self.known[path]

    def target(self, path):
        """Where a link ends up, through other links too (/etc/alternatives)."""
        for _ in range(40):
            path = self.real(path)
            entry = self.files.get(path)
            if not entry or entry.kind != 'S':
                break
            path = os.path.join(os.path.dirname(path), entry.target)
        return path
