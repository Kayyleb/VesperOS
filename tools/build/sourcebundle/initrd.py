# initrd.py
"""What is inside the initrd, compared with the system it was made from."""
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
import gzip
import lzma
import re
import struct

from .common import FIRMWARE, Failure, code_kind, digest, run, shown

# How a compressed archive starts, and what unpacks it. Python has no zstd before 3.14.
PACKED = (
    (b'\x28\xb5\x2f\xfd', lambda data: run('zstd', '-dcq', input=data)),
    (b'\x1f\x8b', gzip.decompress),
    (b'\xfd7zXZ\0', lambda data: unxz(data)),
)


# What mkinitramfs and the hooks it runs write themselves: (path, what must be in it). The rest is
# copied from the system.
MADE = tuple((re.compile(path), re.compile(contents, re.DOTALL)) for path, contents in (
    # Which scripts to run, in order. They run it.
    (r'/scripts/[\w-]+/ORDER', rb'(/scripts/[\w./-]+ "\$@"\n|\[ -e /conf/param\.conf \] && \. /conf/param\.conf\n)*'),
    (r'/conf/arch\.conf', rb'DPKG_ARCH=\w+\n'),
    (r'/etc/ld\.so\.cache', rb'glibc-ld\.so\.cache.*'),
    # live-boot's hook, and plymouth's, which looks up root.
    (r'/etc/nsswitch\.conf', rb'(hosts: files dns\n)?(passwd: files\n)?'),
    (r'/etc/passwd', rb'root:x:0:0:root:/root:/bin/sh\n'),
    # depmod's index of the drivers that were copied.
    (r'/usr/lib/modules/[^/]+/modules\.((alias|dep|symbols)(\.bin)?|devname|softdep|weakdep)', rb'(?!#!).*'),
))


def unxz(data):
    """All streams of an xz file; lzma.decompress would pass over what follows the last one."""
    out = []
    while data.strip(b'\0'):
        stream = lzma.LZMADecompressor(lzma.FORMAT_XZ)
        out.append(stream.decompress(data))
        if not stream.eof:
            raise EOFError('it is cut short')
        data = stream.unused_data
        data = data[len(data) - len(data.lstrip(b'\0')):]  # padding between streams
    return b''.join(out)


def members(data, name='the initrd'):
    """(path, kind, contents) of everything in an initrd: one or more cpio archives (format newc) one
    after the other, the last usually compressed. The kernel unpacks them all, so all count."""
    at, archives = 0, 0
    while at < len(data):
        if data[at] == 0:  # padding between archives
            at += 1
        elif data[at:at + 6] in (b'070701', b'070702'):
            at = yield from cpio(data, at, name)
            archives += 1
        else:
            unpack = next((unpack for magic, unpack in PACKED if data.startswith(magic, at)), None)
            if not unpack:
                raise Failure(f'{name}: an archive packed in a way this tool cannot read ({data[at:at + 6].hex()})')
            try:
                rest = unpack(data[at:])
            except (OSError, EOFError, lzma.LZMAError) as error:
                raise Failure(f'{name} is damaged: {error}') from None
            yield from members(rest, name)
            return
    if not archives:
        raise Failure(f'{name} is empty')


def cpio(data, at, name):
    """The entries of the archive at an offset; returns the offset after it."""
    contents, waiting = {}, []  # of files with several names, only the last one has the contents
    while True:
        header = data[at:at + 110]
        try:
            fields = [int(header[start:start + 8], 16) for start in range(6, 110, 8)]
        except ValueError:
            fields = []
        if len(header) < 110 or len(fields) != 13:
            raise Failure(f'{name} is damaged: a broken entry at {at}')
        number, mode, links, size, name_size = fields[0], fields[1], fields[4], fields[6], fields[11]
        path = data[at + 110:at + 110 + name_size - 1].decode('utf-8', 'surrogateescape')
        start = at + (110 + name_size + 3) // 4 * 4
        body = data[start:start + size]
        at = start + (size + 3) // 4 * 4
        if len(body) < size:
            raise Failure(f'{name} is damaged: it ends in the middle of {shown(path)}')
        if path == 'TRAILER!!!':
            break
        path = '/' + re.sub(r'^(\./|/)+', '', path)
        kind = {0o100000: 'R', 0o040000: 'D', 0o120000: 'S'}.get(mode & 0o170000, '?')
        if kind == 'R' and links > 1:
            contents[number] = contents.get(number) or body
            waiting.append((path, number))
        else:
            yield path, kind, body
    for path, number in waiting:
        yield path, 'R', contents[number]
    return at


def intel_updates(data):
    """The processor updates in one of Intel's files: each has a 48-byte header with its size."""
    at, found = 0, set()
    while at + 48 <= len(data):
        size = struct.unpack_from('<I', data, at + 32)[0] or 2048
        if struct.unpack_from('<I', data, at)[0] != 1 or size < 48 or at + size > len(data):
            return None
        found.add(data[at:at + size])
        at += size
    return found if not data[at:].strip(b'\0') else None


def microcode(path, data, files):
    """Is this one of the two files made of all of the system's processor updates?"""
    def ours(*folders):
        return [file.data for name, file in files.items() if name.startswith(folders) and file.data]
    if path == '/kernel/x86/microcode/AuthenticAMD.bin':
        parts = sorted(ours(FIRMWARE + 'amd-ucode/'), key=len, reverse=True)
        while data and (part := next((part for part in parts if data.startswith(part)), None)):
            data = data[len(part):]
        return not data
    if path == '/kernel/x86/microcode/GenuineIntel.bin':
        known = set().union(*(intel_updates(part) or () for part in ours(FIRMWARE + 'intel-ucode/', '/usr/share/misc/intel-microcode')))
        updates = intel_updates(data)
        return bool(updates) and updates <= known
    return False


def check_initrd(data, files, report):
    """Every file in the initrd is a file of the system, or one mkinitramfs makes. Returns the lines
    about those for unowned.txt."""
    system = {file.digest for file in files.values() if file.kind == 'R'}
    lines = []
    for path, kind, contents in members(data):
        if kind != 'R' or digest(contents) in system or microcode(path, contents, files):
            continue
        if not contents:
            lines.append(f'initrd:{shown(path)}\tempty')
        elif not code_kind(path, contents) and any(name.fullmatch(path) and what.fullmatch(contents) for name, what in MADE):
            lines.append(f'initrd:{shown(path)}\tmade by mkinitramfs')
        else:
            report.problem('initrd', f'{shown(path)} ({len(contents):,} bytes)')
    return lines
