#!/bin/sh
# repository_test.sh: tools/repo/repository.py on small made-up packages: what gets in, what is
# refused, what promoting and signing do, that nothing unsigned is trusted, and that an upload
# which is cut off after any file leaves a repository in which a computer finds everything and
# from which the work can go on. gpg and gpgv are stand-ins here;
# tests/packages/update-repository.sh uses the real ones, and the real apt.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
# Stand-ins: the "signature" is a checksum of the key's name and the text, a keyring the name.
cat >"$work/bin/gpg" <<'END'
#!/bin/sh
echo "$*" >>"$GPG_LOG"
while [ $# -gt 1 ]; do
	case $1 in --output) out=$2 ;; --local-user) key=$2 ;; esac
	shift
done
sum=$({ echo "$key"; cat "$1"; } | cksum)
{ printf -- '-----BEGIN PGP SIGNED MESSAGE-----\nHash: SHA512\n\n'; cat "$1"; printf -- '-----BEGIN PGP SIGNATURE-----\n\n%s\n-----END PGP SIGNATURE-----\n' "$sum"; } >"$out"
END
cat >"$work/bin/gpgv" <<'END'
#!/bin/sh
[ "$1 $2 $3 $4 $6 $7 $#" = "--quiet --status-fd 2 --keyring --output - 8" ] || exit 2
text=$(sed '1,3d;/^-----BEGIN PGP SIGNATURE/,$d' "$8")
sum=$({ cat "$5"; echo "$text"; } | cksum)
echo '[GNUPG:] NEWSIG' >&2
[ "$(sed '1,/^-----BEGIN PGP SIGNATURE/d;/^$/d;/^-----END/d' "$8")" = "$sum" ] || { echo '[GNUPG:] BADSIG x' >&2; exit 1; }
printf '[GNUPG:] KEY_CONSIDERED x 0\n[GNUPG:] %s x\n[GNUPG:] VALIDSIG x\n' "${GPGV_SAYS:-GOODSIG}" >&2
echo "$text"
exit "${GPGV_EXIT:-0}"
END
chmod +x "$work/bin/gpg" "$work/bin/gpgv"
echo KEY >"$work/keyring"
export GPG_LOG="$work/gpg.log"
PATH="$work/bin:$PATH" python3 -IB - "$work" "${REPOSITORY:-tools/repo/repository.py}" <<'PY'
import contextlib
import gzip
import hashlib
import importlib.util
import io
import lzma
import os
import shutil
import subprocess
import sys
import tarfile
import unittest
import unittest.mock
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from pathlib import Path

WORK, TOOL = Path(sys.argv.pop(1)), str(Path(sys.argv.pop(1)).resolve())
KEYRING = '--keyring', WORK / 'keyring'
# The tool itself, for damage that it would write in the right form.
spec = importlib.util.spec_from_file_location('repository', TOOL)
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def tar(files, pax=None):
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode='w') as archive:
        for name, data in files:
            member = tarfile.TarInfo(name)
            if data is None:
                member.type, member.linkname = tarfile.SYMTYPE, 'control'
            member.size = len(data or b'')
            member.pax_headers = pax or {}
            archive.addfile(member, io.BytesIO(data or b''))
    return out.getvalue()


def ar(members):
    out = b'!<arch>\n'
    for name, data in members:
        out += f'{name:<16}{0:<12}{0:<6}{0:<6}{100644:<8}{len(data):<10}`\n'.encode() + data + b'\n' * (len(data) % 2)
    return out


def package(folder, name='vesper-one', version='1.0-1+deb13', arch='all', code='code', build='1', source=None, extra='',
            compress=('xz', lzma.compress), with_source=True, filename=None, makes=None, members=None, more=()):
    """A .deb and its source package, as a build leaves them. build: bytes that differ without a
    change; makes: what the source says it makes; members, more: other parts of the .deb."""
    folder.mkdir(parents=True, exist_ok=True)
    control = f'Package: {name}\nVersion: {version}\nArchitecture: {arch}\n{extra}Maintainer: T <t@example.invalid>\n' \
              f'Description: a test\n Its longer\n .\n words.\n'
    if source:
        control = control.replace('Version:', f'Source: {source}\nVersion:', 1)
    deb = folder / (filename or f'{name}_{version}_{arch}.deb')
    parts = [('debian-binary', b'2.0\n'),
             (f'control.tar.{compress[0]}', compress[1](tar([('./control', control.encode()), *more]))),
             ('data.tar.xz', lzma.compress((code + build).encode()))]
    deb.write_bytes(ar(members(parts) if members else parts))
    if with_source:
        origin, _, its_version = (source or name).partition(' ')
        its_version = its_version.strip('()') or version
        archive = folder / f'{origin}_{its_version}.tar.xz'
        archive.write_bytes(lzma.compress(code.encode()))
        data = archive.read_bytes()
        (folder / f'{origin}_{its_version}.dsc').write_text(
            f'Format: 3.0 (native)\nSource: {origin}\nBinary: {makes or name}\nArchitecture: all\nVersion: {its_version}\n'
            f'Checksums-Sha1:\n 0 0 x\nChecksums-Sha256:\n {sha(data)} {len(data)} {archive.name}\nFiles:\n 0 0 x\n')
    return deb


class Computer:
    """apt, as far as it matters: reads InRelease once, then what that names, by checksum."""
    def __init__(self, folder, suite='trixie-testing'):
        self.folder, self.dist = folder, folder / 'dists' / suite
        self.release = (self.dist / 'InRelease').read_text()

    def update(self):
        listed = [line.split() for line in self.release.split('SHA256:\n')[1].split('-----')[0].splitlines()]
        found = {}
        for checksum, size, name in listed:
            data = (self.dist / name).parent.joinpath('by-hash/SHA256', checksum).read_bytes()
            assert sha(data) == checksum and len(data) == int(size), name
            if name.endswith('binary-amd64/Packages.gz'):
                for block in gzip.decompress(data).decode().strip().split('\n\n'):
                    fields = dict(line.split(': ', 1) for line in block.split('\n') if line[0] != ' ')
                    assert sha((self.folder / fields['Filename']).read_bytes()) == fields['SHA256']
                    found[fields['Package']] = fields['Version']
        return found


class Test(unittest.TestCase):
    def setUp(self):
        self.at = WORK / self.id().split('.')[-1]
        self.at.mkdir()
        self.repo, self.dist, self.out = (self.at / name for name in ('repo', 'dist', 'out'))
        self.day = 1

    def run_tool(self, command, *arguments):
        """One command. Dates are days in January 2027, one more for each release."""
        words = [command, *map(str, arguments)]
        if command in ('start', 'reuse', 'check', 'sign', 'publish') and '--keyring' not in words:
            words += map(str, KEYRING)
        if command in ('start', 'release', 'sign') and '--now' not in words:
            words += ['--now', f'2027-01-{self.day:02}T12:00:00']
        return subprocess.run([sys.executable, '-IB', TOOL, *words], capture_output=True, text=True)

    def ok(self, *arguments):
        done = self.run_tool(*arguments)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout

    def refused(self, words, *arguments):
        folders = self.repo, self.out, self.dist
        before = [self.files(folder) for folder in folders]
        done = self.run_tool(*arguments)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn(words, done.stderr)
        self.assertNotIn('Traceback', done.stderr)
        self.assertEqual(before, [self.files(folder) for folder in folders], 'it refused, but changed something')

    def files(self, folder):
        return {path.relative_to(folder).as_posix(): path.read_bytes() for path in folder.rglob('*') if path.is_file()}

    def sign(self):
        self.day += 1
        self.ok('release', self.repo)
        new = [word for path in sorted((self.repo / 'dists').iterdir()) if not (self.repo / 'from' / path.name).exists()
               for word in ('--new', path.name)]
        self.ok('sign', self.repo, 'KEY', *new)

    def finish(self):
        self.sign()
        return self.ok('publish', self.repo, self.out)

    def first(self):
        """vesper-one and vesper-two published on trixie-testing."""
        package(self.dist)
        package(self.dist, 'vesper-two', arch='amd64')
        self.ok('start', self.out, self.repo, '--first')
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        self.finish()

    def again(self, *options):
        """As each later release starts: with what is published, and an empty build folder."""
        shutil.rmtree(self.repo)
        shutil.rmtree(self.dist, ignore_errors=True)
        return self.ok('start', self.out, self.repo, *options)

    def update(self, suite='trixie-testing', version='1.1-1+deb13', **options):
        """A new version of vesper-one, or of what options say, published."""
        self.again()
        package(self.dist, version=version, code=version, **options)
        self.ok('add', self.repo, suite, self.dist)
        return self.finish()

    def index(self, suite='trixie-testing'):
        return (self.repo / 'dists' / suite / 'main/binary-amd64/Packages').read_text()

    # ---- the way it is meant to go ----

    def test_first_release(self):
        self.refused('--first, if that is right', 'start', self.out, self.repo)
        self.first()
        self.assertEqual(Computer(self.out).update(), {'vesper-one': '1.0-1+deb13', 'vesper-two': '1.0-1+deb13'})
        release = (self.out / 'dists/trixie-testing/Release').read_text()
        for line in ('Origin: Vesper', 'Suite: trixie-testing', 'Codename: trixie-testing', 'Date: Sat, 02 Jan 2027 12:00:00 UTC',
                     'Valid-Until: Sat, 23 Jan 2027 12:00:00 UTC', 'Acquire-By-Hash: yes', 'Architectures: amd64', 'Components: main'):
            self.assertIn(line + '\n', release)
        packages = self.index()
        self.assertIn('Description: a test\n Its longer\n .\n words.\n', packages)
        self.assertEqual(packages.count('Package: '), 2)
        packed = (self.out / 'dists/trixie-testing/main/binary-amd64/Packages.gz').read_bytes()
        self.assertEqual(packed[4:8], bytes(4), 'the same list gives the same file at any time')
        sources = (self.out / 'dists/trixie-testing/main/source/Sources').read_text()
        self.assertIn('Package: vesper-one\n', sources)
        self.assertIn('Directory: pool/main/v/vesper-one\n', sources)
        dsc = (self.dist / 'vesper-one_1.0-1+deb13.dsc').read_bytes()
        self.assertIn(f'\n {sha(dsc)} {len(dsc)} vesper-one_1.0-1+deb13.dsc\n', sources)
        self.assertNotIn('Sha1', sources)
        for name in ('vesper-one_1.0-1+deb13.dsc', 'vesper-one_1.0-1+deb13.tar.xz', 'vesper-one_1.0-1+deb13_all.deb'):
            self.assertEqual((self.out / 'pool/main/v/vesper-one' / name).read_bytes(), (self.dist / name).read_bytes())
        self.assertEqual([path for path in self.out.rglob('.*')], [])
        self.assertIn('--local-user KEY', (WORK / 'gpg.log').read_text())
        self.assertIn('ok, 6 files listed, 6 of them here', self.ok('check', self.repo))
        shutil.rmtree(self.repo)
        self.refused('this is not the first', 'start', self.out, self.repo, '--first')
        # Without --now, dates are of now, in UTC, wherever the computer is.
        self.ok('start', self.out, self.repo, '--expired')
        environment = {**os.environ, 'TZ': 'XXX-9'}
        subprocess.run([sys.executable, '-IB', TOOL, 'release', self.repo], env=environment, check=True, capture_output=True)
        said = next(line for line in (self.repo / 'dists/trixie-testing/Release').read_text().split('\n') if line.startswith('Date: '))
        self.assertLess(abs(datetime.strptime(said, 'Date: %a, %d %b %Y %H:%M:%S UTC') - datetime.now(timezone.utc).replace(tzinfo=None)),
                        timedelta(minutes=5))

    def test_next_release_needs_only_the_new_files(self):
        self.first()
        old = Computer(self.out)
        self.assertIn('begins with trixie-testing of Sat, 02 Jan 2027', self.again())
        self.refused('is not empty', 'start', self.out, self.repo)
        package(self.dist, version='1.1-1+deb13', code='new')
        self.assertIn('gets vesper-one 1.1-1+deb13\n', self.ok('add', self.repo, 'trixie-testing', self.dist))
        said = self.finish()
        self.assertNotIn('vesper-two', said)
        self.assertTrue(said.splitlines()[-2].endswith('InRelease'), said)
        self.assertEqual(Computer(self.out).update(), {'vesper-one': '1.1-1+deb13', 'vesper-two': '1.0-1+deb13'})
        # Who read the older list a moment ago still finds all of it.
        self.assertEqual(old.update()['vesper-one'], '1.0-1+deb13')

    def test_renewing_the_signature(self):
        self.first()
        self.again()
        said = self.finish()
        self.assertEqual(said.splitlines()[1:], ['dists/trixie-testing/Release', 'dists/trixie-testing/InRelease', 'repository: 2 files published'])
        self.assertIn('Date: Sun, 03 Jan 2027', Computer(self.out).release)
        for days in ('0', '61'):
            self.refused('days', 'release', self.repo, '--days', days)
        self.assertEqual(Computer(self.out).update()['vesper-one'], '1.0-1+deb13')

    def test_dates_are_in_utc(self):
        self.first()
        self.ok('release', self.repo, '--now', '2027-01-04T01:00:00+05:00')
        self.assertIn('Date: Sun, 03 Jan 2027 20:00:00 UTC', (self.repo / 'dists/trixie-testing/Release').read_text())

    def test_promote(self):
        self.first()
        self.again()
        self.assertIn('trixie gets vesper-one 1.0-1+deb13, vesper-two', self.ok('promote', self.repo, 'trixie-testing', 'trixie'))
        self.assertNotIn('pool/', self.finish())
        self.assertEqual(Computer(self.out, 'trixie').update(), Computer(self.out).update())
        # The next version is on testing only, and the same number with other contents is refused there too.
        self.update()
        self.assertEqual(Computer(self.out, 'trixie').update()['vesper-one'], '1.0-1+deb13')
        self.assertEqual(Computer(self.out).update()['vesper-one'], '1.1-1+deb13')
        # trixie gets nothing that wasn't on testing, neither from a build nor from a promotion right after it.
        package(self.dist, version='1.2-1+deb13', code='new')
        self.assertEqual(self.run_tool('add', self.repo, 'trixie', self.dist).returncode, 2)
        self.refused('does not get its packages from trixie', 'promote', self.repo, 'trixie', 'trixie-testing')
        self.again()
        package(self.dist, version='1.2-1+deb13', code='new')
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        self.ok('promote', self.repo, 'trixie-testing', 'trixie')
        self.ok('release', self.repo)
        self.refused('vesper-one 1.2-1+deb13 was not on trixie-testing before', 'sign', self.repo, 'KEY')
        self.assertEqual(self.run_tool('promote', self.repo, 'trixie-testing', 'other').returncode, 2)

    def test_promote_from_nothing(self):
        self.repo.mkdir()
        self.refused('there is no trixie-testing', 'promote', self.repo, 'trixie-testing', 'trixie')

    def test_a_version_that_no_list_has_any_more(self):
        """1.0 was published, then 1.1. If 1.1 ever goes, 1.0 still can't come back changed."""
        self.first()
        self.update()
        memory = tool.Repository(self.repo).memory()
        old = 'pool/main/v/vesper-one/vesper-one_1.0-1+deb13_all.deb'
        self.assertNotIn(old, self.index())
        self.assertEqual(memory[old], sha((self.out / old).read_bytes()))
        self.assertIn(old, (self.out / 'dists/trixie-testing/main/published').read_text())
        self.again()
        for options in ({}, {'arch': 'amd64'}, {'source': 'vesper-other (1.0-1+deb13)'}):
            shutil.rmtree(self.dist, ignore_errors=True)
            package(self.dist, code='another', **options)
            self.refused('published with other contents', 'add', self.repo, 'trixie-testing', self.dist)

    def test_one_version_for_two_architectures(self):
        package(self.dist)
        package(self.dist, arch='amd64')
        self.repo.mkdir()
        self.refused('published with other contents', 'add', self.repo, 'trixie-testing', self.dist)

    def test_what_a_source_no_longer_makes(self):
        package(self.dist, makes='vesper-one, vesper-data')
        package(self.dist, 'vesper-data', source='vesper-one', with_source=False)
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        self.finish()
        # Forgotten: the source still says it makes it.
        self.again()
        package(self.dist, version='1.1-1+deb13', code='new', makes='vesper-one, vesper-data')
        self.refused('vesper-data is missing', 'add', self.repo, 'trixie-testing', self.dist)
        package(self.dist, version='1.1-1+deb13', code='new')
        self.assertIn('no vesper-data any more', self.ok('add', self.repo, 'trixie-testing', self.dist))
        self.finish()
        self.assertEqual(Computer(self.out).update(), {'vesper-one': '1.1-1+deb13'})

    def test_what_a_build_also_leaves(self):
        """Debugging symbols and the installer aren't published, and don't stop it."""
        package(self.dist, extra='Depends: vesper-two (>= 1), libc6\n', compress=('gz', gzip.compress))
        package(self.dist, 'vesper-one-dbgsym', source='vesper-one', with_source=False)
        package(self.dist, 'calamares')
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        self.assertEqual(self.index().count('Package: '), 1)
        self.assertIn('Depends: vesper-two (>= 1), libc6\n', self.index())
        self.assertIn('nothing new', self.ok('add', self.repo, 'trixie-testing', self.dist))

    def test_source_with_another_name_and_version(self):
        package(self.dist, 'vesper-tool', version='2-1', source='vesper-one (1.0-1+deb13)')
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        self.sign()
        self.assertTrue((self.repo / 'pool/main/v/vesper-one/vesper-tool_2-1_all.deb').is_file())

    def test_package_becomes_architecture_all(self):
        self.first()
        self.update(name='vesper-two')
        self.assertEqual(self.index().count('Package: vesper-two\n'), 1)

    def test_versions_in_debians_order(self):
        for old, new in (('0.9-1', '0.10-1'), ('1.0~rc1-1', '1.0-1'), ('1.0-1', '1.0-1+deb13'), ('1.0-9', '1.0-10'), ('1.0-1', '1.0a-1')):
            with self.subTest(old=old, new=new):
                self.assertTrue(tool.higher(new, old))
                self.assertFalse(tool.higher(old, new))

    def test_reuse(self):
        self.first()
        self.again()
        ours = package(self.dist, build='another compiler')
        new = package(self.dist, 'vesper-three')
        package(self.dist, 'calamares')
        kept, published = new.read_bytes(), self.out / 'pool/main/v/vesper-one' / ours.name
        self.assertIn('1 files taken', self.ok('reuse', self.repo, self.dist, self.out))
        self.assertEqual(ours.read_bytes(), published.read_bytes())
        self.assertEqual(new.read_bytes(), kept)
        self.assertIn('gets vesper-three', self.ok('add', self.repo, 'trixie-testing', self.dist))
        # A change that forgot its new version isn't taken back in silence.
        package(self.dist, code='changed')
        self.refused('give it a new version', 'reuse', self.repo, self.dist, self.out)
        package(self.dist, build='another compiler')
        published.write_bytes(b'broken')
        self.refused('as it was published', 'reuse', self.repo, self.dist, self.out)
        published.unlink()
        self.refused('as it was published', 'reuse', self.repo, self.dist, self.out)

    def test_reuse_trusts_only_what_was_signed(self):
        self.first()
        self.again()
        package(self.dist, build='another compiler')
        evil = package(self.at / 'evil', code='evil')
        published = self.out / 'pool/main/v/vesper-one' / evil.name
        good = sha(published.read_bytes())
        shutil.copyfile(evil, published)
        for part in ('dists', 'from'): # a list that names the evil one
            index = self.repo / part / 'trixie-testing/main/binary-amd64/Packages'
            index.write_text(index.read_text().replace(good, sha(evil.read_bytes())))
        self.refused('is not what was signed', 'reuse', self.repo, self.dist, self.out)

    def test_reuse_with_a_new_package_of_an_old_source(self):
        self.first()
        package(self.dist, 'vesper-extra', source='vesper-one', with_source=False)
        self.refused('new in a version that is published', 'reuse', self.repo, self.dist, self.out)

    # ---- what may not get in ----

    def test_what_may_not_get_in(self):
        self.first()
        x = {'name': 'vesper-x'}
        for words, options in (
            ('only vesper-*', {'name': 'libfoo'}), ('only vesper-*', {'name': 'vesper'}),
            ('comes from a source that is not ours', {**x, 'source': 'other'}),
            ('has no source beside it', {**x, 'with_source': False}),
            ("for 'riscv64'", {**x, 'arch': 'riscv64'}),
            ('holds vesper-x', {**x, 'filename': 'vesper-y_1.0-1+deb13_all.deb'}),
            ("'1:1.0'", {**x, 'version': '1:1.0'}),
            ('cannot read control.tar.zst', {**x, 'compress': ('zst', bytes)}),
            ('published with other contents', {'code': 'changed'}),
            ('published with other contents', {'build': 'another compiler'}),
            ('is not newer than', {'version': '0.9-1+deb13'}), ('is not newer than', {'version': '1.0~rc1-1+deb13'}),
            # What takes another package's place.
            ('Provides: libc6', {**x, 'extra': 'Provides: vesper-y, libc6 (= 99)\n'}),
            ('Replaces: sudo', {**x, 'extra': 'Replaces: vesper-y | sudo\n'}),
            ('Replaces: desktop-base', {**x, 'extra': 'Replaces: desktop-base\n'}),
            ('Conflicts: apt', {**x, 'extra': 'Conflicts: apt\n'}), ('Breaks: apt', {**x, 'extra': 'Breaks:\n apt\n'}),
            ('says it is essential', {**x, 'extra': 'Essential: yes\n'}), ('says it is protected', {**x, 'extra': 'Protected: yes\n'}),
            # What apt or dpkg would read in another way than this tool.
            ('not a control file', {**x, 'extra': 'package: libc6\n'}), ('not a control file', {**x, 'extra': 'provides: libc6\n'}),
            ('not a control file', {**x, 'extra': 'Package: libc6\n'}), ('do not belong there', {**x, 'extra': 'Section: x\rPackage: libc6\n'}),
            ('do not belong there', {**x, 'extra': 'Section: x\n y\rPackage: libc6\n'}), ('not a control file', {**x, 'extra': 'Sha256: x\n'}),
            ('only the list may say', {**x, 'extra': 'SHA256: x\n'}), ('only the list may say', {**x, 'extra': 'Sha512: x\n'}),
            ('only the list may say', {**x, 'extra': 'Filename: x\n'}), ('says it is important', {**x, 'extra': 'Important: yes\n'}),
            ('has 2 entries', {**x, 'extra': 'Section: x\n\nSection: y\n'}),
            *(('does not belong beside its control file', {**x, 'more': [(name, b'Package: libfoo\n')]})
              for name in ('control', './a/../control', './d/control', '/control', './control\0', './other')),
            ('does not belong beside its control file', {**x, 'more': [('./postinst', None)]}), # a link
            ('does not belong beside its control file', # a name that not every program reads the same way
             {**x, 'compress': ('xz', lambda data: lzma.compress(tar([('./control', b'Package: libfoo\n')], {'comment': 'x'})))}),
            ('or something after it', {**x, 'compress': ('xz', lambda data: lzma.compress(data + tar([('./control', b'x')])))}),
            ('has other parts', {**x, 'members': lambda parts: parts[1:]}),
            ('has other parts', {**x, 'members': lambda parts: parts + parts[1:2]}),
            ('has other parts', {**x, 'members': lambda parts: [parts[0], parts[1], ('other', b'x')]}),
            ('cannot read data.tar.xz', {**x, 'members': lambda parts: [parts[0], parts[2], parts[2]]}),
        ):
            with self.subTest(words=words, **{key: str(value) for key, value in options.items()}):
                shutil.rmtree(self.dist)
                package(self.dist, **options)
                self.refused(words, 'add', self.repo, 'trixie-testing', self.dist)
        shutil.rmtree(self.dist)
        self.dist.mkdir()
        self.refused('no packages', 'add', self.repo, 'trixie-testing', self.dist)
        package(self.dist, 'vesper-x')
        (self.dist / 'vesper-x_1.0-1+deb13.tar.xz').write_bytes(b'other')
        self.refused('missing or not the file', 'add', self.repo, 'trixie-testing', self.dist)
        (self.dist / 'vesper-x_1.0-1+deb13.tar.xz').unlink()
        self.refused('missing or not the file', 'add', self.repo, 'trixie-testing', self.dist)
        dsc = package(self.dist, 'vesper-x').with_name('vesper-x_1.0-1+deb13.dsc')
        dsc.write_text(dsc.read_text().replace(' vesper-x_', ' ../vesper-x_'))
        self.refused('a file that cannot be', 'add', self.repo, 'trixie-testing', self.dist)
        dsc = package(self.dist, 'vesper-x').with_name('vesper-x_1.0-1+deb13.dsc')
        good, line = dsc.read_text(), next(line for line in dsc.read_text().split('\n') if line.endswith('.tar.xz'))
        for words, text in (('twice', good.replace(line, f'{line}\n {"0" * 64} 1 vesper-x_1.0-1+deb13.tar.xz')),
                            ('only the list may say', good + 'Filename: x\n'), ('do not belong there', good.replace('Format: 3.0', 'Format: 3\r0'))):
            dsc.write_bytes(text.encode())
            self.refused(words, 'add', self.repo, 'trixie-testing', self.dist)
        archive = package(self.dist, 'vesper-x').with_name('vesper-x_1.0-1+deb13.tar.xz')
        archive.rename(self.at / 'archive')
        archive.symlink_to(self.at / 'archive')
        self.refused('missing or not the file', 'add', self.repo, 'trixie-testing', self.dist)
        archive.unlink()
        deb = package(self.dist, 'vesper-x')
        whole = deb.read_bytes()
        for words, data in (('not a Debian package', b'nothing'), ('is damaged', whole[:-20]), ('is damaged', whole[:40]),
                            ('is damaged', whole.replace(b'100644  4         ', b'100644  -60       ', 1))):
            deb.write_bytes(data)
            self.refused(words, 'add', self.repo, 'trixie-testing', self.dist)
        self.assertEqual(self.run_tool('add', self.repo, 'sid', self.dist).returncode, 2)

    def test_what_a_package_may_claim(self):
        package(self.dist, 'vesper-defaults', extra='Replaces:\n desktop-base,\n vesper-old (<< 2)\nEssential: no\n')
        self.ok('add', self.repo, 'trixie-testing', self.dist)

    def test_source_changed_but_not_the_package(self):
        self.first()
        kept = (self.dist / 'vesper-one_1.0-1+deb13_all.deb').read_bytes()
        package(self.dist, code='changed').write_bytes(kept)
        self.refused('the source vesper-one 1.0-1+deb13 is published with other contents', 'add', self.repo, 'trixie-testing', self.dist)

    # ---- the storage isn't trusted ----

    def test_a_changed_storage(self):
        """Whoever can write there, without the key, gets nothing signed."""
        self.first()
        good, dist = self.at / 'good', self.out / 'dists/trixie-testing'
        shutil.copytree(self.out, good)
        shutil.rmtree(self.repo)
        listed = next((dist / 'main/binary-amd64/by-hash/SHA256').iterdir())

        def swap(old, new):
            signed = dist / 'InRelease'
            signed.write_text(signed.read_text().replace(old, new))
        for words, damage in (
            ('no valid signature', lambda: (dist / 'InRelease').write_text('garbage')),
            ('no valid signature', lambda: swap('2027', '2028')),
            ('is not the one that was signed', lambda: listed.write_bytes(b'x')),
            ('No such file', listed.unlink),
            ('not a suite of ours', lambda: shutil.copytree(dist, self.out / 'dists/sid')),
            ('the signed list of another suite', lambda: shutil.copytree(dist, self.out / 'dists/trixie')),
        ):
            with self.subTest(words=words):
                shutil.rmtree(self.out)
                shutil.copytree(good, self.out)
                damage()
                self.refused(words, 'start', self.out, self.repo)
                self.assertFalse(self.repo.exists())
        # The lists beside, which nothing has signed, and what an upload left don't count.
        shutil.rmtree(self.out)
        shutil.copytree(good, self.out)
        for name in ('main/binary-amd64/Packages', 'main/source/Sources.gz', 'Release', '.InRelease.part'):
            (dist / name).write_text('Package: libfoo\n')
        self.ok('start', self.out, self.repo)
        self.finish()
        self.assertEqual(Computer(self.out).update(), Computer(good).update())
        self.assertNotIn('libfoo', (dist / 'main/binary-amd64/Packages').read_text())

    def test_an_expired_state(self):
        self.first()
        self.day = 23
        self.again()
        self.day = 24
        shutil.rmtree(self.repo)
        self.refused('--expired', 'start', self.out, self.repo)
        self.ok('start', self.out, self.repo, '--expired')

    def test_damage_in_the_second_suite(self):
        self.first()
        self.again()
        self.ok('promote', self.repo, 'trixie-testing', 'trixie')
        self.finish()
        shutil.rmtree(self.repo)
        next((self.out / 'dists/trixie-testing/main/source/by-hash/SHA256').iterdir()).write_bytes(b'x')
        self.refused('trixie-testing: main/source', 'start', self.out, self.repo)
        self.assertFalse(self.repo.exists(), 'nothing is begun')

    def test_a_key_that_no_longer_counts(self):
        """gpgv says yes to it, and tells only in other words."""
        self.first()
        shutil.rmtree(self.repo)
        for said in ('EXPKEYSIG', 'REVKEYSIG', 'EXPSIG', 'GOODSIG x\n[GNUPG:] NEWSIG\n[GNUPG:] GOODSIG'):
            with self.subTest(said=said), unittest.mock.patch.dict(os.environ, GPGV_SAYS=said):
                self.refused('no valid signature', 'start', self.out, self.repo)
        # Good words, and still it failed: it couldn't write all of the text, say.
        with unittest.mock.patch.dict(os.environ, GPGV_EXIT='2'):
            self.refused('no valid signature', 'start', self.out, self.repo)

    def test_what_the_signer_must_know(self):
        """Without from/ this looks like a first release, and with an old one like the last state."""
        self.first()
        self.again()
        self.ok('release', self.repo)
        self.refused('--expired', 'sign', self.repo, 'KEY', '--now', '2027-01-24T12:00:00')
        self.assertIn('builds on trixie-testing of Sat, 02 Jan 2027', self.ok('sign', self.repo, 'KEY'))
        self.refused('new, never published: nothing', 'sign', self.repo, 'KEY', '--new', 'trixie-testing')
        self.ok('promote', self.repo, 'trixie-testing', 'trixie')
        self.ok('release', self.repo)
        self.refused('new, never published: trixie ', 'sign', self.repo, 'KEY')
        self.ok('sign', self.repo, 'KEY', '--new', 'trixie')
        shutil.rmtree(self.repo)
        package(self.dist, code='another')
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        self.ok('release', self.repo)
        self.refused('new, never published: trixie-testing', 'sign', self.repo, 'KEY')

    def test_changed_after_the_start(self):
        """What a build job hands over is checked again by the one that signs."""
        self.first()
        self.again()
        old = self.repo / 'from/trixie-testing'
        signed = (old / 'InRelease').read_text()
        for words, damage in (
            ('is not what was signed', lambda: (old / 'main/binary-amd64/Packages').write_text('')),
            ('is not what was signed', lambda: (old / 'more').write_text('')),
            ('is not what was signed', lambda: (self.repo / 'from/more').write_text('')),
            ('no valid signature', lambda: (old / 'InRelease').write_text(signed.replace('Vesper', 'Other'))),
            ('not in it: trixie-testing', lambda: shutil.move(self.repo / 'dists/trixie-testing', self.repo / 'dists/trixie')),
            ('is older than the published one', lambda: self.ok('release', self.repo, '--now', '2027-01-01T00:00:00')),
        ):
            with self.subTest(words=words):
                shutil.rmtree(self.repo)
                self.ok('start', self.out, self.repo)
                self.ok('release', self.repo)
                damage()
                self.refused(words, 'check', self.repo)
                self.refused(words, 'sign', self.repo, 'KEY')

    def test_nothing_older_is_published_over_newer(self):
        self.first()
        old = self.at / 'old'
        shutil.copytree(self.repo, old)
        self.again()
        self.finish()
        self.refused('was published again since', 'publish', old, self.out)
        self.update()
        self.refused('was published again since', 'publish', old, self.out)

    def test_a_published_file_that_is_missing_or_damaged(self):
        self.first()
        self.again()
        self.sign()
        deb = self.out / 'pool/main/v/vesper-two/vesper-two_1.0-1+deb13_amd64.deb'
        deb.write_bytes(b'')
        self.refused('neither here nor published', 'publish', self.repo, self.out)
        deb.unlink()
        self.refused('neither here nor published', 'publish', self.repo, self.out)

    # ---- cut off ----

    def cut_off(self, before, *start):
        """Publishes self.repo up to each file in turn, over what was there before."""
        whole = self.at / 'whole'
        shutil.copytree(before, whole)
        steps = [line for line in self.ok('publish', self.repo, whole).splitlines() if '/' in line and ':' not in line]
        old = {path.parent.name: Computer(before, path.parent.name).update() for path in before.glob('dists/*/InRelease')}
        new = {path.parent.name: Computer(whole, path.parent.name).update() for path in whole.glob('dists/*/InRelease')}

        def after(count):
            cut, begun = self.at / f'cut{count}', self.at / f'begun{count}'
            shutil.copytree(before, cut)
            for path in steps[:count]:
                (cut / path).parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(self.repo / path, cut / path)
            if count < len(steps): # cut off inside this one
                path = cut / steps[count]
                path.parent.mkdir(parents=True, exist_ok=True)
                path.with_name(f'.{path.name}.part').write_bytes(b'half')
            # Computers find all of the old state or all of the new one.
            for suite in new:
                if (cut / 'dists' / suite / 'InRelease').is_file():
                    done = f'dists/{suite}/InRelease' in steps[:count]
                    self.assertEqual(Computer(cut, suite).update(), (new if done else old)[suite], f'after {count} files')
                else:
                    self.assertNotIn(suite, old)
            # The work can begin again from there, and the same upload goes on.
            signed = any(cut.glob('dists/*/InRelease'))
            self.ok('start', cut, begun, *([] if signed else ['--first']))
            self.ok('publish', self.repo, cut)
            self.assertEqual(self.files(cut), self.files(whole), f'after {count} files')
        with ThreadPoolExecutor(4) as pool:
            list(pool.map(after, range(len(steps) + 1)))
        return len(steps)

    def test_first_upload_cut_off(self):
        package(self.dist)
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        self.sign()
        self.out.mkdir()
        self.assertGreater(self.cut_off(self.out), 12)

    def test_next_upload_cut_off(self):
        self.first()
        self.again()
        package(self.dist, version='1.1-1+deb13', code='new')
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        self.sign()
        self.assertGreater(self.cut_off(self.out), 12)

    def test_first_promotion_cut_off(self):
        self.first()
        self.again()
        self.ok('promote', self.repo, 'trixie-testing', 'trixie')
        self.sign()
        self.assertGreater(self.cut_off(self.out), 10)

    def test_another_upload_after_one_that_was_cut_off(self):
        """What never was signed doesn't bind: the same version may come out of another build."""
        self.first()
        left = self.out / 'pool/main/v/vesper-one/vesper-one_1.1-1+deb13_all.deb'
        left.write_bytes(b'of the upload that was cut off')
        self.update()
        self.assertEqual(Computer(self.out).update()['vesper-one'], '1.1-1+deb13')

    # ---- signing ----

    def test_a_new_list_drops_the_old_signature(self):
        self.first()
        self.ok('release', self.repo)
        self.refused('is not signed', 'publish', self.repo, self.out)

    def test_signing(self):
        self.first()
        self.ok('release', self.repo)
        for day in (4, 23):
            self.refused('not of now', 'sign', self.repo, 'KEY', '--new', 'trixie-testing', '--now', f'2027-01-{day:02}T12:00:01')
        self.refused('no valid signature', 'sign', self.repo, 'OTHER', '--new', 'trixie-testing')

    def test_damaged(self):
        """check, and sign and publish with it, refuse what the other commands would not have made."""
        self.first()
        good = self.at / 'good'
        shutil.copytree(self.repo, good)
        dist, one = self.repo / 'dists/trixie-testing', self.repo / 'pool/main/v/vesper-one'
        deb = one / 'vesper-one_1.0-1+deb13_all.deb'
        by_hash = next((dist / 'main/binary-amd64/by-hash/SHA256').iterdir())
        date = datetime(2027, 1, 3, 12)

        def raw(name, change):
            """One list changed, with every checksum of it right."""
            (dist / name).write_bytes(change((dist / name).read_bytes()))
            files = {name: (dist / name).read_bytes() for name in tool.LISTS}
            if name.endswith('Packages'):
                files[f'{name}.gz'] = gzip.compress(files[name], mtime=0)
            for one, data in files.items():
                (dist / one).write_bytes(data)
                ((dist / one).parent / 'by-hash/SHA256' / sha(data)).write_bytes(data)
            for path in dist.rglob('by-hash/SHA256/*'):
                if path.name not in map(sha, files.values()):
                    path.unlink()
            (dist / 'Release').write_text(tool.release_text('trixie-testing', files, date, 21))

        def listed(change, kind='Packages'):
            """An entry of vesper-one changed, and all lists written by the tool itself."""
            repository = tool.Repository(self.repo)
            state = repository.read('trixie-testing')
            entry = next(entry for entry in state.lists[kind].values() if entry['Package'] == 'vesper-one')
            change(entry)
            repository.write('trixie-testing', state)
            with contextlib.redirect_stdout(io.StringIO()):
                tool.release(repository, 21, date)

        def moved(origin, goal):
            repository = tool.Repository(self.repo)
            state = repository.read('trixie-testing')
            entry = next(entry for entry in state.lists[origin].values() if entry['Package'] == 'vesper-one')
            state.lists[goal] = {key: one for key, one in state.lists[goal].items() if key[0] != 'vesper-one'}
            state.lists[goal]['vesper-one', None] = {**entry, 'Architecture': 'all'}
            repository.write('trixie-testing', state)
            (dist / 'Release').write_text(tool.release_text('trixie-testing', state.files(), date, 21))

        def other(**options):
            """Another package in the file, and the list says its checksum."""
            shutil.copyfile(package(self.at / 'other', **options), deb)
            listed(lambda entry: entry.update(SHA256=sha(deb.read_bytes()), Size=str(deb.stat().st_size)))

        def release(old, new):
            text = (dist / 'Release').read_text()
            self.assertIn(old, text)
            (dist / 'Release').write_text(text.replace(old, new))
        packages, says, not_ours = 'main/binary-amd64/Packages', 'no file here says the same', 'is not the one for these lists'
        for words, damage in (
            ('not a Debian package', lambda: deb.write_bytes(b'x')),
            ('is in no list', lambda: (one / 'more').write_text('x')),
            (says, deb.unlink),
            ('is a link', lambda: (self.repo / 'pool/link').symlink_to('main')),
            ('is a link', lambda: (dist / 'link').symlink_to('main')),
            ('does not belong here', lambda: (self.repo / 'secret.key').write_text('x')),
            ('not a suite of ours', lambda: (self.repo / 'dists/sid').mkdir()),
            # The file isn't what the list says of it.
            ('only vesper-*', lambda: other(name='libfoo')),
            ('holds vesper-x', lambda: other(name='vesper-x')),
            (says, lambda: other(extra='Depends: libfoo\n')),
            (says, lambda: listed(lambda entry: entry.update(Size='1'))),
            ('is damaged', lambda: listed(lambda entry: entry.update(Filename=f'../{entry["Filename"]}'))),
            (says, lambda: listed(lambda entry: entry.update(Depends='libfoo'))),
            ('libfoo without its source', lambda: listed(lambda entry: entry.update(Package='libfoo'))),
            ('without its source', lambda: listed(lambda entry: entry.update(Version='1.2-1'))),
            (says, lambda: listed(lambda entry: entry.update(Binary='other'), 'Sources')),
            # An entry in the wrong list: then nothing would look at its source, or at what it claims.
            ('does not belong in this list', lambda: moved('Packages', 'Sources')),
            ('does not belong in this list', lambda: moved('Sources', 'Packages')),
            # The lists.
            ('has vesper-one twice', lambda: raw(packages, lambda text: text.replace(b'Package: vesper-two', b'Package: vesper-one'))),
            ('not as this tool writes it', lambda: raw(packages, lambda text: text + b'\n')),
            (not_ours, lambda: raw(f'{packages}.gz', lambda text: gzip.compress(b'Package: libfoo\n'))),
            ('is not what was published and what is listed', lambda: raw('main/published', lambda text: text[text.index(b'\n') + 1:])),
            ('is not what was published and what is listed',
             lambda: raw('main/published', lambda text: text + b'0' * 64 + b' pool/main/v/vesper-x/x\n')),
            ('is not what was published and what is listed', lambda: (dist / packages).write_text('')),
            ('not there under its checksum', by_hash.unlink),
            ('is another file', lambda: by_hash.write_bytes(b'x')),
            ('does not belong here', lambda: (dist / 'main/more').write_text('x')),
            ('does not belong here', lambda: (dist / 'main/source/by-hash/SHA256/abc').write_text('x')),
            ('does not belong here', lambda: (dist / f'{packages}.gz').write_bytes(b'x')),
            # What is to be signed.
            (not_ours, lambda: release('Valid-Until: Sat, 23 Jan 2027', 'Valid-Until: Fri, 23 Jan 2099')),
            (not_ours, lambda: release('Valid-Until: Sat, 23 Jan 2027', 'Valid-Until: Sat, 20 Mar 2027')),
            ('no Release file of ours', lambda: release('Valid-Until: Sat, 23 Jan 2027 12:00:00 UTC\n', '')),
            (not_ours, lambda: release('Label:', 'Signed-By: 0123\nLabel:')), (not_ours, lambda: release('Origin: Vesper', 'Origin: Debian')),
            (not_ours, lambda: release('Suite: trixie-testing', 'Suite: trixie')), (not_ours, lambda: release('Hash: yes', 'Hash: no')),
            ('do not belong there', lambda: (dist / 'Release').write_bytes((dist / 'Release').read_bytes().replace(b'\nValid', b'\rValid'))),
            ('no Release file of ours', lambda: (dist / 'Release').write_text('')), ('no Release file of ours', (dist / 'Release').unlink),
        ):
            with self.subTest(words=words):
                shutil.rmtree(self.repo)
                shutil.copytree(good, self.repo)
                damage()
                self.refused(words, 'check', self.repo)
                self.refused(words, 'sign', self.repo, 'KEY')
                self.refused(words, 'publish', self.repo, self.out)

    def test_what_may_not_go(self):
        """Compared with what is published: nothing goes back, and nothing is lost."""
        self.first()
        self.update()
        self.again()
        good = self.at / 'good'
        shutil.copytree(self.repo, good)
        older = package(self.at / 'older')

        def change(work):
            repository = tool.Repository(self.repo)
            state = repository.read('trixie-testing')
            work(state.lists['Packages'], state.lists['Sources'])
            repository.write('trixie-testing', state)
            with contextlib.redirect_stdout(io.StringIO()):
                tool.release(repository, 21, datetime(2027, 1, 4, 12))

        def back(packages, sources):
            packages['vesper-one', 'all'] = tool.binary_entry(older)[0]
            sources['vesper-one', None] = tool.source_entry(older.with_name('vesper-one_1.0-1+deb13.dsc'))
            shutil.copytree(older.parent, self.repo / 'pool/main/v/vesper-one')

        def source_back(packages, sources):
            sources['vesper-one', None] = tool.source_entry(older.with_name('vesper-one_1.0-1+deb13.dsc'))
            shutil.copytree(older.parent, self.repo / 'pool/main/v/vesper-one')

        def architecture(packages, sources):
            changed = package(self.at / 'changed', 'vesper-two', code='x', with_source=False)
            del packages['vesper-two', 'amd64']
            packages['vesper-two', 'all'] = tool.binary_entry(changed)[0]
            shutil.copytree(changed.parent, self.repo / 'pool/main/v/vesper-two')

        def without(packages, sources):
            del packages['vesper-two', 'amd64'], sources['vesper-two', None]
        for words, work in (('goes back from 1.1-1+deb13 to 1.0-1+deb13', back), ('vesper-two is gone', without),
                            ('without its source', source_back), ('has two contents', architecture),
                            ('vesper-two is gone', lambda packages, sources: packages.pop(('vesper-two', 'amd64'))),
                            ('has two contents', lambda packages, sources: packages['vesper-two', 'amd64'].update(SHA256='0' * 64))):
            with self.subTest(words=words):
                shutil.rmtree(self.repo)
                shutil.copytree(good, self.repo)
                if 'contents' in words: # release refuses it already
                    with self.assertRaisesRegex(tool.Refused, words):
                        change(work)
                else:
                    change(work)
                self.refused(words, 'sign', self.repo, 'KEY')


unittest.main(argv=['repository_test'], verbosity=0)
PY
echo 'repository_test: ok'
