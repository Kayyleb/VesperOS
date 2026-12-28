# cases.py
"""The good ISO of world.py passes; with one thing wrong at a time it doesn't, for that reason only."""
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
import copy
import gzip
import json
import lzma
import os
import re
import struct
import sys
from concurrent.futures import ThreadPoolExecutor

import world as made_up
from world import (BIOS, BOOT_LISTED, BUILD, CACHE, COMMIT, CORE, DEBS, DISK, EARLY, ELF, GRUB, INSIDE, KERNEL, LOCK, MBR,
                   OWN_VERSION, REPO, RUST, SHIM, SOURCES, WORK, Server, World, binary, boot_table, cpio, deb, fail, fat,
                   in_image, initrd, listed, lists, sha, source, tarball)


sys.path.insert(0, str(made_up.REPO / 'tools/build'))
from sourcebundle.common import NOT_CHECKED

def good(world, what):
    if world.code != 0:
        fail(f'{what}: refused\n{world.out}')
    elif world.manifest['problems'] != 0:
        fail(f'{what}: the manifest counts problems')
    return world.code == 0


def bad(what, change, *expected, only=1, real=False):
    """The ISO with one change is refused, with these words, and for nothing else (only=None: any
    number of problems)."""
    world = World()
    change(world)
    JOBS.append(POOL.submit(refused, world, what, expected, only, real))
    return JOBS[-1]


# Most of a case is waiting for the tool: several run at a time. bad() gives the run World's Future.
POOL, JOBS = ThreadPoolExecutor(min(8, (os.cpu_count() or 1) + 1)), []


def refused(world, what, expected, only, real):
    world.run(real)
    if world.code != 1:
        fail(f'{what}: exit status {world.code}\n{world.out}')
        return world
    for words in expected:
        if not re.search(words, world.out):
            fail(f'{what}: no /{words}/ in:\n{world.out}')
    if only is not None and world.manifest['problems'] != only:
        fail(f'{what}: {world.manifest["problems"]} problems, not {only}:\n{world.out}')
    if world.out.count('What to do:') != len(re.findall(r'^PROBLEM ', world.out, re.M)):
        fail(f'{what}: a problem without advice')
    return world


def put(path, data):
    return lambda world: world.files.__setitem__(path, data)


def on_iso(path, data):
    return lambda world: world.iso.__setitem__(path, data)


def check_good(world):
    if not good(world, 'the good ISO'):
        return
    manifest = world.manifest
    if manifest['log'] != sha(world.log.encode()):
        fail('the manifest does not say which build log it was')
    if not re.fullmatch('[0-9a-f]{64}', manifest['checkout']):
        fail("the manifest has no checksum of the commit's files")
    got = {(one['name'], one['version']) for one in manifest['sources']}
    want = {('hello', '1.0-1'), ('foo', '1:2.3-4'), ('foo', '1:2.2-1'), ('rusty', '0.1-1'), ('glue', '3-1'),
            ('rust-a', '1.0-2'), ('rust-b', '2.0-1'), ('dpkg', '1.22'), ('base-files', '13.8'), ('linux', '6.1-1'),
            ('linux-signed-amd64', '6.1+1'), ('syslinux', '3:6.04-1'), ('grub2', '2.12-9'), ('shim', '16.1-2'),
            ('grub-efi-amd64-signed', '1+2.12+9'), ('shim-signed', '1.51'), ('initramfs-tools', '0.1'), ('blobs', '1'), ('contributed', '1'),
            ('rustc', '1.85.1+dfsg1-1+deb13u1')}
    if got != want:
        fail(f'sources: too many {got - want}, too few {want - got}')
    by_key = {(one['name'], one['version']): one for one in manifest['sources']}
    files = by_key['foo', '1:2.3-4']['files']
    if files[0] != {'name': 'foo_2.3-4.dsc', 'size': 103, 'sha256': sha(b'foo_2.3-4.dsc')} or len(files) != 2:
        fail(f"foo's files: {files}")
    if by_key['glue', '3-1']['needed_by'] != ['rusty'] or by_key['hello', '1.0-1']['suite'] != 'trixie':
        fail('needed_by or suite')
    packages = {one['name']: one for one in manifest['packages']}
    if packages['libfoo1']['source'] != {'name': 'foo', 'version': '1:2.3-4'} or packages['libfoo1']['version'] != '1:2.3-4+b1':
        fail(f'libfoo1: {packages["libfoo1"]}')
    if packages['vesper-search']['source'] != {'name': 'vesper-search', 'version': OWN_VERSION}:
        fail(f'vesper-search: {packages["vesper-search"]}')
    if packages['vesper-search']['built_using'] != [{'name': 'rustc', 'version': '1.85.1+dfsg1-1+deb13u1'}] or \
            by_key['rustc', '1.85.1+dfsg1-1+deb13u1']['needed_by'] != ['vesper-search']:
        fail("the source of Rust's standard library")
    ours = manifest['own_sources']
    if [(one['name'], one['version'], one['needed_by']) for one in ours] != [('vesper-search', OWN_VERSION, ['vesper-search'])] or \
            {one['name']: one['sha256'] for one in ours[0]['files']} != {
                name: sha(data) for name, data in World().dist.items() if name.endswith(('.dsc', '.tar.xz'))}:
        fail(f"Vesper's own source: {ours}")
    lines = dict(line.partition('\t')[::2] for line in world.unowned)
    for path, why in {'/var/cache/some thing.cache': '', 'initrd:/conf/arch.conf': 'made by mkinitramfs', 'initrd:/init': None,
                       '/usr/lib/made/by-hook.cache': 'a hook', '/etc/alternatives': None,
                      '/usr/local/bin/vesper-x': 'the same as in config/includes.chroot', '/usr/bin/hello': None,
                      '/usr/bin/sayhello': 'link to /usr/bin/hello', '/usr/bin/hello-again': 'link to /etc/alternatives/hello'}.items():
        if lines.get(path) != why:
            fail(f'unowned.txt says about {path}: {lines.get(path)}')
    if 'and more' in world.out or 'an older one' in world.unowned:
        fail('unowned files hidden, or an older list left')
    if packages['rusty']['built_using'][-1] != {'name': 'rust-b', 'version': '2.0-1'}:
        fail('built_using')
    if {'gone', 'not-for-boot', 'nor-this'} & set(packages):
        fail('a removed package, or one not for the boot files, was counted')
    places = {name: packages[name]['place'] for name in ('hello', 'shim-signed', 'isolinux')}
    if [one['place'] for one in manifest['packages'] if one['name'] == 'shim-signed'] != ['boot', 'pool'] or \
            places['isolinux'] != 'boot' or 'installed' not in [one['place'] for one in manifest['packages'] if one['name'] == 'hello']:
        fail(f'places: {places}')
    if [one['name'] for one in manifest['crates']] != ['zbus'] or manifest['crates'][0]['sha256'] != 'ab' * 32:
        fail(f'crates: {manifest["crates"]}')
    if manifest['vesper']['commit'] != COMMIT or manifest['iso']['kernel']['live/vmlinuz'] != sha(KERNEL):
        fail('commit or kernel in the manifest')
    if manifest['iso']['sha256'] != world.checksum:
        fail("the ISO's own checksum")
    if '/var/cache' not in world.out:
        fail('the unowned cache file must be reported')
    if world.asked:
        fail(f"Debian's servers were asked for nothing: {world.asked}")
    if str(WORK) in json.dumps(manifest):
        fail('the manifest has local paths')


world = World().run()
check_good(world)
if world.manifest['sources'] != World().run().manifest['sources']:
    fail('two runs differ')
if os.environ['REAL_PATH']:
    world = World()
    world.files['/usr/share/twice'] = ('hard', '/usr/bin/hello')
    world.files['/usr/share/empty'] = b''
    world.files['/usr/share/big'] = bytes(range(256)) * 9000
    # A second name of a program, owned by nobody: also a program nobody owns.
    world.run(real=True)
    if world.code != 1 or '/usr/share/twice' not in world.out or world.manifest['problems'] != 1:
        fail(f'with the real tools: {world.out}')
    world = World().run(real=True)
    check_good(world)

def pool_of(world):
    return {'/debian/' + re.search('Filename: (.*)', one)[1]: world.cache[name] for name in world.cache
            for one in [*world.binaries['trixie'], *world.other['contrib'], *world.other['non-free-firmware']] if sha(world.cache[name]) in one}


# Sources. Debian's lists say what an installed package was built from, whatever the image says.
bad('a missing source', lambda w: w.resign('Source: foo (1:2.2-1)', 'Source: foo (1:2.2-9)'), r'foo 1:2\.2-9, needed by bar-tools\n',
    'What to do: .*known')
bad('the version of the package, not of the source', lambda w: w.resign('Source: foo (1:2.3-4)', 'Source: foo'),
    r'foo 1:2\.3-4\+b1, needed by libfoo1')
bad('without the epoch', lambda w: w.resign('foo (1:2.2-1)', 'foo (2.2-1)'), r'foo 2\.2-1, needed by bar-tools')
bad('Built-Using', lambda w: w.resign('glue (= 3-1)', 'glue (= 3-2)'), r'glue 3-2, needed by rusty')
bad('Static-Built-Using', lambda w: w.resign('rust-b (= 2.0-1)', 'rust-b (= 2.0-3)'), r'rust-b 2\.0-3, needed by rusty')
bad('a Built-Using it cannot read', lambda w: w.resign('glue (= 3-1)', 'glue (>= 3)'), r'rusty 0\.1-1: cannot read "Built-Using: glue \(>= 3\)"')
bad('another Built-Using', lambda w: w.resign('Built-Using: glue', 'X-Cargo-Built-Using: serde (= 1.0-1)\nBuilt-Using: glue'), r'serde 1\.0-1, needed by rusty')
bad('only in pool/', on_iso('pool/main/k/keyutils_1_amd64.deb', deb(binary('keyutils', '1.6-1'))), r'keyutils 1\.6-1, needed by keyutils',
    r'keyutils 1\.6-1 \(keyutils_1_amd64\.deb\): not in any package list', only=2)
bad('Built-Using in pool/', on_iso('pool/main/k/k.deb', deb(binary('hello', '1.0-1', 'Built-Using: late (= 1)\n'))), r'late 1, needed by hello',
    'k.deb.*another file than the one Debian signed', only=2)
world = World()
world.replace('Source: foo (1:2.2-1)', 'Source: elsewhere')
if good(world.run(), 'a source only the image names') and 'elsewhere' in json.dumps(world.manifest):
    fail("the image's word on a package's source was taken")

# Installed packages are the ones Debian signed.
FOREIGN = "not in Debian's signed package lists"
bad('a package under a made-up version', lambda w: w.replace('Version: 1.0-1\n', 'Version: 1.0-9\n'), r'hello 1\.0-9 \(amd64\), installed: ' + FOREIGN)
bad('a package for another architecture', lambda w: w.replace('Package: hello\nStatus: install ok installed\nVersion: 1.0-1\nArchitecture: amd64',
                                                              'Package: hello\nStatus: install ok installed\nVersion: 1.0-1\nArchitecture: i386'), r'hello 1\.0-1 \(i386\), installed: ' + FOREIGN)
bad("a package that claims Debian's source", lambda w: w.package('local', '1', {'/usr/bin/local': ELF + b'mine'}, 'Source: hello (1.0-1)\n', signed=False),
    r'local 1 \(amd64\), installed: ' + FOREIGN)
bad('half-installed', lambda w: w.status.append(binary('half', '4-4', 'Status: install ok half-configured\n')), r'half 4-4 \(amd64\), installed: ' + FOREIGN)


def rebuilt(world):
    # Built again on somebody's computer: Debian's name and version, and dpkg's database agrees with it.
    world.files['/usr/bin/hello'] = ELF + b'rebuilt'
    world.files['/var/lib/dpkg/info/hello.md5sums'] = b'0' * 32 + b'  usr/bin/hello\n'
    world.cache['packages.chroot/hello_1.0-1_amd64.deb'] = deb(binary('hello', '1.0-1'), {'/usr/bin/hello': ELF + b'rebuilt'})


bad('a Debian package built again, its .deb in the cache', lambda w: (rebuilt(w), w.server.update(pool_of(World()))),
    r"differ from their package's own.*\n +/usr/bin/hello \(hello 1\.0-1\)", 'its md5sums differs from the .deb', only=2)
bad('the same without the original', rebuilt, r"couldn't be compared with the original.*\n +hello 1\.0-1\n")


def no_files(world):
    path = '/var/lib/apt/lists/deb.debian.org_debian_dists_trixie_main_source_Sources'
    text = world.files[path].decode()
    one = source('rusty', '0.1-1')
    changed = text.replace(one, one.split('Checksums')[0])
    world.files.update({path: changed.encode(), path.replace('main_source_Sources', 'InRelease'): world.files[
        path.replace('main_source_Sources', 'InRelease')].replace(
            f'{sha(text.encode())} {len(text.encode())}'.encode(), f'{sha(changed.encode())} {len(changed.encode())}'.encode())})


def partly(keep):
    # The .dsc without its archives, or an archive without the .dsc.
    def change(world):
        world.sources = dict(SOURCES)
        text = source('rusty', '0.1-1')
        kept = '\n'.join(line for line in text.split('\n') if not re.search(r' \d+ rusty_', line) or line.endswith(keep))
        made_up.SHORTENED[text] = kept
        world.publish()
        made_up.SHORTENED.clear()
    return change


bad('a source that is only a .dsc', partly('.dsc'), r'rusty 0\.1-1, needed by rusty: listed without all its files')
bad('a source without a .dsc', partly('.tar.xz'), r'rusty 0\.1-1, needed by rusty: listed without all its files')
bad('a source without files', no_files, r'rusty 0\.1-1, needed by rusty: listed without all its files')


def excused(world):
    world.replace('Version: 1.0-1\n', 'Version: 1.0-9\n')
    world.known += 'no-source hello Because of a good reason.\n'


world = World()
excused(world)
if good(world.run(), 'an exception'):
    if world.manifest['without_source'] != [{'name': 'hello', 'version': '1.0-9', 'needed_by': ['hello'],
                                             'reason': 'Because of a good reason.'}]:
        fail(f'the exception in the manifest: {world.manifest["without_source"]}')
    if 'hello 1.0-9, needed by hello: Because of a good reason.' not in world.out or \
            not world.out.endswith('except what tools/build/source-bundle.known excuses: hello 1.0-9\n'):
        fail(f'the exception must be printed, and named in the last line:\n{world.out}')
world = World()
world.known += 'no-source other Not needed.\n'
if good(world.run(), 'an exception nobody needs') and 'no-source other' not in world.out:
    fail('an unused exception must be mentioned')
if "except what tools/build/source-bundle.known excuses" in world.out:
    fail('an exception nobody needs must not count')
for line in ('no-source hello', 'maybe /usr/x a reason', 'made usr/x a reason', 'no-source * a reason', 'changed /usr/bin/* a reason',
             'made /usr/lib/firmware/** a reason', 'changed /usr/lib/firmware/x a reason', 'copy /etc/x a-reason',
             'copy /etc/* /usr/x a reason', 'filled /var/lib/* a reason', 'copy /etc/x usr/x a reason'):
    world = World()
    world.known += line + '\n'
    world.run()
    if world.code != 2 or 'known line 4' not in world.out:
        fail(f'accepted in the list of known files: {line}\n{world.out}')


# Debian's lists.
def without(pattern):
    def change(world):
        gone = [path for path in world.files if re.search(pattern, path)]
        assert gone, pattern
        for path in gone:
            del world.files[path]
    return change


world = bad('no source lists', lambda w: (without('_Sources$')(w), without('_dep11_')(w)), 'the image has no source lists', 'size trim').result()
if 'No source found' in world.out:
    fail('without lists, every package was reported')
bad('no lists at all', without('/var/lib/apt/lists/'), 'the image has no source lists')
bad('one suite gone', without('trixie-backports_'), 'trixie-backports: no signed list')
bad('one list gone', without('security_main_source_Sources'), 'trixie-security main/source/Sources is missing')
TRIXIE = '/var/lib/apt/lists/deb.debian.org_debian_dists_trixie_'


def edit(path, old, new):
    def change(world):
        assert old in world.files[path]
        world.files[path] = world.files[path].replace(old, new)
    return change


bad('a changed translation', edit(TRIXIE + 'main_i18n_Translation-en', b'hello', b'jello'), "trixie: .*_main_i18n_Translation-en isn't the file Debian signed")
bad('a program in place of a list', put(TRIXIE + 'main_dep11_Components-amd64.yml.gz', ELF), "Components-amd64.yml.gz isn't the file Debian signed", 'Compiled programs', only=2)
for component in ('contrib', 'non-free-firmware'):
    for kind in ('source_Sources', 'binary-amd64_Packages'):
        bad(f'no {kind} of {component}', without(f'_{component}_{kind}$'), f'trixie {component}/{kind.replace("_", "/")} is missing', only=None)
bad('a changed list', edit('/var/lib/apt/lists/deb.debian.org_debian_dists_trixie-backports_main_source_Sources', b'hello', b'jello'),
    "trixie-backports main/source/Sources isn't the file Debian signed")
for signature in (b'bad', b'none', b'good bad'):
    bad(f'signature: {signature}', edit('/var/lib/apt/lists/deb.debian.org_debian_dists_trixie-backports_InRelease', b'SIGNED good', b'SIGNED ' + signature),
        'has no good signature by Debian', 'trixie-backports: no signed list', only=2)
world = World()
edit(TRIXIE + 'InRelease', b'SIGNED good', b'SIGNED good none')(world)
good(world.run(), "one signature good, another by a key we don't have")
for suffix, pack in (('.gz', gzip.compress), ('.xz', lzma.compress)):
    world = World()
    world.files[TRIXIE + 'main_source_Sources' + suffix] = pack(world.files.pop(TRIXIE + 'main_source_Sources'))
    good(world.run(), f'lists kept as {suffix}')


def lz4(world):
    path = '/var/lib/apt/lists/deb.debian.org_debian_dists_trixie-backports_main_source_Sources'
    world.files[path + '.lz4'] = world.files.pop(path)


for suffix, pack in (('.xz', lzma.compress), ('.gz', gzip.compress)):
    def damaged(world, suffix=suffix, pack=pack):
        path = '/var/lib/apt/lists/deb.debian.org_debian_dists_trixie-backports_main_source_Sources'
        world.files[path + suffix] = pack(world.files.pop(path))[:-30]
    bad(f'a damaged list kept as {suffix}', damaged, 'trixie-backports main/source/Sources is damaged', '_main_source_Sources' + re.escape(suffix), only=2)
bad('lists kept as .lz4', lz4, 'compressed in a way this tool cannot read')


# An update released during the build.
LATE_DEBS = {'hello': deb(binary('hello', '1.0-1+deb13u1'), {'/usr/bin/hello': ELF + b'newer'}),
             'grub-late': deb(binary('grub-late', '5-1'))}


def newer(world):
    """The image has it and its .deb is in the cache; the lists in the image don't."""
    for name in [path for path in world.files if path.startswith('/var/lib/dpkg/info/hello.')]:
        del world.files[name]
    world.status = [one for one in world.status if 'Package: hello\n' not in one]
    for path in ('/usr/share/doc/a b\\c "d"', '/usr/share/doc/two\nlines', '/usr/share/doc/gr\u00fcn'):
        del world.files[path]
    world.package('hello', '1.0-1+deb13u1', {'/usr/bin/hello': ELF + b'newer'}, signed=False)
    world.files['/var/lib/dpkg/info/hello.md5sums'] = made_up.md5sums({'/usr/bin/hello': ELF + b'newer'})
    world.cache['packages.chroot/hello_1.0-1+deb13u1_amd64.deb'] = LATE_DEBS['hello']
    world.log = world.log.replace('Unpacking hello (1.0-1) over (1.0-0) ...\n', 'Unpacking grub-late (5-1) ...\n')


LATE = dict(SOURCES, **{'trixie-updates': [('hello', '1.0-1+deb13u1'), ('grub-late', '5-1')]})
LATE_BINARIES = {'trixie-updates': [listed(binary('hello', '1.0-1+deb13u1'), LATE_DEBS['hello']), listed(binary('grub-late', '5-1'), LATE_DEBS['grub-late'])]}


def served(made, root):
    return {f'{root}/dists/{name}': data for name, data in made.items()}


bad('released during the build, nowhere to be found', newer, r'hello 1\.0-1\+deb13u1 \(amd64\), installed: ' + FOREIGN,
    'grub-late 5-1, unpacked for the boot files', 'http://.*not there', only=2)
world = World()
newer(world)
def on_servers(made, root):
    return dict(served(made, root), **{f'{root}/pool/grub-late_5-1_amd64.deb': LATE_DEBS['grub-late']})


world.server = on_servers(lists(LATE, LATE_BINARIES, ['trixie-updates']), '/debian')
if good(world.run(), "an update found on Debian's servers"):
    found = {one['name']: one['list'] for one in world.manifest['sources']}
    if found['hello'] != world.url + '/debian' or found['grub-late'] != world.url + '/debian' or found['foo'] != 'image':
        fail(f'where they were found: {found}')
    if not re.search(r'released during the build.*\n.*grub-late 5-1', world.out):
        fail('sources from outside the image must be mentioned')
# In the other parts of Debian too.
for component, name in (('contrib', 'contributed'), ('non-free-firmware', 'blobs')):
    world = World()
    world.files.update(in_image(lists(world.sources, world.binaries, other=dict(world.other, **{component: []}))))
    world.server = served(lists(world.sources, world.binaries, ['trixie'], other=world.other), '/debian')
    if good(world.run(), f'an update of {component} on the servers'):
        if {one['name']: one['list'] for one in world.manifest['sources']}[name] != world.url + '/debian':
            fail(f'{name} must be found in {component} on the servers')
# Gone from the servers already, but on snapshot: at the time it first saw the files.
world = World()
newer(world)
then = '/snapshot/archive/debian/20270115T083000Z'
world.server = on_servers(lists({'trixie-proposed-updates': LATE['trixie-updates']},
                            {'trixie-proposed-updates': LATE_BINARIES['trixie-updates']}, ['trixie-proposed-updates']), then)
seen = {'archive_name': 'debian', 'first_seen': '20270115T083000Z'}
world.server['/snapshot/mr/package/hello/1.0-1%2Bdeb13u1/srcfiles?fileinfo=1'] = json.dumps({'fileinfo': {
    'aa': [dict(seen, name='hello_1.0-1+deb13u1.dsc')],
    'bb': [dict(seen, name='hello_1.0.orig.tar.xz', first_seen='20200101T000000Z')],
    'cc': [dict(seen, name='hello.dsc', archive_name='debian-ports', first_seen='20270116T000000Z')]}}).encode()
world.server['/snapshot/mr/binary/hello/1.0-1%2Bdeb13u1/binfiles?fileinfo=1'] = json.dumps({'fileinfo': {
    'aa': [dict(seen, name='hello_1.0-1+deb13u1_amd64.deb')]}}).encode()
world.server['/snapshot/mr/binary/grub-late/5-1/binfiles?fileinfo=1'] = json.dumps({'fileinfo': {
    'aa': [dict(seen, name='grub-late_5-1_amd64.deb')],
    'bb': [dict(seen, name='grub-late_5-1_arm64.deb', first_seen='20270114T000000Z')]}}).encode()
snapshot = copy.copy(world.server)
if good(world.run(), 'an update found on snapshot'):
    if any('2020' in path or 'debian-ports' in path or '20270114' in path for path in world.asked):
        fail(f'asked snapshot for times that say nothing: {world.asked}')


def forged(world):
    newer(world)
    world.server = dict(snapshot)
    world.server[then + '/dists/trixie-proposed-updates/InRelease'] = snapshot[
        then + '/dists/trixie-proposed-updates/InRelease'].replace(b'SIGNED good', b'SIGNED bad')


bad('a forged list on snapshot', forged, 'hello 1.0-1', 'has no good signature', only=2)


def swapped(world):
    newer(world)
    world.server = dict(snapshot)
    world.server[then + '/dists/trixie-proposed-updates/main/source/Sources.xz'] = lzma.compress(
        source('hello', '1.0-1+deb13u1').encode())


bad('a changed list on snapshot', swapped, "isn't the file Debian signed", 'hello 1.0-1.deb13u1, needed by hello', 'grub-late 5-1, needed', only=2)


def offline(world):
    newer(world)
    world.server, world.options = snapshot, ['--offline']


if bad('--offline', offline, 'hello 1.0-1', only=2).result().asked:
    fail('--offline still asked')


def many(world):
    for number in range(30):
        world.package(f'own{number}', '1', {}, signed=False)


if bad('a whole foreign archive', many, r'own7 1 \(amd64\), installed', "servers weren't asked", only=30).result().asked:
    fail("Debian's servers were asked for 30 packages")


# Servers that fail: the report still comes, in time, and says so.
UPDATES = '/debian/dists/trixie-updates/'


def failing(answer, wait, seconds, then=None):
    def change(world):
        newer(world)
        world.server = dict(on_servers(lists(LATE, LATE_BINARIES, ['trixie-updates']), '/debian'), **{UPDATES + 'InRelease': answer})
        world.options = ['--answer-seconds', str(wait), '--network-seconds', str(seconds)]
    return change


for what, answer, wait, seconds, words in (
        ('cuts its answers short', ('cut',), 5, 60, '127.0.0.1:.* gave no complete answer'),
        ('answers with an error', ('error',), 5, 60, '127.0.0.1:.* gave no complete answer'),
        ('hangs', ('hang',), 1, 60, "127.0.0.1:.* couldn't be reached"),
        ('trickles', ('trickle',), 5, 2, "127.0.0.1:.* couldn't be reached")):
    world = bad(f'a server that {what}', failing(answer, wait, seconds), 'hello 1.0-1.deb13u1 .amd64., installed: .* .perhaps released during the build, but ' + words, only=2).result()
    if world.seconds > 25:
        fail(f'a server that {what} took {world.seconds:.0f} s')
    if answer in (('hang',), ('trickle',)) and len(world.asked) != 1:
        fail(f'a server that {what} was asked again: {world.asked}')
Server.released.set()


def unreachable(world):
    newer(world)
    # Later options win: nobody listens on port 1.
    world.options = ['--mirror', 'http://127.0.0.1:1', '--snapshot', world.url + '/snapshot', '--network-seconds', '30']
    world.server = snapshot


world = World()
unreachable(world)
if good(world.run(), 'one server down, the other has it') and '127.0.0.1:1/' not in world.out:
    fail('a server that is down must be mentioned')

# The boot files' packages.
def log(old, new):
    def change(world):
        assert old in world.log
        world.log = world.log.replace(old, new)
    return change


bad('no boot packages in the log', lambda w: setattr(w, 'log', 'nothing\n'), 'names no package unpacked',
    'isolinux/isolinux.bin comes from syslinux', 'EFI/boot/bootx64.efi comes from shim, ',
    r"tar\.mod .*not a file of grub2's packages", r"bootia32\.efi .*the package with GRUB's i386-efi modules isn't at hand", only=8)
bad('syslinux not in the log', log('Unpacking isolinux (3:6.04-1) ...\n', ''), 'isolinux/isolinux.bin comes from syslinux')
bad('an unknown boot package', log('isolinux (3:6.04-1)', 'isolinux (3:6.04-2)'), 'isolinux 3:6.04-2, unpacked for the boot files',
    'isolinux.bin comes from syslinux', only=2)
bad('another program on the ISO', on_iso('tools/setup.exe', b'MZ'), r'tools/setup\.exe \(2 bytes\)')
bad('a second system on the ISO', on_iso('live/extra.squashfs', b'hsqs'), r'live/extra\.squashfs')
bad('a program among the boot files', on_iso('isolinux/extra.com', b'MZ'), r'isolinux/extra\.com')

bad('a program called a setting', on_iso('isolinux/live.cfg', b'MZ program'), r'isolinux/live\.cfg \(10 bytes\): not plain text')
bad('a program among the notes', on_iso('.disk/info', ELF), r'\.disk/info .*not plain text')
bad('a changed boot module', on_iso('boot/grub/x86_64-efi/tar.mod', ELF + b'mine'), "tar.mod .*not a file of grub2's packages")
bad('a changed isolinux', on_iso('isolinux/isolinux.bin', boot_table(BIOS + b'more')), "isolinux.bin .*not isolinux's isolinux.bin")
bad('something else in the boot table', on_iso('isolinux/isolinux.bin', boot_table(BIOS)[:30] + b'hidden' + boot_table(BIOS)[36:]), 'isolinux.bin .*its boot table holds something else')
bad('other first bytes on the ISO', lambda w: setattr(w, 'start', b'other' + MBR[5:]), "the ISO's first bytes aren't isolinux's isohdpfx.bin")
world = World()
world.start = b'ER\x08\0\0\0\x90\x90' + bytes(24) + MBR[32:]
good(world.run(), "first bytes with xorriso's mark for old Macs")
bad('a changed font', on_iso('boot/grub/unicode.pf2', b'mine'), "unicode.pf2 .*not a file of grub2's packages")
bad('another EFI loader', on_iso('EFI/boot/bootx64.efi', b'MZ mine'), "bootx64.efi .*not a file of shim-signed or shim's packages",
    r'efi\.img .*its efi/boot/bootx64\.efi: ', only=2)


def on_disk(**changes):
    disk = {path: data for path, data in {**DISK, **{key.replace('__', '/').replace('_', '.'): data for key, data in changes.items()}}.items() if data is not None}
    return on_iso('boot/grub/efi.img', fat(disk))


bad('another loader on the EFI disk', on_disk(EFI__BOOT__GRUBX64_EFI=b'MZ mine'), r'boot/grub/efi\.img .*its efi/boot/grubx64\.efi: nothing accounts for it')
bad('one loader more on the EFI disk', on_disk(EFI__BOOT__EXTRA_EFI=b'MZ mine'), r'its efi/boot/extra\.efi: nothing accounts for it')
bad('another start script on the EFI disk', on_disk(BOOT__GRUB__GRUB_CFG=b'echo mine'), r'its boot/grub/grub\.cfg: nothing accounts for it')
bad('the loaders in no file system', on_iso('boot/grub/efi.img', b'fat' + SHIM + b'...' + GRUB), 'cannot read its FAT file system')
bad('an EFI disk cut short', on_iso('boot/grub/efi.img', fat(DISK)[:5000]), 'cannot read its FAT file system')
bad('an empty EFI disk', on_iso('boot/grub/efi.img', fat({})), 'it holds no loader')
bad("another GRUB on live-build's small disk", on_iso('efi.img', fat({'EFI/BOOT/BOOTX64.EFI': CORE['x64'] + b'mine'})),
    r"efi\.img .*its efi/boot/bootx64\.efi: not what grub-mkimage makes")
bad('another 32-bit loader', on_iso('EFI/boot/bootia32.efi', CORE['ia32'] + b'mine'), "bootia32.efi .*not what grub-mkimage makes of the package's modules")
bad('another 32-bit loader on the EFI disk', on_disk(EFI__BOOT__BOOTIA32_EFI=CORE['ia32'] + b'mine'), r'efi\.img .*its efi/boot/bootia32\.efi: not what grub-mkimage makes')
bad('another start script in a loader', lambda w: (on_iso('EFI/boot/bootia32.efi', CORE['ia32'].replace(b'/.disk/info', b'/.disk/mine'))(w),
                                                   on_disk(EFI__BOOT__BOOTIA32_EFI=None)(w)), "bootia32.efi .*its start script isn't live-build's")
bad('modules GRUB cannot make an image of', lambda w: w.env.update(NOMAKE='1'), 'bootia32.efi .*it cannot be made again to compare', only=None)
bad('another network loader', on_iso('bootnetx64.efi', CORE['x64']), 'bootnetx64.efi .*not what grub-mkimage makes')
bad('a changed package in pool/', on_iso('pool/main/s/shim/shim-signed_1.51_amd64.deb', deb(binary('shim-signed', '1.51+16.1-2', 'Source: shim-signed (1.51)\n'), {'/x': b'x'})),
    'shim-signed 1.51.16.1-2 .*another file than the one Debian signed')


# Without live-build's cache, or with a changed one, the packages come from Debian's servers.
def broken(world):
    world.cache = {name: deb(binary('x', '1'), {'/x': b'x'}) for name in world.cache}


for what, change in (('gone', lambda w: w.cache.clear()), ('changed', broken), ('damaged', lambda w: w.cache.update({name: b'!<arch>\nno' for name in w.cache}))):
    world = World()
    world.server = pool_of(world)
    change(world)
    if good(world.run(), f"live-build's cache {what}") and not any('/pool/grub-efi-amd64-bin' in path for path in world.asked):
        fail(f'cache {what}: the packages were not fetched')


world = World()
world.server = {path.replace('/debian/', '/snapshot/archive/debian/20270110T000000Z/'): data for path, data in pool_of(world).items()}
world.server['/snapshot/mr/binary/hello/1.0-1/binfiles?fileinfo=1'] = json.dumps({'fileinfo': {
    'aa': [{'archive_name': 'debian', 'first_seen': '20270110T000000Z', 'name': 'hello_1.0-1_amd64.deb'}]}}).encode()
del world.cache['packages.chroot/hello_1.0-1_amd64.deb']
good(world.run(), 'a package that only snapshot still has')


def module_changed(world):
    del world.cache['packages.binary/grub-efi-amd64-bin_2.12-9_amd64.deb']
    world.iso['boot/grub/x86_64-efi/tar.mod'] = ELF + b'mine'


bad('a changed module, its package only on the servers', lambda w: (w.server.update(pool_of(w)), module_changed(w)), "tar.mod .*not a file of grub2's packages")
bad('a changed module, its package nowhere', module_changed, r"couldn't be compared with the original.*\n +grub-efi-amd64-bin 2\.12-9\n", r'x86_64-efi/tar\.mod', only=5)
bad('another .deb on the servers', lambda w: (w.server.update({path: b'other' for path in pool_of(w)}), w.cache.pop('packages.chroot/hello_1.0-1_amd64.deb')),
    r"couldn't be compared.*\n +hello 1\.0-1\n")
bad('no package at hand, offline', lambda w: (w.server.update(pool_of(w)), w.cache.clear(), w.options.append('--offline')), r"couldn't be compared.*", 'rusty 0.1-1', only=None)
world = World()
world.log += '[2027-01-15 10:03:00] lb binary_memtest \nUnpacking hello (1.0-1) ...\n[2027-01-15 10:03:00] lb binary_disk \n'
world.log = world.log.replace('Unpacking hello (1.0-1) over (1.0-0) ...\n', '')
if good(world.run(), 'a package for the memory test') and ('boot', 'hello') not in [(one['place'], one['name']) for one in world.manifest['packages']]:
    fail('packages of binary_memtest must count')

# What only looks like text, a picture or a list.
SECRET = tarball({'tool': ELF}, 'xz')
for name, data in (('isolinux/live.cfg', SECRET), ('boot/grub/grub.cfg', b'hsqs a file system'), ('.disk/info', b'#!/bin/sh\necho\n'), ('sha256sum.txt', gzip.compress(ELF)),
                   ('live/filesystem.size', b'\xff\xfe'), ('dists/trixie/Release', b'x\0' + ELF)):
    bad(f'{name} with something else in it', on_iso(name, data), re.escape(name) + r' .*: not plain text')
for what, data in (('no picture', b'text'), ('something after the picture', made_up.PICTURE + ELF), ('a picture cut short', made_up.PICTURE[:-4]),
                   ('a damaged picture', made_up.PICTURE.replace(b'IDATx', b'IDATy'))):
    bad(what, on_iso('isolinux/splash.png', data), r'isolinux/splash\.png .*: not a PNG picture, or more than that')
for what, data in (('no catalog', b'text'), ('a program in the boot catalog', made_up.CATALOG[:200] + ELF + made_up.CATALOG[200 + len(ELF):]),
                   ('a wrong sum in the boot catalog', made_up.CATALOG[:4] + b'x' + made_up.CATALOG[5:])):
    bad(what, on_iso('isolinux/boot.cat', data), r'isolinux/boot\.cat .*: not a boot catalog')
bad('another packed list', on_iso('dists/trixie/main/binary-amd64/Packages.gz', gzip.compress(ELF)), r'Packages\.gz .*: not the same as the list beside it')
bad('a packed list alone', on_iso('dists/trixie/main/x.gz', gzip.compress(b'x')), r'x\.gz .*: not the same as the list beside it')
bad('a program beside the initrd', on_iso('live/initrd-extra/tool', ELF), r'live/initrd-extra/tool \(')
bad('a program in a folder of kernels', on_iso('live/vmlinuz.d/tool', ELF), r'live/vmlinuz\.d/tool \(')
bad('a link on the ISO', on_iso('isolinux/more.cfg', ('link', 'live.cfg')), r'isolinux/more\.cfg \(')
bad("a wrong checksum in isolinux's boot table", on_iso('isolinux/isolinux.bin', boot_table(BIOS)[:20] + b'\1\2\3\4' + boot_table(BIOS)[24:]), 'its boot table holds something else')
bad('a file called the name of the EFI disk', on_iso('boot/grub/efi.img', fat(DISK, hide='BOOTIA32.EFI')), 'bootia32.efi is marked as the name of the disk')
bad('one name twice on the EFI disk', on_iso('boot/grub/efi.img', fat(DISK, twice='BOOTX64.EFI')), 'bootx64.efi is there twice')

# The kernel.
bad('another kernel', lambda w: w.iso.update({'live/vmlinuz': b'MZ other'}), "live/vmlinuz is not the system's own")
bad('another initrd', lambda w: w.iso.update({'live/initrd.img': initrd({})}), "live/initrd.img is not the system's own")
bad('a kernel under the wrong version', lambda w: w.iso.update({'live/vmlinuz-6.2': KERNEL}), 'live/vmlinuz-6.2 is not')
bad('no kernel', lambda w: [w.iso.pop(name) for name in ('live/vmlinuz', 'live/vmlinuz-6.1')], 'no live/vmlinuz')


def own_kernel(world):
    world.files['/boot/vmlinuz-9'] = b'MZ mine'
    world.iso['live/vmlinuz'] = b'MZ mine'


bad('a kernel from no package', own_kernel, 'live/vmlinuz: no installed package owns /boot/vmlinuz-9', r'Compiled programs.*\n +/boot/vmlinuz-9', only=2)

# What is in the initrd, the same on the ISO and in the system.
def inside(more=None, **options):
    return lambda world: world.initrd(dict(INSIDE, **(more or {})), **options)


NOT_OURS = r"the initrd that aren't the system's.*\n +"
bad('a program only in the initrd', inside({'bin/fixture-only-helper': ELF + b'helper'}), NOT_OURS + r'/bin/fixture-only-helper \(\d+ bytes\)')
bad('an older program in the initrd', inside({'usr/bin/dpkg': ELF + b'dpkg 0.9'}), NOT_OURS + '/usr/bin/dpkg ', '/usr/bin/dpkg-too', only=2)
bad('an older driver in the initrd', inside({'usr/lib/modules/6.1/a.ko': b'packed'}), NOT_OURS + r'/usr/lib/modules/6\.1/a\.ko')
bad('firmware only in the initrd', inside({'usr/lib/firmware/x.fw': b'only here'}), NOT_OURS + r'/usr/lib/firmware/x\.fw')
bad('a script only in the initrd', inside({'scripts/mine': b'#!/bin/sh\nonly here\n'}), NOT_OURS + '/scripts/mine')
bad('a command in the list of scripts', inside({'scripts/init-top/ORDER': b'/scripts/init-top/udev "$@"\nrm -r /x\n'}), NOT_OURS + '/scripts/init-top/ORDER')
bad('a program in the first archive', inside(early=dict(EARLY, helper=ELF)), NOT_OURS + '/helper')
bad('other AMD updates', inside(early=dict(EARLY, **{'kernel/x86/microcode/AuthenticAMD.bin': b'amd aother'})), NOT_OURS + '/kernel/x86/microcode/AuthenticAMD.bin')
bad('other Intel updates', inside(early=dict(EARLY, **{'kernel/x86/microcode/GenuineIntel.bin': struct.pack('<12I', 1, 9, 9, 4, 5, 6, 7, 0, 64, 0, 0, 0) + b'x' * 16})),
    NOT_OURS + '/kernel/x86/microcode/GenuineIntel.bin')
bad('an initrd packed in another way', inside(pack=lambda data: b'\x04\x22\x4d\x18' + data), 'packed in a way this tool cannot read')
bad('a damaged initrd', inside(pack=lambda data: gzip.compress(data)[:-20]), 'initrd is damaged')
bad('an initrd cut short', inside(pack=lambda data: gzip.compress(data[:600])), 'initrd is damaged')
bad('an archive after the last one', inside(pack=lambda data: gzip.compress(data + cpio({'late': ELF}))), NOT_OURS + '/late')
bad('an archive behind the compressed one', inside(pack=lambda data: gzip.compress(data) + gzip.compress(cpio({'late': ELF}))), NOT_OURS + '/late')
bad('something behind the xz archive', inside(pack=lambda data: lzma.compress(data) + ELF), 'initrd is damaged|cannot read')
bad('an archive behind the xz archive', inside(pack=lambda data: lzma.compress(data) + lzma.compress(cpio({'late': ELF}))), NOT_OURS + '/late')
bad('an altered script without a first line', inside({'scripts/functions': b'panic() { :; }\n'}), NOT_OURS + '/scripts/functions')
bad('a setting nobody writes', inside({'conf/conf.d/mine': b'x=1\n'}), NOT_OURS + '/conf/conf.d/mine')
for name, data in (('etc/nsswitch.conf', b'hosts: evil\n'), ('conf/arch.conf', b'DPKG_ARCH=amd64\nevil\n'), ('etc/ld.so.cache', b'other'),
                   ('usr/lib/modules/6.1/modules.dep', b'#!/bin/sh\nevil\n'), ('usr/lib/modules/6.1/modules.evil', b'evil')):
    bad(f'another {name}', inside({name: data}), NOT_OURS + '/' + re.escape(name))
bad('a program under a second name', inside({'bin/a': ELF + b'only here', 'bin/b': ('hard', 'bin/a')}), NOT_OURS + '/bin/a ', NOT_OURS.replace('.*\\n +', '') + r'(.*\n)* +/bin/b ', only=2)
bad('a program in an archive with sums', lambda w: w.initrd(INSIDE, pack=lambda data: gzip.compress(cpio({'late': ELF}, magic=b'070702') + data)), NOT_OURS + '/late')
world = World()
world.initrd(INSIDE, pack=lambda data: lzma.compress(data) + bytes(8) + lzma.compress(cpio({'etc/nsswitch.conf': b'hosts: files dns\n'})) + bytes(4))
good(world.run(), 'two archives packed with xz')
if not all(line in world.out for line in NOT_CHECKED):
    fail(f'a clean report must say what the check cannot see:\n{world.out}')
for what, name, contents in (('a program', 'usr/lib/modules/6.1/modules.dep.bin', ELF + b'evil'),
                             ('an archive', 'usr/lib/modules/6.1/modules.alias', b'\xfd7zXZ\0evil')):
    bad(f"{what} under the name of depmod's list", inside({name: contents}), NOT_OURS + '/' + name.replace('.', r'\.'))
bad('a folder called like an initrd', put('/boot/initrd.d/tool', ELF + b'mine'), '/boot/initrd.d/tool')
bad('a second initrd in the system', put('/boot/initrd.img-9', initrd(inside=dict(INSIDE, tool=ELF + b'only here'))), NOT_OURS + '/tool')
bad('something else called initrd', put('/boot/initrd.old', b'text'), '/boot/initrd.old: .*cannot read')
world = World()
world.initrd(INSIDE, pack=lzma.compress)
good(world.run(), 'an initrd packed with xz')
if any(os.access(os.path.join(folder, 'zstd'), os.X_OK) for folder in os.environ['PATH'].split(':')):
    zstd = lambda data: made_up.subprocess.run(['zstd', '-qc'], input=data, capture_output=True, check=True).stdout
    world = World()
    world.initrd(INSIDE, pack=zstd)
    good(world.run(), 'an initrd packed with zstd')
    bad('a program in an initrd packed with zstd', inside({'late': ELF}, pack=zstd), NOT_OURS + '/late')

# Which commit.
bad('another commit', lambda w: setattr(w, 'commit', 'd' * 40), f'built from {COMMIT}, not from dddd')
bad('a dirty checkout', lambda w: w.files.update({path: w.files[path].replace(BUILD.encode(), BUILD.encode() + b'-dirty')
                                                  for path in ('/usr/lib/os-release', '/usr/share/vesper/image.json')}),
    'its checkout had changes')
bad('fields of the wrong kind', put('/usr/share/vesper/image.json', b'{"build_id": 7, "commit": ["x"]}'), 'no usable /usr/share/vesper/image.json')
bad('a list for image.json', put('/usr/share/vesper/image.json', b'[1]'), 'no usable /usr/share/vesper/image.json')
bad('no commit', put('/usr/share/vesper/image.json', b'{"build_id": "0.1-unknown"}'), 'no usable /usr/share/vesper/image.json')
bad('os-release says something else', edit('/usr/lib/os-release', BUILD.encode(), b'0.1-other'), 'os-release has no BUILD_ID')


# Vesper's own packages.
def dist(old, new, name=None):
    """Change the files whose name has old, to other bytes or to nothing."""
    def change(world):
        names = [one for one in world.dist if old in one]
        assert names, old
        for one in names:
            world.dist.pop(one)
            if new is not None:
                world.dist[name or one] = new
    return change


def older(world):
    world.dist.clear()
    world.own('vesper-search', '0.2.0-1', {'vesper-search': {'/usr/bin/vesper-search': ELF + b'new'}}, installed=False)


SEARCH = {'/usr/bin/vesper-search': ELF + b'search', '/usr/share/vs/link': ('link', 'x')}


def built_as(files):
    """dist/ has a build of the same version with these files; the image has another one."""
    def change(world):
        world.dist.clear()
        world.own('vesper-search', OWN_VERSION, {'vesper-search': files}, RUST, installed=False)
    return change


def installed_too(path, data):
    """A file more in the installed package: dpkg knows it, the build in dist/ doesn't."""
    def change(world):
        world.files[path] = data
        world.files['/var/lib/dpkg/info/vesper-search.list'] += path.encode() + b'\n'
        world.files['/var/lib/dpkg/info/vesper-search.md5sums'] = made_up.md5sums(dict(SEARCH, **{path: data}))
    return change


def themes(world):
    world.own('vesper-themes', '2-1', {'vesper-icons': {'/usr/share/icons/v': b'v'}, 'vesper-cursors': {'/usr/share/icons/c': b'c'}},
              'Built-Using: glue (= 3-1)\nStatic-Built-Using: rust-a (= 1.0-2)\n')


bad('another version than built', older, r'vesper-search 0\.1\.0-2\+deb13: not built with a source package in dist/ \(versions there: 0\.2\.0-1\)', 'make deb')
bad('no build at all', lambda w: w.dist.clear(), 'versions there: none')
bad('the same version from other source', built_as(dict(SEARCH, **{'/usr/bin/vesper-search': ELF + b'other'})),
    r"differ from their package's own.*\n +/usr/bin/vesper-search", 'its md5sums differs', only=2)
bad('a build without the program', built_as({'/usr/share/vs/link': ('link', 'x')}), r'no package owns.*\n +/usr/bin/vesper-search',
    'vesper-search 0.1.0-2.deb13: lists /usr/bin/vesper-search, which its .deb does not have', only=None)
bad('a program more than the build has', installed_too('/usr/bin/extra-search-helper', ELF + b'extra'),
    r'no package owns.*\n +/usr/bin/extra-search-helper', 'lists /usr/bin/extra-search-helper, which its .deb does not have', 'its md5sums differs', only=3)
bad('a file of ours missing', lambda w: w.files.pop('/usr/share/vs/link'), 'vesper-search 0.1.0-2.deb13: /usr/share/vs/link is not in the image')
bad('another link in the package', lambda w: w.files.update({'/usr/share/vs/link': ('link', 'y')}), r"differ from their package's own.*\n +/usr/share/vs/link")
bad('a missing archive', dist('.orig.', None), r'vesper-search_0\.1\.0\.orig\.tar\.xz is missing')
bad('a changed archive', dist('.orig.', b'other'), r"orig\.tar\.xz isn't the file its checksum is for", 'orig.tar.xz: cannot read it', only=None)
bad('a changed .deb beside it', dist('vesper-search_0.1.0-2+deb13_amd64.deb', DEBS['pool/main/s/shim/shim-signed_1.51+16.1-2_amd64.deb'], f'vesper-search_{OWN_VERSION}_amd64.deb'), 'versions there: none')
bad('no .dsc', dist('.dsc', None), r'\.dsc is missing', '\\.dsc is for None', 'names no source archive', only=3)
bad('our program overwritten', put('/usr/bin/vesper-search', ELF + b'mine'), r"differ from their package's own.*\n +/usr/bin/vesper-search")
bad('one of several packages of ours differs', lambda w: (themes(w), w.files.update({'/usr/share/icons/c': b'x'})), r'/usr/share/icons/c \(vesper-cursors 2-1\)')
bad('our package without its source package', lambda w: (themes(w), dist('vesper-themes', None)(w)), 'vesper-cursors 2-1: not built', 'vesper-icons 2-1: not built', only=2)
world = World()
themes(world)
if good(world.run(), 'a second source package of ours'):
    if [(one['name'], one['needed_by']) for one in world.manifest['own_sources']] != [
            ('vesper-search', ['vesper-search']), ('vesper-themes', ['vesper-cursors', 'vesper-icons'])]:
        fail(f'own sources: {world.manifest["own_sources"]}')
    if 'vesper-icons' not in next(one for one in world.manifest['sources'] if one['name'] == 'glue')['needed_by']:
        fail('Built-Using of our own package')
    if {'name': 'rust-a', 'version': '1.0-2'} not in next(one for one in world.manifest['packages'] if one['name'] == 'vesper-icons')['built_using']:
        fail('Static-Built-Using of our own package is not in the manifest')
world = World()
world.iso['pool/main/v/v.deb'] = world.dist[f'vesper-search_{OWN_VERSION}_amd64.deb']
good(world.run(), 'our package in pool/')
bad('another build of ours in pool/', on_iso('pool/main/v/v.deb', deb(binary('vesper-search', OWN_VERSION), {'/x': b'x'})), 'v.deb is another file than in dist/')
# The Rust library inside our program: the .deb names its source, whatever dpkg's database says.
def search_as(version, extra):
    """vesper-search installed and built as this version, with these control fields."""
    def change(world):
        no_search(world)
        world.dist.clear()
        world.own('vesper-search', version, {'vesper-search': SEARCH}, extra)
    return change


def no_search(world):
    world.status = [one for one in world.status if 'vesper-search' not in one]
    for path in [path for path in world.files if 'vesper-search' in path or path == '/usr/share/vs/link']:
        del world.files[path]


bad("a Rust program that doesn't name Rust's source", search_as('0.1.0-3+deb13', ''), "0.1.0-3.deb13 holds a Rust program but doesn't name the source")
bad('a Rust program that names another source', search_as('0.1.0-3+deb13', 'Static-Built-Using: glue (= 3-1)\n'), "holds a Rust program but doesn't name the source")
bad('a version of Rust that Debian does not have', search_as('0.1.0-3+deb13', 'Static-Built-Using: rustc (= 1.85.1+dfsg1-1)\n'), r'rustc 1\.85\.1\+dfsg1-1, needed by vesper-search')
bad('the last version without the field', search_as('0.1.0-1+deb13', ''), "0.1.0-1.deb13 holds a Rust program but doesn't name the source")
world = World()
world.iso['pool/main/v/dbg.deb'] = world.dist[f'vesper-search-dbgsym_{OWN_VERSION}_amd64.deb']
good(world.run(), 'our debug symbols in pool/')
bad('a package called ours that is not', lambda w: w.package('vesper-extra', '1', {'/usr/share/extra': b'x'}, signed=False), r'vesper-extra 1 \(amd64\), installed: ' + FOREIGN)


# The source packages hold what the ISO's commit does.
def committed(path, data):
    """The commit has other bytes there than dist/ was built from, or none."""
    def change(world):
        if data is None:
            del world.repo[path]
        else:
            world.repo[path] = data
    return change


OTHER_CODE = r"vesper-search_0\.1\.0.*isn't this commit's code: 1 files differ, for example "
bad('another Cargo.lock in the commit', committed('src/vesper-search/Cargo.lock', LOCK.replace(b'5.1.0', b'5.2.0')), OTHER_CODE + 'Cargo.lock', 'zbus-5.1.0 is not in Cargo.lock', 'zbus-5.2.0 is missing', only=3)
bad('a file the source archive lacks', committed('src/vesper-search/main.rs', b'new'), OTHER_CODE + 'main.rs')
bad('other packaging in the commit', committed('src/vesper-search/debian/rules', b'new'), OTHER_CODE + 'debian/rules')
bad('packaging the source package lacks', committed('src/vesper-search/debian/postinst', b'new'), OTHER_CODE + 'debian/postinst')
bad('a file only the source archive has', committed('LICENSE', None), OTHER_CODE + 'LICENSE')


def crates_with(change):
    """dist/ has these crates in place of cargo's."""
    def build(world):
        world.crates = made_up.vendor(LOCK)
        change(world.crates)
        again(world)
    return build


def again(world, **options):
    world.dist.clear()
    world.own('vesper-search', OWN_VERSION, {'vesper-search': SEARCH}, RUST, installed=False, **options)


ZBUS, SUMS = 'vendor/zbus-5.1.0/', 'vendor/zbus-5.1.0/.cargo-checksum.json'
VENDOR = r'vesper-search_0\.1\.0\.orig-vendor\.tar\.xz: '
bad('another version of a crate', crates_with(lambda c: c.update({SUMS: c[SUMS].replace(b'ab' * 32, b'cd' * 32)})), VENDOR + "zbus-5.1.0 isn't the one in Cargo.lock")
bad('a changed file in a crate', crates_with(lambda c: c.update({ZBUS + 'src/lib.rs': b'evil'})), VENDOR + "zbus-5.1.0's files aren't those")
bad('a file more in a crate', crates_with(lambda c: c.update({ZBUS + 'build.rs': b'evil'})), VENDOR + "zbus-5.1.0's files aren't those")
bad('a file less in a crate', crates_with(lambda c: c.pop(ZBUS + 'src/lib.rs')), VENDOR + "zbus-5.1.0's files aren't those")
bad('a link in a crate', crates_with(lambda c: c.update({ZBUS + 'src/more.rs': ('link', 'lib.rs')})), VENDOR + "zbus-5.1.0's files aren't those")
bad('a crate more', crates_with(lambda c: c.update({'vendor/evil-1/src/lib.rs': b'evil'})), VENDOR + 'evil-1 is not in Cargo.lock')
bad('a second folder beside the crates', crates_with(lambda c: c.update({'evil/zbus-5.1.0/src/lib.rs': b'evil'})), VENDOR[:-2] + ' has 2 folders at the top')
bad('no crates', crates_with(lambda c: (c.clear(), c.update({'vendor': None}))), VENDOR + 'zbus-5.1.0 is missing')
bad('a crate without its list', crates_with(lambda c: c.pop(SUMS)), VENDOR + 'zbus-5.1.0 has no usable .cargo-checksum.json')
bad('crates that are no list', crates_with(lambda c: c.update({SUMS: b'[]'})), VENDOR + 'zbus-5.1.0 has no usable .cargo-checksum.json')
bad('no archive of the crates', lambda w: again(w, leave_out='.orig-vendor.'), 'its source package has 0 .orig-vendor.tar archives, not one')
bad('no packaging', lambda w: again(w, leave_out='.debian.'), 'its source package has 0 .debian.tar archives, not one')
bad('an archive of another kind', lambda w: again(w, more={'vesper-search_0.1.0.orig-extra.tar.xz': SECRET}), r'orig-extra\.tar\.xz: this tool does not know what belongs in it')
bad('a source package in one piece', lambda w: again(w, more={f'vesper-search_{OWN_VERSION}.tar.xz': SECRET}, leave_out='.orig.'),
    r'deb13\.tar\.xz: this tool does not know', 'has 0 .orig.tar archives', only=2)
bad('damaged crates', lambda w: again(w, damage='.orig-vendor.'), 'orig-vendor.tar.xz: cannot read it')
bad('crates nobody asked for', lambda w: w.own('vesper-themes', '2-1', {'vesper-icons': {'/usr/share/icons/v': b'v'}}, more={'vesper-themes_2.orig-vendor.tar.xz': SECRET}),
    'orig-vendor.tar.xz: this tool does not know')
bad('a link in the source archive', lambda w: again(w, extra_code={'tool': ('link', '/usr/bin/x')}), OTHER_CODE + 'tool')


def again_as_other(world):
    for name in [name for name in world.dist if name.startswith('vesper-icons_')]:
        old, new = world.dist[name], deb(binary('vesper-icons', '2-1', 'Source: elsewhere\n'), {'/usr/share/icons/v': b'v'})
        world.dist[name] = new
        for changes in [other for other in world.dist if other.endswith('.changes')]:
            world.dist[changes] = world.dist[changes].replace(f'{sha(old)} {len(old)}'.encode(), f'{sha(new)} {len(new)}'.encode())


bad('our .deb naming another source', lambda w: (themes(w), again_as_other(w)), 'vesper-icons 2-1 says its source is elsewhere 2-1, not vesper-themes 2-1', only=None)


# A second Rust program, and one whose Cargo.lock is deeper down (a workspace).
OTHER_LOCK = LOCK.replace(b'vesper-search', b'other').replace(b'zbus', b'serde').replace(b'ab' * 32, b'cd' * 32)
for what, top in (('a second Rust program', ''), ('a workspace', 'rust/')):
    world = World()
    world.own('vesper-other', '1-1', {'vesper-other': {'/usr/bin/other': ELF + b'other'}}, RUST,
              code={top + 'Cargo.lock': OTHER_LOCK, top + 'Cargo.toml': b'[package]\nname = "other"\n'})
    if good(world.run(), what) and [(one['name'], one['needed_by']) for one in world.manifest['crates']] != [('serde', ['vesper-other']), ('zbus', ['vesper-search'])]:
        fail(f'{what}: {world.manifest["crates"]}')
bad('a Rust program without a Cargo.lock', lambda w: w.own('vesper-other', '1-1', {'vesper-other': {'/usr/bin/other': ELF + b'other'}}, RUST, code={'Cargo.toml': b'[package]\nname = "other"\n'}),
    'src/vesper-other has no Cargo.lock')
bad('a second Rust program without the source of its library', lambda w: w.own('vesper-other', '1-1', {'vesper-other': {'/usr/bin/other': ELF + b'other'}},
    code={'rust/Cargo.lock': OTHER_LOCK, 'rust/Cargo.toml': b'[package]\nname = "other"\n'}), "vesper-other 1-1 holds a Rust program but doesn't name")
bad('a crate from a folder of ours', lambda w: w.own('vesper-other', '1-1', {'vesper-other': {'/usr/share/other': b'o'}},
    code={'Cargo.lock': OTHER_LOCK + b'[[package]]\nname = "stray"\nversion = "1"\n', 'Cargo.toml': b'[package]\nname = "other"\n'}), 'stray 1 is a crate from a folder outside src/vesper-other')


def somebody_elses(archive):
    return lambda world: world.own('vesper-icons', '2-1', {'vesper-icons': {'/usr/share/icons/i.svg': b'<svg/>'}}, upstream_archive=archive)


world = World()
somebody_elses(made_up.UPSTREAM)(world)
if good(world.run(), "a package of somebody else's archive, pinned") and {'name': 'vesper-icons_2.orig.tar.xz', 'size': len(made_up.UPSTREAM), 'sha256': sha(made_up.UPSTREAM)} not in \
        next(one for one in world.manifest['own_sources'] if one['name'] == 'vesper-icons')['files']:
    fail("the pinned archive is not in the manifest")
bad("a package of somebody else's archive, another one than pinned", somebody_elses(tarball({'icons-2/icon.svg': b'other'}, 'gz')),
    r"vesper-icons_2\.orig\.tar\.xz isn't an archive that a tools/build/fetch-\*\.sh of this commit pins, and src/vesper-icons has no source for what the package installs, for example /usr/share/icons/i\.svg")


# A package that only names others has no code: its archive holds the license, and nothing more.
def names_others(**kind):
    return lambda world: world.own('vesper-desktop', '1-1', {'vesper-desktop': {'/usr/share/doc/vesper-desktop/copyright': b'free'}}, code={}, **kind)


world = World()
names_others()(world)
good(world.run(), 'a package without code of its own')
bad('a package without code of its own, with a stray file', names_others(extra_code={'run': b'#!/bin/sh\n'}),
    r"vesper-desktop_1\.orig\.tar\.xz isn't an archive .* for example run")
bad('the same with another license', names_others(extra_code={'LICENSE': b'not free'}), r"vesper-desktop_1\.orig\.tar\.xz isn't an archive .* for example LICENSE")
# Its program came from somewhere, and the archive doesn't say from where.
for what, archive in (('only the license', {'vesper-tool-1/LICENSE': b'free'}), ('nothing', {'vesper-tool-1': None})):
    bad(f'a program without code of its own, its archive has {what}', lambda w, archive=archive: w.own(
        'vesper-tool', '1-1', {'vesper-tool': {'/usr/bin/tool': ELF + b'tool'}}, upstream_archive=tarball(archive, 'xz')),
        r'src/vesper-tool has no source for what the package installs, for example /usr/bin/tool')
bad('a package without code of its own, its archive has nothing', lambda w: w.own('vesper-desktop', '1-1', {'vesper-desktop': {
    '/usr/share/doc/vesper-desktop/copyright': b'free'}}, upstream_archive=tarball({'vesper-desktop-1': None}, 'xz')), r'orig\.tar\.xz is empty')
for path in ('/etc/hosts', '../' * 30 + 'etc/hosts'):
    bad(f'a file of the computer that looks: {path}', names_others(extra_code={path: open('/etc/hosts', 'rb').read()}), r"isn't an archive .* for example")
bad('the same, damaged', names_others(damage='.orig.'), r'vesper-desktop_1\.orig\.tar\.xz: cannot read it')


world = World()
no_search(world)
if good(world.run(), 'an ISO without vesper-search') and not re.search("own packages this ISO doesn't have\n +vesper-search", world.out):
    fail('a package of ours that is not in the ISO must be mentioned')

# Files no package accounts for.
bad('an unowned program', put('/opt/thing/run', ELF), r'PROBLEM 1: Compiled programs.*\n +/opt/thing/run \(')
bad('an unowned library in a program folder', put('/usr/lib/libx.so', ELF), r'Compiled programs.*\n +/usr/lib/libx\.so')
bad('a left-over .deb', put('/var/cache/x', deb(binary('x', '1'))), r'Compiled programs or packages.*\n +/var/cache/x')
# Programs of any computer, by their first bytes.
for what, data in (("Windows' or EFI's", b'MZ mine'), ('a static library', b'!<arch>\nx.o/'), ('a thin library', b'!<thin>\n'), ("Java's", b'\xca\xfe\xba\xbe\0\0\0\x41'),
                   ("a Mac's", b'\xcf\xfa\xed\xfe'), ('WebAssembly', b'\0asm\1'), ("Android's", b'dex\n035')):
    bad(f'an unowned program: {what}', put('/usr/share/x/thing', data), r'Compiled programs.*\n +/usr/share/x/thing')
bad('another kernel in the system', put('/boot/vmlinuz-9', b'MZ mine'), r'Compiled programs.*\n +/boot/vmlinuz-9')
# And what could hold one.
for what, data in (('gz', gzip.compress(ELF)), ('tar.xz', SECRET), ('zstd', b'\x28\xb5\x2f\xfd' + ELF), ('bzip2', b'BZh9'), ('zip', b'PK\3\4'), ('7z', b'7z\xbc\xaf\x27\x1c'),
                   ('tar', tarball({'x': ELF}, '')), ('squashfs', b'hsqs'), ('cpio', cpio({'x': ELF})), ('an ISO', bytes(0x8001) + b'CD001'), ('ext4', bytes(1080) + b'\x53\xef'),
                   ('a disk', fat({}))):
    bad(f'an unowned archive: {what}', put('/usr/share/x/thing', data), r'and archives, that no package owns.*\n +/usr/share/x/thing')
world = World()
world.files['/var/log/packed.xz'] = SECRET
world.known += 'made /var/log/packed.xz a log\n'
good(world.run(), 'an archive somebody explained')
bad('a setting replaced by an archive', lambda w: (w.package('conf', '1', {'/etc/conf': b'a=1'}, 'Source: hello (1.0-1)\n', scripts={'conffiles': b'/etc/conf\n'}), put('/etc/conf', SECRET)(w)),
    r"differ from their package's own.*\n +/etc/conf")
bad('the archive they come in', lambda w: w.files.update(in_image(lists(w.sources, w.binaries, other=w.other, icons=True))),
    r'and archives, that no package owns.*\n +/var/lib/apt/lists/.*_main_dep11_icons-64x64\.tar\.gz')
bad('icons of other packages', put('/var/lib/swcatalog/icons/debian-trixie-main/64x64/x.png', made_up.PICTURE), r'/var/lib/swcatalog/icons/debian-trixie-main/64x64/x\.png', 'config/rootfs/excludes')
bad('a program the list tries to excuse', lambda w: (put('/usr/lib/made/a.cache', ELF)(w)), r'/usr/lib/made/a\.cache')
bad('unowned firmware', put('/usr/lib/firmware/b43/ucode5.fw', b'x'), r'Firmware that no package owns.*\n +/usr/lib/firmware/b43/ucode5\.fw')
world = World()
world.package('regdb', '1', {'/usr/lib/firmware/regulatory.db-debian': b'x'}, 'Source: hello (1.0-1)\n')
world.files['/usr/lib/firmware/regulatory.db'] = ('link', '/etc/alternatives/regulatory.db')
world.files['/etc/alternatives/regulatory.db'] = ('link', '/lib/firmware/regulatory.db-debian')
world.files['/usr/lib/firmware/nothing'] = ('link', 'gone')
good(world.run(), "a link to a package's firmware")
bad('a link to firmware kept elsewhere', lambda w: w.files.update({'/usr/lib/firmware/x.fw': ('link', '../../../var/x.fw'), '/var/x.fw': b'x'}), r'Firmware.*\n +/usr/lib/firmware/x\.fw')
# Compiled Python is code whose source nobody checked, also beside a package's .py file.
bad('compiled Python', lambda w: (w.package('pyt', '1', {'/usr/lib/python3/a.py': b'pass\n'}, 'Source: hello (1.0-1)\n'),
                                  put('/usr/lib/python3/__pycache__/a.cpython-313.pyc', b'compiled')(w)), r'and other code.*\n +/usr/lib/python3/__pycache__/a\.cpython-313\.pyc')
for path in ('/usr/share/plasma/plasmoids/org.mine/contents/ui/main.qml', '/tmp/tmp.x/Load.qml', *(f'/usr/share/x/code.{ending}' for ending in (
        'js', 'mjs', 'py', 'pyo', 'pl', 'pm', 'rb', 'lua', 'tcl', 'sh', 'jar', 'wasm', 'qmlc', 'jsc', 'so', 'ko', 'ko.xz', 'js.gz', 'py.zst'))):
    bad(f'code by its name, {path}', put(path, b'x'), r'and other code.*\n +' + re.escape(path))
bad('an unowned script', put('/usr/bin/fetch', b'#!/bin/sh\n'), r'Files in program folders.*\n +/usr/bin/fetch')
for folder in ('/usr/sbin', '/usr/libexec', '/usr/games', '/opt/thing', '/srv', '/usr/lib64'):
    bad(f'an unowned file in {folder}', put(folder + '/x.txt', b'x'), r'Files in program folders.*\n +' + folder + r'/x\.txt')
bad('an unowned script elsewhere', put('/etc/cron.daily/mine', b'#!/bin/sh\n'), r'Files in program folders, scripts.*\n +/etc/cron\.daily/mine')
DATABASE = r"dpkg's database doesn't fit the packages.*\n +"
bad('another installation script', put('/var/lib/dpkg/info/hello.postinst', b'#!/bin/sh\nmine\n'), DATABASE + r'hello 1\.0-1: its postinst differs from the \.deb')
bad('an installation script more', put('/var/lib/dpkg/info/hello.prerm', b'#!/bin/sh\n'), DATABASE + r'/var/lib/dpkg/info/hello\.prerm belongs to no installed package')
bad('an installation script of no package', put('/var/lib/dpkg/info/obsolete-example.postinst', b'#!/bin/sh\n'), DATABASE + r'/var/lib/dpkg/info/obsolete-example\.postinst')
bad('an installation script gone', lambda w: w.files.pop('/var/lib/dpkg/info/hello.postinst'), DATABASE + r'hello 1\.0-1: its postinst is missing')
bad('a list of files gone', lambda w: w.files.pop('/var/lib/dpkg/info/hello.list'), DATABASE + r'hello 1\.0-1: no list of its files')
bad('a file more in a list', edit('/var/lib/dpkg/info/hello.list', b'/.\n', b'/.\n/usr/share/x\n'), DATABASE + r'hello 1\.0-1: lists /usr/share/x, which')
bad('an unowned file in /usr/local', put('/usr/local/share/x', b'x'), '/usr/local/share/x')
bad('* stays within a folder', put('/usr/lib/made/deeper/x.cache', b'x'), 'deeper/x.cache')
bad('a file under an odd name', put('/usr/bin/odd "name\\\n\u00fc', b'x'), r'/usr/bin/odd "name\\')
bad('ours, but changed', put('/usr/local/bin/vesper-x', b'#!/bin/sh\nother\n'), r"Vesper's own files that differ from the commit.*\n +/usr/local/bin/vesper-x\n")


# Vesper's own files are the commit's, whatever kind they are.
def ours(path, committed, shipped, known=''):
    def change(world):
        world.repo['config/includes.chroot' + path] = committed
        world.files[path] = shipped
        world.known += known
    return change


for path in ('/usr/share/vesper/settings/Main.qml', '/usr/share/plasma/layout.js', '/etc/xdg/plasmarc'):
    bad(f'ours, but not as committed: {path}', ours(path, b'committed', b'edited'), r"differ from the commit.*\n +" + re.escape(path) + r'\n')
    world = World()
    ours(path, b'committed', b'committed')(world)
    good(world.run(), f'{path} as committed')
world = World()
ours('/etc/branding.desc', b'@VERSION@', b'0.1', 'changed /etc/branding.desc our hook\n')(world)
good(world.run(), 'a file of ours that a hook edits')
# Two copies of a package's scripts, as ufw makes them.
UFW = {'/usr/share/ufw/before.init': b'#!/bin/sh\nufw\n'}
COPY = 'copy /etc/ufw/before.init /usr/share/ufw/before.init ufw makes it\n'


def copied(data, known=COPY, package=True):
    def change(world):
        if package:
            world.package('ufw', '1', UFW, 'Source: hello (1.0-1)\n')
        else:
            world.files.update(UFW)
        world.files['/etc/ufw/before.init'] = data
        world.known += known
    return change


world = World()
copied(UFW['/usr/share/ufw/before.init'])(world)
good(world.run(), "a copy of a package's script")
bad('a copy that is none', copied(b'#!/bin/sh\nmine\n'), r'/etc/ufw/before\.init \(\d+ bytes, not the same as /usr/share/ufw/before\.init\)')
bad("a copy of nobody's file", copied(UFW['/usr/share/ufw/before.init'], package=False), '/etc/ufw/before.init', '/usr/share/ufw/before.init', only=2)
bad('a copy nobody mentioned', copied(UFW['/usr/share/ufw/before.init'], known=''), '/etc/ufw/before.init')
bad('left by a removed package', lambda w: w.files.update({'/usr/lib/gone.txt': b'x', '/var/lib/dpkg/info/gone.list': b'/usr/lib/gone.txt\n'}), '/usr/lib/gone.txt', 'gone.list belongs to no installed package', only=2)
bad('several things at once', lambda w: (w.resign('glue (= 3-1)', 'glue (= 3-2)'), put('/opt/a', ELF)(w), put('/opt/b', ELF)(w),
                                         w.iso.update({'live/vmlinuz': b'MZ other'})), 'glue 3-2', '/opt/a', '/opt/b', 'live/vmlinuz', only=4)
world = World()
world.files['/usr/lib/deep/er/x.pyc'] = b'x'
world.known += 'made /usr/lib/**/*.pyc Python\n'
good(world.run(), '** goes into folders')

# Files that aren't their package's any more.
bad('an overwritten program', put('/usr/bin/hello', ELF + b'mine'), r"differ from their package's own.*\n +/usr/bin/hello \(hello 1\.0-1\)")
bad('an overwritten library listed under /lib', put('/usr/lib/libfoo.so.1', ELF + b'mine'), r'/usr/lib/libfoo\.so\.1 \(libfoo1')
bad('a program replaced by a link', put('/usr/bin/rusty', ('link', 'hello')), 'rusty .*no longer a plain file')
bad('a program excused as changed', lambda w: (put('/usr/bin/hello', ELF + b'mine')(w), setattr(w, 'known', w.known + 'changed /usr/bin/hello our hook\n')),
    r"differ from their package's own.*\n +/usr/bin/hello")


def with_link(target, name='/usr/lib/libhello.so', more=''):
    def change(world):
        world.package('hello-dev', '1.0-1', {name: ('link', 'libhello.so.1'), '/usr/share/hello.txt': b'x'}, 'Source: hello\n')
        world.files[name] = target
        world.known += more
    return change


bad('a link replaced by a program', with_link(ELF + b'mine'), r"differ from their package's own.*\n +/usr/lib/libhello\.so \(hello-dev 1\.0-1, a link in the package\)")
bad('a link replaced by a file', with_link(b'text'), r"differ from their package's own.*\n +/usr/lib/libhello\.so")
bad('a link replaced by firmware', with_link(b'fw', '/usr/lib/firmware/x.fw'), r"differ from their package's own.*\n +/usr/lib/firmware/x\.fw")
bad('a replaced link excused', with_link(ELF + b'mine', more='changed /usr/lib/libhello.so our hook\n'), r"differ from their package's own.*\n +/usr/lib/libhello\.so")
for world, what in ((World(), 'a link as shipped'), (World(), 'a replaced link, on purpose')):
    with_link(*((('link', 'libhello.so.1'),) if 'shipped' in what else (b'text', '/usr/lib/libhello.so', 'changed /usr/lib/libhello.so our hook\n')))(world)
    good(world.run(), what)


def setting(shipped, now, known=''):
    def change(world):
        world.package('conf', '1', {'/etc/conf': shipped, '/usr/share/conf.txt': b'x'}, 'Source: hello (1.0-1)\n', scripts={'conffiles': b'/etc/conf\n'})
        world.files['/etc/conf'] = now
        world.known += known
    return change


SCRIPT = b'#!/bin/sh\nshipped\n'
for what, shipped, now in (('a setting replaced by a program', b'a=1', ELF), ('a setting replaced by a script', b'a=1', SCRIPT),
                           ('a changed script among the settings', SCRIPT, b'#!/bin/sh\nmine\n'), ('a script that lost its first line', SCRIPT, b'mine\n')):
    bad(what, setting(shipped, now), r"differ from their package's own.*\n +/etc/conf \(conf 1\)")
bad('a setting replaced by a program, excused', setting(b'a=1', ELF, 'changed /etc/conf our hook\n'), r"differ from their package's own.*\n +/etc/conf")
for what, shipped, now, known in (('a changed setting', b'a=1', b'a=2', ''), ('a program shipped in /etc', ELF, ELF, ''),
                                  ('a script a hook changes', SCRIPT, b'#!/bin/sh\nours\n', 'changed /etc/conf our hook\n')):
    world = World()
    setting(shipped, now, known)(world)
    if good(world.run(), what) and what == 'a changed setting' and '/etc/conf\ta setting of conf, changed' not in world.unowned:
        fail('a changed setting must be in unowned.txt')
for what, change in (('checksums deleted', lambda w: w.files.pop('/var/lib/dpkg/info/hello.md5sums')),
                     ('checksums made to fit', put('/var/lib/dpkg/info/hello.md5sums', made_up.md5sums({'/usr/bin/hello': ELF + b'mine'})))):
    bad(f'{what}, program overwritten', lambda w: (change(w), put('/usr/bin/hello', ELF + b'mine')(w)), r"differ from their package's own.*\n +/usr/bin/hello", 'hello 1.0-1: its md5sums', only=2)
world = World()
world.package('only-links', '1', {'/usr/share/only': ('link', 'x')}, 'Source: hello (1.0-1)\n')
good(world.run(), 'a package of links')
# A package that diverts another's file keeps its own at that place.
def diverter(world):
    world.package('wrapper', '1', {'/usr/bin/hello': b'#!/bin/sh\nhello.real\n'}, 'Source: hello (1.0-1)\n',
                  scripts={'preinst': b'#!/bin/sh\ndpkg-divert --add --divert /usr/bin/hello.real /usr/bin/hello\n'})
    world.files['/usr/bin/hello.real'] = ELF + b'hello'
    world.files['/var/lib/dpkg/diversions'] += b'/usr/bin/hello\n/usr/bin/hello.real\nwrapper\n'


world = World()
diverter(world)
good(world.run(), 'a diversion by a package')
bad('the diverting package\'s file overwritten', lambda w: (diverter(w), put('/usr/bin/hello', b'#!/bin/sh\nmine\n')(w)), r'/usr/bin/hello \(wrapper 1\)')
MOVED = r"dpkg's database doesn't fit the packages.*\n +"
bad('a file moved by nobody we know', lambda w: (diverter(w), w.files.update({'/var/lib/dpkg/diversions': w.files['/var/lib/dpkg/diversions'].replace(b'wrapper', b'somebody')})),
    MOVED + '/usr/bin/hello is moved to /usr/bin/hello.real by somebody', only=None)
bad('a file moved by a package that does not', lambda w: w.files.update({
    '/var/lib/dpkg/diversions': w.files['/var/lib/dpkg/diversions'] + b'/usr/bin/rusty\n/usr/bin/rusty.old\nhello\n', '/usr/bin/rusty.old': w.files.pop('/usr/bin/rusty')}),
    MOVED + '/usr/bin/rusty is moved to /usr/bin/rusty.old by hello')


def moved(path, target, by):
    """The database says a package's script moved this file, and it is there."""
    def change(world):
        diverter(world)
        world.files[target] = world.files.pop(path)
        world.files['/var/lib/dpkg/diversions'] += f'{path}\n{target}\n{by}\n'.encode()
    return change


# The package's script moves a file, but not this one, or not to there.
bad('a file its script does not name', moved('/usr/sbin/bar', '/usr/sbin/bar.real', 'wrapper'),
    MOVED + '/usr/sbin/bar is moved to /usr/sbin/bar.real by wrapper')
bad('a new name its script does not give', lambda w: (diverter(w), w.files.update({
    '/usr/bin/hello.evil': w.files.pop('/usr/bin/hello.real'),
    '/var/lib/dpkg/diversions': w.files['/var/lib/dpkg/diversions'].replace(b'hello.real', b'hello.evil')})),
    MOVED + '/usr/bin/hello is moved to /usr/bin/hello.evil by wrapper')
# libext2fs2t64's script finds the names among the package's files.
world = World()
world.package('merged', '1', {'/usr/lib/libmerged.so.1': ELF + b'merged'}, 'Source: hello (1.0-1)\n',
              scripts={'preinst': b'#!/bin/sh\nfor f in $LIBS; do dpkg-divert --divert "$f.usr-is-merged" "$f"; done\n'})
world.files['/var/lib/dpkg/diversions'] += b'/lib/libmerged.so.1\n/lib/libmerged.so.1.usr-is-merged\nmerged\n'
good(world.run(), 'a script that finds the names')
# luit's script has its paths in variables.
LUIT = b'''#! /bin/sh
if [ upgrade != "$1" ] || dpkg --compare-versions "$2" ge 2.0-1; then
	THIS=luit
	MAN=/usr/share/man/man1
	dpkg-divert --package $THIS --add --rename \\
		--divert $MAN/$THIS.x11-utils.1.gz $MAN/$THIS.1.gz
fi
'''


def luit(world, target='/usr/share/man/man1/luit.x11-utils.1.gz'):
    world.package('luit', '2', {'/usr/share/man/man1/luit.1.gz': b'\x1f\x8bluit'}, 'Source: hello (1.0-1)\n', scripts={'preinst': LUIT})
    world.files['/var/lib/dpkg/diversions'] += f'/usr/share/man/man1/luit.1.gz\n{target}\nluit\n'.encode()


world = World()
luit(world)
good(world.run(), 'a script with its paths in variables')
bad('a new name its variables do not give', lambda w: luit(w, '/usr/share/man/man1/luit.other.1.gz'),
    MOVED + '/usr/share/man/man1/luit.1.gz is moved to /usr/share/man/man1/luit.other.1.gz by luit')
bad('a file moved by a hook nobody mentioned', lambda w: setattr(w, 'known', w.known.replace('diverted /usr/lib/os-release our hook\n', '')),
    MOVED + '/usr/lib/os-release is moved to /usr/lib/os-release.debian by a hook')
bad('something else in the format file', put('/var/lib/dpkg/info/format', b'#!/bin/sh\n'), MOVED + '/var/lib/dpkg/info/format belongs to no')
bad('a diverted file overwritten', put('/usr/lib/os-release.debian', b'NAME=Other\n'), r'/usr/lib/os-release\.debian \(base-files')
world = World()
world.files['/usr/sbin/bar'] = b'#!/bin/sh\nours\n'
world.known += 'changed /usr/sbin/bar our hook\n'
good(world.run(), 'a file changed on purpose')
world = World()
world.files['/etc/issue'] = b'Vesper\n'
del world.files['/usr/share/doc/a b\\c "d"']
if good(world.run(), 'a changed setting and a removed document') and '/usr/share/doc/a b\\c "d"\tmissing, from hello' not in world.unowned:
    fail('a removed file must be mentioned')
# A data file shipped empty, for the installation script to fill (aspell's word lists).
def filling(shipped, now, known='filled /var/lib/lists/x its script\n', path='/var/lib/lists/x'):
    def change(world):
        world.package('lists', '1', {path: shipped}, 'Source: hello (1.0-1)\n')
        world.files[path] = now
        world.known += known
    return change


world = World()
filling(b'', b'words')(world)
if good(world.run(), 'an empty file filled on purpose') and '/var/lib/lists/x\tits script' not in world.unowned:
    fail('a filled file must be in unowned.txt, with the reason')
bad('an empty file filled, nobody said why', filling(b'', b'words', known=''), r"differ from their package's own.*\n +/var/lib/lists/x \(lists 1\)")
bad('a file that was not empty', filling(b'words', b'other words'), r"differ from their package's own.*\n +/var/lib/lists/x")
bad('an empty file filled with a program', filling(b'', ELF), r"differ from their package's own.*\n +/var/lib/lists/x")
bad('an empty file filled with a script', filling(b'', b'#!/bin/sh\n'), r"differ from their package's own.*\n +/var/lib/lists/x")
bad('an empty file filled in a program folder', filling(b'', b'words', 'filled /usr/lib/lists/x its script\n', '/usr/lib/lists/x'), r"differ from their package's own.*\n +/usr/lib/lists/x")

# A file that went from one package to another is the second one's.
def moved(content):
    def change(world):
        world.package('one', '1', {'/usr/share/moved': b'one'}, 'Source: hello (1.0-1)\n')
        world.package('two', '1', {'/usr/share/moved': b'two'}, 'Source: hello (1.0-1)\n')
        world.files['/var/lib/dpkg/info/one.list'] = b'/.\n'
        world.files['/usr/share/moved'] = content
    return change


world = World()
moved(b'two')(world)
good(world.run(), 'a file another package took over')
bad("a shared file that is neither package's", moved(b'three'), '/usr/share/moved')

# Vesper's own source.
LOCKED = 'src/vesper-search/Cargo.lock'
bad('a crate without a checksum', lambda w: w.repo.update({LOCKED: re.sub(b'checksum.*\n', b'', w.repo[LOCKED])}), 'zbus 5.1.0 .*no checksum', "isn't this commit's code", only=3)
for checksum in (b'', b'ab' * 31, b'zz' * 32):
    bad(f'a crate with the checksum {checksum[:4]!r}...', lambda w: w.repo.update({LOCKED: LOCK.replace(b'ab' * 32, checksum)}), 'zbus 5.1.0 .*no checksum', "zbus-5.1.0 isn't the one in Cargo.lock", only=3)
bad('a crate from elsewhere', lambda w: w.repo.update({LOCKED: w.repo[LOCKED].replace(b'registry+https://github.com/rust-lang/crates.io-index', b'git+https://example.invalid/x')}), 'zbus 5.1.0 comes from git', only=2)


# What it can't work with at all.
def impossible(what, change, words):
    world = World()
    change(world)
    world.run()
    if world.code != 2 or not re.search(words, world.out) or world.manifest or world.unowned:
        fail(f'{what}: exit status {world.code}\n{world.out}')


impossible('an image cut short', lambda w: w.env.update(CUT='1'), 'ends in the middle of')
impossible('an unsquashfs that fails at the end', lambda w: w.env.update(FAILS='1'), 'unsquashfs failed: made up')
impossible('no package database', lambda w: w.status.clear(), 'no package database')
impossible('a broken .deb', on_iso('pool/main/x.deb', b'nonsense'), 'x.deb is not a Debian package')
impossible('an ISO replaced while it is read', lambda w: w.env.update(SWAP='1'), 'changed while it was read')
impossible('a checkout without its commit', lambda w: setattr(w, 'checkout', tarball(w.repo, '')), 'names no commit')
impossible('a checkout that is no archive', lambda w: setattr(w, 'checkout', b'no'), 'not a git archive')
impossible('no tools', lambda w: w.env.update(PATH='/nowhere'), 'xorriso is not installed')

# The real lists: every line of the known files has a reason and parses, and the real pins hold.
world = World()
world.known = (REPO / 'tools/build/source-bundle.known').read_text() + 'made /usr/lib/made/*.cache a hook\n'
world.repo[LOCKED] = made_up.LOCK = (REPO / LOCKED).read_bytes()
world.dist.clear()
world.own('vesper-search', OWN_VERSION, {'vesper-search': SEARCH}, RUST, installed=False)
if good(world.run(), "the repository's own lists"):
    names = re.findall('^name = ', world.repo[LOCKED].decode(), re.M)
    if len(world.manifest['crates']) != len(names) - 1:
        fail(f'{len(world.manifest["crates"])} crates of {len(names) - 1}')

for job in JOBS:
    job.result()
sys.exit(1 if made_up.failures else 0)
