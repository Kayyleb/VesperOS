#!/bin/sh
# tools/source-bundle.py list on small made-up ISOs: a system with a few packages, Debian's
# lists for them, pool/, boot files and a build log; then the same with one thing wrong at a
# time. xorriso, unsquashfs and gpgv are stand-ins; where the real xorriso and squashfs-tools
# are installed, one more ISO is made and read with those. Debian's servers are a folder served
# on this computer. Writes only to a temporary directory.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
mkdir "$work/bin"

# The "ISO" and the "squashfs" are tar files.
cat >"$work/bin/xorriso" <<'PY'
#!/usr/bin/env python3
import sys, tarfile
options = sys.argv[1:]
assert options[:3] == ['-osirrox', 'on', '-indev'] and options[4:6] == ['-extract', '/'], options
with tarfile.open(options[3]) as tar:
    tar.extractall(options[6], filter='tar')
PY
# The format of unsquashfs 4.6.1's -pf, names escaped as it does.
cat >"$work/bin/unsquashfs" <<'PY'
#!/usr/bin/env python3
import os, re, sys, tarfile
assert sys.argv[1:3] == ['-pf', '-'], sys.argv
out, contents, position, links = sys.stdout.buffer, [], 0, []
def name(text):
    return re.sub(rb'([\\ "\n])', rb'\\\1', os.fsencode(text.strip('/')))
out.write(b'/ D 1 755 0 0\n')
with tarfile.open(sys.argv[3]) as tar:
    for one in tar:
        if one.isdir():
            out.write(name(one.name) + b' D 1 755 0 0\n')
        elif one.issym():
            out.write(name(one.name) + b' S 1 777 0 0 ' + os.fsencode(one.linkname) + b'\n')
        elif one.islnk():
            out.write(name(one.name) + b' L ' + name(one.linkname) + b'\n')
        elif one.ischr():
            out.write(name(one.name) + b' C 1 666 0 0 1 3\n')
        else:
            out.write(name(one.name) + b' R 1 644 0 0 %d %d 0\n' % (one.size, position))
            position += one.size
            contents.append(tar.extractfile(one).read())
data = b''.join(contents)
if os.environ.get('CUT'):
    data = data[:len(data) // 2]
out.write(b'#\n# START OF DATA - DO NOT MODIFY\n#\n' + data)
sys.exit(1 if os.environ.get('CUT') else 0)
PY
# A signature here is the word "good" or "bad" on a last line; "none" stands for a key it lacks.
cat >"$work/bin/gpgv" <<'FAKE'
#!/bin/sh
[ "$1 $2 $3 $4 $5 $6" = '--status-fd 2 --keyring the-keyring --output -' ] || exit 9
sed '$d' "$7"
signature=$(tail -n 1 "$7")
for word in ${signature#SIGNED }; do
	case $word in
	good) echo '[GNUPG:] GOODSIG 1 Debian' ;;
	bad) echo '[GNUPG:] BADSIG 1 Debian' ;;
	none) echo '[GNUPG:] ERRSIG 2' ;;
	esac >&2
done
[ "$signature" = 'SIGNED good' ] || exit 2
FAKE
chmod +x "$work"/bin/*

cat >"$work/test.py" <<'PY'
import copy
import functools
import gzip
import hashlib
import http.server
import io
import json
import lzma
import os
import re
import shutil
import subprocess
import sys
import tarfile
import threading
import time
from pathlib import Path

WORK, REPO = Path(sys.argv[1]), Path(sys.argv[2])
TOOL = REPO / 'tools/source-bundle.py'
COMMIT = 'c0ffee' * 6 + 'c0de'
BUILD = f'0.1-20270115-g{COMMIT[:12]}'
ELF = b'\x7fELF\x02\x01\x01 a program: '
KERNEL, INITRD = b'MZ kernel 6.1', b'initrd for 6.1'
failures = 0


def fail(text):
    global failures
    failures += 1
    print(f'FAIL: {text}', file=sys.stderr)


def sha(data):
    return hashlib.sha256(data).hexdigest()


# ---- a made-up Debian ----

def source(name, version):
    files = [(f'{name}_{version.split(":")[-1]}.dsc', 100 + len(name)), (f'{name}_x.orig.tar.xz', 1000)]
    rows = ''.join(f'\n {sha(file.encode())} {size} {file}' for file, size in files)
    return f'Package: {name}\nBinary: {name}-bin\nVersion: {version}\nDirectory: pool/{name}\nChecksums-Sha256:{rows}\n'


def binary(name, version, more=''):
    return f'Package: {name}\nVersion: {version}\nArchitecture: amd64\n{more}Description: made up\n'


def deb(control, files=None, compression='xz'):
    """A .deb holding the files ({path: bytes, or ('link', target)})."""
    def packed(entries):
        out = io.BytesIO()
        with tarfile.open(fileobj=out, mode='w:' + compression) as tar:
            for path, data in entries.items():
                member = tarfile.TarInfo('.' + path)
                if isinstance(data, tuple):
                    member.type, member.linkname = tarfile.SYMTYPE, data[1]
                    tar.addfile(member)
                else:
                    member.size = len(data)
                    tar.addfile(member, io.BytesIO(data))
        return out.getvalue()
    made = b'!<arch>\n'
    for name, content in (('debian-binary', b'2.0\n'), (f'control.tar.{compression}', packed({'/control': control.encode()})),
                          (f'data.tar.{compression}', packed(files or {}))):
        made += f'{name:<16}{0:<12}{0:<6}{0:<6}{100644:<8}{len(content):<10}`\n'.encode() + content + b'\n' * (len(content) % 2)
    return made


def listed(control, data):
    """A package as Debian's Packages list has it: its control data and the .deb's checksum."""
    return f'{control}Size: {len(data)}\nSHA256: {sha(data)}\n'


# The boot files and the packages they come from. xorriso writes into isolinux.bin.
SHIM, GRUB, BIOS = b'MZ shim', b'MZ signed grub', bytes(range(200))
POOL = {
    'pool/main/g/grub/grub-efi-amd64-signed_1_amd64.deb': (
        binary('grub-efi-amd64-signed', '1+2.12+9', 'Built-Using: grub2 (= 2.12-9)\n'), {'/usr/lib/grub/gcdx64.efi.signed': GRUB}, 'xz'),
    'pool/main/s/shim/shim-signed_1.51_amd64.deb': (
        binary('shim-signed', '1.51+16.1-2', 'Source: shim-signed (1.51)\n'), {'/usr/lib/shim/shimx64.efi.signed': SHIM}, 'gz')}
CACHE = {
    'isolinux_3%3a6.04-1_all.deb': (binary('isolinux', '3:6.04-1', 'Source: syslinux\n'), {'/usr/lib/ISOLINUX/isolinux.bin': BIOS}, 'xz'),
    'shim-unsigned_16.1-2_amd64.deb': (binary('shim-unsigned', '16.1-2', 'Source: shim\n'), {'/usr/lib/shim/shimx64.efi': b'MZ unsigned'}, 'xz'),
    'grub-efi-amd64-bin_2.12-9_amd64.deb': (binary('grub-efi-amd64-bin', '2.12-9', 'Source: grub2\n'),
                                            {'/usr/lib/grub/x86_64-efi/tar.mod': ELF + b'tar', '/usr/lib/grub/x86_64-efi/fs.lst': b'tar\n'}, 'xz')}
DEBS = {name: deb(*parts) for name, parts in {**POOL, **CACHE}.items()}
OWN_VERSION = '0.1.0-1+deb13'

SOURCES = {
    'trixie': [('hello', '1.0-1'), ('foo', '1:2.3-4'), ('foo', '1:2.2-1'), ('rusty', '0.1-1'), ('glue', '3-1'),
               ('rust-a', '1.0-2'), ('rust-b', '2.0-1'), ('dpkg', '1.22'), ('base-files', '13.8'), ('linux', '6.1-1'),
               ('linux-signed-amd64', '6.1+1'), ('syslinux', '3:6.04-1'), ('grub2', '2.12-9'), ('shim', '16.1-2'),
               ('grub-efi-amd64-signed', '1+2.12+9'), ('shim-signed', '1.51'), ('hello', '1.0-2')],
    'trixie-updates': [], 'trixie-security': [('wget', '1')], 'trixie-backports': [('hello', '3.0-1~bpo13+1')],
}
BINARIES = {
    'trixie': [binary('hello', '1.0-1'), *(listed({**POOL, **CACHE}[name][0], data) for name, data in DEBS.items())],
    'trixie-updates': [], 'trixie-security': [], 'trixie-backports': [],
}


def lists(sources, binaries, suites=None):
    """{suite/file: bytes} as on Debian's servers, InRelease signed by the stand-in's rules."""
    made = {}
    for suite in suites or sources:
        content = {'main/source/Sources': '\n'.join(source(*one) for one in sources.get(suite, [])),
                   'main/binary-amd64/Packages': '\n'.join(binaries.get(suite, []))}
        rows = ''
        for name, text in content.items():
            data = text.encode()
            if data:
                made[f'{suite}/{name}'] = data
                made[f'{suite}/{name}.xz'] = lzma.compress(data)
            rows += f'\n {sha(data)} {len(data)} {name}\n {sha(lzma.compress(data))} 1 {name}.xz'
        made[f'{suite}/InRelease'] = f'Suite: x\nCodename: {suite}\nSHA256:{rows}\n\nSIGNED good'.encode()
    return made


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

class World:
    def __init__(self):
        self.status, self.files, self.iso, self.repo = [], {}, {}, {}
        self.commit, self.options, self.env = COMMIT, [], {}
        self.server = {}
        self.dist, self.cache = {}, {name: DEBS[name] for name in CACHE}
        self.package('dpkg', '1.22', {'/usr/bin/dpkg': ELF + b'dpkg'})
        self.package('hello', '1.0-1', {'/usr/bin/hello': ELF + b'hello', '/usr/share/doc/a b\\c "d"': b'odd name',
                                        '/usr/share/doc/two\nlines': b'x', '/usr/share/doc/gr\u00fcn': 'gr\u00fcn'.encode()})
        # Another source name and version, with an epoch, rebuilt once; files listed under /lib.
        self.package('libfoo1', '1:2.3-4+b1', {'/lib/libfoo.so.1': ELF + b'foo'}, 'Source: foo (1:2.3-4)\nMulti-Arch: same\n')
        self.package('bar-tools', '7-1', {'/usr/sbin/bar': b'#!/bin/sh\n'}, 'Source: foo (1:2.2-1)\n')
        self.package('rusty', '0.1-1', {'/usr/bin/rusty': ELF + b'rusty'},
                     'Built-Using: glue (= 3-1)\nStatic-Built-Using: rust-a (= 1.0-2),\n rust-b (= 2.0-1)\n')
        self.package('linux-image-6.1', '6.1-1', {'/boot/vmlinuz-6.1': KERNEL, '/usr/lib/modules/6.1/a.ko': ELF + b'ko'},
                     'Source: linux-signed-amd64 (6.1+1)\nBuilt-Using: linux (= 6.1-1)\n')
        self.package('base-files', '13.8', {'/usr/lib/os-release': b'NAME=Debian\n', '/etc/issue': b'Debian\n'})
        self.package('grub-common', '2.12-9', {'/usr/share/grub/unicode.pf2': b'font'}, 'Source: grub2\n')
        self.own('vesper-search', OWN_VERSION, {'vesper-search': {'/usr/bin/vesper-search': ELF + b'search',
                                                                  '/usr/share/vs/link': ('link', 'x')}})
        self.status.append('Package: gone\nStatus: deinstall ok config-files\nVersion: 9-9\nArchitecture: amd64\n')
        # os-release is diverted, as the 0200 hook does.
        self.files['/usr/lib/os-release.debian'] = self.files['/usr/lib/os-release']
        self.files['/usr/lib/os-release'] = f'NAME="Vesper"\nBUILD_ID="{BUILD}"\n'.encode()
        self.files['/var/lib/dpkg/diversions'] = b'/usr/lib/os-release\n/usr/lib/os-release.debian\n:\n'
        self.files['/lib'] = ('link', 'usr/lib')
        self.files['/boot/initrd.img-6.1'] = INITRD
        self.files['/usr/bin/sayhello'] = ('link', 'hello')
        self.files['/usr/bin/hello-again'] = ('link', '/etc/alternatives/hello')
        self.files['/var/cache/some thing.cache'] = b'a cache'
        self.files['/usr/lib/made/by-hook.cache'] = b'made'
        self.files['/usr/local/bin/vesper-x'] = b'#!/bin/sh\necho x\n'
        self.files['/usr/share/vesper/image.json'] = json.dumps(
            {'version': '0.1', 'build_id': BUILD, 'commit': COMMIT, 'date': '20270115'}).encode()
        self.files.update(in_image(lists(SOURCES, BINARIES)))
        # Another archive's list, which isn't Debian's and says nothing about Debian's packages.
        self.files['/var/lib/apt/lists/brave.example_dists_stable_InRelease'] = b'Suite: stable\n\nSIGNED none'
        self.iso = {'live/vmlinuz': KERNEL, 'live/vmlinuz-6.1': KERNEL, 'live/initrd.img': INITRD,
                    'live/initrd.img-6.1': INITRD, 'live/filesystem.packages': b'hello 1.0-1\n', '.disk/info': b'Vesper',
                    'live/filesystem.size': b'1', 'isolinux/isolinux.bin': BIOS[:8] + b'table' * 11 + b'!' + BIOS[64:],
                    'isolinux/live.cfg': b'cfg', 'EFI/boot/bootx64.efi': SHIM, 'EFI/boot/grubx64.efi': GRUB,
                    'EFI/boot/bootia32.efi': b'MZ', 'boot/grub/x86_64-efi/tar.mod': ELF + b'tar',
                    'boot/grub/x86_64-efi/fs.lst': b'tar\n', 'boot/grub/unicode.pf2': b'font',
                    'boot/grub/efi.img': b'fat' + SHIM + b'...' + GRUB, 'boot/grub/grub.cfg': b'cfg',
                    'dists/trixie/Release': b'x', 'sha256sum.txt': b'x',
                    **{name: DEBS[name] for name in POOL}}
        self.log = ('[2027-01-15 10:00:00] lb chroot_install-packages install\nUnpacking hello (1.0-1) ...\n'
                    'Unpacking not-for-boot (1) ...\n'
                    '[2027-01-15 10:01:00] lb binary_syslinux \nUnpacking isolinux (3:6.04-1) ...\n'
                    '[2027-01-15 10:01:30] lb binary_disk \nUnpacking nor-this (1) ...\n'
                    '[2027-01-15 10:02:00] lb binary_grub-efi \nUnpacking grub-efi-amd64-bin (2.12-9) ...\n'
                    'Unpacking shim-unsigned:amd64 (16.1-2) ...\nUnpacking shim-signed:amd64 (1.51+16.1-2) ...\n'
                    'Unpacking hello (1.0-1) over (1.0-0) ...\n')
        self.known = 'made /usr/lib/os-release our hook\nmade /usr/lib/made/*.cache a hook\n'
        self.repo |= {'config/includes.chroot/usr/local/bin/vesper-x': b'#!/bin/sh\necho x\n',
                      'tools/fetch-fluent.sh': (REPO / 'tools/fetch-fluent.sh').read_bytes(),
                     'src/vesper-search/Cargo.lock': b'version = 4\n[[package]]\nname = "vesper-search"\nversion = "0.1.0"\n'
                     b'[[package]]\nname = "zbus"\nversion = "5.1.0"\nchecksum = "' + b'ab' * 32 +
                     b'"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\n'}

    def own(self, source, version, packages, extra='', installed=True):
        """One of Vesper's packages: in src/, built into dist/, and installed."""
        upstream = version.rsplit('-', 1)[0]
        stanza = ''.join(f'\nPackage: {name}\nArchitecture: any\n' for name in packages)
        self.repo[f'src/{source}/debian/control'] = f'Source: {source}\n{stanza}'.encode()
        def rows(names):
            return 'Checksums-Sha256:' + ''.join(f'\n {sha(self.dist[name])} {len(self.dist[name])} {name}' for name in names) + '\n'
        archives, dsc = [f'{source}_{upstream}.orig.tar.xz', f'{source}_{version}.debian.tar.xz'], f'{source}_{version}.dsc'
        self.dist.update({name: name.encode() for name in archives})
        self.dist[dsc] = f'Format: 3.0 (quilt)\nSource: {source}\nVersion: {version}\n{rows(archives)}'.encode()
        more = extra + (f'Source: {source}\n' if list(packages) != [source] else '')
        debs = {f'{name}_{version}_amd64.deb': deb(binary(name, version, more), files) for name, files in packages.items()}
        self.dist.update(debs)
        self.dist[f'{source}_{version}_amd64.changes'] = (
            f'Source: {source}\nVersion: {version}\n{rows([dsc, *archives, *debs])}').encode()
        for name, files in packages.items() if installed else ():
            self.package(name, version, files, more)

    def package(self, name, version, files, more=''):
        self.status.append(binary(name, version, 'Status: install ok installed\n' + more))
        self.files.update({re.sub('^/lib/', '/usr/lib/', path): data for path, data in files.items()})
        kept, files = files, {path: b'' if isinstance(data, tuple) else data for path, data in files.items()}
        info = '/var/lib/dpkg/info/' + name + (':amd64' if 'Multi-Arch: same' in more else '')
        self.files[info + '.list'] = ('/.\n/usr\n' + ''.join(
            path + '\n' for path in files if '\n' not in path)).encode()
        # Files in /etc are settings, which dpkg leaves out.
        self.files[info + '.md5sums'] = ''.join(
            f'{hashlib.md5(data).hexdigest()}  {path[1:]}\n' for path, data in files.items()
            if '\n' not in path and not path.startswith('/etc') and not isinstance(kept[path], tuple)).encode()

    def replace(self, old, new):
        """Change dpkg's database."""
        assert any(old in one for one in self.status), old
        self.status = [one.replace(old, new) for one in self.status]

    def folders(self, base, special=True):
        """Write the system and the ISO's other files as folders; returns both."""
        system = dict(self.files, **{'/var/lib/dpkg/status': '\n'.join(self.status).encode()})
        for name, tree in (('system', system), ('iso', self.iso), ('repo', self.repo),
                           ('dist', self.dist), ('cache', self.cache)):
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
        base = WORK / 'case'
        if base.exists():
            shutil.rmtree(base)
        system, iso = self.folders(base)
        image, squashfs = base / 'vesper.iso', iso / 'live/filesystem.squashfs'
        env = dict(os.environ, no_proxy='*', TMPDIR=str(base), **self.env)
        if real:
            # The stand-ins come first in this script's own PATH.
            env['PATH'] = os.environ['REAL_PATH']
            subprocess.run(['mksquashfs', system, squashfs, '-comp', 'xz', '-quiet', '-no-progress'], check=True,
                           stdout=subprocess.DEVNULL, env=env)
            subprocess.run(['xorriso', '-as', 'mkisofs', '-quiet', '-R', '-o', image, iso], check=True,
                           stderr=subprocess.DEVNULL, env=env)
            env['PATH'] = f'{base}/bin:{env["PATH"]}'
            (base / 'bin').mkdir()
            shutil.copy(WORK / 'bin/gpgv', base / 'bin/gpgv')
        else:
            for target, folder in ((squashfs, system), (image, iso)):
                with tarfile.open(target, 'w') as tar:
                    for place in sorted(folder.rglob('*')):
                        if place != target:
                            tar.add(place, str(place.relative_to(folder)), recursive=False)
        (base / 'build.log').write_text(self.log)
        (base / 'known').write_text(self.known)
        (base / 'out').mkdir()
        for name in ('MANIFEST.json', 'unowned.txt'):
            (base / 'out' / name).write_text('an older one')
        Server.files = self.server
        Server.asked = []
        started = time.monotonic()
        done = subprocess.run(
            [sys.executable, '-I', TOOL, 'list', image, '--log', base / 'build.log', '--commit', self.commit,
             '--output', base / 'out/MANIFEST.json', '--repo', base / 'repo', '--known', base / 'known',
             '--own', base / 'dist', '--cache', base / 'cache',
             '--keyring', 'the-keyring', '--mirror', URL, '--snapshot', URL + '/snapshot', *self.options],
            capture_output=True, text=True, env=env)
        self.code, self.out, self.seconds = done.returncode, done.stdout + done.stderr, time.monotonic() - started
        self.asked = list(Server.asked)
        manifest = base / 'out/MANIFEST.json'
        self.manifest = json.loads(manifest.read_text()) if manifest.exists() else None
        listed = base / 'out/unowned.txt'
        self.unowned = listed.read_text().splitlines() if listed.exists() else None
        left = [path.name for path in base.glob('source-bundle.*')]
        if left:
            fail(f'temporary files left behind: {left}')
        if 'Traceback' in self.out:
            fail(f'it crashed:\n{self.out}')
        return self


class Server(http.server.BaseHTTPRequestHandler):
    """Serves files; ('cut',), ('hang',), ('trickle',) and ('error',) in place of bytes misbehave."""
    files, asked, released = {}, [], threading.Event()

    def do_GET(self):
        self.asked.append(self.path)
        data = self.files.get(self.path)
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


# ---- cases ----

def good(world, what):
    if world.code != 0:
        fail(f'{what}: refused\n{world.out}')
    elif world.manifest['problems'] != 0:
        fail(f'{what}: the manifest counts problems')
    return world.code == 0


def bad(what, change, *expected, only=1, real=False):
    """The ISO with one change is refused, with these words, and for nothing else."""
    world = World()
    change(world)
    world.run(real)
    if world.code != 1:
        fail(f'{what}: exit status {world.code}\n{world.out}')
        return world
    for words in expected:
        if not re.search(words, world.out):
            fail(f'{what}: no /{words}/ in:\n{world.out}')
    if world.manifest['problems'] != only:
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
    got = {(one['name'], one['version']) for one in manifest['sources']}
    want = {('hello', '1.0-1'), ('foo', '1:2.3-4'), ('foo', '1:2.2-1'), ('rusty', '0.1-1'), ('glue', '3-1'),
            ('rust-a', '1.0-2'), ('rust-b', '2.0-1'), ('dpkg', '1.22'), ('base-files', '13.8'), ('linux', '6.1-1'),
            ('linux-signed-amd64', '6.1+1'), ('syslinux', '3:6.04-1'), ('grub2', '2.12-9'), ('shim', '16.1-2'),
            ('grub-efi-amd64-signed', '1+2.12+9'), ('shim-signed', '1.51')}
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
    ours = manifest['own_sources']
    if [(one['name'], one['version'], one['needed_by']) for one in ours] != [('vesper-search', OWN_VERSION, ['vesper-search'])] or \
            {one['name']: one['sha256'] for one in ours[0]['files']} != {
                name: sha(data) for name, data in World().dist.items() if name.endswith(('.dsc', '.tar.xz'))}:
        fail(f"Vesper's own source: {ours}")
    if set(manifest['iso']['not_compared']) != {'EFI/boot/bootia32.efi', 'boot/grub/efi.img'}:
        fail(f'boot files not compared: {manifest["iso"]["not_compared"]}')
    lines = dict(line.partition('\t')[::2] for line in world.unowned)
    for path, why in {'/var/cache/some thing.cache': '', '/usr/lib/made/by-hook.cache': 'a hook', '/etc/alternatives': None,
                      '/usr/local/bin/vesper-x': 'the same as in config/includes.chroot', '/usr/bin/hello': None}.items():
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
    pins = dict(re.findall('^(COMMIT|SHA256)=(.*)$', (REPO / 'tools/fetch-fluent.sh').read_text(), re.M))
    if manifest['fluent']['sha256'] != pins['SHA256'] or not manifest['fluent']['url'].endswith('/' + pins['COMMIT']):
        fail(f'fluent: {manifest["fluent"]}')
    if manifest['vesper']['commit'] != COMMIT or manifest['iso']['kernel']['live/vmlinuz'] != sha(KERNEL):
        fail('commit or kernel in the manifest')
    if manifest['iso']['sha256'] != sha((WORK / 'case/vesper.iso').read_bytes()):
        fail("the ISO's own checksum")
    if '/var/cache' not in world.out:
        fail('the unowned cache file must be reported')
    if world.asked:
        fail(f"Debian's servers were asked for nothing: {world.asked}")
    if str(WORK) in json.dumps(manifest):
        fail('the manifest has local paths')


world = World().run()
check_good(world)
first = (WORK / 'case/out/MANIFEST.json').read_bytes()
World().run()
if json.loads(first)['sources'] != json.loads((WORK / 'case/out/MANIFEST.json').read_bytes())['sources']:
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

# Sources.
bad('a missing source', lambda w: w.replace('Version: 1.0-1\n', 'Version: 1.0-9\n'), r'hello 1\.0-9, needed by hello\n',
    'What to do: .*known')
bad('the version of the package, not of the source', lambda w: w.replace('Source: foo (1:2.3-4)', 'Source: foo'),
    r'foo 1:2\.3-4\+b1, needed by libfoo1')
bad('without the epoch', lambda w: w.replace('foo (1:2.2-1)', 'foo (2.2-1)'), r'foo 2\.2-1, needed by bar-tools')
bad('Built-Using', lambda w: w.replace('glue (= 3-1)', 'glue (= 3-2)'), r'glue 3-2, needed by rusty')
bad('Static-Built-Using', lambda w: w.replace('rust-b (= 2.0-1)', 'rust-b (= 2.0-3)'), r'rust-b 2\.0-3, needed by rusty')
bad('a Built-Using it cannot read', lambda w: w.replace('glue (= 3-1)', 'glue (>= 3)'), r'rusty 0\.1-1: cannot read "Built-Using: glue \(>= 3\)"')
bad('another Built-Using', lambda w: w.replace('Built-Using: glue', 'X-Cargo-Built-Using: serde (= 1.0-1)\nBuilt-Using: glue'), r'serde 1\.0-1, needed by rusty')
bad('only in pool/', on_iso('pool/main/k/keyutils_1_amd64.deb', deb(binary('keyutils', '1.6-1'))), r'keyutils 1\.6-1, needed by keyutils',
    r'keyutils 1\.6-1 \(keyutils_1_amd64\.deb\): not in any package list', only=2)
bad('Built-Using in pool/', on_iso('pool/main/k/k.deb', deb(binary('hello', '1.0-1', 'Built-Using: late (= 1)\n'))), r'late 1, needed by hello',
    'k.deb.*another file than the one Debian signed', only=2)
bad('half-installed', lambda w: w.status.append(binary('half', '4-4', 'Status: install ok half-configured\n')),
    r'half 4-4, needed by half', r'or their checksums, is missing.*\n +half 4-4: no list of its files\n', only=2)


def no_files(world):
    path = '/var/lib/apt/lists/deb.debian.org_debian_dists_trixie_main_source_Sources'
    text = world.files[path].decode()
    one = source('rusty', '0.1-1')
    changed = text.replace(one, one.split('Checksums')[0])
    world.files.update({path: changed.encode(), path.replace('main_source_Sources', 'InRelease'): world.files[
        path.replace('main_source_Sources', 'InRelease')].replace(
            f'{sha(text.encode())} {len(text.encode())}'.encode(), f'{sha(changed.encode())} {len(changed.encode())}'.encode())})


bad('a source without files', no_files, r'rusty 0\.1-1, needed by rusty: listed without its files')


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
            not world.out.endswith('except what tools/source-bundle.known excuses: hello 1.0-9\n'):
        fail(f'the exception must be printed, and named in the last line:\n{world.out}')
world = World()
world.known += 'no-source other Not needed.\n'
if good(world.run(), 'an exception nobody needs') and 'no-source other' not in world.out:
    fail('an unused exception must be mentioned')
if "except what tools/source-bundle.known excuses" in world.out:
    fail('an exception nobody needs must not count')
for line in ('no-source hello', 'maybe /usr/x a reason', 'made usr/x a reason', 'no-source * a reason', 'changed /usr/bin/* a reason',
             'made /usr/lib/firmware/** a reason', 'changed /usr/lib/firmware/x a reason'):
    world = World()
    world.known += line + '\n'
    world.run()
    if world.code != 2 or 'known line 3' not in world.out:
        fail(f'accepted in the list of known files: {line}\n{world.out}')


# Debian's lists.
def without(pattern):
    def change(world):
        gone = [path for path in world.files if re.search(pattern, path)]
        assert gone, pattern
        for path in gone:
            del world.files[path]
    return change


world = bad('no source lists', without('_Sources$'), 'the image has no source lists', 'size trim')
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


bad('lists kept as .lz4', lz4, 'compressed in a way this tool cannot read')


# An update released during the build.
def newer(world):
    world.replace('Version: 1.0-1\n', 'Version: 1.0-1+deb13u1\n')
    world.log += 'Unpacking grub-late (5-1) ...\n'


LATE = dict(SOURCES, **{'trixie-updates': [('hello', '1.0-1+deb13u1'), ('grub-late', '5-1')]})
LATE_BINARIES = dict(BINARIES, **{'trixie-updates': [binary('grub-late', '5-1')]})


def served(made, root):
    return {f'{root}/dists/{name}': data for name, data in made.items()}


bad('released during the build, nowhere to be found', newer, r'hello 1\.0-1\+deb13u1, needed by hello',
    'grub-late 5-1, unpacked for the boot files', 'http://.*not there', only=2)
world = World()
newer(world)
world.server = served(lists(LATE, LATE_BINARIES, ['trixie-updates']), '/debian')
if good(world.run(), "an update found on Debian's servers"):
    found = {one['name']: one['list'] for one in world.manifest['sources']}
    if found['hello'] != URL + '/debian' or found['grub-late'] != URL + '/debian' or found['foo'] != 'image':
        fail(f'where they were found: {found}')
    if not re.search(r'released during the build.*\n.*grub-late 5-1', world.out):
        fail('sources from outside the image must be mentioned')
# Gone from the servers already, but on snapshot: at the time it first saw the files.
world = World()
newer(world)
then = '/snapshot/archive/debian/20270115T083000Z'
world.server = served(lists({'trixie-proposed-updates': LATE['trixie-updates']},
                            {'trixie-proposed-updates': LATE_BINARIES['trixie-updates']}), then)
seen = {'archive_name': 'debian', 'first_seen': '20270115T083000Z'}
world.server['/snapshot/mr/package/hello/1.0-1%2Bdeb13u1/srcfiles?fileinfo=1'] = json.dumps({'fileinfo': {
    'aa': [dict(seen, name='hello_1.0-1+deb13u1.dsc')],
    'bb': [dict(seen, name='hello_1.0.orig.tar.xz', first_seen='20200101T000000Z')],
    'cc': [dict(seen, name='hello.dsc', archive_name='debian-ports', first_seen='20270116T000000Z')]}}).encode()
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


bad('a changed list on snapshot', swapped, "isn't the file Debian signed", only=2)


def offline(world):
    newer(world)
    world.server, world.options = snapshot, ['--offline']


if bad('--offline', offline, 'hello 1.0-1', only=2).asked:
    fail('--offline still asked')


def many(world):
    for number in range(30):
        world.package(f'own{number}', '1', {})


if bad('a whole foreign archive', many, 'own7 1, needed by own7', "servers weren't asked", only=30).asked:
    fail("Debian's servers were asked for 30 packages")


# Servers that fail: the report still comes, in time, and says so.
UPDATES = '/debian/dists/trixie-updates/'


def failing(answer, wait, seconds, then=None):
    def change(world):
        newer(world)
        world.server = dict(served(lists(LATE, LATE_BINARIES, ['trixie-updates']), '/debian'), **{UPDATES + 'InRelease': answer})
        world.options = ['--answer-seconds', str(wait), '--network-seconds', str(seconds)]
    return change


for what, answer, wait, seconds, words in (
        ('cuts its answers short', ('cut',), 5, 60, '127.0.0.1:.* gave no complete answer'),
        ('answers with an error', ('error',), 5, 60, '127.0.0.1:.* gave no complete answer'),
        ('hangs', ('hang',), 1, 60, "127.0.0.1:.* couldn't be reached"),
        ('trickles', ('trickle',), 5, 2, "127.0.0.1:.* couldn't be reached")):
    world = bad(f'a server that {what}', failing(answer, wait, seconds), 'hello 1.0-1.deb13u1, needed by hello .perhaps released during the build, but ' + words, only=2)
    if world.seconds > 25:
        fail(f'a server that {what} took {world.seconds:.0f} s')
    if answer in (('hang',), ('trickle',)) and len(world.asked) != 1:
        fail(f'a server that {what} was asked again: {world.asked}')
Server.released.set()


def unreachable(world):
    newer(world)
    # Later options win: nobody listens on port 1.
    world.options = ['--mirror', 'http://127.0.0.1:1', '--snapshot', URL + '/snapshot', '--network-seconds', '30']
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
    'isolinux/isolinux.bin comes from syslinux', 'EFI/boot/bootx64.efi comes from shim, ', only=3)
bad('syslinux not in the log', log('Unpacking isolinux (3:6.04-1) ...\n', ''), 'isolinux/isolinux.bin comes from syslinux')
bad('an unknown boot package', log('isolinux (3:6.04-1)', 'isolinux (3:6.04-2)'), 'isolinux 3:6.04-2, unpacked for the boot files',
    'isolinux.bin comes from syslinux', only=2)
bad('another program on the ISO', on_iso('tools/setup.exe', b'MZ'), r'tools/setup\.exe \(2 bytes\)')
bad('a second system on the ISO', on_iso('live/extra.squashfs', b'hsqs'), r'live/extra\.squashfs')
bad('a program among the boot files', on_iso('isolinux/extra.com', b'MZ'), r'isolinux/extra\.com')

bad('a program called a setting', on_iso('isolinux/live.cfg', b'MZ program'), r'isolinux/live\.cfg \(10 bytes\): a program under')
bad('a program among the notes', on_iso('.disk/info', ELF), r'\.disk/info .*a program under')
bad('a changed boot module', on_iso('boot/grub/x86_64-efi/tar.mod', ELF + b'mine'), "tar.mod .*not a file of grub2's packages")
bad('a changed isolinux', on_iso('isolinux/isolinux.bin', BIOS + b'more'), "isolinux.bin .*not a file of syslinux's packages")
bad('a changed font', on_iso('boot/grub/unicode.pf2', b'mine'), "unicode.pf2 .*not a file of grub2's packages")
bad('another EFI loader', on_iso('EFI/boot/bootx64.efi', b'MZ mine'), "bootx64.efi .*not a file of shim-signed or shim's packages",
    'efi.img has another EFI/boot/bootx64.efi', only=2)
bad('another loader in the EFI partition', on_iso('boot/grub/efi.img', b'fat' + SHIM + b'MZ mine'), 'efi.img has another EFI/boot/grubx64.efi')
bad('a changed package in pool/', on_iso('pool/main/s/shim/shim-signed_1.51_amd64.deb', deb(binary('shim-signed', '1.51+16.1-2', 'Source: shim-signed (1.51)\n'), {'/x': b'x'})),
    'shim-signed 1.51.16.1-2 .*another file than the one Debian signed')
# A cached package that isn't Debian's is as good as none.
for what, change in (('gone', lambda w: w.cache.clear()),
                     ('changed', lambda w: w.cache.update({name: deb(CACHE[name][0], {'/x': b'x'}) for name in CACHE}))):
    world = World()
    change(world)
    if good(world.run(), f"live-build's cache {what}"):
        if set(world.manifest['iso']['not_compared']) != {
                'EFI/boot/bootia32.efi', 'boot/grub/efi.img', 'boot/grub/x86_64-efi/tar.mod', 'boot/grub/x86_64-efi/fs.lst', 'isolinux/isolinux.bin'}:
            fail(f'cache {what}: {world.manifest["iso"]["not_compared"]}')
        if 'no .deb of isolinux at hand: isolinux/isolinux.bin' not in world.out:
            fail(f'cache {what}: files not compared must be mentioned')
world = World()
world.log += '[2027-01-15 10:03:00] lb binary_memtest \nUnpacking hello (1.0-1) ...\n[2027-01-15 10:03:00] lb binary_disk \n'
world.log = world.log.replace('Unpacking hello (1.0-1) over (1.0-0) ...\n', '')
if good(world.run(), 'a package for the memory test') and ('boot', 'hello') not in [(one['place'], one['name']) for one in world.manifest['packages']]:
    fail('packages of binary_memtest must count')

# The kernel.
bad('another kernel', lambda w: w.iso.update({'live/vmlinuz': b'MZ other'}), "live/vmlinuz is not the system's own")
bad('another initrd', lambda w: w.iso.update({'live/initrd.img': b'other'}), "live/initrd.img is not the system's own")
bad('a kernel under the wrong version', lambda w: w.iso.update({'live/vmlinuz-6.2': KERNEL}), 'live/vmlinuz-6.2 is not')
bad('no kernel', lambda w: [w.iso.pop(name) for name in ('live/vmlinuz', 'live/vmlinuz-6.1')], 'no live/vmlinuz')


def own_kernel(world):
    world.files['/boot/vmlinuz-9'] = b'MZ mine'
    world.iso['live/vmlinuz'] = b'MZ mine'


bad('a kernel from no package', own_kernel, 'live/vmlinuz: no installed package owns /boot/vmlinuz-9')

# Which commit.
bad('another commit', lambda w: setattr(w, 'commit', 'd' * 40), f'built from {COMMIT}, not from dddd')
bad('a dirty checkout', lambda w: w.files.update({path: w.files[path].replace(BUILD.encode(), BUILD.encode() + b'-dirty')
                                                  for path in ('/usr/lib/os-release', '/usr/share/vesper/image.json')}),
    'its checkout had changes')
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


def swapped_program(world):
    # The same version, built from something else.
    world.dist.clear()
    world.own('vesper-search', OWN_VERSION, {'vesper-search': {'/usr/bin/vesper-search': ELF + b'other', '/usr/share/vs/link': ('link', 'x')}}, installed=False)


def themes(world):
    world.own('vesper-themes', '2-1', {'vesper-icons': {'/usr/share/icons/v': b'v'}, 'vesper-cursors': {'/usr/share/icons/c': b'c'}},
              'Built-Using: glue (= 3-1)\n')


bad('another version than built', older, r'vesper-search 0\.1\.0-1\+deb13: not built with a source package in dist/ \(versions there: 0\.2\.0-1\)', 'make deb')
bad('no build at all', lambda w: w.dist.clear(), 'versions there: none')
bad('the same version from other source', swapped_program, r'installed from another \.deb.*1 files differ, for example /usr/bin/vesper-search')
bad('another link in the package', lambda w: w.files.update({'/usr/share/vs/link': ('link', 'y')}), 'for example /usr/share/vs/link')
bad('a missing archive', dist('.orig.', None), r'vesper-search_0\.1\.0\.orig\.tar\.xz is missing', only=1)
bad('a changed archive', dist('.orig.', b'other'), r"orig\.tar\.xz isn't the file its checksum is for")
bad('a changed .deb beside it', dist('.deb', DEBS['pool/main/s/shim/shim-signed_1.51_amd64.deb'], f'vesper-search_{OWN_VERSION}_amd64.deb'), 'versions there: none')
bad('no .dsc', dist('.dsc', None), r'\.dsc is missing', '\\.dsc is for None', 'names no source archive', only=3)
bad('our program overwritten', put('/usr/bin/vesper-search', ELF + b'mine'), r"differ from their package's own.*\n +/usr/bin/vesper-search")
bad('one of several packages of ours differs', lambda w: (themes(w), w.files.update({'/usr/share/icons/c': b'x'}),
                                                          w.files.update({'/var/lib/dpkg/info/vesper-cursors.md5sums': hashlib.md5(b'x').hexdigest().encode() + b'  usr/share/icons/c\n'})),
    'vesper-cursors 2-1: installed from another .deb')
bad('our package without its source package', lambda w: (themes(w), dist('vesper-themes', None)(w)), 'vesper-cursors 2-1: not built', 'vesper-icons 2-1: not built', only=2)
world = World()
themes(world)
if good(world.run(), 'a second source package of ours'):
    if [(one['name'], one['needed_by']) for one in world.manifest['own_sources']] != [
            ('vesper-search', ['vesper-search']), ('vesper-themes', ['vesper-cursors', 'vesper-icons'])]:
        fail(f'own sources: {world.manifest["own_sources"]}')
    if 'vesper-icons' not in next(one for one in world.manifest['sources'] if one['name'] == 'glue')['needed_by']:
        fail('Built-Using of our own package')
world = World()
world.iso['pool/main/v/v.deb'] = world.dist[f'vesper-search_{OWN_VERSION}_amd64.deb']
good(world.run(), 'our package in pool/')
bad('another build of ours in pool/', on_iso('pool/main/v/v.deb', deb(binary('vesper-search', OWN_VERSION), {'/x': b'x'})), 'v.deb is another file than in dist/')
bad('a package called ours that is not', lambda w: w.package('vesper-extra', '1', {'/usr/bin/extra': ELF}), 'vesper-extra 1, needed by vesper-extra')


def no_search(world):
    world.status = [one for one in world.status if 'vesper-search' not in one]
    del world.files['/usr/bin/vesper-search'], world.files['/usr/share/vs/link']


world = World()
no_search(world)
if good(world.run(), 'an ISO without vesper-search') and not re.search("own packages this ISO doesn't have\n +vesper-search", world.out):
    fail('a package of ours that is not in the ISO must be mentioned')

# Files no package accounts for.
bad('an unowned program', put('/opt/thing/run', ELF), r'PROBLEM 1: Compiled programs.*\n +/opt/thing/run \(')
bad('an unowned library in a program folder', put('/usr/lib/libx.so', ELF), r'Compiled programs.*\n +/usr/lib/libx\.so')
bad('a left-over .deb', put('/var/cache/x', deb(binary('x', '1'))), r'Compiled programs or packages.*\n +/var/cache/x')
bad('a program the list tries to excuse', lambda w: (put('/usr/lib/made/a.cache', ELF)(w)), r'/usr/lib/made/a\.cache')
bad('unowned firmware', put('/usr/lib/firmware/b43/ucode5.fw', b'x'), r'Firmware that no package owns.*\n +/usr/lib/firmware/b43/ucode5\.fw')
world = World()
world.package('regdb', '1', {'/usr/lib/firmware/regulatory.db-debian': b'x'}, 'Source: hello (1.0-1)\n')
world.files['/usr/lib/firmware/regulatory.db'] = ('link', '/etc/alternatives/regulatory.db')
world.files['/etc/alternatives/regulatory.db'] = ('link', '/lib/firmware/regulatory.db-debian')
world.files['/usr/lib/firmware/nothing'] = ('link', 'gone')
good(world.run(), "a link to a package's firmware")
bad('a link to firmware kept elsewhere', lambda w: w.files.update({'/usr/lib/firmware/x.fw': ('link', '../../../var/x.fw'), '/var/x.fw': b'x'}), r'Firmware.*\n +/usr/lib/firmware/x\.fw')
world = World()
world.package('pyt', '1', {'/usr/lib/python3/a.py': b'pass\n'}, 'Source: hello (1.0-1)\n')
world.files['/usr/lib/python3/__pycache__/a.cpython-313.opt-1.pyc'] = b'compiled'
good(world.run(), "Python's compiled copy of a package's file")
bad('compiled Python without its source', put('/usr/lib/python3/__pycache__/b.cpython-313.pyc', b'compiled'), 'b.cpython-313.pyc')
bad('an unowned script', put('/usr/bin/fetch', b'#!/bin/sh\n'), r'Files in program folders.*\n +/usr/bin/fetch')
for folder in ('/usr/sbin', '/usr/libexec', '/usr/games', '/opt/thing', '/srv', '/usr/lib64'):
    bad(f'an unowned file in {folder}', put(folder + '/x.txt', b'x'), r'Files in program folders.*\n +' + folder + r'/x\.txt')
bad('an unowned script elsewhere', put('/etc/cron.daily/mine', b'#!/bin/sh\n'), r'Files in program folders, and scripts.*\n +/etc/cron\.daily/mine')
world = World()
world.files['/var/lib/dpkg/info/hello.postinst'] = b'#!/bin/sh\n'
good(world.run(), "a package's own installation script")
bad('an unowned file in /usr/local', put('/usr/local/share/x', b'x'), '/usr/local/share/x')
bad('* stays within a folder', put('/usr/lib/made/deeper/x.cache', b'x'), 'deeper/x.cache')
bad('a file under an odd name', put('/usr/bin/odd "name\\\n\u00fc', b'x'), r'/usr/bin/odd "name\\')
bad('ours, but changed', put('/usr/local/bin/vesper-x', b'#!/bin/sh\nother\n'), 'vesper-x .*not the same as in config/includes.chroot')
bad('left by a removed package', lambda w: w.files.update({'/usr/lib/gone.txt': b'x', '/var/lib/dpkg/info/gone.list': b'/usr/lib/gone.txt\n'}), '/usr/lib/gone.txt')
bad('several things at once', lambda w: (w.replace('glue (= 3-1)', 'glue (= 3-2)'), put('/opt/a', ELF)(w), put('/opt/b', ELF)(w),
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


bad('a link replaced by a program', with_link(ELF + b'mine'), r"its checksums don't cover.*\n +/usr/lib/libhello\.so \(hello-dev 1\.0-1\)")
bad('a link replaced by a file', with_link(b'text'), r"its checksums don't cover.*\n +/usr/lib/libhello\.so")
bad('a link replaced by firmware', with_link(b'fw', '/usr/lib/firmware/x.fw'), r"its checksums don't cover.*\n +/usr/lib/firmware/x\.fw")
bad('a replaced link excused', with_link(ELF + b'mine', more='changed /usr/lib/libhello.so our hook\n'), r"its checksums don't cover.*\n +/usr/lib/libhello\.so")
for world, what in ((World(), 'a link as shipped'), (World(), 'a replaced link, on purpose')):
    with_link(*((('link', 'libhello.so.1'),) if 'shipped' in what else (b'text', '/usr/lib/libhello.so', 'changed /usr/lib/libhello.so our hook\n')))(world)
    good(world.run(), what)


def setting(shipped, now):
    def change(world):
        digest = hashlib.md5(shipped).hexdigest()
        world.package('conf', '1', {'/etc/conf': now, '/usr/share/conf.txt': b'x'}, f'Source: hello (1.0-1)\nConffiles:\n /etc/conf {digest}\n /etc/gone {digest} obsolete\n')
    return change


bad('a setting replaced by a program', setting(b'a=1', ELF), r"its checksums don't cover.*\n +/etc/conf \(conf 1\)")
for what, change in (('a changed setting', setting(b'a=1', b'a=2')), ('a program shipped in /etc', setting(ELF, ELF))):
    world = World()
    change(world)
    good(world.run(), what)
bad('checksums deleted, program overwritten', lambda w: (w.files.pop('/var/lib/dpkg/info/hello.md5sums'), put('/usr/bin/hello', ELF + b'mine')(w)),
    r'or their checksums, is missing.*\n +hello 1\.0-1: no checksums of its files')
bad('checksums emptied', put('/var/lib/dpkg/info/hello.md5sums', b''), r'hello 1\.0-1: no checksums of its files')
bad('one checksum deleted, program overwritten', lambda w: (put('/var/lib/dpkg/info/libfoo1:amd64.md5sums', b'0' * 32 + b'  usr/share/other\n')(w), put('/usr/lib/libfoo.so.1', ELF + b'mine')(w)),
    r"its checksums don't cover.*\n +/usr/lib/libfoo\.so\.1")
bad('all checksums gone', without('md5sums$'), 'hello 1.0-1: no checksums', 'vesper-search .*: no checksums', only=10)
world = World()
world.package('only-links', '1', {'/usr/share/only': ('link', 'x')}, 'Source: hello (1.0-1)\n')
good(world.run(), 'a package of links has no checksums')
# A package that diverts another's file keeps its own at that place.
def diverter(world):
    world.package('wrapper', '1', {'/usr/bin/hello': b'#!/bin/sh\nhello.real\n'}, 'Source: hello (1.0-1)\n')
    world.files['/usr/bin/hello.real'] = ELF + b'hello'
    world.files['/var/lib/dpkg/diversions'] += b'/usr/bin/hello\n/usr/bin/hello.real\nwrapper\n'


world = World()
diverter(world)
good(world.run(), 'a diversion by a package')
bad('the diverting package\'s file overwritten', lambda w: (diverter(w), put('/usr/bin/hello', b'#!/bin/sh\nmine\n')(w)), r'/usr/bin/hello \(wrapper 1\)')
bad('a diverted file overwritten', put('/usr/lib/os-release.debian', b'NAME=Other\n'), r'/usr/lib/os-release\.debian \(base-files')
world = World()
world.files['/usr/sbin/bar'] = b'#!/bin/sh\nours\n'
world.known += 'changed /usr/sbin/bar our hook\n'
good(world.run(), 'a file changed on purpose')
world = World()
world.files['/etc/issue'] = b'Vesper\n'
del world.files['/usr/share/doc/a b\\c "d"']
if good(world.run(), 'a changed setting and a removed document') and 'a b' not in world.out:
    fail('a removed file must be mentioned')
# Moved to another package: the old one's checksums stay behind, the list doesn't.
world = World()
world.files['/var/lib/dpkg/info/hello.md5sums'] += b'0' * 32 + b'  usr/sbin/bar\n'
good(world.run(), 'a file another package took over')

# Vesper's own source.
LOCK = 'src/vesper-search/Cargo.lock'
bad('a crate without a checksum', lambda w: w.repo.update({LOCK: re.sub(b'checksum.*\n', b'', w.repo[LOCK])}), 'zbus 5.1.0 .*no checksum')
bad('a crate from elsewhere', lambda w: w.repo.update({LOCK: w.repo[LOCK].replace(b'registry+https://github.com/rust-lang/crates.io-index', b'git+https://example.invalid/x')}), 'zbus 5.1.0 comes from git')
bad('Fluent without a pin', lambda w: w.repo.update({'tools/fetch-fluent.sh': b'COMMIT=main\n'}), 'fetch-fluent.sh: no COMMIT')
bad('another Fluent archive', lambda w: w.repo.update({'config/includes.chroot/usr/src/vesper/fluent-icon-theme.tar.gz': b'x'}), "isn't the pinned archive")


# What it can't work with at all.
def impossible(what, change, words):
    world = World()
    change(world)
    world.run()
    if world.code != 2 or not re.search(words, world.out) or world.manifest or world.unowned:
        fail(f'{what}: exit status {world.code}\n{world.out}')


impossible('an image cut short', lambda w: w.env.update(CUT='1'), 'ends in the middle of')
impossible('no package database', lambda w: w.status.clear(), 'no package database')
impossible('a broken .deb', on_iso('pool/main/x.deb', b'nonsense'), 'x.deb is not a Debian package')
impossible('no tools', lambda w: w.env.update(PATH='/nowhere'), 'xorriso is not installed')

# The real lists: every line of the known files has a reason and parses, and the real pins hold.
world = World()
world.known = (REPO / 'tools/source-bundle.known').read_text() + 'made /usr/lib/made/*.cache a hook\n'
world.repo[LOCK] = (REPO / LOCK).read_bytes()
if good(world.run(), "the repository's own lists"):
    names = re.findall('^name = ', world.repo[LOCK].decode(), re.M)
    if len(world.manifest['crates']) != len(names) - 1:
        fail(f'{len(world.manifest["crates"])} crates of {len(names) - 1}')

sys.exit(1 if failures else 0)
PY

real_path=
if command -v mksquashfs >/dev/null 2>&1 && command -v unsquashfs >/dev/null 2>&1 &&
	command -v xorriso >/dev/null 2>&1; then
	real_path=$PATH
else
	echo 'note: xorriso and squashfs-tools are not installed; only stand-ins are used'
fi
REAL_PATH=$real_path PATH="$work/bin:$PATH" python3 -I "$work/test.py" "$work" "$PWD"

# CI checks every ISO it builds, with the source packages of the packages in it.
grep -q 'pattern: "\*-source"' .github/workflows/build-iso.yml ||
	{ echo "FAIL: CI must fetch the source packages of Vesper's own packages" >&2; exit 1; }
awk '/^ *run: make iso / { iso = NR } /^ *run: make sources$/ { list = NR } /steps\.sources\.outcome != .success./ { gate = NR }
	END { exit !(iso && list > iso && gate > list) }' .github/workflows/build-iso.yml ||
	{ echo 'FAIL: CI must run make sources after make iso and fail on its result' >&2; exit 1; }
echo 'source_bundle_test: ok'
