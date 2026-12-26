#!/bin/sh
# screen_reader_test.sh
#
# The screen reader: its packages, the hook that checks them and that the voice speaks
# (0480-screen-reader, here against a fake root and stand-ins for the voice module), and the
# line in Welcome that says how to turn it on.
#
# Author: Kayyleb
# Created: 2026-12-22
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
hook=$PWD/config/hooks/live/0480-screen-reader.hook.chroot
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export TMPDIR="$work"

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

for package in orca speech-dispatcher speech-dispatcher-espeak-ng; do
	grep -qx "$package" config/package-lists/desktop.list.chroot || fail "$package is not in the package list"
done
grep -q 'Screen reader: Meta+Alt+S' config/includes.chroot/usr/share/vesper/welcome/Main.qml ||
	fail 'Welcome does not say how to turn the screen reader on'
[ -x "$hook" ] || fail 'the hook is not executable'

mkdir "$work/bin" "$work/image"
# macOS has no timeout.
printf '#!/bin/sh\nshift\nexec "$@"\n' >"$work/bin/timeout"
chmod +x "$work/bin/timeout"
root=$work/image
progs='usr/bin/orca usr/bin/kaccess usr/bin/speech-dispatcher usr/lib/speech-dispatcher-modules/sd_espeak-ng'
files='etc/speech-dispatcher/modules/espeak-ng.conf etc/xdg/autostart/kaccess.desktop etc/xdg/autostart/at-spi-dbus-bus.desktop'
for f in $progs $files; do
	mkdir -p "$root/$(dirname "$f")"
	: >"$root/$f"
done
for f in $progs; do chmod +x "$root/$f"; done

run_hook() {
	PATH="$work/bin:$PATH" VESPER_ROOT="$root" VESPER_SPEECH_WAIT=0 VESPER_SPEECH_MODULE="${module:-}" \
		sh "$hook" >"$work/out" 2>&1
}
reject() {
	if run_hook; then fail "accepted: $1"; fi
	grep -qF -- "$2" "$work/out" || { cat "$work/out" >&2; fail "$1: did not say [$2]"; }
}
module=
run_hook || { cat "$work/out" >&2; fail 'rejected a complete image'; }
for f in $progs $files; do
	mv "$root/$f" "$work/away"
	reject "without $f" "missing /$f"
	mv "$work/away" "$root/$f"
done
chmod -x "$root/usr/bin/orca"
reject 'orca that is not executable' 'missing /usr/bin/orca'
chmod +x "$root/usr/bin/orca"
echo 'PASS: the hook wants every part of the screen reader'

# voice BODY: a stand-in for the module. It checks what it is asked, then runs BODY.
voice() {
	module=$work/module
	cat >"$module" <<EOF
#!/bin/sh
[ "\$1" = "$root/etc/speech-dispatcher/modules/espeak-ng.conf" ] || exit 3
asked=\$(cat)
case \$asked in INIT*audio_output_method=server*language=en*SPEAK*'<speak>Welcome to Vesper</speak>'*QUIT) ;; *) exit 4 ;; esac
echo '299 OK LOADED SUCCESSFULLY'
$1
EOF
	chmod +x "$module"
}
voice "echo '705-bits=16'; printf '705-AUDIO'; head -c 20000 /dev/zero | tr '\\000' 'x'; echo; echo '705 AUDIO'"
run_hook || { cat "$work/out" >&2; fail 'rejected a voice that speaks'; }
voice "printf '705-AUDIO'; head -c 200000 /dev/zero; echo; echo '705 AUDIO'"
reject 'a voice that is silent' 'only silence'
voice "head -c 20000 /dev/zero | tr '\\000' 'x'"
reject 'a voice that sends no sound' 'sent no sound'
voice "exit 1"
reject 'a voice that fails' 'stopped with an error'
echo 'PASS: the hook wants a voice that speaks'
