#!/bin/sh
# repository_test.sh: tools/repo/repository.py on small made-up packages: what gets in, what is
# refused, what promoting and signing do, and that an upload which is cut off after any file
# leaves a repository in which a computer finds everything. gpg is a stand-in here;
# tests/packages/update-repository.sh uses the real one, and the real apt.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
# --clearsign: the text between the lines that a real signature has, too.
cat >"$work/bin/gpg" <<'END'
#!/bin/sh
echo "$*" >>"$GPG_LOG"
while [ $# -gt 1 ]; do
	[ "$1" != --output ] || out=$2
	shift
done
{ printf -- '-----BEGIN PGP SIGNED MESSAGE-----\nHash: SHA512\n\n'; cat "$1"; printf -- '-----BEGIN PGP SIGNATURE-----\n\nx\n-----END PGP SIGNATURE-----\n'; } >"$out"
END
chmod +x "$work/bin/gpg"
export GPG_LOG="$work/gpg.log"
PATH="$work/bin:$PATH" python3 -IB - "$work" "${REPOSITORY:-tools/repo/repository.py}" <<'PY'
import gzip
import hashlib
import io
import lzma
import os
import shutil
import subprocess
import sys
import tarfile
import unittest
from pathlib import Path

WORK, TOOL = Path(sys.argv.pop(1)), str(Path(sys.argv.pop(1)).resolve())


def sha(data):
    return hashlib.sha256(data).hexdigest()


def tar(files):
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode='w') as archive:
        for name, data in files.items():
            member = tarfile.TarInfo(name)
            member.size = len(data)
            archive.addfile(member, io.BytesIO(data))
    return out.getvalue()


def ar(members):
    out = b'!<arch>\n'
    for name, data in members:
        out += f'{name:<16}{0:<12}{0:<6}{0:<6}{100644:<8}{len(data):<10}`\n'.encode() + data + b'\n' * (len(data) % 2)
    return out


def package(folder, name='vesper-one', version='1.0-1+deb13', arch='all', code='code', build='1', source=None, extra='',
            compress=('xz', lzma.compress), with_source=True, filename=None):
    """A .deb and its source package, as a build leaves them. build: bytes that differ without a change."""
    folder.mkdir(parents=True, exist_ok=True)
    control = f'Package: {name}\nVersion: {version}\nArchitecture: {arch}\n{extra}Maintainer: T <t@example.invalid>\n' \
              f'Description: a test\n Its longer\n .\n words.\n'
    if source:
        control = control.replace('Version:', f'Source: {source}\nVersion:', 1)
    deb = folder / (filename or f'{name}_{version}_{arch}.deb')
    deb.write_bytes(ar([('debian-binary', b'2.0\n'), (f'control.tar.{compress[0]}', compress[1](tar({'./control': control.encode()}))),
                        ('data.tar.xz', lzma.compress((code + build).encode()))]))
    if with_source:
        origin, _, its_version = (source or name).partition(' ')
        its_version = its_version.strip('()') or version
        archive = folder / f'{origin}_{its_version}.tar.xz'
        archive.write_bytes(lzma.compress(code.encode()))
        data = archive.read_bytes()
        (folder / f'{origin}_{its_version}.dsc').write_text(
            f'Format: 3.0 (native)\nSource: {origin}\nBinary: {name}\nArchitecture: all\nVersion: {its_version}\n'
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

    def run_tool(self, *arguments):
        return subprocess.run([sys.executable, '-IB', TOOL, *map(str, arguments)], capture_output=True, text=True)

    def ok(self, *arguments):
        done = self.run_tool(*arguments)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout

    def refused(self, words, *arguments):
        before = self.files(self.repo), self.files(self.out)
        done = self.run_tool(*arguments)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn(words, done.stderr)
        self.assertNotIn('Traceback', done.stderr)
        self.assertEqual(before, (self.files(self.repo), self.files(self.out)), 'it refused, but changed something')

    def files(self, folder):
        return {str(path): path.read_bytes() for path in folder.rglob('*') if path.is_file()} if folder.exists() else {}

    def finish(self):
        self.day += 1
        self.ok('release', self.repo, '--now', f'2027-01-{self.day:02}T12:00:00')
        self.ok('sign', self.repo, 'KEY')

    def first(self):
        """vesper-one and vesper-two published on trixie-testing."""
        package(self.dist)
        package(self.dist, 'vesper-two', arch='amd64')
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        self.finish()
        self.ok('publish', self.repo, self.out)

    def from_published(self):
        """As a later release starts: the published lists, without the pool."""
        shutil.rmtree(self.repo)
        shutil.copytree(self.out / 'dists', self.repo / 'dists')
        shutil.rmtree(self.dist, ignore_errors=True)

    def test_first_release(self):
        self.first()
        self.assertEqual(Computer(self.out).update(), {'vesper-one': '1.0-1+deb13', 'vesper-two': '1.0-1+deb13'})
        release = (self.out / 'dists/trixie-testing/Release').read_text()
        for line in ('Origin: Vesper', 'Suite: trixie-testing', 'Codename: trixie-testing', 'Date: Sat, 02 Jan 2027 12:00:00 UTC',
                     'Valid-Until: Sat, 23 Jan 2027 12:00:00 UTC', 'Acquire-By-Hash: yes', 'Architectures: amd64', 'Components: main'):
            self.assertIn(line + '\n', release)
        packages = (self.out / 'dists/trixie-testing/main/binary-amd64/Packages').read_text()
        self.assertIn('Description: a test\n Its longer\n .\n words.\n', packages)
        self.assertEqual(packages.count('Package: '), 2)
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

    def test_next_release_needs_only_the_new_files(self):
        self.first()
        old = Computer(self.out)
        self.from_published()
        package(self.dist, version='1.1-1+deb13', code='new')
        self.assertIn('gets vesper-one 1.1-1+deb13\n', self.ok('add', self.repo, 'trixie-testing', self.dist))
        self.finish()
        said = self.ok('publish', self.repo, self.out)
        self.assertNotIn('vesper-two', said)
        self.assertTrue(said.splitlines()[-2].endswith('InRelease'), said)
        self.assertEqual(Computer(self.out).update(), {'vesper-one': '1.1-1+deb13', 'vesper-two': '1.0-1+deb13'})
        # Who read the older list a moment ago still finds all of it.
        self.assertEqual(old.update()['vesper-one'], '1.0-1+deb13')

    def test_cut_off_after_any_file(self):
        self.first()
        self.from_published()
        package(self.dist, version='1.1-1+deb13', code='new')
        package(self.dist, 'vesper-three')
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        self.finish()
        whole = self.at / 'whole'
        shutil.copytree(self.out, whole)
        steps = [line for line in self.ok('publish', self.repo, whole).splitlines() if '/' in line and ':' not in line]
        self.assertGreater(len(steps), 10)
        for count in range(len(steps) + 1):
            for path in steps[count - 1:count] if count else []:
                (self.out / path).parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(self.repo / path, self.out / path)
            self.assertEqual(Computer(self.out).update()['vesper-one'], '1.1-1+deb13' if count == len(steps) else '1.0-1+deb13', count)
            if count == len(steps) // 2: # and the same again goes on where it stopped
                again = self.at / 'again'
                shutil.copytree(self.out, again)
                self.ok('publish', self.repo, again)
                self.assertEqual(self.files(again).keys(), {name.replace(str(whole), str(again)) for name in self.files(whole)})

    def test_what_may_not_get_in(self):
        self.first()
        for words, options in (
            ('only vesper-*', {'name': 'libfoo'}), ('only vesper-*', {'name': 'calamares'}),
            ('comes from a source that is not ours', {'name': 'vesper-x', 'source': 'other'}),
            ('has no source beside it', {'name': 'vesper-x', 'with_source': False}),
            ("for 'riscv64'", {'name': 'vesper-x', 'arch': 'riscv64'}),
            ('holds vesper-x', {'name': 'vesper-x', 'filename': 'vesper-y_1.0-1+deb13_all.deb'}),
            ("'1:1.0'", {'name': 'vesper-x', 'version': '1:1.0'}),
            ('cannot read control.tar.zst', {'name': 'vesper-x', 'compress': ('zst', bytes)}),
            ('published with other contents', {'code': 'changed'}),
            ('published with other contents', {'build': 'another compiler'}),
            ('is not newer than', {'version': '0.9-1+deb13'}), ('is not newer than', {'version': '1.0~rc1-1+deb13'}),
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
        package(self.dist, 'vesper-x').write_bytes(b'nothing')
        self.refused('not a Debian package', 'add', self.repo, 'trixie-testing', self.dist)
        self.assertEqual(self.run_tool('add', self.repo, 'sid', self.dist).returncode, 2)

    def test_source_changed_but_not_the_package(self):
        self.first()
        kept = (self.dist / 'vesper-one_1.0-1+deb13_all.deb').read_bytes()
        package(self.dist, code='changed').write_bytes(kept)
        self.refused('the source vesper-one 1.0-1+deb13 is published with other contents', 'add', self.repo, 'trixie-testing', self.dist)

    def test_what_a_build_also_leaves(self):
        """Debugging symbols and the installer aren't published, and don't stop it."""
        package(self.dist, extra='Depends: vesper-two (>= 1), libc6\n', compress=('gz', gzip.compress))
        package(self.dist, 'vesper-one-dbgsym', source='vesper-one', with_source=False)
        (self.dist / 'calamares_3.dsc').write_text('x')
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        packages = (self.repo / 'dists/trixie-testing/main/binary-amd64/Packages').read_text()
        self.assertEqual(packages.count('Package: '), 1)
        self.assertIn('Depends: vesper-two (>= 1), libc6\n', packages)
        self.assertIn('nothing new', self.ok('add', self.repo, 'trixie-testing', self.dist))

    def test_source_with_another_name_and_version(self):
        package(self.dist, 'vesper-tool', version='2-1', source='vesper-one (1.0-1+deb13)')
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        self.finish()
        self.assertTrue((self.repo / 'pool/main/v/vesper-one/vesper-tool_2-1_all.deb').is_file())

    def test_package_becomes_architecture_all(self):
        self.first()
        self.from_published()
        package(self.dist, 'vesper-two', version='1.1-1+deb13', arch='all', code='new')
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        packages = (self.repo / 'dists/trixie-testing/main/binary-amd64/Packages').read_text()
        self.assertEqual(packages.count('Package: vesper-two\n'), 1)

    def test_versions_in_debians_order(self):
        for old, new in (('0.9-1', '0.10-1'), ('1.0~rc1-1', '1.0-1'), ('1.0-1', '1.0-1+deb13'), ('1.0-9', '1.0-10'), ('1.0-1', '1.0a-1')):
            for first, second, fine in ((old, new, True), (new, old, False)):
                with self.subTest(first=first, second=second):
                    shutil.rmtree(self.repo, ignore_errors=True)
                    for version in (first, second):
                        shutil.rmtree(self.dist, ignore_errors=True)
                        package(self.dist, version=version, code=version)
                        done = self.run_tool('add', self.repo, 'trixie-testing', self.dist)
                    self.assertEqual(done.returncode == 0, fine, done.stderr)

    def test_promote(self):
        self.first()
        self.from_published()
        self.assertIn('trixie gets vesper-one 1.0-1+deb13, vesper-two', self.ok('promote', self.repo, 'trixie-testing', 'trixie'))
        self.finish()
        said = self.ok('publish', self.repo, self.out)
        self.assertNotIn('pool/', said)
        self.assertEqual(Computer(self.out, 'trixie').update(), Computer(self.out).update())
        # The next version is on testing only, and the same number with other contents is refused there too.
        self.from_published()
        package(self.dist, version='1.1-1+deb13', code='new')
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        self.finish()
        self.ok('publish', self.repo, self.out)
        self.assertEqual(Computer(self.out, 'trixie').update()['vesper-one'], '1.0-1+deb13')
        self.assertEqual(Computer(self.out).update()['vesper-one'], '1.1-1+deb13')
        package(self.dist, version='1.1-1+deb13', code='again')
        self.refused('published with other contents', 'add', self.repo, 'trixie', self.dist)
        self.refused('is not newer', 'promote', self.repo, 'trixie', 'trixie-testing')
        self.assertEqual(self.run_tool('promote', self.repo, 'trixie-testing', 'other').returncode, 2)

    def test_promote_from_nothing(self):
        package(self.dist)
        self.ok('add', self.repo, 'trixie', self.dist)
        self.refused('there is no trixie-testing', 'promote', self.repo, 'trixie-testing', 'trixie')

    def test_reuse(self):
        self.first()
        self.from_published()
        ours = package(self.dist, build='another compiler')
        new = package(self.dist, 'vesper-three')
        kept = new.read_bytes()
        self.refused('fetch the published pool/main/v/vesper-one/vesper-one_1.0-1+deb13_all.deb first', 'reuse', self.repo, self.dist)
        shutil.copytree(self.out / 'pool', self.repo / 'pool')
        self.assertIn('1 files taken', self.ok('reuse', self.repo, self.dist))
        self.assertEqual(ours.read_bytes(), (self.out / 'pool/main/v/vesper-one' / ours.name).read_bytes())
        self.assertEqual(new.read_bytes(), kept)
        self.assertIn('gets vesper-three', self.ok('add', self.repo, 'trixie-testing', self.dist))
        # A change that forgot its new version isn't taken back in silence.
        package(self.dist, code='changed')
        self.refused('give it a new version', 'reuse', self.repo, self.dist)
        package(self.dist, build='another compiler')
        (self.repo / 'pool/main/v/vesper-one/vesper-one_1.0-1+deb13_all.deb').write_bytes(b'broken')
        self.refused('fetch the published', 'reuse', self.repo, self.dist)

    def test_reuse_with_a_new_package_of_an_old_source(self):
        self.first()
        package(self.dist, 'vesper-extra', source='vesper-one', with_source=False)
        self.refused('new in a version that is published', 'reuse', self.repo, self.dist)

    def test_renewing_the_signature(self):
        self.first()
        self.from_published()
        self.finish()
        said = self.ok('publish', self.repo, self.out)
        self.assertEqual(said.splitlines()[1:], ['dists/trixie-testing/Release', 'dists/trixie-testing/InRelease', 'repository: 2 files published'])
        self.assertIn('Date: Sun, 03 Jan 2027', Computer(self.out).release)
        for days in ('0', '61'):
            self.refused('days', 'release', self.repo, '--days', days)
        self.assertEqual(Computer(self.out).update()['vesper-one'], '1.0-1+deb13')

    def test_a_new_list_drops_the_old_signature(self):
        self.first()
        self.ok('release', self.repo)
        self.refused('is not signed', 'publish', self.repo, self.out)

    def test_nothing_older_is_published_over_newer(self):
        self.first()
        old = self.at / 'old'
        shutil.copytree(self.repo, old)
        self.finish()
        self.ok('publish', self.repo, self.out)
        self.refused('was signed again since', 'publish', old, self.out)
        self.from_published()
        package(self.dist, version='1.1-1+deb13', code='new')
        self.ok('add', self.repo, 'trixie-testing', self.dist)
        self.finish()
        self.ok('publish', self.repo, self.out)
        self.refused('has vesper-one 1.1-1+deb13 by now', 'publish', old, self.out)
        self.ok('promote', self.repo, 'trixie-testing', 'trixie')
        self.finish()
        self.ok('publish', self.repo, self.out)
        self.refused('trixie is published, but not in this', 'publish', old, self.out)

    def test_a_listed_file_that_is_nowhere(self):
        self.first()
        self.from_published()
        self.finish()
        self.refused('neither here nor published', 'publish', self.repo, self.at / 'elsewhere')

    def test_damaged(self):
        """check, and sign and publish with it, refuse what the other commands would not have made."""
        self.first()
        good = self.at / 'good'
        shutil.copytree(self.repo, good)
        dist, deb = self.repo / 'dists/trixie-testing', 'pool/main/v/vesper-one/vesper-one_1.0-1+deb13_all.deb'
        by_hash = next((dist / 'main/binary-amd64/by-hash/SHA256').iterdir())

        def again(change):
            """The lists changed and written again, so that every checksum fits."""
            index = dist / 'main/binary-amd64/Packages'
            index.write_text(change(index.read_text()))
            Path(f'{index}.gz').write_bytes(gzip.compress(index.read_bytes(), mtime=0))
            self.ok('release', self.repo)
        for words, damage in (
            ('not the file that is listed', lambda: (self.repo / deb).write_bytes(b'x')),
            ('is in no list', lambda: (self.repo / 'pool/main/v/vesper-one/more').write_text('x')),
            ('is not what the Release file names', lambda: (dist / 'main/binary-amd64/Packages').write_text('')),
            ('is not what the Release file names', by_hash.unlink),
            ('names other lists', lambda: (dist / 'Release').write_text(
                ''.join(line for line in (dist / 'Release').read_text().splitlines(True) if 'Sources.gz' not in line))),
            ('does not belong here', lambda: (dist / 'main/more').write_text('x')),
            ('does not belong here', lambda: (dist / 'main/source/by-hash/SHA256/abc').write_text('x')),
            ('does not belong here', lambda: (self.repo / 'secret.key').write_text('x')),
            ('not a suite of ours', lambda: (self.repo / 'dists/sid').mkdir()),
            ('the signature is for other lists', lambda: (dist / 'InRelease').write_text('-----BEGIN PGP SIGNED MESSAGE-----\n\nx')),
            ('may not be published', lambda: again(lambda text: text.replace('Package: vesper-one', 'Package: libfoo'))),
            ('is said to be in', lambda: again(lambda text: text.replace('Filename: pool', 'Filename: ../pool'))),
            ('without its source', lambda: again(lambda text: text.replace('Version: 1.0-1', 'Version: 1.2-1').replace('one_1.0-1', 'one_1.2-1'))),
        ):
            with self.subTest(words=words):
                shutil.rmtree(self.repo)
                shutil.copytree(good, self.repo)
                damage()
                self.refused(words, 'check', self.repo)
                self.refused(words, 'sign', self.repo, 'KEY')
                self.refused(words, 'publish', self.repo, self.out)
        shutil.rmtree(self.repo)
        shutil.copytree(good, self.repo)
        self.assertIn('ok, 6 files listed, 6 of them here', self.ok('check', self.repo))


unittest.main(argv=['repository_test'], verbosity=0)
PY
echo 'repository_test: ok'
