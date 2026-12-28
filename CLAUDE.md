# CLAUDE.md

Context for working on this repo in a Claude Code session.

## What this is

A Debian-based desktop OS called **Vesper**.

Naming: inside the system the name is "Vesper" (display) and `vesper` (ids, file names,
os-release `ID`). "VesperOS" is the public brand: the repo name, the website, and how the
project is presented to people.

Goals: fast, private, good design, optional on-device AI. Inspired in structure by
LunariaOS (Debian base, launcher with search, category chips and app grid, Settings
with an Index page) plus Fedora's defaults and macOS-style polish. The look is our own.

## Decisions already made

- Base: Debian 13 "trixie" stable. Newer Plasma or Mesa via Backports if needed.
- Desktop: KDE Plasma 6 on Wayland. Chosen over GNOME for easier dock and launcher theming.
- Image build: live-build inside a `debian:trixie` container (`make iso`) and GitHub Actions.
- Installer: Calamares, with encryption on by default (owner, 2026-12-24).
- Theme: one neutral zinc scale, mirrored light and dark. Accent is a user setting, Neutral
  is the default. Tokens are in `design/tokens.json` (table in
  `docs/DESIGN.md`); `make gen` turns them into color schemes and wallpapers.
- Search: phase 1 Baloo + KRunner behind a custom QML launcher; phase 2 a Rust indexing
  daemon (Tantivy or SQLite FTS5) as a systemd user service over D-Bus.
- AI: optional and off the critical path. `vesper-ai-tier` picks low, mid or high. Local
  models via llama.cpp. Cloud only by opt-in with a visible indicator.
- Privacy: no telemetry, ufw deny-incoming, AppArmor, LUKS.
- Defaults (owner, 2026-12-06): light mode first, Neutral accent; top bar with tray and clock
  but no global menu; standard minimize/maximize/close buttons; Marknote as the notes app;
  Brave Origin (Brave's apt repo) as the only and default browser. Flatpak apps we ship are
  preinstalled in the ISO, not installed on first boot.
- Icons (owner, 2026-12-16): the Fluent icon theme
  (https://github.com/vinceliuice/Fluent-icon-theme, GPL-3.0) is the default, replacing
  Papirus: Fluent-light in light mode, Fluent-dark in dark mode. Not in Debian, so
  `make iso` fetches a pinned upstream release (`tools/build/fetch-fluent.sh`, commit and
  SHA-256) and the 0155-icons hook installs it, inheriting Breeze for icons it lacks.
- License (owner, 2026-12-21): `GPL-3.0-or-later` for our own code and artwork (`LICENSE`).
  Code or files from elsewhere must be compatible with it and be credited.

## Status

The image is built and started in a virtual machine on every push that changes more than docs or
the website. On `main`, and when a change touches the installer or the startup, it is installed
there too. `README.md` says what works, `docs/ARCHITECTURE.md` how it fits together, and
`docs/ROADMAP.md` which groups of issues and which steps come next: first a test release, then
version 1.

## How we work

These are the owner's standing instructions for every session.

### Claude writes code, Codex tests it

1. Claude writes the change and a short spec: what it must do, inputs, outputs, edge cases.
2. Claude hands the spec to Codex (OpenAI Codex CLI, the owner's subscription). Codex writes
   the tests from the spec, runs them, and reports results. Codex does not edit
   implementation files; if it thinks the code is wrong it says so in its report.
3. Claude reviews Codex's tests: they assert real behavior, cover the edge cases in the spec,
   are not skipped or vacuous, and leave no files behind outside a temp dir.
4. A failing test means Claude fixes the code, unless review shows the test is wrong, in
   which case it goes back to Codex with the reason.

Invoke Codex non-interactively from the repo root, writing its report to the scratchpad:

```sh
codex exec -C "$PWD" -s workspace-write -m gpt-6.2-sol -c model_reasoning_effort='"medium"' \
  -o <scratchpad>/codex-report.md "<spec and instructions>" </dev/null
```

Always redirect stdin from `/dev/null`: when stdin is an open pipe (a background shell),
`codex exec` waits for more input after the prompt and never starts.

- `gpt-6.2-sol` is the default. Use `gpt-6.2-astra` for harder test work (Rust daemon, QML,
  boot or integration harnesses). Pick the reasoning effort to fit the task.
- Test conventions: `tests/shell/*.sh`, POSIX `sh`, no extra dependencies, must pass on macOS and
  Debian, each script exits non-zero on failure, all writes go to a `mktemp -d` dir that is
  cleaned up. `make test` runs them; CI runs `make lint` and `make test` before the ISO build.

### Codex reviews plans and pull requests

Codex is the second reviewer, so work is checked from an angle other than Claude's.

- **Plans:** before a milestone or any sizable change, Claude writes the plan and Codex
  critiques it (`codex exec`, read-only sandbox) before implementation starts.
- **Pull requests:** before a PR is ready to merge, run Codex read-only over the diff
  (`codex exec review --base main` takes no custom instructions, so use plain `exec`):
  `codex exec -C "$PWD" -s read-only -m gpt-6.2-astra -c model_reasoning_effort='"high"' -o <scratchpad>/review.md "Review git diff main...HEAD ..." </dev/null`.
  Claude checks each finding against the code, fixes the real ones, and posts a PR comment
  listing Codex's findings and what was done about each (fixed, or why not).
- Codex wrote the tests, so it does not get the last word on them: Claude reviews tests, and
  an Opus subagent can give a second opinion on a large or risky test suite.
- PR naming (owner, 2026-12-25): issue first, then branch `type/issue-short-name` and title
  `type #issue: What changes` (`fix #12: ...`). The description is `.github/pull_request_template.md`,
  filled in. Every PR is tested in a VM, whatever it changes, and reviewed (`CONTRIBUTING.md`).
- PR flow: Claude opens every PR as a **draft**. Once Claude and Codex have both reviewed it,
  the findings are handled and CI is green, Claude marks it ready for review and tells the
  owner. The owner reviews it and either merges it or tells Claude to. Claude never merges
  without being told to.

### Models and effort

The main session runs Opus 5.6, at high effort for design, debugging and reviewing tests and
at medium for routine edits (the owner sets this with `/model` or `/effort`). The owner has
asked Claude to choose the model and effort of each subagent from this table, using only
Opus, Sonnet and Haiku:

| Work | Model, effort |
|---|---|
| File searches, reading build logs, package-name lookups | Haiku, low |
| Well-specified implementation, triaging build failures, docs | Sonnet 5.6, medium |
| Design decisions, hard debugging, second-opinion reviews | Opus, medium or high |

Use a subagent when work can run in parallel or would flood the main context; small tasks
are cheaper done inline.

### Commits

Commit early and often in small steps, on a branch off `main`. Every push runs the
**Build ISO** workflow (pushes that only touch docs or Markdown skip it). Ask the owner when a decision is theirs to make.

Commit messages end with exactly one trailer, `Co-Authored-By: Claude Opus 5.6
<noreply@anthropic.com>`; no session link or other trailers (the owner's rule). When Codex
wrote the change (tests), say so in the body: "Written by Codex, reviewed by Claude."

### Private notes

The owner's private project notes live in their Obsidian vault, outside this repo:
`~/obsidian-vault/Projects/VesperOS/`, with `VesperOS.md` beside that folder as the front page.
It is the default place for project information: status, decisions, design choices, gotchas and
open questions. Look there first, and when a decision is made or revisited, update the matching
note in the same session. The vault syncs itself to a private GitHub repo; never put keys or
tokens in it. Keep notes short; add a new note rather than growing one too far. Codex and
subagent prompts must say not to read `~/obsidian-vault` (Codex sends what it reads to OpenAI).

## Useful commands

```sh
make lint   # sh -n over all scripts, plus shellcheck if installed
make test   # run tests/shell/*.sh
make iso    # build the ISO in a trixie container (needs Docker, ~15 GB disk)
make run    # boot the newest ISO in QEMU
```

## Conventions

- Keep scripts POSIX `sh` unless there is a reason not to.
- Hooks in `config/hooks/live/` run inside the chroot; they must be idempotent and must
  not need a running init system or working iptables.
- Anything user-visible must work with AI turned off.
- Do not claim features that are not implemented in `README.md`.
- Every file we write starts with its header: name, summary, author, date, license
  (`CONTRIBUTING.md`, "What every file starts with"; `tests/shell/file_headers_test.sh` checks).

## Design reference

An interactive desktop prototype (launcher, dock, settings, light and dark, accent
colors) exists as a Claude artifact: https://claude.ai/artifact/8otZgeGEU6XJA9jCxBehmH
Use it as the visual target for the launcher and Settings layouts.
