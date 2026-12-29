#!/bin/sh
# about_test.sh
#
# vesper-about: its lines on made-up computers, with what can't be found out left out, and nothing
# in them that says whose computer it is.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
about=$PWD/src/vesper-settings/usr/bin/vesper-about
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

root=$work/root
mkdir -p "$root/etc" "$root/proc" "$work/bin"
# Made up, so that the real computer's never count.
cat >"$work/bin/uname" <<'SH'
#!/bin/sh
case $1 in
-sr) echo 'Linux 6.12.94+deb13-amd64' ;;
-m) echo aarch64 ;;
*) echo 'secret-host' ;;
esac
SH
cat >"$work/bin/lspci" <<'SH'
#!/bin/sh
[ ! -e "$WORK/no-lspci" ] || exit 127
cat "$WORK/lspci"
SH
cat >"$work/bin/lscpu" <<'SH'
#!/bin/sh
cat "$WORK/lscpu"
SH
chmod +x "$work/bin/"*

# says NAME: the command's lines are those on stdin, no more and no fewer.
says() {
	cat >"$work/want"
	WORK=$work VESPER_ROOT=$root LANG=de_DE.UTF-8 PATH="$work/bin:$PATH" sh "$about" >"$work/got" 2>"$work/errors" || {
		echo "FAIL: $1: exit $?" >&2
		exit 1
	}
	diff -u "$work/want" "$work/got" || { echo "FAIL: $1" >&2; exit 1; }
	[ ! -s "$work/errors" ] || { echo "FAIL: $1: $(cat "$work/errors")" >&2; exit 1; }
}

cat >"$root/etc/os-release" <<'END'
PRETTY_NAME="Vesper 0.1 (Debian 13 base)"
NAME="Debian GNU/Linux"
NAME="Vesper"
VERSION_ID="0.1"
ID=vesper
BUILD_ID="20261228.abc1234"
END
echo 13.8 >"$root/etc/debian_version"
echo secret-host >"$root/etc/hostname"
for n in 0 1 2 3; do
	printf 'processor\t: %s\nmodel name\t: 12th Gen  Intel(R) Core(TM) i7-1260P\nserial\t\t: 0123secret\n\n' "$n"
done >"$root/proc/cpuinfo"
printf 'MemTotal:       16172856 kB\nMemFree:  1 kB\n' >"$root/proc/meminfo"
cat >"$work/lspci" <<'END'
00:00.0 Host bridge: Intel Corporation 12th Gen Core Processor Host Bridge/DRAM Registers (rev 02)
00:02.0 VGA compatible controller: Intel Corporation Alder Lake-P GT2 [Iris Xe Graphics] (rev 0c)
01:00.0 3D controller: NVIDIA Corporation TU117M [GeForce MX450] (rev a1)
END
: >"$work/lscpu"
says 'a laptop with two graphics chips' <<'END'
Version: Vesper 0.1
Build: 20261228.abc1234
Based on: Debian 13.8
Kernel: Linux 6.12.94+deb13-amd64
Processor: 12th Gen Intel(R) Core(TM) i7-1260P, 4 threads
Graphics: Intel Corporation Alder Lake-P GT2 [Iris Xe Graphics]; NVIDIA Corporation TU117M [GeForce MX450]
Memory: 15.4 GiB usable
END

# ARM: no name in cpuinfo. lscpu may know one.
printf 'processor\t: 0\nCPU part\t: 0xd08\n' >"$root/proc/cpuinfo"
touch "$work/no-lspci"
sed -i.bak '/BUILD_ID/d' "$root/etc/os-release"
printf 'Model name:                              %s\n' Cortex-A55 Cortex-A76 >"$work/lscpu"
says 'an ARM board, and no build' <<'END'
Version: Vesper 0.1
Based on: Debian 13.8
Kernel: Linux 6.12.94+deb13-amd64
Processor: Cortex-A55, Cortex-A76, 1 thread
Memory: 15.4 GiB usable
END
echo 'Model name:                              -' >"$work/lscpu"
rm "$root/etc/debian_version" "$root/proc/meminfo"
says 'nobody knows the processor' <<'END'
Version: Vesper 0.1
Kernel: Linux 6.12.94+deb13-amd64
Processor: aarch64, 1 thread
END

# One line each, whatever is in the files.
printf 'NAME="Ves\033[31mper"\nVERSION_ID="0.1"\n' >"$root/etc/os-release"
printf '13.8\nInjected: line\n' >"$root/etc/debian_version"
rm "$root/proc/cpuinfo"
says 'odd files' <<'END'
Version: Ves[31mper 0.1
Based on: Debian 13.8 Injected: line
Kernel: Linux 6.12.94+deb13-amd64
Processor: aarch64
END
code=0
sh "$about" --help >"$work/got" 2>&1 || code=$?
[ "$code" = 2 ] && grep -q '^usage: vesper-about' "$work/got" || { echo 'FAIL: an argument is taken' >&2; exit 1; }
echo 'about: ok'
