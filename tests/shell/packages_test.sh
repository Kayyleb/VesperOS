#!/bin/sh
# packages_test.sh
#
# What Vesper's own Debian packages (src/*/debian) share: their files, how the Makefile, CI and
# the image build and install them, and tools/build/stage-debs.sh and the 0970 hook with stand-ins.
# Each package's real build, lintian, rebuild and installation run in CI's deb job
# (tests/packages/PACKAGE.sh).
#
# Author: Kayyleb
# Created: 2026-12-23
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

python3 -I - <<'PY'
import os
import re
import subprocess
import sys
from email.utils import parsedate_to_datetime
from pathlib import Path

packages = sorted(p.parent.parent.name for p in Path("src").glob("*/debian/changelog"))
assert packages == sorted(p.name for p in Path("src").iterdir() if not p.name.startswith(".")), "src/ without debian/"
made = {}
# calamares is built in the second image, which has what is in the first too.
common, second, more = Path("tools/build/deb-build.Dockerfile").read_text().partition("\nFROM vesper AS calamares\n")
assert second, "deb-build.Dockerfile has no image for calamares"
# Upstream authors whose address is in their own notices, copied as they are.
UPSTREAM = {"vinceliuice@hotmail.com"}
# Debian's packages with a patch of ours: Debian's files, and who maintains the package there.
PATCHED = {"calamares": "Jonathan Carter <jcc@debian.org>"}
# Where trixie has the Plasma modules that our windows import (dpkg -S .../qml/org/kde/plasma/...).
# They are spread over a dozen packages, so one that isn't here must be looked up.
PLASMA = {
    "org.kde.plasma.core": "plasma-desktoptheme",
    "org.kde.plasma.networkmanagement": "plasma-nm",
    "org.kde.plasma.plasma5support": "qml6-module-org-kde-plasma-plasma5support",
    "org.kde.plasma.plasmoid": "plasma-workspace",  # built into plasmashell
    "org.kde.plasma.private.kicker": "plasma-workspace",
    "org.kde.plasma.private.sessions": "plasma-workspace",
    "org.kde.plasma.workspace.dbus": "plasma-workspace",
}

for package in packages:
    debian = Path("src") / package / "debian"

    def read(name):
        return (debian / name).read_text(encoding="utf-8")

    def check(good, message):
        if not good:
            sys.exit(f"FAIL: {package}: {message}")

    # Versions only go up; the revision ends in +deb13. For Debian's own packages N is Debian's, so
    # ours count behind it: +deb13, +deb13p1, +deb13p2. A "p" sorts below the "u" of Debian's
    # security updates (+deb13u1), which must win; a "." or a "-" would not.
    entries = re.findall(rf"^{package} \((\S+)\) (\S+); urgency=\w+$", read("changelog"), re.M)
    check(entries and len(entries) == read("changelog").count(f"{package} ("), "a malformed changelog entry")
    keys = []
    for version, suite in entries:
        match = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)(?:~([a-z]+)\.?(\d+))?-([1-9]\d*)\+deb13(?:p([1-9]\d*))?", version)
        check(match, f"version {version}: want X.Y.Z-N+deb13 or X.Y.Z~rcN-N+deb13")
        check(package in PATCHED or not match[7], f"version {version}: only for a package of Debian's")
        check(suite == "trixie", f"suite {suite}")
        numbers = [int(match[n]) for n in (1, 2, 3)]
        keys.append((*numbers, match[4] or "~", int(match[5] or 0), int(match[6]), int(match[7] or 0)))
    check(keys == sorted(set(keys), reverse=True), "changelog versions must go up")

    check(read("source/format") == "3.0 (quilt)\n", "source format")
    check(os.access(debian / "rules", os.X_OK), "debian/rules is not executable")
    control = read("control")
    check(re.findall(r"^Source: (.*)$", control, re.M) == [package], "the source package's name")
    check(re.findall(r"^Package: (.*)$", control, re.M) == [package], "one binary package of the same name")
    # A new version's date is later than the one before: files are dated by the changelog, and
    # Qt goes on using the compiled copy it keeps of a QML file while that file's date is the same.
    dates = [parsedate_to_datetime(date) for date in re.findall(r"^ -- .*>  (.*)$", read("changelog"), re.M)]
    check(len(dates) == len(entries) and dates == sorted(set(dates), reverse=True), "changelog dates must go up")

    # Not /usr/local, and nothing in /etc that dpkg would ask about, but for what is read nowhere
    # else: GRUB's settings, the firewall's names for apps, apt's settings, and the programs that start at login.
    # And what KDE starts with, which an administrator may change there, and apt's settings.
    in_etc = {"vesper-branding": ["etc/default/grub.d/vesper.cfg"],
              "vesper-browser": ["etc/apt/apt.conf.d/90vesper-browser", "etc/apt/sources.list.d/brave-browser-release.sources"],
              "vesper-defaults": ["etc/apt/apt.conf.d/85vesper-updates"] +
                                 [f"etc/xdg/{name}" for name in ("QtProject/qtlogging.ini", "baloofilerc", "discoverrc", "dolphinrc",
                                                                 "kcm-about-distrorc", "kdeglobals", "mimeapps.list",
                                                                 "plasma-workspace/env/vesper-screen-reader.sh", "plasmarc")],
              "vesper-kdeconnect": ["etc/ufw/applications.d/vesper-kdeconnect"],
              "vesper-updates": ["etc/apt/apt.conf.d/51vesper-security-updates"],
              "vesper-startup": ["etc/apt/apt.conf.d/91vesper-efi-fallback"],
              "vesper-welcome": ["etc/xdg/autostart/org.vesper.welcome.qml.desktop"]}.get(package, [])
    for name in ("install", "links", "dirs"):
        if (debian / name).exists():
            check(not re.search(r"(^|\s)/?(etc|usr/local)\b", read(name), re.M) or in_etc,
                  f"debian/{name}: only /usr")
    etc = [str(p.relative_to(debian.parent)) for p in debian.parent.glob("etc/**/*") if p.is_file()]
    check(sorted(etc) == in_etc, f"files in /etc: {etc}")
    for script in ("preinst", "postinst", "prerm", "postrm"):
        if (debian / script).exists():
            check(re.search(r"^set -e$", read(script), re.M) and read(script).endswith("\n#DEBHELPER#\n"),
                  f"debian/{script}: must stop at an error and have debhelper's part")

    # Its source holds the scripts that make its files, with everything those import.
    outside = subprocess.run(["sh", "tools/build/build-deb.sh", "outside", package], text=True,
                             capture_output=True, check=True).stdout.split()
    check(all(Path(path).exists() for path in outside), f"not there: {outside}")
    scripts = re.findall(r"\btools/[\w/-]+\.py\b", read("rules"))
    scripts += [f"tools/gen/{name}.py" for name in re.findall(r"\S+:(\w+)(?= |$)", read("rules"), re.M)]
    for script in scripts:
        check(script in outside, f"the source package leaves out {script}")
        for module in re.findall(r"^(?:import|from) (\w+)", Path(script).read_text(), re.M):
            needs = f"tools/gen/{module}.py"
            check(not Path(needs).is_file() or needs in outside, f"the source package leaves out {needs}")
    made[package] = len(scripts)

    # Every QML module it imports is one it depends on. Another package may bring one today and
    # not tomorrow. Debian names their packages after them, but not those of Plasma's own (PLASMA).
    depends = re.search(r"^Depends:\n((?: .*\n)+)", re.sub(r"^#.*\n", "", control, flags=re.M), re.M).group(1)
    depends = {item.split()[0] for item in depends.split(",") if item.strip()}
    for source in debian.parent.glob("usr/**/*.qml"):
        for module in re.findall(r"^\s*import\s+([A-Za-z][\w.]*)", source.read_text(encoding="utf-8"), re.M):
            needs = "qml6-module-" + module.lower().replace(".", "-")
            if module.startswith("org.kde.plasma."):
                check(module in PLASMA, f"{source.name} imports {module}: add its package to PLASMA in this test")
                needs = PLASMA[module]
            check(needs in depends, f"{source.name} imports {module}, but the package doesn't depend on {needs}")

    # The project's address only, never one of our people's.
    for path in debian.rglob("*"):
        theirs = package in PATCHED and path.name not in ("changelog", "control") and path.parent.name != "patches"
        if path.is_file() and not theirs and not (package == "vesper-search" and path.name == "copyright"):
            mail = set(re.findall(r"[\w.+-]+@[\w-]+\.[\w.-]+", path.read_text(encoding="utf-8")))
            check(mail <= {"vesper@example.invalid"} | UPSTREAM | set(re.findall(r"<(.*)>", PATCHED.get(package, ""))), f"{path}: {mail}")
    check(re.findall(r"^Maintainer: (.*)$", control, re.M) == ["Vesper <vesper@example.invalid>"], "maintainer")
    check(re.findall(r"^# In Debian: (.*)$", control, re.M) == [PATCHED[p] for p in PATCHED if p == package],
          "Debian's maintainer")
    # Debian's version 1.2-3 becomes 1.2-3+deb13: newer than that one, older than Debian's next.
    check(package not in PATCHED or f"Debian's package {re.sub(r'[+]deb13(p\d+)?$', '', entries[0][0])} " in read("changelog"),
          "the changelog must name Debian's version")

    # The container has what the build needs.
    builds = re.search(r"^Build-Depends:\n((?: .*\n)+)", control, re.M).group(1)
    builds = {re.match(r"[\w.+-]+", item.strip()).group() for item in builds.split(",") if item.strip()}
    builds = (builds - {"debhelper-compat"}) | {"debhelper", "build-essential", "lintian"}
    image = set((common + more * (package == "calamares")).split())
    check(builds <= image, f"not in tools/build/deb-build.Dockerfile: {builds - image}")

    # What it can't work without and no tool would notice.
    needs = {"calamares": {"os-prober"},
             "vesper-browser": {"ca-certificates", "libkf6kcmutils-bin", "plasma-workspace", "polkitd"},
             "vesper-defaults": {"dconf-cli", "fonts-noto-mono", "libkf6config-bin", "vesper-theme"},
             "vesper-updates": {"gir1.2-glib-2.0", "libnotify-bin", "pkexec", "powermgmt-base", "python3-gi", "unattended-upgrades"},
             "vesper-desktop": {"dbus-user-session", "plasma-desktop", "sddm", "sudo", "vesper-defaults"},
             "vesper-icons-fluent": {"hicolor-icon-theme", "kf6-breeze-icon-theme"},
             "vesper-kdeconnect": {"kdialog", "pkexec", "procps", "ufw"},
             "vesper-launcher": {"baloo6", "powerdevil", "systemsettings", "vesper-branding"},
             "vesper-settings": {"libkf6config-bin", "libkf6kcmutils-bin", "plasma-desktop", "plasma-workspace",
                                 "python3", "systemsettings", "vesper-theme"},
             "vesper-startup": {"initramfs-tools"},
             "vesper-theme": {"breeze", "fonts-inter", "sddm-theme-breeze", "vesper-icons-fluent"},
             "vesper-welcome": {"dbus-bin", "kde-cli-tools", "libkf6config-bin", "libkf6kcmutils-bin", "plasma-workspace",
                                "qt6-svg-plugins", "vesper-settings"}}.get(package, set())
    depends = set(re.findall(r"^ ([\w.+-]+)", re.search(r"^Depends:\n((?: .*\n)+)", control, re.M).group(1), re.M))
    check(needs <= depends, f"Depends lacks {needs - depends}")
    # Or removing KDE Connect would take its check along, and installing it again not bring it back.
    check(package != "vesper-kdeconnect" or "kdeconnect" not in depends, "must outlive kdeconnect")
    if package == "vesper-settings":
        # Each costs one tile. As a dependency, removing it would take Settings away too.
        tiles = {"bluedevil", "kinfocenter", "kscreen", "plasma-discover", "plasma-nm", "plasma-pa", "powerdevil"}
        recommends = set(re.findall(r"^ ([\w.+-]+)", re.search(r"^Recommends:\n((?: .*\n)+)", control, re.M).group(1), re.M))
        check(tiles <= recommends and not tiles & depends, f"only recommended: {tiles}")

    # Every patch is used and says what it is for.
    patches = debian / "patches"
    if patches.is_dir():
        series = read("patches/series").split()
        check(sorted(series) == sorted(p.name for p in patches.iterdir() if p.name != "series"), "patches/series")
        for name in series:
            check(read(f"patches/{name}").startswith("Description: "), f"{name} has no description")

    check(Path(f"tests/packages/{package}.sh").is_file(), "no installation test in tests/packages")

assert [made[f"vesper-{name}"] for name in ("theme", "branding", "launcher", "welcome")] == [5, 1, 1, 2], made

# The Makefile: the file list is made on this computer; only fetching has the network.
def make(*args):
    return subprocess.run(["make", "-n", *args], text=True, capture_output=True, check=True).stdout


plan = make("deb", "deb-rebuild", "deb-copyright")
assert f"for p in {' '.join(packages)}; do" in plan, "make deb builds other packages than src/*/debian"
assert "rm -f dist/${p}_* dist/$p-dbgsym_*;" in plan, "old packages would stay"
# All packages' files are checked before anything slow.
assert plan.index("\tsh tools/build/build-deb.sh files $p dist;") < plan.index("docker "), plan
assert plan.count("build-deb.sh files") == 1 and plan.index("docker build") < plan.index("build-deb.sh fetch $p dist")
assert '-e ORIG_DIR=""' in plan
assert re.search(r'^\s*docker run .* -e ORIG_DIR="published" .*/build-deb.sh fetch ', make("deb", "ORIG_DIR=published"),
                 re.M), "make deb ORIG_DIR=... does nothing"
steps = {m.group(2): "--network none" in m.group(1)
         for m in re.finditer(r"^\s*docker run (.*) sh tools/build/build-deb.sh (\w+) \S+ dist;?", plan, re.M)}
assert steps == {"fetch": False, "build": True, "rebuild": True, "copyright": False}, steps
assert "for p in vesper-search; do" in make("deb", "PACKAGES=vesper-search")

# calamares needs hundreds of packages more to build, so it has an image of its own, made only for it.
def images(*args):
    """The images made, and for each step in the container the one it runs in."""
    plan = make(*args)
    runs = re.findall(r"^\s*docker run .* (vesper-deb-build(?:\$\(.*?\))?) sh tools/build/build-deb.sh (\w+) (\S+) dist", plan, re.M)
    name = lambda word, package: subprocess.run(["sh", "-c", f"p={package}; echo {word}"], text=True, capture_output=True, check=True).stdout.strip()
    return re.findall(r"^docker build .*--target (\w+) -t (\S+) ", plan, re.M), runs, name


for package, other in (("calamares", "-calamares"), ("vesper-theme", "")):
    for goal, steps in (("deb", ["fetch", "build"]), ("deb-rebuild", ["rebuild"])):
        built, runs, name = images(goal, f"PACKAGES={package}")
        assert built == [("vesper", "vesper-deb-build"), ("calamares", "vesper-deb-build-calamares")][:2 if other else 1], built
        assert [step for _, step, _ in runs] == steps and {name(word, package) for word, _, _ in runs} == {"vesper-deb-build" + other}, runs
built, runs, name = images("deb-copyright")
assert built == [("vesper", "vesper-deb-build")] and name(runs[0][0], "vesper-search") == "vesper-deb-build", (built, runs)

# make iso builds them, or takes the ones it is given.
plan = make("iso")
assert 'sh tools/build/stage-debs.sh "dist"\n' in plan and "build-deb.sh build" in plan, plan
plan = make("iso", "VESPER_DEBS=elsewhere")
assert 'sh tools/build/stage-debs.sh "elsewhere"\n' in plan and "build-deb.sh" not in plan, plan

# CI builds, rebuilds, tries and uploads each; the ISO job installs those.
workflow = Path(".github/workflows/build-iso.yml").read_text()
job = re.search(r"^  deb:\n(.*?)^  \S", workflow, re.M | re.S).group(1)
matrix = re.search(r"^        package: \[(.*)\]$", job, re.M).group(1).split(", ")
assert sorted(matrix) == packages, f"CI builds {matrix}"
order = ["run: make deb PACKAGES=${{ matrix.package }}\n", "run: make deb-rebuild PACKAGES=${{ matrix.package }}\n",
         "debian:trixie sh tests/packages/${{ matrix.package }}.sh dist\n", "name: ${{ matrix.package }}-deb\n",
         "path: dist/*.deb\n", "name: ${{ matrix.package }}-source\n"]
assert [job.index(step) for step in order] == sorted(job.index(step) for step in order)
source = job.partition("name: ${{ matrix.package }}-source")[2]
for pattern in ("dist/*.dsc", "dist/*.tar.gz", "dist/*.tar.xz", "if-no-files-found: error"):
    assert pattern in source, f"CI doesn't upload {pattern}"
build = re.search(r"^  build:\n(.*)", workflow, re.M | re.S).group(1)
assert re.search(r"^    needs: \[.*\bdeb\b.*\]$", build, re.M)
assert 'pattern: "*-deb"\n          merge-multiple: true\n          path: dist\n' in build
assert "run: make iso VESPER_DEBS=dist\n" in build
check = re.search(r"^  check:\n(.*?)^  \S", workflow, re.M | re.S).group(1)
assert "fetch-depth: 0 " in check and 'run: sh tools/build/deb-version.sh "$BASE" ||' in check
assert "BASE: ${{ github.ref == 'refs/heads/main' && github.event.before || 'origin/main' }}\n" in check
# make lint reads the packages' scripts too.
lint = subprocess.run(["make", "-n", "lint"], text=True, capture_output=True, check=True).stdout
shipped = [file for top in ("usr", "etc", "data") for file in Path("src").glob(f"*/{top}/**/*")
           if file.is_file() and file.read_bytes()[:10] == b"#!/bin/sh\n"]
assert shipped, "no scripts in the packages"
for script in [*Path("src").glob("*/*.sh"), *Path("src").glob("*/debian/post*"), *shipped]:
    # The shell expands the patterns: "*" there never goes into a folder.
    assert any(len(script.parts) == word.count("/") + 1 and script.match(word) for word in lint.split()), f"make lint leaves out {script}"

# The image checks that each is installed, unchanged.
hook = Path("config/hooks/live/0970-vesper-packages.hook.chroot").read_text()
listed = re.search(r"^packages=\$\{VESPER_PACKAGES:-(.*)\}$", hook, re.M).group(1).split()
assert sorted(listed) == packages, f"the 0970 hook checks {listed}"
PY
echo 'PASS: package files, Makefile and CI agree'

# vesper-theme's source package holds what makes its files, and only what git tracks.
theme=$work/theme
mkdir "$theme"
outside=$(sh tools/build/build-deb.sh outside vesper-theme)
# shellcheck disable=SC2086 # one word per path
tar -cf - $outside src/vesper-theme tools/build/build-deb.sh | tar -xf - -C "$theme"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
git -C "$theme" init -q
printf '*.log\n*.heic\n' >"$theme/.gitignore"
git -C "$theme" add -A
deb() { sh "$theme/tools/build/build-deb.sh" "$1" vesper-theme "$work/out" >"$work/log" 2>&1; }
deb files || { cat "$work/log" >&2; fail "build-deb.sh files vesper-theme"; }
for want in LICENSE design/tokens.json default-wallpapers/README.md src/vesper-theme/debian/rules \
    src/vesper-theme/usr/share/wallpapers/Vesper/metadata.json; do
    grep -Fqx "$want" "$work/out/vesper-theme.files" || fail "vesper-theme's source package leaves out $want"
done
picture() { # FILE [hidden]: a 1x1 PNG, with a comment in it if asked
    python3 -I - "$@" <<'PY'
import struct, sys, zlib
chunk = lambda name, body: struct.pack(">I", len(body)) + name + body + struct.pack(">I", zlib.crc32(name + body))
data = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 0, 0, 0, 0))
data += chunk(b"tEXt", b"Author\0Somebody") if "hidden" in sys.argv else b""
open(sys.argv[1], "wb").write(data + chunk(b"IDAT", zlib.compress(b"\0\0")) + chunk(b"IEND", b""))
PY
}
lake="$theme/default-wallpapers/misty lake.png"
picture "$lake"
if deb files; then fail "a picture git doesn't know: must stop, not be left out in silence"; fi
grep -Fqx '    git add "default-wallpapers/misty lake.png"' "$work/log" || { cat "$work/log" >&2; fail "must show the command to run"; }
(cd "$theme" && eval "$(grep 'git add' "$work/log")") || fail "the command it shows doesn't work"
deb files || { cat "$work/log" >&2; fail "a picture that was added"; }
grep -Fqx 'default-wallpapers/misty lake.png' "$work/out/vesper-theme.files" || fail "an added picture is left out"
# Deleted, or swapped for another kind of file, without telling git.
mv "$lake" "$work/lake.png"
picture "$theme/default-wallpapers/pond.png" && git -C "$theme" add default-wallpapers/pond.png
deb files || { cat "$work/log" >&2; fail "a deleted picture"; }
grep -Fq 'misty lake.png was deleted' "$work/log" || fail "must say that the deleted picture is left out"
if grep -F lake "$work/out/vesper-theme.files"; then fail "lists a deleted picture"; fi
git -C "$theme" rm -q --cached "default-wallpapers/misty lake.png" default-wallpapers/pond.png
rm "$theme/default-wallpapers/pond.png"
# What is wrong with a picture comes before the advice to add it: it may hold a place and time.
picture "$lake" hidden
if deb files; then fail "a picture with hidden data: must stop"; fi
grep -q 'misty lake.png holds hidden data' "$work/log" || fail "must say what is wrong with the picture"
if grep -q 'git add' "$work/log"; then fail "must not advise to add a picture with hidden data"; fi
rm "$lake"
# design/ as a link to a folder elsewhere: not followed, whatever git knows of it, and never
# left out without a word.
refuses() { # STEP WHAT MESSAGE
    if deb "$1"; then fail "build-deb.sh $1 accepts $2"; fi
    grep -Fq "$3" "$work/log" || { cat "$work/log" >&2; fail "build-deb.sh $1: wrong message for $2"; }
}
deb files || { cat "$work/log" >&2; fail "build-deb.sh files, before design/ becomes a link"; }
mv "$theme/design" "$work/design"
ln -s "$work/design" "$theme/design"
refuses fetch "design/, a link since files ran" "design is a symbolic link"
refuses files "a linked design/" "design is a symbolic link"
git -C "$theme" add -A
refuses files "a linked design/ that git tracks" "design is a symbolic link"
rm "$theme/design"
git -C "$theme" add -A
refuses files "a source without design/" "design/tokens.json is missing"
mv "$work/design" "$theme/design"
git -C "$theme" add -A
mv "$theme/design/tokens.json" "$work/tokens.json"
refuses files "a deleted design/tokens.json" "design/tokens.json is missing"
mv "$work/tokens.json" "$theme/design/"
git -C "$theme" rm -q -f --cached design/tokens.json
echo tokens.json >>"$theme/.gitignore"
refuses files "a design/tokens.json that git ignores" "git tracks nothing of design/tokens.json"
printf '*.log\n*.heic\n' >"$theme/.gitignore"
git -C "$theme" add -A
mv "$theme/.git" "$work/theme.git"
mv "$theme/design" "$work/design"
ln -s "$work/design" "$theme/design"
refuses files "a linked design/ in an unpacked archive" "design is a symbolic link"
rm "$theme/design"
mv "$work/design" "$theme/design"
deb files || { cat "$work/log" >&2; fail "build-deb.sh files in an unpacked archive"; }
mv "$work/theme.git" "$theme/.git"
# What goes into the .orig, with stand-ins: only the list of files is of interest.
mkdir "$work/fakes"
real_tar=$(command -v tar)
cat >"$work/fakes/tar" <<FAKE
#!/bin/sh
for last; do :; done
exec "$real_tar" -C "\$2" -cf "\$2/pack.tar" "\$last"
FAKE
printf '#!/bin/sh\ncat\n' >"$work/fakes/xz"
chmod +x "$work/fakes/"*
deb files || fail "build-deb.sh files again"
(PATH="$work/fakes:$PATH" && export PATH && deb fetch) || { cat "$work/log" >&2; fail "build-deb.sh fetch vesper-theme"; }
tar -tf "$work/out/vesper-theme_"*.orig.tar.xz | sed -e '/\/$/d' -e 's|^[^/]*/||' | LC_ALL=C sort >"$work/orig"
sed -e '/^src\/vesper-theme\/debian\//d' -e 's|^src/vesper-theme/||' "$work/out/vesper-theme.files" |
    LC_ALL=C sort | diff - "$work/orig" || fail "what the .orig holds"
# debian/rules checks that this source makes the files in usr/: each kind, changed, stops it.
mkdir "$work/source"
tar -C "$work/source" -xf "$work/out/vesper-theme_"*.orig.tar.xz
built=$(echo "$work/source"/*)
cp -R src/vesper-theme/debian "$built/"
rules() { (cd "$built" && make -f debian/rules override_dh_auto_build) >"$work/log" 2>&1; }
rules || { cat "$work/log" >&2; fail "debian/rules: the files in usr/ aren't the ones the source makes"; }
for file in color-schemes/VesperDarkBlue.colors plasma/desktoptheme/Vesper/plasmarc \
    plasma/look-and-feel/org.vesper.desktop/contents/defaults wallpapers/Vesper/metadata.json; do
    cp "$built/usr/share/$file" "$work/kept"
    echo changed >>"$built/usr/share/$file"
    if rules; then fail "debian/rules accepts a $file that the source doesn't make"; fi
    cp "$work/kept" "$built/usr/share/$file"
done
rules || fail "debian/rules, after putting the files back"
echo 'PASS: the theme package'\''s source'

# calamares: Debian's archive as it is, by its checksum, becomes the .orig.
cala=$work/cala
mkdir -p "$cala/tools/build" "$cala/src" "$work/net"
cp -R src/calamares "$cala/src/"
cp tools/build/build-deb.sh tools/build/fetch-calamares.sh "$cala/tools/build/"
printf '#!/bin/sh\nfor last; do :; done\necho "$last" >>"$ASKED"\nwhile [ "$1" != -o ]; do shift; done\necho archive >"$2"\nexit "$CURL_STATUS"\n' >"$work/net/curl"
command -v sha256sum >/dev/null 2>&1 || printf '#!/bin/sh\nshasum -a 256 "$@"\n' >"$work/net/sha256sum"
chmod +x "$work/net/"*
fetch() { env PATH="$work/net:$PATH" ASKED="$work/asked" CURL_STATUS=0 "$@" sh "$cala/tools/build/build-deb.sh" fetch calamares "$work/caladist" >"$work/log" 2>&1; }
orig=$work/caladist/calamares_$(sed -n 's/^TAG=//p' tools/build/fetch-calamares.sh).orig.tar.gz
if fetch; then fail 'fetch-calamares.sh takes other bytes than the pinned ones'; fi
grep -q 'has SHA-256 .* expected' "$work/log" && [ -z "$(ls "$work/caladist")" ] || { cat "$work/log" >&2; fail 'fetch-calamares.sh: wrong bytes'; }
[ "$(cat "$work/asked")" = "https://deb.debian.org/debian/pool/main/c/calamares/${orig##*/}" ] || fail "fetch-calamares.sh asked for $(cat "$work/asked")"
sum=$(echo archive | PATH="$work/net:$PATH" sha256sum | cut -d ' ' -f 1)
sed "s/^SHA256=.*/SHA256=$sum/" tools/build/fetch-calamares.sh >"$cala/tools/build/fetch-calamares.sh"
if fetch CURL_STATUS=7; then fail 'fetch-calamares.sh goes on after a failed download'; fi
fetch || { cat "$work/log" >&2; fail 'build-deb.sh fetch calamares'; }
[ "$(cat "$orig")" = archive ] || fail "calamares' .orig isn't the archive as it is"
: >"$work/asked"
fetch && [ ! -s "$work/asked" ] || fail 'fetch-calamares.sh downloads an archive that is there'
sed 's/^TAG=.*/TAG=9.9/' tools/build/fetch-calamares.sh >"$cala/tools/build/fetch-calamares.sh"
if fetch; then fail 'accepts a new pin of calamares under the old version'; fi
grep -q "tools/build/fetch-calamares.sh '9.9'" "$work/log" || fail 'a new pin of calamares: wrong message'
echo "PASS: calamares' archive"

# tools/build/new-version.sh, on the copy.
cp tools/build/new-version.sh "$theme/tools/build/"
changelog=$theme/src/vesper-theme/debian/changelog
printf 'vesper-theme (0.3.9-2+deb13) trixie; urgency=medium\n\n  * x\n\n -- Vesper <vesper@example.invalid>  Wed, 23 Dec 2026 00:00:00 +0000\n' >"$changelog"
cp "$changelog" "$work/before"
version() { sh "$theme/tools/build/new-version.sh" "$@" >"$work/log" 2>&1; }
version vesper-theme "New default wallpapers: the lake at dawn and the same lake at night, seen from the hut & the \\ 100% bridge" ||
    { cat "$work/log" >&2; fail "new-version.sh"; }
grep -q '0\.3\.10-1+deb13' "$work/log" || fail "new-version.sh must name the new version"
python3 -I - "$changelog" "$work/before" <<'PY' || fail "the entry new-version.sh writes"
import re, sys
from email.utils import parsedate_to_datetime
new, before = (open(path).read() for path in sys.argv[1:])
assert new.endswith("\n\n" + before), new
entry = new[:-len(before)]
match = re.fullmatch(r"vesper-theme \(0\.3\.10-1\+deb13\) trixie; urgency=medium\n\n  \* (\S.*\n(?:    \S.*\n)*)\n"
                     r" -- Vesper <vesper@example\.invalid>  (\w{3}, \d\d \w{3} \d{4} \d\d:\d\d:\d\d \+0000)\n\n", entry)
assert match, entry
assert " ".join(match[1].split()) == ("New default wallpapers: the lake at dawn and the same lake at night, "
                                      "seen from the hut & the \\ 100% bridge"), match[1]
assert max(map(len, entry.splitlines())) <= 80 and not re.search(r" $", entry, re.M), entry
parsedate_to_datetime(match[2])
PY
if command -v dpkg-parsechangelog >/dev/null 2>&1; then
    [ "$(dpkg-parsechangelog -l "$changelog" -S Version 2>&1)" = '0.3.10-1+deb13' ] || fail "dpkg can't read the entry"
fi
cp "$changelog" "$work/before"
for case in 'nothing-here|text' 'vesper-theme| ' '|text'; do
    if version "${case%|*}" "${case#*|}"; then fail "new-version.sh accepted '$case'"; fi
done
if version vesper-theme; then fail "new-version.sh accepted a missing text"; fi
cmp -s "$changelog" "$work/before" || fail "new-version.sh changed the file and failed"
for package in vesper-search vesper-icons-fluent calamares; do
    mkdir -p "$theme/src/$package/debian"
    cp "src/$package/debian/changelog" "$theme/src/$package/debian/"
    if version $package text; then fail "new-version.sh accepted $package, whose version is elsewhere too"; fi
    cmp -s "src/$package/debian/changelog" "$theme/src/$package/debian/changelog" || fail "new-version.sh changed $package"
done
sed '1s/0\.3\.10-1/0.4.0~rc1-1/' "$work/before" >"$changelog"
if version vesper-theme text; then fail "new-version.sh accepted a pre-release"; fi
echo 'PASS: new-version.sh'

# tools/build/stage-debs.sh in a small tree.
tree=$work/tree
debs=$work/debs
mkdir -p "$tree/tools/build" "$debs" "$tree/config/packages.chroot"
cp tools/build/stage-debs.sh "$tree/tools/build/"
for package in vesper-a vesper-b; do
    mkdir -p "$tree/src/$package/debian"
    printf '%s (2.0-1+deb13) trixie; urgency=medium\n\n  * x\n\n%s (1.0-1+deb13) trixie; urgency=medium\n' \
        "$package" "$package" >"$tree/src/$package/debian/changelog"
done
staged() { (cd "$tree/config/packages.chroot" && ls); }
stage() { sh "$tree/tools/build/stage-debs.sh" "$debs" >"$work/log" 2>&1; }
stage_refuses() {
    if stage; then fail "stage-debs accepted $1"; fi
    grep -Fq "$2" "$work/log" || { cat "$work/log" >&2; fail "stage-debs: wrong message for $1"; }
}
echo a >"$debs/vesper-a_2.0-1+deb13_amd64.deb"
echo old >"$debs/vesper-a_1.0-1+deb13_amd64.deb"
echo symbols >"$debs/vesper-a-dbgsym_2.0-1+deb13_amd64.deb"
echo old >"$debs/vesper-b_1.0-1+deb13_all.deb"
echo older >"$tree/config/packages.chroot/vesper-a_0.9-1+deb13_amd64.deb"
echo own >"$tree/config/packages.chroot/other_1_amd64.deb"
echo older >"$tree/config/packages.chroot/calamares_1.0-1+deb13_amd64.deb"
# What builds before the icon package left in the folder that is copied into the image.
left=$tree/config/includes.chroot/usr/src/vesper
mkdir -p "$left/wallpapers/Vesper"
touch "$left/fluent-icon-theme.tar.gz" "$left/fluent-icon-theme.sha256" "$left/own"
stage_refuses "an older package" "0 .debs of vesper-b 2.0-1+deb13"
echo b >"$debs/vesper-b_2.0-1+deb13_all.deb"
stage || { cat "$work/log" >&2; fail stage-debs; }
[ "$(ls "$left")" = own ] || fail "stage-debs must remove the old icon archive, and only that: $(ls "$left")"
[ "$(staged | tr '\n' ' ')" = 'other_1_amd64.deb vesper-a_2.0-1+deb13_amd64.deb vesper-b_2.0-1+deb13_all.deb ' ] ||
    fail "staged: $(staged)"
# The folder they go to, as the one they come from: the last build's packages again.
again() { sh "$tree/tools/build/stage-debs.sh" "$tree/config/packages.chroot" >"$work/log" 2>&1; }
echo older >"$tree/config/packages.chroot/vesper-a_0.9-1+deb13_amd64.deb"
again || { cat "$work/log" >&2; fail "stage-debs deleted the packages it was given"; }
[ "$(staged | tr '\n' ' ')" = 'other_1_amd64.deb vesper-a_2.0-1+deb13_amd64.deb vesper-b_2.0-1+deb13_all.deb ' ] &&
    [ "$(cat "$tree/config/packages.chroot/"vesper-?_2*)" = "a
b" ] || fail "staged again: $(staged)"
mv "$tree/config/packages.chroot/vesper-b_2.0-1+deb13_all.deb" "$work/"
if again; then fail "stage-debs accepted a folder without vesper-b"; fi
[ -f "$tree/config/packages.chroot/vesper-a_2.0-1+deb13_amd64.deb" ] ||
    fail "stage-debs deleted a package it was given, and then stopped"
echo b >"$debs/vesper-b_2.0-1+deb13_amd64.deb"
stage_refuses "two of a package" "2 .debs of vesper-b"
if sh "$tree/tools/build/stage-debs.sh" "$work/nowhere" >/dev/null 2>&1; then fail "stage-debs accepted a missing folder"; fi
echo 'PASS: stage-debs.sh'

# The 0970 hook, with stand-ins for dpkg on an image with every package in it.
mkdir "$work/bin"
cat >"$work/bin/dpkg-query" <<'FAKE'
#!/bin/sh
for last; do :; done
[ "$last" != "$MISSING" ] || { echo "no packages found" >&2; exit 1; }
case "$*" in
*Version*) if [ "$last" = "$NEWER" ]; then printf 1+deb13u1; else printf 1; fi ;;
*) printf installed ;;
esac
FAKE
cat >"$work/bin/dpkg" <<'FAKE'
#!/bin/sh
[ "$1" = --verify ] || exit 2
[ "$2" != "$CHANGED" ] || { echo "??5?????? /usr/share/x"; exit "$STATUS"; }
[ "$2" != "$BROKEN" ] || exit 2
FAKE
cat >"$work/bin/dpkg-deb" <<'FAKE'
#!/bin/sh
[ "$1 $3" != '-f Version' ] || { echo 1; exit; }
[ "$1" = -x ] || exit 2
cp -R "$(cat "$2")" "$3"
FAKE
chmod +x "$work/bin/"*
image=$work/image
mkdir -p "$image/packages" "$work/payload"
for package in src/*/debian; do
    package=${package#src/}
    package=${package%/debian}
    payload=$work/payload/$package/usr/share/$package
    mkdir -p "$payload/real folder"
    echo icon >"$payload/real folder/icon"
    ln -s "real folder" "$payload/linked"
    ln -s icon "$payload/real folder/other name"
    mkdir -p "$work/payload/$package/usr/bin"
    echo command >"$work/payload/$package/usr/bin/$package-two"
    echo "$work/payload/$package" >"$image/packages/${package}_1_all.deb"
    cp -R "$work/payload/$package/." "$image/"
done
mkdir -p "$image/usr/local/bin"
for theme in Fluent Fluent-dark Fluent-light; do
    mkdir -p "$image/usr/share/icons/$theme"
    touch -t 202601010000 "$image/usr/share/icons/$theme"
    echo index >"$work/index"
    cp "$work/index" "$image/usr/share/icons/$theme/icon-theme.cache"
    touch -t 202601010000 "$image/usr/share/icons/$theme"
done
hook() { env PATH="$work/bin:$PATH" VESPER_ROOT="$image" MISSING= NEWER= CHANGED= BROKEN= STATUS=0 "$@" \
    sh config/hooks/live/0970-vesper-packages.hook.chroot >"$work/log" 2>&1; }
hook || { cat "$work/log" >&2; fail "the hook refuses a good image"; }
notices() { # WHAT MESSAGE
    if hook; then fail "the hook accepts $1"; fi
    grep -Fq "$2" "$work/log" || { cat "$work/log" >&2; fail "the hook: wrong message for $1"; }
}
for package in src/*/debian; do
    package=${package#src/}
    package=${package%/debian}
    if hook MISSING="$package"; then fail "the hook accepts an image without $package"; fi
    if hook NEWER="$package"; then fail "the hook accepts another version of $package"; fi
    grep -Fq "$package 1+deb13u1 is installed, not the one of" "$work/log" || fail "the hook: wrong message for another version"
    for status in 0 1; do
        if hook CHANGED="$package" STATUS=$status; then fail "the hook accepts a changed file of $package"; fi
        grep -Fq /usr/share/x "$work/log" || fail "the hook doesn't name the changed file"
    done
    if hook BROKEN="$package"; then fail "the hook accepts a failing dpkg"; fi

    # Links and folders, which dpkg --verify doesn't look at.
    there=$image/usr/share/$package
    ln -sfn elsewhere "$there/real folder/other name"
    notices "a link of $package to another file" elsewhere
    rm "$there/real folder/other name" && echo file >"$there/real folder/other name"
    notices "a file in place of a link of $package" "/usr/share/$package/real folder/other name is not a link now"
    rm "$there/real folder/other name"
    notices "a missing link of $package" "is not a link now"
    ln -s icon "$there/real folder/other name"
    rm "$there/linked" && mkdir "$there/linked"
    notices "a folder in place of a link of $package" "/usr/share/$package/linked is not a link now"
    rmdir "$there/linked" && ln -s "real folder" "$there/linked"
    mv "$there/real folder" "$there/moved" && ln -s moved "$there/real folder"
    notices "a link in place of a folder of $package" "/usr/share/$package/real folder is not a folder now"
    rm "$there/real folder" && mv "$there/moved" "$there/real folder"
    mv "$image/packages/${package}_1_all.deb" "$work/kept.deb"
    notices "an image without the .deb of $package to compare with" "doesn't hold one .deb of $package"
    mv "$work/kept.deb" "$image/packages/${package}_1_all.deb"
    hook || { cat "$work/log" >&2; fail "the hook, everything of $package put back"; }

    echo old >"$image/usr/local/bin/$package-two"
    notices "another $package-two in /usr/local/bin" "$image/usr/local/bin/$package-two hides"
    rm "$image/usr/local/bin/$package-two"
done
# 0410: apt must see calamares as something another package needs, not as wanted by name.
cat >"$work/bin/apt-mark" <<'FAKE'
#!/bin/sh
case "$*" in
'auto calamares') [ -z "$REFUSE" ] || exit 100; [ -n "$DEAF" ] || echo calamares >"$MARKS"; echo 'calamares set to automatically installed.' ;;
'showauto calamares') cat "$MARKS" ;;
*) exit 2 ;;
esac
FAKE
chmod +x "$work/bin/apt-mark"
marks() { : >"$work/marks"; env PATH="$work/bin:$PATH" MARKS="$work/marks" REFUSE= DEAF= "$@" sh config/hooks/live/0410-calamares.hook.chroot >"$work/log" 2>&1; }
marks || { cat "$work/log" >&2; fail '0410-calamares'; }
if marks REFUSE=yes; then fail '0410 goes on when apt-mark fails'; fi
if marks DEAF=yes; then fail '0410 does not look whether the mark is there'; fi
grep -q 'would stay on installed systems' "$work/log" || fail '0410: wrong message'

# live-build deletes every index after the packages are installed: 0960 makes them again, for
# themes only, and before the check above looks at them.
[ -f config/hooks/live/0960-icon-index.hook.chroot ] || fail "no hook makes the icon index again"
mkdir -p "$work/tool" "$image/usr/share/icons/not a theme"
cat >"$work/tool/update-icon-caches" <<'SH'
#!/bin/sh
[ $# = 1 ] && echo index >"$1/icon-theme.cache"
SH
chmod +x "$work/tool/update-icon-caches"
for theme in Fluent Fluent-dark Fluent-light; do echo '[Icon Theme]' >"$image/usr/share/icons/$theme/index.theme"; done
rm -f "$image"/usr/share/icons/*/icon-theme.cache
notices "an image whose indexes live-build deleted" "no up-to-date icon index"
remake() { env PATH="$1" VESPER_ROOT="$image" /bin/sh config/hooks/live/0960-icon-index.hook.chroot >"$work/log" 2>&1; }
for run in first second; do
    remake "$work/tool:$PATH" || { cat "$work/log" >&2; fail "making the icon index, $run time"; }
    # The real tool gives the folder the index's time; the stand-in's write order can't.
    for theme in Fluent Fluent-dark Fluent-light; do touch -t 202601010000 "$image/usr/share/icons/$theme"; done
    hook || { cat "$work/log" >&2; fail "the hook refuses the indexes made again"; }
done
[ ! -e "$image/usr/share/icons/not a theme/icon-theme.cache" ] || fail "an index in a folder that is no theme"
mkdir -p "$work/empty"
if remake "$work/empty"; then fail "0960 passes without the tool that makes the index"; fi
mv "$image/usr/share/icons/Fluent-dark/icon-theme.cache" "$work/kept"
notices "icons without GTK's index" "in $image/usr/share/icons/Fluent-dark"
touch -t 202501010000 "$work/kept"
mv "$work/kept" "$image/usr/share/icons/Fluent-dark/icon-theme.cache"
notices "an index older than its icons" "in $image/usr/share/icons/Fluent-dark"
# As GTK does, it looks at the folder's time only: not older is enough, whatever is inside.
dark=$image/usr/share/icons/Fluent-dark
echo icon >"$dark/new icon"
touch -t 202501010000 "$dark"
hook || { cat "$work/log" >&2; fail "the hook refuses an index as old as its folder"; }
: >"$dark/icon-theme.cache"
touch -t 202501010000 "$dark"
notices "an empty index" "in $dark"
echo 'PASS: the image check'
