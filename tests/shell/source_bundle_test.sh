#!/bin/sh
# source_bundle_test.sh
#
# tools/build/source-bundle.py list on small made-up ISOs: a system with a few packages, Debian's
# lists for them, pool/, boot files and a build log; then the same with one thing wrong at a
# time (tests/fixtures/source_bundle: world.py makes the ISO, cases.py breaks it). xorriso, unsquashfs,
# grub-mkimage and gpgv are stand-ins; where the real xorriso and squashfs-tools are installed,
# one more ISO is made and read with those. Debian's servers are a folder served on this
# computer. Writes only to a temporary directory.
#
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
mkdir "$work/bin"

# The "ISO" is a tar file after its first 512 bytes, the "squashfs" is one.
cat >"$work/bin/xorriso" <<'PY'
#!/usr/bin/env python3
import os, sys, tarfile
options = sys.argv[1:]
assert options[:3] == ['-osirrox', 'on', '-indev'] and options[4:6] == ['-extract', '/'], options
with open(options[3], 'rb') as file:
    file.seek(512)
    with tarfile.open(fileobj=file) as tar:
        tar.extractall(options[6], filter='tar')
if os.environ.get('SWAP'):  # somebody writes another ISO there meanwhile
    with open(options[3], 'ab') as file:
        file.write(b'more')
PY
# An image that depends on every module and option, with the memory disk where GRUB has it.
cat >"$work/bin/grub-mkimage" <<'PY'
#!/usr/bin/env python3
import hashlib, os, struct, sys
from pathlib import Path
if os.environ.get('NOMAKE'):
    sys.exit('grub-mkimage: error: no such module')
options = sys.argv[1:]
given = {options[at]: options[at + 1] for at in range(0, len(options) - 1) if options[at] in ('-d', '-O', '-o', '-m', '-p')}
rest = [one for at, one in enumerate(options) if one not in given and (at == 0 or options[at - 1] not in given)]
modules = hashlib.sha256(b''.join(path.name.encode() + path.read_bytes() for path in sorted(Path(given['-d']).iterdir()))).digest()
disk = Path(given['-m']).read_bytes() if '-m' in given else None
parts = struct.pack('<II', 0, 40) + modules
if disk is not None:
    parts += struct.pack('<II', 1, 8 + len(disk)) + disk
if given['-O'].startswith('x86_64'):
    head = b'mimg' + bytes(4) + struct.pack('<QQ', 24, 24 + len(parts))
else:
    head = b'mimg' + struct.pack('<II', 12, 12 + len(parts))
Path(given['-o']).write_bytes(b'MZ' + ' '.join([given['-O'], given['-p'], *rest]).encode() + b'mimg' + bytes(30) + head + parts)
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
if os.environ.get('FAILS'):
    print('made up', file=sys.stderr)
sys.exit(1 if os.environ.get('CUT') or os.environ.get('FAILS') else 0)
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

real_path=
if command -v mksquashfs >/dev/null 2>&1 && command -v unsquashfs >/dev/null 2>&1 &&
	command -v xorriso >/dev/null 2>&1; then
	real_path=$PATH
else
	echo 'note: xorriso and squashfs-tools are not installed; only stand-ins are used'
fi
REAL_PATH=$real_path PATH="$work/bin:$PATH" python3 -B tests/fixtures/source_bundle/cases.py "$work" "$PWD"

# CI checks every ISO it builds, with the source packages of the packages in it.
grep -q 'pattern: "\*-source"' .github/workflows/build-iso.yml ||
	{ echo "FAIL: CI must fetch the source packages of Vesper's own packages" >&2; exit 1; }
# And a failed list fails the job: the last step's own commands, with each result of that step.
python3 -I - .github/workflows/build-iso.yml "$work" <<'PY'
import re, subprocess, sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
steps = re.split(r'\n(?=      - )', text)
at = {name: next((number for number, step in enumerate(steps) if re.search(pattern, step, re.M)), None) for name, pattern in (
    ('iso', r'^        run: make iso '), ('list', r'^        run: make sources$'), ('gate', r'OUTCOME: \$\{\{ steps\.sources\.outcome \}\}'))}
if None in at.values() or not at['iso'] < at['list'] < at['gate']:
    sys.exit(f'FAIL: CI must run make sources after make iso, and then a step that checks its outcome: {at}')
step, gate = steps[at['list']], steps[at['gate']]
if '\n        id: sources\n' not in step or '\n        if: ${{ !cancelled() }}\n' not in gate or 'continue-on-error' in gate:
    sys.exit('FAIL: the step that checks the outcome of make sources must always run and count')
commands = re.search(r'\n        run: \|\n((?:          .*\n?|\n)+)', gate + '\n')[1]
for outcome, want in (('success', True), ('failure', False), ('cancelled', False), ('skipped', False), ('', False)):
    done = subprocess.run(['bash', '-e', '-c', re.sub('^          ', '', commands, flags=re.M)], env={'OUTCOME': outcome, 'PATH': '/usr/bin:/bin'},
                          capture_output=True)
    if (done.returncode == 0) != want:
        sys.exit(f'FAIL: with {outcome!r}, the last step exits {done.returncode}')
PY

# make sources removes the last ISO's results before anything can fail, and takes Vesper's own
# files from git; and it fails when the check does. A stand-in for docker runs the command with
# stand-ins for apt-get and python3, which say what they were given.
mkdir -p "$work/make/dist" "$work/make/bin" "$work/make/config" "$work/make/src" "$work/make/tools"
cp Makefile "$work/make/"
cat >"$work/make/bin/docker" <<'EOF'
#!/bin/sh
while [ "$1" != sh ]; do shift; done
exec "$@"
EOF
cat >"$work/make/bin/apt-get" <<'EOF'
#!/bin/sh
cat >/dev/null  # it must not get the files
[ "$FAILS" != "apt-get $1" ]
EOF
cat >"$work/make/bin/python3" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >"$work/given.args"
cat >"$work/given.tar"
[ "\$FAILS" != check ]
EOF
chmod +x "$work/make/bin/docker" "$work/make/bin/apt-get" "$work/make/bin/python3"
(
	unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE ISO MAKEFLAGS MFLAGS GNUMAKEFLAGS
	export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=x GIT_AUTHOR_EMAIL=x@example.invalid
	export GIT_COMMITTER_NAME=x GIT_COMMITTER_EMAIL=x@example.invalid PATH="$work/make/bin:$PATH"
	cd "$work/make"
	for folder in config src tools; do echo committed >"$folder/file"; done
	git init -q . && git add config src tools && git commit -q -m x
	echo edited >config/file
	for iso in '' x.iso; do
		touch dist/MANIFEST.json dist/unowned.txt
		if make sources ISO="$iso" >/dev/null 2>&1; then [ -n "$iso" ]; else [ -z "$iso" ]; fi ||
			{ echo "FAIL: make sources with ISO='$iso'" >&2; exit 1; }
		[ ! -e dist/MANIFEST.json ] && [ ! -e dist/unowned.txt ] ||
			{ echo "FAIL: make sources with ISO='$iso' left the last results" >&2; exit 1; }
	done
	[ "$(cat "$work/given.args")" = '-IB tools/build/source-bundle.py list x.iso --checkout -' ] ||
		{ echo "FAIL: make sources runs: python3 $(cat "$work/given.args")" >&2; exit 1; }
	for fails in 'apt-get update' 'apt-get install' check; do
		! FAILS="$fails" make sources ISO=x.iso >/dev/null 2>&1 ||
			{ echo "FAIL: make sources succeeds although this failed: $fails" >&2; exit 1; }
	done
	[ "$(git get-tar-commit-id <"$work/given.tar")" = "$(git rev-parse HEAD)" ] &&
		[ "$(tar -xOf "$work/given.tar" config/file)" = committed ] ||
		{ echo 'FAIL: make sources must hand over the files of the commit' >&2; exit 1; }
)
echo 'source_bundle_test: ok'
