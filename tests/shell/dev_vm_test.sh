#!/bin/sh
# dev_vm_test.sh
#
# tools/vm/dev-vm.sh, which makes the virtual machine for the tests: what it downloads, starts,
# sends and deletes. QEMU, ssh and curl are stand-ins; "ssh" runs its command in a folder here.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
script=$PWD/tools/vm/dev-vm.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
	echo "FAIL: $*" >&2
	exit 1
}
pass() { echo "PASS: $*"; }

mkdir -p "$work/bin" "$work/guest" "$work/vm/seed"
export WORK="$work" VESPER_VM_DIR="$work/vm" VESPER_VM_PORT=1
cat >"$work/bin/curl" <<'FAKE'
#!/bin/sh
for a; do last=$a; done
while [ "$1" != -o ]; do shift; done
echo "curl $last" >>"$WORK/log"
case $last in
	*/SHA512SUMS)
		sum=$( (sha512sum "$WORK/image" 2>/dev/null || shasum -a 512 "$WORK/image") | cut -d ' ' -f 1)
		[ ! -e "$WORK/bad-sum" ] || sum=0
		for arch in amd64 arm64; do echo "$sum  debian-13-genericcloud-$arch.qcow2"; done >"$2" ;;
	*) cp "$WORK/image" "$2" ;;
esac
FAKE
# Up as long as there is a file "up". The command, always the last word, runs with its own home.
cat >"$work/bin/ssh" <<'FAKE'
#!/bin/sh
[ -e "$WORK/up" ] || exit 255
for a; do last=$a; done
case $last in
	*poweroff*) rm "$WORK/up" "$VESPER_VM_DIR/pid" ;;
	cloud-init*) ;;
	*) HOME=$WORK/guest PATH=$WORK/guest-bin:$PATH sh -c "$last" ;;
esac
FAKE
cat >"$work/bin/qemu-system-x86_64" <<'FAKE'
#!/bin/sh
echo "qemu $*" >>"$WORK/log"
echo 999999 >"$VESPER_VM_DIR/pid"
: >"$WORK/up"
FAKE
cp "$work/bin/qemu-system-x86_64" "$work/bin/qemu-system-aarch64"
printf '#!/bin/sh\necho "qemu-img $*" >>"$WORK/log"\n' >"$work/bin/qemu-img"
mkdir "$work/guest-bin"
printf '#!/bin/sh\necho "make $*" >>"$WORK/log"\n' >"$work/guest-bin/make"
chmod +x "$work"/bin/* "$work/guest-bin/make"
echo 'not really Debian' >"$work/image"
export PATH="$work/bin:$PATH"

vm() { sh "$script" "$@" >"$work/out" 2>&1; }

# Before there is one.
if vm test; then fail 'tests without a machine'; fi
grep -q 'not running' "$work/out" || fail "test, without a machine: $(cat "$work/out")"
pass 'says that it is not running'

: >"$work/bad-sum"
if vm up; then fail 'a changed image was taken'; fi
if [ -e "$work/vm/disk.qcow2" ] || grep -q '^qemu ' "$work/log"; then fail 'a changed image was used'; fi
rm "$work/bad-sum"
pass 'an image with another checksum is not used'

vm up || fail "up: $(cat "$work/out")"
[ -f "$work/vm/disk.qcow2" ] || fail 'no disk'
grep -q '^qemu .*hostfwd=tcp:127\.0\.0\.1:1-:22' "$work/log" || fail "reached from elsewhere: $(cat "$work/log")"
grep -qF "$(cat "$work/vm/key.pub")" "$work/vm/seed/user-data" || fail 'the key is not in it'
grep -q 'lock_passwd: true' "$work/vm/seed/user-data" || fail 'it has a password'
case $(ls -l "$work/vm/key") in -rw-------*) ;; *) fail 'others can read the key' ;; esac
pass 'made, and reached only from this computer with its key'

: >"$work/log"
vm up || fail "up again: $(cat "$work/out")"
[ ! -s "$work/log" ] || fail "up again did: $(cat "$work/log")"
pass 'up again does nothing'

# A checkout with a changed, a new, a deleted and an ignored file, one of them with a space.
repo=$work/repo
mkdir -p "$repo/tools/vm" "$repo/tests/shell"
cp "$script" "$repo/tools/vm/"
printf 'echo "ran one"\n' >"$repo/tests/shell/one_test.sh"
printf 'echo "ran two"; exit 1\n' >"$repo/tests/shell/two_test.sh"
printf 'echo "ran three"\n' >"$repo/tests/shell/three_test.sh"
echo '*.iso' >"$repo/.gitignore"
echo old >"$repo/changed file"
echo old >"$repo/deleted"
ln -s nowhere "$repo/link"
(cd "$repo" && git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm t)
echo new >"$repo/changed file"
echo new >"$repo/new file"
echo big >"$repo/vesper.iso"
rm "$repo/deleted"
script=$repo/tools/vm/dev-vm.sh
mkdir "$work/guest/vesper"
: >"$work/guest/vesper/from-last-time"

vm test one || fail "test one: $(cat "$work/out")"
grep -q 'ran one' "$work/out" && ! grep -q 'ran t' "$work/out" || fail "not only that test: $(cat "$work/out")"
grep -q 'all passed' "$work/out" || fail 'does not say that it passed'
there=$work/guest/vesper
[ "$(cat "$there/changed file")$(cat "$there/new file")" = newnew ] || fail 'not the files as they are now'
[ -L "$there/link" ] || fail 'a link was lost'
for file in deleted vesper.iso from-last-time; do [ ! -e "$there/$file" ] || fail "$file is there"; done
[ -z "$(git -C "$there" status --porcelain)" ] || fail 'the copy is not a clean repository'
pass 'the checkout as it is now, and one test'

if vm test one two three; then fail 'a failing test passes'; fi
if grep -q 'ran three\|all passed' "$work/out"; then fail "went on after a failure: $(cat "$work/out")"; fi
if vm test no-such; then fail 'takes a test there is not'; fi
if vm test '../../x; touch hacked'; then fail 'takes a name that is not one'; fi
pass 'a failing test fails, and so does one there is not'

: >"$work/log"
vm test || fail "test: $(cat "$work/out")"
[ "$(cat "$work/log")" = 'make lint test' ] || fail "all tests: $(cat "$work/log")"
pass 'without a name, all of them'

vm down || fail "down: $(cat "$work/out")"
[ ! -e "$work/up" ] && [ -f "$work/vm/disk.qcow2" ] || fail 'down does not keep the disk, or it still runs'
pass 'down keeps the disk'

echo mine >"$work/vm/mine"
vm delete || fail "delete: $(cat "$work/out")"
[ "$(ls "$work/vm")" = mine ] || fail "delete left or took: $(ls "$work/vm")"
pass 'delete takes only its own files'

for wrong in '' nonsense 'up now' 'delete everything'; do
	code=0
	# shellcheck disable=SC2086 # words
	vm $wrong || code=$?
	[ "$code" = 2 ] || fail "'$wrong' ends with $code"
done
[ -f "$work/vm/mine" ] || fail 'a wrong command deleted something'
pass 'anything else shows how it is used'

# The guide names only tests there are.
for name in $(sed -n '/^| You changed/,/^$/p' docs/SETUP.md | cut -d '|' -f 3 | grep -o '`[a-z_]*`' | tr -d '`'); do
	[ -f "tests/shell/${name}_test.sh" ] || fail "docs/SETUP.md names the test $name"
done
pass 'the guide names tests there are'
