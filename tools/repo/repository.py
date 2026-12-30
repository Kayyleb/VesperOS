#!/usr/bin/env python3
"""repository.py: Vesper's update repository, which installed systems get Vesper's packages from.

    repository.py start PUBLISHED REPO      begin with what is published now (--first: nothing is;
                                            --expired: nobody renewed it in time)
    repository.py reuse REPO FOLDER PUBLISHED
                                            put published files in place of a build's own, where
                                            only the bytes differ and not the source
    repository.py add REPO SUITE FOLDER     take in the packages and sources of a build
                                            (only trixie-testing takes any)
    repository.py promote REPO FROM TO      TO gets what FROM has (trixie-testing -> trixie)
    repository.py release REPO [--days N]   write what gets signed, valid for N days (21)
    repository.py check REPO                would the commands above have made it?
    repository.py sign REPO KEY             check, then sign; the only step that needs the key
                                            (--new SUITE: never published before; --expired)
    repository.py publish REPO PUBLISHED    copy it there so that a cut-off copy harms nobody

start, reuse, check, sign and publish take --keyring FILE: the public key that installed systems
trust. PUBLISHED is a folder with what is public now. REPO is a working folder:

    from/SUITE/   the signed lists that were published when this began
    dists/SUITE/  the new ones, which apt reads
    pool/         the files that are new. Those published earlier are only listed.

What it stands for (docs/plans/updates.md, "The Vesper repository"):
- Only packages named vesper-*, which don't claim to be or to replace others. A signature says who
  made a repository, not what may be in it: a libfoo with a higher version here would replace
  Debian's on every computer.
- Each package together with its source.
- A version that was published never changes. A list of every file that ever was published goes with
  the others, signed (main/published). A package that nobody touched can still come out of a later
  build with other bytes (a newer compiler); reuse then takes the published one, before the image
  is built, so that both have the same.
- The build never sees the key, and the storage isn't trusted. Whatever is listed is either here as a
  file, and what the list says is read from that file again, or it stands in from/ in the same
  words, under a valid signature of ours. sign checks this itself, whoever made REPO.
- The signed list, InRelease, goes last, and the older lists it replaces stay beside the new ones
  under their checksums (by-hash). So at any moment a computer finds everything the list it has
  names. After a cut-off upload, publish again, or start again: only what InRelease names counts.

- What a build delivers under our names, with a new version, does get signed: its scripts run as
  root on every computer. This can only see to it that nothing else changes.

What it can't notice: the storage puts back a state that we signed and that is still valid, or
hides a whole suite. start and sign say which suites they build on, and of what date.
Two of these at the same time on one PUBLISHED aren't safe: run one after the other.
Needs only Python, gpgv, and gpg for sign. Exit codes: 1 refused or damaged, 2 wrong use.

Author: Kayyleb
Created: 2026-12-28
License: GPL-3.0-or-later
"""
import argparse
import gzip
import hashlib
import io
import lzma
import os
import re
import shutil
import subprocess
import sys
import tarfile
import zlib
from datetime import datetime, timedelta, timezone
from itertools import zip_longest
from pathlib import Path, PurePosixPath

# Each suite, and where its packages come from: a build, or the suite that had them first.
SUITES = {'trixie-testing': None, 'trixie': 'trixie-testing'}
COMPONENT = 'main'
ARCHITECTURES = ('amd64',)
NAME = re.compile(r'vesper-[a-z0-9][a-z0-9+.-]*')
VERSION = re.compile(r'[0-9][A-Za-z0-9.+~-]*')
DATE = '%a, %d %b %Y %H:%M:%S UTC'
FILE = re.compile(r'[A-Za-z0-9][A-Za-z0-9.+~_-]*')
INDEXES = {'Packages': [f'{COMPONENT}/binary-{a}/Packages' for a in ARCHITECTURES], 'Sources': [f'{COMPONENT}/source/Sources']}
MEMORY = f'{COMPONENT}/published'  # "CHECKSUM PATH" of every file in pool/ that ever was published
LISTS = sorted([f'{index}{end}' for kind in INDEXES.values() for index in kind for end in ('', '.gz')] + [MEMORY])
# Built with the others, but only for the image: the installer.
NOT_PUBLISHED = {'calamares'}
# With these a package takes another's place. Each name that isn't ours is here for a reason.
CLAIMS = ('Provides', 'Replaces', 'Conflicts', 'Breaks')
# What this tool says of a file. A package that says it itself could mislead apt.
OURS = re.compile(r'filename|directory|size|md5sum|sha.*|checksums-.*|files', re.IGNORECASE)
# What Debian packages have beside the control file.
CONTROL = {'control', 'md5sums', 'conffiles', 'preinst', 'postinst', 'prerm', 'postrm', 'triggers', 'shlibs', 'symbols',
           'templates', 'config'}
CLAIMED = {
    ('vesper-defaults', 'Replaces'): {'desktop-base'},  # /etc/xdg/kcm-about-distrorc is in both
}


class Refused(Exception):
    """What must not be published, in words for the person who tried."""


# ---- Debian's formats ----

def stanzas(text):
    """The entries of a control file or list, each as {field: value} in its order."""
    if re.search(r'[\x00-\x08\x0b-\x1f\x7f]', text):
        raise Refused('a control file with characters that do not belong there')
    found = []
    for block in re.split(r'\n[ \t]*\n', text.strip('\n')):
        fields, name = {}, None
        for line in block.split('\n'):
            if not line.strip():
                continue
            if line[0] in ' \t':
                if name is None:
                    raise Refused(f'not a control file: {line[:60]!r}')
                fields[name] += '\n' + line
                continue
            name, colon, value = line.partition(':')
            # apt and dpkg take "package" for "Package", and of two the last. So only one spelling.
            usual = name == ('SHA256' if name.lower() == 'sha256' else '-'.join(part.capitalize() for part in name.split('-')))
            if not colon or not re.fullmatch(r'[A-Za-z][A-Za-z0-9-]*', name) or not usual or name in fields:
                raise Refused(f'not a control file: {line[:60]!r}')
            fields[name] = value.strip()
        if fields:
            found.append(fields)
    return found


def text_of(entries):
    return '\n'.join(''.join(f'{name}:{"" if value.startswith(chr(10)) else " "}{value}\n'
                             for name, value in entry.items()) for entry in entries)


def version_key(version):
    """The parts of a version for higher() (Debian Policy 5.6.12), as in deb-version.sh."""
    def pairs(part):
        return [([-1 if c == '~' else ord(c) + 256 * (not c.isalpha()) for c in text] + [0], int(number or 0))
                for text, number in re.findall(r'(\D*)(\d*)', part)]
    epoch, _, rest = version.rpartition(':')
    upstream, dash, revision = rest.rpartition('-')
    return pairs(epoch), pairs(upstream if dash else rest), pairs(revision if dash else '')


def higher(new, old):
    for a_part, b_part in zip(version_key(new), version_key(old)):
        for a, b in zip_longest(a_part, b_part, fillvalue=([0], 0)):
            if a != b:
                return a > b
    return False


def digest(path, kind='sha256'):
    with open(path, 'rb') as file:
        return hashlib.file_digest(file, kind).hexdigest()


def control_of(deb):
    """The control file inside a .deb: an ar archive of debian-binary, control.tar.* and data.tar.*,
    and nothing else that this and dpkg could read in two ways."""
    data = deb.read_bytes()
    if data[:8] != b'!<arch>\n':
        raise Refused(f'{deb.name} is not a Debian package')
    members, at = [], 8
    while at < len(data):
        header = data[at:at + 60]
        size = header[48:58].decode('ascii', 'replace').strip()
        if len(header) != 60 or header[58:] != b'`\n' or not re.fullmatch(r'[0-9]+', size) or at + 60 + int(size) > len(data):
            raise Refused(f'{deb.name} is damaged')
        members.append((header[:16].decode('ascii', 'replace').strip().rstrip('/'), data[at + 60:at + 60 + int(size)]))
        at += 60 + int(size) + int(size) % 2
    if len(members) != 3 or members[0] != ('debian-binary', b'2.0\n') or not members[2][0].startswith('data.tar'):
        raise Refused(f'{deb.name} has other parts than a Debian package: {", ".join(name for name, _ in members)}')
    name, body = members[1]
    unpack = {'control.tar': bytes, 'control.tar.gz': gzip.decompress, 'control.tar.xz': lzma.decompress}
    if name not in unpack:
        raise Refused(f'{deb.name}: this tool cannot read {name}')
    body = unpack[name](body)
    with tarfile.open(fileobj=io.BytesIO(body)) as tar:
        files = {}
        for member in tar:
            part = member.name.removeprefix('./')
            if member.isdir() and part in ('', '.'):
                continue
            # A link, a folder or a name in another form could bring a second control file.
            if not member.isreg() or part not in CONTROL or part in files or member.pax_headers:
                raise Refused(f'{deb.name}: {member.name!r} does not belong beside its control file')
            files[part] = tar.extractfile(member).read()
        if 'control' not in files or body[tar.offset:].strip(b'\0'):
            raise Refused(f'{deb.name} has no control file, or something after it')
        entries = stanzas(files['control'].decode())
    if len(entries) != 1:
        raise Refused(f'{deb.name}: its control file has {len(entries)} entries')
    return entries[0]


def file_list(entry, field='Checksums-Sha256'):
    """{name: (sha256, size)} of a source's files."""
    files = {}
    for line in entry.get(field, '').split('\n'):
        if line.strip():
            checksum, size, name = line.split()
            if not FILE.fullmatch(name) or not re.fullmatch(r'[0-9a-f]{64}', checksum):
                raise Refused(f'a source lists a file that cannot be: {name!r}')
            if name in files:
                raise Refused(f'a source lists {name} twice')
            files[name] = (checksum, int(size))
    return files


# ---- lists ----

def parse(text, name):
    """A list's entries by (package, architecture), if it is written exactly as this tool does."""
    entries = {}
    for entry in stanzas(text):
        # Everywhere else, this tells a package from a source.
        if ('Filename' in entry) != name.endswith('Packages'):
            raise Refused(f'{name}: {entry["Package"]} does not belong in this list')
        if entry['Package'] in {package for package, _ in entries}:
            raise Refused(f'{name} has {entry["Package"]} twice')
        entries[entry['Package'], entry.get('Architecture') if 'Filename' in entry else None] = entry
    if render(entries) != text:
        raise Refused(f'{name} is not as this tool writes it')
    return entries


def render(entries):
    return text_of([entry for _, entry in sorted(entries.items(), key=lambda item: item[0][0])])


def remembered(text, name):
    memory = {}
    for line in text.split('\n')[:-1]:
        checksum, _, path = line.partition(' ')
        if not re.fullmatch(r'[0-9a-f]{64}', checksum) or not path.startswith(f'pool/{COMPONENT}/') or path in memory:
            raise Refused(f'{name} is damaged')
        memory[path] = checksum
    return memory


class State:
    """The lists of one suite: {'Packages': {...}, 'Sources': {...}} and the memory."""
    def __init__(self, files=None, suite=''):
        self.memory = remembered(files[MEMORY].decode(), f'{suite}: {MEMORY}') if files else {}
        self.lists = {kind: {} for kind in INDEXES}
        for kind, indexes in INDEXES.items():
            for index in indexes if files else ():
                self.lists[kind] |= parse(files[index].decode(), f'{suite}: {index}')

    def files(self):
        """What this looks like in dists/SUITE, but for Release."""
        found = {MEMORY: ''.join(f'{checksum} {path}\n' for path, checksum in sorted(self.memory.items())).encode()}
        for kind, indexes in INDEXES.items():
            for index in indexes:
                architecture = index.split('/')[1].removeprefix('binary-')
                text = render({key: entry for key, entry in self.lists[kind].items()
                               if kind == 'Sources' or entry['Architecture'] in ('all', architecture)}).encode()
                # The same bytes for the same list, whenever it is written.
                found |= {index: text, f'{index}.gz': gzip.compress(text, mtime=0)}
        return found

    def entries(self):
        return [entry for entries in self.lists.values() for entry in entries.values()]


def release_text(suite, files, date, days):
    return '\n'.join((
        'Origin: Vesper', 'Label: Vesper', f'Suite: {suite}', f'Codename: {suite}',
        f'Date: {date.strftime(DATE)}', f'Valid-Until: {(date + timedelta(days=days)).strftime(DATE)}',
        'Acquire-By-Hash: yes', f'Architectures: {" ".join(ARCHITECTURES)}', f'Components: {COMPONENT}',
        f'Description: Vesper packages ({suite})', 'SHA256:',
        *(f' {hashlib.sha256(files[name]).hexdigest()} {len(files[name])} {name}' for name in LISTS), ''))


def listed(release):
    """{name: checksum} of the lists that a Release text names."""
    fields = stanzas(release)
    lines = [line.split() for line in fields[0].get('SHA256', '').split('\n')] if fields else []
    return {line[2]: line[0] for line in lines if len(line) == 3}


def signed_text(path, keyring):
    """What an InRelease says, if the signature is right. Nothing outside the signed text counts."""
    done = subprocess.run(['gpgv', '--quiet', '--status-fd', '2', '--keyring', str(Path(keyring).resolve()), '--output', '-', str(path)],
                          stdin=subprocess.DEVNULL, capture_output=True)
    said = done.stderr.decode(errors='replace').strip()
    # gpgv also says yes to a key that has expired or was revoked. Only these words tell.
    kinds = re.findall(r'^\[GNUPG:\] ((?!KEY)\w*SIG)\b', said, re.MULTILINE)
    if done.returncode or sorted(kinds) != ['GOODSIG', 'NEWSIG', 'VALIDSIG']:
        raise Refused(f'{path} has no valid signature of ours: {said}')
    return done.stdout.decode()


def signed_suites(folder, keyring):
    """{suite: its signed text} of the suites in FOLDER. One without InRelease isn't published: an
    upload was cut off before it was done, and nothing in it counts."""
    folder = Path(folder)
    suites = sorted(path.name for path in folder.iterdir() if (path / 'InRelease').is_file()) if folder.is_dir() else []
    if set(suites) - set(SUITES):
        raise Refused(f'not a suite of ours: {", ".join(sorted(set(suites) - set(SUITES)))}')
    texts = {suite: signed_text(folder / suite / 'InRelease', keyring) for suite in suites}
    for suite, text in texts.items():
        if f'\nSuite: {suite}\n' not in text:
            raise Refused(f'{suite} has the signed list of another suite')
    return texts


# ---- the repository ----

class Repository:
    def __init__(self, folder):
        self.root = Path(folder)

    def suites(self):
        dists = self.root / 'dists'
        found = {path.name for path in dists.iterdir()} if dists.is_dir() else set()
        if found - set(SUITES):
            raise Refused(f'not a suite of ours: {", ".join(sorted(found - set(SUITES)))}')
        return sorted(found)

    def read(self, suite, part='dists'):
        folder = self.root / part / suite
        return State({name: (folder / name).read_bytes() for name in LISTS}, suite) if folder.is_dir() else State()

    def write(self, suite, state):
        """A list that changes is no longer the one that was to be signed."""
        dist = self.root / 'dists' / suite
        shutil.rmtree(dist, ignore_errors=True)
        for name, data in state.files().items():
            (dist / name).parent.mkdir(parents=True, exist_ok=True)
            (dist / name).write_bytes(data)

    def memory(self):
        """Every file that ever was published (from/ says which) or is in a list here:
        {path in the pool: checksum}."""
        memory = {}
        for part in ('from', 'dists'):
            folder = self.root / part
            for suite in sorted(path.name for path in folder.iterdir()) if folder.is_dir() else ():
                state = self.read(suite, part)
                for known in (state.memory if part == 'from' else {}, *map(contents, state.entries())):
                    for path, checksum in known.items():
                        if memory.setdefault(path, checksum) != checksum:
                            raise Refused(f'{path} has two contents')
        one_each = {}
        for path in memory:
            if path.endswith('.deb') and one_each.setdefault(build_of(path), path) != path:
                raise Refused(f'{path} has two contents: also {one_each[build_of(path)]}')
        return memory


def build_of(path):
    """NAME_VERSION of a package's file."""
    return PurePosixPath(path).name.rsplit('_', 1)[0]


def other_file(path, memory):
    """Another file with the same package in the same version: from another source, or for another
    architecture. (With a second architecture, only "all" and one of them exclude each other.)"""
    return next((one for one in memory if path.endswith('.deb') and one.endswith('.deb')
                 and one != path and build_of(one) == build_of(path)), None)


def pool_folder(source):
    return f'pool/{COMPONENT}/v/{source}'


def binary_entry(deb):
    control = control_of(deb)
    package, version, architecture = (control.get(field, '') for field in ('Package', 'Version', 'Architecture'))
    if not NAME.fullmatch(package):
        raise Refused(f'{package or deb.name} is not one of ours: only vesper-* may be published')
    if not VERSION.fullmatch(version) or architecture not in ('all', *ARCHITECTURES):
        raise Refused(f'{package}: version {version!r} for {architecture!r}')
    if deb.name != f'{package}_{version}_{architecture}.deb':
        raise Refused(f'{deb.name} holds {package} {version} for {architecture}')
    if any(OURS.fullmatch(name) for name in control):
        raise Refused(f'{package}: its control file says what only the list may say')
    for field in ('Essential', 'Protected', 'Important'):
        if control.get(field, 'no') != 'no':
            raise Refused(f'{package} says it is {field.lower()}')
    for field in CLAIMS:
        for name in re.findall(r'(?:^|[,|])\s*([^\s,|(:]+)', control.get(field, '')):
            if not NAME.fullmatch(name) and name not in CLAIMED.get((package, field), ()):
                raise Refused(f'{package} may not say "{field}: {name}" (CLAIMED in this tool)')
    source, _, source_version = control.get('Source', package).partition(' ')
    if not NAME.fullmatch(source):
        raise Refused(f'{package} comes from a source that is not ours: {source}')
    entry = {name: value for name, value in control.items() if name != 'Description'}
    entry |= {'Filename': f'{pool_folder(source)}/{deb.name}', 'Size': str(deb.stat().st_size), 'SHA256': digest(deb),
              'Description': control.get('Description', package)}
    return entry, (source, source_version.strip('() ') or version)


def source_entry(dsc):
    """The entry of a source package, whose files must all be beside its .dsc."""
    fields = stanzas(dsc.read_bytes().decode())
    if len(fields) != 1 or 'Source' not in fields[0]:
        raise Refused(f'{dsc.name} is not the description of a source package')
    control = fields[0]
    source, version = control['Source'], control.get('Version', '')
    if not NAME.fullmatch(source) or not VERSION.fullmatch(version) or dsc.name != f'{source}_{version}.dsc':
        raise Refused(f'{dsc.name} holds the source {source!r} {version!r}')
    if {'Package', 'Filename', 'Directory', 'Size', 'SHA256'} & set(control):
        raise Refused(f'{dsc.name} says what only the list may say')
    files = file_list(control)
    if not files:
        raise Refused(f'{dsc.name} names no files')
    for name, (checksum, size) in files.items():
        path = dsc.parent / name
        if not path.is_file() or path.is_symlink() or path.stat().st_size != size or digest(path) != checksum:
            raise Refused(f'{dsc.name}: {name} is missing or not the file it names')
    entry = {'Package': source}
    entry |= {name: value for name, value in control.items() if name not in ('Source', 'Files', 'Checksums-Sha1')}
    entry['Directory'] = pool_folder(source)
    entry['Checksums-Sha256'] = f'\n {digest(dsc)} {dsc.stat().st_size} {dsc.name}{control["Checksums-Sha256"]}'
    return entry


def contents(entry):
    """What must stay the same in a version that was published."""
    if 'SHA256' in entry:
        return {entry['Filename']: entry['SHA256']}
    return {f'{entry["Directory"]}/{name}': checksum for name, (checksum, _) in file_list(entry).items()}


def place(entries, new, suite):
    """Put an entry in a list, instead of an older version only. True if it wasn't there."""
    for old in entries.values():
        if old['Package'] == new['Package'] and old != new and not higher(new['Version'], old['Version']):
            raise Refused(f'{new["Package"]} {new["Version"]} is not newer than {old["Version"]}, which {suite} has')
    if new in entries.values():
        return False
    for key in [key for key in entries if key[0] == new['Package']]:
        del entries[key]  # also when a package changes from "amd64" to "all"
    entries[new['Package'], new.get('Architecture') if 'Filename' in new else None] = new
    return True


def origin_of(entry):
    """The source package of a list's entry: (name, version)."""
    source, _, version = entry.get('Source', entry['Package']).partition(' ')
    return source, version.strip('() ') or entry['Version']


def without_source(state):
    """The packages whose source isn't listed."""
    have = {(entry['Package'], entry['Version']) for entry in state.lists['Sources'].values()}
    return [key for key, entry in state.lists['Packages'].items() if origin_of(entry) not in have]


def may_go(entry, state):
    """May this package be missing now? Yes, if a new version of its source no longer makes it."""
    return any(source['Package'] == origin_of(entry)[0] and entry['Package'] not in re.split(r'[,\s]+', source['Binary'])
               for source in state.lists['Sources'].values())


def settle(state, news):
    """Takes out what the new version of a source no longer makes."""
    for key in without_source(state):
        gone = state.lists['Packages'][key]
        if not may_go(gone, state):
            raise Refused(f'{gone["Package"]} is missing: the new version of its source makes it, too')
        del state.lists['Packages'][key]
        news.append(f'no {gone["Package"]} any more')


def still_valid(texts, now):
    """Whoever has the storage can put an old state back, and this would sign it anew."""
    for suite, text in texts.items():
        until = stanzas(text)[0]['Valid-Until']
        if datetime.strptime(until, DATE) < now:
            raise Refused(f'{suite} was valid until {until}. Is that the last one? (--expired)')


def start(published, repository, keyring, first, expired, now):
    if repository.root.exists() and any(repository.root.iterdir()):
        raise Refused(f'{repository.root} is not empty')
    texts = signed_suites(Path(published) / 'dists', keyring)
    if first and texts:
        raise Refused(f'this is not the first: {", ".join(texts)} is published')
    if not first and not texts:
        raise Refused(f'nothing is published in {published} (--first, if that is right)')
    if not expired:
        still_valid(texts, now)
    found = {}
    for suite, text in texts.items():
        names, files = listed(text), {}
        if set(names) != set(LISTS):
            raise Refused(f'{suite}: the signed list names others than this tool writes')
        for name, checksum in names.items():
            files[name] = ((Path(published) / 'dists' / suite / name).parent / 'by-hash' / 'SHA256' / checksum).read_bytes()
            if hashlib.sha256(files[name]).hexdigest() != checksum:
                raise Refused(f'{suite}: {name} is not the one that was signed')
        found[suite] = files, State(files, suite)
    repository.root.mkdir(parents=True, exist_ok=True)
    for suite, (files, state) in found.items():
        old = repository.root / 'from' / suite
        for name, data in files.items():
            (old / name).parent.mkdir(parents=True, exist_ok=True)
            (old / name).write_bytes(data)
        shutil.copyfile(Path(published) / 'dists' / suite / 'InRelease', old / 'InRelease')
        repository.write(suite, state)
    begins = [f'{suite} of {stanzas(text)[0]["Date"]}' for suite, text in texts.items()]
    print(f'repository: begins with {", ".join(begins) or "nothing"}')


def reuse(repository, folder, published, keyring):
    trusted(repository, keyring)
    folder, count = Path(folder), 0
    known = repository.memory()
    entries = [entry for suite in repository.suites() for entry in repository.read(suite).entries()]
    sources = {(entry['Package'], entry['Version']): entry for entry in entries if 'Filename' not in entry}
    for dsc in sorted(folder.glob('vesper-*.dsc')):
        ours = source_entry(dsc)
        origin = ours['Package'], ours['Version']
        if origin not in sources:
            continue

        def archives(entry):
            return {name: checksum for name, (checksum, _) in file_list(entry).items() if not name.endswith('.dsc')}
        if archives(ours) != archives(sources[origin]):
            raise Refused(f'the source {origin[0]} {origin[1]} is published with other contents: give it a new version')
        built = [deb for deb in ours_in(folder) if binary_entry(deb)[1] == origin]
        for path in (dsc, *built):
            name = f'{pool_folder(origin[0])}/{path.name}'
            if name not in known:
                raise Refused(f'{path.name} is new in a version that is published: give it a new version')
            if digest(path) == known[name]:
                continue
            theirs = Path(published) / name
            if not theirs.is_file() or digest(theirs) != known[name]:
                raise Refused(f'{name} is not in {published} as it was published')
            shutil.copyfile(theirs, path)
            count += 1
            print(f'repository: {path.name} is the published one now')
    print(f'repository: {count} files taken from what is published')


def ours_in(folder):
    """The packages in a build's folder that are to be published: no debugging symbols, and not
    what is only for the image."""
    return [deb for deb in sorted(Path(folder).glob('*.deb'))
            if '-dbgsym_' not in deb.name and deb.name.split('_')[0] not in NOT_PUBLISHED]


def add(repository, suite, folder):
    debs = ours_in(folder)
    if not debs:
        raise Refused(f'no packages in {folder}')
    sources = {}
    for dsc in sorted(Path(folder).glob('vesper-*.dsc')):
        entry = source_entry(dsc)
        sources[entry['Package'], entry['Version']] = dsc, entry
    known, state = repository.memory(), repository.read(suite)
    copies, news, used = {}, [], set()
    for deb in debs:
        entry, origin = binary_entry(deb)
        if origin not in sources:
            raise Refused(f'{deb.name} has no source beside it ({origin[0]}_{origin[1]}.dsc)')
        used.add(origin)
        if known.get(entry['Filename'], entry['SHA256']) != entry['SHA256'] or other_file(entry['Filename'], [*known, *copies]):
            raise Refused(f'{entry["Package"]} {entry["Version"]} is published with other contents: '
                          'give it a new version, or take the published file into the build (reuse)')
        copies[entry['Filename']] = deb
        if place(state.lists['Packages'], entry, suite):
            news.append(f'{entry["Package"]} {entry["Version"]}')
    for origin in sorted(used):
        dsc, entry = sources[origin]
        for path, checksum in contents(entry).items():
            if known.get(path, checksum) != checksum:
                raise Refused(f'the source {origin[0]} {origin[1]} is published with other contents: give it a new version')
            copies[path] = dsc.parent / PurePosixPath(path).name
        place(state.lists['Sources'], entry, suite)
    settle(state, news)
    # Nothing is written before everything was looked at.
    for path, origin in copies.items():
        target = repository.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(origin, target)
    repository.write(suite, state)
    print(f'repository: {suite} gets {", ".join(news) or "nothing new"}')


def promote(repository, origin, target):
    if SUITES[target] != origin:
        raise Refused(f'{target} does not get its packages from {origin}')
    if origin not in repository.suites():
        raise Refused(f'there is no {origin}')
    news, state = [], repository.read(target)
    for kind, entries in repository.read(origin).lists.items():
        for entry in entries.values():
            if place(state.lists[kind], entry, target) and kind == 'Packages':
                news.append(f'{entry["Package"]} {entry["Version"]}')
    settle(state, news)
    repository.write(target, state)
    print(f'repository: {target} gets {", ".join(news) or "nothing new"}')


def release(repository, days, now):
    if not 1 <= days <= 60:
        raise Refused(f'{days} days: too short to renew in time, or so long that old lists stay good')
    suites = repository.suites()
    if not suites:
        raise Refused('nothing in it')
    memory = repository.memory()
    for suite in suites:
        state = repository.read(suite)
        state.memory = memory
        repository.write(suite, state)
        dist, files = repository.root / 'dists' / suite, state.files()
        for name, data in files.items():
            by_hash = (dist / name).parent / 'by-hash' / 'SHA256' / hashlib.sha256(data).hexdigest()
            by_hash.parent.mkdir(parents=True, exist_ok=True)
            by_hash.write_bytes(data)
        (dist / 'Release').write_text(release_text(suite, files, now, days))
    print(f'repository: {", ".join(suites)}: to be signed, valid for {days} days')


def trusted(repository, keyring):
    """What this began with, if it is as it was signed: {suite: its text}."""
    texts = signed_suites(repository.root / 'from', keyring)
    folder = repository.root / 'from'
    for path in folder.rglob('*') if folder.is_dir() else ():
        suite, _, name = path.relative_to(folder).as_posix().partition('/')
        if path.is_symlink() or not path.is_dir() and name != 'InRelease' and (
                suite not in texts or listed(texts[suite]).get(name) != digest(path)):
            raise Refused(f'from/{suite}/{name} is not what was signed')
    return texts


def check(repository, keyring):
    """Refuses a repository that the commands above would not have made. Returns the new files' and
    the listed files' checksums."""
    for path in repository.root.rglob('*'):
        if path.is_symlink():
            raise Refused(f'{path} is a link')
    texts = trusted(repository, keyring)
    suites = repository.suites()
    if not suites or set(texts) - set(suites):
        raise Refused(f'not in it: {", ".join(sorted(set(texts) - set(suites))) or "any suite"}')
    old = {suite: repository.read(suite, 'from') for suite in texts}
    signed_before = [entry for state in old.values() for entry in state.entries()]
    memory, needed = repository.memory(), {}
    for suite in suites:
        dist, state = repository.root / 'dists' / suite, repository.read(suite)
        # The lists: this text and no other, and in the folder nothing else.
        files = state.files()
        if state.memory != memory:
            raise Refused(f'{suite}: {MEMORY} is not what was published and what is listed (release)')
        text = (dist / 'Release').read_bytes().decode() if (dist / 'Release').is_file() else ''
        try:
            fields = stanzas(text)[0]
            date, until = (datetime.strptime(fields[name], DATE) for name in ('Date', 'Valid-Until'))
        except (IndexError, KeyError, ValueError):
            raise Refused(f'{suite}: no Release file of ours') from None
        if not 1 <= (until - date).days <= 60 or text != release_text(suite, files, date, (until - date).days):
            raise Refused(f'{suite}: its Release file is not the one for these lists')
        if suite in texts and date < datetime.strptime(stanzas(texts[suite])[0]['Date'], DATE):
            raise Refused(f'{suite}: its Release file is older than the published one')
        for path in dist.rglob('*'):
            name = path.relative_to(dist).as_posix()
            if path.is_dir() or name in ('Release', 'InRelease'):
                continue
            if not is_by_hash(name, files) and files.get(name) != path.read_bytes():
                raise Refused(f'{suite}: {name} does not belong here')
            if is_by_hash(name, files) and digest(path) != path.name:
                raise Refused(f'{suite}: {name} is another file')
        for name, data in files.items():
            if not ((dist / name).parent / 'by-hash' / 'SHA256' / hashlib.sha256(data).hexdigest()).is_file():
                raise Refused(f'{suite}: {name} is not there under its checksum')
        # The packages.
        if without_source(state):
            raise Refused(f'{suite}: {without_source(state)[0][0]} without its source')
        for entry in state.entries():
            needed |= contents(entry)
            name = f'{entry["Package"]}_{entry["Version"]}.dsc'
            path = repository.root / (entry['Filename'] if 'Filename' in entry else f'{pool_folder(entry["Package"])}/{name}')
            if SUITES[suite] and entry not in [one for name in (suite, SUITES[suite]) if name in old for one in old[name].entries()]:
                raise Refused(f'{suite}: {entry["Package"]} {entry["Version"]} was not on {SUITES[suite]} before')
            if entry in signed_before:
                continue
            if not path.is_file() or entry != (binary_entry(path)[0] if 'Filename' in entry else source_entry(path)):
                raise Refused(f'{suite}: {entry["Package"]} {entry["Version"]} is not published, and no file here says the same')
        for kind, entries in (old[suite].lists if suite in old else {}).items():
            now = {entry['Package']: entry['Version'] for entry in state.lists[kind].values()}
            for entry in entries.values():
                name, version = entry['Package'], entry['Version']
                if name in now and higher(version, now[name]):
                    raise Refused(f'{suite}: {name} goes back from {version} to {now[name]}')
                if name not in now and (kind == 'Sources' or not may_go(entry, state)):
                    raise Refused(f'{suite}: {name} is gone')
    pool = {}
    for path in (repository.root / 'pool').rglob('*'):
        name = path.relative_to(repository.root).as_posix()
        if not path.is_dir() and (name not in needed or digest(path) != needed[name]):
            raise Refused(f'{name} is in no list, or is not the file that is listed')
        if not path.is_dir():
            pool[name] = path
    strays = {path.name for path in repository.root.iterdir()} - {'pool', 'dists', 'from'}
    if strays:
        raise Refused(f'{", ".join(sorted(strays))} does not belong here')
    print(f'repository: ok, {len(needed)} files listed, {len(pool)} of them here')
    return pool, needed


def is_by_hash(name, files):
    parts = PurePosixPath(name).parts
    return parts[-3:-1] == ('by-hash', 'SHA256') and any(
        PurePosixPath(one).parent.parts == parts[:-3] and hashlib.sha256(data).hexdigest() == parts[-1] for one, data in files.items())


def sign(repository, key, keyring, now, new, expired):
    check(repository, keyring)
    # Whoever hands this over can leave out from/, or bring an old one. The person or the workflow
    # that signs knows whether that is right.
    texts = trusted(repository, keyring)
    unknown = set(repository.suites()) - set(texts)
    if unknown != set(new):
        raise Refused(f'new, never published: {", ".join(sorted(unknown)) or "nothing"} (--new SUITE, if that is right)')
    if not expired:
        still_valid(texts, now)
    print(f'repository: builds on {", ".join(f"{suite} of {stanzas(text)[0]['Date']}" for suite, text in texts.items()) or "nothing"}')
    for suite in repository.suites():
        dist = repository.root / 'dists' / suite
        date = datetime.strptime(stanzas((dist / 'Release').read_bytes().decode())[0]['Date'], DATE)
        if abs(now - date) > timedelta(days=1):
            raise Refused(f'{suite}: its Release file is of {date}, not of now')
    for suite in repository.suites():
        dist = repository.root / 'dists' / suite
        subprocess.run(['gpg', '--batch', '--yes', '--quiet', '--local-user', key, '--digest-algo', 'SHA512',
                        '--output', str(dist / 'InRelease'), '--clearsign', str(dist / 'Release')], check=True, stdin=subprocess.DEVNULL)
        try:
            if signed_text(dist / 'InRelease', keyring) != (dist / 'Release').read_bytes().decode():
                raise Refused(f'{suite}: gpg signed something else')
        except Refused:
            (dist / 'InRelease').unlink()
            raise
        print(f'repository: {suite} is signed')


def publish(repository, published, keyring):
    """Copies in the order in which nothing is named before it is there."""
    pool, needed = check(repository, keyring)
    target = Path(published)
    ours = signed_suites(repository.root / 'dists', keyring)
    for suite in repository.suites():
        if ours.get(suite) != (repository.root / 'dists' / suite / 'Release').read_bytes().decode():
            raise Refused(f'{suite} is not signed')
    # What is there must be what this began with, or already this (after a cut-off).
    before = trusted(repository, keyring)
    for suite, text in signed_suites(target / 'dists', keyring).items():
        if text not in (before.get(suite), ours.get(suite)):
            raise Refused(f'{suite} was published again since: start again from what is published')
    for path, checksum in sorted(needed.items()):
        if path not in pool and not ((target / path).is_file() and digest(target / path) == checksum):
            raise Refused(f'{path} is listed, but is neither here nor published as it should be')
    files = [path.relative_to(repository.root) for part in ('pool', 'dists')
             for path in (repository.root / part).rglob('*') if path.is_file()]

    def turn(path):
        return (0 if path.parts[0] == 'pool' else 1 if 'by-hash' in path.parts else 3 if path.name == 'InRelease' else 2, path)
    count = 0
    for path in sorted(files, key=turn):
        origin, goal = repository.root / path, target / path
        if goal.is_file() and digest(goal) == digest(origin):
            continue
        # (Another file of that name in the pool is left over from an upload that was never signed,
        # or damaged: check has compared every name with all that ever was published.)
        goal.parent.mkdir(parents=True, exist_ok=True)
        # Under another name first: nobody reads half a file.
        part = goal.with_name(f'.{goal.name}.part')
        shutil.copyfile(origin, part)
        os.replace(part, goal)
        count += 1
        print(path)
    print(f'repository: {count} files published')


def main():
    parser = argparse.ArgumentParser(prog='repository.py', description=__doc__.split('\n')[0])
    commands = parser.add_subparsers(dest='command', required=True)
    for name, words in {'start': 'published repo', 'reuse': 'repo folder published', 'add': 'repo suite folder',
                        'promote': 'repo origin target', 'release': 'repo', 'check': 'repo', 'sign': 'repo key',
                        'publish': 'repo published'}.items():
        command = commands.add_parser(name)
        for word in words.split():
            command.add_argument(word, choices=[suite for suite in SUITES if word != 'suite' or not SUITES[suite]]
                                 if word in ('suite', 'origin', 'target') else None)
        if name in ('start', 'reuse', 'check', 'sign', 'publish'):
            command.add_argument('--keyring', required=True)
        if name in ('start', 'release', 'sign'):
            command.add_argument('--now', type=datetime.fromisoformat, help='for tests: another time than now')
        if name == 'release':
            command.add_argument('--days', type=int, default=21)
        if name == 'start':
            command.add_argument('--first', action='store_true')
        if name == 'sign':
            command.add_argument('--new', action='append', default=[], choices=sorted(SUITES))
        if name in ('start', 'sign'):
            command.add_argument('--expired', action='store_true')
    options = parser.parse_args()
    repository = Repository(options.repo)
    now = getattr(options, 'now', None) or datetime.now(timezone.utc)
    # In UTC, and without saying so: that is how the dates are read back.
    now = (now.astimezone(timezone.utc) if now.tzinfo else now).replace(tzinfo=None, microsecond=0)
    try:
        match options.command:
            case 'start':
                start(options.published, repository, options.keyring, options.first, options.expired, now)
            case 'reuse':
                reuse(repository, options.folder, options.published, options.keyring)
            case 'add':
                add(repository, options.suite, options.folder)
            case 'promote':
                promote(repository, options.origin, options.target)
            case 'release':
                release(repository, options.days, now)
            case 'check':
                check(repository, options.keyring)
            case 'sign':
                sign(repository, options.key, options.keyring, now, options.new, options.expired)
            case 'publish':
                publish(repository, options.published, options.keyring)
    except (Refused, OSError, subprocess.CalledProcessError, lzma.LZMAError, EOFError, tarfile.TarError, zlib.error,
            KeyError, ValueError) as problem:
        sys.exit(f'repository: {f"no field {problem}" if isinstance(problem, KeyError) else problem}')


if __name__ == '__main__':
    main()
