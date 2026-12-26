#!/bin/sh
# boot_profile_test.sh
#
# The boot timing report: vesper-boot-profile.service runs only when asked, and
# /usr/lib/vesper/boot-profile writes its report, run here against a fake root and fake
# system tools.
#
# Author: Kayyleb
# Created: 2026-12-19
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
repo=$PWD
script=$repo/config/includes.chroot/usr/lib/vesper/boot-profile
unit=$repo/config/includes.chroot/usr/lib/systemd/system/vesper-boot-profile.service
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export TMPDIR="$work"

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# The unit: skipped unless one of the three ways of asking is present (each a triggering
# condition, so any one is enough), not oneshot (the boot must not wait for the report),
# and enabled for multi-user.target by the hook.
for condition in \
    'ConditionPathExists=|/sys/firmware/qemu_fw_cfg/by_name/opt/org.vesper.boot-profile/raw' \
    'ConditionCredential=|vesper.boot-profile' \
    'ConditionKernelCommandLine=|vesper.boot-profile'; do
    grep -Fxq "$condition" "$unit" || fail "unit lacks $condition"
done
[ "$(grep -c '^Condition' "$unit")" -eq 3 ] || fail 'unit has conditions beyond the three ways of asking'
grep -Fxq 'Type=simple' "$unit" || fail 'unit is not Type=simple'
grep -Fxq 'ExecStart=/usr/lib/vesper/boot-profile' "$unit" || fail 'unit does not run /usr/lib/vesper/boot-profile'
grep -Fxq 'WantedBy=multi-user.target' "$unit" || fail 'unit is not wanted by multi-user.target'
[ -x "$script" ] || fail "$script is not executable"
grep -Fxq 'After=multi-user.target' "$unit" || fail 'unit does not wait for multi-user.target'
grep -Fxq 'systemctl enable vesper-boot-profile.service' "$repo/config/hooks/live/0460-boot-profile.hook.chroot" ||
    fail 'no hook enables the unit'
# The boot test asks the way the unit listens.
grep -Fq -- '-fw_cfg name=opt/org.vesper.boot-profile,string=1' "$repo/tests/boot/boot-smoke.sh" ||
    fail 'boot-smoke.sh does not pass the fw_cfg entry the unit checks'
grep -Fq -- '-smbios type=11,value=io.systemd.credential:vesper.boot-profile=1' "$repo/tests/boot/boot-smoke.sh" ||
    fail 'boot-smoke.sh does not pass the credential the unit checks'
echo 'PASS: the unit runs only when asked, does not hold up the boot, and matches the boot test'

# Fake tools. sleep advances the fake uptime; pgrep reports the processes in $state, and
# ksplashqml for its first $splash_polls checks only.
bin=$work/bin
mkdir "$bin"
cat >"$bin/sleep" <<'SH'
#!/bin/sh
read -r now _ <"$VESPER_ROOT/proc/uptime"
awk -v n="$now" -v d="$1" 'BEGIN { printf "%.2f 0.00\n", n + d }' >"$VESPER_ROOT/proc/uptime"
SH
cat >"$bin/pgrep" <<'SH'
#!/bin/sh
[ "$*" != '-x kdeconnectd' ] || exit "$(cat "$FAKE_STATE/kdeconnectd" 2>/dev/null || echo 1)"
if [ "$*" = '-u 1000 -af /welcome/Main[.]qml' ]; then
    [ ! -e "$FAKE_STATE/welcome" ] || echo '1234 qml6 /usr/share/vesper/welcome/Main.qml -- --live --installer --report-shown'
    exit 0
fi
[ "$1 $2 $3" = "-u 1000 -x" ] || { echo "pgrep $*" >>"$FAKE_STATE/unexpected"; exit 2; }
if [ "$4" = ksplashqml ]; then
    read -r left <"$FAKE_STATE/splash"
    [ "$left" -gt 0 ] || exit 1
    echo $((left - 1)) >"$FAKE_STATE/splash"
    exit 0
fi
[ -e "$FAKE_STATE/$4" ]
SH
cat >"$bin/getent" <<'SH'
#!/bin/sh
[ "$*" = 'passwd 1000' ] && echo 'user:x:1000:1001:Vesper Live user:/home/user:/bin/sh'
SH
# setpriv: log the identity it was given, then run the command after its options.
cat >"$bin/setpriv" <<'SH'
#!/bin/sh
echo "$1 $2 $3" >>"$FAKE_STATE/setpriv"
shift 3
exec "$@"
SH
cat >"$bin/systemd-analyze" <<'SH'
#!/bin/sh
case $* in
    plot) echo '<svg>plot</svg>' ;;
    '--user'*) echo "user-analyze $* XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR HOME=$HOME" ;;
    *) echo "analyze $*" ;;
esac
SH
cat >"$bin/systemctl" <<'SH'
#!/bin/sh
case $* in
    'is-system-running --wait') echo running ;;
    'is-active apparmor.service') echo inactive ;;
    'show --all -p Id -p InactiveExitTimestampMonotonic -p ActiveEnterTimestampMonotonic *')
        printf 'Id=sddm.service\nInactiveExitTimestampMonotonic=9000000\nActiveEnterTimestampMonotonic=9250000\n\n'
        printf 'Id=dead.service\nInactiveExitTimestampMonotonic=0\nActiveEnterTimestampMonotonic=0\n\n'
        printf 'Id=early.service\nInactiveExitTimestampMonotonic=1500000\nActiveEnterTimestampMonotonic=2000000\n' ;;
    '--user show --all -p Id -p InactiveExitTimestampMonotonic -p ActiveEnterTimestampMonotonic *')
        printf 'Id=plasma-plasmashell.service\nInactiveExitTimestampMonotonic=14000000\nActiveEnterTimestampMonotonic=15500000\n' ;;
    *) echo "systemctl $*" >>"$FAKE_STATE/unexpected"; exit 1 ;;
esac
SH
cat >"$bin/timeout" <<'SH'
#!/bin/sh
shift
exec "$@"
SH
cat >"$bin/ps" <<'SH'
#!/bin/sh
echo "ps $*"
SH
cat >"$bin/free" <<'SH'
#!/bin/sh
echo 'Mem: 3900'
SH
cat >"$bin/lsinitramfs" <<'SH'
#!/bin/sh
if [ "$1" != -l ]; then
    printf '%s\n' usr/lib/modules/6.12/kernel/drivers/nvme/host/nvme.ko.xz \
        usr/lib/modules/6.12/kernel/drivers/usb/host/xhci-pci.ko usr/bin/ahci
    exit 0
fi
cat <<'LIST'
drwxr-xr-x   1 root root        0 Jan  1  2026 usr/lib/firmware
-rw-r--r--   1 root root  2097152 Jan  1  2026 usr/lib/firmware/amdgpu/a.bin
-rw-r--r--   1 root root  1048576 Jan  1  2026 usr/lib/firmware/amdgpu/b.bin
-rw-r--r--   1 root root  4194304 Jan  1  2026 usr/lib/firmware/nvidia/x/gsp.bin
-rw-r--r--   1 root root  1048576 Jan  1  2026 usr/lib/modules/6.12/kernel/drivers/gpu/drm/amd.ko
-rw-r--r--   1 root root   524288 Jan  1  2026 usr/bin/busybox
-rw-r--r--   1 root root   524288 Jan  1  2026 init
LIST
SH
cat >"$bin/ufw" <<'SH'
#!/bin/sh
[ "$*" = 'status verbose' ] || { echo "ufw $*" >>"$FAKE_STATE/unexpected"; exit 1; }
printf 'Status: active\nDefault: deny (incoming), allow (outgoing), disabled (routed)\n'
SH
cat >"$bin/aa-enabled" <<'SH'
#!/bin/sh
echo Yes
SH
for ipt in iptables ip6tables; do
    # The rules ufw loads, as iptables -S INPUT prints them.
    chain=ufw-before-input
    [ "$ipt" = iptables ] || chain=ufw6-before-input
    printf '#!/bin/sh\n[ "$*" = "-S INPUT" ] || exit 2\necho "-P INPUT DROP"\necho "-A INPUT -j %s"\n' "$chain" >"$bin/$ipt"
done
# ss: call N prints $state/ss.N if it is there, and ends with the status in $state/ss.N.exit.
cat >"$bin/ss" <<'SH'
#!/bin/sh
[ "$*" = -Htulnp ] || { echo "ss $*" >>"$FAKE_STATE/unexpected"; exit 1; }
echo call >>"$FAKE_STATE/ss.calls"
n=$(grep -c . "$FAKE_STATE/ss.calls")
cat "$FAKE_STATE/ss.$n" 2>/dev/null
exit "$(cat "$FAKE_STATE/ss.$n.exit" 2>/dev/null || echo 0)"
SH
cat >"$bin/journalctl" <<'SH'
#!/bin/sh
echo "journal $*"
SH
chmod +x "$bin"/*

# make_root NAME: a fake root at uptime 12 with the live user's runtime directory.
make_root() {
    root=$work/$1
    state=$work/$1-state
    mkdir -p "$root/proc/pressure" "$root/run/user/1000" "$root/run/user/110" \
        "$root/run/live/medium/live" "$root/etc/xdg/autostart" "$root/dev" "$state"
    echo '12.00 0.00' >"$root/proc/uptime"
    echo 'boot=live quiet' >"$root/proc/cmdline"
    mkdir -p "$root/etc" "$root/usr/share/vesper"
    printf 'NAME="Vesper"\nBUILD_ID="0.1-20260101-g0123456789ab"\n' >"$root/etc/os-release"
    echo '{"version": "0.1", "build_id": "0.1-20260101-g0123456789ab", "commit": "0123456789abcdef0123456789abcdef01234567", "date": "20260101"}' \
        >"$root/usr/share/vesper/image.json"
    echo 'some avg10=1.00 avg60=0.50 avg300=0.10 total=1' >"$root/proc/pressure/cpu"
    printf '\050\265\057\375rest' >"$root/run/live/medium/live/initrd.img-6.12"
    : >"$root/etc/xdg/autostart/baloo_file.desktop"
    mkdir -p "$root/etc/initramfs-tools/conf.d"
    printf 'MODULES=most\nBUSYBOX=auto\nCOMPRESS=zstd\n' >"$root/etc/initramfs-tools/initramfs.conf"
    printf 'COMPRESSLEVEL=19\n' >"$root/etc/initramfs-tools/conf.d/level"
    mkdir -p "$root/var/log/live" "$root/etc/default"
    echo 'live-config: debconf hostname' >"$root/var/log/live/config.log"
    echo 'LANG=C.UTF-8' >"$root/etc/default/locale"
    mkdir -p "$root/sys/kernel/security/apparmor"
    printf 'one (enforce)\ntwo (complain)\n' >"$root/sys/kernel/security/apparmor/profiles"
    mkdir -p "$root/home/user/.config"
    printf '[General]\nShown=1\nTried=1\n' >"$root/home/user/.config/vesper-welcomerc"
    touch "$state/kwin_wayland" "$state/plasmashell" "$state/welcome"
    echo 3 >"$state/splash"
}

run_profile() {
    PATH="$bin:$PATH" VESPER_ROOT=$root FAKE_STATE=$state \
        VESPER_PROFILE_SETTLE=20 VESPER_PROFILE_GAP=100 sh "$script" 2>"$work/stderr" ||
        { cat "$work/stderr" >&2; fail "$1: boot-profile exited non-zero"; }
    [ ! -e "$state/unexpected" ] || { cat "$state/unexpected" >&2; fail "$1: unexpected tool calls"; }
}

# blob FILE NAME: the decoded contents of blob NAME in a report.
blob() {
    awk -v start="== $2.gz.b64" '$0 == start { on = 1; next } $0 == "== end" { on = 0 } on' "$1" |
        base64 -d 2>/dev/null | gzip -dc
}

# Asked through fw_cfg: the report goes to the file and to the third UART, identically.
make_root fwcfg
mkdir -p "$root/sys/firmware/qemu_fw_cfg/by_name/opt/org.vesper.boot-profile"
echo 1 >"$root/sys/firmware/qemu_fw_cfg/by_name/opt/org.vesper.boot-profile/raw"
: >"$root/dev/ttyS2"
run_profile fw_cfg
report=$root/run/vesper-boot-profile.txt
[ -s "$report" ] || fail 'fw_cfg: no report in /run/vesper-boot-profile.txt'
# It holds the journal, which other accounts can't read.
case $(ls -l "$report") in
    -rw-------*) ;;
    *) fail "fw_cfg: others can read the report: $(ls -l "$report")" ;;
esac
cmp -s "$report" "$root/dev/ttyS2" || fail 'fw_cfg: the serial port did not get the same report'
# Sections in order, each once.
sections=$(grep '^== ' "$report" | grep -v '^== end$' | tr '\n' '|')
expected='== vesper-boot-profile part 1|== image|== cmdline|== marks|== welcome|== analyze|== blame|== critical-chain|== units|'
expected="$expected== user-analyze|== user-blame|== user-critical-chain|== user-units|== autostart|== live-config-log|== default-locale|== medium|"
expected="$expected== initrd-magic|== memory|== pressure|== firewall|== firewall-rules|== apparmor|== listening|== cpu-times|== plot.gz.b64|"
expected="$expected== vesper-boot-profile part 2|== listening-late|== kdeconnectd|== cpu-times|== user-blame|== initramfs-conf|== initrd-contents|== initrd-modules|== journal.gz.b64|== vesper-boot-profile done|"
[ "$sections" = "$expected" ] || fail "fw_cfg: sections were $sections"
# Milestones: ksplashqml shows up in three checks, so it is gone after two half-second polls.
sh tests/boot/check-build-id.sh "$report" 0123456789abcdef0123456789abcdef01234567 >/dev/null ||
    fail 'fw_cfg: the report does not say which commit the image is from'
marks=$(awk '/^== marks$/ { on = 1; next } /^== / { on = 0 } on' "$report")
expected_marks='12.00 profile started
12.00 user runtime dir (uid 1000)
12.00 kwin_wayland running
12.00 plasmashell running
13.00 splash closed
33.00 system running'
[ "$marks" = "$expected_marks" ] || fail "fw_cfg: marks were:
$marks"
[ "$(awk '/^== welcome$/ { on = 1; next } /^== / { on = 0 } on' "$report")" = 'welcome: qml6 /usr/share/vesper/welcome/Main.qml -- --live --installer --report-shown
welcome: shown' ] || fail 'fw_cfg: the state of Welcome is missing or wrong'
grep -Fxq 'boot=live quiet' "$report" || fail 'fw_cfg: no kernel command line'
grep -Fxq 'analyze critical-chain --no-pager' "$report" || fail 'fw_cfg: no critical chain'
grep -Fxq 'user-analyze --user blame --no-pager XDG_RUNTIME_DIR='"$root"'/run/user/1000 HOME=/home/user' "$report" ||
    fail "fw_cfg: the user's blame did not run in the user's environment"
grep -Fxq 'user-analyze --user critical-chain --no-pager graphical-session.target plasma-plasmashell.service XDG_RUNTIME_DIR='"$root"'/run/user/1000 HOME=/home/user' "$report" ||
    fail "fw_cfg: no user critical chain for graphical-session.target and plasmashell"
[ "$(sort -u "$state/setpriv")" = '--reuid=1000 --regid=1001 --clear-groups' ] ||
    fail "fw_cfg: user tools ran as $(sort -u "$state/setpriv")"
units=$(awk '/^== units$/ { on = 1; next } /^== / { on = 0 } on' "$report")
[ "$units" = '   1.500    2.000 early.service
   9.000    9.250 sddm.service' ] || fail "fw_cfg: unit times were:
$units"
grep -Fxq '  14.000   15.500 plasma-plasmashell.service' "$report" || fail 'fw_cfg: no user unit times'
grep -Fxq 'baloo_file.desktop' "$report" || fail 'fw_cfg: no autostart list'
grep -Fxq 'live-config: debconf hostname' "$report" || fail "fw_cfg: no live-config log"
grep -Fxq 'LANG=C.UTF-8' "$report" || fail 'fw_cfg: no default locale'
grep -Fxq 'initrd.img-6.12 28b52ffd' "$report" || fail 'fw_cfg: no initrd magic'
conf=$(awk '/^== initramfs-conf$/ { on = 1; next } /^== / { on = 0 } on' "$report")
[ "$conf" = 'MODULES=most
COMPRESS=zstd
COMPRESSLEVEL=19' ] || fail "fw_cfg: initramfs settings were:
$conf"
contents=$(awk '/^== initrd-contents$/ { on = 1; next } /^== / { on = 0 } on' "$report")
[ "$contents" = 'image initrd.img-6.12
     9.0 total (uncompressed)
     4.0 usr/lib/firmware/nvidia
     3.0 usr/lib/firmware/amdgpu
     1.0 usr/lib/modules/6.12/kernel/drivers/gpu
     0.5 usr/bin
     0.5 .' ] || fail "fw_cfg: initrd contents were:
$contents"
modules=$(awk '/^== initrd-modules$/ { on = 1; next } /^== / { on = 0 } on' "$report" | tr '\n' ' ')
[ "$modules" = 'image initrd.img-6.12 nvme yes ahci no xhci_pci yes usb_storage no e1000e no r8169 no usbhid no hid_generic no i2c_hid_acpi no surface_aggregator_registry no surface_hid no surface_kbd no applespi no virtio_input no nfp no liquidio no cxgb4 no bnx2x no qed no csiostor no ' ] ||
    fail "fw_cfg: initrd modules were: $modules"
grep -Fxq 'cpu some avg10=1.00 avg60=0.50 avg300=0.10 total=1' "$report" || fail 'fw_cfg: no pressure'
grep -Fxq 'Default: deny (incoming), allow (outgoing), disabled (routed)' "$report" || fail 'fw_cfg: no firewall status'
[ "$(awk '/^== apparmor$/ { on = 1; next } /^== / { on = 0 } on' "$report")" = 'lsm: Yes
apparmor.service: inactive
profiles: 2' ] || fail 'fw_cfg: AppArmor state missing or wrong'
[ "$(awk '/^== firewall-rules$/ { on = 1; next } /^== / { on = 0 } on' "$report")" = 'ipv4 -P INPUT DROP
ipv4 -A INPUT -j ufw-before-input
ipv6 -P INPUT DROP
ipv6 -A INPUT -j ufw6-before-input' ] || fail 'fw_cfg: the kernel rules are missing or wrong'
[ "$(grep -c . "$state/ss.calls")$(grep -Fxc 'ss: exit 0' "$report")" = 22 ] || fail 'fw_cfg: listening sockets not sampled twice'
grep -Fxq 'not running' "$report" || fail "fw_cfg: KDE Connect's state is missing"
[ "$(blob "$report" plot)" = '<svg>plot</svg>' ] || fail 'fw_cfg: plot blob does not decode'
[ "$(blob "$report" journal)" = 'journal -b -o short-monotonic --no-pager' ] ||
    fail 'fw_cfg: journal blob does not decode'
grep -Fxq 'uptime=133.000' "$report" || fail 'fw_cfg: part 2 did not come 100 s after part 1'
echo 'PASS: asked through fw_cfg, the report has every section, in order, in the file and on ttyS2'

# Asked through the SMBIOS credential: the serial port too.
make_root credential
mkdir -p "$root/run/credentials/@system"
echo 1 >"$root/run/credentials/@system/vesper.boot-profile"
: >"$root/dev/ttyS2"
run_profile credential
[ -s "$root/dev/ttyS2" ] || fail 'credential: nothing written to the serial port'
cmp -s "$root/run/vesper-boot-profile.txt" "$root/dev/ttyS2" || fail 'credential: serial and file differ'
echo 'PASS: asked through the SMBIOS credential, the report goes to ttyS2 too'

# Asked on the kernel command line (real hardware): the file only, no serial port.
make_root cmdline
run_profile cmdline
[ -s "$root/run/vesper-boot-profile.txt" ] || fail 'cmdline: no report'
[ ! -e "$root/dev/ttyS2" ] || fail 'cmdline: wrote to a serial port nobody asked for'
echo 'PASS: without the VM channels, the report goes to the file only'

# Welcome never drew a frame (only the try is recorded): 30 s more, then the report says so.
make_root nowelcome
rm "$state/welcome"
printf '[General]\nTried=1\n' >"$root/home/user/.config/vesper-welcomerc"
run_profile nowelcome
report=$root/run/vesper-boot-profile.txt
grep -Fxq 'welcome: not shown' "$report" || fail 'nowelcome: the report does not say so'
if grep -Fxq 'welcome: shown' "$report"; then fail 'nowelcome: says it was shown'; fi
grep -Fxq '63.00 system running' "$report" || fail "nowelcome: did not wait 30 s: $(grep 'system running' "$report")"
# An installed system doesn't open it, so there is nothing to wait for.
make_root installed
rm "$state/welcome" "$root/home/user/.config/vesper-welcomerc"
echo 'root=/dev/sda2 quiet vesper.boot-profile' >"$root/proc/cmdline"
run_profile installed
grep -Fxq '33.00 system running' "$root/run/vesper-boot-profile.txt" || fail 'installed: waited for Welcome'
echo 'PASS: the report says whether Welcome was shown, and waits for it only in the live session'

# Plasma never starts: give up at 300 s after boot and still report what is known.
make_root noplasma
rm "$state/kwin_wayland" "$state/plasmashell"
echo '290.00 0.00' >"$root/proc/uptime"
run_profile noplasma
report=$root/run/vesper-boot-profile.txt
grep -Fq 'user runtime dir (uid 1000)' "$report" || fail 'noplasma: no user mark'
if grep -Eq 'kwin_wayland running|plasmashell running|splash' "$report"; then
    fail 'noplasma: reported Plasma milestones that never happened'
fi
grep -Fxq '== vesper-boot-profile done' "$report" || fail 'noplasma: report incomplete'
# From 290 s: the wait ends at 300 s, then the 20 s before part 1.
grep -Fxq '320.00 system running' "$report" || fail "noplasma: did not stop waiting at 300 s: $(grep 'system running' "$report")"
echo 'PASS: when Plasma never starts, the report stops waiting at 300 s and is still written'

# No user session at all: the system part only.
make_root nouser
rm -r "$root/run/user/1000"
echo '290.00 0.00' >"$root/proc/uptime"
run_profile nouser
report=$root/run/vesper-boot-profile.txt
if grep -q '^== user-' "$report"; then fail 'nouser: user sections without a user'; fi
[ ! -e "$state/setpriv" ] || fail 'nouser: ran tools as a user'
grep -Fxq '== blame' "$report" || fail 'nouser: no system blame'
echo 'PASS: without a user session (uid 110 is a system user), only the system part is reported'

# This report is what tests/boot/check-privacy.sh reads in CI: a quiet computer passes, and
# one whose sockets or processes couldn't be looked at doesn't, whichever sample it was.
check_case() { # NAME WANT(0 or 1): on the root and state prepared before
    run_profile "$1"
    got=0
    sh tests/boot/check-privacy.sh "$root/run/vesper-boot-profile.txt" >"$work/out" 2>&1 || got=1
    [ "$got" = "$2" ] || { cat "$work/out" >&2; fail "check-privacy on $1: $got, expected $2"; }
}
make_root quiet
check_case quiet 0
for n in 1 2; do
    make_root "ss-status-$n"
    echo 1 >"$state/ss.$n.exit"
    check_case "ss-status-$n" 1
    make_root "ss-error-$n" # what the real ss does without netlink: says so, and exits with 0
    echo 'Cannot open netlink socket: Address family not supported by protocol' >"$state/ss.$n"
    check_case "ss-error-$n" 1
    make_root "ss-open-$n"
    echo 'tcp LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=7,fd=3))' >"$state/ss.$n"
    check_case "ss-open-$n" 1
done
for status in 0 2 3; do
    make_root "pgrep-$status"
    echo "$status" >"$state/kdeconnectd"
    check_case "pgrep-$status" 1
done
echo 'PASS: check-privacy passes a quiet report from here, and fails one that could not be measured'
