"""Vesper's own packages and the source that goes with them."""
import io
import lzma
import re
import tarfile
import tomllib

from .common import digest, sha256, shown
from .debian import read_deb, stanzas

HASH = re.compile(r'[0-9a-f]{64}')
# A Rust program has Rust's standard library inside, so its .deb must name that source
# (Static-Built-Using, debian/rules). This one was made before ours did.
NO_RUST_SOURCE = ('vesper-search', '0.1.0-1+deb13')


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
        self.pins = {checksum for script in repo.glob('tools/fetch-*.sh')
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
            if (self.repo / 'src' / build.source[0] / 'Cargo.lock').is_file() and not package.name.endswith('-dbgsym') and \
                    any(code == 'program' for _, _, code in deb.contents.files.values()) and \
                    not any(name.startswith('rustc') for name, _ in deb.built_using) and build.source != NO_RUST_SOURCE:
                report.problem('own', f"{what} holds a Rust program but doesn't name the source of Rust's standard library "
                               '(Static-Built-Using)')
            entry = self.sources.setdefault(build.source, {
                'name': build.source[0], 'version': build.source[1], 'needed_by': [], 'files': list(build.files.values())})
            entry['needed_by'] = sorted({*entry['needed_by'], package.name})

    def same_code(self, build):
        """The source package holds what this commit does: every file below src/NAME, and nothing else
        but files that are elsewhere in the commit (LICENSE, the generators). Where src/NAME has only
        debian/, the program is somebody else's archive, whose checksum a tools/fetch-*.sh pins."""
        folder = self.repo / 'src' / build.source[0]
        ours = {str(path.relative_to(folder)): path for path in folder.rglob('*') if path.is_file() and not path.is_symlink()}
        code = {name for name in ours if not name.startswith('debian/')}
        for name in build.files:
            if re.fullmatch(r'.*\.orig\.tar\.\w+', name):
                if not code:
                    if build.files[name]['sha256'] not in self.pins:
                        yield f"{name} isn't an archive that a tools/fetch-*.sh of this commit pins"
                    continue
                wanted, top = code, r'[^/]+/'
            elif re.fullmatch(r'.*\.debian\.tar\.\w+', name):
                wanted, top = ours.keys() - code, ''
            else:
                continue
            path = self.folder / name
            if not path.is_file():
                continue  # reported already
            try:
                with tarfile.open(fileobj=io.BytesIO(path.read_bytes())) as tar:
                    held = {re.sub(f'^{top}', '', member.name): digest(tar.extractfile(member).read())
                            for member in tar if member.isreg()}
            except (tarfile.TarError, EOFError, OSError, lzma.LZMAError) as error:
                yield f'{name}: cannot read it: {error}'
                continue
            differ = wanted - held.keys()
            for file, checksum in held.items():
                source = ours.get(file) or (self.repo / file if top else None)
                if not source or not source.is_file() or digest(source.read_bytes()) != checksum:
                    differ.add(file)
            if differ:
                yield f"{name} isn't this commit's code: {len(differ)} files differ, for example {shown(min(differ))}"


def crates(repo, report):
    """The crates in vesper-search, from its Cargo.lock."""
    found = []
    for crate in tomllib.loads((repo / 'src/vesper-search/Cargo.lock').read_text())['package']:
        name, version, checksum = crate['name'], crate['version'], crate.get('checksum', '')
        if 'source' not in crate:
            if name != 'vesper-search':
                report.problem('pins', f'{name} {version} is a crate from a local folder')
        elif crate['source'] != 'registry+https://github.com/rust-lang/crates.io-index' or not HASH.fullmatch(checksum):
            report.problem('pins', f'{name} {version} comes from {crate["source"]}, or has no checksum')
        else:
            file = f'{name}-{version}.crate'
            found.append({'name': name, 'version': version, 'file': file, 'sha256': checksum,
                          'url': f'https://static.crates.io/crates/{name}/{file}'})
    return found
