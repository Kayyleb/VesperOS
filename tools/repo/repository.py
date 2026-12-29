#!/usr/bin/env python3
"""repository.py: Vesper's update repository, which installed systems get Vesper's packages from.

    repository.py reuse REPO FOLDER         put published files in place of a build's own, where
                                            only the bytes differ and not the source
    repository.py add REPO SUITE FOLDER     take in the packages and sources of a build
    repository.py promote REPO FROM TO      TO gets what FROM has (trixie-testing -> trixie)
    repository.py release REPO [--days N]   write what gets signed, valid for N days (21)
    repository.py check REPO                is everything in it allowed, whole and in agreement?
    repository.py sign REPO KEY             sign; the only step that needs the key
    repository.py publish REPO TARGET       copy it to TARGET so that a cut-off copy harms nobody

REPO is a folder: pool/ has the files, dists/SUITE/ the lists that apt reads. It is made from what is
published now, so its lists are also the memory of what was published: pool/ may lack files that were
published earlier (they are listed with their checksums), and only the new ones are uploaded.

What it stands for (docs/plans/updates.md, "The Vesper repository"):
- Only packages named vesper-*. A signature says who made a repository, not what may be in it: a
  libfoo with a higher version here would replace Debian's on every computer.
- Each package together with its source.
- A version that was published never changes: other contents need a new version number. A package
  that nobody touched can still come out of a later build with other bytes (a newer compiler);
  reuse then takes the published one, before the image is built, so that both have the same.
- The build never sees the key: add, promote and release run without it, sign takes nothing in.
- The signed list, InRelease, goes last, and the older lists it replaces stay beside the new ones
  under their checksums (by-hash). So at any moment a computer finds everything the list it has
  names, and an upload that is cut off leaves the old state working.

Needs only Python, and gpg for sign. Exit codes: 1 refused or damaged, 2 wrong use.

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
from datetime import datetime, timedelta, timezone
from itertools import zip_longest
from pathlib import Path, PurePosixPath

SUITES = {'trixie-testing', 'trixie'}
COMPONENT = 'main'
ARCHITECTURES = ('amd64',)
NAME = re.compile(r'vesper-[a-z0-9][a-z0-9+.-]*')
VERSION = re.compile(r'[0-9][A-Za-z0-9.+~-]*')
DATE = '%a, %d %b %Y %H:%M:%S UTC'
FILE = re.compile(r'[A-Za-z0-9][A-Za-z0-9.+~_-]*')
INDEXES = {'Packages': [f'{COMPONENT}/binary-{a}/Packages' for a in ARCHITECTURES], 'Sources': [f'{COMPONENT}/source/Sources']}


class Refused(Exception):
    """What must not be published, in words for the person who tried."""


# ---- Debian's formats ----

def stanzas(text):
    """The entries of a control file or list, each as {field: value} in its order."""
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
            if not colon or not re.fullmatch(r'[!-9;-~]+', name) or name in fields:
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
    """The control file inside a .deb: an ar archive with control.tar.* as its second member."""
    data = deb.read_bytes()
    if data[:8] != b'!<arch>\n':
        raise Refused(f'{deb.name} is not a Debian package')
    at = 8
    while at + 60 <= len(data):
        name, size = data[at:at + 16].decode('ascii', 'replace').strip().rstrip('/'), int(data[at + 48:at + 58])
        body = data[at + 60:at + 60 + size]
        if name.startswith('control.tar'):
            unpack = {'control.tar': bytes, 'control.tar.gz': gzip.decompress, 'control.tar.xz': lzma.decompress}
            if name not in unpack:
                raise Refused(f'{deb.name}: this tool cannot read {name}')
            with tarfile.open(fileobj=io.BytesIO(unpack[name](body))) as tar:
                for member in tar:
                    if member.name in ('./control', 'control') and member.isfile():
                        return stanzas(tar.extractfile(member).read().decode())[0]
        at += 60 + size + size % 2
    raise Refused(f'{deb.name} has no control file')


def file_list(entry, field='Checksums-Sha256'):
    """{name: (sha256, size)} of a source's files."""
    files = {}
    for line in entry.get(field, '').split('\n'):
        if line.strip():
            checksum, size, name = line.split()
            if not FILE.fullmatch(name) or not re.fullmatch(r'[0-9a-f]{64}', checksum):
                raise Refused(f'a source lists a file that cannot be: {name!r}')
            files[name] = (checksum, int(size))
    return files


# ---- the repository ----

class Repository:
    def __init__(self, folder):
        self.root = Path(folder)

    def suites(self):
        dists = self.root / 'dists'
        found = {path.name for path in dists.iterdir()} if dists.is_dir() else set()
        if found - SUITES:
            raise Refused(f'not a suite of ours: {", ".join(sorted(found - SUITES))}')
        return sorted(found)

    def read(self, suite, kind):
        """The entries of a suite's list. Packages has one per architecture; "all" is in each."""
        entries = {}
        for index in INDEXES[kind]:
            path = self.root / 'dists' / suite / index
            for entry in stanzas(path.read_text()) if path.exists() else []:
                entries[entry['Package'], entry.get('Architecture')] = entry
        return entries

    def write(self, suite, kind, entries):
        for index in INDEXES[kind]:
            architecture = index.split('/')[1].removeprefix('binary-')
            wanted = [entry for _, entry in sorted(entries.items(), key=lambda item: item[0][0])
                      if kind == 'Sources' or entry['Architecture'] in ('all', architecture)]
            path = self.root / 'dists' / suite / index
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text_of(wanted))
            # The same bytes for the same list, whenever it is written.
            Path(f'{path}.gz').write_bytes(gzip.compress(path.read_bytes(), mtime=0))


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
    source, _, source_version = control.get('Source', package).partition(' ')
    if not NAME.fullmatch(source):
        raise Refused(f'{package} comes from a source that is not ours: {source}')
    entry = {name: value for name, value in control.items() if name != 'Description'}
    entry |= {'Filename': f'{pool_folder(source)}/{deb.name}', 'Size': str(deb.stat().st_size), 'SHA256': digest(deb),
              'Description': control.get('Description', package)}
    return entry, (source, source_version.strip('() ') or version)


def source_entry(dsc):
    """The entry of a source package, whose files must all be beside its .dsc."""
    fields = stanzas(dsc.read_text())
    if len(fields) != 1 or 'Source' not in fields[0]:
        raise Refused(f'{dsc.name} is not the description of a source package')
    control = fields[0]
    source, version = control['Source'], control.get('Version', '')
    if not NAME.fullmatch(source) or not VERSION.fullmatch(version) or dsc.name != f'{source}_{version}.dsc':
        raise Refused(f'{dsc.name} holds the source {source!r} {version!r}')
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


def published(repository):
    """{path in the pool: checksum} of everything in any suite's lists."""
    return {path: checksum for suite in repository.suites() for kind in INDEXES
            for entry in repository.read(suite, kind).values() for path, checksum in contents(entry).items()}


def place(entries, new, suite):
    """Put an entry in a list, instead of an older version only. True if it wasn't there."""
    key = new['Package'], new.get('Architecture')
    for (package, _), old in entries.items():
        if package != new['Package'] or old == new:
            continue
        if not higher(new['Version'], old['Version']):
            raise Refused(f'{new["Package"]} {new["Version"]} is not newer than {old["Version"]}, which {suite} has')
    if entries.get(key) == new:
        return False
    for old in [old for old in entries if old[0] == new['Package']]:
        del entries[old] # also when a package changes from "amd64" to "all"
    entries[key] = new
    return True


def add(repository, suite, folder):
    folder = Path(folder)
    debs = [path for path in sorted(folder.glob('*.deb')) if '-dbgsym_' not in path.name]
    if not debs:
        raise Refused(f'no packages in {folder}')
    sources = {}
    for dsc in sorted(folder.glob('*.dsc')):
        if dsc.name.startswith('vesper-'):
            entry = source_entry(dsc)
            sources[entry['Package'], entry['Version']] = dsc, entry
    known = published(repository)
    lists = {kind: repository.read(suite, kind) for kind in INDEXES}
    copies, news, used = {}, [], set()
    for deb in debs:
        entry, origin = binary_entry(deb)
        if origin not in sources:
            raise Refused(f'{deb.name} has no source beside it ({origin[0]}_{origin[1]}.dsc)')
        used.add(origin)
        for path, checksum in contents(entry).items():
            if known.get(path, checksum) != checksum:
                raise Refused(f'{entry["Package"]} {entry["Version"]} is published with other contents: '
                              'give it a new version, or take the published file into the build')
        copies[entry['Filename']] = deb
        if place(lists['Packages'], entry, suite):
            news.append(f'{entry["Package"]} {entry["Version"]}')
    for origin in sorted(used):
        dsc, entry = sources[origin]
        for path, checksum in contents(entry).items():
            if known.get(path, checksum) != checksum:
                raise Refused(f'the source {origin[0]} {origin[1]} is published with other contents: give it a new version')
            copies[path] = dsc.parent / PurePosixPath(path).name
        place(lists['Sources'], entry, suite)
    # Nothing is written before everything was looked at.
    for path, origin in copies.items():
        target = repository.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(origin, target)
    for kind, entries in lists.items():
        repository.write(suite, kind, entries)
    print(f'repository: {suite} gets {", ".join(news) or "nothing new"}')


def reuse(repository, folder):
    folder = Path(folder)
    known, count = published(repository), 0
    listed = {(entry['Package'], entry['Version']): entry for suite in repository.suites()
              for entry in repository.read(suite, 'Sources').values()}
    for dsc in sorted(folder.glob('vesper-*.dsc')):
        ours = source_entry(dsc)
        theirs = listed.get((ours['Package'], ours['Version']))
        if theirs is None:
            continue

        def archives(entry):
            return {name: checksum for name, (checksum, _) in file_list(entry).items() if not name.endswith('.dsc')}
        if archives(ours) != archives(theirs):
            raise Refused(f'the source {ours["Package"]} {ours["Version"]} is published with other contents: give it a new version')
        built = [deb for deb in folder.glob('*.deb') if '-dbgsym_' not in deb.name
                 and binary_entry(deb)[1] == (ours['Package'], ours['Version'])]
        for path in (dsc, *built):
            name = f'{pool_folder(ours["Package"])}/{path.name}'
            if name not in known:
                raise Refused(f'{path.name} is new in a version that is published: give it a new version')
            if digest(path) == known[name]:
                continue
            if not (repository.root / name).is_file() or digest(repository.root / name) != known[name]:
                raise Refused(f'fetch the published {name} first')
            shutil.copyfile(repository.root / name, path)
            count += 1
            print(f'repository: {path.name} is the published one now')
    print(f'repository: {count} files taken from what is published')


def promote(repository, origin, target):
    if origin not in repository.suites():
        raise Refused(f'there is no {origin}')
    news = []
    for kind in INDEXES:
        entries = repository.read(target, kind)
        for entry in repository.read(origin, kind).values():
            if place(entries, entry, target) and kind == 'Packages':
                news.append(f'{entry["Package"]} {entry["Version"]}')
        repository.write(target, kind, entries)
    print(f'repository: {target} gets {", ".join(news) or "nothing new"}')


def release(repository, days, now):
    if not 1 <= days <= 60:
        raise Refused(f'{days} days: too short to renew in time, or so long that old lists stay good')
    suites = repository.suites()
    if not suites:
        raise Refused('nothing in it')
    for suite in suites:
        dist = repository.root / 'dists' / suite
        listed = []
        for index in sorted(index for kind in INDEXES.values() for index in kind):
            for path in (dist / index, dist / f'{index}.gz'):
                checksum = digest(path)
                listed.append(f' {checksum} {path.stat().st_size} {path.relative_to(dist)}')
                by_hash = path.parent / 'by-hash' / 'SHA256' / checksum
                by_hash.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(path, by_hash)
        (dist / 'Release').write_text('\n'.join((
            'Origin: Vesper', 'Label: Vesper', f'Suite: {suite}', f'Codename: {suite}',
            f'Date: {now.strftime(DATE)}', f'Valid-Until: {(now + timedelta(days=days)).strftime(DATE)}',
            'Acquire-By-Hash: yes', f'Architectures: {" ".join(ARCHITECTURES)}', f'Components: {COMPONENT}',
            f'Description: Vesper packages ({suite})', 'SHA256:', *listed, '')))
        (dist / 'InRelease').unlink(missing_ok=True) # The old signature isn't for this.
    print(f'repository: {", ".join(suites)}: to be signed, valid for {days} days')


def check(repository):
    """Refuses a repository that add, promote and release would not have made."""
    seen = {}
    for suite in repository.suites():
        dist = repository.root / 'dists' / suite
        fields = stanzas((dist / 'Release').read_text())[0]
        if (fields.get('Origin'), fields.get('Suite'), fields.get('Acquire-By-Hash')) != ('Vesper', suite, 'yes'):
            raise Refused(f'{suite}: not the Release file of this suite')
        listed = {name: (checksum, size) for checksum, size, name in
                  (line.split() for line in fields.get('SHA256', '').split('\n') if line.strip())}
        wanted = {f'{index}{end}' for kind in INDEXES.values() for index in kind for end in ('', '.gz')}
        if set(listed) != wanted:
            raise Refused(f'{suite}: the Release file names other lists: {sorted(set(listed) ^ wanted)}')
        for name, (checksum, size) in listed.items():
            for path in (dist / name, (dist / name).parent / 'by-hash' / 'SHA256' / checksum):
                if not path.is_file() or digest(path) != checksum or str(path.stat().st_size) != size:
                    raise Refused(f'{suite}: {path.relative_to(dist)} is not what the Release file names')
        for path in dist.rglob('*'):
            name = path.relative_to(dist)
            if path.is_symlink() or not (path.is_dir() or name.as_posix() in {*wanted, 'Release', 'InRelease'} or
                                         (name.parts[-3:-1] == ('by-hash', 'SHA256') and digest(path) == name.name)):
                raise Refused(f'{suite}: {name} does not belong here')
        signed = dist / 'InRelease'
        if signed.exists() and f'\n\n{(dist / "Release").read_text()}-----BEGIN PGP SIGNATURE-----\n' not in signed.read_text():
            raise Refused(f'{suite}: the signature is for other lists')
        for name in sorted(name for name in wanted if name.endswith('.gz')):
            if gzip.decompress((dist / name).read_bytes()) != (dist / name[:-3]).read_bytes():
                raise Refused(f'{suite}: {name} is another list than the one without .gz')
        packages, sources = repository.read(suite, 'Packages'), repository.read(suite, 'Sources')
        have = {(entry['Package'], entry['Version']) for entry in sources.values()}
        for entry in packages.values():
            source, _, version = entry.get('Source', entry['Package']).partition(' ')
            if not NAME.fullmatch(entry['Package']) or entry['Architecture'] not in ('all', *ARCHITECTURES):
                raise Refused(f'{suite}: {entry["Package"]} may not be published')
            if entry['Filename'] != f'{pool_folder(source)}/{entry["Package"]}_{entry["Version"]}_{entry["Architecture"]}.deb':
                raise Refused(f'{suite}: {entry["Package"]} is said to be in {entry["Filename"]}')
            if (source, version.strip('() ') or entry['Version']) not in have:
                raise Refused(f'{suite}: {entry["Package"]} {entry["Version"]} without its source')
        for entry in sources.values():
            if not NAME.fullmatch(entry['Package']) or entry['Directory'] != pool_folder(entry['Package']):
                raise Refused(f'{suite}: the source {entry["Package"]} may not be published')
        for entry in (*packages.values(), *sources.values()):
            for path, checksum in contents(entry).items():
                if seen.setdefault(path, checksum) != checksum:
                    raise Refused(f'{path} has two contents')
    pool = {path.relative_to(repository.root).as_posix(): path for path in (repository.root / 'pool').rglob('*') if not path.is_dir()}
    for name, path in pool.items():
        if path.is_symlink() or name not in seen or digest(path) != seen[name]:
            raise Refused(f'{name} is in no list, or is not the file that is listed')
    strays = {path.name for path in repository.root.iterdir()} - {'pool', 'dists'}
    if strays:
        raise Refused(f'{", ".join(sorted(strays))} does not belong here')
    print(f'repository: ok, {len(seen)} files listed, {len(pool)} of them here')
    return seen


def date(repository, suite):
    fields = stanzas((repository.root / 'dists' / suite / 'Release').read_text())[0]
    return datetime.strptime(fields['Date'], DATE)


def sign(repository, key):
    check(repository) # so nothing gets a signature that wouldn't pass
    for suite in repository.suites():
        dist = repository.root / 'dists' / suite
        subprocess.run(['gpg', '--batch', '--yes', '--quiet', '--local-user', key, '--digest-algo', 'SHA512',
                        '--output', str(dist / 'InRelease'), '--clearsign', str(dist / 'Release')], check=True, stdin=subprocess.DEVNULL)
        print(f'repository: {suite} is signed')


def publish(repository, target):
    """Copies in the order in which nothing is named before it is there."""
    listed = check(repository)
    target = Path(target)
    for suite in repository.suites():
        if not (repository.root / 'dists' / suite / 'InRelease').is_file():
            raise Refused(f'{suite} is not signed')
    for path in sorted(listed):
        if not (repository.root / path).is_file() and not (target / path).is_file():
            raise Refused(f'{path} is listed, but neither here nor published')
    # What is there must be what this was made from. Somebody else may have published since.
    there = Repository(target)
    for suite in there.suites():
        if suite not in repository.suites():
            raise Refused(f'{suite} is published, but not in this')
        ours, theirs = ({entry['Package']: entry['Version'] for entry in side.read(suite, 'Packages').values()} for side in (repository, there))
        for package, version in theirs.items():
            if package not in ours or higher(version, ours[package]):
                raise Refused(f'{suite} has {package} {version} by now: start again from what is published')
        if date(there, suite) > date(repository, suite):
            raise Refused(f'{suite} was signed again since: start again from what is published')
    files = [path.relative_to(repository.root) for path in repository.root.rglob('*') if path.is_file()]

    def turn(path):
        return (0 if path.parts[0] == 'pool' else 1 if 'by-hash' in path.parts else 3 if path.name == 'InRelease' else 2, path)
    count = 0
    for path in sorted(files, key=turn):
        origin, goal = repository.root / path, target / path
        if goal.exists() and digest(goal) == digest(origin):
            continue
        if goal.exists() and turn(path)[0] < 2:
            raise Refused(f'{path} is published with other contents')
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
    for name, words in {'reuse': 'repo folder', 'add': 'repo suite folder', 'promote': 'repo origin target', 'release': 'repo', 'check': 'repo',
                        'sign': 'repo key', 'publish': 'repo target'}.items():
        command = commands.add_parser(name)
        for word in words.split():
            command.add_argument(word, choices=sorted(SUITES) if word in ('suite', 'origin') or (name, word) == ('promote', 'target') else None)
        if name == 'release':
            command.add_argument('--days', type=int, default=21)
            command.add_argument('--now', type=datetime.fromisoformat, help='for tests: another time than now')
    options = parser.parse_args()
    repository = Repository(options.repo)
    try:
        match options.command:
            case 'reuse':
                reuse(repository, options.folder)
            case 'add':
                add(repository, options.suite, options.folder)
            case 'promote':
                promote(repository, options.origin, options.target)
            case 'release':
                now = options.now or datetime.now(timezone.utc)
                release(repository, options.days, now)
            case 'check':
                check(repository)
            case 'sign':
                sign(repository, options.key)
            case 'publish':
                publish(repository, options.target)
    except (Refused, OSError, subprocess.CalledProcessError, lzma.LZMAError, tarfile.TarError, UnicodeDecodeError, KeyError, ValueError) as problem:
        what = f'no field {problem}' if isinstance(problem, KeyError) else problem
        sys.exit(f'repository: {what}')


if __name__ == '__main__':
    main()
