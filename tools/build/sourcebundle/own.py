# own.py
"""Vesper's own packages and the source that goes with them."""
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
import io
import json
import lzma
import re
import tarfile
import tomllib

from .common import digest, sha256, shown
from .debian import read_deb, stanzas

HASH = re.compile(r'[0-9a-f]{64}')
CRATES_IO = 'registry+https://github.com/rust-lang/crates.io-index'


class Build:
    """One of Vesper's packages as dpkg-buildpackage left it: a .changes file naming the .debs and the
    .dsc, which names the source archives. What is wrong with it is in self.wrong."""

    def __init__(self, path):
        self.path, self.wrong, self.debs, self.files = path, [], {}, {}
        fields = self.read(path)
        self.source = (fields.get('Source', ''), fields.get('Version', ''))
        self.hashes = self.check(fields)
        descriptions = [name for name in self.hashes if name.endswith('.dsc')]
        if len(descriptions) != 1:
            self.wrong.append(f'{path.name} names no source package (.dsc)')
        for name in descriptions:
            described = self.read(path.parent / name)
            if (described.get('Source'), described.get('Version')) != self.source:
                self.wrong.append(f'{name} is for {described.get("Source")} {described.get("Version")}')
            self.files = {name: self.hashes[name], **self.check(described)}
            if len(self.files) < 2:
                self.wrong.append(f'{name} names no source archive')
        for name in self.hashes:
            if name.endswith('.deb') and (path.parent / name).is_file():
                package = read_deb(path.parent / name, 'own')
                if package.name == name.split('_')[0]:
                    self.debs[package.name] = package
                else:
                    self.wrong.append(f'{name} holds {package.name}')

    @staticmethod
    def read(path):
        return next(stanzas(path.read_text(errors='surrogateescape')), {}) if path.is_file() else {}

    def check(self, fields):
        rows = [row.split() for row in fields.get('Checksums-Sha256', '').splitlines() if row.strip()]
        for checksum, _, name in rows:
            file = self.path.parent / name
            if '/' in name or not file.is_file():
                self.wrong.append(f'{name} is missing')
            elif sha256(file) != checksum:
                self.wrong.append(f"{name} isn't the file its checksum is for")
        return {name: {'name': name, 'size': int(size), 'sha256': checksum} for checksum, size, name in rows}


class Builds:
    """The packages this repository makes (src/*/debian) and their builds in a folder (dist/)."""

    def __init__(self, folder, repo):
        self.folder, self.repo, self.sources = folder, repo, {}
        self.pins = {checksum for script in repo.glob('tools/build/fetch-*.sh')
                     for checksum in re.findall(r'^SHA256=([0-9a-f]{64})$', script.read_text(), re.MULTILINE)}
        self.all = [Build(path) for path in sorted(folder.glob('*.changes'))]
        named = {control.parent.parent.name: control.read_text() for control in repo.glob('src/*/debian/control')}
        ours = {name for text in named.values() for name in re.findall(r'^Source:\s*(\S+)', text, re.MULTILINE)}
        self.names = {name for text in named.values() for name in re.findall(r'^Package:\s*(\S+)', text, re.MULTILINE)}
        # Those debian/control doesn't name: debug symbols (NAME-dbgsym).
        self.names |= {name for build in self.all if build.source[0] in ours for name in build.debs}

    def attach(self, packages, report):
        """Set file and contents of our installed packages, and check those we have as files."""
        for package in packages:
            what = f'{package.name} {package.version}'
            made = [build for build in self.all if package.name in build.debs]
            build = next((build for build in made if build.debs[package.name].version == package.version), None)
            if not build:
                there = ', '.join(sorted({build.debs[package.name].version for build in made})) or 'none'
                report.problem('own', f'{what}: not built with a source package in {self.folder.name}/ '
                               f'(versions there: {there})')
                continue
            for wrong in [*build.wrong, *self.same_code(build)]:
                report.problem('own', f'{what}: {wrong}')
            deb = build.debs[package.name]
            if deb.contents.digest != build.hashes[deb.file.name]['sha256']:
                continue  # reported above
            if deb.source != build.source:
                report.problem('own', f'{what} says its source is {" ".join(deb.source)}, not {" ".join(build.source)}')
            if package.contents and package.contents.digest != deb.contents.digest:
                report.problem('own', f'{what}: {package.file.name} is another file than in {self.folder.name}/')
            # The .deb says what was built into it, whatever dpkg's database says.
            package.source, package.built_using, package.unreadable = deb.source, deb.built_using, deb.unreadable
            package.file, package.contents = deb.file, deb.contents
            # A Rust program has Rust's standard library inside, so its .deb must name that source too.
            if any((self.repo / 'src' / build.source[0]).rglob('Cargo.toml')) and not package.name.endswith('-dbgsym') and \
                    any(code == 'program' for _, _, code in deb.contents.files.values()) and \
                    not any(name.startswith('rustc') for name, _ in deb.built_using):
                report.problem('own', f"{what} holds a Rust program but doesn't name the source of Rust's standard library "
                               '(Static-Built-Using)')
            entry = self.sources.setdefault(build.source, {
                'name': build.source[0], 'version': build.source[1], 'needed_by': [], 'files': list(build.files.values())})
            entry['needed_by'] = sorted({*entry['needed_by'], package.name})

    def same_code(self, build):
        """The source package holds what this commit does: every file below src/NAME, and nothing else
        but files that are elsewhere in the commit (LICENSE, the generators) and the crates of its
        Cargo.lock. Where src/NAME has only debian/, the program is somebody else's archive, whose
        checksum a tools/build/fetch-*.sh pins, or there is no program (vesper-desktop only names
        other packages): then its .debs have only their papers, and the archive only files of the
        commit."""
        source = build.source[0]
        folder = self.repo / 'src' / source
        ours = {str(path.relative_to(folder)): path for path in folder.rglob('*') if path.is_file() and not path.is_symlink()}
        code = {name for name in ours if not name.startswith('debian/')}
        locks = [path for name, path in ours.items() if name.split('/')[-1] == 'Cargo.lock']
        parts = {'orig': 0, 'debian': 0, 'orig-vendor': 0}
        for name in build.files:
            if name.endswith('.dsc'):
                continue
            part = next((part for part in parts if re.fullmatch(rf'{re.escape(source)}_[^_]+\.{part}\.tar\.\w+', name)), None)
            if not part or part == 'orig-vendor' and not locks:
                yield f'{name}: this tool does not know what belongs in it'
                continue
            parts[part] += 1
            if part == 'orig' and not code:
                if build.files[name]['sha256'] in self.pins:
                    continue
                installs = [path for package, deb in build.debs.items() if not package.endswith('-dbgsym')
                            for path, (kind, *_) in deb.contents.files.items() if kind != 'D' and not path.startswith('/usr/share/doc/')]
                if installs:
                    yield f"{name} isn't an archive that a tools/build/fetch-*.sh of this commit pins, and src/{source} " \
                        f"has no source for what the package installs, for example {shown(min(installs))}"
                    continue
            if not (self.folder / name).is_file():
                continue  # reported already
            try:
                held = tar_files(self.folder / name)
            except (tarfile.TarError, EOFError, OSError, lzma.LZMAError) as error:
                yield f'{name}: cannot read it: {error}'
                continue
            if part != 'debian' and len(tops := {path.partition('/')[0] for path in held}) > 1:
                yield f'{name} has {len(tops)} folders at the top, not one'
                continue
            if part == 'orig-vendor':
                yield from (f'{name}: {wrong}' for wrong in vendored(held, locks))
                continue
            if part == 'orig':
                held = {path.partition('/')[2]: data for path, data in held.items()}
            differ = (code if part == 'orig' else ours.keys() - code) - held.keys()
            for path, data in held.items():
                inside = path and '..' not in path.split('/') and not path.startswith('/')
                mine = ours.get(path) or (self.repo / path if part == 'orig' and inside else None)
                if data is None or not mine or not mine.is_file() or mine.read_bytes() != data:
                    differ.add(path)
            if part == 'orig' and not code and not held:
                yield f'{name} is empty'
            elif differ and part == 'orig' and not code:
                yield f"{name} isn't an archive that a tools/build/fetch-*.sh of this commit pins, and has files " \
                    f'this commit lacks, for example {shown(min(differ))}'
            elif differ:
                yield f"{name} isn't this commit's code: {len(differ)} files differ, for example {shown(min(differ))}"
        for part in ('orig', 'debian', *(['orig-vendor'] if locks else [])):
            if parts[part] != 1 and len(build.files) > 1:  # else it has no .dsc, reported already
                yield f'its source package has {parts[part]} .{part}.tar archives, not one'


def tar_files(path):
    """{path: contents} of a tar archive without its folders; None for what isn't a plain file."""
    with tarfile.open(fileobj=io.BytesIO(path.read_bytes())) as tar:
        return {member.name: tar.extractfile(member).read() if member.isreg() else None for member in tar if not member.isdir()}


def locked(lock):
    """The packages of a Cargo.lock."""
    return tomllib.loads(lock.read_text()).get('package', [])


def vendored(held, locks):
    """What is wrong with the crates cargo vendor made: they must be those of the Cargo.lock files, each
    with the checksum there and the files its own list has."""
    wanted = {f'{crate["name"]}-{crate["version"]}': crate.get('checksum') for lock in locks for crate in locked(lock) if 'source' in crate}
    found = {}
    for path, data in held.items():
        _, crate, name = (path.split('/', 2) + ['', ''])[:3]
        found.setdefault(crate, {})[name] = data
    for crate in sorted(wanted.keys() ^ found.keys()):
        yield f'{shown(crate)} is ' + ('missing' if crate in wanted else 'not in Cargo.lock')
    for crate in sorted(wanted.keys() & found.keys()):
        files = found[crate]
        try:
            listed = json.loads(files.pop('.cargo-checksum.json'))
            checksum, sums = listed['package'], dict(listed['files'])
        except (KeyError, ValueError, TypeError):
            yield f'{crate} has no usable .cargo-checksum.json'
            continue
        if checksum != wanted[crate]:
            yield f"{crate} isn't the one in Cargo.lock"
        elif sums != {name: digest(data) if data is not None else None for name, data in files.items()}:
            yield f"{crate}'s files aren't those its .cargo-checksum.json lists"


def crates(repo, report):
    """The crates in our Rust programs, from every Cargo.lock below src/."""
    found = {}
    for program in sorted(path for path in repo.glob('src/*') if path.is_dir()):
        manifests, locks = sorted(program.rglob('Cargo.toml')), sorted(program.rglob('Cargo.lock'))
        if manifests and not locks:
            report.problem('pins', f'src/{program.name} has no Cargo.lock')
        mine = {tomllib.loads(path.read_text()).get('package', {}).get('name') for path in manifests}
        for crate in (crate for lock in locks for crate in locked(lock)):
            name, version, checksum = crate['name'], crate['version'], crate.get('checksum', '')
            if 'source' not in crate:
                if name not in mine:
                    report.problem('pins', f'{name} {version} is a crate from a folder outside src/{program.name}')
            elif crate['source'] != CRATES_IO or not HASH.fullmatch(checksum):
                report.problem('pins', f'{name} {version} comes from {crate["source"]}, or has no checksum')
            else:
                file = f'{name}-{version}.crate'
                entry = found.setdefault((name, version, checksum), {
                    'name': name, 'version': version, 'file': file, 'sha256': checksum,
                    'url': f'https://static.crates.io/crates/{name}/{file}', 'needed_by': []})
                if program.name not in entry['needed_by']:
                    entry['needed_by'].append(program.name)
    return [found[key] for key in sorted(found)]
