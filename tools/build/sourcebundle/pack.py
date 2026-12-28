# pack.py
"""Puts the source that MANIFEST.json lists into one tar file (docs/plans/sources.md)."""
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
import hashlib
import io
import json
import os
import re
import tarfile
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPException
from pathlib import Path

from .common import Failure, digest, json_text, sha256
from .debian import stanzas

# Names from the manifest become paths here, so they may hold nothing that leads elsewhere.
NAME = re.compile(r'[A-Za-z0-9][A-Za-z0-9+._~:%-]*')
CHECKSUM = re.compile(r'[0-9a-f]{64}')

README = '''The source code of Vesper {version}
{line}

This is the source of the programs in the image {iso}
(build {build_id}, SHA-256 {sha256}).
{excused}

debian/        Debian's source packages, one folder each, in the exact versions of the image
packages/      the source packages of Vesper's own packages, and of those Vesper changed
vesper/        the files of Vesper's repository, as they were for this image (a tar file)
build/         the log of the image's build
MANIFEST.json  every package in the image, and the source it was made from
SHA256SUMS     the checksums of all files here; to compare them: sha256sum -c SHA256SUMS

To build a package again, on Debian 13 (those in packages/ too):

    sudo apt install dpkg-dev
    dpkg-source -x debian/FOLDER/NAME.dsc source
    cd source
    sudo apt build-dep ./
    dpkg-buildpackage -b -us -uc

To build an image, on a computer with Docker: unpack the file in vesper/ into a folder of its
own and run "make iso" there. It downloads Debian's packages, in the versions of that day,
and what Vesper's own packages are built from.

Each package's license is in its debian/copyright. Vesper's own is in LICENSE, in vesper/.
Some firmware in the image comes from its makers without source code.
'''


class Fetcher:
    """Gets Debian's source files into a folder, each proven by the manifest's checksum. What is
    there already, from a run that was cut short, isn't fetched again."""
    MOST_FAILURES = 5  # in a row, without an answer: then a server isn't asked any more
    LONGEST_ANSWER = 16 << 20  # of snapshot.debian.org about one package

    def __init__(self, folder, mirror, snapshot, seconds, wait):
        self.folder, self.mirror, self.snapshot, self.wait = folder, mirror, snapshot, wait
        self.end, self.seconds = time.monotonic() + seconds, seconds
        self.lock, self.answers, self.failures = threading.Lock(), {}, {}
        self.old, self.bytes, self.stopped = [], 0, ''
        folder.mkdir(parents=True, exist_ok=True)

    def stop(self, why):
        """For something that would fail every other file too."""
        self.stopped = self.stopped or why
        raise Failure(why)

    def pieces(self, url):
        """What a server has at url, piece by piece, so that a trickle can't last."""
        left = self.end - time.monotonic()
        if left > 0:
            request = urllib.request.Request(url, headers={'User-Agent': 'source-bundle'})
            with urllib.request.urlopen(request, timeout=min(self.wait, left)) as answer:
                while time.monotonic() < self.end:
                    if not (piece := answer.read1(1 << 18)):
                        return
                    yield piece
        self.stop(f'the {self.seconds:.0f} seconds for downloads are used up; what has arrived is kept for the next run')

    def tried(self, url, action):
        """(True, what action makes of the pieces), or (False, why there was no answer)."""
        server, answered = urllib.parse.urlsplit(url).netloc, False
        for attempt in range(3):
            if self.failures.get(server, 0) >= self.MOST_FAILURES:
                return False, f"{server} can't be reached"
            try:
                result = action(self.pieces(url))
                self.failures[server] = 0
                return True, result
            except (OSError, ValueError, HTTPException) as error:
                why = f'{url}: {error or type(error).__name__}'
                answered = isinstance(error, urllib.error.HTTPError)
                if answered and error.code in (404, 410):
                    break
                if attempt < 2:
                    time.sleep(attempt * 3)
        with self.lock:
            self.failures[server] = 0 if answered else self.failures.get(server, 0) + 1
        return False, why

    def download(self, url, file, target):
        """'' if url had the file, else what was wrong."""
        part = None

        def save(pieces):
            checksum, size = hashlib.sha256(), 0
            part.seek(0)
            part.truncate()
            for piece in pieces:
                size += len(piece)
                if size > file['size']:
                    return False
                checksum.update(piece)
                try:
                    part.write(piece)
                    part.flush()
                except OSError as error:
                    self.stop(f'{part.name}: {error}')
            if size < file['size']:
                raise ValueError(f'ends after {size:,} of {file["size"]:,} bytes')
            return checksum.hexdigest() == file['sha256']
        try:
            # A name of its own: another run may be at the same file.
            part = tempfile.NamedTemporaryFile(dir=self.folder, suffix='.part', delete=False)
        except OSError as error:
            self.stop(f'{self.folder}: {error}')
        with part:
            try:
                done, result = self.tried(url, save)
                if done and result:
                    os.replace(part.name, target)
                    with self.lock:
                        self.bytes += file['size']
                    return ''
                return f'{url}: another file than the one Debian signed' if done else result
            finally:
                Path(part.name).unlink(missing_ok=True)

    def in_snapshot(self, source, file):
        """Where snapshot.debian.org has a file Debian replaced since: by the SHA-1 it lists for the
        name. Whether it is the right one, the manifest's checksum says."""
        query = '/'.join(urllib.parse.quote(source[key], safe='') for key in ('name', 'version'))
        url = f'{self.snapshot}/mr/package/{query}/srcfiles?fileinfo=1'

        def read(pieces):
            text = b''
            for piece in pieces:
                text += piece
                if len(text) > self.LONGEST_ANSWER:
                    raise ValueError('an answer without an end')
            return json.loads(text)
        with self.lock:
            answer = self.answers.get(url)
        if answer is None:
            done, answer = self.tried(url, read)
            answer = answer if done else {}
            with self.lock:
                self.answers[url] = answer
        places = answer.get('fileinfo') if isinstance(answer, dict) else None
        return [f'{self.snapshot}/file/{sha1}' for sha1, found in (places if isinstance(places, dict) else {}).items()
                if re.fullmatch('[0-9a-f]{40}', sha1) and isinstance(found, list)
                and any(json_text(one, 'name') == file['name'] for one in found)]

    def fetch(self, places):
        """Get one file, which the manifest has at these places, each (source, file): its path, or
        Failure if it can't be had."""
        if self.stopped:
            raise Failure(self.stopped)
        source, file = places[0]
        target = self.folder / file['sha256']
        if target.is_file() and target.stat().st_size == file['size'] and sha256(target) == file['sha256']:
            return target
        why = []
        for source, file in places:
            archive = 'debian-security' if source['suite'] == 'trixie-security' else 'debian'
            base = f'{self.mirror}/{archive}' if source['list'] == 'image' else source['list']
            path = urllib.parse.quote(f'{source["directory"]}/{file["name"]}', safe='/+~')
            if not (wrong := self.download(f'{base}/{path}', file, target)):
                return target
            why.append(wrong)
        server = urllib.parse.urlsplit(self.mirror).netloc
        if self.failures.get(server, 0) >= self.MOST_FAILURES:
            # All of it from snapshot.debian.org would be too much to ask of it.
            self.stop(f"{server} can't be reached; what has arrived is kept for the next run")
        for source, file in places:
            for url in self.in_snapshot(source, file):
                if not (wrong := self.download(url, file, target)):
                    with self.lock:
                        self.old.append(file['name'])
                    return target
                why.append(wrong)
        raise Failure(f'{file["name"]} of {source["name"]} {source["version"]}: {"; ".join(why)}; '
                      f'not on {urllib.parse.urlsplit(self.snapshot).netloc} either')


def names_of(*values):
    """All are text that can be a file's name."""
    return all(isinstance(value, str) and NAME.fullmatch(value) for value in values)


def read_manifest(path):
    """MANIFEST.json as it is, and what it says, if it is of an ISO that may be given away."""
    try:
        raw = path.read_bytes()
        manifest = json.loads(raw)
        if manifest['format'] != 1:
            raise Failure(f'{path}: format {manifest["format"]}, which this script does not know')
        if manifest['problems'] != 0:
            raise Failure(f'{path}: "list" found {manifest["problems"]} problems with this ISO')
        vesper, iso = manifest['vesper'], manifest['iso']
        if not re.fullmatch('[0-9a-f]{40}', vesper['commit']) or not names_of(vesper['version'], vesper['build_id'], iso['name']):
            raise ValueError('no usable version, build ID, commit or name of the ISO')
        if not vesper['build_id'].endswith('-g' + vesper['commit'][:12]):
            raise Failure(f'{path}: the build {vesper["build_id"]} is not from a commit without changes')
        for what in ('log', 'checkout'):
            if not CHECKSUM.fullmatch(manifest[what]):
                raise ValueError(f'no checksum: {what}')
        if not CHECKSUM.fullmatch(iso['sha256']) or not manifest['sources'] or not manifest['own_sources']:
            raise ValueError('no checksum of the ISO, or no sources')
        for source in manifest['sources'] + manifest['own_sources']:
            names = [file['name'] for file in source['files']]
            if not names_of(source['name'], source['version'], *names) or len(set(names)) < len(names):
                raise ValueError(f'names of {source["name"]!r} that cannot be used')
            if sum(name.endswith('.dsc') for name in names) != 1:
                raise ValueError(f'{source["name"]} has no .dsc, or several')
            if not all(CHECKSUM.fullmatch(file['sha256']) and type(file['size']) is int for file in source['files']):
                raise ValueError(f'checksums of {source["name"]}')
        for source in manifest['sources']:
            if not re.match('image$|https?://', source['list']) or not source['directory'] or not source['suite']:
                raise ValueError(f'no server for {source["name"]}')
        excused = set()
        for one in manifest['without_source']:
            if not all(isinstance(one[key], str) for key in ('name', 'version', 'reason')):
                raise ValueError('without_source')
            excused.update(one['needed_by'])
        # "list" has made sure of that; a second look costs nothing.
        here = {(one['name'], one['version']) for one in manifest['sources'] + manifest['own_sources']}
        for package in manifest['packages']:
            for one in [package['source'], *package['built_using']]:
                if (one['name'], one['version']) not in here and package['name'] not in excused:
                    raise Failure(f'{path}: {package["name"]} {package["version"]} has no source in it')
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        raise Failure(f'{path}: not a manifest that "list" wrote: {type(error).__name__}: {error}') from None
    return raw, manifest


def check_dsc(source, path):
    """The manifest has all files that the source package itself names, and no others."""
    text = path.read_text(errors='replace')
    fields = next((one for one in stanzas(text) if 'Files' in one or 'Checksums-Sha256' in one), {})
    named = {}
    for row in (fields.get('Checksums-Sha256') or fields.get('Files', '')).splitlines():
        if len(parts := row.split()) == 3:
            named[parts[2]] = parts[0]
    listed = {file['name']: file['sha256'] for file in source['files'] if not file['name'].endswith('.dsc')}
    if set(named) != set(listed):
        raise Failure(f'{source["name"]} {source["version"]}: the source package and the manifest name different files: '
                      + ', '.join(sorted(set(named) ^ set(listed))))
    # Old source packages have only MD5 there; the manifest's checksum comes from Debian's signed list.
    if 'Checksums-Sha256' in fields and named != listed:
        raise Failure(f'{source["name"]} {source["version"]}: the source package and the manifest have different checksums')


def folder_of(source):
    # As apt writes it: some file systems can't have a colon in a name.
    return f'{source["name"]}_{source["version"].replace(":", "%3a")}'


def own_files(manifest, folder):
    """{path in the bundle: file} of Vesper's own source packages, from the folder they were built in."""
    found = {}
    for source in manifest['own_sources']:
        for file in source['files']:
            path = folder / file['name']
            if not path.is_file():
                raise Failure(f'{path} is missing: the source packages of the same build belong there')
            if path.stat().st_size != file['size'] or sha256(path) != file['sha256']:
                raise Failure(f'{path} is another file than the one the ISO was checked with')
            found[f'packages/{folder_of(source)}/{file["name"]}'] = path
    return found


def debian_files(manifest, fetcher, jobs):
    """{path in the bundle: file} of Debian's source packages. Names all that can't be had."""
    places = {}  # by checksum: two versions of a package can share a file
    for source in manifest['sources']:
        for file in source['files']:
            places.setdefault(file['sha256'], []).append((source, file))

    def one(group):
        try:
            return fetcher.fetch(group), ''
        except Failure as error:
            return None, str(error)
    with ThreadPoolExecutor(jobs) as pool:
        results = dict(zip(places, pool.map(one, places.values())))
    if fetcher.stopped:
        raise Failure(fetcher.stopped)
    if missing := [why for _, why in results.values() if why]:
        raise Failure(f'{len(missing)} files are missing:\n  ' + '\n  '.join(missing))
    return {f'debian/{folder_of(source)}/{file["name"]}': results[checksum][0]
            for checksum, group in places.items() for source, file in group}


def write_tar(target, top, contents, when):
    """contents: {path: Path or bytes}. The same contents always make the same tar."""
    with tarfile.open(target, 'w', format=tarfile.PAX_FORMAT) as tar:
        folders = {'.'}
        for name, content in contents.items():
            for parent in map(str, reversed(Path(top, name).parents)):
                if parent not in folders:
                    folders.add(parent)
                    entry = tarfile.TarInfo(parent)
                    entry.type, entry.mode, entry.mtime = tarfile.DIRTYPE, 0o755, when
                    tar.addfile(entry)
            entry = tarfile.TarInfo(f'{top}/{name}')
            entry.mode, entry.mtime = 0o644, when
            if isinstance(content, bytes):
                entry.size = len(content)
                tar.addfile(entry, io.BytesIO(content))
            else:
                entry.size = content.stat().st_size
                with open(content, 'rb') as file:
                    tar.addfile(entry, file)


def check_tar(path, top, sums):
    """Read what was written once more: every file of sums ({path: SHA-256}), and no other."""
    left = {f'{top}/{name}': checksum for name, checksum in sums.items()}
    with tarfile.open(path, 'r|') as tar:
        for entry in tar:
            if entry.isdir():
                continue
            if not entry.isfile() or entry.name not in left:
                raise Failure(f'{path.name}: {entry.name} does not belong in it')
            if hashlib.file_digest(tar.extractfile(entry), 'sha256').hexdigest() != left.pop(entry.name):
                raise Failure(f'{path.name}: {entry.name} changed while it was packed')
    if left:
        raise Failure(f'{path.name}: {", ".join(sorted(left)[:5])} missing')


def pack(manifest_path, archive, commit, when, contents_sum, log, own, fetcher, output, jobs):
    """Write OUTPUT/vesper-VERSION-amd64-source.tar and its list of contents. archive is the git
    archive of commit, whose files have the date `when` and together this checksum."""
    raw, manifest = read_manifest(manifest_path)
    vesper, iso = manifest['vesper'], manifest['iso']
    top = f'vesper-{vesper["version"]}-amd64-source'
    target, listing = output / f'{top}.tar', output / f'{top}.contents'
    # An earlier run's must not pass for this one's if we stop.
    target.unlink(missing_ok=True)
    listing.unlink(missing_ok=True)
    if vesper['commit'] != commit:
        raise Failure(f'the ISO was built from {vesper["commit"]}, but the files given are those of {commit}')
    if manifest['checkout'] != contents_sum:
        raise Failure('the files of the commit are not all there, or not as they were when the ISO was checked')
    if not log.is_file() or sha256(log) != manifest['log']:
        raise Failure(f'{log} is not the build log the ISO was checked with')

    files = own_files(manifest, own) | debian_files(manifest, fetcher, jobs)
    for kind, sources in (('debian', manifest['sources']), ('packages', manifest['own_sources'])):
        for source in sources:
            name = next(file['name'] for file in source['files'] if file['name'].endswith('.dsc'))
            check_dsc(source, files[f'{kind}/{folder_of(source)}/{name}'])
    sums = {f'{kind}/{folder_of(source)}/{file["name"]}': file['sha256']
            for kind, sources in (('debian', manifest['sources']), ('packages', manifest['own_sources']))
            for source in sources for file in source['files']}
    title = f'The source code of Vesper {vesper["version"]}'
    excused = [f'{one["name"]} {one["version"]}: {one["reason"]}' for one in manifest['without_source']]
    readme = README.format(line='=' * len(title), iso=iso['name'], sha256=iso['sha256'], excused=''.join(
        ['\nNot here, and why:\n\n', *(f'- {one}\n' for one in excused)] if excused else []), **vesper).encode()
    files |= {f'vesper/vesper-{vesper["build_id"]}.tar': archive, 'build/build.log': log, 'MANIFEST.json': raw, 'README': readme}
    # As it was when it was compared: somebody may have built another image since.
    sums['build/build.log'] = manifest['log']
    for name, content in files.items():
        if name not in sums:
            sums[name] = digest(content) if isinstance(content, bytes) else sha256(content)
    text = ''.join(f'{sums[name]}  {name}\n' for name in sorted(sums)).encode()
    # What explains the rest comes first: a tar is read from its start.
    first = {'README': readme, 'MANIFEST.json': raw, 'SHA256SUMS': text}
    contents = first | {name: files[name] for name in sorted(files) if name not in first}

    output.mkdir(parents=True, exist_ok=True)
    part = target.with_name(target.name + '.part')
    try:
        write_tar(part, top, contents, when)
        check_tar(part, top, sums | {'SHA256SUMS': digest(text)})
        os.replace(part, target)
    finally:
        part.unlink(missing_ok=True)
    listing.write_bytes(text)
    return target, len(contents), excused
