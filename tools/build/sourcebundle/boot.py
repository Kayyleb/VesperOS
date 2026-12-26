# boot.py
"""The files on the ISO that start the computer, outside the system."""
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
import gzip
import io
import re
import struct
import tarfile
import zlib

from .common import Failure, code_kind, digest, run, sha256, shown
from .debian import deb_part

# live-build installs these packages next to the system while it makes the ISO, copies boot files
# out of them and removes them again. Only its log names them. (isohdpfx.bin, which binary_iso
# copies, is from isolinux, installed in binary_syslinux too.)
BOOT_STEPS = {'binary_syslinux', 'binary_grub-efi', 'binary_grub-pc', 'binary_grub-legacy', 'binary_memtest'}


def boot_packages(log):
    """{(name, version)} of the packages live-build unpacked for the ISO's boot files."""
    step, found = '', set()
    for line in log.splitlines():
        if match := re.match(r'\[[\d :-]+\] lb (\S+)', line):
            step = match[1]
        elif step in BOOT_STEPS and (match := re.match(r'Unpacking ([a-z0-9][^\s:]*)(?::\w+)? \((\S+)\) ', line)):
            found.add((match[1], match[2]))
    return found


# Everything on the ISO outside the system, pool/ and the kernel: what it may be, the source
# packages it comes from, and how it is checked. "copy": a package's file as it is. "isolinux": the
# same, but xorriso wrote the boot table into it. "grub": grub-mkimage made it of a package's modules
# (live-build's efi-image), so it is made again. "efi": a small disk holding the other loaders.
# From no package: "text" and "picture" (PNG), "catalog" (which boot file is for which computer), and
# "packed", a list that is there unpacked too.
ISO_FILES = (
    (r'dists/.*\.gz', (), 'packed'),
    (r'(isolinux|boot/grub)/.*\.png', (), 'picture'),
    (r'isolinux/boot\.cat', (), 'catalog'),
    (r'\.disk/.*|dists/.*|live/(filesystem\.(packages|packages-remove|size)|parameters)', (), 'text'),
    (r'(sha256|md5)sum\.(txt|README)|(isolinux|boot/grub)/.*\.(cfg|svg|txt)', (), 'text'),
    (r'isolinux/isolinux\.bin', ('syslinux',), 'isolinux'),
    (r'isolinux/[^/]+\.c32', ('syslinux',), 'copy'),
    (r'EFI/boot/bootx64\.efi', ('shim-signed', 'shim'), 'copy'),
    (r'EFI/boot/grubx64\.efi', ('grub-efi-amd64-signed', 'grub2'), 'copy'),
    (r'boot/grub/([^/]+-efi/[^/]+\.(mod|lst)|[^/]+\.pf2)', ('grub2',), 'copy'),
    (r'EFI/boot/bootia32\.efi|bootnet(x64|ia32)\.efi', ('grub2',), 'grub'),
    (r'(boot/grub/)?efi\.img', ('grub2',), 'efi'),
)
BOOT_SOURCES = {source for _, sources, _ in ISO_FILES for source in sources}
PLATFORMS = {'x64': 'x86_64-efi', 'ia32': 'i386-efi'}

# What live-build's scripts write: efi-image's start script inside GRUB's own images, and
# binary_grub-efi's on the EFI partition.
CORE_CONFIG = ('search --file --set=root /.disk/info\nset prefix=($root)/boot/grub\n'
               'source $prefix/{}/grub.cfg\n')
DISK_CONFIG = b'search --set=root --file /.disk/info\nset prefix=($root)/boot/grub\nconfigfile ($root)/boot/grub/grub.cfg\n'


# xorriso (-isohybrid-apm-hfsplus) puts this over the first bytes, which do nothing, for old Macs.
APPLE = b'ER\x08\0\0\0\x90\x90' + bytes(24)


class Boot:
    """The verified packages behind the boot files."""

    def __init__(self, packages, work):
        self.packages, self.work = [one for one in packages if one.contents and one.source[0] in BOOT_SOURCES], work
        self.modules = {}

    def has(self, checksum, sources):
        return any(what[:2] == ('R', checksum) for package in self.packages if package.source[0] in sources
                   for what in package.contents.files.values())

    def file(self, path):
        """The contents of a package's file, or None."""
        for package in self.packages:
            if package.file and path in package.contents.files:
                for name, entry, contents in deb_part(package.file.read_bytes(), package.file.name, 'data'):
                    if name == path and entry.isreg():
                        return contents()
        return None

    def isolinux(self, data, start):
        """isolinux.bin is the package's, with a table telling where it is on the ISO; and the ISO's
        first bytes, which start it from a USB stick, are the package's too."""
        original, first = self.file('/usr/lib/ISOLINUX/isolinux.bin'), self.file('/usr/lib/ISOLINUX/isohdpfx.bin')
        if not original or data[:8] + data[64:] != original[:8] + original[64:]:
            return "not isolinux's isolinux.bin"
        words = struct.unpack(f'<{(len(data) - 64) // 4}I', data[64:64 + (len(data) - 64) // 4 * 4])
        volume, _, size, checksum = struct.unpack_from('<4I', data, 8)
        if (volume, size, checksum) != (16, len(data), sum(words) & 0xffffffff) or data[24:64].strip(b'\0'):
            return 'its boot table holds something else'
        if not first or start[:432] not in (first[:432], APPLE + first[32:432]):
            return "the ISO's first bytes aren't isolinux's isohdpfx.bin"
        return ''

    def module_folder(self, platform):
        """GRUB's modules for a platform, unpacked from their package."""
        if platform not in self.modules:
            folder, prefix = self.work / platform, f'/usr/lib/grub/{platform}/'
            folder.mkdir()
            for package in self.packages:
                if package.file and any(path.startswith(prefix) for path in package.contents.files):
                    for name, entry, contents in deb_part(package.file.read_bytes(), package.file.name, 'data'):
                        if entry.isreg() and re.fullmatch(re.escape(prefix) + r'[\w.-]+', name):
                            (folder / name.removeprefix(prefix)).write_bytes(contents())
            self.modules[platform] = folder
        return self.modules[platform]

    def grub(self, data, efi_name, network=False):
        """Make one of live-build's GRUB images again, as its efi-image does; '' if data is the same."""
        platform = PLATFORMS[efi_name]
        folder, out = self.module_folder(platform), self.work / 'made.efi'
        parts = sorted(path.stem for path in folder.glob('part_*.mod'))
        if not parts:
            return f"the package with GRUB's {platform} modules isn't at hand"
        if network:
            prefix = {'x64': 'debian-live/amd64/grub', 'ia32': 'debian-live/i386/grub'}[efi_name]
            how = ['-p', prefix, 'search', 'configfile', 'normal', 'efinet', 'tftp', 'net']
        else:
            disk = memory_disk(data)
            if disk is None or not starts_grub(disk, platform):
                return "its start script isn't live-build's"
            (self.work / 'memdisk').write_bytes(disk)
            how = ['-m', str(self.work / 'memdisk'), '-p', '(memdisk)/boot/grub',
                   'search', 'iso9660', 'configfile', 'normal', 'memdisk', 'tar', *parts, 'fat']
        try:
            run('grub-mkimage', '-d', str(folder), '-O', platform, '-o', str(out), *how)
        except Failure as error:
            return f'it cannot be made again to compare: {error}'
        return '' if out.read_bytes() == data else "not what grub-mkimage makes of the package's modules"

    def efi_disk(self, data, tree):
        """An EFI disk image holds only loaders that are checked, and live-build's start script."""
        try:
            files = fat_files(data)
        except (ValueError, struct.error, IndexError) as error:
            return f'cannot read its FAT file system: {error}'
        if not any(name.startswith('efi/boot/') for name in files):
            return 'it holds no loader'
        for name, contents in files.items():
            on_iso = next((path for path in (tree / 'EFI/boot').glob('*') if f'efi/boot/{path.name}'.lower() == name), None)
            made = re.fullmatch(r'efi/boot/boot(x64|ia32)\.efi', name)
            if name == 'boot/grub/grub.cfg' and contents == DISK_CONFIG or on_iso and on_iso.read_bytes() == contents:
                continue
            wrong = self.grub(contents, made[1]) if made else 'nothing accounts for it'
            if wrong:
                return f'its {shown(name)}: {wrong}'
        return ''


def memory_disk(data):
    """The small tar archive inside a GRUB image, or None. GRUB keeps a list of modules in it: the
    word "mimg", where the first one is and the size of all; each starts with its type and size."""
    at = data.find(b'mimg')
    while at >= 0:
        for form, head in (('<4x4xQQ', 24), ('<4xII', 12)):  # 64 and 32 bits
            if at + head <= len(data):
                first, size = struct.unpack_from(form, data, at)
                entry, end = at + first, at + size
                while head <= first and entry + 8 <= end <= len(data):
                    kind, length = struct.unpack_from('<II', data, entry)
                    if length < 8:
                        break
                    if kind == 1:
                        return data[entry + 8:entry + length]
                    entry += length
        at = data.find(b'mimg', at + 1)
    return None


def starts_grub(disk, platform):
    """The tar archive has nothing but efi-image's start script."""
    try:
        with tarfile.open(fileobj=io.BytesIO(disk)) as tar:
            files = {member.name: tar.extractfile(member).read() if member.isreg() else None for member in tar}
    except (tarfile.TarError, EOFError):
        return False
    return files == {'boot': None, 'boot/grub': None, 'boot/grub/grub.cfg': CORE_CONFIG.format(platform).encode()}


def fat_files(data):
    """{path in lower case: contents} of a FAT12 or FAT16 file system. ValueError if it isn't one."""
    sector, cluster_sectors, reserved, fats, root_entries, small, _, fat_sectors = struct.unpack_from('<HBHBHHBH', data, 11)
    if data[510:512] != b'\x55\xaa' or sector not in (512, 1024, 2048, 4096) or not cluster_sectors or not fats or not fat_sectors:
        raise ValueError('not FAT12 or FAT16')
    total = small or struct.unpack_from('<I', data, 32)[0]
    root = (reserved + fats * fat_sectors) * sector
    first = root + (root_entries * 32 + sector - 1) // sector * sector
    size = cluster_sectors * sector
    clusters = (total * sector - first) // size
    if total * sector > len(data) or clusters >= 65525:
        raise ValueError('its size is wrong')
    table = data[reserved * sector:(reserved + fat_sectors) * sector]

    def chain(cluster):
        seen = []
        while 2 <= cluster < clusters + 2:
            if len(seen) > clusters:
                raise ValueError('a file has no end')
            seen.append(data[first + (cluster - 2) * size:first + (cluster - 1) * size])
            if clusters < 4085:
                word = struct.unpack_from('<H', table, cluster * 3 // 2)[0]
                cluster = word >> 4 if cluster & 1 else word & 0xfff
            else:
                cluster = struct.unpack_from('<H', table, cluster * 2)[0]
        return b''.join(seen)

    found = {}

    def folder(entries, prefix, depth):
        long = {}
        for at in range(0, len(entries) - 31, 32):
            entry = entries[at:at + 32]
            if entry[0] == 0:
                break
            if entry[0] == 0xe5:  # deleted
                long = {}
            elif entry[11] == 0x0f:  # a piece of a long name, last piece first
                long[entry[0] & 0x1f] = entry[1:11] + entry[14:26] + entry[28:32]
            else:
                if entry[0] == 0x2e:  # "." and "..", this folder and the one above
                    continue
                name = b''.join(long[number] for number in sorted(long)).decode('utf-16-le', 'replace').split('\0')[0]
                short = entry[:8].decode('cp437').rstrip() + '.' + entry[8:11].decode('cp437').rstrip()
                name, long = (name or short.rstrip('.')).lower(), {}
                start, length = struct.unpack_from('<HI', entry, 26)
                if entry[11] & 0x08:  # the disk's name, which has nothing in it
                    if start or length or prefix:
                        raise ValueError(f'{prefix}{name} is marked as the name of the disk, but is a file')
                    continue
                if prefix + name in found or depth > 8:
                    raise ValueError(f'{prefix}{name} is there twice')
                if entry[11] & 0x10:
                    folder(chain(start), f'{prefix}{name}/', depth + 1)
                else:
                    contents = chain(start)
                    if len(contents) < length:
                        raise ValueError(f'{prefix}{name} is cut short')
                    found[prefix + name] = contents[:length]

    folder(data[root:first], '', 0)
    return found


def is_text(name, data):
    try:
        text = data.decode('utf-8')
    except UnicodeDecodeError:
        return False
    return '\0' not in text and not code_kind('/' + name, data)


def is_png(data):
    """Whole PNG pieces up to the end mark, and nothing after it."""
    at = 8
    if not data.startswith(b'\x89PNG\r\n\x1a\n'):
        return False
    while at + 12 <= len(data):
        size, kind = struct.unpack_from('>I4s', data, at)
        end = at + 12 + size
        if end > len(data) or zlib.crc32(data[at + 4:end - 4]) != struct.unpack_from('>I', data, end - 4)[0]:
            return False
        if kind == b'IEND':
            return end == len(data) and not size
        at = end
    return False


def is_catalog(data):
    """El Torito: a first entry whose 16 words add up to 0, then 32 bytes for each boot file."""
    if len(data) != 2048 or data[:1] != b'\1' or data[30:32] != b'\x55\xaa' or sum(struct.unpack('<16H', data[:32])) & 0xffff:
        return False
    return all(entry[0] in (0x00, 0x88, 0x90, 0x91) and not entry[12:].strip(b'\0')
               for entry in (data[at:at + 32] for at in range(32, 2048, 32)) if entry[0] not in (0x90, 0x91))


def is_packed(data, beside):
    try:
        return beside.is_file() and gzip.decompress(data) == beside.read_bytes()
    except (OSError, EOFError, zlib.error):
        return False


def check_iso(tree, iso, names, boot, report):
    """Every file of the unpacked ISO that isn't checked elsewhere is in ISO_FILES and what it says."""
    with open(iso, 'rb') as file:
        start = file.read(512)
    for path in sorted(path for path in tree.rglob('*') if not path.is_dir() or path.is_symlink()):
        name = str(path.relative_to(tree))
        if name == 'live/filesystem.squashfs' or re.fullmatch(r'live/(vmlinuz|initrd)[^/]*|pool/.*\.deb', name):
            continue
        what = f'{shown(name)} ({path.lstat().st_size:,} bytes)'
        sources, how = next(((sources, how) for pattern, sources, how in ISO_FILES if re.fullmatch(pattern, name)),
                            (None, None))
        if sources is None or path.is_symlink():
            report.problem('boot', what)
            continue
        if absent := [source for source in sources if source not in names]:
            report.problem('log', f'{shown(name)} comes from {" and ".join(absent)}, but no such package was unpacked')
            continue
        data = path.read_bytes()
        if how == 'text':
            wrong = '' if is_text(name, data) else 'not plain text'
        elif how == 'picture':
            wrong = '' if is_png(data) else 'not a PNG picture, or more than that'
        elif how == 'catalog':
            wrong = '' if is_catalog(data) else 'not a boot catalog'
        elif how == 'packed':
            wrong = '' if is_packed(data, path.with_suffix('')) else 'not the same as the list beside it'
        elif how == 'copy':
            wrong = '' if boot.has(digest(data), sources) else f"not a file of {' or '.join(sources)}'s packages"
        elif how == 'isolinux':
            wrong = boot.isolinux(data, start)
        elif how == 'grub':
            wrong = boot.grub(data, re.search(r'(x64|ia32)\.efi', name)[1], name.startswith('bootnet'))
        else:
            wrong = boot.efi_disk(data, tree)
        if wrong:
            report.problem('boot', f'{what}: {wrong}')


def check_kernel(tree, files, owner, report):
    """The kernel and initrd the ISO starts are the system's. Returns {file: sha256}."""
    hashes = {}
    for kind in ('vmlinuz', 'initrd'):
        in_system = {path: file.digest for path, file in files.items()
                     if path.startswith(f'/boot/{kind}') and file.kind == 'R'}
        found = sorted(path for path in (tree / 'live').glob(f'{kind}*') if path.is_file())
        if not found:
            report.problem('kernel', f'the ISO has no live/{kind}')
        for path in found:
            name = path.name
            hashes[f'live/{name}'] = checksum = sha256(path)
            # live-build names the newest one plain "vmlinuz" as well.
            plain = name in ('vmlinuz', 'initrd.img')
            twins = [place for place, value in in_system.items() if value == checksum and
                     (plain or place == f'/boot/{name}')]
            if not twins:
                report.problem('kernel', f"live/{name} is not the system's own ({', '.join(sorted(in_system)) or 'it has none'})")
            elif kind == 'vmlinuz' and not any(place in owner for place in twins):
                report.problem('kernel', f'live/{name}: no installed package owns {", ".join(twins)}')
    return hashes
