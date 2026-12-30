#!/bin/sh
# ai_tier_test.sh
#
# vesper-ai-tier on made-up computers: the examples of docs/plans/M4-ai.md, both sides of each
# limit, hardware it doesn't know, and that --files-only starts nothing.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
tool=$PWD/config/includes.chroot/usr/local/bin/vesper-ai-tier
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
pc=$work/pc
bin=$work/bin
mkdir "$bin"

fail() {
	echo "FAIL: $*" >&2
	[ ! -f "$work/out" ] || cat "$work/out" >&2
	exit 1
}

# computer MIB CORES THREADS [MAKER [FLAGS]]: a new one without graphics. MIB is what the kernel
# has left of the memory.
computer() {
	rm -rf "$pc"
	mkdir -p "$pc/proc" "$pc/sys/bus/pci/devices"
	printf 'MemTotal:       %d kB\nMemFree:        1000 kB\n' $(($1 * 1024)) >"$pc/proc/meminfo"
	i=0
	while [ $i -lt "$3" ]; do
		printf 'processor\t: %d\nvendor_id\t: %s\nphysical id\t: 0\ncore id\t\t: %d\nflags\t\t: %s\n\n' \
			$i "${4:-AuthenticAMD}" $((i % $2)) "${5:-fpu avx avx2 bmi1}"
		i=$((i + 1))
	done >"$pc/proc/cpuinfo"
	mkdir -p "$pc/sys/bus/pci/devices/0000:00:00.0"
	echo 0x060000 >"$pc/sys/bus/pci/devices/0000:00:00.0/class"
	echo 0x1002 >"$pc/sys/bus/pci/devices/0000:00:00.0/vendor"
}

# graphics SLOT VENDOR [VERSION MIB]
graphics() {
	device=$pc/sys/bus/pci/devices/0000:$1:00.0
	mkdir -p "$device"
	echo "${class:-0x030000}" >"$device/class"
	echo "$2" >"$device/vendor"
	[ $# -gt 2 ] || return 0
	mkdir -p "$device/ip_discovery/die/0/GC/0"
	echo "$3" | {
		IFS=. read -r major minor revision
		echo "$major" >"$device/ip_discovery/die/0/GC/0/major"
		echo "$minor" >"$device/ip_discovery/die/0/GC/0/minor"
		echo "$revision" >"$device/ip_discovery/die/0/GC/0/revision"
	}
	echo $(($4 * 1048576)) >"$device/mem_info_vram_total"
}

# gives NAME BASIC STANDARD PERFORMANCE PLUS RECOMMENDED [full]: y, n or u for each tier; "full"
# is without --files-only.
gives() {
	if [ "${7:-}" = full ]; then set -- "$@" ''; else set -- "$1" "$2" "$3" "$4" "$5" "$6" '' --files-only; fi
	VESPER_ROOT=$pc PATH=$bin:$PATH sh "$tool" ${8:+"$8"} >"$work/out" 2>"$work/err" || fail "$1: failed"
	[ ! -s "$work/err" ] || fail "$1: $(cat "$work/err")"
	got=$(sed -n 's/^[a-z]*: \(.\).*/\1/p' "$work/out" | head -5 | tr -d '\n')
	[ "$got" = "y$2$3$4$5" ] || fail "$1: $got, not y$2$3$4$5"
	[ "$(sed 's/:.*//' "$work/out" | tr '\n' ' ')" = 'off basic standard performance plus recommended ' ] || fail "$1: lines"
	[ "$(tail -1 "$work/out")" = "recommended: $6" ] || fail "$1: not $6"
}
says() {
	grep -qxF "$1" "$work/out" || fail "doesn't say: $1"
}

# nvidia-smi says how much memory the card has, and that it was started.
cat >"$bin/nvidia-smi" <<EOF
#!/bin/sh
echo started >>"$work/started"
[ "\$*" = '--query-gpu=memory.total --format=csv,noheader,nounits' ] || exit 2
cat "$work/nvidia"
EOF
chmod 755 "$bin/nvidia-smi"
# macOS has no timeout.
printf '#!/bin/sh\nshift\nexec "$@"\n' >"$bin/timeout"
chmod 755 "$bin/timeout"

# --- The plan's examples
computer 15000 8 16; graphics 01 0x1002 11.0.1 512; graphics 03 0x1002 11.0.2 8176
gives '16 GB, 780M and an 8 GB card' y y y n performance
says 'performance: yes, on the graphics card'
says 'plus: no, needs 32 GB of memory'
computer 31900 8 16
gives '32 GB, no graphics, 8 cores' y y n n standard
says 'standard: yes, on the processor'
computer 31900 6 12
gives '32 GB, no graphics, 6 cores' y n n n basic
computer 31000 16 32; graphics 01 0x1002 11.5.1 512
gives 'Strix Halo, 32 GB' y y n n standard
says 'standard: yes, on the graphics chip'
computer 63000 16 32; graphics 01 0x1002 11.5.1 512
gives 'Strix Halo, 64 GB' y y y y plus
computer 31500 16 32; graphics 01 0x1002 11.5.1 98304
gives 'Strix Halo, 128 GB, most of it set aside for the graphics' y y y y plus
computer 31900 8 16; graphics 03 0x1002 11.0.0 20464
gives '32 GB and a 20 GB card' y y y y plus
computer 31900 8 16 GenuineIntel 'fpu avx'; graphics 03 0x1002 11.0.0 24560
gives 'no AVX2' n n n n off
says 'plus: no, the processor lacks AVX2'
echo 'PASS: the examples of the plan'

# --- Both sides of each limit
computer 6600 4 4; gives '8 GB, some of it kept' y n n n basic
computer 6500 4 4; gives 'less than 8 GB' n n n n off
says 'basic: no, needs 8 GB of memory'
computer 15000 2 3; gives '3 threads' n n n n off
computer 15000 2 4; gives '4 threads' y n n n basic
computer 13200 8 16; gives '16 GB, some of it kept' y y n n standard
computer 13100 8 16; gives 'less than 16 GB' y n n n basic
says 'standard: no, needs 16 GB of memory'
computer 31900 14 20 GenuineIntel; gives '14 cores, Intel' y n n n basic
says "standard: no, Intel processors haven't been tried for it yet"
computer 31900 6 12 GenuineIntel; graphics 03 0x1002 11.0.2 8176; gives 'Intel with a card' y y y n performance
computer 15000 7 14; gives '7 cores' y n n n basic
computer 15000 8 8; gives '8 cores, one thread each' y y n n standard
computer 15000 4 8; graphics 01 0x1002 10.3.3 512; gives 'a 680M' y y n n standard
computer 15000 4 8; graphics 03 0x1002 10.3.4 8176; gives 'a card with 8 GB, few cores' y y y n performance
computer 15000 4 8; graphics 03 0x1002 10.3.5 7700; gives 'a card with less than 8 GB' y n n n basic
computer 12000 8 16; graphics 03 0x1002 10.3.4 16368; gives 'a big card, 12 GB of memory' y n n n basic
computer 26300 8 16; graphics 03 0x1002 11.0.0 19500; gives '20 GB card' y y y y plus
computer 26300 8 16; graphics 03 0x1002 11.0.0 18432; gives 'an 18 GB card' y y y n performance
computer 26200 8 16; graphics 03 0x1002 11.0.0 24560; gives 'a 24 GB card, less than 32 GB' y y y n performance
computer 52000 16 32; graphics 01 0x1002 11.5.1 512; gives 'Strix Halo, 64 GB with a little missing' y y y y plus
computer 51900 16 32; graphics 01 0x1002 11.5.1 512; gives 'Strix Halo, less than 64 GB' y y n n standard
computer 128000 16 32; gives 'much memory alone' y y n n standard
says 'plus: no, needs a graphics card with 20 GB of its own memory'
for version in 10.1.1 10.1.2 10.1.10 10.3.0 10.3.2 10.3.4 10.3.5 11.0.0 11.0.2 11.0.3 12.0.0 12.0.1; do
	computer 15000 4 8; graphics 03 0x1002 $version 16368
	gives "a card ($version)" y y y n performance
done
# The second graphics of a laptop often have another class: no screen is connected to them.
for class in 0x030200 0x038000; do
	computer 15000 4 8; graphics 03 0x1002 11.0.2 8176
	gives "a card of class $class" y y y n performance
done
class=
echo 'PASS: both sides of each limit'

# --- What belongs to the graphics chip counts once, and not for the processor
computer 11800 6 12; graphics 01 0x1002 10.3.3 4096
gives '16 GB, 4 of them for the chip' y y n n standard
computer 11800 8 16; graphics 01 0x1002 10.3.6 4096
gives 'the same with a tiny chip: the processor would do it' y n n n basic
says 'standard: no, needs a processor with 8 cores or faster AMD graphics'
computer 5900 8 16; graphics 01 0x1002 10.3.3 2048
gives '8 GB, 2 of them for the chip' n n n n off
for version in 10.3.1 10.3.3 11.0.1 11.0.4 11.5.0 11.5.1 11.5.2; do
	computer 23000 4 8; graphics 01 0x1002 $version 8192
	gives "memory for a chip ($version) is no card" y y n n standard
	says 'standard: yes, on the graphics chip'
done
for version in 9.3.0 10.3.6 10.3.7; do
	computer 23000 4 8; graphics 01 0x1002 $version 8192
	gives "memory for a tiny chip ($version) is no card" y n n n basic
	says 'performance: no, needs a graphics card with 8 GB of its own memory'
done
# Two cards don't add up.
computer 31900 8 16; graphics 03 0x1002 10.3.0 16368; graphics 04 0x1002 10.3.5 4080
gives 'two cards' y y y n performance
echo 'PASS: memory is counted once'

# --- Hardware it doesn't know: the smallest tier at most
computer 63000 16 32 CentaurHauls; graphics 03 0x1002 11.0.0 24560
gives 'a processor of another maker' y n n n basic
computer 63000 6 12; graphics 03 0x1002 13.0.0 32752
gives 'graphics from the future' y n n n basic
says "performance: no, this computer's graphics aren't ones we know"
computer 63000 8 16; graphics 03 0x1002 13.0.0 32752
gives 'graphics from the future, 8 cores' y y n n standard
says 'standard: yes, on the processor'
computer 63000 6 12; graphics 03 0x1002
echo 17179869184 >"$pc/sys/bus/pci/devices/0000:03:00.0/mem_info_vram_total"
gives 'old graphics without a version' y n n n basic
says "plus: no, this computer's graphics aren't ones we know"
computer 63000 6 12; graphics 03 0x8086
gives 'an Intel card' y n n n basic
says "performance: no, this computer's graphics aren't ones we know"
computer 63000 6 12 GenuineIntel; graphics 00 0x8086
mv "$pc/sys/bus/pci/devices/0000:00:00.0" "$pc/sys/bus/pci/devices/0000:00:02.0"
gives 'graphics in an Intel processor' y n n n basic
says 'performance: no, needs a graphics card with 8 GB of its own memory'
computer 63000 6 12; graphics 03 0x1002 11.0.0 24560
rm "$pc/sys/bus/pci/devices/0000:03:00.0/mem_info_vram_total"
gives 'a card whose driver is missing' y n n n basic
computer 63000 16 32; graphics 03 0x1002 11.0.0 24560
grep -v '^core id\|^physical id' "$pc/proc/cpuinfo" >"$work/cpuinfo"; cp "$work/cpuinfo" "$pc/proc/cpuinfo"
gives 'cores without names' y n n n basic
# One thread of many is different: only what all of them can do counts.
computer 63000 16 32
sed '1,/^flags/s/ avx2//' "$pc/proc/cpuinfo" >"$work/cpuinfo"; cp "$work/cpuinfo" "$pc/proc/cpuinfo"
gives 'one thread without AVX2' n n n n off
computer 63000 16 32; graphics 03 0x1002 11.0.0 24560
sed '1,/^vendor_id/s/AuthenticAMD/CentaurHauls/' "$pc/proc/cpuinfo" >"$work/cpuinfo"; cp "$work/cpuinfo" "$pc/proc/cpuinfo"
gives 'one thread of another maker' y n n n basic
# Two processors with four cores each.
computer 63000 4 8
awk '/^processor/ { n = $3 } /^physical id/ { $0 = "physical id\t: " (n >= 4) } 1' "$pc/proc/cpuinfo" >"$work/cpuinfo"
cp "$work/cpuinfo" "$pc/proc/cpuinfo"
gives 'two processors' y y n n standard
computer 63000 16 32
echo nonsense >"$pc/proc/meminfo"
gives 'unreadable memory' n n n n off
rm -r "$pc"; mkdir "$pc"
gives 'nothing to read' n n n n off
echo 'PASS: unknown hardware gets the smallest tier at most'

# --- NVIDIA: the files don't say how much memory it has
echo 8192 >"$work/nvidia"
computer 15000 6 12; graphics 03 0x10de
gives 'NVIDIA, files only' y u u n basic
says "performance: unknown, the NVIDIA card's memory is checked after you choose"
computer 31900 8 16; graphics 03 0x10de
gives 'NVIDIA, 32 GB, files only' y y u u standard
[ ! -e "$work/started" ] || fail '--files-only started nvidia-smi'
gives 'NVIDIA, 8 GB' y y y n performance full
[ -s "$work/started" ] || fail 'nvidia-smi was not asked'
printf '24564\n6144\n' >"$work/nvidia"
gives 'NVIDIA, 24 and 6 GB' y y y y plus full
echo 6144 >"$work/nvidia"
gives 'NVIDIA, 6 GB' y y n n standard full
for answer in '[N/A]' '' 'NVIDIA-SMI has failed'; do
	echo "$answer" >"$work/nvidia"
	gives "NVIDIA, answer \"$answer\"" y y u u standard full
done
rm "$work/started"
computer 31900 8 16
gives 'no NVIDIA' y y n n standard full
[ ! -e "$work/started" ] || fail 'nvidia-smi was started without a card'
echo 'PASS: NVIDIA'

# --- The numbers, a wrong option, and this very computer
computer 15000 8 16; graphics 03 0x1002 10.3.4 8176
VESPER_ROOT=$pc sh "$tool" --files-only --verbose >"$work/out"
says 'found: memory 15728640000, shared 0, threads 16, cores 8, avx2 1, known 1, card 8573157376, graphics 0x1002 10.3.4 8573157376'
says 'recommended: performance'
if sh "$tool" --fast >"$work/out" 2>"$work/err"; then fail 'took a wrong option'; fi
grep -q '^usage: ' "$work/err" || fail 'no usage'
VESPER_ROOT='' sh "$tool" --files-only >"$work/out" 2>"$work/err" || fail 'this computer'
[ ! -s "$work/err" ] && [ "$(wc -l <"$work/out")" -eq 6 ] || fail "this computer: $(cat "$work/err")"
echo 'PASS: numbers, options, a real computer'
echo 'ai_tier_test: ok'
