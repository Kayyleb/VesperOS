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
