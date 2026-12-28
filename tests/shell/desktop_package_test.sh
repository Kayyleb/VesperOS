#!/bin/sh
# desktop_package_test.sh
#
# vesper-desktop (src/vesper-desktop/debian/control) names every package of Vesper's and all of
# the desktop's, once, and the image's hook for it (0975) notices when something is wrong.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
set -eu

cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

python3 -I - <<'PY'
import re
import sys
from pathlib import Path

def need(condition, message):
    if not condition:
        sys.exit(f"FAIL: {message}")

control = Path("src/vesper-desktop/debian/control").read_text()
binary = re.sub(r"^#.*\n", "", control.split("\nPackage: vesper-desktop\n")[1], flags=re.M)
fields = dict(re.findall(r"^([A-Z][\w-]*):((?:.*\n)(?: .*\n)*)", binary, re.M))
names = lambda field: re.findall(r"(?:^|,)\s*([a-z0-9][\w.+-]*)", fields[field])
depends, recommends = names("Depends"), names("Recommends")
both = depends + recommends
need(len(both) == len(set(both)), f"named twice: {sorted(n for n in both if both.count(n) > 1)}")
need(fields["Section"].strip() == "metapackages", "removing one part would offer to remove the desktop")

# Every package of Vesper's: a new one that is missing here would never reach installed systems.
ours = {path.parent.parent.name for path in Path("src").glob("vesper-*/debian/control")} - {"vesper-desktop"}
need(ours <= set(both), f"vesper-desktop doesn't bring in {ours - set(both)}")
# What somebody may remove has to leave vesper-desktop, and with it all updates to come, alone.
need({"vesper-browser", "vesper-kdeconnect", "vesper-search", "vesper-welcome"} <= set(recommends),
     "a person may remove the browser, KDE Connect, search and Welcome")
need(not any("brave" in name for name in both), "Brave stays out of the image")

# In one place: a package that is in the image's lists too wouldn't reach installed systems when
# it is dropped here, and nobody would notice. But for konsole, which the list explains; the hook
# makes it count as brought in.
listed = {word for path in Path("config/package-lists").glob("*.list.chroot")
          for line in path.read_text().splitlines() for word in line.partition("#")[0].split()}
twice = listed & (set(both) | ours)
need(twice == {"konsole"}, f"in vesper-desktop and in config/package-lists: {twice}")
need({"sddm-theme-breeze", "sddm"} <= set(depends), "the login screen or its theme is missing")
need(list(depends).index("sddm-theme-breeze") < list(depends).index("sddm"), "sddm's theme must come before it, or apt adds Debian's")

# It carries Vesper's version.
version = re.search(r"^VERSION_ID=\"(.*)\"$", Path("src/vesper-branding/usr/share/vesper/os-release").read_text(), re.M)[1]
package = re.match(r"vesper-desktop \(([\d.]+)", Path("src/vesper-desktop/debian/changelog").read_text())[1]
need(f"{package}.".startswith(f"{version}."), f"vesper-desktop is {package}, and Vesper {version}")
print("PASS: vesper-desktop names every part, once, and has Vesper's version")
PY

# The one list that make check-packages and other tests read.
sh tools/build/image-packages.sh >"$work/asked"
for package in linux-image-amd64 vesper-theme kde-plasma-desktop marknote qml6-module-qtquick firmware-linux; do
	grep -qx "$package" "$work/asked" || { echo "FAIL: image-packages.sh lacks $package" >&2; exit 1; }
done
if grep -vxE '[a-z0-9][a-z0-9.+-]+' "$work/asked"; then echo 'FAIL: image-packages.sh: not names of packages' >&2; exit 1; fi
# Half a list would let every check of it pass.
for without in config/package-lists/base.list.chroot src/vesper-desktop/debian/control lists controls; do
	rm -rf "$work/copy"
	mkdir -p "$work/copy/tools/build" "$work/copy/config"
	cp tools/build/image-packages.sh "$work/copy/tools/build/"
	cp -R config/package-lists "$work/copy/config/"
	for control in src/vesper-*/debian/control; do
		mkdir -p "$work/copy/${control%/*}"
		cp "$control" "$work/copy/$control"
	done
	case $without in
		lists) rm "$work/copy/config/package-lists/"* ;;
		controls) rm -r "$work/copy/src/"* ;;
		*) rm "$work/copy/$without" && ln -s nowhere "$work/copy/$without" ;;
	esac
	if sh "$work/copy/tools/build/image-packages.sh" >/dev/null 2>&1; then
		echo "FAIL: image-packages.sh is content without $without" >&2
		exit 1
	fi
done
echo 'PASS: image-packages.sh names what the image asks for, or fails'

# The hook, with stand-ins for a system that is right, and one thing wrong at a time.
mkdir "$work/bin"
sed -n '/^Package:/,$p' src/vesper-desktop/debian/control | grep -v '^#' >"$work/control"
cat >"$work/bin/dpkg-query" <<'FAKE'
#!/bin/sh
for last; do :; done
case $* in
	*'${Depends}'*) sed -n '/^Depends:/,/^Description:/p' "$WORK/control" | sed 's/^[A-Z].*//; s/.*misc.*//' | tr '\n' ' ' ;;
	*"vesper-*"*) for p in desktop theme search; do echo "installed vesper-$p"; done; echo 'config-files vesper-old' ;;
	*) [ "$last" = "${MISSING:-}" ] || printf installed ;;
esac
FAKE
cat >"$work/bin/apt-mark" <<'FAKE'
#!/bin/sh
case $1 in
	showmanual) echo vesper-desktop; [ -z "${STAYS:-}" ] || echo "$STAYS" ;;
	*) echo "$*" >>"$WORK/marks" ;;
esac
FAKE
printf '#!/bin/sh\n[ -z "${LEFT:-}" ] || echo "Remv $LEFT [1]"\n[ -z "${BROKEN:-}" ]\n' >"$work/bin/apt-get"
chmod +x "$work"/bin/*
hook() { env WORK="$work" PATH="$work/bin:$PATH" "$@" sh config/hooks/live/0975-desktop-package.hook.chroot >"$work/out" 2>&1; }
hook A=1 || { cat "$work/out" >&2; echo 'FAIL: 0975 on a right system' >&2; exit 1; }
[ "$(cat "$work/marks")" = 'auto vesper-theme vesper-search konsole
manual vesper-desktop' ] || { echo "FAIL: 0975 marks: $(cat "$work/marks")" >&2; exit 1; }
for wrong in 'MISSING=vesper-desktop:not installed' 'MISSING=orca:orca is not in the image' 'STAYS=vesper-theme:own sake' \
	'LEFT=liba:nothing asks for these' 'BROKEN=1:cannot plan'; do
	if hook "${wrong%%:*}"; then echo "FAIL: 0975 passes with ${wrong%%:*}" >&2; exit 1; fi
	grep -q "${wrong#*:}" "$work/out" || { cat "$work/out" >&2; echo "FAIL: 0975 with ${wrong%%:*}: wrong reason" >&2; exit 1; }
done
echo 'PASS: the image check for vesper-desktop'
