#!/bin/sh
# What Vesper's own Debian packages (src/*/debian) share: their files, how the Makefile, CI and
# the image build and install them, and tools/stage-debs.sh and the 0970 hook with stand-ins.
# Each package's real build, lintian, rebuild and installation run in CI's deb job
# (tests/packages/PACKAGE.sh).
set -eu
cd "$(dirname "$0")/.."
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
image = set(Path("tools/deb-build.Dockerfile").read_text().split())
# Upstream authors whose address is in their own notices, copied as they are.
UPSTREAM = {"vinceliuice@hotmail.com"}

for package in packages:
    debian = Path("src") / package / "debian"

    def read(name):
        return (debian / name).read_text(encoding="utf-8")

    def check(good, message):
        if not good:
            sys.exit(f"FAIL: {package}: {message}")

    # Versions only go up; the revision ends in +deb13.
    entries = re.findall(rf"^{package} \((\S+)\) (\S+); urgency=\w+$", read("changelog"), re.M)
    check(entries and len(entries) == read("changelog").count(f"{package} ("), "a malformed changelog entry")
    keys = []
    for version, suite in entries:
        match = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)(?:~([a-z]+)\.?(\d+))?-([1-9]\d*)\+deb13", version)
        check(match, f"version {version}: want X.Y.Z-N+deb13 or X.Y.Z~rcN-N+deb13")
        check(suite == "trixie", f"suite {suite}")
        numbers = [int(match[n]) for n in (1, 2, 3)]
        keys.append((*numbers, match[4] or "~", int(match[5] or 0), int(match[6])))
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

    # Not /usr/local, and nothing in /etc that dpkg would ask about, but for GRUB, which reads
    # its settings nowhere else.
    for name in ("install", "links", "dirs"):
        if (debian / name).exists():
            check(not re.search(r"(^|\s)/?(etc|usr/local)\b", read(name), re.M) or package == "vesper-branding",
                  f"debian/{name}: only /usr")
    etc = [str(p.relative_to(debian.parent)) for p in debian.parent.glob("etc/**/*") if p.is_file()]
    check(etc == (["etc/default/grub.d/vesper.cfg"] if package == "vesper-branding" else []), f"files in /etc: {etc}")
    for script in ("preinst", "postinst", "prerm", "postrm"):
        if (debian / script).exists():
            check(re.search(r"^set -e$", read(script), re.M) and read(script).endswith("\n#DEBHELPER#\n"),
                  f"debian/{script}: must stop at an error and have debhelper's part")

    # Its source holds the scripts that make its files, with everything those import.
    outside = subprocess.run(["sh", "tools/build-deb.sh", "outside", package], text=True,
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

    # Every QML module it imports is one it depends on. Debian names their packages after them;
    # Plasma's own are in plasma-workspace. Another package may bring one today and not tomorrow.
    depends = re.search(r"^Depends:\n((?: .*\n)+)", re.sub(r"^#.*\n", "", control, flags=re.M), re.M).group(1)
    depends = {item.split()[0] for item in depends.split(",") if item.strip()}
    for source in debian.parent.glob("usr/**/*.qml"):
        for module in re.findall(r"^\s*import\s+([A-Za-z][\w.]*)", source.read_text(encoding="utf-8"), re.M):
            needs = "qml6-module-" + module.lower().replace(".", "-")
            if module.startswith("org.kde.plasma.") and module != "org.kde.plasma.plasma5support":
                needs = "plasma-workspace"
            check(needs in depends, f"{source.name} imports {module}, but the package doesn't depend on {needs}")

    # The project's address only, never one of our people's.
    for path in debian.rglob("*"):
        if path.is_file() and not (package == "vesper-search" and path.name == "copyright"):
            mail = set(re.findall(r"[\w.+-]+@[\w-]+\.[\w.-]+", path.read_text(encoding="utf-8")))
            check(mail <= {"vesper@example.invalid"} | UPSTREAM, f"{path}: {mail}")
    check(re.findall(r"^Maintainer: (.*)$", control, re.M) == ["Vesper <vesper@example.invalid>"], "maintainer")

    # The container has what the build needs.
    builds = re.search(r"^Build-Depends:\n((?: .*\n)+)", control, re.M).group(1)
    builds = {re.match(r"[\w.+-]+", item.strip()).group() for item in builds.split(",") if item.strip()}
    builds = (builds - {"debhelper-compat"}) | {"debhelper", "build-essential", "lintian"}
    check(builds <= image, f"not in tools/deb-build.Dockerfile: {builds - image}")

    # Every patch is used and says what it is for.
    patches = debian / "patches"
    if patches.is_dir():
        series = read("patches/series").split()
        check(sorted(series) == sorted(p.name for p in patches.iterdir() if p.name != "series"), "patches/series")
        for name in series:
            check(read(f"patches/{name}").startswith("Description: "), f"{name} has no description")

    check(Path(f"tests/packages/{package}.sh").is_file(), "no installation test in tests/packages")

assert (made["vesper-theme"], made["vesper-branding"], made["vesper-launcher"]) == (5, 1, 1), made

# The Makefile: the file list is made on this computer; only fetching has the network.
def make(*args):
    return subprocess.run(["make", "-n", *args], text=True, capture_output=True, check=True).stdout


plan = make("deb", "deb-rebuild", "deb-copyright")
assert f"for p in {' '.join(packages)}; do" in plan, "make deb builds other packages than src/*/debian"
assert "rm -f dist/${p}_* dist/$p-dbgsym_*;" in plan, "old packages would stay"
assert plan.index("\tsh tools/build-deb.sh files $p dist;") < plan.index("build-deb.sh fetch $p dist")
assert '-e ORIG_DIR=""' in plan, "make deb ORIG_DIR=... would do nothing"
steps = {m.group(2): "--network none" in m.group(1)
         for m in re.finditer(r"^\s*docker run (.*) sh tools/build-deb.sh (\w+) \S+ dist;?", plan, re.M)}
assert steps == {"fetch": False, "build": True, "rebuild": True, "copyright": False}, steps
assert "for p in vesper-search; do" in make("deb", "PACKAGES=vesper-search")

# make iso builds them, or takes the ones it is given.
plan = make("iso")
assert 'sh tools/stage-debs.sh "dist"\n' in plan and "build-deb.sh build" in plan, plan
plan = make("iso", "VESPER_DEBS=elsewhere")
assert 'sh tools/stage-debs.sh "elsewhere"\n' in plan and "build-deb.sh" not in plan, plan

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
assert "fetch-depth: 0 " in check and "run: sh tools/deb-version.sh origin/main ||" in check

# The image checks that each is installed, unchanged.
hook = Path("config/hooks/live/0970-vesper-packages.hook.chroot").read_text()
listed = re.search(r"^for package in (.*); do$", hook, re.M).group(1).split()
assert sorted(listed) == packages, f"the 0970 hook checks {listed}"
PY
echo 'PASS: package files, Makefile and CI agree'

# vesper-theme's source package holds what makes its files, and only what git tracks.
theme=$work/theme
mkdir "$theme"
outside=$(sh tools/build-deb.sh outside vesper-theme)
# shellcheck disable=SC2086 # one word per path
tar -cf - $outside src/vesper-theme tools/build-deb.sh | tar -xf - -C "$theme"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
git -C "$theme" init -q
printf '*.log\n*.heic\n' >"$theme/.gitignore"
git -C "$theme" add -A
deb() { sh "$theme/tools/build-deb.sh" "$1" vesper-theme "$work/out" >"$work/log" 2>&1; }
deb files || { cat "$work/log" >&2; fail "build-deb.sh files vesper-theme"; }
for want in LICENSE design/tokens.json default-wallpapers/README.md src/vesper-theme/debian/rules \
    src/vesper-theme/usr/share/wallpapers/Vesper/metadata.json; do
    grep -Fqx "$want" "$work/out/vesper-theme.files" || fail "vesper-theme's source package leaves out $want"
done
echo picture >"$theme/default-wallpapers/light.png"
if deb files; then fail "a picture git doesn't track: must stop, not be left out in silence"; fi
grep -Fqx default-wallpapers/light.png "$work/log" || fail "must name the picture git doesn't track"
git -C "$theme" add -A
if deb files; then fail "a file that is no picture: must stop before the container starts"; fi
grep -q 'light.png: it is not a JPG or PNG' "$work/log" || fail "must say what is wrong with the picture"
rm "$theme/default-wallpapers/light.png"
git -C "$theme" add -A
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
echo 'PASS: the theme package'\''s source'

# tools/stage-debs.sh in a small tree.
tree=$work/tree
debs=$work/debs
mkdir -p "$tree/tools" "$debs" "$tree/config/packages.chroot"
cp tools/stage-debs.sh "$tree/tools/"
for package in vesper-a vesper-b; do
    mkdir -p "$tree/src/$package/debian"
    printf '%s (2.0-1+deb13) trixie; urgency=medium\n\n  * x\n\n%s (1.0-1+deb13) trixie; urgency=medium\n' \
        "$package" "$package" >"$tree/src/$package/debian/changelog"
done
staged() { (cd "$tree/config/packages.chroot" && ls); }
stage() { sh "$tree/tools/stage-debs.sh" "$debs" >"$work/log" 2>&1; }
refuses() {
    if stage; then fail "stage-debs accepted $1"; fi
    grep -Fq "$2" "$work/log" || { cat "$work/log" >&2; fail "stage-debs: wrong message for $1"; }
}
echo a >"$debs/vesper-a_2.0-1+deb13_amd64.deb"
echo old >"$debs/vesper-a_1.0-1+deb13_amd64.deb"
echo symbols >"$debs/vesper-a-dbgsym_2.0-1+deb13_amd64.deb"
echo old >"$debs/vesper-b_1.0-1+deb13_all.deb"
echo older >"$tree/config/packages.chroot/vesper-a_0.9-1+deb13_amd64.deb"
echo own >"$tree/config/packages.chroot/other_1_amd64.deb"
refuses "an older package" "0 .debs of vesper-b 2.0-1+deb13"
echo b >"$debs/vesper-b_2.0-1+deb13_all.deb"
stage || { cat "$work/log" >&2; fail stage-debs; }
[ "$(staged | tr '\n' ' ')" = 'other_1_amd64.deb vesper-a_2.0-1+deb13_amd64.deb vesper-b_2.0-1+deb13_all.deb ' ] ||
    fail "staged: $(staged)"
echo b >"$debs/vesper-b_2.0-1+deb13_amd64.deb"
refuses "two of a package" "2 .debs of vesper-b"
if sh "$tree/tools/stage-debs.sh" "$work/nowhere" >/dev/null 2>&1; then fail "stage-debs accepted a missing folder"; fi
echo 'PASS: stage-debs.sh'

# The 0970 hook, with a stand-in for dpkg.
mkdir "$work/bin"
cat >"$work/bin/dpkg-query" <<'FAKE'
#!/bin/sh
for last; do :; done
if [ "$1" = -L ]; then
    printf '/.\n/usr/bin\n/usr/bin/%s\n/usr/bin/%s-two\n/usr/share/x\n' "$last" "$last"
    exit
fi
[ "$last" != "$MISSING" ] || { echo "no packages found" >&2; exit 1; }
printf installed
FAKE
cat >"$work/bin/dpkg" <<'FAKE'
#!/bin/sh
[ "$1" = --verify ] || exit 2
[ "$2" != "$CHANGED" ] || { echo "??5?????? /usr/share/x"; exit "$STATUS"; }
[ "$2" != "$BROKEN" ] || exit 2
FAKE
chmod +x "$work/bin/"*
mkdir -p "$work/root/usr/local/bin"
hook() { env PATH="$work/bin:$PATH" VESPER_ROOT="$work/root" MISSING= CHANGED= BROKEN= STATUS=0 "$@" \
    sh config/hooks/live/0970-vesper-packages.hook.chroot >"$work/log" 2>&1; }
hook || { cat "$work/log" >&2; fail "the hook refuses a good image"; }
for package in src/*/debian; do
    package=${package#src/}
    package=${package%/debian}
    if hook MISSING="$package"; then fail "the hook accepts an image without $package"; fi
    for status in 0 1; do
        if hook CHANGED="$package" STATUS=$status; then fail "the hook accepts a changed file of $package"; fi
        grep -Fq /usr/share/x "$work/log" || fail "the hook doesn't name the changed file"
    done
    if hook BROKEN="$package"; then fail "the hook accepts a failing dpkg"; fi
    echo old >"$work/root/usr/local/bin/$package-two"
    if hook; then fail "the hook accepts another $package-two in /usr/local/bin"; fi
    grep -Fq "$work/root/usr/local/bin/$package-two hides" "$work/log" || fail "the hook doesn't name that command"
    rm "$work/root/usr/local/bin/$package-two"
done
echo 'PASS: the image check'
