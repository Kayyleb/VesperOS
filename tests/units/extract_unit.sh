#!/bin/sh
# extract_unit.sh
#
# Run src/vesper-search/tests/extract_unit.rs, which tries the document readers inside their
# real systemd units. That needs a service manager for a user, which a normal container hasn't:
# here systemd is the first process of a trixie container, and a user is logged in.
# Fails too if the test skipped itself. CI's rust-units job runs it; it needs Docker and Linux
# 6.12 or newer. The checkout is only read.
#
# systemd makes groups, networks and mounts of its own, so the container may do more than others:
# run it only where you would trust this checkout as root. It gets no disks and no terminals of
# this computer, and the service that would set the kernel's settings, which are the computer's
# too, is off. Two limits on open files systemd raises all the same, until the next start
# (fs.nr_open and fs.file-max).
#
# On Ubuntu users mustn't make groups, networks and mounts, unless that is allowed first: see the
# job in build-iso.yml.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu

root=$(cd "$(dirname "$0")/../.." && pwd)
image=vesper-units
name=vesper-units-$$
trap 'docker rm -f "$name" >/dev/null 2>&1 || :' EXIT
trap 'exit 1' HUP INT TERM

docker build -q -t "$image" - <<'DOCKERFILE'
FROM debian:trixie
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    systemd systemd-sysv dbus dbus-user-session libpam-systemd \
    cargo rustc libsqlite3-dev libdbus-1-dev pkg-config ca-certificates shared-mime-info poppler-utils poppler-data
RUN useradd --create-home --shell /bin/sh tester
RUN systemctl mask systemd-sysctl.service getty@.service getty@tty1.service
CMD ["sh", "-c", "mount -o remount,rw /sys/fs/cgroup && exec /sbin/init"]
DOCKERFILE

docker run -d --name "$name" --cap-add SYS_ADMIN --cap-add NET_ADMIN --cgroupns=private \
	--security-opt seccomp=unconfined --security-opt apparmor=unconfined --security-opt systempaths=unconfined \
	--tmpfs /run -v "$root":/work:ro "$image" >/dev/null
# What systemd in there says, for whoever looks into a failure.
fail() {
	docker exec "$name" journalctl -b --no-pager -n 100 >&2 || docker logs "$name" >&2 || :
	echo "extract_unit: $*" >&2
	exit 1
}
# systemctl can't wait for a systemd that doesn't answer yet. "degraded" is good enough then: some
# service of a real computer can't start in a container.
tries=0
until docker exec "$name" test -S /run/dbus/system_bus_socket; do
	tries=$((tries + 1))
	[ "$tries" -lt 60 ] || fail 'systemd did not start'
	sleep 1
done
state=$(docker exec "$name" timeout 120 systemctl is-system-running --wait) || :
case $state in running | degraded) ;; *) fail "systemd is '$state'" ;; esac
# The device by which the test sees whether a reader has all of /dev. It can't be opened in here.
docker exec "$name" mknod /dev/kmsg c 1 11
docker exec "$name" loginctl enable-linger tester
docker exec "$name" systemctl start user@1000.service

# As the user, whose own manager starts the units.
as_tester() {
	docker exec -u tester -w /work/src/vesper-search -e HOME=/home/tester -e XDG_RUNTIME_DIR=/run/user/1000 \
		-e CARGO_TARGET_DIR=/home/tester/target -e VESPER_TEST_UNITS=1 "$name" "$@"
}
as_tester cargo build -q --locked --test extract_unit
out=$(as_tester cargo test -q --locked --test extract_unit -- --nocapture 2>&1) || {
	printf '%s\n' "$out"
	fail 'the test failed'
}
printf '%s\n' "$out"
# The test says this when a real helper answered. A skipped test passes too, without it.
case $out in *'a helper starts in '*) ;; *) fail 'the test skipped itself' ;; esac
