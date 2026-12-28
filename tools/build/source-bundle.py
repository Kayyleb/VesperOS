#!/usr/bin/env python3
# source-bundle.py
"""Which source belongs to an ISO, and all of it in one file (docs/plans/sources.md).

Usage: make sources [ISO=FILE]     (in a Debian container; CI runs it on every ISO)
       python3 tools/build/source-bundle.py list ISO [--log build.log] [--checkout TAR] [--own dist]
                                      [--cache cache] [--output dist/MANIFEST.json] [--offline]
       python3 tools/build/source-bundle.py pack [dist/MANIFEST.json] [--log build.log] [--checkout TAR]
                                      [--own dist] [--cache cache/sources] [--output dist]

Whoever hands out programs under the GPL also owes their exact source. "list" reads a
finished ISO and finds the source of every program in it, down to each source file's size
and SHA-256, and writes that to MANIFEST.json. It takes nothing on the image's word:

- every installed package must be one Debian signed (name, version, architecture), and its
  files, links and installation scripts those of the .deb with the signed checksum, from
  live-build's cache/ or Debian's servers. Vesper's own (src/*/debian) are compared with the
  .debs built with their source packages in dist/;
- what no package owns must be explained: programs, scripts and other code, firmware;
- the kernel must be the system's, everything that runs in the initrd a file of the system,
  and every boot file a package's or made again from one;
- Vesper's own files, and the source packages of its own, are those of the ISO's commit, which
  is read from git and not from the working tree.

It prints everything it finds, not only the first problem. No source is downloaded.

"pack" does that, for a release: about 6 GB to download, and 12 GB on the disk. From a manifest
without problems it writes vesper-VERSION-amd64-source.tar, with Debian's source packages, Vesper's
own from the same build, the files of the commit and the build log, and next to it a list of the
checksums in it (.contents). Debian's files and Vesper's packages are compared with the manifest's
checksums when they arrive, and everything again in the finished tar. Debian's servers come first;
what was replaced there since is on snapshot.debian.org. What is missing, changed or too much stops
it, and then there is no tar, not even an earlier one of this version (unless the manifest itself
can't be used). The same manifest, commit and log always make the same tar. A run that was cut
short goes on with the files it had; the folder cache/sources can be deleted afterwards. Needs
nothing but Python and, without --checkout, git.

Files that are there for a good reason are listed in tools/build/source-bundle.known. Beside the
manifest goes unowned.txt: every file no package owns, and why that is fine if we know it.

Reading the ISO: xorriso unpacks it, then unsquashfs sends the whole system through a pipe
("-pf -": a table of all files, then their contents in that order). Python's lzma could read
live-build's xz images too, but on one processor, and it would need a squashfs reader of our
own. The pipe uses every processor, needs neither root nor 6 GB of disk, and each file is
read once. Needs: xorriso, unsquashfs (4.6), gpgv, debian-archive-keyring, zstd, grub-mkimage.

The parts are in tools/build/sourcebundle: image (the ISO), debian (packages, lists, servers), own
(Vesper's packages), system, boot, initrd, pack, and common (the problems and what to do about them).

Exit status: 0 all accounted for or packed, 1 problems found, 2 it couldn't do its work.
Python standard library only (3.11+).
"""
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
import argparse
import collections
import io
import json
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(ROOT / 'tools/build'))
from sourcebundle.boot import Boot, boot_packages, check_iso, check_kernel  # noqa: E402
from sourcebundle.common import NOT_CHECKED, Failure, Report, digest, json_text, sha256, shown, text_of  # noqa: E402
from sourcebundle.debian import Debian, Debs, Lists, Package, installed, lists_in_image, read_deb  # noqa: E402
from sourcebundle.initrd import check_initrd  # noqa: E402
from sourcebundle.image import read_system, unpack_iso  # noqa: E402
from sourcebundle.own import HASH, Builds, crates  # noqa: E402
from sourcebundle.pack import Fetcher, pack  # noqa: E402
from sourcebundle.system import Known, Owned, check_diversions, check_ours, check_packages, check_unowned  # noqa: E402

KEYRING = '/usr/share/keyrings/debian-archive-keyring.gpg'
# For all questions to Debian's servers together, and for one answer; CI stops the step after 15
# minutes, and the report would be lost.
NETWORK_SECONDS, ANSWER_SECONDS = 300, 20
# The same for "pack", which downloads gigabytes and runs by itself.
PACK_SECONDS, PACK_ANSWER_SECONDS, PACK_JOBS = 3 * 3600, 60, 6


# ---- which commit ----

def archive(source):
    """"git archive COMMIT" (a file, "-" for standard input, or None to run it): its bytes, the commit,
    which git writes into it, the commit's time, which all its files have, and one checksum for all
    names and contents in it."""
    if source is None:
        try:
            # Without somebody's own settings, which can change its bytes.
            done = subprocess.run(['git', '-C', str(ROOT), '-c', 'tar.umask=0002', '-c', 'core.autocrlf=false',
                                   'archive', 'HEAD'],
                                  capture_output=True, check=False)
        except FileNotFoundError:
            done = None
        if not done or done.returncode:
            raise Failure('git archive HEAD failed; give the files of the ISO\'s commit with --checkout')
        data = done.stdout
    else:
        data = sys.stdin.buffer.read() if source == '-' else Path(source).read_bytes()
    try:
        with tarfile.open(fileobj=io.BytesIO(data)) as tar:
            commit, members = tar.pax_headers.get('comment', ''), tar.getmembers()
            lines = sorted(json.dumps([one.name, one.linkname, digest(tar.extractfile(one).read()) if one.isreg() else ''])
                           for one in members if not one.isdir())
    except (tarfile.TarError, EOFError) as error:
        raise Failure(f'--checkout: not a git archive: {error}') from None
    if not re.fullmatch(r'[0-9a-f]{40}', commit):
        raise Failure('--checkout: the archive names no commit (make it with git archive COMMIT)')
    return data, commit, int(members[0].mtime) if members else 0, digest('\n'.join(lines).encode())


def checkout(source, target):
    """Unpack the archive of a commit into target. Returns the commit and the checksum of its files."""
    data, commit, _, contents = archive(source)
    try:
        with tarfile.open(fileobj=io.BytesIO(data)) as tar:
            tar.extractall(target, filter='data')
    except (tarfile.TarError, EOFError) as error:
        raise Failure(f'--checkout: not a git archive: {error}') from None
    return commit, contents


def check_commit(files, commit, report):
    """The image was made from the commit. Returns image.json."""
    file = files.get('/usr/share/vesper/image.json')
    try:
        image = json.loads(file.data)
    except (AttributeError, ValueError, TypeError):
        image = {}
    made_from, build_id = json_text(image, 'commit'), json_text(image, 'build_id')
    if not made_from or not build_id:
        report.problem('commit', 'the image has no usable /usr/share/vesper/image.json (tools/build/build-id.sh writes it)')
        return {}
    if made_from != commit:
        report.problem('commit', f'the image was built from {shown(made_from)}, not from {commit}')
    if not build_id.endswith('-g' + made_from[:12]):
        report.problem('commit', f"the image's build ID is {shown(build_id)}: " + (
            'its checkout had changes that are in no commit' if build_id.endswith('-dirty') else
            "it doesn't name the commit"))
    system = files.get('/usr/lib/os-release')
    if f'BUILD_ID="{build_id}"' not in text_of(system.data if system and system.data else b'').splitlines():
        report.problem('commit', f'os-release has no BUILD_ID="{shown(build_id)}"')
    return image


# ---- sources ----

def source_entry(name, version, found, needed_by):
    """A source package for the manifest; ValueError if Debian's list has only a part of it."""
    fields, suite, origin = found
    rows = [row.split() for row in fields.get('Checksums-Sha256', '').splitlines() if row.strip()]
    if any(len(row) != 3 or not HASH.fullmatch(row[0]) or not row[1].isdigit() for row in rows):
        raise ValueError('its checksums cannot be read')
    names = [row[2] for row in rows]
    if sum(file.endswith('.dsc') for file in names) != 1 or not any(re.search(r'\.tar\.\w+$', file) for file in names):
        raise ValueError('listed without all its files')
    return {'name': name, 'version': version, 'suite': suite, 'list': origin,
            'directory': fields.get('Directory', ''), 'needed_by': sorted(needed_by),
            'files': [{'name': file, 'size': int(size), 'sha256': checksum} for checksum, size, file in rows]}


def maybe(debian):
    trouble = debian.trouble() if debian else ''
    return f' (perhaps released during the build, but {trouble}: run this again)' if trouble else ''


def match_sources(packages, own, lists, debian, report):
    """The source packages all these packages came from, as manifest entries."""
    needed = collections.defaultdict(set)
    for package in packages:
        for relation in package.unreadable:
            report.problem('source', f'{package.name} {package.version}: cannot read "{shown(relation)}"')
        for source in package.built_using if package.name in own else package.sources():
            needed[source].add(package.name)
    keys = set(needed)
    found = lists.find('source/Sources', keys)
    if debian and (missing := keys - set(found)):
        debian.look_for_sources(missing)
        found = lists.find('source/Sources', keys)
        report.note("sources released during the build, found on Debian's servers instead",
                    sorted(f'{name} {version}: {found[name, version][2]}' for name, version in missing
                           if (name, version) in found))
    entries = []
    for (name, version), users in sorted(needed.items()):
        some = sorted(users)
        what = f'{name} {version}, needed by {", ".join(some[:5])}' + (f' and {len(some) - 5} more' if len(some) > 5 else '')
        if (name, version) not in found:
            report.problem('source', what + maybe(debian))
            continue
        try:
            entries.append(source_entry(name, version, found[name, version], users))
        except ValueError as error:
            report.problem('source', f'{what}: {error}')
    return entries


def boot_keys(log, report):
    """(name, version) of the packages behind the ISO's boot files, from the build log."""
    if not log.is_file():
        report.problem('log', f'no build log at {log}')
        return set()
    keys = boot_packages(log.read_text(errors='replace'))
    if not keys:
        report.problem('log', f'{log.name} names no package unpacked for the boot files')
    return keys


class Packages:
    """All packages of the ISO, told apart and proven: self.all has every one with a known origin."""

    def __init__(self, files, tree, args, work, repo, known, report):
        self.system = installed(files)
        arch = next((package.arch for package in self.system if package.name == 'dpkg'), 'amd64')
        self.lists = Lists(args.keyring)
        # Without the lists every package would be reported as missing its source.
        self.usable = lists_in_image(files, arch, self.lists, report)
        self.debian = None if args.offline or not self.usable else Debian(
            self.lists, arch, args.mirror, args.snapshot, args.network_seconds, args.answer_seconds)
        self.builds = Builds(Path(args.own), repo)
        self.pool = [read_deb(path, 'pool') for path in sorted(tree.glob('pool/**/*.deb'))]
        self.boot, self.excused = [], []
        if not self.usable:
            self.all = self.system + self.pool
            return
        ours = self.builds.names
        self.builds.attach([package for package in self.system + self.pool if package.name in ours], report)
        theirs = [package for package in self.system if package.name not in ours]
        pool = [package for package in self.pool if package.name not in ours]
        keys = boot_keys(Path(args.log), report)
        signed = self.signed(keys | {(one.name, one.version) for one in theirs + pool}, f'binary-{arch}/Packages')

        for name, version in sorted(keys - set(signed)):
            report.problem('source', f"{name} {version}, unpacked for the boot files: not in Debian's signed package lists"
                           + maybe(self.debian))
        self.boot = [Package(signed[key][0], 'boot') for key in sorted(keys & set(signed))]
        proven = [package for package in theirs if self.is_debians(package, signed, known, report)]
        for package in pool:
            fields = signed.get((package.name, package.version), ({},))[0]
            if not fields:
                report.problem('pool', f'{package.name} {package.version} ({package.file.name}): not in any package list')
            elif fields.get('SHA256') != package.contents.digest:
                report.problem('pool', f'{package.name} {package.version} ({package.file.name}): '
                               'another file than the one Debian signed')
        cache = Path(args.cache)  # live-build keeps .debs in packages.* and whole systems beside them
        debs = Debs([*sorted(cache.glob('packages.*')), tree / 'pool'], work / 'debs', self.debian)
        for package in debs.attach(proven + self.boot, signed):
            report.problem('deb', f'{package.name} {package.version}' + maybe(self.debian))
        self.all = self.system + self.pool + self.boot

    def signed(self, keys, kind):
        """{(name, version): (control fields, suite, list)} from Debian's signed lists."""
        found = self.lists.find(kind, keys)
        if self.debian and (missing := keys - set(found)):
            self.debian.look_for_packages(missing)
            found = self.lists.find(kind, keys)
        return found

    def is_debians(self, package, signed, known, report):
        """An installed package is one Debian signed; what it was built from is then Debian's word, not
        the image's."""
        fields = signed.get((package.name, package.version), ({},))[0]
        if fields.get('Architecture') == package.arch:
            package.__init__(fields, 'installed')
            return True
        if not fields and (reason := known.reason('no-source', package.source[0])):
            self.excused.append({'name': package.source[0], 'version': package.source[1],
                                 'needed_by': [package.name], 'reason': reason})
        else:
            report.problem('source', f"{package.name} {package.version} ({package.arch}), installed: not in Debian's "
                           'signed package lists' + maybe(self.debian))
        package.source, package.built_using, package.unreadable = None, [], []
        return False


# ---- list ----

def list_sources(args):
    started = time.monotonic()
    report, output, iso = Report(), Path(args.output), Path(args.iso)
    unowned = output.with_name('unowned.txt')
    # An older ISO's results must not pass for this one's if we stop early.
    output.unlink(missing_ok=True)
    unowned.unlink(missing_ok=True)
    if not iso.is_file():
        raise Failure(f'no such ISO: {iso}')
    work = Path(tempfile.mkdtemp(prefix='source-bundle.')).resolve()
    try:
        repo = work / 'checkout'
        commit, contents = checkout(args.checkout, repo)
        known = Known(Path(args.known or repo / 'tools/build/source-bundle.known'))
        tree, checksum = unpack_iso(iso, work)
        size = iso.stat().st_size
        files = read_system(tree / 'live/filesystem.squashfs')
        packages = Packages(files, tree, args, work, repo, known, report)
        own, builds = packages.builds.names, packages.builds
        entries, lines = [], []
        owned = Owned(files, packages.system)
        if packages.usable:
            origins = [package for package in packages.all if package.source]
            entries = match_sources(origins, own, packages.lists, packages.debian, report)
            check_diversions(owned, packages.system, known, report)
            lines = check_packages(files, owned, packages.system, own, known, report)
            boot = Boot(packages.system + packages.pool + packages.boot, work)
            check_iso(tree, iso, {source[0] for package in origins for source in package.sources()}, boot, report)
        if packages.debian:
            report.note("Debian's servers, asked for what the image's lists or live-build's cache don't have",
                        packages.debian.notes)
        image = check_commit(files, commit, report)
        kernel = check_kernel(tree, files, owned.owner, report)
        explained = check_ours(files, owned, repo / 'config/includes.chroot', known, report)
        explained.update(dict.fromkeys(packages.lists.proven, 'signed by Debian'))
        # Those on the ISO are the system's, so all are here.
        initrds = {path: file for path, file in files.items() if re.fullmatch('/boot/initrd[^/]*', path) and file.kind == 'R'}
        for path, file in {file.digest: (path, file) for path, file in initrds.items()}.values():
            try:
                lines += check_initrd(file.data, files, report)
            except Failure as error:
                report.problem('initrd', f'{shown(path)}: {error}')
        explained.update(dict.fromkeys(initrds, 'made by mkinitramfs; what is in it was checked'))
        lines = check_unowned(files, owned, explained, known, report) + lines
        own_crates = crates(repo, report)
    finally:
        shutil.rmtree(work, ignore_errors=True)

    excused = packages.excused
    report.note('what this check cannot see (docs/plans/sources.md)', NOT_CHECKED)
    report.note('lines in tools/build/source-bundle.known this ISO has no use for (remove them?)', known.unused())
    report.note('source not listed on purpose (tools/build/source-bundle.known)',
                [f'{one["name"]} {one["version"]}, needed by {", ".join(one["needed_by"])}: {one["reason"]}'
                 for one in excused])
    report.note("Vesper's own packages this ISO doesn't have", sorted(
        name for name in own - {package.name for package in packages.all} if not name.endswith('-dbgsym')))
    own_sources = [builds.sources[key] for key in sorted(builds.sources)]
    source_size = sum(file['size'] for file in {file['name'] + file['sha256']: file for entry in entries + own_sources
                                                for file in entry['files']}.values())
    manifest = {
        'format': 1,
        'problems': report.count(),
        'iso': {'name': iso.name, 'size': size, 'sha256': checksum, 'kernel': kernel},
        'vesper': image,
        'log': sha256(Path(args.log)) if Path(args.log).is_file() else '',
        'checkout': contents,
        'packages': [{'name': package.name, 'version': package.version, 'architecture': package.arch, 'place': package.place,
                      'source': dict(zip(('name', 'version'), package.source or ('', ''))),
                      'built_using': [dict(zip(('name', 'version'), source)) for source in package.built_using]}
                     for package in sorted(packages.all, key=lambda one: (one.place, one.name, one.arch, one.version))],
        'sources': entries,
        'own_sources': own_sources,
        'without_source': excused,
        'crates': own_crates,
    }
    output.parent.mkdir(parents=True, exist_ok=True)
    unowned.write_text(''.join(line + '\n' for line in lines))
    output.write_text(json.dumps(manifest, indent=1) + '\n')

    print(f'source-bundle: {iso.name}, {json_text(image, "build_id") or "no build ID"}')
    print(f'  {len(packages.system):,} installed packages, {len(packages.pool)} in pool/, {len(packages.boot)} for the boot files')
    print(f'  from {len(entries):,} source packages and {len(own_sources)} of our own, {source_size / 1e9:.2f} GB')
    print(f'  written to {output} in {time.monotonic() - started:.0f} s')
    report.print()
    if report.count():
        print(f'\nsource-bundle: {report.count():,} problems. An ISO like this must not be given to anyone.')
        return 1
    but = ', '.join(f'{one["name"]} {one["version"]}' for one in excused)
    print('\nsource-bundle: every program in the ISO has its source, as far as this check can see (above)' + (
        f'; except what tools/build/source-bundle.known excuses: {but}' if but else ''))
    return 0


# ---- pack ----

def pack_sources(args):
    started = time.monotonic()
    try:
        data, commit, when, contents = archive(args.checkout)
        fetcher = Fetcher(Path(args.cache), args.mirror, args.snapshot, args.network_seconds, args.answer_seconds)
        target, count, excused = pack(Path(args.manifest), data, commit, when, contents, Path(args.log), Path(args.own),
                                      fetcher, Path(args.output), PACK_JOBS)
    except OSError as error:  # No room, no permission, no such file.
        raise Failure(error) from None
    print(f'source-bundle: {target}, {count:,} files, {target.stat().st_size / 1e9:.2f} GB')
    print(f'  {fetcher.bytes / 1e9:.2f} GB downloaded, all in {time.monotonic() - started:.0f} s')
    if fetcher.old:
        print(f'  no longer on the mirror, from snapshot.debian.org: {", ".join(sorted(fetcher.old))}')
    for one in excused:
        print(f'  not in it, on purpose: {one}')
    print(f'  SHA-256 {sha256(target)}')
    return 0


def main():
    parser = argparse.ArgumentParser(description='Which source belongs to an ISO (docs/plans/sources.md).')
    commands = parser.add_subparsers(dest='command', required=True)
    command = commands.add_parser('pack', help='download that source and put it into one tar file')
    command.set_defaults(run=pack_sources)
    command.add_argument('manifest', nargs='?', default=str(ROOT / 'dist/MANIFEST.json'))
    command.add_argument('--log', default=str(ROOT / 'build.log'), help='the log of the same build')
    command.add_argument('--checkout', help='as for "list"')
    command.add_argument('--own', default=str(ROOT / 'dist'), help="the folder with Vesper's source packages")
    command.add_argument('--cache', default=str(ROOT / 'cache/sources'), help='where the downloads go')
    command.add_argument('--output', default=str(ROOT / 'dist'), help='the folder for the tar file')
    command.add_argument('--network-seconds', type=float, default=PACK_SECONDS, help='for all downloads together')
    command.add_argument('--mirror', default='https://deb.debian.org', help=argparse.SUPPRESS)
    command.add_argument('--snapshot', default='https://snapshot.debian.org', help=argparse.SUPPRESS)
    command.add_argument('--answer-seconds', type=float, default=PACK_ANSWER_SECONDS, help=argparse.SUPPRESS)

    command = commands.add_parser('list', help='find the source of everything in a finished ISO')
    command.set_defaults(run=list_sources)
    command.add_argument('iso')
    command.add_argument('--log', default=str(ROOT / 'build.log'), help='the log of the build that made the ISO')
    command.add_argument('--checkout', help='"git archive COMMIT" of the commit the ISO must be from; '
                         '- for standard input (default: made from HEAD)')
    command.add_argument('--output', default=str(ROOT / 'dist/MANIFEST.json'))
    command.add_argument('--own', default=str(ROOT / 'dist'), help="the folder make deb built Vesper's packages in")
    command.add_argument('--cache', default=str(ROOT / 'cache'),
                         help="live-build's downloaded packages, to compare the installed ones with")
    command.add_argument('--offline', action='store_true', help="don't ask Debian's servers for missing versions")
    # For tests.
    command.add_argument('--known', help=argparse.SUPPRESS)
    command.add_argument('--keyring', default=KEYRING, help=argparse.SUPPRESS)
    command.add_argument('--mirror', default='https://deb.debian.org', help=argparse.SUPPRESS)
    command.add_argument('--snapshot', default='https://snapshot.debian.org', help=argparse.SUPPRESS)
    command.add_argument('--network-seconds', type=float, default=NETWORK_SECONDS, help=argparse.SUPPRESS)
    command.add_argument('--answer-seconds', type=float, default=ANSWER_SECONDS, help=argparse.SUPPRESS)
    try:
        args = parser.parse_args()
        return args.run(args)
    except Failure as error:
        print(f'source-bundle: {error}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
