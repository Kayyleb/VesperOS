# Written by Codex, reviewed by Claude.
# shellcheck shell=sh
set -eu

cd "$(dirname "$0")/.."
repo=$PWD
fetch=$repo/tools/fetch-fluent.sh
hook=$repo/config/hooks/live/0155-icons.hook.chroot
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d ' ' -f 1
    else
        shasum -a 256 "$1" | cut -d ' ' -f 1
    fi
}

cd "$work"
mkdir bin cached-bin
printf '%s\n' 'fixture archive bytes' > archive
fixture_sha=$(sha256 archive)
pinned_sha=$(sed -n 's/^SHA256=//p' "$fetch")
commit=$(sed -n 's/^COMMIT=//p' "$fetch")
printf '%s\n' "$pinned_sha" | grep -Eq '^[0-9a-f]{64}$' || fail 'expected a pinned SHA-256'
printf '%s\n' "$commit" | grep -Eq '^[0-9a-f]{40}$' || fail 'expected a pinned commit'
[ "$fixture_sha" != "$pinned_sha" ] || fail 'fixture must differ from the pinned archive'
url=https://codeload.github.com/vinceliuice/Fluent-icon-theme/tar.gz/$commit
sed "s/^SHA256=.*/SHA256=$fixture_sha/" "$fetch" > fetch-fixture.sh

cat > bin/curl <<'SH'
#!/bin/sh
set -eu
printf '%s\n' "$@" >> "$CURL_ARGS"
while [ "$#" -gt 0 ]; do
    if [ "$1" = -o ]; then
        cat "$CURL_BYTES" > "$2"
        exit "$CURL_STATUS"
    fi
    shift
done
exit 2
SH
chmod +x bin/curl
PATH=$work/bin:$PATH
export PATH
export CURL_BYTES="$work/archive"

setup_fetch() {
    mkdir "$1"
    dest=$work/$1/output/requested.tar.gz
    sidecar=$(dirname "$dest")/fluent-icon-theme.sha256
    CURL_ARGS=$work/$1/curl.args
    CURL_STATUS=0
    stderr=$work/$1/stderr
    export CURL_ARGS CURL_STATUS
}

check_download() {
    [ -f "$CURL_ARGS" ] || fail "$1 did not call curl"
    awk -v url="$url" -v target="$dest.part" '
        $0 == url { urls++ }
        previous == "-o" && $0 == target { outputs++ }
        { previous = $0 }
        END { exit !(urls == 1 && outputs == 1) }
    ' "$CURL_ARGS" || fail "$1 must download the pinned URL to the requested .part file"
}

check_install() {
    cmp -s archive "$dest" || fail "$1 did not install the downloaded bytes"
    cmp -s fixture.sha256 "$sidecar" || fail "$1 did not write the correct SHA-256 sidecar"
    check_no_parts "$1"
}

check_no_parts() {
    parts=$(find "$(dirname "$dest")" -name '*.part' -print) || fail "$1 could not check for .part files"
    [ -z "$parts" ] || fail "$1 left a .part file behind"
}

printf '%s\n' "$fixture_sha" > fixture.sha256
printf '%s\n' "$pinned_sha" > pinned.sha256
setup_fetch success
sh "$work/fetch-fixture.sh" "$dest" || fail 'matching download failed'
check_download 'matching download'
check_install 'matching download'
echo 'PASS: matching download installs the pinned URL and writes its checksum'

setup_fetch mismatch
if sh "$fetch" "$dest" 2>"$stderr"; then
    fail 'hash mismatch succeeded'
fi
check_download 'mismatched download'
[ ! -e "$dest" ] || fail 'hash mismatch left a destination file'
[ ! -e "$sidecar" ] || fail 'hash mismatch wrote a SHA-256 sidecar'
check_no_parts 'hash mismatch'
grep -Fq "expected $pinned_sha" "$stderr" || fail 'hash mismatch omitted the expected hash'
echo 'PASS: real pin rejects and cleans up mismatched bytes and reports the expected hash'

# Simulate an existing archive with the real pin without stubbing the download checks.
cat > cached-bin/sha256sum <<'SH'
#!/bin/sh
set -eu
[ "$1" = "$CACHED_DEST" ] && cmp -s "$CURL_BYTES" "$1" || exit 1
printf '%s  %s\n' "$CACHED_SHA" "$1"
SH
chmod +x cached-bin/sha256sum
check_cache() {
    PATH="$work/cached-bin:$PATH" CACHED_DEST="$dest" CACHED_SHA="$pinned_sha" \
        sh "$fetch" "$dest" || fail "$1 was rejected"
    [ ! -e "$CURL_ARGS" ] || fail "$1 called curl"
    cmp -s archive "$dest" || fail "$1 was modified"
    cmp -s pinned.sha256 "$sidecar" || fail "$1 did not write the pinned SHA-256 sidecar"
    check_no_parts "$1"
}

setup_fetch cached
mkdir "$(dirname "$dest")"
cp archive "$dest"
check_cache 'matching cache'
echo 'PASS: a matching cache skips curl and writes the missing checksum'

setup_fetch stale-sidecar
mkdir "$(dirname "$dest")"
cp archive "$dest"
cp fixture.sha256 "$sidecar"
check_cache 'matching cache with a stale sidecar'
echo 'PASS: a matching cache skips curl and replaces a stale checksum'

setup_fetch stale
mkdir "$(dirname "$dest")"
printf '%s\n' 'stale cached bytes' > "$dest"
sh "$work/fetch-fixture.sh" "$dest" || fail 'stale cache replacement failed'
check_download 'stale cache'
check_install 'stale cache replacement'
echo 'PASS: a stale cache is downloaded again and replaced'

setup_fetch curl-failure
# The transfer can fail after writing every byte. A valid hash must not mask curl's exit.
CURL_STATUS=7
if sh "$work/fetch-fixture.sh" "$dest" 2>"$stderr"; then
    fail 'curl failure succeeded'
fi
check_download 'failed transfer'
[ ! -e "$dest" ] || fail 'curl failure left a destination file'
[ ! -e "$sidecar" ] || fail 'curl failure wrote a SHA-256 sidecar'
[ ! -e "$sidecar.part" ] || fail 'curl failure left a partial SHA-256 sidecar'
echo 'PASS: a failed transfer exits non-zero without publishing the archive or checksum'

# Inspect the chroot hook as text since it writes to absolute paths in the image.
sed 's/^[[:blank:]]*//' "$hook" > hook
awk '
    /^echo .*\| sha256sum -c( |$).*\|\|$/ &&
        index($0, "fluent-icon-theme.sha256") && index($0, "$archive") {
        if (getline > 0 && /^die /) verified = 1
    }
    /^tar -xzf / {
        if (!verified) exit 1
        if ($3 == "\"$archive\"" && $4 == "-C" && $5 == "/tmp/fluent-icon-theme") extracted = 1
    }
    /^bash \/tmp\/fluent-icon-theme\/install\.sh -d \/usr\/share\/icons$/ && extracted {
        installed = 1
    }
    END { if (!installed) exit 1 }
' hook || fail 'hook must verify the checksum before extracting and install to /usr/share/icons'

awk '
    /^[[:blank:]]*(#|$)/ { next }
    /\\$/ { sub(/\\$/, ""); continued = continued $0; next }
    { $0 = continued $0; continued = ""; last = $0 }
    /^if \[ -f "\$archive" \] \|\| / { in_install = 1 }
    /^fi$/ && in_install { in_install = 0; install_closed = 1 }
    /^broken=\$\(find \/usr\/share\/icons\/\.Fluent-base \/usr\/share\/icons\/\.Fluent-dark-base +\/usr\/share\/icons\/\.Fluent-light-base -xtype l( \| head -n [1-9][0-9]*)?\)$/ && install_closed {
        found_broken_check = 1
    }
    /^\[ -z "\$broken" \] \|\| die / && found_broken_check { checks_links = 1 }
    /^rm -rf / {
        for (i = 3; i <= NF; i++) {
            if ($i == "/usr/src/vesper") {
                removals++
                if (!install_closed || in_install || !checks_links) exit 1
            }
        }
    }
    END { if (removals != 1 || last != "rm -rf /usr/src/vesper" || continued != "") exit 1 }
' hook || fail 'hook must die on broken links under the three Fluent base dirs and remove /usr/src/vesper once, as its final command outside the install block'

sed -n '/^for theme in Fluent Fluent-light; do$/,/^done$/p' hook |
    grep -Fxq "sed -i 's/^Inherits=hicolor\$/Inherits=breeze,hicolor/' \"/usr/share/icons/\$theme/index.theme\"" ||
    fail 'Fluent and Fluent-light must inherit breeze,hicolor'
grep -Fxq "sed -i 's/^Inherits=hicolor\$/Inherits=breeze-dark,hicolor/' /usr/share/icons/Fluent-dark/index.theme" hook ||
    fail 'Fluent-dark must inherit breeze-dark,hicolor'
grep -Eq '^die\(\).*exit 1;' hook || fail 'hook die must exit non-zero'
sed -n '/^for theme in Fluent-light Fluent-dark; do$/,/^done$/p' hook |
    grep -Fxq '[ -f "/usr/share/icons/$theme/index.theme" ] || die "no /usr/share/icons/$theme"' ||
    fail 'hook must fail if Fluent-light or Fluent-dark is missing'
echo 'PASS: chroot hook verifies, installs, cleans up, and checks theme inheritance and presence'

awk '
    /^iso:/ { in_iso = 1; fetched = 0; next }
    /^[^[:space:]#]/ { in_iso = 0 }
    in_iso && /^\tsh tools\/fetch-fluent\.sh[[:blank:]]*$/ { fetched = 1 }
    in_iso && /^\tdocker run / { found = fetched; exit }
    END { exit !found }
' "$repo/Makefile" || fail 'iso recipe must fetch Fluent before docker run'
grep -Fxq '/config/includes.chroot/usr/src/vesper/' "$repo/.gitignore" ||
    fail '.gitignore must ignore the Fluent archive directory'

check_theme() {
    awk -v theme="$2" '
        /^\[/ { icons = ($0 == "[kdeglobals][Icons]") }
        icons && /^Theme=/ { found = ($0 == "Theme=" theme) }
        END { exit !found }
    ' "$1" || fail "generated icon theme must be $2"
}

look_and_feel=$repo/config/includes.chroot/usr/share/plasma/look-and-feel
check_theme "$look_and_feel/org.vesper.desktop.light/contents/defaults" Fluent-light
check_theme "$look_and_feel/org.vesper.desktop/contents/defaults" Fluent-dark
awk '
    $1 == "papirus-icon-theme" { found = 1 }
    END { exit found }
' "$repo"/config/package-lists/*.list.chroot || fail 'Papirus must be absent from the chroot package lists'
echo 'PASS: ISO fetch order, archive ignore rule, desktop defaults, and package lists'
