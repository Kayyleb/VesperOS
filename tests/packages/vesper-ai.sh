#!/bin/sh
# vesper-ai.sh FOLDER: install the AI package in FOLDER with only what it depends on, run its
# commands as an ordinary person with Debian's Python, and remove it again. No model is downloaded:
# a proxy that isn't there stands for a computer without a connection. As root in a throwaway
# trixie container; CI's deb job runs it.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
dir=$(cd "$1" && pwd)
deb=$(ls "$dir"/vesper-ai_*_all.deb)
fail() { echo "FAIL: $*" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
apt-get update -qq

# Another job's package, tried there. An empty one stands in for it. systemd reads the units below.
mkdir -p "$work/stand-in/DEBIAN" "$work/stand-in/usr/libexec"
printf 'Package: vesper-llama\nVersion: 99\nArchitecture: all\nMaintainer: Test <test@example.invalid>\nDescription: stand-in\n' \
	>"$work/stand-in/DEBIAN/control"
dpkg-deb -b "$work/stand-in" "$work/stand-in.deb" >/dev/null
apt-get install -y -qq --no-install-recommends systemd "$work/stand-in.deb" "$deb" </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }
[ -z "$(dpkg --verify vesper-ai)" ] || fail "files differ from the package's"
[ "$(dpkg-deb --ctrl-tarfile "$deb" | tar -t | sort | tr '\n' ' ')" = './ ./control ./md5sums ' ] ||
	fail 'conffiles or maintainer scripts'
bad=$(dpkg-query -L vesper-ai | grep -v -e '^/usr' -e '^/\.$' || :)$(dpkg-query -L vesper-ai | grep '^/usr/local' || :)
[ -z "$bad" ] || fail "unexpected files: $bad"

vesper-ai-tier --files-only | tail -n 1 | grep -Eqx 'recommended: (off|basic|standard|performance|plus)' || fail 'vesper-ai-tier recommends nothing'

# Its units: nothing in them that this systemd doesn't know, and nobody has them switched on.
units=/usr/lib/systemd/user
said=$(SYSTEMD_LOG_LEVEL=warning systemd-analyze --user verify "$units"/vesper-ai* 2>&1 | grep vesper-ai || :)
[ -z "$said" ] || fail "the units: $said"
on=$(find /etc/systemd /usr/lib/systemd /var/lib/systemd -path '*.wants/*' -name 'vesper-ai*')
[ -z "$on" ] || fail "switched on: $on"
code=0
/usr/libexec/vesper-ai-serve 2>/dev/null || code=$?
[ "$code" = 2 ] || fail "vesper-ai-serve without systemd: $code"

# vesper-ai-ask on a real bus, with a stand-in for the model's service. (There is no systemd to start it.)
apt-get install -y -qq --no-install-recommends dbus-daemon </dev/null >"$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }
run=$work/run
mkdir -p "$run/vesper-ai"
XDG_RUNTIME_DIR=$run timeout 60 dbus-run-session -- python3 -I - <<'PY' || fail 'vesper-ai-ask on the bus'
import os, socket, subprocess, threading, time
from gi.repository import Gio, GLib

here = socket.socket(socket.AF_UNIX)
here.bind(os.environ["XDG_RUNTIME_DIR"] + "/vesper-ai/language.sock")
here.listen()
hung_up = threading.Event()


def service():
    link = here.accept()[0]
    link.recv(65536)
    link.sendall(b'HTTP/1.1 200 OK\r\n\r\ndata: {"choices": [{"delta": {"content": "Good "}}]}\n\n')
    time.sleep(1)
    link.sendall(b'data: {"choices": [{"delta": {"content": "morning"}, "finish_reason": "stop"}]}\n\n')
    link.close()
    link = here.accept()[0]
    while link.recv(65536):
        pass
    hung_up.set()


def connect():
    kind = Gio.DBusConnectionFlags
    return Gio.DBusConnection.new_for_address_sync(os.environ["DBUS_SESSION_BUS_ADDRESS"],
        kind.AUTHENTICATION_CLIENT | kind.MESSAGE_BUS_CONNECTION, None, None)


def call(bus, method, kind, *arguments):
    return bus.call_sync("org.vesper.Ask", "/org/vesper/Ask", "org.vesper.Ask1", method, GLib.Variant(kind, arguments),
                         None, Gio.DBusCallFlags.NO_AUTO_START, 20000, None).unpack()


def wait_for_name(bus):
    for _ in range(100):
        if bus.call_sync("org.freedesktop.DBus", "/", "org.freedesktop.DBus", "NameHasOwner",
                         GLib.Variant("(s)", ("org.vesper.Ask",)), None, 0, -1, None).unpack()[0]:
            break
        time.sleep(0.1)


threading.Thread(target=service, daemon=True).start()
asker, app, other = subprocess.Popen(["/usr/libexec/vesper-ai-ask"]), connect(), connect()
wait_for_name(app)
call(app, "Ask", "(ss)", "a", "Hello?")
found = [call(app, "Read", "(su)", "a", 0)]
assert call(other, "Read", "(su)", "a", 0) == ("", 0, "failed", "gone")
while found[-1][2] != "done":
    found.append(call(app, "Read", "(su)", "a", found[-1][1]))
assert found[0] == ("Good ", 5, "answering", "") and "".join(f[0] for f in found) == "Good morning", found
call(app, "Ask", "(ss)", "b", "And now?")
app.close_sync(None)
assert hung_up.wait(5), "the app has gone, and its question goes on"
started = time.monotonic()
assert asker.wait(40) == 0
assert time.monotonic() - started > 20, "it ended too soon"

os.unlink(os.environ["XDG_RUNTIME_DIR"] + "/vesper-ai/language.sock")  # AI off
app = connect()
asker = subprocess.Popen(["/usr/libexec/vesper-ai-ask"])
wait_for_name(app)
call(app, "Ask", "(ss)", "c", "Anyone?")
assert call(app, "Read", "(su)", "c", 0) == ("", 0, "failed", "off")
assert asker.wait(10) == 0  # at once, or it wouldn't see AI being switched on
PY
rm -r "$run"

# The models belong to a person.
code=0
vesper-ai-models list >"$work/said" 2>&1 || code=$?
[ "$code" = 1 ] && grep -q 'without sudo' "$work/said" || fail "as root: $code, $(cat "$work/said")"
useradd -m person
person() { runuser -u person -- env -u XDG_DATA_HOME HOME=/home/person https_proxy=http://127.0.0.1:9 vesper-ai-models "$@"; }
[ "$(person list | cut -d : -f 1 | tr '\n' ' ')" = 'basic standard performance plus ' ] || fail "the tiers: $(person list)"
! [ -e /home/person/.local ] || fail 'a look at the list leaves something behind'
code=0
person get basic >"$work/said" 2>&1 || code=$?
[ "$code" = 3 ] && grep -q 'there is no connection to the server' "$work/said" || fail "without a connection: $code, $(cat "$work/said")"
# That looks the same without certificates to check a server with, so they are looked for here.
[ "$(python3 -Ic 'import ssl; print(len(ssl.create_default_context().get_ca_certs()) > 50)')" = True ] || fail 'Python finds no certificates'
person remove || fail 'nothing to remove is no mistake'

# The choice, as Welcome and Settings ask for it. Nobody's systemd runs here, so what comes after it can't.
ai() { runuser -u person -- env -u XDG_DATA_HOME -u XDG_CONFIG_HOME XDG_RUNTIME_DIR=/tmp/person HOME=/home/person vesper-ai "$@"; }
runuser -u person -- mkdir /tmp/person
ai tiers | python3 -c 'import json, sys; found = json.load(sys.stdin); assert [t["tier"] for t in found["tiers"]] == ["basic", "standard", "performance", "plus"], found' ||
	fail "what there is to choose from: $(ai tiers)"
ai state | grep -q '"choice": ""' || fail "without a choice: $(ai state)"
! [ -e /home/person/.config ] || fail 'a look at the choice leaves something behind'
code=0
ai choose basic >"$work/said" 2>&1 || code=$?
[ "$code" = 1 ] && grep -q 'could not be started' "$work/said" && ai state | grep -q '"choice": "basic".*"step": "failed"' ||
	fail "without systemd: $code, $(cat "$work/said"), $(ai state)"
rm -r /tmp/person

sh "$(dirname "$0")/upgrade.sh" "$deb"

apt-get purge -y -qq vesper-ai </dev/null >/dev/null 2>&1
left=$(find /usr/bin /usr/libexec /usr/lib/systemd /usr/share/vesper -iname '*vesper*' 2>/dev/null || :)
[ -z "$left" ] || fail "left behind after removal: $left"
rm -r "$work"
echo 'vesper-ai: ok'
