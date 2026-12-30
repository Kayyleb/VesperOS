# Plan: the matching source with every ISO

Status: draft v2, reviewed 2026-12-22. Milestone 5. Built so far: steps 1 to 5, and the source
package of `vesper-search` (step 8).

Vesper hands people other authors' programs in compiled form. Many are under the GPL,
which then asks us for the exact source of what we handed over. This plan covers every
public ISO, free or paid. It is not legal advice; points for a lawyer are at the end.

It assumes Brave is no longer in the image (owner, 2026-12-22: it installs on first use, so
Brave distributes it, not us), and that ISOs come from the project's own storage under its
own domain.

"Checked" means read in the source named, or measured. "Assumed" means not tried yet.

## Short version

- Next to every ISO, on the same server, goes one `.tar` with all the source: Debian's
  source packages in the exact versions, plus Vesper's own. About **6 GB** per release.
- A small script of our own makes it from the **finished ISO**. live-build's `--source`
  exists for this but misses parts and never fails (below).
- A release whose source is incomplete isn't published.
- `BUILD_ID` in os-release names the commit an ISO was built from.
- Each source file is kept as long as its ISO is offered, plus three years.

Three things need fixing before the first public ISO, whatever else is decided:

1. **CI's ISOs were public** (fixed by step 1). The repository is public, so anyone with a
   GitHub account could download every run's ISO, also from a run started by hand. No Debian
   source went with them.
2. **The image holds Broadcom Wi-Fi firmware that Debian itself won't ship** (checked in the
   build log). `firmware-b43-installer` and `firmware-b43legacy-installer` download it from
   the internet while the image is built and unpack it into the image. Debian ships only
   the downloader, "due to its license" (Debian wiki, bcm43xx). Nobody chose these
   packages: `--firmware-chroot true` in `auto/config` makes live-build install every
   package with a file in `lib/firmware`.
3. **No image records its commit**, so an ISO can't be matched to its source at all.

## 1. What has to be offered

What the licenses say (checked in their text):

- **GPL-2.0, section 3:** the "complete corresponding" source: all modules, interface files,
  and "the scripts used to control compilation and installation". Parts of the operating
  system are excused, "unless that component itself accompanies the executable". We ship
  the whole system, so that excuse doesn't help us.
- **GPL-3.0, sections 1 and 6:** the same idea. General-purpose tools used unmodified (a
  compiler) are not included.
- **Unchanged packages count too.** FSF FAQ, UnchangedJustBinary: "if you distribute
  binaries, you must distribute the complete corresponding source code too."
- **Exact versions.** FAQ, AnonFTPAndSendSources: "not an older version and not a newer
  version".
- The LGPL, AGPL and MPL also ask for source. Offering everything covers them, so nobody
  has to sort a thousand packages by license.

| Part | What goes in the bundle |
|---|---|
| Debian packages installed in the image | Their source packages, exact source version |
| Packages in the ISO's own `pool/` (GRUB, shim, cryptsetup for offline installs) | The same |
| Boot files on the ISO (syslinux, GRUB, shim) | The same; no installed package lists them |
| `Built-Using` and `Static-Built-Using` | The sources named there. Debian uses the first for code built into a package whose license needs its source kept (Policy 7.8); the second is mostly Rust crates |
| `vesper-search` | Its code (in the repository) and the 38 crates in `Cargo.lock`. Their licenses are permissive, but the program as a whole is GPL and doesn't build without them |
| Fluent icons (GPL-3.0) | The pinned archive (7 MB) and our changes: both are in the source package of `vesper-icons-fluent` |
| Calamares (GPL-3.0) | Debian's archive (5 MB) and packaging, and our patch: all in the source package of `calamares` |
| Vesper's own code | The whole repository at the exact commit: design tokens and generators, not only what they generate |
| How the image is made | `auto/`, `config/`, `Makefile`, `tools/` (in the repository), and the build log. live-build itself is a general tool, so probably not required; it isn't in the tar |

Not needed:

- **Closed firmware and microcode:** there is no source to give; most of their licenses only
  ask to be kept with the files. Debian's source packages for them are included anyway,
  simpler than exceptions. A few are free software with real source, such as
  `firmware-ath9k-htc` and `firmware-carl9170` for Wi-Fi sticks; that source is owed.
- **Brave, and apps installed from Flathub or apt later:** those servers distribute them.
- **Debian updates on installed systems:** Debian distributes those.
- **A bit-for-bit rebuild.** FAQ, MustSourceBuildToMatchExactHashOfBinary: not required.
- **Models and llama.cpp (M4):** not in the image. If Vesper's server ever serves them, this
  list grows.

**Flatpak:** nothing is preinstalled today; the `0300` hook only adds the Flathub remote.
`docs/plans/marknote.md` would change that: Marknote, the KDE runtime and Mesa would then be
distributed by us. Flathub has `org.kde.marknote.Sources`, but no such package for
`org.kde.Platform` 6.9 or 6.10, `org.kde.Sdk` or `org.freedesktop.Platform` 25.08
(checked 2026-12-22). Their source would have to be collected from the recipes at the exact
commit. That is real extra work, and it belongs in the decision to preinstall.

## 2. Which way of complying

| Way | Free download | Paid download | USB stick or laptop |
|---|---|---|---|
| **Source beside the ISO, same server** | yes | yes | not enough alone for GPL-2 |
| Written offer, three years | GPL-3 allows it only with a physical product | same | allowed; ties the owner to mailing copies to anyone who asks |
| Passing on someone else's offer | doesn't fit: Debian gives us none | no, noncommercial only | no |
| Pointing to Debian or snapshot.debian.org | weak, see below | weak | no |

**Chosen: source beside the ISO.** GPL-2 section 3 accepts "equivalent access to copy the
source code from the same place"; GPL-3 section 6(d) says the same for a download that is
"gratis or for a charge", with the source "at no further charge". One method then covers
both licenses, free and paid. People don't have to take the source, only be able to.

- **If Vesper is sold:** the source stays a public, free download without an account. That is
  more than the GPL asks (it could sit behind the same purchase) but can't be got wrong.
  Buyers may still pass on the ISO; the GPL doesn't allow forbidding that.
- **USB sticks and laptops:** put the source on the same stick or disk. That is GPL-2 3(a)
  and GPL-3 6(a), and no three-year offer is needed. ISO plus source is about 9 GB, so a
  16 GB stick holds both, but not by copying two files: a written ISO takes over the
  stick's partition table, and FAT32 can't hold a file over 4 GB. The way: write the ISO,
  add a partition in the free space behind it, format it ext4 and copy the tar there (the
  live-build manual describes this under "Using the space left on a USB stick"). Vesper
  opens it; Windows may not show it, so the notice says so. To try on a real stick,
  UEFI and BIOS. The simple fallback is a second stick in the same package.
- **Mirrors and torrents:** whoever offers the ISO offers the source beside it. No mirror or
  torrent of an ISO without its source tar.

**Why not just link to Debian.** It is the tempting shortcut, and Debian says plainly that it
isn't enough: "Pointing them only to an FTP server from a third party (i.e. the Debian
project) is not sufficient!" (debian.org, License Information for CD vendors). Reasons:

- GPL-2 says "the same place". Only GPL-3 lets the source sit on another party's server, and
  it adds that "you remain obligated to ensure that it is available". The kernel is GPL-2
  only.
- Debian's normal servers drop a version once it is replaced. snapshot.debian.org keeps old
  ones, but it is a volunteer service that promises us nothing. In 2025 it refused files
  over 2 GB until someone complained (debian-devel, June 2025).
- It never has Vesper's code, the crates or Fluent.

snapshot.debian.org is still a good **backup for us**: a lost bundle can be rebuilt from its
manifest. Six sampled packages, including this month's kernel and OpenSSL updates, were
all there in the exact version (checked).

**What others do** (checked 2026-12-22):

- Debian's own live images: a tar per image beside them, signed checksums and a content
  list. The KDE one for 13.8 is 7.7 GB.
- Tails: a frozen copy of the exact packages and sources for each release, on its own
  server, made from a manifest of the build, kept to "comply with various licenses such
  as the GPL" and "expired very cautiously, if ever".

## 3. How to do it here

### Why not live-build's `--source`

Its manual page recommends it for anyone who distributes an image, and Debian's live images
are built with live-build. Read in trixie's version (20250505+deb13u1, `source_debian`,
`chroot_archives`, `build`), it:

- **Never fails.** A source it can't get goes into `missing-source.txt` and the build passes.
- **Asks the wrong system.** It first runs `upgrade` and `dist-upgrade` on the build folder,
  after the ISO is finished, then lists what is installed. An update released in between
  gives newer sources than the ISO holds.
- **Misses parts.** It lists only installed packages: not the ISO's `pool/`, not
  `Built-Using`, not Fluent, not `vesper-search`'s crates or the repository outside
  `config/` and `auto/`. For today's image that is 82 Debian source packages, shim and the
  signed GRUB among them. For the EFI boot loader it asks for a source package called
  `grub-efi`, which doesn't exist (it is `grub2`).

Fixing that from outside is more work than a script that reads the finished ISO.

### The script: `tools/build/source-bundle.py`

Python's standard library only, like the other tools; run in the trixie container. Two
commands, because the first is cheap enough for every build and the second is not:

**`list ISO`** (no source downloads, about a minute; assumed):

1. Takes the package database (`/var/lib/dpkg`) out of the ISO's squashfs, the control data
   of every `.deb` in `pool/`, and the packages live-build unpacked for the boot files
   (from `build.log`; the ISO doesn't record them).
2. Turns each into source name and version. They often differ from the package's own: 1,475
   of 1,799 installed packages have another source name and 241 another version (checked).
   The `Source` field gives both. Adds `Built-Using` and `Static-Built-Using`. **Nothing here is
   taken on the image's word:** an installed package must be in Debian's signed package lists
   by name, version and architecture, and the fields are read there; for Vesper's own, from
   the `.deb` its build left.
3. Looks each one up in the `Sources` indexes **inside the ISO** (`/var/lib/apt/lists`;
   trixie, updates, security, backports). live-build fetches them as its last step on the
   system and leaves them there (read in `chroot_archives`; the build log shows the
   download). Their `InRelease` signatures are checked with Debian's keyring from the
   container. So this works offline, and an update released after the build changes nothing.
   One gap: packages go in a few minutes before those indexes, and `pool/` and the boot
   files' packages a few minutes after. If an update lands in between, a version is missing
   from them; `list` then looks in the signed lists on Debian's servers (an update minutes old
   isn't on snapshot yet), and after that on snapshot.debian.org, at the time it first saw the
   package.
4. Writes `MANIFEST.json`: every binary package, its source, and each source file's size and
   SHA-256. **Fails** on a package with no source, unless it is on a short exceptions list
   in the repository, each entry with its reason. `vesper-search` maps to its own source
   package.
5. **Checks what starts the computer:**
   - The kernel and initrd in `live/` must be byte for byte the files in the squashfs's `/boot`,
     and that kernel a package's. live-build copies them from there.
   - **Inside the initrd**, in every archive it is made of, each program, script, driver and
     firmware file must be a file of the system. The processor updates, which packages' hooks
     join into two files, must consist of the system's. The 15 files `mkinitramfs` writes are
     known by name and form; any other is an error. So for every initrd in the system's `/boot`.
   - Other boot files must be in known paths, and byte for byte a file of the packages they come
     from. The GRUB images live-build makes itself are made again from the package's modules
     and compared. The EFI disk image is read by path: only checked loaders, and live-build's
     start script. A file that comes from no package
     must be what its name says: plain text without a script's first line, a whole PNG picture, a
     boot catalog, or a packed copy of the list beside it.
6. **Checks Vesper's own packages** (every `src/*/debian`, `vesper-search` first) against the
   source package built with each: `dist/` must have a `.changes` file of the installed version,
   every file it and its `.dsc` name must have the checksum they give, and what is installed must
   be what that `.deb` holds, no more and no less. The source archives must hold the commit's
   files, or be the ones it pins (Fluent); one of a kind the script doesn't know is an error. The
   crates must be those of `Cargo.lock`, with its checksums, and the files each crate's own list
   has. Every program in `src/` with a `Cargo.toml` is treated so, and must name Rust's source in
   `Static-Built-Using`. CI hands the build job both. A local build can pick
   up an older `.deb` through `VESPER_DEBS` when its version is the same; this catches it. The commit isn't written into the
   package: that would change its bytes at every commit, which `updates.md` rules out.
7. **Checks files no package accounts for.** Most are harmless: measured in the review on the
   image of 621f101, 56,927 of 202,135 entries belong to no package, and eleven path rules
   explain all but 272. So `list` fails only on what could be a program or firmware, and
   reports the rest:
   - any compiled program or library no package owns, wherever it is: Linux's (ELF), Windows' and
     EFI's, static libraries, Java, WebAssembly and others, by their first bytes;
   - any archive, packed file or disk image no package owns, since a program could be inside. apt's
     lists pass if they are the ones Debian signed; the few others are on the short list below;
   - anything under `/usr/lib/firmware` no package owns (the Broadcom files);
   - other regular files no package owns in program and library folders (`/usr/bin`,
     `/usr/sbin`, `/usr/lib*`, `/usr/libexec`, `/usr/local`, `/usr/games`, `/opt`, `/srv`), and
     scripts (`#!`) and code by its name (QML, JavaScript, Python, compiled Python too) anywhere,
     outside a short list of what hooks and installation scripts make;
   - files of `config/includes.chroot` that aren't in the image as the ISO's commit has them
     (read with `git archive`, not from the working tree).

   Every unowned file is in `unowned.txt`, beside the manifest, with the reason if we know it.
8. **Compares every installed package with its `.deb`**, taken from live-build's `cache/` or
   Debian's servers and proven by the checksum in Debian's signed lists: files, links, and the
   installation scripts and lists in dpkg's database. That catches a file that was overwritten
   (`includes.chroot` is copied over the packages and wins silently) and a package somebody
   built again under Debian's version. A `.deb` that can't be had fails the check. Files we
   change on purpose are on the same list, by exact name, and never programs or firmware, and
   so are the data files a package ships empty for its installation script to fill (aspell's
   word lists), whose `.deb` must have them empty;
   diversions (os-release) are followed, if the package's own installation script makes them or
   the list names them. Settings in `/etc` may be changed, unless they are
   scripts or programs.

**`pack`** (releases only; built, issue #177):

1. Downloads every file in the manifest from Debian's servers. The manifest's checksums come from
   Debian's signed lists, so apt isn't needed to check signatures. A file already replaced there
   comes from snapshot.debian.org.
2. Compares each file with its checksum, each source package's own list of files (`.dsc`) with the
   manifest, and everything in the finished tar, read once more, with the checksums. A file that is
   missing, changed or too much stops it, and no tar is left. What `source-bundle.known` excuses is
   named in the README, with the reason.
3. Writes `vesper-<version>-amd64-source.tar`, not compressed again (its contents already
   are), with a `.contents` list of the checksums, which is in the tar as `SHA256SUMS`. The tar gets
   a line in the release's signed `SHA256SUMS` (step 7).

```
debian/       Debian source packages, one folder each
vesper/       git archive of the exact commit
packages/     source packages of Vesper's own packages: vesper-search with its crates,
              vesper-icons-fluent with the pinned icon archive, and the others
build/        build.log (it has live-build's version)
MANIFEST.json
SHA256SUMS    of every file here
README        how to rebuild a package, vesper-search and the ISO
```

**When it runs.** `list` on every ISO build in CI, so a gap shows in the pull request that
causes it. `pack` in the release workflow and by hand, never on ordinary pushes. It runs in
its own job on the finished ISO and uploads straight to storage, not as a CI artifact.

**Reproducible.** The same manifest and commit always give the same tar: sorted names, the
commit's date on every file, fixed owner. The test packs twice and compares. The ISO
itself isn't reproducible today and doesn't have to be.

### Size

**A real run** (2026-12-28, the image of 5492de7): 1,082 source packages of Debian's and 8 of our own,
3,596 files, **5.80 GB**. Nine minutes, nearly all of it for the download; 12
seconds with the files there already, and the same tar. All of it was still on Debian's servers. The
checksums fit after unpacking, and four packages, two of them ours, were built again as its README
says. The estimate from before:

Measured, without building anything: the package list came from the build log of `main` at
621f101 (2026-12-22), the sizes from Debian's `Sources` indexes the same day. All 1,071
source packages were found in the exact version. The review counted the same installed
packages in the ISO itself.

| | Source packages | Size |
|---|---|---|
| Installed packages (1,799 without Brave and `vesper-search`) | 987 | 5.90 GB |
| Added by `pool/` and the boot files | 9 | 0.01 GB |
| Added by `Built-Using` and `Static-Built-Using` | 75 | 0.34 GB |
| **Debian total** | **1,071** | **6.25 GB** |
| Without NVIDIA's Tesla 535 package (step 2) | 1,070 | 5.64 GB |
| Crates and Fluent | | 0.03 GB |

The biggest are Noto fonts (0.90 GB), NVIDIA Tesla 535 (0.61), Qt WebEngine (0.55) and
firmware (0.32). Debian's own KDE image has 7.7 GB of source, so the estimate is in the
right range. The ISO is 2.6 GB.

**Cost, as an example:** a release a month for three years is 36 bundles, about 225 GB. At
Cloudflare R2's price from January 2027 ($0.0185 per GB a month, downloads free; checked)
that is about $4 a month at the end. Sharing unchanged files between releases would save
most of it, but one tar next to one ISO is easier to get right. Not worth it now.

### How long to keep it

As long as the ISO can be downloaded, then **three more years**. GPL-3 says "as long as
needed to satisfy these requirements" and the FAQ "as long as you distribute the object
code"; Debian's page for vendors says at least three years. The extra years cost little and
cover copies people pass on.

- The ISO is removed first, its source later; never the other way round.
- A second copy of every bundle at another provider or on a disk the owner keeps. The
  manifests also stay in the repository's releases, small enough to keep forever.

### Checks

| When | Check | If it fails |
|---|---|---|
| Every ISO build | `list` passes: a source for every package, no unexplained program or firmware, the kernel and Vesper's own packages match; `BUILD_ID` is the commit being built | The build fails |
| Release, before upload | `pack` verified every hash; the commit in the tar, in `BUILD_ID` and at the tag are the same; no uncommitted changes | No release |
| Release, upload order | Source and checksums first, downloaded again from the public address and compared; only then the ISO; the website link last | The ISO isn't uploaded |
| Weekly | Every ISO on the download page still has its source: address, size | The owner gets an alert |
| Each release | In a prepared trixie container with the build dependencies installed, network off, from the unpacked tar alone: `vesper-search` builds, and one small Debian package | No release |

What the checks can't see:

- Code built into a Debian package that Debian didn't record in `Built-Using`. We rely on
  Debian there (its policy requires it where a license does).
- **A crate changed together with its own list of checksums.** cargo compares the download with
  `Cargo.lock` when the source package is made; here only the lists it left can be compared.
- **What plain text says.** The menus of GRUB and isolinux, and settings no package owns, are only
  checked to be text. `unowned.txt` lists those of the system for a person to read.
- **What hooks, installation scripts and `mkinitramfs` make** (the lines `made` and `filled` in
  `tools/build/source-bundle.known`, `MADE` in `initrd.py`): that the data is what the reason says.
  A kind of program or archive with first bytes the script doesn't know looks like data too.
- Links in the initrd, the place on the ISO that `isolinux.bin`'s boot table points to, and what
  lies between files there and in the EFI disk image.

Every report ends its information with this list in short, so a pass never claims more.

**The app store's pictures stay out of the image** (`config/rootfs/excludes`). apt downloads
Debian's archives of app icons, and AppStream unpacks them: 5,208 pictures from 1,961 packages,
1,921 of which aren't in the ISO, so we would hand out their artwork without its source. No hook
can remove them: live-build runs `apt-get update` once more after the last hook, which brings
them back (seen in the build log). So they are left out when the image is packed, and `list`
fails if they are there. On an installed or live system they come back by themselves with the
next `apt update`, or when Discover refreshes (at its start, if the last time is over an hour
ago), also when Debian's lists haven't changed; tried on trixie, 23 MB. Until then, and without
a network, Discover shows the icon theme's picture for a program if it has one, else a general
one (read in its source, not tried).

### Security updates and the Vesper repository

- **Debian's updates** go from Debian to the user. Nothing for us to do, unless we ever
  mirror them.
- **A new ISO with newer packages** is a new release with its own bundle. An ISO is never
  replaced under the same name.
- **The Vesper repository** (`docs/plans/updates.md`) distributes `.deb` files, so each one
  needs its source in the same repository, as a Debian source package: `apt source
  vesper-search` then works. So:
  - Every Vesper package gets a `debian/` folder and is built with `dpkg-buildpackage`,
    source and binary together. One source package each, since each has its own version.
    `vesper-search` is the first (done); how it is made, and why, is in `updates.md`, "How
    a package is made".
  - `vesper-icons-fluent` (done): the pinned upstream archive, unchanged, is its
    `.orig.tar.gz`; our changes are in `debian/`. `vesper-search`: the vendored crates are a second `.orig`
    archive. Parts made from `design/tokens.json` carry it and the generators
    (`vesper-theme`, done).
  - Publishing refuses a `.deb` without its source, and pruning keeps a source for three
    years after its `.deb` is gone. Only Vesper's packages, so it stays small (12 MB for
    each version of `vesper-search`).
  - The ISO's bundle holds these same source packages (`packages/`).
- A package we rebuild from Debian with changes counts as ours: our changed source goes in.

## 4. Knowing which commit an ISO came from

- `BUILD_ID` in os-release, for example `BUILD_ID=0.4-20270115-g1a2b3c4d5e6f`: version, the
  commit's date, the commit. The os-release manual describes the field as identifying the
  image "originally used as the installation base", which is this.
- `/usr/share/vesper/image.json` holds the same with the full commit. Nothing about the user or the machine that built it.
- The build container has no git, so `make iso` writes these before it starts. A checkout
  with uncommitted changes gets `-dirty`; the release refuses it. So does one with ignored
  files in `config/` that the build didn't put there, since they reach the image too. What is
  inside the files the build fetches or makes isn't checked here (`tools/build/build-id.sh`).
- About This System shows `BUILD_ID` too (`/etc/xdg/kcm-about-distrorc`).
- os-release belongs to the `vesper-branding` package (`updates.md`), whose updates bring a
  new version. `image.json` is therefore the reference, written by the image and owned by no
  package: the package copies `BUILD_ID` from it each time it writes os-release. So an updated
  system says "Vesper 0.5" and still which image it was installed from.
- Releases are built from `v*` tags that can't be moved (a tag ruleset; already planned
  in `updates.md`).

## 5. What people see

- **Download page:** each ISO's row has the ISO, its checksum and **Source code** side by
  side, with one line: "Everything this ISO is built from, 6 GB. You only need it to study
  or change Vesper." GPL-3 asks for "clear directions next to the object code".
- **On the ISO** (`SOURCE.txt` at its root, `config/includes.binary`) **and on installed
  systems** (`/usr/share/doc/vesper/SOURCE`), filled in at build time:

```
Vesper <version> (<BUILD_ID>)

Vesper is made of free software. The complete source code of this version, in the exact
versions used, is free to download, without an account:

  https://download.<domain>/vesper/<version>/vesper-<version>-amd64-source.tar

Firmware for some devices has no source code; it comes under its makers' licenses.
Each package's license is in /usr/share/doc/<package>/copyright.
```

- It says where the source is and **promises nothing for the future**: a sentence like "we
  will send you the source on request" could count as the GPL's written offer, with its
  three-year duty.
- The existing `/usr/share/doc/vesper/copyright` points to it. A link in Settings can come
  later; the license doesn't need it.

## 6. Order of work

Small PRs, each useful alone. Tests are `tests/shell/*.sh` with small made-up inputs (a fake
package database, fake `Sources`, a local folder as the server), so they run on macOS and
Debian without network.

1. **Test ISOs stop being public** (question 2; agreed and built 2026-12-22, and the 45 ISOs
   that were there are deleted). Ordinary runs build and boot the ISO but
   don't upload it. A run started by hand uploads it **encrypted** to the owner's public key
   (`age`); the workflow holds no secret, and the private key stays with the owner. The README
   no longer offers CI's ISOs. The `vesper-search`
   `.deb` artifact can stay: its source is the public repository at that commit.
   *Tests:* no step in any workflow uploads an unencrypted `.iso`; the ISO is encrypted
   before the upload step; a missing key fails the run.
2. **Only firmware we chose** (agreed and built 2026-12-22). `--firmware-chroot false` in `auto/config` and an explicit list
   in `config/package-lists`. Today's `firmware-linux` and `firmware-misc-nonfree` already
   bring graphics (AMD, Intel, NVIDIA), MediaTek and CPU microcode. To add, for Wi-Fi and
   Bluetooth: `firmware-iwlwifi`, `-realtek`, `-atheros`, `-brcm80211`, `-libertas`,
   `-zd1211` and `bluez-firmware`; for sound: `firmware-sof-signed`, `-intel-sound`, `-cirrus`;
   for Ethernet: `firmware-bnx2` (Realtek's is in the list above).
   - Gone with it: both Broadcom installers, `firmware-ipw2x00` and `firmware-ivtv`
     (live-build accepts their licenses in the user's name; the devices are laptop Wi-Fi from
     about 2004 and TV cards), and cards for servers and telephone systems.
   - Also gone, **decided by checking: NVIDIA's Tesla 535 firmware**. The open driver doesn't
     use it: `r535.c` in Linux 6.12 loads `nvidia/<chip>/gsp/<name>-535.113.01.bin`, which
     `firmware-nvidia-graphics` has. The Tesla package holds only
     `nvidia/535.274.02/gsp_*.bin`, for NVIDIA's own driver, which Vesper doesn't ship. Saves
     39 MB in the image and 0.61 GB of source.
   - No hook deletes anything. One only checks, and fails the build if a `b43` installer or
     any file in `/usr/lib/firmware/b43*` is there.

   *Tests:* that hook on a fake root, with and without the files; `auto/config` says `false`;
   every listed package resolves (`make check-packages`). The boot test compares the
   image's firmware packages with the list plus what those recommend (`firmware-libertas`
   brings 60 MB for network switches, to weigh then). Then a start on the owner's laptop:
   Wi-Fi, Bluetooth, sound and graphics as before.
3. **Build identity** (built 2026-12-22; live-build's version is left to `build.log`):
   `BUILD_ID`, `image.json`, `-dirty`. *Tests:* clean, dirty and
   not-a-git-checkout; the values agree; no host name, user name or path in the file. The
   boot test reads it from the running system.
4. **`source-bundle.py list`**, run in CI on each ISO (built 2026-12-22; `make sources`). What
   it finds goes to `dist/MANIFEST.json`, which CI keeps, and all problems are printed at
   once. Files known to be harmless are in `tools/build/source-bundle.known`, each with its reason;
   the first run on a real ISO (2026-12-23: 1,779 packages, 1,063 sources, 29 seconds) added
   three. Where building it differed from the plan:
   - The system is read through a pipe (`unsquashfs -pf -`), every file once, without unpacking
     it.
   - Python's compiled copies (`.pyc`) that no package owns are reported; the image has none.
   - Links in `/usr/lib/firmware` to a package's file are fine: `regulatory.db` is one.
   - Boot files: the packages come from `build.log`, their sources from the signed `Packages`
     lists. All 14 in a real log have one.
   - Codex's review (2026-12-23) got a clean report for a rebuilt Debian package, an extra
     program in our own package and one in the initrd, because the image's own database was
     believed. Hence the comparison with the `.deb`s. A test system of 1,131 packages took 78
     seconds, with part of the `.deb`s fetched, and no false alarm. The next real ISO (1,821
     packages, 51 seconds) gave 23 files to explain, all of them aspell's word lists.
   - Questions to Debian's servers may take five minutes in all, and a server that times out
     isn't asked again, so that the report always comes.
   - Crates have a checksum in the manifest but no size: `Cargo.lock` doesn't have it.
   - An unowned program can't be put on the list of known files at all.

   *Tests:* source name and version
   differing from the package's, versions with epochs and `+b1`, `Built-Using`, the same
   source in two versions, a package only in `pool/`, a removed package still in the
   database (not counted), a missing source (fails), an exception, servers that hang or cut
   their answers short. An unowned program, an
   unowned firmware file and an overwritten package file fail; an unowned cache file is only
   reported. Another kernel, or a `vesper-search` that isn't the one its source package
   gives, fails. **The indexes are missing from the image:** fails with its own message, naming the
   size trim that may have removed them
   (they are big and look like waste).
5. **`source-bundle.py pack`** (built 2026-12-28), started by hand at first. *Tests:* two runs give identical
   tars; a changed, missing or extra file fails; the snapshot fallback; the tar has the
   exact commit. One real run gives the true size and time.
6. **Notices:** `SOURCE.txt`, `/usr/share/doc/vesper/SOURCE`, the website's download row.
   *Tests:* version, `BUILD_ID` and address match the release; no unfilled `<...>` left; the
   website can't list an ISO without its source link.
7. **Release workflow:** build, `list`, boot test, `pack`, rebuild test (a prepared trixie
   container with the build dependencies, network off), upload in the order above, compare
   from the public address, weekly check, second copy. Needs the storage, the
   domain and the signing key (`updates.md`). *Tests:* against a local server: an upload cut
   short leaves no ISO without source; a missing source raises the alert.
8. **Source packages for Vesper's own packages**, starting with `vesper-search` (**done**):
   before step 3 of `updates.md`, so nothing is packaged twice. It doesn't wait for steps 3
   to 7 here. *Tests:* unpacking the source package and building it with the network off
   gives the same `.deb` (`make deb-rebuild`, in CI on every push). To come with the others:
   Fluent's `.orig` is the pinned archive, by SHA-256 (done, `tools/build/fetch-fluent.sh`); publishing a `.deb` without source is
   refused (with the repository, step 4 there).

Steps 1 to 6 and 8 don't depend on the storage or the domain, apart from the address in the
notices. The first public ISO waits for step 7.

## 7. Questions for the owner

1. **Source on the same storage and domain as the ISOs?** Recommended: yes, for GPL-2's
   "same place". Splitting them saves nothing.
2. **How test ISOs reach the owner.** In a public repository every artifact is public, so
   starting the run by hand doesn't help. Choices: an encrypted artifact, a private storage
   bucket (needs the storage first), a private copy of the repository (its CI minutes are
   limited), or building on the owner's machine (no upload, but slow on a Mac).
   Recommended: the encrypted artifact now, the private bucket once there is storage. And
   **delete the 41 ISOs that are there now**; they expire by themselves only after 3 days.
   Other testers get release candidates that go through the same steps as a release. Until
   step 7 works, no ISO for anyone else.
3. **Old Broadcom Wi-Fi cards** (`b43`, `b43legacy`). Recommended: leave their firmware out.
   Those laptops (many up to about 2013) need a cable or phone tethering once, then install
   `firmware-b43-installer` from `contrib`, which downloads it for that user. The README says
   so, and the installer keeps `contrib` enabled for it (0400-installer hook).
4. **The other firmware left out** (step 2: server cards, TV cards, laptop Wi-Fi from about
   2004). Recommended: yes; all of it stays installable from Debian.
5. **How long to keep sources.** Recommended: as long as the ISO is offered plus three years,
   with a second copy elsewhere.
6. **USB sticks or laptops, if sold.** Recommended: put the source on them (on a stick, a
   second partition behind the ISO), and make no written offer.
7. **Preinstalled Marknote from Flathub.** It adds the runtime-source work in section 1.
   Recommended: don't preinstall it until that is solved; Debian's Marknote is covered.

### For a lawyer, before anything is sold

- The terms of sale: they must not limit the buyer's GPL rights (copying, changing, passing
  on). How the name and logo stay protected next to that.
- Whether the closed firmware that stays may be sold with a product.
- Hardware with Vesper installed: GPL-3 section 6 then also asks for "Installation
  Information" for consumer products, which touches Secure Boot.
- Whether the ISOs CI has already made available need any follow-up.
- The notice's wording, the three years, and any extra rules where Vesper is sold.

## 8. What is confirmed and what isn't

**Confirmed (read or measured 2026-12-22):** every quote, compared word for word with its
source (the FSF FAQ in the Internet Archive's copy of 2026-12-21, as gnu.org didn't answer
at the time); live-build's code as described; the package count and sizes; the Broadcom
download in the build log; which NVIDIA firmware the open driver loads; Debian's and
Tails' practice; Flathub's missing runtime sources for the branches named; Fluent and
crate sizes.

**Measured by the reviewer, not repeated here:** the files no package owns, and that the
`Sources` indexes really are in a finished ISO.

**Assumed, to check in the step that needs it:**

- The boot files' packages can always be read from `build.log`. It worked for the one real log
  tried (step 4).
- `apt-get source` can fetch about 1,070 in one run on a GitHub runner, within its disk and
  time (step 5).
- The bundle is really enough to rebuild from: no package was rebuilt for this plan (step 7).
- live-build's `--source` was read, not run.
- The sizes come from an image that still had Brave and today's firmware; both change, so
  they will shrink a little.
- The second partition behind the ISO works on a real stick, and the stick still starts
  (before any are sold).
