#!/bin/sh
# wallet_test.sh
#
# wallet-open (vesper-defaults): it makes a KDE wallet with an empty password only when nobody
# typed one and there is no wallet yet. KDE's service is a stand-in here; the package's test
# (tests/packages/vesper-defaults.sh) uses the real one.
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
[ -n "${BROKEN:-}" ] || echo wallet >"$FOLDER/kdewallet.kwl"
[ "${BROKEN:-}" != fails ]
SH
cat >"$work/bin/kreadconfig6" <<'SH'
#!/bin/sh
[ "$*" = '--file kwalletrc --group Wallet --key Enabled --default true' ] || exit 1
echo "${ENABLED:-true}"
SH
chmod +x "$work/bin/busctl" "$work/bin/kreadconfig6"

# run [VARIABLE=VALUE...]: as a new person whose home folder has a space in its name.
home="$work/a home"
folder=$home/.local/share/kwalletd
run() {
	: >"$work/asked"
	env -u PAM_KWALLET5_LOGIN -u XDG_DATA_HOME PATH="$work/bin:$PATH" HOME="$home" WORK="$work" FOLDER="$folder" \
		VESPER_WALLET_TRIES=1 "$@" sh "$helper" 2>"$work/said"
}
new() { rm -rf "$home"; mkdir "$home"; }
nothing() { [ ! -s "$work/asked" ] || fail "$1: it asked for a wallet"; }

new
run || fail "a login without a password: $(cat "$work/said")"
[ "$(cat "$folder/kdewallet.kwl")" = wallet ] || fail 'no wallet'
[ "$(wc -l <"$work/asked")" -eq 1 ] || fail 'asked more than once'
# The numbers are the key of an empty password with the salt that was written.
python3 -I - "$folder/kdewallet.salt" "$work/asked" <<'PY' || fail 'the key is not that of an empty password'
import hashlib, sys
salt = open(sys.argv[1], "rb").read()
asked = open(sys.argv[2]).read().split()
at = asked.index("pamOpen")
assert asked[:at] == ["--user", "--timeout=20", "call", "org.kde.kwalletd6", "/modules/kwalletd6", "org.kde.KWallet"], asked
assert asked[at + 1:at + 4] == ["sayi", "kdewallet", "56"] and asked[-1] == "0", asked
key = [int(n) for n in asked[at + 4:-1]]
assert len(salt) == 56 and key == list(hashlib.pbkdf2_hmac("sha512", b"", salt, 50000, 56)), key
PY
case $(ls -ld "$folder") in drwx------*) ;; *) fail "others can look into the folder: $(ls -ld "$folder")" ;; esac
case $(ls -l "$folder/kdewallet.salt") in -rw-------*) ;; *) fail 'others can read the salt' ;; esac
echo 'PASS: a login without a password gets a wallet with an empty one, in a private folder'

run || fail 'the second login'
nothing 'the second login'
echo 'PASS: a wallet that is there is left alone'

new
run PAM_KWALLET5_LOGIN=/run/user/1000/kwallet5.socket || fail 'a login with a password'
nothing 'a login with a password'
[ ! -e "$folder" ] || fail 'a login with a password: it left files'
echo 'PASS: after a login with a password it does nothing'

new
run ENABLED=false || fail 'wallets switched off'
nothing 'wallets switched off'
[ ! -e "$folder" ] || fail 'wallets switched off: it left files'
for file in other.kwl kdewallet.salt; do
	new
	mkdir -p "$folder"
	echo mine >"$folder/$file"
	run || fail "with $file"
	nothing "with $file"
	[ "$(ls "$folder") $(cat "$folder/$file")" = "$file mine" ] || fail "it changed $file"
done
echo "PASS: nothing with wallets switched off, another wallet, or somebody's salt"

for broken in silent fails; do
	new
	! run BROKEN=$broken || fail "a service that $broken: it says all is well"
	[ -z "$(ls "$folder")" ] || fail "a service that $broken: it left $(ls "$folder")"
	grep -q 'made no wallet' "$work/said" || fail "a service that $broken: it says nothing"
done
echo 'PASS: when no wallet is made, nothing is left behind'
