#!/bin/sh
# wallet_test.sh
#
# wallet-open (vesper-defaults): it makes a KDE wallet with an empty password only after an
# automatic login and when there is no wallet yet. KDE's service is a stand-in here; the
# package's test (tests/packages/vesper-defaults.sh) uses the real one.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
fail() { echo "FAIL: $*" >&2; exit 1; }
helper=$PWD/src/vesper-defaults/usr/lib/vesper/wallet-open

mkdir "$work/bin"
# The service: notes what it is asked, and makes the wallet unless $BROKEN is set.
cat >"$work/bin/busctl" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$WORK/asked"
# The real one can't open an empty file.
[ ! -e "$FOLDER/kdewallet.kwl" ] || exit 0
case ${BROKEN:-} in
'') echo wallet >"$FOLDER/kdewallet.kwl" ;;
empty) : >"$FOLDER/kdewallet.kwl" ;; # a full disk
silent) ;;
fails) exit 1 ;;
esac
SH
cat >"$work/bin/kreadconfig6" <<'SH'
#!/bin/sh
[ "$*" = '--file kwalletrc --group Wallet --key Enabled --default true' ] || exit 1
echo "${ENABLED:-true}"
SH
cat >"$work/bin/loginctl" <<'SH'
#!/bin/sh
[ "$*" = 'show-session 7 -p Service --value' ] || exit 1
echo "${SERVICE-sddm-autologin}"
SH
# The Mac's openssl has no "kdf"; the numbers are the same.
cat >"$work/bin/openssl" <<'PY'
#!/usr/bin/env python3
import hashlib, os, sys
given = sys.argv[1:]
options = dict(value.split(":", 1) for name, value in zip(given, given[1:]) if name == "-kdfopt")
assert given[:3] == ["kdf", "-keylen", "56"] and given[-2:] == ["-binary", "PBKDF2"] and options["digest"] == "SHA512", given
if os.environ.get("BROKEN") == "openssl":
    sys.exit(1)
sys.stdout.buffer.write(hashlib.pbkdf2_hmac("sha512", options["pass"].encode(), bytes.fromhex(options["hexsalt"]), int(options["iter"]), 56))
PY
chmod +x "$work/bin/"*

# run [VARIABLE=VALUE...]: as a new person whose home folder has a space in its name.
home="$work/a home"
folder=$home/.local/share/kwalletd
run() {
	: >"$work/asked"
	env -u XDG_DATA_HOME PATH="$work/bin:$PATH" HOME="$home" WORK="$work" FOLDER="$folder" XDG_SESSION_ID=7 \
		"$@" sh "$helper" >"$work/said" 2>&1
}
new() { rm -rf "$home"; mkdir "$home"; }
nothing() { [ ! -s "$work/asked" ] || fail "$1: it asked for a wallet"; }
# The numbers it sent are the key of an empty password with the salt in the file.
right_key() {
	[ "$(wc -l <"$work/asked")" -eq 1 ] || fail "$1: not asked once"
	python3 -I - "$folder/kdewallet.salt" "$work/asked" <<'PY' || fail "$1: the key is not that of an empty password"
import hashlib, sys
salt = open(sys.argv[1], "rb").read()
asked = open(sys.argv[2]).read().split()
at = asked.index("pamOpen")
assert asked[:at] == ["--user", "--timeout=100", "call", "org.kde.kwalletd6", "/modules/kwalletd6", "org.kde.KWallet"], asked
assert asked[at + 1:at + 4] == ["sayi", "kdewallet", "56"] and asked[-1] == "0", asked
key = [int(n) for n in asked[at + 4:-1]]
assert len(salt) == 56 and key == list(hashlib.pbkdf2_hmac("sha512", b"", salt, 50000, 56)), key
PY
}
made() {
	[ "$(cat "$folder/kdewallet.kwl")" = wallet ] || fail "$1: no wallet"
	[ "$(ls "$folder" | tr '\n' ' ')" = 'kdewallet.kwl kdewallet.salt ' ] || fail "$1: it left $(ls "$folder")"
	right_key "$1"
}

new
run || fail "an automatic login: $(cat "$work/said")"
made 'an automatic login'
# tests/boot/install-guest.sh looks for these words in the journal.
grep -qx 'wallet-open: made a wallet without a password' "$work/said" || fail 'it does not say what it did'
grep -q "'^wallet-open: made a wallet'" tests/boot/install-guest.sh || fail 'the install test looks for other words'
case $(ls -ld "$folder") in drwx------*) ;; *) fail "others can look into the folder: $(ls -ld "$folder")" ;; esac
case $(ls -l "$folder/kdewallet.salt") in -rw-------*) ;; *) fail 'others can read the salt' ;; esac
cp "$folder/kdewallet.salt" "$work/first"
run || fail 'the second login'
nothing 'the second login'
new
run || fail 'another person'
! cmp -s "$folder/kdewallet.salt" "$work/first" || fail 'two people have the same salt'
echo 'PASS: an automatic login gets a wallet with an empty password and a salt of its own, once'

# A password was typed, or it can't tell.
for service in sddm sddm-greeter ''; do
	new
	run "SERVICE=$service" || fail "login service '$service'"
	nothing "login service '$service'"
	[ ! -e "$folder" ] || fail "login service '$service': it left files"
done
new
run XDG_SESSION_ID= || fail 'without a session'
nothing 'without a session'
echo 'PASS: after any other login it does nothing'

new
run ENABLED=false || fail 'wallets switched off'
nothing 'wallets switched off'
[ ! -e "$folder" ] || fail 'wallets switched off: it left files'
new
mkdir -p "$folder"
echo mine >"$folder/other.kwl"
run || fail 'another wallet'
nothing 'another wallet'
[ "$(ls "$folder") $(cat "$folder/other.kwl")" = 'other.kwl mine' ] || fail 'it changed another wallet'
echo 'PASS: nothing with wallets switched off or another wallet'

# It failed or was cut off: it says so, and the next login has another try.
for broken in silent fails empty openssl; do
	new
	! run "BROKEN=$broken" || fail "$broken: it says all is well"
	grep -q '^wallet-open: ' "$work/said" || fail "$broken: it says nothing"
	[ "$broken" != openssl ] || nothing 'without a key'
	run || fail "after $broken: $(cat "$work/said")"
	made "after $broken"
done
for size in 0 20 56; do
	new
	mkdir -p "$folder"
	dd if=/dev/zero of="$folder/kdewallet.salt" bs=1 count="$size" 2>/dev/null
	cp "$folder/kdewallet.salt" "$work/first"
	run || fail "a salt of $size bytes: $(cat "$work/said")"
	made "a salt of $size bytes"
	if [ "$size" -eq 56 ]; then cmp "$folder/kdewallet.salt" "$work/first" || fail 'it changed a good salt'; fi
done
echo 'PASS: a try that failed or was cut off does not stop the next one'
