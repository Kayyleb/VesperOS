# Plan: the matching source with every ISO

Status: draft v1, 2026-12-22, not yet reviewed. Milestone 5. Nothing here is built.

Vesper hands people other authors' programs in compiled form. Many are under the GPL,
which then asks us for the exact source of what we handed over. This plan covers every
public ISO, free or paid. It is not legal advice; points for a lawyer are at the end.

It assumes Brave is no longer in the image (owner, 2026-12-22: it installs on first use, so
Brave distributes it, not us), and that ISOs come from the project's own storage under its
own domain.

"Checked" below means read in the source named, or measured. "Assumed" means not tried yet.

## Short version

- Next to every ISO, on the same server, goes one `.tar` with all the source: Debian's
  source packages in the exact versions, plus Vesper's own. About **6 GB** per release.
- A small script of our own makes it from the **finished ISO**. live-build's `--source`
  exists for this but misses parts and never fails (below).
- A release whose source is incomplete isn't published.
- `BUILD_ID` in os-release names the commit an ISO was built from.
- Each source file is kept as long as its ISO is offered, plus three years.

Three things need fixing before the first public ISO, whatever else is decided:

1. **CI's ISOs are already public.** The README invites people to download them from the
   workflow runs, and any GitHub account can. No Debian source goes with them.
2. **The image holds Broadcom Wi-Fi firmware that Debian itself won't ship** (checked in the
   build log). `firmware-b43-installer` and `firmware-b43legacy-installer` download it from
   the internet while the image is built and unpack it into the image. Debian ships only
   the downloader, "due to its license" (Debian wiki, bcm43xx).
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
| Fluent icons (GPL-3.0) | The pinned archive (7 MB) and the hook that changes it |
| Vesper's own code | The whole repository at the exact commit: design tokens and generators, not only what they generate |
| How the image is made | `auto/`, `config/`, `Makefile`, `tools/` (in the repository), and the build log. live-build's source as well: a general tool, so probably not required, but tiny, and our boot menus started from its templates |

Not needed:

- **Firmware, microcode:** there is no source to give, and the licenses only ask to be kept
  with the files. Debian's source packages for them are included anyway: simpler than
  exceptions, and some may hold a free part. One exception, see question 4.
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
- **USB sticks and laptops:** put the source tar on the same stick or disk. ISO plus source
  is about 9 GB, so a 16 GB stick holds both. That is GPL-2 3(a) and GPL-3 6(a), and no
  three-year offer is needed.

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

### The script: `tools/source-bundle.py`

Python's standard library only, like the other tools; run in the trixie container. Two
commands, because the first is cheap enough for every build and the second is not:

**`list ISO`** (no source downloads, about a minute; assumed):

1. Takes the package database (`/var/lib/dpkg`) out of the ISO's squashfs, the control data
   of every `.deb` in `pool/`, and the packages live-build unpacked for the boot files
   (from `build.log`; the ISO doesn't record them).
2. Turns each into source name and version. They often differ from the package's own: 1,453
   of 1,778 installed packages have another source name and 238 another version (checked).
   The `Source` field gives both. Adds `Built-Using` and `Static-Built-Using`.
3. Looks each one up in Debian's signed `Sources` indexes (trixie, updates, security,
   backports) and writes `MANIFEST.json`: every binary package, its source, and each source
   file's size and SHA-256.
4. **Fails** on a package with no source, unless it is on a short exceptions list in the
   repository, each entry with its reason. `vesper-search` maps to the repository.
5. **Fails on files nobody accounts for:** files in the image that no package owns and that
   neither `config/includes.chroot` nor a known hook step made, and boot files on the ISO
   outside the known paths. This is what would have caught the Broadcom firmware.

**`pack MANIFEST`** (releases only):

1. Downloads with `apt-get source --download-only --only-source name=version`, so apt checks
   Debian's signatures. A version already replaced comes from snapshot.debian.org at the
   build's date.
2. Checks every file against the manifest's SHA-256, and that nothing is missing or extra.
3. Writes `vesper-<version>-amd64-source.tar`, not compressed again (its contents already
   are), with a `.contents` list and a line in the signed `SHA256SUMS`:

```
debian/       Debian source packages, one folder each
vesper/       git archive of the exact commit
crates/       vesper-search's crates, as crates.io serves them
fluent/       the pinned icon archive
build/        build.log, live-build's version, the builder image's digest
MANIFEST.json
README        how to rebuild a package, vesper-search and the ISO
```

**When it runs.** `list` on every ISO build in CI, so a gap shows in the pull request that
causes it. `pack` in the release workflow and by hand, never on ordinary pushes. It runs in
its own job on the finished ISO and uploads straight to storage, not as a CI artifact.

**Reproducible.** The same manifest and commit always give the same tar: sorted names, the
commit's date on every file, fixed owner. The test packs twice and compares. The ISO
itself isn't reproducible today and doesn't have to be.

### Size

Measured, without building anything: the package list came from the build log of a
successful `main` build (2026-12-22, commit 6d77b65), the sizes from Debian's `Sources`
indexes the same day. All 1,051 source packages were found in the exact version.

| | Source packages | Size |
|---|---|---|
| Installed packages (1,775 without Brave and `vesper-search`) | 967 | 5.86 GB |
| Added by `pool/` and the boot files | 9 | 0.01 GB |
| Added by `Built-Using` and `Static-Built-Using` | 75 | 0.34 GB |
| **Debian total** | **1,051** | **6.21 GB** |
| Without NVIDIA's Tesla 535 package (question 4) | 1,050 | 5.60 GB |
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
| Every ISO build | `list` finds a source for every package; no unexplained files; `BUILD_ID` is the commit being built | The build fails |
| Release, before upload | `pack` verified every hash; the commit in the tar, in `BUILD_ID` and at the tag are the same; no uncommitted changes | No release |
| Release, upload order | Source and checksums first, downloaded again from the public address and compared; only then the ISO; the website link last | The ISO isn't uploaded |
| Weekly | Every ISO on the download page still has its source: address, size | The owner gets an alert |
| Each release | From the unpacked tar alone, network off: `vesper-search` builds, and one small Debian package | No release |

What the checks can't see: code built into a Debian package that Debian didn't record in
`Built-Using`. We rely on Debian there (its policy requires it where a license does).

### Security updates and the Vesper repository

- **Debian's updates** go from Debian to the user. Nothing for us to do, unless we ever
  mirror them.
- **A new ISO with newer packages** is a new release with its own bundle. An ISO is never
  replaced under the same name.
- **The Vesper repository** (`docs/plans/updates.md`) distributes `.deb` files, so each one
  needs its source in the same repository: a source package (`deb-src`, so `apt source
  vesper-search` works) with the crates or the Fluent archive inside. Publishing refuses a
  `.deb` without it, and pruning keeps a source for three years after its `.deb` is gone.
  Only Vesper's packages, so a few MB. This belongs in step 4 of that plan.
- A package we rebuild from Debian with changes counts as ours: our changed source goes in.

## 4. Knowing which commit an ISO came from

- `BUILD_ID` in os-release, for example `BUILD_ID=0.4-20270115-g1a2b3c4d5e6f`: version, the
  commit's date, the commit. The os-release manual describes the field as identifying the
  image "originally used as the installation base", which is this.
- `/usr/share/vesper/image.json` holds the same with the full commit and live-build's
  version. Nothing about the user or the machine that built it.
- The build container has no git, so `make iso` writes these before it starts. A checkout
  with uncommitted changes gets `-dirty`; the release refuses it.
- **Later:** once os-release belongs to the `vesper-branding` package (`updates.md`), an
  update would overwrite `BUILD_ID`. `image.json` is therefore the reference, written by the
  image and owned by no package; that package's step decides how os-release keeps its line.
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
