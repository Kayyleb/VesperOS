# system.py
"""The files of the system: whose each one is, and whether it still is that package's own."""
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
import collections
import os
import re

from .common import FIRMWARE, Failure, digest, shown, text_of
from .image import Paths

PROGRAM_FOLDERS = ('/usr/bin/', '/usr/sbin/', '/usr/lib/', '/usr/lib32/', '/usr/lib64/', '/usr/libx32/',
                   '/usr/libexec/', '/usr/local/', '/usr/games/', '/opt/', '/srv/')
INFO = '/var/lib/dpkg/info/'
EMPTY = digest(b'')


class Known:
    """tools/build/source-bundle.known: lines of KIND WHAT REASON, or copy WHAT FROM REASON."""
    WORDS = ('made', 'copy', 'filled', 'changed', 'diverted', 'no-source')

    def __init__(self, path):
        self.entries, self.used = [], set()
        for number, line in enumerate(path.read_text().splitlines(), 1):
            if line.strip() and not line.startswith('#'):
                try:
                    self.add(line)
                except ValueError as error:
                    raise Failure(f'{path.name} line {number}: {error}') from None

    def add(self, line):
        kind = line.split()[0]
        words = line.split(None, 3 if kind == 'copy' else 2)
        if kind not in self.WORDS or len(words) < (4 if kind == 'copy' else 3):
            raise ValueError(f'expected "KIND WHAT REASON", KIND one of {", ".join(self.WORDS)}, or "copy WHAT FROM REASON"')
        paths = [] if kind == 'no-source' else words[1:-1]
        if wrong := next((path for path in paths if not path.startswith('/')), None):
            raise ValueError(f'{wrong} is not a full path')
        if kind != 'made' and '*' in ''.join(words[1:-1]):
            raise ValueError(f'{kind} takes exact names, without *')
        if any(path.startswith(FIRMWARE) for path in paths):
            raise ValueError("firmware can't be excused")
        # * stays within a folder, ** doesn't.
        pattern = ''.join({'**': '.*', '*': '[^/]*'}.get(part) or re.escape(part)
                          for part in re.split(r'(\*\*|\*)', words[1]))
        self.entries.append((kind, words[1], re.compile(pattern, re.DOTALL), words[-1], words[2]))

    def entry(self, kind, what):
        for entry in self.entries:
            if entry[0] == kind and entry[2].fullmatch(what):
                self.used.add(entry[:2])
                return entry
        return None

    def reason(self, kind, what):
        entry = self.entry(kind, what)
        return entry and entry[3]

    def copied_from(self, what):
        entry = self.entry('copy', what)
        return entry and entry[4]

    def unused(self):
        return [f'{kind} {what}' for kind, what, *_ in self.entries if (kind, what) not in self.used]


class Owned:
    """What the packages' .debs say about the system's files."""

    def __init__(self, files, packages):
        self.files, self.paths, self.moved = files, Paths(files), {}
        if diversions := files.get('/var/lib/dpkg/diversions'):
            rows = text_of(diversions.data).splitlines()
            for path, target, by in zip(rows[::3], rows[1::3], rows[2::3]):
                self.moved[path] = (target, by)
        # {path: package}, and {path: [(package, (kind, checksum or target, code), is it a setting)]}
        self.owner, self.claims = {}, collections.defaultdict(list)
        for package in packages:
            if package.contents:
                for path, what in package.contents.files.items():
                    place = self.place(path, package)
                    self.owner[place] = package
                    self.claims[place].append((package, what, path in package.contents.settings))
            else:  # reported already; its files still aren't nobody's
                for path in self.listed(package):
                    self.owner[self.place(path, package)] = package

    def place(self, path, package):
        """Where a package's file really is. A diversion moves everyone's file except that of the
        package that asked for it."""
        target, by = self.moved.get(path, (path, None))
        return self.paths.real(path if by == package.name else target)

    def info(self, package, kind):
        """dpkg's own file about a package, as (path, File or None)."""
        names = [f'{INFO}{name}.{kind}' for name in (f'{package.name}:{package.arch}', package.name)]
        return next(((name, self.files[name]) for name in names if name in self.files), (names[1], None))

    def listed(self, package):
        file = self.info(package, 'list')[1]
        return text_of(file.data).splitlines() if file and file.data else []


def script_words(script):
    """The words of a script, with its plain NAME=value settings filled in."""
    values = collections.defaultdict(set)
    for name, value in re.findall(r'''^\s*(\w+)=["']?([\w./+:-]*)["']?\s*$''', script, re.MULTILINE):
        values[name].add(value)

    def filled(match):
        known = values[match[1] or match[2]]
        return next(iter(known)) if len(known) == 1 else match[0]
    return set(re.split(r'''[\s"';|&()]+''', re.sub(r'\$(?:\{(\w+)\}|(\w+))', filled, script)))


def check_diversions(owned, packages, known, report):
    """Every moved file is moved by a package's own installation script, or by a hook of ours on
    purpose: the image's list of diversions decides whose file is whose."""
    by_name = {package.name: package for package in packages if package.contents}
    for path, (target, by) in sorted(owned.moved.items()):
        if by == ':':
            if known.reason('diverted', path):
                continue
        elif by in by_name:
            # The script has the name, or finds it among the package's own files; and the new name.
            contents, name = by_name[by].contents, os.path.basename(path)
            if {path, target} <= script_words(contents.diverts):
                continue
            ending = os.path.basename(target).replace(name, '').strip('.') or os.path.basename(target)
            if ending in contents.diverts and (name in contents.diverts or '/usr' + path in contents.files):
                continue
        who = 'a hook' if by == ':' else shown(by)
        report.problem('database', f'{shown(path)} is moved to {shown(target)} by {who}')


def matches(file, what):
    kind, value, _ = what
    if kind == 'R':
        return file.kind == 'R' and file.digest == value
    if kind == 'S':
        return file.kind == 'S' and file.target == value
    return kind != 'D' or file.kind in 'DS'  # a folder may be a link to one


def check_packages(files, owned, packages, own, known, report):
    """The packages' files are their .debs' files, and dpkg's notes on them too. Returns lines for
    unowned.txt."""
    lines, notes = [], set()
    for path, claims in sorted(owned.claims.items()):
        file = files.get(path)
        if file is None:
            if all(what[0] in 'RS' for _, what, _ in claims):
                lines.append(f'{shown(path)}\tmissing, from {claims[0][0].name}')
                for package, _, _ in claims:
                    if package.name in own:
                        report.problem('own', f'{package.name} {package.version}: {shown(path)} is not in the image')
            continue
        # Packages may share a file, or one may have taken it over from another.
        if any(matches(file, what) for _, what, _ in claims):
            continue
        package, what, setting = claims[-1]
        firm = file.code == 'program' or path.startswith(FIRMWARE)
        runs = firm or file.code or what[2] or path.startswith(PROGRAM_FOLDERS)
        if setting and file.kind == 'R' and not runs:
            lines.append(f'{shown(path)}\ta setting of {package.name}, changed')
        elif file.kind == 'R' and not runs and what[:2] == ('R', EMPTY) and (reason := known.reason('filled', path)):
            lines.append(f'{shown(path)}\t{reason}')
        elif firm or not known.reason('changed', path):
            now = '' if file.kind == what[0] else ', a link in the package' if what[0] == 'S' else ', no longer a plain file'
            report.problem('changed', f'{shown(path)} ({package.name} {package.version}{now})')
    for package in packages:
        if not package.contents:
            notes.update(path for path in files if path.startswith((f'{INFO}{package.name}.', f'{INFO}{package.name}:')))
            continue
        what = f'{package.name} {package.version}'
        path, listed = owned.info(package, 'list')
        notes.add(path)
        if not listed:
            report.problem('database', f'{what}: no list of its files')
        extra = [path for path in owned.listed(package) if path not in package.contents.files and path != '/.']
        for path in extra:
            report.problem('database', f'{what}: lists {shown(path)}, which its .deb does not have')
        for member, wanted in package.contents.control.items():
            path, file = owned.info(package, member)
            notes.add(path)
            if member != 'control' and (file is None or file.digest != wanted):
                report.problem('database', f"{what}: its {member} {'differs from the .deb' if file else 'is missing'}")
        if 'md5sums' not in package.contents.control:  # dpkg writes one itself then
            notes.add(owned.info(package, 'md5sums')[0])
    for path, file in sorted(files.items()):
        if path.startswith(INFO) and file.kind != 'D' and path not in notes and \
                not (path == INFO + 'format' and file.digest == digest(b'1\n')):
            report.problem('database', f'{shown(path)} belongs to no installed package')
    return lines


def check_ours(files, owned, includes, known, report):
    """The files of config/includes.chroot are in the image as the commit has them. Returns
    {path: what to say about it in unowned.txt}."""
    ours = {}
    for source in sorted(path for path in includes.rglob('*') if path.is_file() and not path.is_symlink()):
        path = owned.paths.real('/' + str(source.relative_to(includes)))
        file = files.get(path)
        if file is None:
            continue  # a hook moved it or used it up; what became of it has to be explained itself
        if file.kind == 'R' and file.digest == digest(source.read_bytes()):
            ours[path] = 'the same as in config/includes.chroot'
        elif path not in owned.owner:  # those are compared with their package's
            ours[path] = known.reason('changed', path) or 'PROBLEM'
            if ours[path] == 'PROBLEM':
                report.problem('ours', shown(path))
    return ours


# Pictures of thousands of packages, most of which aren't here, for the app store; apt brings them back.
OTHERS_ICONS = '/var/lib/swcatalog/icons/'


def check_unowned(files, owned, explained, known, report):
    """No file of the system is unexplained: explained has those other checks account for, {path: how}.
    Returns the lines of unowned.txt."""
    folders, lines = collections.Counter(), []
    for path, file in sorted(files.items()):
        if path in owned.owner or file.kind not in 'RS':
            continue
        why, problem = '', None
        if file.code == 'program':
            problem = 'program'
        elif path.startswith(FIRMWARE):
            end = owned.paths.target(path)
            # A link: another name of a package's file (regulatory.db is an alternative).
            if file.kind == 'S' and (end in owned.owner or end not in files):
                why = 'link to ' + shown(end)
            else:
                problem = 'firmware'
        elif path in explained:
            why = explained[path]
        elif path.startswith(OTHERS_ICONS):
            problem = 'unowned'
        elif origin := known.copied_from(path):
            source = files.get(origin)
            if source and origin in owned.owner and source.digest and source.digest == file.digest:
                why = f'a copy of {origin}'
            else:
                problem = 'unowned'
                why = f', not the same as {origin}'
        elif file.kind == 'R' and not path.startswith(INFO) and (file.code or path.startswith(PROGRAM_FOLDERS)):
            why = known.reason('made', path) or ''
            problem = None if why else 'unowned'
        if file.kind == 'S' and not why and not problem:
            why = 'link to ' + shown(owned.paths.target(path))
        if problem:
            report.problem(problem, f'{shown(path)} ({file.size:,} bytes{why})')
            why = 'PROBLEM'
        lines.append(f'{shown(path)}\t{why}' if why else shown(path))
        folders['/'.join(path.split('/')[:4])] += 1
    report.note(f'{folders.total():,} files no package owns, by folder; every one is in unowned.txt',
                [f'{count:7,}  {shown(folder)}' for folder, count in folders.most_common()])
    return lines
