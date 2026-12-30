#!/bin/sh
# dev-vm.sh up|setup|test [NAME...]|shell|down|delete
#
# A Debian 13 virtual machine to run Vesper's tests in, on Linux or on a Mac (docs/SETUP.md).
#
#   up      make it from Debian's own cloud image if there is none yet, and start it
#   setup   install what the tests need (once, and again when that list below changes)
#   test    send this checkout as it is now, uncommitted changes too, and run make test there;
#           with names only those: test site launcher
#   shell   open a shell in it; what was sent is in ~/vesper
#   down    shut it down; it keeps its disk
#   delete  shut it down and delete its files
#
# Its files are in VESPER_VM_DIR (~/.cache/vesper-dev-vm), about 4 GB after setup. It is
# reached only from this computer, at VESPER_VM_PORT (2229), with a key made for it.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu

top=$(cd "$(dirname "$0")/../.." && pwd)
dir=${VESPER_VM_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/vesper-dev-vm}
# A relative name and a slash at the end make no difference: process() below looks for the name.
case $dir in /*) ;; *) dir=$PWD/$dir ;; esac
while [ "$dir" != "${dir%/}" ]; do dir=${dir%/}; done
# The one it was started with last, unless told otherwise.
port=${VESPER_VM_PORT:-$(cat "$dir/port" 2>/dev/null || echo 2229)}
site=https://cloud.debian.org/images/cloud/trixie/latest

# What make test uses, and Qt with KDE's parts for the window tests.
packages='age cargo dbus-daemon git libdbus-1-dev libsqlite3-dev make nodejs ovmf pkgconf
	poppler-data poppler-utils python3 python3-dbus python3-gi qemu-system-x86 librsvg2-bin rustc
	shared-mime-info shellcheck squashfs-tools xorriso zstd
	plasma-workspace qml-qt6 qml6-module-org-kde-kirigami
	qml6-module-org-kde-plasma-plasma5support qml6-module-qtcore qml6-module-qtquick
	qml6-module-qtquick-controls qml6-module-qtquick-dialogs qml6-module-qtquick-layouts
	qml6-module-qtquick-window qml6-module-qttest qt6-declarative-dev-tools qt6-svg-plugins'

fail() {
	echo "dev-vm: $*" >&2
	exit 1
}

case $(uname -m) in
	arm64 | aarch64) arch=arm64 qemu=qemu-system-aarch64 ;;
	x86_64 | amd64) arch=amd64 qemu=qemu-system-x86_64 ;;
	*) fail "no Debian image is set up here for this kind of processor: $(uname -m)" ;;
esac
image=debian-13-genericcloud-$arch.qcow2

# Only its own key, and nothing from this computer's ssh settings.
remote() {
	ssh -F /dev/null -i "$dir/key" -o IdentitiesOnly=yes -p "$port" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
		-o LogLevel=ERROR -o BatchMode=yes -o ConnectTimeout=5 dev@127.0.0.1 "$@"
}

sha512() {
	if command -v sha512sum >/dev/null; then sha512sum "$1"; else shasum -a 512 "$1"; fi | cut -d ' ' -f 1
}

# Its process, if there is one. After a crash the number in the file may be somebody else's by
# now, so the command has to be the one that uses this disk.
process() {
	[ -f "$dir/pid" ] || return 1
	pid=$(cat "$dir/pid")
	case $(ps -ww -o command= -p "$pid" 2>/dev/null) in *"$dir/disk.qcow2"*) ;; *) return 1 ;; esac
}

create() {
	mkdir -p "$dir/seed"
	echo "dev-vm: downloading Debian 13 ($image)"
	curl -fL --retry 5 -o "$dir/$image" "$site/$image"
	curl -fsSL -o "$dir/SHA512SUMS" "$site/SHA512SUMS"
	sum=$(awk -v name="$image" '$2 == name { print $1 }' "$dir/SHA512SUMS")
	[ -n "$sum" ] && [ "$(sha512 "$dir/$image")" = "$sum" ] ||
		fail "$dir/$image isn't what Debian's checksum says; run this again to download it again"
	[ -f "$dir/key" ] || ssh-keygen -q -t ed25519 -N '' -C vesper-dev-vm -f "$dir/key"
	# cloud-init in the image reads these on its first start.
	printf 'instance-id: vesper-dev\nlocal-hostname: vesper-dev\n' >"$dir/seed/meta-data"
	cat >"$dir/seed/user-data" <<EOF
#cloud-config
users:
  - name: dev
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    lock_passwd: true
    ssh_authorized_keys:
      - $(cat "$dir/key.pub")
EOF
	qemu-img resize -q "$dir/$image" 40G
	mv "$dir/$image" "$dir/disk.qcow2" # last: with a disk, everything else is there too
}

up() {
	for tool in "$qemu" qemu-img curl ssh ssh-keygen; do
		command -v "$tool" >/dev/null || fail "$tool is missing; docs/SETUP.md says what to install"
	done
	[ -f "$dir/disk.qcow2" ] || create
	if ! process; then
		start
	elif remote true 2>/dev/null; then
		echo 'dev-vm: it is running already'
		return
	fi
	echo 'dev-vm: starting'
	tries=0
	until remote true 2>/dev/null; do
		tries=$((tries + 1))
		[ "$tries" -lt 100 ] && process ||
			fail "it doesn't answer; its messages are in $dir/console.log. To begin again: delete, then up"
		sleep 3
	done
	remote 'cloud-init status --wait >/dev/null' || :
	echo 'dev-vm: running'
}

start() {
	echo "$port" >"$dir/port"
	if [ "$(uname -s)" = Darwin ]; then
		set -- -accel hvf -cpu host
	elif [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
		set -- -accel kvm -cpu host
	else
		echo 'dev-vm: /dev/kvm cannot be used, so this will be very slow; docs/SETUP.md says more' >&2
		set -- -accel tcg -cpu max
	fi
	if [ "$arch" = arm64 ]; then
		# Homebrew's qemu finds its own by name; Debian's is a package.
		firmware=/usr/share/qemu-efi-aarch64/QEMU_EFI.fd
		[ -r "$firmware" ] || firmware=edk2-aarch64-code.fd
		set -- "$@" -M virt -bios "$firmware"
	else
		set -- "$@" -M q35
	fi
	# The folder seed/ appears as a small disk named "cidata", where cloud-init looks.
	"$qemu" "$@" -smp 4 -m 4096 \
		-drive "if=virtio,format=qcow2,file=$dir/disk.qcow2" \
		-drive "if=virtio,format=raw,readonly=on,file.driver=vvfat,file.dir=$dir/seed,file.label=cidata" \
		-nic "user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$port-:22" \
		-display none -serial "file:$dir/console.log" -pidfile "$dir/pid" -daemonize
}

running() {
	remote true 2>/dev/null || fail 'it is not running; start it with: sh tools/vm/dev-vm.sh up'
}

setup() {
	running
	echo 'dev-vm: installing what the tests need'
	# shellcheck disable=SC2086 # a list
	# Debian looks for updates by itself, and only one at a time can: wait for it.
	remote "for try in 1 2 3 4 5 6; do sudo apt-get update -qq && break; sleep 10; done
		sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq -o DPkg::Lock::Timeout=300 \
		--no-install-recommends $(echo $packages) >/tmp/setup.log 2>&1 ||
		{ tail -n 5 /tmp/setup.log; exit 1; }"
	echo 'dev-vm: ready for: sh tools/vm/dev-vm.sh test'
}

run_tests() {
	running
	names=
	for name; do
		[ -f "$top/tests/shell/${name}_test.sh" ] || fail "there is no tests/shell/${name}_test.sh"
		names="$names $name"
	done
	# Files git knows and new ones it doesn't ignore, but for those deleted here. Some tests ask
	# git, so the copy is a repository of its own.
	(cd "$top" && git ls-files -z -co --exclude-standard |
		xargs -0 sh -c 'for file; do if [ -e "$file" ] || [ -L "$file" ]; then printf "%s\0" "$file"; fi; done' sh |
		COPYFILE_DISABLE=1 tar --null -T - -cf -) |
		remote 'rm -rf ~/vesper && mkdir ~/vesper && cd ~/vesper && tar -xf - --warning=no-unknown-keyword && git init -q &&
			git add -A && git -c user.name=dev -c user.email=dev@localhost commit -qm copy'
	if [ -z "$names" ]; then
		remote 'cd ~/vesper && make lint test'
	else
		remote "cd ~/vesper && for name in$names; do echo \"== \$name\"; sh tests/shell/\${name}_test.sh || exit 1; done"
	fi
	echo 'dev-vm: all passed'
}

down() {
	if process; then
		# One that doesn't answer can't be asked. QEMU ends when it is told to.
		# How asking ends says nothing: the connection may be cut by going off.
		if remote true 2>/dev/null; then
			remote 'sync; sudo systemctl poweroff' 2>/dev/null || :
		else
			kill "$pid" 2>/dev/null || :
		fi
		tries=0
		while process; do
			tries=$((tries + 1))
			[ "$tries" != 60 ] || kill "$pid" 2>/dev/null || :
			[ "$tries" -lt 70 ] || fail "it doesn't shut down (process $pid)"
			sleep 1
		done
	fi
	echo 'dev-vm: off'
}

[ "$#" -gt 0 ] || set -- help
command=$1
shift
[ "$command" = test ] || [ "$#" -eq 0 ] || set -- extra
case $command:$# in
	up:0) up ;;
	setup:0) setup ;;
	test:*) run_tests "$@" ;;
	shell:0) running; remote -t ;;
	down:0) down ;;
	delete:0)
		down
		# Only what this script made; anything else stays, and so does the folder then.
		rm -f "$dir/disk.qcow2" "$dir/$image" "$dir/SHA512SUMS" "$dir/key" "$dir/key.pub" "$dir/console.log" \
			"$dir/pid" "$dir/port" "$dir/seed/meta-data" "$dir/seed/user-data"
		rmdir "$dir/seed" "$dir" 2>/dev/null || :
		echo 'dev-vm: deleted'
		;;
	*)
		sed -n '2,13s/^#  *//p' "$0" >&2
		exit 2
		;;
esac
