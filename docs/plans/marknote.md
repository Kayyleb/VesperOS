# Plan: notes with links (Marknote)

Status: draft, revised after Codex's critique. Flathub and the tag sources are decided;
who builds backlinks and tags (upstream or Vesper) is open.

Goal: notes as plain Markdown files that link to each other, with backlinks, tags and a
graph view, so people can move through their notes quickly and, if they opt in, a local AI
(M4) can read them. Decided (owner, 2026-12-17): build on KDE's Marknote rather than a new
app; a Vesper notes app of our own stays a possible stretch goal.

## Where Marknote is (checked 2026-12-17)

| | |
|---|---|
| Debian trixie | 1.3.0: ordinary links, no `[[wiki links]]` between notes |
| Debian forky and sid | 1.6.0 |
| Flathub (`org.kde.marknote`) | 1.6.0 on the app page; Flathub's manifest already builds 1.7.0 |
| Upstream | 1.7.0 (late November 2026) |
| License | GPL-2.0-or-later (Flathub metadata) |
| Stack | C++17 and QML (Kirigami), CMake. 1.6 needs Qt 6.9 and KDE Frameworks 6.21; 1.7 needs Frameworks 6.27 and adds md4qt |

- **Storage:** each note is a `.md` file and each notebook a folder under a storage
  folder, by default the Documents folder plus `Notes` (`marknotesettings.kcfg`); users
  can change it.
- **Already there (1.5+):** `[[wiki links]]` looked up across notebooks, with
  `[[Target|shown text]]` aliases, and creating the note when a missing link is followed;
  full-text search and replace; a KRunner plugin.
- **Not there:** backlinks, a graph view, tags. A tags MR (148) has been open since
  February; as last seen it stores tags in JSON sidecar files, against plain-Markdown notes.
- **1.7 rewrote the editor**, so code written against older versions doesn't carry over.
- **Upstream's AI policy (README):** AI-assisted contributions are "strongly discouraged",
  must carry the `#AI-generated` label, and the submitter must fully understand the code.
  Code Claude writes falls under this.

## Step 1: ship Marknote from Flathub (decided)

Trixie's 1.3 lacks wiki links. A Debian backport is ruled out: any current Marknote needs
Qt 6.9, and trixie has 6.8. So the ISO preinstalls `org.kde.marknote` from Flathub and
drops the Debian package.

- **Build in two stages.** Today's `0300-flathub` hook only adds the remote and ignores
  failure (`|| true`), so it would pass with no app in the image. Instead: before the
  chroot stage, fetch the app, its runtime and extensions for **x86_64** from Flathub
  into a local repository (checked against Flathub's signing key). In the chroot, install
  from that local copy as root into the **system** installation (`/var/lib/flatpak`),
  with no network, desktop, user bus or prompts. Any missing piece fails the build.
- **Pin and record.** A version number doesn't identify an install. Record the full refs
  and commits of the app, the `org.kde.Platform` runtime, the GL extension
  (`org.freedesktop.Platform.GL.default`, Mesa) and the locale subset in a pin file, and
  have the build check the deployed set against it.
- **Updates stay Flathub's.** The installed app keeps the signed `flathub` remote as its
  origin, with no update mask. Test that Discover offers and applies an update on an
  installed system, as a normal user.
- **Desktop and tests.** The desktop file is still `org.kde.marknote.desktop`, so the dock
  launcher is unchanged; `tests/shell/gen_test.sh` requires the `marknote` Debian package for
  it, which becomes a check for the pinned Flatpak. Proprietary GPU drivers' GL extensions
  come from Flathub later, as for any Flatpak user.
- **Notes stay ordinary files.** The Flatpak is granted the Documents folder
  (`--filesystem=xdg-documents`), which matches Marknote's default storage. A storage
  folder elsewhere needs the user to grant access (Flatseal or `flatpak override`).
- **Size.** Measured 2026-12-17 with Flathub's 1.6.0, xz squashfs like the ISO, English
  only: **x86_64, about 490 MB more ISO** and 1.7 GB more on disk (aarch64 was 450 MB;
  with every language, about 670 MB). Almost all of it is the KDE runtime and GL
  extension, which later KDE Flatpaks would share; Marknote itself is under 100 MB.
  Flatpak pulled both the `25.08` and `25.08-extra` GL branches (about 460 MB each
  unpacked); shipping only the one needed may cut this, to check in the preinstall PR.
  The release number comes from two otherwise identical amd64 ISOs, with and without it.
- **Boot tests.** The live image offline: Marknote opens and saves a note. After a
  Calamares install, as a fresh user, offline: the same.

## Step 2: backlinks, tags and graph

Ask upstream first: before anything is built, the owner asks in Marknote's Matrix room
(#marknote:kde.org) whether they want backlinks and in-file tags, so we don't end up with
two link resolvers or two tag formats. The answer decides the path.

- **Path 1, upstream in Marknote.** Small MRs, starting with a backlinks panel on top of
  the existing link lookup; each carries `#AI-generated`, and the owner reads and can
  explain every line. For tags, help finish MR 148 with tags stored in the note rather
  than open a rival MR. Expect slow review.
- **Path 2, in Vesper.** vesper-search, Vesper's own file index (M3), reads notes and
  serves links and tags to the launcher and a "Notes map" window. Works with any Markdown
  editor. Its requirements are below.
- **Path 3, fork Marknote.** Last resort: upstream moves fast, so a fork means repeatedly
  merging their changes.

### Path 2 requirements

- **Depends on M3 shipping.** vesper-search isn't the default yet: the image leaves it
  off, the launcher uses Baloo, and Settings' File Search opens Baloo's page. Path 2
  waits until M3's switch to vesper-search and its Settings page are done; the map must
  never start a second index of the home folder on its own.
- **Consent.** vesper-search reads file names and metadata, never contents (M3's privacy
  rule). Reading notes is a separate setting, **off by default**, limited to notebook
  folders the user picks. Search exclusions apply before reading, to both ends of every
  link and tag result, and again on open; a link must not reveal an excluded note's name.
  Turning it off or excluding a folder cancels pending reads and deletes what was derived,
  through the index's existing delete and checkpoint path. File-name search works either
  way, and M4's AI reading notes is its own opt-in.
- **Safe reads.** Open each note relative to its checked folder without following links;
  read it only if it is a regular file in scope, up to a size limit, and re-check the
  policy before saving results. Updates reuse the watcher's save, rename and rescan
  handling; bulk parsing runs at low priority so the launcher stays fast. Tests: a symlink
  swapped in, a FIFO named `.md`, an oversized note, an exclusion added mid-parse.
- **Link resolution.** Keep the written target separate from the note it resolves to.
  `[[Budget|FY plan]]` points to `Budget`; a trailing `.md` is dropped. Match Marknote's
  rules (checked against notes saved by the shipped Marknote) for duplicate titles,
  nested notebooks, case and missing targets; where Vesper can't tell which note
  Marknote would pick, show it as ambiguous. Renames, deletes and atomic saves re-resolve
  the affected links. Indexing never creates or edits a note.
- **Tag grammar.** Parse Markdown structure first: no tags from code blocks, inline code,
  escaped `\#tag`, URL fragments or headings (`# Budget` is a heading). A tag is `#`
  followed by letters, digits, `_`, `-` or `/` (Unicode letters allowed), compared
  case-insensitively and de-duplicated with front-matter tags. Front matter counts only
  as the file's leading `---` block, as `tags: recipes`, `tags: [recipes, lunch]` or a
  `- item` list; malformed YAML gives no front-matter tags and no error dialog. Fixtures
  round-trip through Marknote's rich and source modes.
- **Interfaces.** Define launcher syntax (`#recipes` for a tag, `links:Budget` for
  backlinks) instead of today's literal-name search, and a bounded D-Bus query that
  returns a note's neighbours by opaque id for the map. Clicking a note opens it in
  Marknote specifically, not the default Markdown handler; test with another editor set
  as default.

## Order of work

1. Pin, fetch and preinstall the Flatpak (Step 1) with its tests, and measure the amd64
   ISO difference.
2. Owner asks upstream about backlinks and tags; record who owns parsing, resolving and UI.
3. If Path 2, after M3 ships: the consent setting and deletion first, then safe reads, the
   link resolver and tag parser with fixtures, then launcher queries, then the map.

## Owner decisions

1. Decided: Marknote from Flathub.
2. Decided: tags from both inline `#tag` and front matter `tags:`.
3. Open: is the measured size (x86_64: about 490 MB more ISO, 1.7 GB on disk) acceptable?
4. Open: backlinks and tags upstream (Path 1), in Vesper (Path 2), or both, after asking
   upstream. Path 1 means C++ and QML changes submitted under Marknote's AI policy, with
   your name on them.
