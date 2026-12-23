#!/usr/bin/env python3
"""Which source belongs to an ISO (docs/plans/sources.md).

Usage: make sources [ISO=FILE]     (in a Debian container; CI runs it on every ISO)
       python3 tools/source-bundle.py list ISO [--log build.log] [--commit SHA] [--own dist]
                                      [--output dist/MANIFEST.json] [--offline]

Whoever hands out programs under the GPL also owes their exact source. "list" reads a
finished ISO and finds the source of every program in it, down to each source file's size
and SHA-256, and writes that to MANIFEST.json. It fails when something has no known source:
a package missing from Debian's source lists, a program or firmware file no package owns, a
package's file that was overwritten, a kernel that isn't the image's own, or one of Vesper's
own packages (src/*/debian) that isn't the one built with its source package in dist/. It
prints everything it finds, not only the first problem. No source is downloaded; that will be
"pack" (not written yet).

Files that are there for a good reason are listed in tools/source-bundle.known. Beside the
manifest goes unowned.txt: every file no package owns, and why that is fine if we know.

Reading the ISO: xorriso unpacks it, then unsquashfs sends the whole system through a pipe
("-pf -": a table of all files, then their contents in that order). Python's lzma could read
live-build's xz images too, but on one processor, and it would need a squashfs reader of our
own. The pipe uses every processor, needs neither root nor 6 GB of disk, and each file is
read once. Needs: xorriso, unsquashfs (4.6), gpgv, and debian-archive-keyring.

Exit status: 0 all accounted for, 1 problems found, 2 it couldn't do its work.
Python standard library only (3.11+).
"""
import argparse
import collections
import gzip
import hashlib
import http.client
import io
import json
import lzma
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import tomllib
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
KEYRING = '/usr/share/keyrings/debian-archive-keyring.gpg'
SUITES = ('trixie', 'trixie-updates', 'trixie-security', 'trixie-backports')
COMPONENTS = ('main', 'contrib', 'non-free-firmware')
# For all questions to Debian's servers together, and for one answer; CI stops the step after 15
# minutes, and the report would be lost.
NETWORK_SECONDS, ANSWER_SECONDS = 300, 20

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
        '"no-source NAME REASON" to tools/source-bundle.known.'),
    'log': (
        "The build log doesn't say where the boot files come from",
        'The ISO has boot files no installed package lists; only build.log names their packages. '
        'Give the log of the same build with --log. If it is, live-build changed: see BOOT_STEPS '
        'in tools/source-bundle.py.'),
    'boot': (
        'Files on the ISO, outside the system, that nothing accounts for',
        "Find what puts or changes them there. If a new one belongs, add it to ISO_FILES in "
        "tools/source-bundle.py with the source it comes from; one that isn't its package's file was "
        "changed after Debian built it."),
    'kernel': (
        "The kernel the ISO starts isn't the system's own",
        "live/vmlinuz and live/initrd.img must be byte for byte the files in the system's /boot, "
        'and that kernel must come from an installed package. Something replaced one of them.'),
    'own': (
        "Vesper's own packages that aren't the ones their source packages give",
        'Each needs the .changes, .dsc and archives of the same build beside the .deb, in dist/ '
        '(--own). A local build may have taken an older .deb: build the packages again (make deb), '
        'then the ISO.'),
    'pool': (
        "Packages in pool/ that aren't Debian's",
        "Their checksum isn't in Debian's signed package lists, so they aren't the files the source "
        'belongs to. Clear live-build\'s cache/ and build again.'),
    'program': (
        'Compiled programs or packages that no package owns',
        "Nobody can tell their source. Install them from a package, or don't ship them; "
        "tools/source-bundle.known can't excuse them."),
    'firmware': (
        'Firmware that no package owns',
        'Something downloaded or copied it during the build. Use a Debian firmware package '
        '(config/package-lists/firmware.list.chroot) or leave it out.'),
    'unowned': (
        'Files in program folders, and scripts, that no package owns',
        'If one of our hooks or a package makes the file during installation, add '
        '"made PATH REASON" to tools/source-bundle.known. If it is ours, it belongs in '
        'config/includes.chroot. Otherwise find out where it comes from.'),
    'database': (
        "Installed packages whose list of files, or their checksums, is missing",
        'Without /var/lib/dpkg/info nobody can tell which package a program belongs to, or whether '
        'it is still the package\'s own. Did a hook or a size trim remove files there? Keep them.'),
    'changed': (
        "Files that differ from their package's own",
        'A file in config/includes.chroot or a hook overwrote them, so the package\'s source no '
        'longer matches. Put the original back. If a hook changes one on purpose, add "changed PATH '
        'REASON" to tools/source-bundle.known (not for programs or firmware).'),
    'unsure': (
        "Files at a package's path that its checksums don't cover",
        "The package itself has a link there or lists no checksum, so somebody else may have put "
        "this file there. Find out what did and put the package's own back. If a hook does it on "
        'purpose, add "changed PATH REASON" to tools/source-bundle.known (not for programs or firmware).'),
    'pins': (
        "Source of Vesper's own parts that can't be pinned",
        'Every crate in src/vesper-search/Cargo.lock needs a checksum from crates.io, and '
        'tools/fetch-fluent.sh a commit, a SHA-256 and a URL.'),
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


# ---- tools ----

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


# ---- the image ----

class File:
    """One entry of the system: kind is R (file), D (folder), S (link) or another letter."""
    __slots__ = ('kind', 'size', 'md5', 'sha256', 'program', 'script', 'data', 'target')

    def __init__(self, kind, size=0, target=None):
        self.kind, self.size, self.target = kind, size, target
        self.md5 = self.sha256 = self.data = None
        self.program = self.script = False


# ELF: Linux's compiled programs and libraries. The other is a Debian package.
PROGRAM = (b'\x7fELF', b'!<arch>\ndebian')

ENTRY = re.compile(rb'((?:[^\\ ]|\\.)*) ([A-Za-z]) ?(.*)', re.DOTALL)
DATA_FOLLOWS = b'# START OF DATA - DO NOT MODIFY\n'
KEEP = re.compile(r'/var/lib/dpkg/(status|diversions|info/[^/]+\.(list|md5sums))'
                  r'|/var/lib/apt/lists/[^/]*(InRelease|_Sources|_Packages)(\.\w+)?'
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
                md5 = hashlib.md5(usedforsecurity=False)
                sha = hashlib.sha256() if path.startswith('/boot/') else None
                keep = [] if KEEP.fullmatch(path) else None
                left, start = file.size, b''
                while left:
                    block = stream.read(min(left, 1 << 20))
                    if not block:
                        raise Failure(f'the system ends in the middle of {shown(path)}: {last_words(errors)}')
                    start = start or block[:16]
                    left -= len(block)
                    md5.update(block)
                    if sha:
                        sha.update(block)
                    if keep is not None:
                        keep.append(block)
                file.md5 = md5.hexdigest()
                file.sha256 = sha.hexdigest() if sha else None
                file.data = b''.join(keep) if keep is not None else None
                file.program, file.script = start.startswith(PROGRAM), start.startswith(b'#!')
        if process.returncode:
            raise Failure(f'unsquashfs failed: {last_words(errors)}')
    if not files:
        raise Failure('the system in the ISO is empty')
    return files


def last_words(file):
    file.seek(0)
    return file.read().decode(errors='replace').strip()[-600:] or 'no reason given'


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


# ---- packages ----

RELATION = re.compile(r'([a-z0-9][a-z0-9+.-]*)(?::\w+)? \(= ([^()\s]+)\)')


def stanzas(text):
    """The paragraphs of a Debian control file, each as {field: value}."""
    for block in re.split(r'\n\s*\n', text):
        fields, key = {}, None
        for line in block.splitlines():
            if line[:1] in (' ', '\t'):
                if key:
                    fields[key] += '\n' + line.strip()
            elif ':' in line:
                key, value = line.split(':', 1)
                fields[key] = value.strip()
        if fields:
            yield fields


class Package:
    def __init__(self, fields, place):
        self.name, self.version = fields.get('Package', ''), fields.get('Version', '')
        self.arch, self.place, self.fields = fields.get('Architecture', ''), place, fields
        self.file = None  # its .deb, if we have that
        if not self.name or not self.version:
            raise Failure(f'a package without a name or version ({place}): {fields}')
        # "Source: NAME (VERSION)"; what is left out is the same as the package's own. Debian
        # writes the version whenever they differ, so also for a rebuild (+b1).
        match = re.fullmatch(r'(\S+)(?:\s+\((\S+)\))?', fields.get('Source') or self.name)
        if not match:
            raise Failure(f'{self.name}: cannot read its Source field: {fields["Source"]}')
        self.source = (match[1], match[2] or self.version)
        # The source of code from other packages that was built into this one.
        # Debian writes Built-Using and Static-Built-Using; some tools add an X-...-Built-Using.
        self.built_using, self.unreadable = [], []
        for field in fields:
            if 'built-using' not in field.lower():
                continue
            for relation in filter(None, re.split(r'\s*,\s*', fields[field].strip())):
                match = RELATION.fullmatch(relation)
                if not match:
                    self.unreadable.append(f'{field}: {relation}')
                elif (match[1], match[2]) not in self.built_using:
                    self.built_using.append((match[1], match[2]))

    def sources(self):
        return [self.source, *self.built_using]


def installed(files):
    """The packages in dpkg's database, without those that were removed."""
    status = files.get('/var/lib/dpkg/status')
    if not status or not status.data:
        raise Failure('the system has no package database (/var/lib/dpkg/status)')
    return [Package(fields, 'installed') for fields in stanzas(text_of(status.data))
            if fields.get('Status', '').split()[-1:] not in (['not-installed'], ['config-files'])]


def deb_part(path, part):
    """A .deb's control or data files as (path, tar entry, function giving the contents). A .deb is
    an ar archive with a control.tar.* and a data.tar.* in it."""
    with open(path, 'rb') as file:
        if file.read(8) != b'!<arch>\n':
            raise Failure(f'{path.name} is not a Debian package')
        while header := file.read(60):
            try:
                name, size = header[:16].decode().strip().rstrip('/'), int(header[48:58])
                if name.startswith(part + '.tar'):
                    with tarfile.open(fileobj=io.BytesIO(file.read(size))) as tar:
                        for member in tar:
                            yield os.path.normpath(os.path.join('/', member.name)), member, \
                                lambda member=member, tar=tar: tar.extractfile(member).read()
                    return
            except (tarfile.TarError, lzma.LZMAError, ValueError, EOFError) as error:
                raise Failure(f'{path.name}: cannot read it: {error}') from None
            file.seek(size + size % 2, 1)
    raise Failure(f'{path.name} has no {part}.tar')


def read_deb(path, place):
    """The Package in a .deb file."""
    for name, _, contents in deb_part(path, 'control'):
        if name == '/control':
            package = Package(next(stanzas(text_of(contents())), {}), place)
            package.file = path
            return package
    raise Failure(f'{path.name} has no control file')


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


# ---- Debian's lists ----

class Lists:
    """Debian's signed lists: Sources (source packages and their files) and Packages."""

    def __init__(self, keyring):
        self.keyring, self.texts = keyring, {}

    def release(self, data, name):
        """{file: (sha256, size)} and the suite from an InRelease, once its signature is checked."""
        with tempfile.NamedTemporaryFile() as signed:
            signed.write(data)
            signed.flush()
            try:
                done = subprocess.run(['gpgv', '--status-fd', '2', '--keyring', self.keyring, '--output', '-',
                                       signed.name], capture_output=True, check=False)
            except FileNotFoundError:
                raise Failure('gpgv is not installed (make sources runs this in a container that has it)') from None
        status = done.stderr.decode(errors='replace')
        # Several keys sign; one this keyring doesn't have yet is no reason to doubt the others.
        if '[GNUPG:] GOODSIG ' not in status or '[GNUPG:] BADSIG ' in status:
            raise ValueError(f'{name} has no good signature by Debian')
        fields = next(stanzas(text_of(done.stdout)), {})
        rows = [row.split() for row in fields.get('SHA256', '').splitlines()]
        return fields.get('Codename', ''), {row[2]: (row[0], int(row[1])) for row in rows if len(row) == 3}

    def add(self, suite, name, data, wanted, origin):
        if hashlib.sha256(data).hexdigest() != wanted:
            raise ValueError(f"{suite} {name} isn't the file Debian signed ({origin})")
        self.texts[(origin, suite, name)] = text_of(data)

    def find(self, name, keys):
        """{key: (fields, suite, origin)} for the (package, version) keys, in all lists called name."""
        found, names = {}, {key[0] for key in keys}
        for (origin, suite, listed), text in self.texts.items():
            if not listed.endswith(name) or not names:
                continue
            for block in text.split('\n\n'):
                if (match := re.match(r'\n*Package: (\S+)', block)) and match[1] in names:
                    fields = next(stanzas(block))
                    key = (match[1], fields.get('Version', ''))
                    if key in keys:
                        found.setdefault(key, (fields, suite, origin))
        return found


def lists_in_image(files, arch, lists, report):
    """Load the lists apt left in the image. False if they are no use at all."""
    folder = '/var/lib/apt/lists/'
    here = {path.removeprefix(folder): file.data for path, file in files.items()
            if path.startswith(folder) and file.data is not None}
    suites = {}
    for name, data in here.items():
        # One set per archive and suite: deb.debian.org_debian_dists_trixie-updates_InRelease
        if not (match := re.fullmatch(r'(.*_dists_([^_]+)_)InRelease', name)) or match[2] not in SUITES:
            continue
        try:
            suite, signed = lists.release(data, name)
        except ValueError as error:
            report.problem('indexes', str(error))
            continue
        suites[suite] = (match[1], signed)
    if not any(re.search(r'_Sources(\.\w+)?$', name) for name in here):
        report.problem('indexes', 'the image has no source lists (/var/lib/apt/lists/*_Sources)')
        return False
    for suite in SUITES:
        if suite not in suites:
            report.problem('indexes', f'{suite}: no signed list in the image')
            continue
        prefix, signed = suites[suite]
        for component in COMPONENTS:
            for name in (f'{component}/source/Sources', f'{component}/binary-{arch}/Packages'):
                wanted, size = signed.get(name, ('', 0))
                if not size:
                    continue  # Debian lists it as empty, or not at all
                try:
                    data = unpacked(here, prefix + name.replace('/', '_'))
                    if data is None:
                        raise ValueError(f'{suite} {name} is missing')
                    lists.add(suite, name, data, wanted, 'image')
                except ValueError as error:
                    report.problem('indexes', str(error))
    return any(name.endswith('Sources') for _, _, name in lists.texts)


def unpacked(here, name):
    """A list, however apt keeps it (Acquire::GzipIndexes); None if it isn't there."""
    for suffix, unpack in (('', bytes), ('.gz', gzip.decompress), ('.xz', lzma.decompress)):
        if name + suffix in here:
            return unpack(here[name + suffix])
    if others := [other for other in here if other.startswith(name + '.')]:
        raise ValueError(f'{others[0]}: compressed in a way this tool cannot read')
    return None


class Debian:
    """Debian's servers, for the few versions the image's lists don't have. Packages go into the
    image a few minutes before its lists, those in pool/ and for the boot files a few minutes
    after; Debian may release an update in between."""
    LIVE = (('debian', ('trixie-updates', 'trixie-backports', 'trixie')), ('debian-security', ('trixie-security',)))
    # An update waits in proposed-updates first, which is when snapshot sees its files.
    THEN = {'debian': ('trixie-proposed-updates', 'trixie-updates', 'trixie-backports', 'trixie'),
            'debian-security': ('trixie-security',)}
    MOST = 25

    def __init__(self, lists, arch, mirror, snapshot, seconds, wait):
        self.lists, self.arch, self.mirror, self.snapshot = lists, arch, mirror, snapshot
        self.seconds, self.wait, self.end = seconds, wait, None
        self.tried, self.notes = {}, []
        # Servers that failed us and how; those in down aren't asked again.
        self.failed, self.down = {}, set()

    def get(self, url):
        """What a server has at url, or None. Never raises, and gives up in time."""
        if url not in self.tried:
            self.tried[url] = None
            self.end = self.end or time.monotonic() + self.seconds
            server = urllib.parse.urlsplit(url).netloc
            for attempt in range(3):
                if server in self.down:
                    break
                try:
                    self.tried[url] = self.read(url)
                    break
                except (OSError, ValueError, http.client.HTTPException) as error:
                    # 404: it answered, and doesn't have it.
                    if getattr(error, 'code', None) in (404, 410):
                        self.notes.append(f'{url}: not there')
                        break
                    late = isinstance(getattr(error, 'reason', error), TimeoutError)
                    if not late and attempt < 2 and self.end - time.monotonic() > 5:
                        time.sleep(attempt * 3)
                        continue
                    answered = isinstance(error, (urllib.error.HTTPError, http.client.HTTPException))
                    self.failed[server] = "gave no complete answer" if answered else "couldn't be reached"
                    self.notes.append(f'{url}: {error or type(error).__name__}')
                    if not answered:
                        self.down.add(server)
                    break
        return self.tried[url]

    def read(self, url):
        def left():
            seconds = self.end - time.monotonic()
            if seconds <= 0:
                raise TimeoutError(f"the {self.seconds} seconds for Debian's servers are used up")
            return seconds
        request = urllib.request.Request(url, headers={'User-Agent': 'source-bundle'})
        with urllib.request.urlopen(request, timeout=min(self.wait, left())) as answer:
            parts, size = [], 0
            while block := answer.read1(1 << 16):  # one piece at a time, so a trickle can't last
                parts.append(block)
                size += len(block)
                left()
            if (wanted := answer.headers.get('Content-Length')) and size < int(wanted):
                raise http.client.IncompleteRead(b'', int(wanted) - size)
        return b''.join(parts)

    def trouble(self):
        """Why a version that wasn't found may be there after all."""
        return '; '.join(f'{server} {how}' for server, how in sorted(self.failed.items()))

    def load(self, archive, suites, kind):
        """Fetch one archive's lists of a kind ('source/Sources'), signature and hash checked."""
        for suite in suites:
            if not (release := self.get(f'{archive}/dists/{suite}/InRelease')):
                continue
            try:
                _, signed = self.lists.release(release, f'{archive} {suite}')
                for component in COMPONENTS:
                    name = f'{component}/{kind}'
                    if signed.get(name, ('', 0))[1] and name + '.xz' in signed:
                        if data := self.get(f'{archive}/dists/{suite}/{name}.xz'):
                            self.lists.add(suite, name, lzma.decompress(data), signed[name][0], archive)
            except (ValueError, lzma.LZMAError) as error:
                self.notes.append(str(error))

    def seen(self, query, endings, missing):
        """(archive, time) when snapshot.debian.org first had each missing package's file."""
        times = set()
        for name, version in sorted(missing):
            answer = self.get(f'{self.snapshot}/mr/' + query.format(*map(urllib.parse.quote, (name, version))))
            try:
                for places in json.loads(answer or b'{}').get('fileinfo', {}).values():
                    times.update((place['archive_name'], place['first_seen']) for place in places
                                 if place['archive_name'] in self.THEN and place['name'].endswith(endings))
            except (ValueError, KeyError, TypeError, AttributeError):
                self.notes.append(f'snapshot.debian.org gave no usable answer for {name} {version}')
        return sorted(times)

    def look(self, kind, query, endings, missing):
        """Load lists until none of the missing (name, version) is left, or nothing else can be tried."""
        def left():
            return set(missing) - set(self.lists.find(kind, missing))
        if len(missing) > self.MOST:
            self.notes.append(f'{len(missing)} versions missing: more than an update during the build explains, '
                              "so Debian's servers weren't asked")
            return
        for archive, suites in self.LIVE:
            if left():
                self.load(f'{self.mirror}/{archive}', suites, kind)
        for archive, moment in self.seen(query, endings, left()):
            if left():
                self.load(f'{self.snapshot}/archive/{archive}/{moment}', self.THEN[archive], kind)

    def look_for_sources(self, missing):
        self.look('source/Sources', 'package/{}/{}/srcfiles?fileinfo=1', ('.dsc',), missing)

    def look_for_packages(self, missing):
        self.look(f'binary-{self.arch}/Packages', 'binary/{}/{}/binfiles?fileinfo=1',
                  (f'_{self.arch}.deb', '_all.deb'), missing)


# ---- known files ----

FIRMWARE = '/usr/lib/firmware/'
PROGRAM_FOLDERS = ('/usr/bin/', '/usr/sbin/', '/usr/lib/', '/usr/lib32/', '/usr/lib64/', '/usr/libx32/',
                   '/usr/libexec/', '/usr/local/', '/usr/games/', '/opt/', '/srv/')


class Known:
    """tools/source-bundle.known: lines of KIND WHAT REASON."""
    WORDS = ('made', 'changed', 'no-source')

    def __init__(self, path):
        self.entries, self.used = [], set()
        for number, line in enumerate(path.read_text().splitlines(), 1):
            if not line.strip() or line.startswith('#'):
                continue
            words = line.split(None, 2)
            if len(words) < 3 or words[0] not in self.WORDS:
                raise Failure(f'{path.name} line {number}: expected "KIND WHAT REASON", KIND one of {self.WORDS}')
            if words[0] != 'no-source' and not words[1].startswith('/'):
                raise Failure(f'{path.name} line {number}: {words[1]} is not a full path')
            if words[0] != 'made' and '*' in words[1]:
                raise Failure(f'{path.name} line {number}: {words[0]} takes one exact name, without *')
            if words[1].startswith(FIRMWARE):
                raise Failure(f"{path.name} line {number}: firmware can't be excused")
            # * stays within a folder, ** doesn't.
            pattern = ''.join({'**': '.*', '*': '[^/]*'}.get(part) or re.escape(part)
                              for part in re.split(r'(\*\*|\*)', words[1]))
            self.entries.append((words[0], words[1], re.compile(pattern, re.DOTALL), words[2]))

    def reason(self, kind, what):
        for entry in self.entries:
            if entry[0] == kind and entry[2].fullmatch(what):
                self.used.add(entry[:2])
                return entry[3]
        return None

    def unused(self):
        return [f'{kind} {what}' for kind, what, _, _ in self.entries if (kind, what) not in self.used]


# ---- the checks ----



class Owned:
    """What the installed packages say about the system's files (/var/lib/dpkg)."""

    def __init__(self, files, packages):
        self.files, self.paths, self.moved = files, Paths(files), {}
        if diversions := files.get('/var/lib/dpkg/diversions'):
            rows = text_of(diversions.data).splitlines()
            for path, target, by in zip(rows[::3], rows[1::3], rows[2::3]):
                self.moved[path] = (target, by)
        # owner: path to package. sums: path to [(package, md5)]. trusted: settings still as shipped.
        self.owner, self.sums, self.trusted = {}, collections.defaultdict(list), set()
        self.no_list, self.no_sums = [], {}
        for package in packages:
            self.read(package)

    def info(self, package, kind):
        for name in (f'{package.name}:{package.arch}', package.name):
            if file := self.files.get(f'/var/lib/dpkg/info/{name}.{kind}'):
                return text_of(file.data)
        return None

    def place(self, path, package):
        """Where a package's file really is. A diversion moves everyone's file except that of the
        package that asked for it."""
        target, by = self.moved.get(path, (path, None))
        return self.paths.real(path if by == package.name else target)

    def read(self, package):
        listed = self.info(package, 'list')
        if listed is None:
            self.no_list.append(package)
            return
        places = {path: self.place(path, package) for path in listed.splitlines()}
        self.owner.update(dict.fromkeys(places.values(), package))
        # dpkg keeps the settings' checksums in its database, and lists none for them below.
        settings = set()
        for row in package.fields.get('Conffiles', '').splitlines():
            path, _, rest = row.strip().partition(' ')
            settings.add(path)
            file = self.files.get(places.get(path))
            if file and file.md5 and file.md5 == rest.split(' ')[0]:
                self.trusted.add(places[path])
        sums = self.info(package, 'md5sums')
        if not sums and any(path not in settings and (file := self.files.get(place)) and file.kind == 'R'
                            for path, place in places.items()):
            self.no_sums[package.name] = package
        for line in (sums or '').splitlines():
            md5, _, path = line.partition('  ')
            # A path no longer in the list went to another package, with its file.
            if '/' + path in places:
                self.sums[places['/' + path]].append((package, md5))


def python_cache(path, owner):
    """Is this Python's compiled copy of a package's .py file beside it?"""
    match = re.fullmatch(r'(.*/)__pycache__/([^/]+)\.cpython-\d+(\.opt-\d)?\.pyc', path, re.DOTALL)
    return bool(match) and f'{match[1]}{match[2]}.py' in owner


def check_files(files, owned, known, repo, report):
    """No file of the system is unexplained. Returns the lines of unowned.txt."""
    for package in owned.no_list:
        report.problem('database', f'{package.name} {package.version}: no list of its files')
    for package in owned.no_sums.values():
        report.problem('database', f'{package.name} {package.version}: no checksums of its files')
    includes = repo / 'config/includes.chroot'
    folders, lines = collections.Counter(), []
    for path, file in sorted(files.items()):
        if path in owned.owner or file.kind not in 'RS':
            continue
        size = f'{shown(path)} ({file.size:,} bytes'
        ours = includes / path[1:]
        same = file.kind == 'R' and ours.is_file() and \
            hashlib.md5(ours.read_bytes(), usedforsecurity=False).hexdigest() == file.md5
        why = ''
        if file.kind == 'R' and file.program:
            report.problem('program', f'{size})')
            why = 'PROBLEM'
        elif path.startswith(FIRMWARE):
            end = owned.paths.target(path)
            # A link: another name of a package's file (regulatory.db is an alternative).
            if file.kind == 'S' and (end in owned.owner or end not in files):
                why = 'link to ' + shown(end)
            else:
                report.problem('firmware', f'{size})')
                why = 'PROBLEM'
        elif same:
            why = 'the same as in config/includes.chroot'
        elif file.kind == 'R' and python_cache(path, owned.owner):
            why = "Python's copy of a package's file"
        elif file.kind == 'R' and (path.startswith(PROGRAM_FOLDERS) or
                                   file.script and not path.startswith('/var/lib/dpkg/info/')):
            why = known.reason('made', path)
            if why is None:
                differs = ', not the same as in config/includes.chroot' if ours.is_file() else ''
                report.problem('unowned', f'{size}{differs})')
                why = 'PROBLEM'
        lines.append(f'{shown(path)}\t{why}' if why else shown(path))
        folders['/'.join(path.split('/')[:4])] += 1
    report.note(f'{folders.total():,} files no package owns, by folder; every one is in unowned.txt',
                [f'{count:7,}  {shown(folder)}' for folder, count in folders.most_common()])

    for path, owner in sorted(owned.owner.items()):
        file = files.get(path)
        if file is None or file.kind != 'R' or path in owned.sums or path in owned.trusted or \
                owner.name in owned.no_sums:
            continue
        firmware = path.startswith(FIRMWARE)
        if (file.program or firmware or path.startswith(PROGRAM_FOLDERS)) and \
                (file.program or firmware or not known.reason('changed', path)):
            report.problem('unsure', f'{shown(path)} ({owner.name} {owner.version})')
    gone = []
    for path, claims in sorted(owned.sums.items()):
        file = files.get(path)
        for package, md5 in claims:
            if file is None:
                gone.append(f'{shown(path)}\tmissing, from {package.name}')
            elif file.md5 != md5 and (file.program or path.startswith(FIRMWARE) or not known.reason('changed', path)):
                what = '' if file.kind == 'R' else ', no longer a plain file'
                report.problem('changed', f'{shown(path)} ({package.name} {package.version}{what})')
    report.note(f"{len(gone):,} files of installed packages that aren't in the image; all are in unowned.txt",
                [line.replace('\tmissing, from ', ' (') + ')' for line in gone[:25]])
    return lines + gone


# Everything on the ISO outside the system, pool/ and the kernel: what it may be, the source
# packages it comes from, and how it got there. "copy": a package's file as it is. "patched":
# xorriso wrote the boot table into it. "made": built during the ISO build out of those
# packages, so there is nothing to compare it with. "text": from no package, so no program.
ISO_FILES = (
    (r'\.disk/.*|dists/.*|live/(filesystem\.(packages|packages-remove|size)|parameters)', (), 'text'),
    (r'(sha256|md5)sum\.(txt|README)|(isolinux|boot/grub)/.*\.(cfg|cat|svg|png|txt)', (), 'text'),
    (r'isolinux/isolinux\.bin', ('syslinux',), 'patched'),
    (r'isolinux/[^/]+\.c32', ('syslinux',), 'copy'),
    (r'EFI/boot/bootx64\.efi', ('shim-signed', 'shim'), 'copy'),
    (r'EFI/boot/grubx64\.efi', ('grub-efi-amd64-signed', 'grub2'), 'copy'),
    (r'boot/grub/([^/]+-efi/[^/]+\.(mod|lst)|[^/]+\.pf2)', ('grub2',), 'copy'),
    (r'EFI/boot/\w+\.efi|(boot/grub/)?efi\.img|bootnet\w+\.efi', ('grub2',), 'made'),
)
BOOT_SOURCES = {source for _, sources, _ in ISO_FILES for source in sources}


def md5_of(data, patched=False):
    # The boot table is the 56 bytes from the eighth on.
    return hashlib.md5(data[:8] + bytes(56) + data[64:] if patched else data, usedforsecurity=False).hexdigest()


def boot_contents(boot, debs, files, owned):
    """({source: checksums of its packages' files}, {source: its packages that aren't at hand})."""
    contents, lacking = collections.defaultdict(set), collections.defaultdict(set)
    at_hand = {(package.name, package.version) for package in debs}
    for package in boot:
        if package.source[0] in BOOT_SOURCES and (package.name, package.version) not in at_hand:
            lacking[package.source[0]].add(package.name)
    for package in debs:
        if package.source[0] in BOOT_SOURCES:
            for name, member, data in deb_part(package.file, 'data'):
                if member.isreg():
                    contents[package.source[0]].add(md5_of(data(), name.endswith('/isolinux.bin')))
    for path, claims in owned.sums.items():
        for package, md5 in claims:
            if package.source[0] in BOOT_SOURCES and path in files and files[path].md5 == md5:
                contents[package.source[0]].add(md5)
    return contents, lacking


def check_iso(tree, names, contents, lacking, report):
    """Every file of the unpacked ISO that isn't checked elsewhere must be in ISO_FILES, and a
    package's own where it can be compared. Returns {file: why it couldn't be}."""
    not_compared = {}
    for path in sorted(path for path in tree.rglob('*') if not path.is_dir() or path.is_symlink()):
        name = str(path.relative_to(tree))
        if name == 'live/filesystem.squashfs' or re.fullmatch(r'live/(vmlinuz|initrd).*|pool/.*\.deb', name):
            continue
        size = f'{shown(name)} ({path.lstat().st_size:,} bytes)'
        sources, how = next(((sources, how) for pattern, sources, how in ISO_FILES if re.fullmatch(pattern, name)),
                            (None, None))
        if sources is None or path.is_symlink():
            report.problem('boot', size)
        elif how == 'text':
            with open(path, 'rb') as file:
                if file.read(16).startswith((*PROGRAM, b'MZ')):
                    report.problem('boot', f'{size}: a program under the name of a text or picture')
        elif absent := [source for source in sources if source not in names]:
            report.problem('log', f'{shown(name)} comes from {" and ".join(absent)}, but no such package was unpacked')
        elif how == 'made':
            not_compared[name] = 'made during the build'
        elif not any(md5_of(path.read_bytes(), how == 'patched') in contents[source] for source in sources):
            # Without all of them, "not found" says nothing.
            if missing := sorted(set().union(*(lacking[source] for source in sources))):
                not_compared[name] = f'no .deb of {", ".join(missing)} at hand'
            else:
                report.problem('boot', f"{size}: not a file of {' or '.join(sources)}'s packages")
    # The EFI partition holds copies of the two signed loaders, in one piece each.
    image = tree / 'boot/grub/efi.img'
    for loader in ('EFI/boot/bootx64.efi', 'EFI/boot/grubx64.efi'):
        if image.is_file() and (tree / loader).is_file() and (tree / loader).read_bytes() not in image.read_bytes():
            report.problem('boot', f'boot/grub/efi.img has another {loader} than the ISO')
    return not_compared


def check_pool(packages, signed, report):
    """The .debs in pool/ (or live-build's cache) that are the files Debian signed."""
    good = []
    for package in packages:
        fields = signed.get((package.name, package.version))
        if fields and fields.get('SHA256') == sha256(package.file):
            good.append(package)
        elif report:
            report.problem('pool', f'{package.name} {package.version} ({package.file.name}): '
                           + ('another file than the one Debian signed' if fields else 'not in any package list'))
    return good


def check_kernel(tree, files, owner, report):
    """The kernel and initrd the ISO starts are the system's. Returns {file: sha256}."""
    hashes = {}
    for kind in ('vmlinuz', 'initrd'):
        in_system = {path: file.sha256 for path, file in files.items()
                     if path.startswith(f'/boot/{kind}') and file.kind == 'R'}
        found = sorted(path for path in (tree / 'live').glob(f'{kind}*') if path.is_file())
        if not found:
            report.problem('kernel', f'the ISO has no live/{kind}')
        for path in found:
            name = path.name
            hashes[f'live/{name}'] = digest = sha256(path)
            # live-build names the newest one plain "vmlinuz" as well.
            plain = name in ('vmlinuz', 'initrd.img')
            twins = [place for place, value in in_system.items() if value == digest and
                     (plain or place == f'/boot/{name}')]
            if not twins:
                report.problem('kernel', f"live/{name} is not the system's own ({', '.join(sorted(in_system)) or 'it has none'})")
            elif kind == 'vmlinuz' and not any(place in owner for place in twins):
                report.problem('kernel', f'live/{name}: no installed package owns {", ".join(twins)}')
    return hashes


def check_commit(files, commit, report):
    """The image was made from the commit. Returns image.json."""
    try:
        image = json.loads(files['/usr/share/vesper/image.json'].data)
        made_from, build_id = image['commit'], image['build_id']
    except (KeyError, ValueError, TypeError):
        report.problem('commit', 'the image has no usable /usr/share/vesper/image.json (tools/build-id.sh writes it)')
        return {}
    if made_from != commit:
        report.problem('commit', f'the image was built from {made_from}, not from {commit}')
    if not build_id.endswith('-g' + str(made_from)[:12]):
        report.problem('commit', f'the image\'s build ID is {build_id}: ' + (
            'its checkout had changes that are in no commit' if build_id.endswith('-dirty') else
            "it doesn't name the commit"))
    system = files.get('/usr/lib/os-release')
    if f'BUILD_ID="{build_id}"' not in text_of(system.data if system and system.data else b'').splitlines():
        report.problem('commit', f'os-release has no BUILD_ID="{build_id}"')
    return image


# ---- Vesper's own source ----

class Build:
    """One of Vesper's packages as dpkg-buildpackage left it: a .changes file naming the .debs and the
    .dsc, which names the source archives. Lists what is wrong with it in self.wrong."""

    def __init__(self, path):
        self.path, self.wrong, self.debs = path, [], {}
        fields = self.read(path)
        self.source = (fields.get('Source', ''), fields.get('Version', ''))
        self.hashes = self.check(fields)
        self.files = {}
        descriptions = [name for name in self.hashes if name.endswith('.dsc')]
        if len(descriptions) != 1:
            self.wrong.append(f'{path.name} names no source package (.dsc)')
        for name in descriptions:
            described = self.read(path.parent / name)
            if (described.get('Source'), described.get('Version')) != self.source:
                self.wrong.append(f'{name} is for {described.get("Source")} {described.get("Version")}')
            self.files = {name: self.hashes[name], **self.check(described)}
            if len(self.files) < 2:
                self.wrong.append(f'{name} names no source archive')
        for name in self.hashes:
            if name.endswith('.deb') and (path.parent / name).is_file():
                package = read_deb(path.parent / name, 'own')
                self.debs[package.name] = package

    @staticmethod
    def read(path):
        return next(stanzas(path.read_text(errors='surrogateescape')), {}) if path.is_file() else {}

    def check(self, fields):
        rows = [row.split() for row in fields.get('Checksums-Sha256', '').splitlines() if row.strip()]
        for digest, _, name in rows:
            file = self.path.parent / name
            if '/' in name or not file.is_file():
                self.wrong.append(f'{name} is missing')
            elif sha256(file) != digest:
                self.wrong.append(f"{name} isn't the file its checksum is for")
        return {name: {'name': name, 'size': int(size), 'sha256': digest} for digest, size, name in rows}


def own_packages(repo):
    """The names of the packages this repository makes: every src/*/debian."""
    return {name for control in repo.glob('src/*/debian/control')
            for name in re.findall(r'^Package:\s*(\S+)', control.read_text(), re.MULTILINE)}


def check_own(folder, names, packages, files, owned, known, report):
    """Vesper's packages in the ISO are the ones built with their source packages in the folder:
    same version, same bytes. Returns the source packages' manifest entries."""
    builds = [Build(path) for path in sorted(folder.glob('*.changes'))]
    entries = {}
    for package in (package for package in packages if package.name in names):
        what = f'{package.name} {package.version}'
        made = [build for build in builds if package.name in build.debs]
        build = next((build for build in made if build.debs[package.name].version == package.version), None)
        if not build:
            there = ', '.join(sorted({build.debs[package.name].version for build in made})) or 'none'
            report.problem('own', f'{what}: not built with a source package in {folder.name}/ (versions there: {there})')
            continue
        for wrong in build.wrong:
            report.problem('own', f'{what}: {wrong}')
        deb = build.debs[package.name]
        if package.source != build.source:
            report.problem('own', f'{what} says its source is {" ".join(package.source)}, not {" ".join(build.source)}')
        entry = entries.setdefault(build.source, {'name': build.source[0], 'version': build.source[1], 'needed_by': [],
                                                  'files': list(build.files.values())})
        entry['needed_by'] = sorted({*entry['needed_by'], package.name})
        if package.file:
            if sha256(package.file) != build.hashes[deb.file.name]['sha256']:
                report.problem('own', f'{what}: {package.file.name} is another file than in {folder.name}/')
            continue
        differ = []
        for path, member, data in deb_part(deb.file, 'data'):
            place = owned.place(path, package)
            file = files.get(place)
            if member.issym():
                same = file and file.kind == 'S' and file.target == member.linkname
            elif member.isreg():
                md5 = md5_of(data())
                # A file overwritten after installation is reported with the other packages'.
                recorded = {one for owner, one in owned.sums.get(place, []) if owner is package}
                same = recorded == {md5} or not recorded and file and file.md5 == md5 or \
                    file and not file.program and known.reason('changed', place)
            else:
                continue
            if not same:
                differ.append(shown(path))
        if differ:
            report.problem('own', f'{what}: installed from another .deb than {deb.file.name}; {len(differ)} files '
                           f'differ, for example {differ[0]}')
    return [entries[source] for source in sorted(entries)]



def crates(repo, report):
    found = []
    for crate in tomllib.loads((repo / 'src/vesper-search/Cargo.lock').read_text())['package']:
        name, version = crate['name'], crate['version']
        if 'source' not in crate:
            if name != 'vesper-search':
                report.problem('pins', f'{name} {version} is a crate from a local folder')
        elif crate['source'] != 'registry+https://github.com/rust-lang/crates.io-index' or 'checksum' not in crate:
            report.problem('pins', f'{name} {version} comes from {crate["source"]}, or has no checksum')
        else:
            file = f'{name}-{version}.crate'
            found.append({'name': name, 'version': version, 'file': file, 'sha256': crate['checksum'],
                          'url': f'https://static.crates.io/crates/{name}/{file}'})
    return found


def fluent(repo, report):
    script = (repo / 'tools/fetch-fluent.sh').read_text()
    pins = dict(re.findall(r'^(COMMIT|SHA256|URL)=(\S+)$', script, re.MULTILINE))
    if not re.fullmatch(r'[0-9a-f]{40}', pins.get('COMMIT', '')) or \
            not re.fullmatch(r'[0-9a-f]{64}', pins.get('SHA256', '')) or '$COMMIT' not in pins.get('URL', ''):
        report.problem('pins', 'tools/fetch-fluent.sh: no COMMIT, SHA256 and URL lines as expected')
        return {}
    entry = {'commit': pins['COMMIT'], 'sha256': pins['SHA256'],
             'url': pins['URL'].replace('$COMMIT', pins['COMMIT'])}
    # The copy make iso fetched, if this is where the ISO was built.
    archive = repo / 'config/includes.chroot/usr/src/vesper/fluent-icon-theme.tar.gz'
    if archive.is_file():
        if sha256(archive) != entry['sha256']:
            report.problem('pins', f"{archive.relative_to(repo)} isn't the pinned archive")
        entry['size'] = archive.stat().st_size
    return entry


# ---- list ----

def source_entry(name, version, found, needed_by):
    fields, suite, origin = found
    rows = [row.split() for row in fields.get('Checksums-Sha256', '').splitlines() if row.strip()]
    return {'name': name, 'version': version, 'suite': suite, 'list': origin,
            'directory': fields.get('Directory', ''), 'needed_by': sorted(needed_by),
            'files': [{'name': file, 'size': int(size), 'sha256': digest} for digest, size, file in rows]}


def match_sources(packages, own, lists, debian, known, report):
    """The source packages all these packages came from, as manifest entries."""
    needed = collections.defaultdict(set)
    for package in packages:
        for relation in package.unreadable:
            report.problem('source', f'{package.name} {package.version}: cannot read "{shown(relation)}"')
        for source in package.built_using if package.name in own else package.sources():
            needed[source].add(package.name)
    keys = set(needed)
    found = lists.find('source/Sources', keys)
    if debian and (missing := {key for key in keys - set(found) if not known.reason('no-source', key[0])}):
        debian.look_for_sources(missing)
        found = lists.find('source/Sources', keys)
        report.note("sources released during the build, found on Debian's servers instead",
                    sorted(f'{name} {version}: {found[name, version][2]}' for name, version in missing
                           if (name, version) in found))
    entries, excused = [], []
    for (name, version), users in sorted(needed.items()):
        entry = source_entry(name, version, found[name, version], users) if (name, version) in found else None
        if entry and entry['files'] and any(file['name'].endswith('.dsc') for file in entry['files']):
            entries.append(entry)
        elif not entry and (reason := known.reason('no-source', name)):
            excused.append({'name': name, 'version': version, 'needed_by': sorted(users), 'reason': reason})
        else:
            some = sorted(users)
            report.problem('source', f'{name} {version}, needed by {", ".join(some[:5])}'
                           + (f' and {len(some) - 5} more' if len(some) > 5 else '')
                           + (': listed without its files' if entry else maybe(debian)))
    return entries, excused


def maybe(debian):
    trouble = debian.trouble() if debian else ''
    return f' (perhaps released during the build, but {trouble}: run this again)' if trouble else ''


def boot_keys(log, report):
    """(name, version) of the packages behind the ISO's boot files, from the build log."""
    if not log.is_file():
        report.problem('log', f'no build log at {log}')
        return set()
    keys = boot_packages(log.read_text(errors='replace'))
    if not keys:
        report.problem('log', f'{log} names no package unpacked for the boot files')
    return keys


def signed_packages(keys, arch, lists, debian):
    """{(name, version): control fields, the .deb's checksum included} from Debian's signed lists."""
    kind = f'binary-{arch}/Packages'
    found = lists.find(kind, keys)
    if debian and (missing := keys - set(found)):
        debian.look_for_packages(missing)
        found = lists.find(kind, keys)
    return {key: fields for key, (fields, _, _) in found.items()}


def architecture(packages):
    return next((package.arch for package in packages if package.name == 'dpkg'), 'amd64')


def current_commit():
    try:
        return run('git', '-C', str(ROOT), 'rev-parse', '--verify', 'HEAD').decode().strip()
    except Failure as error:
        raise Failure(f'which commit should the ISO be from? Give it with --commit ({error})') from None


def list_sources(args):
    started = time.monotonic()
    report, repo, output = Report(), Path(args.repo), Path(args.output)
    unowned = output.with_name('unowned.txt')
    # An older ISO's results must not pass for this one's if we stop early.
    output.unlink(missing_ok=True)
    unowned.unlink(missing_ok=True)
    iso = Path(args.iso)
    if not iso.is_file():
        raise Failure(f'no such ISO: {iso}')
    commit = args.commit or current_commit()
    known = Known(Path(args.known or repo / 'tools/source-bundle.known'))
    work = Path(tempfile.mkdtemp(prefix='source-bundle.'))
    try:
        run('xorriso', '-osirrox', 'on', '-indev', str(iso.resolve()), '-extract', '/', str(work / 'iso'))
        # Folders come out as they were on the ISO, read-only.
        for folder, _, _ in os.walk(work):
            os.chmod(folder, 0o700)
        tree = work / 'iso'
        if not (tree / 'live/filesystem.squashfs').is_file():
            raise Failure(f'{iso.name} has no live/filesystem.squashfs: is it a Vesper ISO?')
        files = read_system(tree / 'live/filesystem.squashfs')

        packages = installed(files)
        args.arch = architecture(packages)
        count, own = len(packages), own_packages(repo)
        owned = Owned(files, packages)
        pool = [read_deb(path, 'pool') for path in sorted(tree.glob('pool/**/*.deb'))]
        packages += pool
        lists = Lists(args.keyring)
        usable = lists_in_image(files, args.arch, lists, report)
        debian = None if args.offline or not usable else Debian(
            lists, args.arch, args.mirror, args.snapshot, args.network_seconds, args.answer_seconds)
        entries, excused, boot, not_compared = [], [], [], {}
        # Without the lists every package would be reported as missing its source.
        if usable:
            keys = boot_keys(Path(args.log), report)
            theirs = [package for package in pool if package.name not in own]
            signed = signed_packages(keys | {(one.name, one.version) for one in theirs}, args.arch, lists, debian)
            for name, version in sorted(keys - set(signed)):
                report.problem('source', f'{name} {version}, unpacked for the boot files: not in any package list'
                               + maybe(debian))
            boot = [Package(signed[key], 'boot') for key in sorted(keys & set(signed))]
            debs = check_pool(theirs, signed, report)
            # Those only live-build's cache has. It keeps packages of earlier builds too.
            cached = [read_deb(path, 'cache') for path in sorted(Path(args.cache).glob('*.deb'))
                      if path.name.split('_')[0] in {name for name, _ in keys}]
            debs += check_pool([one for one in cached if (one.name, one.version) in keys], signed, None)
            packages += boot
            entries, excused = match_sources(packages, own, lists, debian, known, report)
            report.note("Debian's servers, asked for what the image's lists don't have",
                        debian.notes if debian else [])
            contents, lacking = boot_contents(boot, debs, files, owned)
            if not keys:  # no log, so nobody knows which packages to compare with
                lacking.update({source: {'the packages in the build log'} for source in BOOT_SOURCES})
            not_compared = check_iso(tree, {source[0] for package in packages for source in package.sources()},
                                     contents, lacking, report)
            reasons = collections.defaultdict(list)
            for name, reason in not_compared.items():
                reasons[reason].append(name)
            report.note('boot files not compared with the packages they come from',
                        [f'{reason}: {", ".join(names[:6])}' + (f' and {len(names) - 6} more' if len(names) > 6 else '')
                         for reason, names in reasons.items()])
        own_sources = check_own(Path(args.own), own, packages, files, owned, known, report)
        image = check_commit(files, commit, report)
        lines = check_files(files, owned, known, repo, report)
        kernel = check_kernel(tree, files, owned.owner, report)
    finally:
        shutil.rmtree(work, ignore_errors=True)

    own_crates, icons = crates(repo, report), fluent(repo, report)
    report.note('lines in tools/source-bundle.known this ISO has no use for (remove them?)', known.unused())
    report.note('source not listed on purpose (tools/source-bundle.known)',
                [f'{one["name"]} {one["version"]}, needed by {", ".join(one["needed_by"])}: {one["reason"]}'
                 for one in excused])
    absent = own - {package.name for package in packages}
    report.note("Vesper's own packages this ISO doesn't have", sorted(absent))
    size = sum(file['size'] for file in {file['name'] + file['sha256']: file
                                         for entry in entries + own_sources for file in entry['files']}.values())
    manifest = {
        'format': 1,
        'problems': report.count(),
        'iso': {'name': iso.name, 'size': iso.stat().st_size, 'sha256': sha256(iso), 'kernel': kernel,
                'not_compared': not_compared},
        'vesper': image,
        'packages': [{'name': package.name, 'version': package.version, 'architecture': package.arch,
                      'place': package.place, 'source': dict(zip(('name', 'version'), package.source)),
                      'built_using': [dict(zip(('name', 'version'), source)) for source in package.built_using]}
                     for package in sorted(packages, key=lambda one: (one.place, one.name, one.arch, one.version))],
        'sources': entries,
        'own_sources': own_sources,
        'without_source': excused,
        'crates': own_crates,
        'fluent': icons,
    }
    output.parent.mkdir(parents=True, exist_ok=True)
    unowned.write_text(''.join(line + '\n' for line in lines))
    output.write_text(json.dumps(manifest, indent=1) + '\n')

    print(f'source-bundle: {iso.name}, {image.get("build_id", "no build ID")}')
    print(f'  {count:,} installed packages, {len(pool)} in pool/, {len(boot)} for the boot files')
    print(f'  from {len(entries):,} source packages and {len(own_sources)} of our own, {size / 1e9:.2f} GB')
    print(f'  written to {output} in {time.monotonic() - started:.0f} s')
    report.print()
    if report.count():
        print(f'\nsource-bundle: {report.count():,} problems. An ISO like this must not be given to anyone.')
        return 1
    but = ', '.join(f'{one["name"]} {one["version"]}' for one in excused)
    print('\nsource-bundle: every program in the ISO has its source' + (
        f', except what tools/source-bundle.known excuses: {but}' if but else ''))
    return 0


def main():
    parser = argparse.ArgumentParser(description='Which source belongs to an ISO (docs/plans/sources.md).')
    command = parser.add_subparsers(dest='command', required=True).add_parser(
        'list', help='find the source of everything in a finished ISO')
    command.add_argument('iso')
    command.add_argument('--log', default=str(ROOT / 'build.log'), help='the log of the build that made the ISO')
    command.add_argument('--commit', help='the commit the ISO must be from (default: the checkout\'s)')
    command.add_argument('--output', default=str(ROOT / 'dist/MANIFEST.json'))
    command.add_argument('--own', default=str(ROOT / 'dist'), help="the folder make deb built Vesper's packages in")
    command.add_argument('--cache', default=str(ROOT / 'cache/packages.binary'),
                         help="live-build's downloaded packages, to compare the boot files with")
    command.add_argument('--offline', action='store_true', help="don't ask Debian's servers for missing versions")
    # For tests.
    command.add_argument('--repo', default=str(ROOT), help=argparse.SUPPRESS)
    command.add_argument('--known', help=argparse.SUPPRESS)
    command.add_argument('--keyring', default=KEYRING, help=argparse.SUPPRESS)
    command.add_argument('--mirror', default='https://deb.debian.org', help=argparse.SUPPRESS)
    command.add_argument('--snapshot', default='https://snapshot.debian.org', help=argparse.SUPPRESS)
    command.add_argument('--network-seconds', type=float, default=NETWORK_SECONDS, help=argparse.SUPPRESS)
    command.add_argument('--answer-seconds', type=float, default=ANSWER_SECONDS, help=argparse.SUPPRESS)
    try:
        return list_sources(parser.parse_args())
    except Failure as error:
        print(f'source-bundle: {error}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
