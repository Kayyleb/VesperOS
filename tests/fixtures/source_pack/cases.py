# cases.py
"""A small image's source is packed; then again with one thing wrong at a time."""
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
import hashlib
import http.server
import io
import json
import os
import subprocess
import sys
import tarfile
import threading
import time
from pathlib import Path

REPO, WORK = Path(__file__).resolve().parents[3], Path(sys.argv[1])
sys.path.insert(0, str(REPO / 'tools/build'))
from sourcebundle import pack as packing  # noqa: E402
from sourcebundle.common import Failure  # noqa: E402
from sourcebundle.pack import check_tar, write_tar  # noqa: E402

COMMIT, WHEN = 'c0ffee' * 6 + 'c0ff', 1790000000
TOP = 'vesper-0.1-amd64-source'
failures = []


def fail(message):
    failures.append(message)
    print('FAIL:', message, file=sys.stderr)


def sha(data, kind='sha256'):
    return hashlib.new(kind, data).hexdigest()


def dsc(files, sums=True):
    rows = ''.join(f'\n {sha(data) if sums else sha(data, "md5")} {len(data)} {name}' for name, data in files.items())
    return (f'-----BEGIN PGP SIGNED MESSAGE-----\nHash: SHA512\n\nFormat: 3.0 (quilt)\nSource: x\n'
            f'{"Checksums-Sha256" if sums else "Files"}:{rows}\n\n-----BEGIN PGP SIGNATURE-----\n\nabc\n').encode()


def tree_sum(files):
    return sha('\n'.join(sorted(json.dumps([name, '', sha(data)]) for name, data in files.items())).encode())


def package(name, version, sums=True, **more):
    """A source package: (its entry in the manifest, {name: contents})."""
    short = version.split(':')[-1]
    files = {f'{name}_{short.split("-")[0]}.orig.tar.xz': f'{name} original'.encode() * 500,
             f'{name}_{short}.debian.tar.xz': f'{name} {version} packaging'.encode()}
    files[f'{name}_{short}.dsc'] = dsc(files, sums)
    return {'name': name, 'version': version, 'needed_by': [name], **more,
            'files': [{'name': file, 'size': len(data), 'sha256': sha(data)} for file, data in files.items()]}, files


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def do_GET(self):
        world = self.server.world
        with world.lock:
            world.asked.append(self.path)
            data = world.pages.get(self.path)
            cut = world.cut.pop(self.path, None)
            slow = world.slow.get(self.path, 0)
        if world.on_request:
            world.on_request(self.path)
        self.send_response(200 if data is not None else 404)
        self.send_header('Content-Length', str(len(data or b'')))
        self.end_headers()
        try:
            if slow:  # A byte now and then, without an end in sight.
                for at in range(len(data)):
                    self.wfile.write(data[at:at + 1])
                    self.wfile.flush()
                    time.sleep(slow)
            else:
                self.wfile.write((data or b'')[:cut])
        except OSError:  # it hung up
            pass
        if cut is not None:
            self.close_connection = True

    def log_message(self, *_):
        pass


class World:
    """The good case: three packages of Debian's and one of Vesper's."""
    count = 0

    def __init__(self):
        World.count += 1
        self.folder = WORK / str(World.count)
        self.folder.mkdir()
        self.lock, self.asked, self.cut, self.slow, self.cache = threading.Lock(), [], {}, {}, self.folder / 'cache'
        self.options, self.on_request = [], None
        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.server.world = self
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f'http://127.0.0.1:{self.server.server_port}'
        packages = [package('hello', '1.0-1', suite='trixie', list='image', directory='pool/main/h/hello'),
                    package('foo', '1:2.3+dfsg-4~deb13u1', suite='trixie-security', list='image', directory='pool/updates/main/f/foo'),
                    package('late', '5-1', False, suite='trixie-updates', list=f'{self.url}/then', directory='pool/main/l/late')]
        self.pages = {}
        for (entry, files), root in zip(packages, ('/debian', '/debian-security', '/then')):
            self.pages |= {f'{root}/{entry["directory"]}/{name}': data for name, data in files.items()}
        ours, self.own = package('vesper-thing', '0.1-1+deb13')
        self.log, self.commit, self.files = b'the log\n', COMMIT, {'LICENSE': b'GPL', 'src/a': b'code'}
        self.manifest = {
            'format': 1, 'problems': 0, 'log': sha(self.log), 'checkout': tree_sum(self.files), 'without_source': [],
            'packages': [{'name': 'hello', 'version': '1.0-1', 'source': {'name': 'hello', 'version': '1.0-1'},
                          'built_using': [{'name': 'foo', 'version': '1:2.3+dfsg-4~deb13u1'}]}],
            'iso': {'name': 'vesper-amd64.iso', 'sha256': sha(b'iso')},
            'vesper': {'version': '0.1', 'build_id': f'0.1-20261228-g{COMMIT[:12]}', 'commit': COMMIT, 'date': '20261228'},
            'sources': [entry for entry, _ in packages], 'own_sources': [ours]}

    def snapshot(self, name, version, file, data):
        """snapshot.debian.org has this file, and another of the package."""
        self.pages[f'/mr/package/{name}/{version}/srcfiles?fileinfo=1'] = json.dumps({'fileinfo': {
            sha(data, 'sha1'): [{'name': file, 'size': len(data)}], 'f' * 40: [{'name': 'other.dsc'}]}}).encode()
        self.pages[f'/file/{sha(data, "sha1")}'] = data

    def run(self):
        folder = self.folder
        (folder / 'own').mkdir(exist_ok=True)
        for name, data in self.own.items():
            (folder / 'own' / name).write_bytes(data)
        (folder / 'build.log').write_bytes(self.log)
        if self.manifest:
            (folder / 'MANIFEST.json').write_text(json.dumps(self.manifest))
        with tarfile.open(folder / 'commit.tar', 'w', format=tarfile.PAX_FORMAT, pax_headers={'comment': self.commit}) as tar:
            for name, data in self.files.items():
                entry = tarfile.TarInfo(name)
                entry.size, entry.mtime = len(data), WHEN
                tar.addfile(entry, io.BytesIO(data))
        self.asked.clear()
        done = subprocess.run(
            [sys.executable, '-IB', str(REPO / 'tools/build/source-bundle.py'), 'pack', str(folder / 'MANIFEST.json'),
             '--log', str(folder / 'build.log'), '--checkout', str(folder / 'commit.tar'), '--own', str(folder / 'own'),
             '--cache', str(self.cache), '--output', str(folder / 'out'), '--mirror', self.url, '--snapshot', self.url,
             *self.options],
            capture_output=True, text=True, timeout=60)
        self.code, self.out = done.returncode, done.stdout + done.stderr
        self.tar, self.listing = folder / 'out' / f'{TOP}.tar', folder / 'out' / f'{TOP}.contents'
        return self


def good(world, what):
    if world.run().code != 0 or not world.tar.is_file():
        fail(f'{what}: exit status {world.code}\n{world.out}')
        return False
    return True


def bad(what, change, *words, unread=False):
    """Refused, with these words, and nothing is left that could pass for the source: not even the
    tar file of an earlier run, unless the manifest is unread, which says what it would be called."""
    world = World()
    change(world)
    (world.folder / 'out').mkdir()
    for name in (f'{TOP}.tar', f'{TOP}.contents'):
        (world.folder / 'out' / name).write_bytes(b'from an earlier run')
    world.run()
    if world.code != 2 or any(word not in world.out for word in words) or 'Traceback' in world.out:
        fail(f'{what}: exit status {world.code}, without {words}:\n{world.out}')
    left = [path.name for path in (world.folder / 'out').iterdir()]
    if left and not (unread and all((world.folder / 'out' / name).read_bytes() == b'from an earlier run' for name in left)):
        fail(f'{what}: left {left}')
    return world


# ---- the good case ----
world = World()
if good(world, 'the good case'):
    with tarfile.open(world.tar) as tar:
        members = tar.getmembers()
        inside = {entry.name.removeprefix(TOP + '/'): tar.extractfile(entry).read() for entry in members if entry.isfile()}
    want = {'README', 'MANIFEST.json', 'SHA256SUMS', 'build/build.log', f'vesper/vesper-0.1-20261228-g{COMMIT[:12]}.tar'}
    for kind, name in (('debian', 'sources'), ('packages', 'own_sources')):
        for one in world.manifest[name]:
            folder = f'{kind}/{one["name"]}_{one["version"].replace(":", "%3a")}'
            want |= {f'{folder}/{file["name"]}' for file in one['files']}
            for file in one['files']:
                if sha(inside.get(f'{folder}/{file["name"]}', b'')) != file['sha256']:
                    fail(f'{folder}/{file["name"]} is not the file of the manifest')
    if set(inside) != want:
        fail(f'in the tar: too many {set(inside) - want}, too few {want - set(inside)}')
    if [entry.name for entry in members][:4] != [TOP, f'{TOP}/README', f'{TOP}/MANIFEST.json', f'{TOP}/SHA256SUMS']:
        fail(f'the tar starts with {[entry.name for entry in members][:4]}')
    if (rest := [name for name in inside][3:]) != sorted(rest):
        fail(f'the rest of the tar is not in order: {rest}')
    if {(entry.mtime, entry.uid, entry.gid, entry.uname, entry.gname) for entry in members} != {(WHEN, 0, 0, '', '')} or \
            {(entry.isdir(), entry.mode) for entry in members} != {(True, 0o755), (False, 0o644)}:
        fail("not every file has the commit's date, no owner and the usual rights")
    if inside['SHA256SUMS'] != world.listing.read_bytes() or \
            dict(reversed(line.split('  ')) for line in inside['SHA256SUMS'].decode().splitlines()) != \
            {name: sha(data) for name, data in inside.items() if name != 'SHA256SUMS'}:
        fail('SHA256SUMS does not have the checksums of all files')
    readme = inside['README'].decode()
    if '{' in readme or 'Not here' in readme or 'Vesper 0.1' not in readme or sha(b'iso') not in readme:
        fail(f'README:\n{readme}')
    if tarfile.open(fileobj=io.BytesIO(inside[f'vesper/vesper-0.1-20261228-g{COMMIT[:12]}.tar'])).pax_headers.get('comment') != COMMIT:
        fail("the commit's files don't say which commit they are")
    if any('/mr/' in path or '/file/' in path for path in world.asked) or len(world.asked) != 9:
        fail(f'it asked for {world.asked}')
    first = world.tar.read_bytes()
    # Again, with all files there: nobody is asked, and it is the same tar.
    if good(world, 'a second run') and (world.asked or world.tar.read_bytes() != first):
        fail(f'the second run is not the same, or asked for {world.asked}')
    # A download that was damaged since is fetched once more.
    broken = world.cache / world.manifest['sources'][0]['files'][0]['sha256']
    broken.write_bytes(bytes(len(broken.read_bytes())))
    if good(world, 'a damaged download') and (len(world.asked) != 1 or world.tar.read_bytes() != first):
        fail(f'a damaged download: asked for {world.asked}')
    # From another server into another folder. (The third package names the first world's server,
    # which still runs.)
    other = World()
    other.manifest = world.manifest
    if good(other, 'on another computer') and other.tar.read_bytes() != first:
        fail('the same manifest makes another tar in another place')

def gone(*paths):
    return lambda world: [world.pages.pop(path) for path in paths]


# ---- not where it was ----
HELLO = '/debian/pool/main/h/hello/hello_1.0-1.dsc'
world = World()
world.snapshot('hello', '1.0-1', 'hello_1.0-1.dsc', world.pages.pop(HELLO))
if good(world, 'replaced on the mirror') and 'from snapshot.debian.org: hello_1.0-1.dsc' not in world.out:
    fail(f'it does not say what came from snapshot:\n{world.out}')
world = World()
world.snapshot('hello', '1.0-1', 'hello_1.0-1.dsc', world.pages[HELLO])
world.pages[HELLO] = b'x' * len(world.pages[HELLO])
good(world, 'another file of that name on the mirror')
world = World()
world.cut[HELLO] = 20
if good(world, 'an answer that breaks off') and world.asked.count(HELLO) != 2:
    fail(f'an answer that breaks off: asked {world.asked.count(HELLO)} times')

# Two versions of a package share a file: it is fetched once, also where only one of them has it.
world = World()
other, files = package('hello', '1.0-2', suite='trixie', list='image', directory='pool/main/h/hello2')
world.manifest['sources'].insert(1, other)
world.pages |= {f'/debian/pool/main/h/hello2/{name}': data for name, data in files.items()}
world.pages.pop('/debian/pool/main/h/hello/hello_1.0.orig.tar.xz')
if good(world, 'a file in two packages'):
    with tarfile.open(world.tar) as tar:
        if sum(name.endswith('/hello_1.0.orig.tar.xz') for name in tar.getnames()) != 2:
            fail('a file of two packages is not in both')
world.pages['/debian/pool/main/h/hello/hello_1.0.orig.tar.xz'] = files['hello_1.0.orig.tar.xz']
world.cache = world.folder / 'again'
if good(world, 'a file in two packages') and sum('hello_1.0.orig' in path for path in world.asked) != 1:
    fail(f'a file of two packages: asked for {world.asked}')

# What has no source on purpose is said, with the reason.
world = World()
world.manifest['without_source'] = [{'name': 'blob', 'version': '3', 'needed_by': ['blob-bin'], 'reason': 'its maker keeps it'}]
world.manifest['packages'].append({'name': 'blob-bin', 'version': '3', 'source': {'name': '', 'version': ''}, 'built_using': []})
if good(world, 'a package without source'):
    with tarfile.open(world.tar) as tar:
        readme = tar.extractfile(f'{TOP}/README').read().decode()
    if '- blob 3: its maker keeps it\n' not in readme or 'blob 3: its maker keeps it' not in world.out:
        fail(f'nobody is told what is not in it:\n{readme}\n{world.out}')

# Another run at the same time, in the same folder.
world = World()
again = World()
again.manifest, again.cache, again.pages = world.manifest, world.cache, world.pages
world.slow = again.slow = {path: 0.0005 for path in world.pages}
threads = [threading.Thread(target=good, args=(one, 'two runs at once')) for one in (world, again)]
[thread.start() for thread in threads]
[thread.join() for thread in threads]
if left := [path.name for path in world.cache.iterdir() if path.suffix]:
    fail(f'left in the cache: {left}')

# ---- time, and servers that are down ----
def timed(what, change, most, *words):
    started = time.monotonic()
    world = bad(what, change, *words)
    if (took := time.monotonic() - started) > most:
        fail(f'{what}: took {took:.0f} s')
    return world


def trickle(path, *options):
    def change(world):
        world.slow[path], world.options = 0.2, list(options)
        if path not in world.pages:
            gone(HELLO)(world)
            world.pages[path] = b' ' * 1000
    return change


MR = '/mr/package/hello/1.0-1/srcfiles?fileinfo=1'
timed('a file that trickles', trickle(HELLO, '--network-seconds', '2'), 8, 'the 2 seconds for downloads are used up')
timed('an answer that trickles', trickle(MR, '--network-seconds', '2'), 8, 'the 2 seconds for downloads are used up')


def down(world):
    """Nobody is at the mirror's address."""
    for number in range(8):
        entry, _ = package(f'more{number}', '1-1', suite='trixie', list='image', directory='pool')
        world.manifest['sources'].append(entry)
    world.options = ['--mirror', 'http://127.0.0.1:9']


world = timed('the mirror is down', down, 30, "127.0.0.1:9 can't be reached; what has arrived is kept")
if any('/mr/package/more' in path for path in world.asked[-3:]) and len(world.asked) > 20:
    fail(f'with the mirror down, snapshot is asked for everything: {world.asked}')

# ---- missing, changed, too much ----
bad('files nobody has', gone(HELLO, '/debian-security/pool/updates/main/f/foo/foo_2.3+dfsg-4~deb13u1.dsc'),
    '2 files are missing', 'hello_1.0-1.dsc of hello 1.0-1', 'foo_2.3+dfsg-4~deb13u1.dsc of foo 1:2.3+dfsg-4~deb13u1')


def forged(world):
    world.snapshot('hello', '1.0-1', 'hello_1.0-1.dsc', b'forged')
    world.pages[HELLO] = world.pages[HELLO].replace(b'quilt', b'quilT')


bad('a changed file everywhere', forged, 'another file than the one Debian signed')
for nonsense in (b'[]', b'{"fileinfo": [1]}', b'{"fileinfo": {"%s": 5}}' % (b'a' * 40), b'{"fileinfo": {"%s": [5]}}' % (b'a' * 40), b'no'):
    bad(f'snapshot answers {nonsense}', lambda w, answer=nonsense: (gone(HELLO)(w), w.pages.update({MR: answer})), '1 files are missing')
OURS = 'vesper-thing_0.1.orig.tar.xz'
bad('one of our own is shorter', lambda w: w.own.update({OURS: b'x'}), 'another file than the one the ISO')
bad('one of our own is changed', lambda w: w.own.update({OURS: bytes(len(w.own[OURS]))}), 'another file than the one the ISO')
bad('one of our own is missing', lambda w: w.own.pop(OURS), 'is missing')
bad('another build log', lambda w: setattr(w, 'log', b'another\n'), 'not the build log')
def rewritten(world):
    """Somebody builds another image during the downloads."""
    world.on_request = lambda _: (world.folder / 'build.log').write_bytes(b'the log of another build\n')


bad('a build log that changes meanwhile', rewritten, 'build/build.log changed while it was packed')
bad('files of the commit are missing', lambda w: w.files.pop('src/a'), 'not all there')
bad('a file of the commit is changed', lambda w: w.files.update({'src/a': b'Code'}), 'not all there')
bad('another commit', lambda w: setattr(w, 'commit', 'a' * 40), 'the ISO was built from c0ffee')


def entry(change, own=False):
    return lambda world: change(world.manifest['own_sources' if own else 'sources'][0])


def short(source):
    source['files'].pop(0)


bad('a file missing in the manifest', entry(short), 'name different files: hello_1.0.orig.tar.xz')
bad("a file missing in the manifest's list of our own", entry(short, own=True), 'name different files')


def extra(world):
    data = b'nobody asked for it'
    world.manifest['sources'][0]['files'].append({'name': 'extra.tar.xz', 'size': len(data), 'sha256': sha(data)})
    world.pages['/debian/pool/main/h/hello/extra.tar.xz'] = data


bad('a file too much', extra, 'name different files: extra.tar.xz')


def swapped(world):
    data = b'other packaging'
    world.manifest['sources'][0]['files'][1].update(size=len(data), sha256=sha(data))
    world.pages['/debian/pool/main/h/hello/hello_1.0-1.debian.tar.xz'] = data


bad('a file the source package does not have', swapped, 'different checksums')

# ---- a manifest that must not be used ----
bad('an ISO with problems', lambda w: w.manifest.update(problems=2), 'found 2 problems', unread=True)
bad('no checksum of the log', lambda w: w.manifest.pop('log'), 'not a manifest that "list" wrote', unread=True)
bad('a format from the future', lambda w: w.manifest.update(format=2), 'format 2', unread=True)
bad('changes in no commit', lambda w: w.manifest['vesper'].update(build_id=f'0.1-20261228-g{COMMIT[:12]}-dirty'), 'without changes', unread=True)
bad('no sources', lambda w: w.manifest.update(sources=[]), 'no sources', unread=True)
bad('no manifest', lambda w: setattr(w, 'manifest', None), 'MANIFEST.json', unread=True)
bad('a package without source, and nobody says why', lambda w: w.manifest['packages'][0]['built_using'][0].update(version='1:2.3-5'),
    'hello 1.0-1 has no source', unread=True)
bad('a file as server', entry(lambda source: source.update(list='file:///etc')), 'no server for hello', unread=True)
bad('a size that is none', entry(lambda source: source['files'][0].update(size='9')), 'checksums of hello', unread=True)
bad('a checksum that is none', entry(lambda source: source['files'][0].update(sha256='../x')), 'checksums of hello', unread=True)
for name in ('../../escaped', '/etc/passwd', 'a/b', ''):
    for own in (False, True):
        bad(f'the file name {name!r}', entry(lambda source: source['files'][0].update(name=name), own), 'cannot be used', unread=True)
        bad(f'the package name {name!r}', entry(lambda source: source.update(name=name), own), 'cannot be used', unread=True)
        bad(f'the version {name!r}', entry(lambda source: source.update(version=name), own), 'cannot be used', unread=True)
    bad(f"Vesper's version {name!r}", lambda w: w.manifest['vesper'].update(version=name), 'no usable version', unread=True)
    bad(f'the build ID {name!r}', lambda w: w.manifest['vesper'].update(build_id=f'{name}-g{COMMIT[:12]}'), 'no usable version', unread=True)
bad('two .dsc files', entry(lambda source: source['files'][0].update(name='b.dsc')), 'or several', unread=True)

# ---- a disk that can't be written ----
def no_room(world):
    world.cache = world.folder / 'a file'
    world.cache.write_bytes(b'')


bad('a cache that is no folder', no_room, 'a file', unread=True)
world = World().run()
fetcher = packing.Fetcher(world.folder / 'full', world.url, world.url, 60, 20)


class Full:
    """A file on a full disk."""
    def __init__(self, dir, **_):
        self.name = f'{dir}/x.part'

    def __enter__(self):
        return self

    def __exit__(self, *_):
        pass

    def seek(self, _):
        pass
    truncate = flush = lambda self: None

    def write(self, _):
        raise OSError(28, 'No space left on device')


world.asked.clear()
real_file, packing.tempfile.NamedTemporaryFile = packing.tempfile.NamedTemporaryFile, Full
try:
    packing.debian_files(world.manifest, fetcher, 1)
    fail('a full disk is no problem')
except Failure as error:
    if 'No space left' not in str(error) or 'missing' in str(error) or len(world.asked) != 1:
        fail(f'a full disk: {error}; asked for {world.asked}')
packing.tempfile.NamedTemporaryFile = real_file

# ---- the finished tar is read again ----
files = {'a': b'one', 'folder/b': b'two'}
sums = {name: sha(data) for name, data in files.items()}
for what, inside, word in (('as it should be', files, None), ('missing', {'a': b'one'}, 'missing'),
                           ('changed', dict(files, a=b'One'), 'changed'), ('too much', dict(files, c=b''), 'does not belong')):
    write_tar(WORK / 'x.tar', 'top', inside, WHEN)
    try:
        check_tar(WORK / 'x.tar', 'top', sums)
        found = None
    except Failure as error:
        found = str(error)
    if (found is None) != (word is None) or word and word not in found:
        fail(f'a tar with a file {what}: {found}')
# And pack does that: here something gets into the tar while it is written.
world = World().run()
packing.write_tar = lambda target, top, contents, when: write_tar(target, top, contents | {'stray': b''}, when)
try:
    packing.pack(world.folder / 'MANIFEST.json', b'', COMMIT, WHEN, world.manifest['checkout'], world.folder / 'build.log', world.folder / 'own',
                 packing.Fetcher(world.cache, world.url, world.url, 60, 20), world.folder / 'out', 2)
    fail('pack does not read the finished tar again')
except Failure as error:
    if 'stray does not belong' not in str(error) or list((world.folder / 'out').iterdir()):
        fail(f'something strange in the tar: {error}, {list((world.folder / "out").iterdir())}')
if os.path.exists(WORK / 'escaped'):
    fail('it wrote outside its folder')
sys.exit(1 if failures else 0)
