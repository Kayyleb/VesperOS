# world.py
"""A made-up Debian and a made-up ISO for tests/shell/source_bundle_test.sh: World() is a good one, which
the cases then break. Every installed package has a .deb, and Debian's lists sign it."""
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
import gzip
import hashlib
import http.server
import io
import itertools
import json
import lzma
import os
import re
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import tomllib
import zlib
from pathlib import Path

WORK, REPO = Path(sys.argv[1]), Path(sys.argv[2])
TOOL = REPO / 'tools/build/source-bundle.py'
COMMIT = 'c0ffee' * 6 + 'c0de'
BUILD = f'0.1-20270115-g{COMMIT[:12]}'
ELF = b'\x7fELF\x02\x01\x01 a program: '
KERNEL = b'MZ kernel 6.1'
failures = 0


def fail(text):
    global failures
    failures += 1
    print(f'FAIL: {text}', file=sys.stderr)


def sha(data):
    return hashlib.sha256(data).hexdigest()


# ---- a made-up Debian ----

SHORTENED = {}  # {a source's entry in Sources: what a test puts there}


def md5sums(files):
    """As debhelper writes them: no links, and no settings."""
    return ''.join(f'{hashlib.md5(data).hexdigest()}  {path[1:]}\n' for path, data in files.items()
                   if not isinstance(data, tuple) and not path.startswith('/etc')).encode()


def source(name, version):
    files = [(f'{name}_{version.split(":")[-1]}.dsc', 100 + len(name)), (f'{name}_x.orig.tar.xz', 1000)]
    rows = ''.join(f'\n {sha(file.encode())} {size} {file}' for file, size in files)
    text = f'Package: {name}\nBinary: {name}-bin\nVersion: {version}\nDirectory: pool/{name}\nChecksums-Sha256:{rows}\n'
    return SHORTENED.get(text, text)


def binary(name, version, more=''):
    return f'Package: {name}\nVersion: {version}\nArchitecture: amd64\n{more}Description: made up\n'


def tarball(entries, compression, **options):
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode='w:' + compression, **options) as tar:
        for path, data in entries.items():
            member = tarfile.TarInfo(path)
            if data is None:
                member.type = tarfile.DIRTYPE
            elif isinstance(data, tuple):
                hard = data[0] == 'hard'
                member.type, member.linkname = tarfile.LNKTYPE if hard else tarfile.SYMTYPE, ('.' if hard else '') + data[1]
            else:
                member.size = len(data)
            tar.addfile(member, None if member.size == 0 else io.BytesIO(data))
    return out.getvalue()


MADE = {}


def deb(control, files=None, compression='xz', scripts=None):
    """A .deb holding the files ({path: bytes, or ('link', target)}), with md5sums as debhelper makes
    them and other control files (scripts)."""
    scripts = {**({'md5sums': md5sums(files)} if files else {}), **(scripts or {})}
    key = repr((control, files, compression, scripts))
    if key in MADE:
        return MADE[key]
    made = b'!<arch>\n'
    for name, content in (('debian-binary', b'2.0\n'),
                          (f'control.tar.{compression}', tarball({'./' + name: data for name, data in {
                              'control': control.encode(), **scripts}.items()}, compression)),
                          (f'data.tar.{compression}', tarball({'.' + path: data for path, data in (files or {}).items()}, compression))):
        made += f'{name:<16}{0:<12}{0:<6}{0:<6}{100644:<8}{len(content):<10}`\n'.encode() + content + b'\n' * (len(content) % 2)
    MADE[key] = made
    return made


def listed(control, data):
    """A package as Debian's Packages list has it: its control data and the .deb's checksum."""
    name, version = re.search('Package: (.*)', control)[1], re.search('Version: (.*)', control)[1].split(':')[-1]
    return f'{control}Filename: pool/{name}_{version}_amd64.deb\nSize: {len(data)}\nSHA256: {sha(data)}\n'


# ---- boot files ----

def fat(files, hide=None, twice=None):
    """A FAT12 disk of 512-byte clusters with the files ({'EFI/BOOT/X.EFI': bytes}, short names); one
    of them marked as the disk's name, or listed twice."""
    count = 2000
    table, clusters = [0xff8, 0xfff] + [0] * count, []

    def store(data):
        blocks = [data[at:at + 512].ljust(512, b'\0') for at in range(0, len(data), 512)] or [bytes(512)]
        first = len(clusters) + 2
        for number, block in enumerate(blocks):
            clusters.append(block)
            table[first + number] = 0xfff if number == len(blocks) - 1 else first + number + 1
        return first

    def entry(name, kind, first, size):
        base, _, ending = name.partition('.')
        return f'{base:<8}{ending:<3}'.encode().ljust(11) + bytes([kind]) + bytes(14) + struct.pack('<HI', first, size)

    def folder(prefix):
        entries, seen = b'', []
        for path, data in files.items():
            name, _, rest = path.removeprefix(prefix).partition('/')
            if not path.startswith(prefix) or name in seen:
                continue
            seen.append(name)
            kind = 0x28 if name == hide else 0x20
            entries += (entry(name, 0x10, store(entry('.', 0x10, 0, 0) + entry('..', 0x10, 0, 0) + folder(prefix + name + '/')), 0)
                        if rest else entry(name, kind, store(data), len(data)) * (2 if name == twice else 1))
        return entries

    root = (entry('VESPER', 0x08, 0, 0) + folder('')).ljust(32 * 16, b'\0')
    packed = b''.join(struct.pack('<I', table[at] | table[at + 1] << 12)[:3] for at in range(0, len(table) - 1, 2)).ljust(6 * 512, b'\0')
    boot = b'\xeb\x3c\x90mkfs.fat' + struct.pack('<HBHBHHBH', 512, 1, 1, 2, 16, 1 + 12 + 1 + count, 0xf8, 6)
    return (boot.ljust(510, b'\0') + b'\x55\xaa' + packed * 2 + root + b''.join(clusters)).ljust((14 + count) * 512, b'\0')


def cpio(files, magic=b'070701'):
    """An archive as mkinitramfs makes them. ('hard', path) is another name of an earlier file, whose
    contents come with the last name only."""
    out, numbers, names = b'', {}, {}
    for path, data in files.items():
        first = data[1] if isinstance(data, tuple) else path
        numbers.setdefault(first, len(numbers) + 1)
        names.setdefault(first, []).append(path)
    for path, data in [*files.items(), ('TRAILER!!!', b'')]:
        first = data[1] if isinstance(data, tuple) else path
        same = names.get(first, [path])
        if data is not None:
            data = files.get(first, b'') if path == same[-1] else b''
        mode, data = 0o40755 if data is None else 0o100755, data or b''
        name = path.encode() + b'\0'
        fields = [numbers.get(first, 0), mode, 0, 0, len(same), 0, len(data), 0, 0, 0, 0, len(name), sum(data) if magic == b'070702' else 0]
        out += magic + b''.join(b'%08X' % field for field in fields) + name
        out += bytes(-len(out) % 4) + data
        out += bytes(-len(data) % 4)
    return out


def boot_table(data, start=0x200):
    """isolinux.bin once xorriso has written into it where it is on the ISO."""
    words = struct.unpack(f'<{(len(data) - 64) // 4}I', data[64:])
    return data[:8] + struct.pack('<4I', 16, start, len(data), sum(words) & 0xffffffff) + bytes(40) + data[64:]


# isolinux's boot catalog for a BIOS and an EFI file, as xorriso writes it.
CATALOG = (struct.pack('<HH24xHH', 1, 0, 0x55aa, 0xaa55) + struct.pack('<BBHBBHI20x', 0x88, 0, 0, 0, 0, 4, 100)
           + struct.pack('<BBH28x', 0x91, 0xef, 1) + struct.pack('<BBHBBHI20x', 0x88, 0, 0, 0, 0, 4, 200)).ljust(2048, b'\0')


def png(*pieces):
    return b'\x89PNG\r\n\x1a\n' + b''.join(
        struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data)) for kind, data in pieces)


PICTURE = png((b'IHDR', bytes(13)), (b'IDAT', b'x'), (b'IEND', b''))


def mkimage(modules, platform, efi_name, network=None):
    """A GRUB image by the stand-in for grub-mkimage, asked as live-build's efi-image asks."""
    with tempfile.TemporaryDirectory(dir=WORK) as folder:
        folder = Path(folder)
        for path, data in modules.items():
            if path.startswith(f'/usr/lib/grub/{platform}/'):
                (folder / Path(path).name).write_bytes(data)
        how = ['-p', network, 'search', 'configfile', 'normal', 'efinet', 'tftp', 'net']
        if not network:
            (folder.parent / 'disk').write_bytes(tarball({'boot': None, 'boot/grub': None, 'boot/grub/grub.cfg': (
                'search --file --set=root /.disk/info\nset prefix=($root)/boot/grub\n'
                f'source $prefix/{platform}/grub.cfg\n').encode()}, ''))
            how = ['-m', folder.parent / 'disk', '-p', '(memdisk)/boot/grub', 'search', 'iso9660', 'configfile', 'normal',
                   'memdisk', 'tar', *sorted(path.stem for path in folder.glob('part_*.mod')), 'fat']
        subprocess.run([WORK / 'bin/grub-mkimage', '-d', folder, '-O', platform, '-o', folder.parent / 'core', *how], check=True)
        return (folder.parent / 'core').read_bytes()


# The packages the boot files come from. xorriso looks for the four bytes at
# 64 of isolinux.bin and the first 32 of isohdpfx.bin.
SHIM, GRUB, BIOS, MBR = b'MZ shim', b'MZ signed grub', bytes(range(64)) + b'\xfb\xc0\x78\x70' + bytes(range(200)) * 20, \
    b'\x33\xed' + b'\x90' * 30 + bytes(range(1, 101)) * 4
MODULES = {'/usr/lib/grub/x86_64-efi/tar.mod': ELF + b'tar', '/usr/lib/grub/x86_64-efi/part_gpt.mod': ELF + b'gpt',
           '/usr/lib/grub/x86_64-efi/fs.lst': b'tar\n'}
MODULES_32 = {'/usr/lib/grub/i386-efi/tar.mod': ELF + b'tar32', '/usr/lib/grub/i386-efi/part_msdos.mod': ELF + b'msdos32'}
POOL = {
    'pool/main/g/grub/grub-efi-amd64-signed_1+2.12+9_amd64.deb': (
        binary('grub-efi-amd64-signed', '1+2.12+9', 'Built-Using: grub2 (= 2.12-9)\n'), {'/usr/lib/grub/gcdx64.efi.signed': GRUB}, 'xz'),
    'pool/main/s/shim/shim-signed_1.51+16.1-2_amd64.deb': (
        binary('shim-signed', '1.51+16.1-2', 'Source: shim-signed (1.51)\n'), {'/usr/lib/shim/shimx64.efi.signed': SHIM}, 'gz')}
CACHE = {
    'isolinux_3%3a6.04-1_amd64.deb': (binary('isolinux', '3:6.04-1', 'Source: syslinux\n'), {
        '/usr/lib/ISOLINUX/isolinux.bin': BIOS, '/usr/lib/ISOLINUX/isohdpfx.bin': MBR}, 'xz'),
    'shim-unsigned_16.1-2_amd64.deb': (binary('shim-unsigned', '16.1-2', 'Source: shim\n'), {'/usr/lib/shim/shimx64.efi': b'MZ unsigned'}, 'xz'),
    'grub-efi-amd64-bin_2.12-9_amd64.deb': (binary('grub-efi-amd64-bin', '2.12-9', 'Source: grub2\n'), MODULES, 'xz'),
    'grub-efi-ia32-bin_2.12-9_amd64.deb': (binary('grub-efi-ia32-bin', '2.12-9', 'Source: grub2\n'), MODULES_32, 'xz')}
DEBS = {name: deb(*parts) for name, parts in {**POOL, **CACHE}.items()}
CORE = {'x64': mkimage(MODULES, 'x86_64-efi', 'x64'), 'ia32': mkimage(MODULES_32, 'i386-efi', 'ia32')}
NET = mkimage(MODULES, 'x86_64-efi', 'x64', 'debian-live/amd64/grub')
DISK = {'EFI/BOOT/BOOTX64.EFI': SHIM, 'EFI/BOOT/GRUBX64.EFI': GRUB, 'EFI/BOOT/BOOTIA32.EFI': CORE['ia32'],
        'BOOT/GRUB/GRUB.CFG': b'search --set=root --file /.disk/info\nset prefix=($root)/boot/grub\nconfigfile ($root)/boot/grub/grub.cfg\n'}

# The initrd: processor updates first, then the rest, compressed.
UCODE = {'/usr/lib/firmware/amd-ucode/a.bin': b'amd a', '/usr/lib/firmware/amd-ucode/b.bin': b'amd b',
         '/usr/lib/firmware/intel-ucode/06-01-01': struct.pack('<12I', 1, 2, 3, 4, 5, 6, 7, 0, 64, 0, 0, 0) + b'intel update 1..',
         '/usr/lib/firmware/intel-ucode/06-02-02': struct.pack('<12I', 1, 9, 3, 4, 5, 6, 7, 0, 64, 0, 0, 0) + b'intel update 2..'}
EARLY = {'kernel/x86/microcode/AuthenticAMD.bin': b'amd aamd b',
         'kernel/x86/microcode/GenuineIntel.bin': UCODE['/usr/lib/firmware/intel-ucode/06-02-02'] + UCODE['/usr/lib/firmware/intel-ucode/06-01-01']}
INSIDE = {'.': None, 'usr': None, 'init': b'#!/bin/sh\necho init\n', 'usr/bin/dpkg': ELF + b'dpkg', 'usr/lib/modules/6.1/a.ko': ELF + b'ko',
          'usr/bin/dpkg-too': ('hard', 'usr/bin/dpkg'), 'usr/lib/modules/6.1/modules.dep': b'a.ko:', 'etc/ld.so.cache': b'glibc-ld.so.cache1.1',
          'etc/nsswitch.conf': b'hosts: files dns\n', 'conf/empty': b'', 'conf/arch.conf': b'DPKG_ARCH=amd64\n',
          'scripts/init-top/ORDER': b'/scripts/init-top/udev "$@"\n[ -e /conf/param.conf ] && . /conf/param.conf\n'}


def initrd(early=EARLY, inside=INSIDE, pack=gzip.compress):
    return cpio(early) + bytes(100) + pack(cpio(inside))


INITRD = initrd()
OWN_VERSION, RUST = '0.1.0-2+deb13', 'Static-Built-Using: rustc (= 1.85.1+dfsg1-1+deb13u1)\n'

SOURCES = {
    'trixie': [('hello', '1.0-1'), ('foo', '1:2.3-4'), ('foo', '1:2.2-1'), ('rusty', '0.1-1'), ('glue', '3-1'),
               ('rust-a', '1.0-2'), ('rust-b', '2.0-1'), ('dpkg', '1.22'), ('base-files', '13.8'), ('linux', '6.1-1'),
               ('linux-signed-amd64', '6.1+1'), ('syslinux', '3:6.04-1'), ('grub2', '2.12-9'), ('shim', '16.1-2'),
               ('grub-efi-amd64-signed', '1+2.12+9'), ('shim-signed', '1.51'), ('hello', '1.0-2'), ('initramfs-tools', '0.1'),
               ('rustc', '1.85.1+dfsg1-1+deb13u1')],
    'trixie-updates': [], 'trixie-security': [('wget', '1')], 'trixie-backports': [('hello', '3.0-1~bpo13+1')],
}
BOOT_LISTED = [listed({**POOL, **CACHE}[name][0], data) for name, data in DEBS.items()]


OTHER_SOURCES = {'contrib': [('contributed', '1')], 'non-free-firmware': [('blobs', '1')]}  # the rest of trixie


def lists(sources, binaries, suites=None, other=None, icons=False):
    """{suite/file: bytes} as on Debian's servers, InRelease signed by the stand-in's rules. other:
    trixie's packages in contrib and non-free-firmware."""
    made = {}
    for suite in suites or sources:
        content = {'main/source/Sources': '\n'.join(source(*one) for one in sources.get(suite, [])),
                   'main/binary-amd64/Packages': '\n'.join(binaries.get(suite, []))}
        if suite == 'trixie' and other:
            for component, packages in other.items():
                content[f'{component}/source/Sources'] = '\n'.join(source(*one) for one in OTHER_SOURCES[component] if packages)
                content[f'{component}/binary-amd64/Packages'] = '\n'.join(packages)
            content |= {'main/i18n/Translation-en': 'Package: hello\n', 'main/dep11/Components-amd64.yml.gz': gzip.compress(b'apps', mtime=0)}
        if suite == 'trixie' and icons:
            content['main/dep11/icons-64x64.tar.gz'] = gzip.compress(b'icons', mtime=0)
        rows = ''
        for name, text in content.items():
            data = text if isinstance(text, bytes) else text.encode()
            if data:
                made[f'{suite}/{name}'] = data
            rows += f'\n {sha(data)} {len(data)} {name}'
            if suites:  # for a server, which has them packed
                made[f'{suite}/{name}.xz'] = lzma.compress(data)
                rows += f'\n {sha(lzma.compress(data))} 1 {name}.xz'
        made[f'{suite}/InRelease'] = f'Suite: x\nCodename: {suite}\nSHA256:{rows}\n\nSIGNED good'.encode()
    return made


def vendor(*locks):
    """The archive of all crates in these Cargo.lock files, as cargo vendor leaves them."""
    files = {}
    for crate in (crate for lock in locks for crate in tomllib.loads(lock.decode())['package'] if 'source' in crate):
        folder, code = f'vendor/{crate["name"]}-{crate["version"]}', f'// {crate["name"]}\n'.encode()
        files[f'{folder}/src/lib.rs'] = code
        files[f'{folder}/.cargo-checksum.json'] = json.dumps(
            {'files': {'src/lib.rs': sha(code)}, 'package': crate.get('checksum')}).encode()
    return files


def in_image(made):
    """The same as apt keeps them: unpacked, in one folder."""
    kept = {}
    for name, data in made.items():
        suite, file = name.split('/', 1)
        host = 'security.debian.org_debian-security' if suite == 'trixie-security' else 'deb.debian.org_debian'
        if not name.endswith('.xz'):
            kept[f'/var/lib/apt/lists/{host}_dists_{suite}_{file.replace("/", "_")}'] = data
    return kept


# ---- a made-up ISO ----

# Somebody else's program, which a script in tools/ fetches and pins.
UPSTREAM = tarball({'icons-2/icon.svg': b'<svg/>'}, 'gz')

LOCK = (b'version = 4\n[[package]]\nname = "vesper-search"\nversion = "0.1.0"\n[[package]]\nname = "zbus"\nversion = "5.1.0"\n'
        b'checksum = "' + b'ab' * 32 + b'"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\n')


class World:
    count = itertools.count()

    def __init__(self):
        self.number = str(next(self.count))
        self.url = f'{URL}/{self.number}'  # its own part of the server
        self.status, self.files, self.iso, self.repo = [], {}, {}, {}
        self.commit, self.options, self.env = COMMIT, [], {}
        self.checkout, self.crates = None, None
        self.binaries, self.sources = {suite: [] for suite in SOURCES}, SOURCES
        self.binaries['trixie'] = list(BOOT_LISTED)
        self.other = {component: [] for component in OTHER_SOURCES}
        self.server = {}
        # In a folder of its own, as live-build keeps those for the boot files.
        self.dist, self.cache = {}, {'packages.binary/' + name: DEBS[name] for name in CACHE}
        self.package('dpkg', '1.22', {'/usr/bin/dpkg': ELF + b'dpkg'})
        self.package('hello', '1.0-1', {'/usr/bin/hello': ELF + b'hello', '/usr/share/doc/a b\\c "d"': b'odd name',
                                        '/usr/share/doc/two\nlines': b'x', '/usr/share/doc/gr\u00fcn': 'gr\u00fcn'.encode()},
                     scripts={'postinst': b'#!/bin/sh\necho hello\n'})
        # Another source name and version, with an epoch, rebuilt once; files listed under /lib.
        self.package('libfoo1', '1:2.3-4+b1', {'/lib/libfoo.so.1': ELF + b'foo'}, 'Source: foo (1:2.3-4)\nMulti-Arch: same\n')
        self.package('bar-tools', '7-1', {'/usr/sbin/bar': b'#!/bin/sh\n'}, 'Source: foo (1:2.2-1)\n')
        self.package('rusty', '0.1-1', {'/usr/bin/rusty': ELF + b'rusty'},
                     'Built-Using: glue (= 3-1)\nStatic-Built-Using: rust-a (= 1.0-2),\n rust-b (= 2.0-1)\n')
        self.package('linux-image-6.1', '6.1-1', {'/boot/vmlinuz-6.1': KERNEL, '/usr/lib/modules/6.1/a.ko': ELF + b'ko'},
                     'Source: linux-signed-amd64 (6.1+1)\nBuilt-Using: linux (= 6.1-1)\n')
        self.package('base-files', '13.8', {'/usr/lib/os-release': b'NAME=Debian\n', '/etc/issue': b'Debian\n'},
                     scripts={'conffiles': b'/etc/issue\n'})
        self.package('initramfs-tools', '0.1', {'/usr/share/initramfs-tools/init': INSIDE['init'], **UCODE})
        self.package('contributed', '1', {'/usr/share/contributed': b'c'}, component='contrib')
        # Two names of one file.
        self.package('blobs', '1', {'/usr/lib/firmware/blob.bin': b'blob', '/usr/lib/firmware/same.bin': ('hard', '/usr/lib/firmware/blob.bin')},
                     component='non-free-firmware')
        self.package('grub-common', '2.12-9', {'/usr/share/grub/unicode.pf2': b'font'}, 'Source: grub2\n')
        self.own('vesper-search', OWN_VERSION, {'vesper-search': {'/usr/bin/vesper-search': ELF + b'search',
                                                                  '/usr/share/vs/link': ('link', 'x')}}, RUST)
        self.status.append('Package: gone\nStatus: deinstall ok config-files\nVersion: 9-9\nArchitecture: amd64\n')
        # os-release is diverted, as the 0200 hook does.
        self.files['/usr/lib/os-release.debian'] = self.files['/usr/lib/os-release']
        self.files['/usr/lib/os-release'] = f'NAME="Vesper"\nBUILD_ID="{BUILD}"\n'.encode()
        self.files['/var/lib/dpkg/diversions'] = b'/usr/lib/os-release\n/usr/lib/os-release.debian\n:\n'
        self.files['/var/lib/dpkg/info/format'] = b'1\n'
        self.files['/lib'] = ('link', 'usr/lib')
        self.files['/boot/initrd.img-6.1'] = INITRD
        self.files['/usr/bin/sayhello'] = ('link', 'hello')
        self.files['/usr/bin/hello-again'] = ('link', '/etc/alternatives/hello')
        self.files['/var/cache/some thing.cache'] = b'a cache'
        self.files['/usr/lib/made/by-hook.cache'] = b'made'
        self.files['/usr/local/bin/vesper-x'] = b'#!/bin/sh\necho x\n'
        self.files['/usr/share/vesper/image.json'] = json.dumps(
            {'version': '0.1', 'build_id': BUILD, 'commit': COMMIT, 'date': '20270115'}).encode()
        self.publish()
        # Another archive's list, which isn't Debian's and says nothing about Debian's packages.
        self.files['/var/lib/apt/lists/brave.example_dists_stable_InRelease'] = b'Suite: stable\n\nSIGNED none'
        self.iso = {'live/vmlinuz': KERNEL, 'live/vmlinuz-6.1': KERNEL, 'live/initrd.img': INITRD,
                    'live/initrd.img-6.1': INITRD, 'live/filesystem.packages': b'hello 1.0-1\n', '.disk/info': b'Vesper',
                    'live/filesystem.size': b'1', 'isolinux/isolinux.bin': boot_table(BIOS),
                    'isolinux/live.cfg': b'cfg', 'EFI/boot/bootx64.efi': SHIM, 'EFI/boot/grubx64.efi': GRUB,
                    'EFI/boot/bootia32.efi': CORE['ia32'], 'bootnetx64.efi': NET, 'boot/grub/x86_64-efi/tar.mod': ELF + b'tar',
                    'boot/grub/x86_64-efi/fs.lst': b'tar\n', 'boot/grub/unicode.pf2': b'font', 'boot/grub/grub.cfg': b'cfg',
                    'boot/grub/efi.img': fat(DISK), 'efi.img': fat({'EFI/BOOT/BOOTX64.EFI': CORE['x64']}),
                    'dists/trixie/Release': b'x', 'sha256sum.txt': b'x', 'isolinux/boot.cat': CATALOG, 'isolinux/splash.png': PICTURE,
                    'dists/trixie/main/binary-amd64/Packages': b'Package: x\n',
                    'dists/trixie/main/binary-amd64/Packages.gz': gzip.compress(b'Package: x\n'),
                    **{name: DEBS[name] for name in POOL}}
        self.start = MBR
        self.log = ('[2027-01-15 10:00:00] lb chroot_install-packages install\nUnpacking hello (1.0-1) ...\n'
                    'Unpacking not-for-boot (1) ...\n'
                    '[2027-01-15 10:01:00] lb binary_syslinux \nUnpacking isolinux (3:6.04-1) ...\n'
                    '[2027-01-15 10:01:30] lb binary_disk \nUnpacking nor-this (1) ...\n'
                    '[2027-01-15 10:02:00] lb binary_grub-efi \nUnpacking grub-efi-amd64-bin (2.12-9) ...\n'
                    'Unpacking grub-efi-ia32-bin (2.12-9) ...\n'
                    'Unpacking shim-unsigned:amd64 (16.1-2) ...\nUnpacking shim-signed:amd64 (1.51+16.1-2) ...\n'
                    'Unpacking hello (1.0-1) over (1.0-0) ...\n')
        self.known = 'diverted /usr/lib/os-release our hook\nmade /usr/lib/os-release our hook\nmade /usr/lib/made/*.cache a hook\n'
        self.repo |= {'config/includes.chroot/usr/local/bin/vesper-x': b'#!/bin/sh\necho x\n',
                      'tools/build/fetch-icons.sh': f'COMMIT=x\nSHA256={sha(UPSTREAM)}\n'.encode()}

    def initrd(self, inside, **options):
        """Another initrd, the same in the system and on the ISO."""
        self.files['/boot/initrd.img-6.1'] = self.iso['live/initrd.img'] = self.iso['live/initrd.img-6.1'] = initrd(inside=inside, **options)

    def publish(self):
        """Put Debian's lists, as they are now, into the image."""
        self.files.update(in_image(lists(self.sources, self.binaries, other=self.other)))

    def resign(self, old, new):
        """Debian says something else about its packages."""
        assert any(old in one for one in self.binaries['trixie']), old
        self.binaries['trixie'] = [one.replace(old, new) for one in self.binaries['trixie']]
        self.publish()

    def own(self, source, version, packages, extra='', installed=True, code=None, upstream_archive=None,
            extra_code=None, more=None, leave_out=None, damage=None):
        """One of Vesper's packages: in src/, built into dist/, and installed. Its source is code, by
        default a file or two, or somebody else's archive. The source package may have files the
        commit lacks (extra_code), more archives, and lack one or have it damaged."""
        upstream = version.rsplit('-', 1)[0]
        stanza = ''.join(f'\nPackage: {name}\nArchitecture: any\n' for name in packages)
        code = code if code is not None else ({'Cargo.lock': LOCK, 'Cargo.toml': b'[package]\nname = "vesper-search"\n'} if source == 'vesper-search'
                        else {'data/thing': source.encode()})
        packaging = {'debian/control': f'Source: {source}\n{stanza}'.encode(), 'debian/rules': b'#!/usr/bin/make -f\n'}
        self.repo.update({f'src/{source}/{path}': data for path, data in (packaging if upstream_archive else {**packaging, **code}).items()})
        self.repo['LICENSE'] = b'free'
        def rows(names):
            return 'Checksums-Sha256:' + ''.join(f'\n {sha(self.dist[name])} {len(self.dist[name])} {name}' for name in names) + '\n'
        archives, dsc = [f'{source}_{upstream}.orig.tar.xz', f'{source}_{version}.debian.tar.xz'], f'{source}_{version}.dsc'
        locks = [data for path, data in code.items() if path.endswith('Cargo.lock')]
        self.dist.update({archives[0]: upstream_archive or tarball({
            f'{source}-{upstream}/{path}': data for path, data in {**code, 'LICENSE': b'free', **(extra_code or {})}.items()}, 'xz'),
                          archives[1]: tarball({'debian': None, **packaging}, 'xz')})
        if locks:
            archives.append(f'{source}_{upstream}.orig-vendor.tar.xz')
            self.dist[archives[2]] = tarball(self.crates or vendor(*locks), 'xz')
        self.dist.update(more or {})
        archives = [name for name in (*archives, *(more or {})) if not leave_out or leave_out not in name]
        self.dist.update({name: self.dist[name][:len(self.dist[name]) // 2] for name in archives if damage and damage in name})
        self.dist[dsc] = f'Format: 3.0 (quilt)\nSource: {source}\nVersion: {version}\n{rows(archives)}'.encode()
        fields = extra + (f'Source: {source}\n' if list(packages) != [source] else '')
        debs = {f'{name}_{version}_amd64.deb': deb(binary(name, version, fields), files) for name, files in packages.items()}
        debs[f'{source}-dbgsym_{version}_amd64.deb'] = deb(binary(f'{source}-dbgsym', version, f'Source: {source}\n'), {'/usr/lib/debug/x': ELF})
        self.dist.update(debs)
        self.dist[f'{source}_{version}_amd64.changes'] = (
            f'Source: {source}\nVersion: {version}\n{rows([dsc, *archives, *debs])}').encode()
        for name, files in packages.items() if installed else ():
            self.package(name, version, files, fields, signed=False)

    def package(self, name, version, files, more='', scripts=None, signed=True, component='main'):
        """Install a package, and unless it is ours have its .deb in the cache and in Debian's lists."""
        control = binary(name, version, more)
        self.status.append(control.replace('Version:', 'Status: install ok installed\nVersion:', 1))
        self.files.update({re.sub('^/lib/', '/usr/lib/', path): data for path, data in files.items()})
        info = '/var/lib/dpkg/info/' + name + (':amd64' if 'Multi-Arch: same' in more else '')
        # dpkg writes these two itself; a path with a line break would be two, so none has one there.
        self.files[info + '.list'] = ('/.\n' + ''.join(path + '\n' for path in files if '\n' not in path)).encode()
        self.files[info + '.md5sums'] = md5sums(files)
        self.files.update({f'{info}.{script}': data for script, data in (scripts or {}).items()})
        if signed:
            made = deb(control, files, scripts=scripts)
            self.cache[f'packages.chroot/{name}_{version.replace(":", "%3a")}_amd64.deb'] = made
            (self.binaries['trixie'] if component == 'main' else self.other[component]).append(listed(control, made))
            if '/usr/lib/os-release' in self.files:
                self.publish()

    def replace(self, old, new):
        """Change dpkg's database."""
        assert any(old in one for one in self.status), old
        self.status = [one.replace(old, new) for one in self.status]

    def folders(self, base):
        """Write the system and the ISO's other files as folders; returns both."""
        system = dict(self.files, **{'/var/lib/dpkg/status': '\n'.join(self.status).encode()})
        for name, tree in (('system', system), ('iso', self.iso), ('dist', self.dist), ('cache', self.cache)):
            root = base / name
            root.mkdir(parents=True)
            for path, data in tree.items():
                place = root / path.lstrip('/')
                place.parent.mkdir(parents=True, exist_ok=True)
                if isinstance(data, tuple):
                    os.symlink(data[1], place) if data[0] == 'link' else os.link(root / data[1].lstrip('/'), place)
                else:
                    place.write_bytes(data)
        return base / 'system', base / 'iso'

    def run(self, real=False):
        base = WORK / f'case{self.number}'
        system, iso = self.folders(base)
        image, squashfs = base / 'vesper.iso', iso / 'live/filesystem.squashfs'
        env = dict(os.environ, no_proxy='*', TMPDIR=str(base), **self.env)
        if real:
            # The stand-ins come first in this script's own PATH.
            env['PATH'] = os.environ['REAL_PATH']
            subprocess.run(['mksquashfs', system, squashfs, '-comp', 'xz', '-quiet', '-no-progress'], check=True,
                           stdout=subprocess.DEVNULL, env=env)
            (base / 'mbr').write_bytes(MBR)
            subprocess.run(['xorriso', '-as', 'mkisofs', '-quiet', '-R', '-isohybrid-mbr', base / 'mbr', '-partition_offset', '16',
                            '-b', 'isolinux/isolinux.bin', '-c', 'isolinux/boot.cat', '-no-emul-boot', '-boot-load-size', '4',
                            '-boot-info-table', '-eltorito-alt-boot', '-e', 'boot/grub/efi.img', '-no-emul-boot',
                            '-isohybrid-gpt-basdat', '-isohybrid-apm-hfsplus', '-o', image, iso], check=True,
                           stderr=subprocess.DEVNULL, env=env)
            env['PATH'] = f'{base}/bin:{env["PATH"]}'
            (base / 'bin').mkdir()
            for name in ('gpgv', 'grub-mkimage'):
                shutil.copy(WORK / 'bin' / name, base / 'bin' / name)
        else:
            for target, folder in ((squashfs, system), (image, iso)):
                with tarfile.open(target, 'w') as tar:
                    for place in sorted(folder.rglob('*')):
                        if place != target:
                            tar.add(place, str(place.relative_to(folder)), recursive=False)
            # The first sector of an ISO isn't part of its files.
            image.write_bytes(self.start.ljust(512, b'\0') + image.read_bytes())
        (base / 'build.log').write_text(self.log)
        (base / 'known').write_text(self.known)
        # As git archive makes it, with the commit in its header.
        (base / 'checkout.tar').write_bytes(tarball(self.repo, '', format=tarfile.PAX_FORMAT, pax_headers={'comment': self.commit})
                                            if self.checkout is None else self.checkout)
        (base / 'out').mkdir()
        for name in ('MANIFEST.json', 'unowned.txt'):
            (base / 'out' / name).write_text('an older one')
        Server.worlds[self.number] = self
        self.asked = []
        started = time.monotonic()
        done = subprocess.run(
            [sys.executable, '-IB', TOOL, 'list', image, '--log', base / 'build.log', '--checkout', base / 'checkout.tar',
             '--output', base / 'out/MANIFEST.json', '--known', base / 'known',
             '--own', base / 'dist', '--cache', base / 'cache',
             '--keyring', 'the-keyring', '--mirror', self.url, '--snapshot', self.url + '/snapshot', *self.options],
            capture_output=True, text=True, env=env)
        self.code, self.out, self.seconds = done.returncode, done.stdout + done.stderr, time.monotonic() - started
        manifest = base / 'out/MANIFEST.json'
        self.manifest = json.loads(manifest.read_text()) if manifest.exists() else None
        listed = base / 'out/unowned.txt'
        self.unowned = listed.read_text().splitlines() if listed.exists() else None
        left = [path.name for path in base.glob('source-bundle.*')]
        if left:
            fail(f'temporary files left behind: {left}')
        if 'Traceback' in self.out:
            fail(f'it crashed:\n{self.out}')
        self.checksum = sha(image.read_bytes())
        shutil.rmtree(base)
        return self


class Server(http.server.BaseHTTPRequestHandler):
    """Serves files; ('cut',), ('hang',), ('trickle',) and ('error',) in place of bytes misbehave."""
    worlds, released = {}, threading.Event()

    def do_GET(self):
        _, number, path = self.path.split('/', 2)
        world = self.worlds[number]
        world.asked.append('/' + path)
        data = world.server.get('/' + path)
        if data == ('hang',):
            self.released.wait(60)
        elif isinstance(data, tuple):
            self.send_response(503 if data == ('error',) else 200)
            self.send_header('Content-Length', '100000')
            self.end_headers()
            try:
                for _ in range(1 if data != ('trickle',) else 300):
                    self.wfile.write(b'Suite')
                    time.sleep(0.1 if data == ('trickle',) else 0)
            except OSError:
                pass
        else:
            self.send_response(200 if data is not None else 404)
            self.end_headers()
            self.wfile.write(data or b'')

    def log_message(self, *_):
        pass


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Server)
threading.Thread(target=server.serve_forever, daemon=True).start()
URL = f'http://127.0.0.1:{server.server_port}'


