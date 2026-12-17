# Plan: notes with links (Marknote)

Status: draft. Flathub and the tag syntax are decided; upstream vs Vesper-side is open.

Goal: notes as plain Markdown files that link to each other, with backlinks, tags and a
graph view, so people can move through their notes quickly and a local AI (M4) can read
them as plain text. Decided (owner, 2026-12-17): build on KDE's Marknote rather than a new
app; a Vesper notes app of our own stays a possible stretch goal.

## Where Marknote is (checked 2026-12-17)

| | |
|---|---|
| Debian trixie | 1.3.0 (no links between notes) |
| Debian forky and sid | 1.6.0 |
| Flathub (`org.kde.marknote`) | 1.6.0 |
| Upstream | 1.7.0 (2026-11-28), active: several contributors this week |
| License | GPL-2.0-or-later (Flathub metadata) |
| Stack | C++17 and QML (Kirigami) on Qt 6.9+ and KDE Frameworks 6.27+; md4qt and md4c parse Markdown; CMake |

- **Storage:** each note is a `.md` file and each notebook a folder. There is no database
  or index; the note list is a view of the folder.
- **Already there:** `[[wiki links]]` between notes, looked up across notebooks and
  creating the note if missing (merged in 1.5, MR 115); full-text search and replace;
  a KRunner plugin.
- **Not there:** backlinks, a graph view, tags. A tags MR (148) has been open since
  February with merge conflicts and no reviewer. It stores tags in JSON sidecar files,
  which goes against plain-Markdown notes.
- **1.7 rewrote the editor** (a block editor replaced the QTextDocument one), so code
  written against older versions doesn't carry over.
- **Upstream's AI policy (README):** AI-assisted contributions are "strongly discouraged".
  They must carry the `#AI-generated` label, the submitter must fully understand the
  code, and reviewers take extra care with them. Code Claude writes falls under this.

## Step 1: ship a current Marknote

Vesper ships trixie's 1.3, which has no links. Options:

- **A, Flathub (chosen, owner 2026-12-17):** preinstall `org.kde.marknote` from Flathub in the ISO and
  drop the trixie package. Links work now, and Discover keeps it current. The desktop
  file keeps its name, so the dock launcher is unchanged. Work: the first Flatpak
  preinstall in the build (CLAUDE.md already says shipped Flatpaks are preinstalled, but
  none are yet), at a pinned commit, checked by a build hook. Notes stay visible:
  Marknote's default folder is `~/Documents/Notes` (`marknotesettings.kcfg`), and the
  Flatpak is granted `--filesystem=xdg-documents`, so they are ordinary files that file
  search and backups see. Size (measured 2026-12-17, Flathub 1.6.0, aarch64, xz
  squashfs like the ISO): about **450 MB more ISO** (today's ISO is about 2.5 GB) and
  1.8 GB more on disk after install, with translations limited to the build's language.
  With every language it is 670 MB. Almost all of it is the `org.kde.Platform` 6.11
  runtime and its GL extensions, which no other preinstalled app shares yet; later KDE
  Flatpaks would reuse it. Marknote itself is 88 MB.
- **B, backport a newer package** into Vesper's own APT repo. Ruled out: upstream needs
  Qt 6.9 and KDE Frameworks 6.27, newer than trixie's Qt 6.8, so it means backporting much
  of KDE.
- **C, stay on 1.3** until Debian 14. No links until then.

## Step 2: backlinks, tags and graph

- **Path 1, upstream in Marknote.** Before writing code, the owner asks in Marknote's
  Matrix room (#marknote:kde.org) whether they want a backlinks panel, the smallest piece,
  since it builds on the merged link lookup. If they do, each MR carries
  `#AI-generated`, the owner reads and can explain every line, and changes stay small.
  For tags, offer to help finish MR 148 with tags stored in the note (see below) rather
  than open a rival MR. Expect slow review given the policy.
- **Path 2, in Vesper, with no Marknote changes.** vesper-search already watches the home
  folder (inotify) and keeps a SQLite index of file names. It would also read the notes
  folder's `.md` files for `[[links]]` and tags and serve them to the launcher
  (`tag:recipes`, "notes linking to X") and to a small "Notes map" window with backlinks
  and a graph that opens notes in Marknote. Reading file contents is new for the index,
  so it is a setting, like M4's search inside documents. This works with any Markdown
  editor, needs no one's approval, and gives the local AI (M4) the links as structured
  data.
- **Path 3, fork Marknote.** Last resort. Upstream moves fast (1.7 rewrote the editor),
  so a fork means repeatedly merging their changes into ours.

Tags live in the note itself, so the file stays the source of truth: both inline `#tag`
words and `tags:` in YAML front matter are read (owner, 2026-12-17).

**Recommendation:** Path 2 as the main track, since we control it
and it fits vesper-search and M4. Offer upstream (Path 1) a backlinks panel only if
Marknote's maintainers welcome it on Matrix first.

## Order of work

1. Measure the Flatpak (ISO size, notes folder), then the preinstall PR.
2. Link and tag parsing in vesper-search (after M3's own steps that it builds on), with
   tests over sample notebooks.
3. Launcher queries for tags and backlinks.
4. The Notes map window.
5. Upstream conversation in parallel with 2–4, if the owner chooses it.

## Owner decisions

1. Decided: Marknote from Flathub (A).
2. Open: backlinks and tags upstream (Path 1), in Vesper (Path 2), or both? Path 1 means
   C++ and QML changes submitted under Marknote's AI policy, with your name on them.
3. Decided: tags read from both inline `#tag` and front matter `tags:`.
