#!/bin/sh
# privacy_hook_test.sh
#
# The 0100-privacy hook: sets the firewall and AppArmor defaults, removes
# popularity-contest, and fails the build when any of them didn't take.
#
# Author: Kayyleb
# Created: 2026-12-19
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export LC_ALL=C

hook=$PWD/config/hooks/live/0100-privacy.hook.chroot

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# Fakes on PATH. systemctl records its calls and answers is-enabled from $work/state-UNIT;
# FAKE_ENABLE_FAILS=UNIT makes enabling that unit fail, and as the real one it refuses a
# masked unit. dpkg-query lists dpkg and, with $work/popcon-status, popularity-contest;
# FAKE_DPKG=STATUS makes it print nothing and end with that status: the real one ends with 0
# when the list is missing.
mkdir "$work/bin"
cat >"$work/bin/systemctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$FAKE_WORK/systemctl.log"
case $1 in --root=*) [ "$1" = "--root=$VESPER_ROOT" ] || exit 9; shift ;; *) exit 9 ;; esac
unit=${2%.service}
case $1 in
    enable)
        [ "${FAKE_ENABLE_FAILS:-}" != "$unit" ] || exit 1
        ! grep -qx masked "$FAKE_WORK/state-$unit" 2>/dev/null || exit 1
        [ -f "$FAKE_WORK/state-$unit" ] || echo enabled >"$FAKE_WORK/state-$unit" ;;
    is-enabled)
        cat "$FAKE_WORK/state-$unit" 2>/dev/null || exit 1
        [ "$(cat "$FAKE_WORK/state-$unit")" = enabled ] ;;
    *) exit 9 ;;
esac
EOF
cat >"$work/bin/dpkg-query" <<'EOF'
#!/bin/sh
[ "$*" = "--root=$VESPER_ROOT -W -f=\${db:Status-Status} \${Package}\\n" ] || {
    echo "dpkg-query $*" >>"$FAKE_WORK/unexpected"; exit 9; }
[ -z "${FAKE_DPKG:-}" ] || exit "$FAKE_DPKG"
echo 'installed dpkg'
[ ! -f "$FAKE_WORK/popcon-status" ] || echo "$(cat "$FAKE_WORK/popcon-status") popularity-contest"
echo 'installed zlib1g'
EOF
cat >"$work/bin/apt-get" <<'EOF'
#!/bin/sh
[ "$*" = "purge -y popularity-contest" ] || exit 9
[ -z "${FAKE_APT_FAILS:-}" ] || exit 100
[ "${FAKE_PURGE_KEEPS:-}" = 1 ] || rm -f "$FAKE_WORK/popcon-status"
EOF
chmod +x "$work/bin/systemctl" "$work/bin/dpkg-query" "$work/bin/apt-get"

# A fresh image root. ufw ships DEFAULT_INPUT_POLICY="DROP"; ACCEPT here shows the hook
# sets it. popularity-contest is there, to see it go.
fresh() {
    rm -rf "${work:?}/root" "${work:?}"/state-* "${work:?}/systemctl.log"
    mkdir -p "$work/root/etc/ufw" "$work/root/etc/default"
    printf '# /etc/ufw/ufw.conf\nENABLED=no\nLOGLEVEL=low\n' >"$work/root/etc/ufw/ufw.conf"
    printf 'IPV6=yes\nDEFAULT_INPUT_POLICY="ACCEPT"\nDEFAULT_OUTPUT_POLICY="ACCEPT"\n' >"$work/root/etc/default/ufw"
    echo installed >"$work/popcon-status"
}

# run: the hook's exit status, its stderr in $work/err.
run() {
    status=0
    env PATH="$work/bin:$PATH" VESPER_ROOT="$work/root" FAKE_WORK="$work" sh "$hook" \
        >/dev/null 2>"$work/err" || status=$?
    [ ! -e "$work/unexpected" ] || fail "unexpected call: $(cat "$work/unexpected")"
}

# expect_failure NAME MESSAGE: the hook must fail and say MESSAGE.
expect_failure() {
    run
    [ "$status" -ne 0 ] || fail "$1: the hook passed"
    grep -Fq "$2" "$work/err" || fail "$1: expected '$2', got: $(cat "$work/err")"
    echo "PASS: $1"
}

fresh
run
[ "$status" -eq 0 ] || fail "hook failed on a good root: $(cat "$work/err")"
grep -qx 'ENABLED=yes' "$work/root/etc/ufw/ufw.conf" || fail 'ufw not enabled'
grep -qx 'LOGLEVEL=low' "$work/root/etc/ufw/ufw.conf" || fail 'other ufw.conf lines changed'
grep -qx 'DEFAULT_INPUT_POLICY="DROP"' "$work/root/etc/default/ufw" || fail 'incoming not dropped'
grep -qx 'DEFAULT_OUTPUT_POLICY="ACCEPT"' "$work/root/etc/default/ufw" || fail 'outgoing policy changed'
for unit in ufw apparmor; do
    grep -qxF -e "--root=$work/root enable $unit.service" "$work/systemctl.log" || fail "$unit not enabled"
    grep -qxF -e "--root=$work/root is-enabled $unit.service" "$work/systemctl.log" || fail "$unit not checked"
done
[ ! -e "$work/root/etc/ufw/ufw.conf.vesper-new" ] || fail 'left a temporary file behind'
echo 'PASS: sets the defaults and checks them'

cp "$work/root/etc/ufw/ufw.conf" "$work/ufw.conf.once"
run
[ "$status" -eq 0 ] || fail "second run failed: $(cat "$work/err")"
cmp -s "$work/root/etc/ufw/ufw.conf" "$work/ufw.conf.once" || fail 'second run changed ufw.conf'
echo 'PASS: running it twice changes nothing'

# The usual build: the package was never there, so apt-get may fail and dpkg-query does.
fresh
rm "$work/popcon-status"
export FAKE_APT_FAILS=1
run
[ "$status" -eq 0 ] || fail "failed without popularity-contest: $(cat "$work/err")"
unset FAKE_APT_FAILS
echo 'PASS: popularity-contest was never installed'

fresh
rm "$work/root/etc/ufw/ufw.conf"
expect_failure 'ufw not installed' 'missing /etc/ufw/ufw.conf'

fresh
grep -v '^DEFAULT_INPUT_POLICY=' "$work/root/etc/default/ufw" >"$work/u" && cat "$work/u" >"$work/root/etc/default/ufw"
expect_failure 'no input policy line' 'no DEFAULT_INPUT_POLICY= line in /etc/default/ufw'

fresh
export FAKE_ENABLE_FAILS=apparmor
expect_failure 'enabling AppArmor fails' 'cannot enable apparmor.service'
unset FAKE_ENABLE_FAILS

fresh
echo masked >"$work/state-ufw"
expect_failure 'ufw masked' 'cannot enable ufw.service'

# enable succeeds but the unit won't start at boot (no [Install] section).
fresh
echo static >"$work/state-ufw"
expect_failure 'ufw static' 'ufw.service is static, not enabled'

fresh
export FAKE_PURGE_KEEPS=1
expect_failure 'popularity-contest stays' 'popularity-contest is still installed'
echo half-configured >"$work/popcon-status"
expect_failure 'popularity-contest half removed' 'popularity-contest is still installed'
echo config-files >"$work/popcon-status"
run
[ "$status" -eq 0 ] || fail "only its settings are left: $(cat "$work/err")"
unset FAKE_PURGE_KEEPS

for FAKE_DPKG in 0 2; do
    export FAKE_DPKG
    fresh
    expect_failure "the package list cannot be read ($FAKE_DPKG)" 'cannot read the list of installed packages'
done
unset FAKE_DPKG
