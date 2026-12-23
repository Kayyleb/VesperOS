#!/bin/sh
# Test ISOs stay private: no workflow uploads one unless it is encrypted, and
# tools/test-iso.sh makes the key, encrypts and fetches. Fake gh; age is faked too where it
# isn't installed. All writes go to a temporary directory.
set -eu
cd "$(dirname "$0")/.."
repo=$PWD
tool=$repo/tools/test-iso.sh

work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
failures=0
fail() {
	echo "FAIL: $*" >&2
	failures=$((failures + 1))
}

# ---- the workflows ----
cat >"$work/check.py" <<'PY'
import re
import sys
from pathlib import Path


def steps(text):
    """The steps of every job, each as its own block of text, in order."""
    lines, block, blocks, depth = text.splitlines(), [], [], None
    for line in lines:
        indent = len(line) - len(line.lstrip())
        if line.strip() == 'steps:':
            depth = None
            continue
        if re.match(r'\s*- ', line) and (depth is None or indent == depth):
            depth = indent
            if block:
                blocks.append('\n'.join(block))
            block = [line]
        elif block:
            block.append(line)
    return blocks + (['\n'.join(block)] if block else [])


def problems(text):
    found, encrypted = [], False
    by_hand = "if: github.event_name == 'workflow_dispatch'"
    for step in steps(re.sub(r'^\s*#.*$', '', text, flags=re.M)):
        if 'test-iso.sh encrypt' in step:
            encrypted = by_hand in step
        if not re.search(r'uses:\s*actions/(upload-artifact|upload-release-asset|cache)|gh release|gh-release', step):
            continue
        for iso in re.findall(r'\S*\*?\.iso\S*|path:\s*["\']?(?:\.|\*|\./?\*?)["\']?\s*$', step, re.M):
            if not iso.rstrip('"\'').endswith('.iso.age'):
                found.append(f'uploads {iso.strip()}')
            elif not encrypted or by_hand not in step:
                found.append('uploads the encrypted ISO without encrypting it first, or in every build')
    return found


for path in sys.argv[1:]:
    text = Path(path).read_text()
    for problem in problems(text):
        sys.exit(f'{path}: {problem}')
PY
python3 -I "$work/check.py" .github/workflows/*.yml || fail 'a workflow uploads an ISO anyone could download'
grep -q 'iso\.age' .github/workflows/build-iso.yml || fail 'build-iso.yml no longer uploads the encrypted ISO'
# The check itself must notice each of these.
flow=.github/workflows/build-iso.yml
planted() { # NAME SED-SCRIPT
	sed "$2" "$flow" >"$work/planted.yml"
	! cmp -s "$flow" "$work/planted.yml" || fail "planted $1: nothing changed"
	! python3 -I "$work/check.py" "$work/planted.yml" 2>/dev/null || fail "not noticed: $1"
}
planted 'a plain ISO' 's/\*\.iso\.age/*.iso/'
planted 'the whole folder' 's/path: build\.log/path: ./'
planted 'no encryption' 's/test-iso\.sh encrypt/test-iso.sh nothing/'
planted 'in every build' "s/^        if: github.event_name == 'workflow_dispatch'\$//"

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
# age --encrypt --recipients-file KEYS --output OUT IN | --decrypt --identity KEY --output OUT IN
case $1 in
--encrypt) { grep '^age1' "$3"; echo --; rev "$6"; } >"$5" ;;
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
	while [ "$1" != --dir ]; do shift; done
	cp "$FAKE_GH/vesper.iso.age" "$2/" ;;
esac
FAKE
chmod +x "$bin"/*
export PATH="$bin:$PATH" FAKE_GH="$work/gh"
export VESPER_TEST_ISO_KEY="$work/home/test-iso.key" VESPER_TEST_ISO_KEYS="$work/keys.txt"
mkdir "$FAKE_GH"
cp .github/test-iso-keys.txt "$VESPER_TEST_ISO_KEYS"
grep -v '^age1' .github/test-iso-keys.txt >"$VESPER_TEST_ISO_KEYS" || :
cd "$work/away"
printf 'not really an ISO\n' >vesper.iso

if sh "$tool" encrypt vesper.iso 2>"$work/err"; then fail 'encrypt without a key must fail'; fi
grep -q 'no public key' "$work/err" || fail "encrypt without a key must say so: $(cat "$work/err")"
[ ! -e vesper.iso.age ] || fail 'encrypt without a key left a file to upload'

out=$(sh "$tool" key) || fail 'key'
case $(ls -l "$VESPER_TEST_ISO_KEY") in -rw-------*) ;; *) fail 'the private key must be readable by its owner only' ;; esac
[ "$(grep -c '^age1' "$VESPER_TEST_ISO_KEYS")" = 1 ] || fail 'the public key must be in the list'
! grep -q SECRET "$VESPER_TEST_ISO_KEYS" || fail 'the private key must not be in the list'
case $out in *SECRET*) fail 'the private key must not be shown' ;; esac
before=$(cksum <"$VESPER_TEST_ISO_KEY")
if sh "$tool" key >/dev/null 2>&1; then fail 'a second key must be refused'; fi
[ "$(cksum <"$VESPER_TEST_ISO_KEY")" = "$before" ] || fail 'a second key replaced the first'

sh "$tool" encrypt vesper.iso || fail 'encrypt'
! grep -q 'really an ISO' vesper.iso.age || fail 'the encrypted ISO holds the plain one'
mv vesper.iso.age "$FAKE_GH/"
echo 4242 >"$FAKE_GH/newest"
[ "$(sh "$tool" get 2>/dev/null)" = vesper-test-4242.iso ] || fail 'get must name the ISO after its run'
cmp -s vesper.iso vesper-test-4242.iso || fail 'the fetched ISO must be the one encrypted'
grep -q -- '--event workflow_dispatch' "$FAKE_GH/calls" || fail 'get must look only at builds started by hand'
sh "$tool" get 77 >/dev/null 2>&1 || fail 'get RUN'
grep -q '^run download 77 ' "$FAKE_GH/calls" || fail 'get RUN must fetch that run'

# Another key, no build, no file: an explanation, and nothing left behind.
rm -f vesper-test-*.iso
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
