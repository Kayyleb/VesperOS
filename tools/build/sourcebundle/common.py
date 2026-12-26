# common.py
"""What the parts of tools/build/source-bundle.py share: the report, and small helpers."""
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
import collections
import hashlib
import re
import subprocess

# What can be wrong, in the order it is printed: a heading, then what to do about it.
KINDS = {
    'commit': (
        "The ISO isn't from the commit being checked",
        'Build again from a clean checkout of the commit you want (make iso).'),
    'indexes': (
        "Debian's source lists in the image are missing or not Debian's",
        'live-build leaves them in /var/lib/apt/lists, and this check needs them. They are big '
        'and look like waste: did a hook or a size trim remove them? Keep them in the image.'),
    'source': (
        'No source found for these packages',
        "The exact version is neither in the image's source lists nor, now, on Debian's servers or "
        "snapshot.debian.org. If Debian released it within the last hours, run this again later. If "
        "it isn't Debian's, take the package out of the image. Only if no source is owed, add "
        '"no-source NAME REASON" to tools/build/source-bundle.known.'),
    'log': (
        "The build log doesn't say where the boot files come from",
        'The ISO has boot files no installed package lists; only build.log names their packages. '
        'Give the log of the same build with --log. If it is, live-build changed: see BOOT_STEPS '
        'in tools/build/sourcebundle/boot.py.'),
    'deb': (
        "Debian packages that couldn't be compared with the original",
        "Every installed package is compared with the .deb Debian signed, from live-build's cache/ or "
        "Debian's servers. Neither had these. Run this again right after make iso, with the network on."),
    'boot': (
        'Files on the ISO, outside the system, that nothing accounts for',
        "Find what puts or changes them there. If a new one belongs, add it to ISO_FILES in "
        "tools/build/sourcebundle/boot.py with the source it comes from; one that isn't its package's file "
        "was changed after Debian built it."),
    'kernel': (
        "The kernel the ISO starts isn't the system's own",
        "live/vmlinuz and live/initrd.img must be byte for byte the files in the system's /boot, "
        'and that kernel must come from an installed package. Something replaced one of them.'),
    'initrd': (
        "Files in the initrd that aren't the system's",
        'update-initramfs copies them from the system. One that is different now was copied from an '
        'older package (run update-initramfs after the last install) or put there by a hook in '
        '/etc/initramfs-tools or /usr/share/initramfs-tools. The few files that are made for it are in '
        'MADE in tools/build/sourcebundle/initrd.py.'),
    'own': (
        "Vesper's own packages that aren't the ones their source packages give",
        'Each needs the .changes, .dsc and archives of the same build beside the .deb, in dist/ '
        '(--own). A local build may have taken an older .deb: build the packages again (make deb), '
        'then the ISO.'),
    'pool': (
        "Packages in pool/ that aren't Debian's",
        "They aren't in Debian's signed package lists with that checksum, so the source isn't theirs. "
        "Clear live-build's cache/ and build again."),
    'program': (
        'Compiled programs or packages that no package owns',
        "Nobody can tell their source. Install them from a package, or don't ship them; "
        "tools/build/source-bundle.known can't excuse them."),
    'firmware': (
        'Firmware that no package owns',
        'Something downloaded or copied it during the build. Use a Debian firmware package '
        '(config/package-lists/firmware.list.chroot) or leave it out.'),
    'unowned': (
        'Files in program folders, scripts and other code, and archives, that no package owns',
        'If one of our hooks or a package makes the file during installation, add '
        '"made PATH REASON" to tools/build/source-bundle.known. If it is ours, it belongs in '
        'config/includes.chroot. Otherwise find out where it comes from. Compiled Python (.pyc) is best '
        'removed at the end of the build. Icons in /var/lib/swcatalog/icons come from packages that aren\'t '
        'here: config/rootfs/excludes must keep them out.'),
    'database': (
        "dpkg's database doesn't fit the packages",
        "/var/lib/dpkg/info lists files, or holds installation scripts, that aren't in the .deb the "
        'package came from, or a file is moved (diverted) that no installation script of the package moves. '
        'Somebody rebuilt the package or edited the database. A diversion a hook of ours makes on purpose '
        'needs "diverted PATH REASON" in tools/build/source-bundle.known.'),
    'changed': (
        "Files that differ from their package's own",
        "A file in config/includes.chroot, a hook or a rebuild replaced them, so the package's source "
        'no longer matches. Put the original back. If a hook changes one on purpose, add "changed '
        'PATH REASON" to tools/build/source-bundle.known (not for programs or firmware).'),
    'ours': (
        "Vesper's own files that differ from the commit",
        "The image's copy isn't the one in config/includes.chroot at the ISO's commit. If a hook edits "
        'it on purpose, add "changed PATH REASON" to tools/build/source-bundle.known; otherwise build '
        'again from a clean checkout.'),
    'pins': (
        "Source of Vesper's own parts that can't be pinned",
        'Every Rust program in src/ needs its Cargo.lock, and every crate there a checksum from crates.io.'),
}


class Failure(Exception):
    """The work can't be done at all (exit status 2)."""


class Report:
    def __init__(self):
        self.problems = collections.defaultdict(list)
        self.notes = []

    def problem(self, kind, text):
        if text not in self.problems[kind]:
            self.problems[kind].append(text)

    def note(self, title, lines):
        if lines:
            self.notes.append((title, lines))

    def count(self):
        return sum(len(lines) for lines in self.problems.values())

    def print(self):
        for title, lines in self.notes:
            print(f'\nFor information: {title}')
            for line in lines:
                print(f'    {line}')
        for number, kind in enumerate((kind for kind in KINDS if self.problems[kind]), 1):
            heading, advice = KINDS[kind]
            lines = sorted(self.problems[kind])
            print(f'\nPROBLEM {number}: {heading} ({len(lines)})')
            for line in lines:
                print(f'    {line}')
            print(f'  What to do: {advice}')


def run(*command, **options):
    """The output of a program; Failure if it is missing or fails."""
    try:
        done = subprocess.run(command, capture_output=True, check=False, **options)
    except FileNotFoundError:
        raise Failure(f'{command[0]} is not installed (make sources runs this in a container that has it)') from None
    if done.returncode:
        raise Failure(f'{command[0]} failed: {done.stderr.decode(errors="replace").strip()[-600:]}')
    return done.stdout


def sha256(path):
    with open(path, 'rb') as file:
        return hashlib.file_digest(file, 'sha256').hexdigest()


def text_of(data):
    return data.decode('utf-8', 'surrogateescape')


def shown(path):
    """A path that prints anywhere, whatever bytes are in it."""
    return path.encode('utf-8', 'surrogateescape').decode('utf-8', 'backslashreplace').replace('\n', '\\n')


# What the first bytes of a file say. Programs: Linux's (ELF), Windows' and EFI's (MZ), Mac's,
# Java's, WebAssembly, Android's, and libraries and Debian packages (ar). None may be nobody's.
PROGRAM = (b'\x7fELF', b'MZ', b'!<arch>\n', b'!<thin>\n', b'\xca\xfe\xba\xbe', b'\xfe\xed\xfa\xce', b'\xfe\xed\xfa\xcf',
           b'\xce\xfa\xed\xfe', b'\xcf\xfa\xed\xfe', b'\0asm', b'dex\n')
# Archives, packed files and disk images: (where, what). A program could be inside, unseen.
ARCHIVE = ((0, b'\x1f\x8b'), (0, b'\xfd7zXZ\0'), (0, b'\x28\xb5\x2f\xfd'), (0, b'BZh'), (0, b'\x5d\0\0'), (0, b'LZIP'),
           (0, b'\x89LZO\0'), (0, b'\x04\x22\x4d\x18'), (0, b'\x02\x21\x4c\x18'), (0, b'PK\x03\x04'), (0, b'PK\x05\x06'),
           (0, b'7z\xbc\xaf\x27\x1c'), (0, b'Rar!'), (0, b'\xed\xab\xee\xdb'), (0, b'07070'), (257, b'ustar'),
           (0, b'hsqs'), (0, b'sqsh'), (1024, b'\xe2\xe1\xf5\xe0'), (1080, b'\x53\xef'), (510, b'\x55\xaa'),
           (0x8001, b'CD001'), (0, b'QFI\xfb'), (0, b'KDMV'))
START = 0x8006  # so many first bytes it takes to tell
CODE = re.compile(r'.*\.(qml|js|mjs|py|pyc|pyo|pl|pm|rb|lua|tcl|sh|jar|wasm|qmlc|jsc|so|ko)(\.(xz|zst|gz))?')
FIRMWARE = '/usr/lib/firmware/'


def code_kind(path, start):
    """'program', 'code' (a script, or code by its name), 'archive' or '' for a file, by its first
    bytes and its name."""
    if start.startswith(PROGRAM):
        return 'program'
    if start.startswith(b'#!') or CODE.fullmatch(path):
        return 'code'
    return 'archive' if any(start.startswith(what, at) for at, what in ARCHIVE) else ''


# What a clean report doesn't mean; printed with every report, more in docs/plans/sources.md.
NOT_CHECKED = (
    "code inside a Debian package that Debian didn't name in Built-Using",
    "crates: vesper-search's build compares each with crates.io's checksum; here only the lists of checksums "
    'cargo left with them are',
    "settings, menus and other plain text that no package owns, on the ISO and in the system, settings in /etc that "
    'were changed, and "changed" files in tools/build/source-bundle.known: read them in unowned.txt',
    "other files no package owns whose name and first bytes don't look like a program, code or an archive: they are in "
    'unowned.txt too',
    'data files that installation scripts, hooks and mkinitramfs make ("made" and "filled" in '
    'tools/build/source-bundle.known, MADE in initrd.py): that they are what their reason says',
    "links and device files in the initrd, where isolinux.bin's boot table points, and what lies between files "
    'on the ISO and in the EFI disk image',
)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def json_text(value, name):
    """A field of a JSON object that must be text; '' if it is anything else."""
    found = value.get(name) if isinstance(value, dict) else None
    return found if isinstance(found, str) else ''
