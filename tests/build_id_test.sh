#!/bin/sh
# tools/build-id.sh in small git repositories of its own, and tests/boot/check-build-id.sh on
# made-up boot reports. Writes only to a temporary directory.
set -eu
cd "$(dirname "$0")/.."
repo=$PWD
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
failures=0
fail() {
	echo "FAIL: $*" >&2
	failures=$((failures + 1))
}
# No settings, hooks or signing from this computer, and no repository named by a git hook
# or `git rebase --exec` that runs the tests.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 HOME="$work"
export GIT_AUTHOR_NAME='Secret Person' GIT_AUTHOR_EMAIL=secret@example.invalid
export GIT_COMMITTER_NAME='Secret Person' GIT_COMMITTER_EMAIL=secret@example.invalid
# Late on the 14th in New York, the 15th in UTC.
export GIT_AUTHOR_DATE='2027-01-14T23:30:00-0500' GIT_COMMITTER_DATE='2027-01-14T23:30:00-0500'

image=config/includes.chroot/usr/share/vesper/image.json
checkout() { # NAME: a repository with the tool, the version and the .gitignore
	mkdir -p "$work/$1/tools" "$work/$1/config/hooks/live"
	cp tools/build-id.sh "$work/$1/tools/"
	cp config/hooks/live/0200-branding.hook.chroot "$work/$1/config/hooks/live/"
	cp .gitignore "$work/$1/"
}
get() { # DIRECTORY KEY
	python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$work/$1/$image" "$2"
}
make_id() { sh "$work/$1/tools/build-id.sh" >"$work/out" 2>&1 || fail "$1: $(cat "$work/out")"; }

checkout clean
git -C "$work/clean" init -q
git -C "$work/clean" add -A
git -C "$work/clean" commit -q -m one
commit=$(git -C "$work/clean" rev-parse HEAD)
version=$(sed -n 's/^VERSION_ID="\(.*\)"$/\1/p' config/hooks/live/0200-branding.hook.chroot)
want=$version-20270115-g$(printf '%s' "$commit" | cut -c1-12)
make_id clean
[ "$(get clean build_id)" = "$want" ] || fail "clean: $(get clean build_id), expected $want"
[ "$(get clean commit)" = "$commit" ] || fail 'clean: not the full commit'
[ "$(get clean version)" = "$version" ] && [ "$(get clean date)" = 20270115 ] || fail 'clean: version or date'
# Its own output must not make the next run dirty, nor must file modes.
branding=$work/clean/config/hooks/live/0200-branding.hook.chroot
chmod -x "$branding"
git -C "$work/clean" -c core.fileMode=true status --porcelain | grep -q branding || fail 'the mode change changed nothing'
make_id clean
[ "$(get clean build_id)" = "$want" ] || fail "second run: $(get clean build_id)"
# Nothing about the person, the computer or the folder.
if grep -qi -e secret -e "$(uname -n)" -e "$work" "$work/clean/$image"; then fail 'image.json says who or where'; fi

echo change >>"$work/clean/config/hooks/live/0200-branding.hook.chroot"
make_id clean
[ "$(get clean build_id)" = "$want-dirty" ] || fail "changed file: $(get clean build_id)"
git -C "$work/clean" checkout -q -- config
: >"$work/clean/config/new-file"
make_id clean
[ "$(get clean build_id)" = "$want-dirty" ] || fail "new file: $(get clean build_id)"

rm "$work/clean/config/new-file"
mkdir "$work/clean/config/new-dir"
: >"$work/clean/config/new-dir/file"
git -C "$work/clean" config status.showUntrackedFiles no
make_id clean
[ "$(get clean build_id)" = "$want-dirty" ] || fail "new file with git told to hide those: $(get clean build_id)"
git -C "$work/clean" config --unset status.showUntrackedFiles
rm -r "$work/clean/config/new-dir"

# What a build leaves behind (live-build 20250505, make iso) isn't a change.
leave() { # PATH...
	for path in "$@"; do
		mkdir -p "$work/clean/$(dirname "$path")"
		echo left >"$work/clean/$path"
	done
}
leave config/binary config/bootstrap config/chroot config/common config/source \
	config/package-lists/live.list.chroot config/packages.chroot/vesper-search_0.1_amd64.deb \
	config/includes.chroot/usr/src/vesper/fluent-icon-theme.tar.gz \
	config/includes.chroot/usr/src/vesper/fluent-icon-theme.sha256 \
	chroot.packages.install chroot.packages.live chroot.files binary.modified_timestamps \
	vesper-amd64.hybrid.iso vesper-amd64.contents vesper-amd64.files vesper-amd64.packages \
	test-7.iso build.log chroot/etc/passwd binary/live/x cache/x .build/config dist/vesper-search_0.1_amd64.deb
mkdir -p "$work/clean/config/hooks/normal" "$work/clean/local/bin"
for hook in normal/1000-create-mtab-symlink normal/9020-remove-man-cache live/0010-disable-kexec-tools \
	live/0050-disable-sysvinit-tmpfs; do
	ln -s "/usr/share/live/build/hooks/$hook.hook.chroot" "$work/clean/config/hooks/$hook.hook.chroot"
done
make_id clean
[ "$(get clean build_id)" = "$want" ] || fail "after a build: $(cat "$work/out")"

# Files git ignores that would go into the image all the same.
for stray in config/packages.chroot/other_1_amd64.deb config/includes.chroot/var/log/a.log \
	config/includes.chroot/usr/share/b.img config/includes.chroot/usr/src/vesper/more \
	config/includes.chroot/usr/share/__pycache__/c.pyc config/hooks/normal/5000-mine.hook.chroot \
	'config/includes.chroot/etc/two words.log'; do
	leave "$stray"
	make_id clean
	[ "$(get clean build_id)" = "$want-dirty" ] || fail "ignored but in the image, $stray: $(get clean build_id)"
	grep -qF "$stray" "$work/out" || fail "dirty without saying why: $(cat "$work/out")"
	rm "$work/clean/$stray"
done
make_id clean
[ "$(get clean build_id)" = "$want" ] || fail "strays removed: $(cat "$work/out")"

# Pictures the wallpaper script takes although git ignores them: another spelling of the
# extension (git on Linux tells .JPG from .jpg).
git -C "$work/clean" config core.ignoreCase false
for picture in light.JPG Dark.Jpeg 'two words.PNG'; do
	leave "default-wallpapers/$picture"
	[ -z "$(git -C "$work/clean" status --porcelain)" ] || fail "git doesn't ignore $picture, so this tests nothing"
	make_id clean
	[ "$(get clean build_id)" = "$want-dirty" ] || fail "ignored but a wallpaper, $picture: $(get clean build_id)"
	grep -qF "$picture" "$work/out" || fail "dirty without saying why: $(cat "$work/out")"
	rm "$work/clean/default-wallpapers/$picture"
done
leave default-wallpapers/.DS_Store
make_id clean
[ "$(get clean build_id)" = "$want" ] || fail "a hidden file the wallpaper script skips: $(cat "$work/out")"

# A second work tree, where .git is a file.
git -C "$work/clean" worktree add -q --detach "$work/tree"
make_id tree
[ "$(get tree build_id)" = "$want" ] || fail "worktree: $(get tree build_id)"
echo change >>"$work/tree/config/hooks/live/0200-branding.hook.chroot"
make_id tree
[ "$(get tree build_id)" = "$want-dirty" ] || fail "changed worktree: $(get tree build_id)"

# A git that can't answer stops the build with its own message, and leaves no old ID behind.
stops() { # WHAT MESSAGE [VARIABLE=VALUE...]
	what=$1 message=$2
	shift 2
	echo old >"$work/clean/$image"
	if env "$@" sh "$work/clean/tools/build-id.sh" >"$work/out" 2>&1; then fail "$what: accepted"; fi
	grep -Eq "$message" "$work/out" || fail "$what: no reason given: $(cat "$work/out")"
	[ ! -e "$work/clean/$image" ] || fail "$what: an ID was left behind"
}
stops "another owner's folder" 'dubious ownership' GIT_TEST_ASSUME_DIFFERENT_OWNER=1
mkdir "$work/no-git"
for tool in sh sed dirname rm mkdir mv cut; do ln -s "$(command -v "$tool")" "$work/no-git/$tool"; done
stops 'no git' 'git.*not found' PATH="$work/no-git"
cp "$work/clean/.git/index" "$work/index"
echo damaged >"$work/clean/.git/index"
stops 'a damaged index' 'index file' x=
cp "$work/index" "$work/clean/.git/index"
# Each question to git, failing alone.
mkdir "$work/bad-git"
cat >"$work/bad-git/git" <<FAKE
#!/bin/sh
case " \$* " in *" \$BROKEN "*) echo "fatal: made-up \$BROKEN" >&2; exit 128 ;; esac
exec "$(command -v git)" "\$@"
FAKE
chmod +x "$work/bad-git/git"
for command in rev-parse log status ls-files; do
	stops "a failing git $command" "^fatal: made-up $command" BROKEN="$command" PATH="$work/bad-git:$PATH"
done
make_id clean
[ "$(get clean build_id)" = "$want" ] || fail "repaired: $(cat "$work/out")"

# An unpacked archive, also inside someone else's repository.
checkout clean/config/archive
make_id clean/config/archive
[ "$(get clean/config/archive build_id)" = "$version-unknown" ] || fail "archive: $(get clean/config/archive build_id)"

checkout noversion
sed 's/^VERSION_ID=.*/VERSION_ID="0 1"/' config/hooks/live/0200-branding.hook.chroot \
	>"$work/noversion/config/hooks/live/0200-branding.hook.chroot"
if sh "$work/noversion/tools/build-id.sh" >/dev/null 2>&1; then fail 'a version with a space must be refused'; fi
[ ! -e "$work/noversion/$image" ] || fail 'a refused version still wrote a file'

# make iso writes it before the container starts, and after everything that changes config/:
# run it with each step replaced by one that writes its name down.
mkdir -p "$work/iso/tools" "$work/iso/bin"
for step in fetch-fluent build-id; do echo "echo $step >>steps" >"$work/iso/tools/$step.sh"; done
echo 'print("wallpapers", file=open("steps", "a"))' >"$work/iso/tools/default-wallpapers.py"
printf '#!/bin/sh\necho "docker $1" >>steps\n' >"$work/iso/bin/docker"
chmod +x "$work/iso/bin/docker"
: >"$work/iso/vesper-search_1_amd64.deb"
(unset MAKEFLAGS MFLAGS GNUMAKEFLAGS && cd "$work/iso" && : >steps && PATH="$work/iso/bin:$PATH" \
	make -f "$repo/Makefile" iso VESPER_DEB=vesper-search_1_amd64.deb) >"$work/out" 2>&1 ||
	fail "make iso with made-up steps: $(cat "$work/out")"
steps=$(tr '\n' ' ' <"$work/iso/steps")
[ "$steps" = 'fetch-fluent wallpapers build-id docker run ' ] ||
	fail "make iso must run tools/build-id.sh last before docker, not: $steps"
# live-build skips the stages an earlier build finished, unless they are cleaned away.
sed -n '/^iso:/,/^$/p' Makefile | grep -q 'lb clean && lb config && lb build' || fail 'make iso must clean before it builds'

# About This System shows BUILD_ID (KInfoCenter 6.3.6, kcms/about-distro/src/main.cpp).
python3 -I -c 'import configparser, sys
rc = configparser.ConfigParser(); rc.optionxform = str; rc.read(sys.argv[1])
sys.exit(dict(rc["General"]) != {"ShowBuild": "true"})' config/includes.chroot/etc/xdg/kcm-about-distrorc ||
	fail 'About This System must show the build, and change nothing else'

# ---- the check on the booted image ----
report() { # OS-RELEASE-ID JSON-ID JSON-COMMIT
	printf '== marks\r\nBUILD_ID="elsewhere"\r\n== image\r\nBUILD_ID="%s"\r\n' "$1"
	printf '{"version": "0.1", "build_id": "%s", "commit": "%s", "date": "20270115"}\r\n== cmdline\r\n' "$2" "$3"
}
check() { sh "$repo/tests/boot/check-build-id.sh" "$work/report" "$commit" >"$work/out" 2>&1; }
other=0123456789abcdef0123456789abcdef01234567
report "$want" "$want" "$commit" >"$work/report"
check || fail "the check refuses a good image: $(cat "$work/out")"
refused() { ! check || fail "the check accepts $1"; }
report "$want-dirty" "$want-dirty" "$commit" >"$work/report"
refused 'a build with changes'
report "$version-20270115-g0123456789ab" "$version-20270115-g0123456789ab" "$other" >"$work/report"
refused 'another commit'
report "$want" "$want" "$other" >"$work/report"
refused 'an image.json for another commit'
report "$want" "$want-dirty" "$commit" >"$work/report"
refused 'an image.json that differs from os-release'
# One identity, in one place each. changed SED: the good report, changed.
changed() {
	report "$want" "$want" "$commit" | tr -d '\r' | sed "$1" >"$work/report"
	if report "$want" "$want" "$commit" | tr -d '\r' | cmp -s - "$work/report"; then fail "[$1] changed nothing"; fi
}
again() { sed "s/^{.*/&~$1/;y/~/\n/" "$work/good" >"$work/report"; }
report "$want" "$want" "$commit" | tr -d '\r' >"$work/good"
again 'BUILD_ID="other"'
refused 'a second BUILD_ID'
sed "s/^BUILD_ID=\"$want\"/&~BUILD_ID=\"other\"/;y/~/\n/;s/\"build_id\": \"[^\"]*\"/\"build_id\": \"other\"/" "$work/good" >"$work/report"
grep -q '"build_id": "other"' "$work/report" || fail 'the report was not changed'
refused 'a second BUILD_ID that image.json names'
again 'BUILD_ID=other'
refused 'a second BUILD_ID without quotes'
again '{"build_id": "other"}'
refused 'a second image.json'
changed 's/^{/{"build_id": "other", /'
refused 'a build_id given twice'
changed 's/, "date"/, "note": "\\"commit\\": \\"x\\"", "date"/'
check || fail "refuses one more key: $(cat "$work/out")"
changed 's/"build_id": "[^"]*", "commit": "[^"]*"/"note": "x"/'
refused 'an image.json without the two'
changed 's/}$//'
refused 'an image.json cut short'
printf '== image\n== cmdline\n' >"$work/report"
refused 'an image without an identity'

[ "$failures" = 0 ] || exit 1
echo 'build_id_test: ok'
