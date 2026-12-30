#!/bin/sh
# private_iso_test.sh
#
# Test ISOs stay private: no workflow uploads one unless it is encrypted, and
# tools/build/test-iso.sh makes the key, encrypts and fetches. Fake gh; age is faked too where it
# isn't installed. All writes go to a temporary directory.
#
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
repo=$PWD
tool=$repo/tools/build/test-iso.sh

work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
failures=0
fail() {
	echo "FAIL: $*" >&2
	failures=$((failures + 1))
}

# ---- the workflows ----
# An allow-list: every step that hands files to someone names exactly what it hands over, and
# no unknown action is used. A script that copies or sends an ISO somewhere can't be caught
# for certain; the obvious ways are.
cat >"$work/check.py" <<'PY'
import re
import sys
from pathlib import Path

BY_HAND = "github.event_name == 'workflow_dispatch'"
# Vesper's own packages and their source packages (.dsc, .tar.* and what built them) are in
# dist/; .tar.gz is Fluent's own archive. MANIFEST.json and unowned.txt hold names, versions and
# checksums only (tools/build/source-bundle.py).
PLAIN = {'build.log', 'boot-shots/', 'install-shots/', 'bios-shots/', 'beside-shots/', 'replace-shots/', '_site', '~/.cargo/registry', 'dist/*.deb', 'dist/*.dsc',
         'dist/*.tar.gz', 'dist/*.tar.xz', 'dist/*.buildinfo', 'dist/*.changes', 'dist/MANIFEST.json', 'dist/unowned.txt'}
# The only commands that may name an ISO, each the whole of its step.
ISO_COMMANDS = {
    'make iso VESPER_DEBS=dist',
    """sh tests/boot/boot-smoke.sh "$(ls -1 *.iso | head -n 1)" boot-shots 420 '#eceef1' '#17181b'""",
    'sh tests/boot/install-pair.sh --bios "$(ls -1 *.iso | head -n 1)" install-shots bios-shots',
    'sh tests/boot/install-pair.sh "$(ls -1 *.iso | head -n 1)" beside-shots replace-shots',
}
HANDS_OVER = {'actions/upload-artifact', 'actions/upload-pages-artifact', 'actions/cache'}
HARMLESS = {'actions/checkout', 'actions/download-artifact', 'actions/configure-pages', 'actions/deploy-pages',
            'EmbarkStudios/cargo-deny-action'}


def steps(text):
    """Each step of each job as {key: value}, its with: entries included, in order."""
    found, step, depth, block = [], None, None, None
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith('#'):
            continue
        indent = len(line) - len(line.lstrip())
        if line.strip() == 'steps:':
            depth, step = None, None
            continue
        if block and indent > block[1]:
            step[block[0]] += '\n' + line.strip()
            continue
        block = None
        if re.match(r'\s*- ', line) and depth in (None, indent):
            depth, step = indent, {}
            found.append(step)
            line, indent = line.replace('- ', '  ', 1), indent + 2
        if step is None or (depth is not None and indent <= depth):
            step = None if step is not None and indent <= depth else step
            continue
        match = re.match(r'\s*([\w-]+):\s*(.*)$', line)
        if match:
            key, value = match[1], match[2].strip()
            if value in ('|', '>', '|-', '>-', ''):
                step[key], block = '', (key, indent) if key != 'with' and value else None
            else:
                step[key] = value.strip('"\'') if value[:1] in '"\'' else value
    return found


def problems(text):
    encrypted = False
    for step in steps(text):
        uses, run = step.get('uses', '').split('@')[0].split(' ')[0], step.get('run', '')
        if 'test-iso.sh encrypt' in run:
            encrypted = step.get('if') == BY_HAND
        elif run.strip() not in ISO_COMMANDS and re.search(r'\.iso\b|squashfs(?!-tools)|\bbinary/', run):
            yield f'a script handles the ISO: {run[:60]}'
        if re.search(r'gh release|curl[^\n]* (-T|--upload-file|-F|--form|-d|--data\S*) |\bscp\b|\brsync\b', run):
            yield f'a script sends files away: {run[:60]}'
        if not uses:
            continue
        if uses not in HANDS_OVER | HARMLESS:
            yield f'{uses} is not an action this test knows'
        if uses in HANDS_OVER:
            path = step.get('path', '')
            if path == '*.iso.age':
                if not encrypted or step.get('if') != BY_HAND:
                    yield 'the encrypted ISO is uploaded without encrypting it first, or in every build'
            elif not path.strip() or not set(path.split('\n')) - {''} <= PLAIN:
                yield f'{uses} hands over {path!r}'


for path in sys.argv[1:]:
    for problem in problems(Path(path).read_text()):
        sys.exit(f'{path}: {problem}')
PY
find .github/workflows -name '*.y*ml' -exec python3 -I "$work/check.py" {} + || fail 'a workflow may publish an ISO'
flow=.github/workflows/build-iso.yml
grep -q 'path: "\*\.iso\.age"' "$flow" || fail 'build-iso.yml no longer uploads the encrypted ISO'
# The check itself must notice each of these.
planted() { # NAME SED-SCRIPT
	sed "$2" "$flow" >"$work/planted.yml"
	! cmp -s "$flow" "$work/planted.yml" || fail "planted $1: nothing changed"
	! python3 -I "$work/check.py" "$work/planted.yml" >/dev/null 2>&1 || fail "not noticed: $1"
}
planted 'a plain ISO' 's/\*\.iso\.age/*.iso/'
for path in . './**' '"**"' 'vesper-*' 'binary/' 'binary/live/filesystem.squashfs' '${{ github.workspace }}'; do
	planted "path $path" "s|path: build\\.log|path: $path|"
done
planted 'everything beside the list of sources' 's|^            dist/MANIFEST\.json|            dist/|'
planted 'a list of paths' 's/path: build\.log/path: |\
            build.log\
            */'
planted 'no encryption' 's/test-iso\.sh encrypt/test-iso.sh nothing/'
planted 'no condition' "s/^        if: github.event_name == 'workflow_dispatch'\$//"
planted 'pushes too' "s/== 'workflow_dispatch'\$/== 'workflow_dispatch' || github.event_name == 'push'/"
planted 'another action' 's/uses: actions\/upload-artifact@/uses: ncipollo\/release-action@/'
planted 'a copy among the screenshots' 's/^        run: sh tests\/boot\/check-initrd\.sh.*/        run: cp *.iso boot-shots\//'
planted 'the system taken out of the ISO' 's/^        run: sh tests\/boot\/check-initrd\.sh.*/        run: cp build\/live\/filesystem.squashfs dist\//'
planted 'a copy behind the install test' 's/^\(        run: sh tests\/boot\/install-pair\.sh --bios .*\)$/\1 \&\& cp *.iso install-shots\//'
planted 'a copy behind the test beside another system' 's/^\(        run: sh tests\/boot\/install-pair\.sh "\$(ls .*\)$/\1 \&\& cp *.iso beside-shots\//'
planted 'a copy behind the boot test' 's/^\(          sh tests\/boot\/boot-smoke\.sh .*\)$/\1; cp *.iso boot-shots\//'
planted 'an upload by curl' 's/^        run: sh tests\/boot\/check-initrd\.sh.*/        run: curl -T thing https:\/\/example.invalid/'
# A build started by hand must stop at once without a key, not after an hour.
sed -n '/^  check:/,/^  [a-z-]*:$/p' "$flow" | grep -q 'test-iso\.sh check-key' ||
	fail 'the first job must check for a key when a build is started by hand'
sed -n '/^  check:/,/^  [a-z-]*:$/p' "$flow" | awk '/apt-get install.* age( |$)/ { age = 1 } /test-iso\.sh check-key/ { found = age } END { exit !found }' ||
	fail 'the first job must install age before it checks the key with it'

# ---- the tool ----
bin=$work/bin
mkdir -p "$bin" "$work/tools" "$work/away"
if ! command -v age >/dev/null 2>&1; then
	echo 'note: age is not installed; using a stand-in'
	cat >"$bin/age-keygen" <<'FAKE'
#!/bin/sh
if [ "$1" = -y ]; then sed -n 's/^AGE-SECRET-KEY-/age1/p' "$2"; else echo "AGE-SECRET-KEY-$$" >"$2"; fi
FAKE
	cat >"$bin/age" <<'FAKE'
#!/bin/sh
# age --encrypt --recipients-file KEYS [--output OUT IN] | --decrypt --identity KEY --output OUT IN
case $1 in
--encrypt)
	! grep -v -e '^age1[0-9][0-9]*$' -e '^#' -e '^$' "$3" >&2 || exit 1
	{ grep '^age1' "$3"; echo --; rev ${6:+"$6"}; } >"${5:-/dev/stdout}" ;;
--decrypt)
	grep -qx "$(sed -n 's/^AGE-SECRET-KEY-/age1/p' "$3")" "$6" || exit 1
	sed '1,/^--$/d' "$6" | rev >"$5" ;;
esac
FAKE
fi
cat >"$bin/gh" <<'FAKE'
#!/bin/sh
echo "$*" >>"$FAKE_GH/calls"
case "$1 $2" in
'run list') cat "$FAKE_GH/newest" ;;
'run download')
	[ -e "$FAKE_GH/vesper.iso.age" ] || exit 1
	case " $* " in *" --name $(cat "$FAKE_GH/name") "*) ;; *) echo 'no artifact matches' >&2; exit 1 ;; esac
	while [ "$1" != --dir ]; do shift; done
	cp "$FAKE_GH/vesper.iso.age" "$2/" ;;
esac
FAKE
chmod +x "$bin"/*
export PATH="$bin:$PATH" FAKE_GH="$work/gh"
export VESPER_TEST_ISO_KEY="$work/home/test-iso.key" VESPER_TEST_ISO_KEYS="$work/keys.txt"
mkdir "$FAKE_GH"
# The name the workflow uploads under: the fake gh knows no other.
sed -n '/uses: actions\/upload-artifact/,/path:/p' .github/workflows/build-iso.yml |
	awk '$1 == "name:" { name = $2 } /path: "\*\.iso\.age"/ { print name }' >"$FAKE_GH/name"
[ -s "$FAKE_GH/name" ] || fail 'cannot tell what build-iso.yml calls the encrypted ISO'
grep -v '^age1' .github/test-iso-keys.txt >"$VESPER_TEST_ISO_KEYS" || :
cd "$work/away"
printf 'not really an ISO\n' >vesper.iso

if sh "$tool" encrypt vesper.iso 2>"$work/err"; then fail 'encrypt without a key must fail'; fi
grep -q 'no public key' "$work/err" || fail "encrypt without a key must say so: $(cat "$work/err")"
[ ! -e vesper.iso.age ] || fail 'encrypt without a key left a file to upload'
if sh "$tool" check-key 2>/dev/null; then fail 'check-key without a key must fail'; fi

out=$(sh "$tool" key) || fail 'key'
case $(ls -l "$VESPER_TEST_ISO_KEY") in -rw-------*) ;; *) fail 'the private key must be readable by its owner only' ;; esac
[ "$(grep -c '^age1' "$VESPER_TEST_ISO_KEYS")" = 1 ] || fail 'the public key must be in the list'
! grep -q SECRET "$VESPER_TEST_ISO_KEYS" || fail 'the private key must not be in the list'
case $out in *SECRET*) fail 'the private key must not be shown' ;; esac
before=$(cksum <"$VESPER_TEST_ISO_KEY")
sh "$tool" key >/dev/null || fail 'key again'
[ "$(cksum <"$VESPER_TEST_ISO_KEY")" = "$before" ] || fail 'key again replaced the private key'
[ "$(grep -c '^age1' "$VESPER_TEST_ISO_KEYS")" = 1 ] || fail 'key again listed the public key twice'
# Without VESPER_TEST_ISO_KEYS, as in CI, the list is the repository's own, from any folder.
mkdir -p "$work/copy/tools/build" "$work/copy/.github"
cp "$tool" "$work/copy/tools/build/test-iso.sh"
cp "$VESPER_TEST_ISO_KEYS" "$work/copy/.github/test-iso-keys.txt"
(unset VESPER_TEST_ISO_KEYS && sh "$work/copy/tools/build/test-iso.sh" check-key) || fail "check-key with the repository's own list"
# The list was thrown away or is another branch's: the public half comes back.
grep -v '^age1' .github/test-iso-keys.txt >"$VESPER_TEST_ISO_KEYS" 2>/dev/null || : >"$VESPER_TEST_ISO_KEYS"
sh "$tool" key >/dev/null || fail 'key with the public half missing'
[ "$(grep -c '^age1' "$VESPER_TEST_ISO_KEYS")" = 1 ] || fail 'the public half did not come back'

sh "$tool" check-key || fail 'check-key'
# Every key in the list must be one age can use, not just look like one.
cp "$VESPER_TEST_ISO_KEYS" "$work/keys.kept"
for bad in age1invalid age1; do
	echo "$bad" >"$VESPER_TEST_ISO_KEYS"
	if sh "$tool" check-key 2>"$work/err"; then fail "check-key accepted $bad"; fi
	grep -q "^test-iso: age can't use the keys" "$work/err" || fail "check-key must explain ($bad): $(cat "$work/err")"
	{ cat "$work/keys.kept"; echo age1invalid; } >"$VESPER_TEST_ISO_KEYS"
	if sh "$tool" check-key 2>/dev/null; then fail 'check-key accepted a list with one bad key'; fi
done
cp "$work/keys.kept" "$VESPER_TEST_ISO_KEYS"
sh "$tool" encrypt vesper.iso || fail 'encrypt'
! grep -q 'really an ISO' vesper.iso.age || fail 'the encrypted ISO holds the plain one'
mv vesper.iso.age "$FAKE_GH/"
echo 4242 >"$FAKE_GH/newest"
# Under an ordinary umask, the decrypted ISO must still be its owner's alone.
fetched=$(umask 022 && sh "$tool" get 2>/dev/null) || fail 'get'
case $(ls -l test-4242.iso) in -rw-------*) ;; *) fail "other people can read the fetched ISO: $(ls -l test-4242.iso)" ;; esac
[ "$fetched" = test-4242.iso ] || fail 'get must name the ISO after its run'
cmp -s vesper.iso test-4242.iso || fail 'the fetched ISO must be the one encrypted'
# live-build's clean, which make iso runs, removes NAME*.iso.
name=$(sed -n 's/.*--image-name "\(.*\)".*/\1/p' "$repo/auto/config")
case $fetched in "${name:?}"*) fail 'the next make iso would remove the fetched ISO' ;; esac
grep -q -- '--event workflow_dispatch' "$FAKE_GH/calls" || fail 'get must look only at builds started by hand'
sh "$tool" get 77 >/dev/null 2>&1 || fail 'get RUN'
grep -q '^run download 77 ' "$FAKE_GH/calls" || fail 'get RUN must fetch that run'

# Another key, no build, no file: an explanation, and nothing left behind.
rm -f test-*.iso
for case in key build file; do
	cp "$VESPER_TEST_ISO_KEY" "$work/key.kept"
	case $case in
	key) rm "$VESPER_TEST_ISO_KEY"; VESPER_TEST_ISO_KEYS="$work/other" sh "$tool" key >/dev/null ;;
	build) : >"$FAKE_GH/newest" ;;
	file) echo 5 >"$FAKE_GH/newest"; rm "$FAKE_GH/vesper.iso.age" ;;
	esac
	if sh "$tool" get >/dev/null 2>"$work/err"; then fail "get must fail (wrong $case)"; fi
	grep -q '^test-iso: ' "$work/err" || fail "get must explain (wrong $case)"
	cp "$work/key.kept" "$VESPER_TEST_ISO_KEY"
done
[ "$(ls)" = vesper.iso ] || fail "files left behind: $(ls)"

# The real list holds public keys and comments only.
if grep -v '^#' "$repo/.github/test-iso-keys.txt" | grep -v '^age1[0-9a-z]*$' | grep -q .; then
	fail '.github/test-iso-keys.txt holds something that is not a public key'
fi

[ "$failures" = 0 ] || exit 1
echo 'private_iso_test: ok'
