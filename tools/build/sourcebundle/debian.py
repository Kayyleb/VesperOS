# debian.py
"""Debian packages, Debian's signed lists of them, and the servers that have both."""
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
import gzip
import hashlib
import http.client
import io
import json
import lzma
import os
import re
import subprocess
import tarfile
import tempfile
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path
import time
import urllib.error
import urllib.parse
import urllib.request

from .common import START, Failure, code_kind, digest, text_of

SUITES = ('trixie', 'trixie-updates', 'trixie-security', 'trixie-backports')
COMPONENTS = ('main', 'contrib', 'non-free-firmware')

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
        self.file = self.contents = None  # its .deb and what is in it, once we have that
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


def deb_part(data, name, part):
    """A .deb's control or data files as (path, tar entry, function giving the contents). A .deb is
    an ar archive with a control.tar.* and a data.tar.* in it."""
    if not data.startswith(b'!<arch>\n'):
        raise Failure(f'{name} is not a Debian package')
    at = 8
    while header := data[at:at + 60]:
        try:
            member, size = header[:16].decode().strip().rstrip('/'), int(header[48:58])
            if member.startswith(part + '.tar'):
                with tarfile.open(fileobj=io.BytesIO(data[at + 60:at + 60 + size])) as tar:
                    for entry in tar:
                        yield os.path.normpath(os.path.join('/', entry.name)), entry, \
                            lambda entry=entry, tar=tar: tar.extractfile(entry).read()
                return
        except (tarfile.TarError, lzma.LZMAError, ValueError, EOFError) as error:
            raise Failure(f'{name}: cannot read it: {error}') from None
        at += 60 + size + size % 2
    raise Failure(f'{name} has no {part}.tar')


class Contents:
    """What is in a .deb: its own checksum; control, {member: checksum}; settings, the paths dpkg
    treats as configuration; files, {path: (kind, checksum or link target, what code_kind says)}."""

    def __init__(self, path):
        data = path.read_bytes()
        self.digest, self.control, self.settings, self.files = digest(data), {}, set(), {}
        self.diverts = ''  # its installation scripts that move other packages' files
        for name, entry, contents in deb_part(data, path.name, 'control'):
            if entry.isreg():
                member = contents()
                self.control[name[1:]] = digest(member)
                if name == '/control':
                    self.fields = next(stanzas(text_of(member)), {})
                elif name == '/conffiles':
                    self.settings = {line.split()[-1] for line in text_of(member).splitlines() if line.strip()}
                elif b'dpkg-divert' in member:
                    self.diverts += text_of(member)
        for name, entry, contents in deb_part(data, path.name, 'data'):
            if entry.isreg():
                member = contents()
                self.files[name] = ('R', digest(member), code_kind(name, member[:START]))
            elif entry.islnk():  # a second name of a file before it
                first = os.path.normpath(os.path.join('/', entry.linkname))
                if first not in self.files:
                    raise Failure(f'{path.name}: {name} is another name of {first}, which is not there')
                self.files[name] = self.files[first]
            elif entry.issym():
                self.files[name] = ('S', entry.linkname, '')
            else:
                self.files[name] = ('D' if entry.isdir() else '?', '', '')


def read_or_none(path):
    try:
        return Contents(path)
    except Failure:
        return None


def read_all(paths):
    """[Contents] of many .debs, None for a damaged one; on every processor, as they are 6 GB
    unpacked."""
    if len(paths) < 40:
        return [read_or_none(path) for path in paths]
    with ProcessPoolExecutor() as pool:
        return list(pool.map(read_or_none, paths, chunksize=4))


def read_deb(path, place):
    """The Package in a .deb file."""
    contents = Contents(path)
    package = Package(getattr(contents, 'fields', {}), place)
    package.file, package.contents = path, contents
    return package


# ---- Debian's lists ----

class Lists:
    """Debian's signed lists: Sources (source packages and their files) and Packages."""

    def __init__(self, keyring):
        self.keyring, self.texts = keyring, {}
        self.proven = set()  # paths of the lists in the image that Debian signed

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
        if digest(data) != wanted:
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
        lists.proven.add(folder + prefix + 'InRelease')
        # The others too, translations and the app store's: apt keeps them packed or not.
        names = {prefix + name.replace('/', '_'): checksum for name, (checksum, _) in signed.items()}
        for name, data in here.items():
            if '_dep11_icons-' in name:
                continue  # signed, but they must not be here (config/rootfs/excludes)
            if name in names and digest(data) == names[name]:
                lists.proven.add(folder + name)
            elif name in names and not name.endswith(('_Sources', '_Packages')):
                report.problem('indexes', f"{suite}: {name} isn't the file Debian signed")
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
                    lists.proven |= {folder + prefix + name.replace('/', '_') + suffix for suffix in ('', '.gz', '.xz')}
                except ValueError as error:
                    report.problem('indexes', str(error))
                except (lzma.LZMAError, EOFError, OSError) as error:
                    report.problem('indexes', f'{suite} {name} is damaged: {error}')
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
            except (ValueError, lzma.LZMAError, EOFError) as error:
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

    BINARY = 'binary/{}/{}/binfiles?fileinfo=1'

    def look_for_packages(self, missing):
        self.look(f'binary-{self.arch}/Packages', self.BINARY,
                  (f'_{self.arch}.deb', '_all.deb'), missing)

    def fetch(self, signed, target):
        """Download the .deb that signed (fields, suite, list) describes to target, if it can be had."""
        fields, suite, origin = signed
        name, version = fields['Package'], fields['Version']
        file = urllib.parse.quote(fields.get('Filename', ''), safe='/+~')
        archive = 'debian-security' if suite == 'trixie-security' else 'debian'
        places = [f'{self.mirror}/{archive}' if origin == 'image' else origin]
        for place in places:
            if (data := self.get(f'{place}/{file}')) and digest(data) == fields.get('SHA256'):
                target.write_bytes(data)
                return True
            if place == places[0]:  # replaced by now: snapshot still has it
                places += [f'{self.snapshot}/archive/{archive}/{moment}' for archive, moment in self.seen(
                    self.BINARY, (f'_{self.arch}.deb', '_all.deb'), {(name, version)})]
        return False


class Debs:
    """The .deb of each Debian package, proven by the checksum in Debian's signed lists."""

    def __init__(self, folders, work, debian):
        self.here = {path.name: path for folder in folders for path in sorted(folder.rglob('*.deb'))}
        self.work, self.debian = work, debian
        work.mkdir()

    def attach(self, packages, signed):
        """Set file and contents of the packages; returns those whose .deb can't be had."""
        wanted = {}
        for package in packages:
            fields = signed[package.name, package.version][0]
            # apt writes the epoch's colon as %3a; in Debian's pool the epoch is left out.
            names = (f'{package.name}_{package.version.replace(":", "%3a")}_{package.arch}.deb',
                     os.path.basename(fields.get('Filename', '')))
            wanted.setdefault((package.name, package.version), []).append(package)
            wanted[package.name, package.version][0].file = next(
                (self.here[name] for name in names if name in self.here), None)
        found = {key: group[0].file for key, group in wanted.items() if group[0].file}
        good = {key: contents for key, contents in zip(found, read_all(list(found.values())))
                if contents and contents.digest == signed[key][0].get('SHA256')}
        missing = []
        for key, group in wanted.items():
            path = found.get(key)
            if key not in good:
                path = self.work / f'{len(list(self.work.iterdir()))}.deb'
                if not self.debian or not self.debian.fetch(signed[key], path):
                    missing.append(group[0])
                    continue
                good[key] = Contents(path)
            for package in group:
                package.file, package.contents = path, good[key]
        return missing
