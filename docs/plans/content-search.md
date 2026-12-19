# Plan: search inside documents

Status: draft v1, 2026-12-19. Not yet critiqued by Codex; that happens before step 1
starts. Library facts were checked on crates.io, RustSec, sqlite.org, packages.debian.org
and KRunner 6.13's source on that date (see "Checked, and not checked" at the end).

Roadmap item (Milestone 4): "Search inside documents (their text), optional and off by
default; works with AI off". It builds on `vesper-search` (`docs/plans/M3-search-daemon.md`)
and needs no AI: it is the "text search" layer that M4's semantic search sits on
(`docs/plans/M4-ai.md`, "Data").

## Goal

Typing a word or phrase in the launcher also finds documents that contain it, with a
short snippet of the text around the match. Off by default. When it is on, Vesper reads
the text of a few document types in the folders the user already indexes, keeps it in a
local index, does that work only on AC power while the user is away, never reads secret
places, and deletes the index when it is turned off.

## Decisions

### 1. Ours, in vesper-search; not Baloo's content indexing, not KFileMetaData

Baloo already indexes content, and Vesper sets it to names only
(`/etc/xdg/baloofilerc`). Turning that on is not the answer, for the M3 reasons: no
query-time exclusions, indexing on battery, one global switch, and a second index next to
ours.

Reusing Baloo's extractors (KFileMetaData, `libkf6filemetadata-bin` 6.13 in trixie:
plain text, ODF, OOXML, EPUB, Poppler, FB2, MOBI, PO, XML, legacy Office) was considered.
The trade-off:

- **For KFileMetaData:** many formats at once, maintained by KDE, already installed with
  Baloo, LGPL (fine to link from a helper).
- **Against:** it needs a C++/Qt helper, our first, with its own build; extractors open the
  file by path themselves (we want to pass an already-checked file descriptor); a Qt process
  per file costs more memory and start-up time, and loads plugins we don't use (FFmpeg,
  Exiv2, TagLib) unless filtered; its syscalls are harder to restrict; behaviour changes
  with each KF6 update.

**Decision:** our own extractors in Rust for text, ODF, OOXML and EPUB (a ZIP of XML, which
is little code), and Poppler's `pdftotext` for PDF (the same library KFileMetaData's PDF
plugin uses). Revisit KFileMetaData if users ask for legacy `.doc`, MOBI or FB2.

If the launcher uses Baloo (the trial is off), Vesper's content search does nothing; Baloo's
own settings stay as they are.

### 2. Formats, in order

| Group (policy name) | Types | How | Step |
|---|---|---|---|
| `text` | `text/plain` and its subclasses in shared-mime-info (Markdown, source code, shell, JSON, YAML, TOML, CSV, ...), minus HTML and SVG | UTF-8 (BOM stripped), UTF-16 with a BOM; anything else is skipped | 1 |
| `office` | ODF text, spreadsheet, presentation (`.odt .ods .odp`, and flat `.fodt`); OOXML (`.docx .xlsx .pptx`) | own ZIP reader + `quick-xml` | 5 |
| `ebook` | EPUB 2 and 3 | own ZIP reader, `container.xml` to the OPF spine, XHTML through `quick-xml` | 5 |
| `html` | `.html .htm` | tag stripper on `quick-xml`'s lenient mode | 5 |
| `pdf` | PDF | `pdftotext` from `poppler-utils` | 6 |

- The type comes from the name (the daemon's `globs2` table, as for categories). Which types
  are subclasses of `text/plain` is read from `/usr/share/mime/subclasses`, transitively;
  step 1's test lists what that covers on trixie and adds a short allowlist for any
  common type it misses.
- Binary check for `text`: a NUL byte in the first 8 KiB, or more than 1% invalid UTF-8,
  skips the file.
- Out of scope: legacy encodings (Windows-1252, Shift_JIS; would need `encoding_rs`, which
  adds BSD-3-Clause), legacy Office, RTF, OCR of scanned PDFs or images, encrypted PDFs or
  ODF (skipped, counted).

**Libraries** (Rust 1.85, trixie's; licenses within `deny.toml`'s list):

| Crate | Version | License | Why |
|---|---|---|---|
| `quick-xml` | 0.41.0 (newest for 1.85; 0.42 needs 1.86) | MIT | XML events, no DTD or custom entity expansion. 0.41.0 is the version that fixes RUSTSEC-2026-0194 and -0195 (quadratic attribute check, namespace allocation). |
| `miniz_oxide` | 0.9.x | MIT OR Zlib OR Apache-2.0 | raw inflate for our ZIP reader |
| `unicode-normalization` | 0.1.26 | (MIT OR Apache-2.0) AND Unicode-3.0 | NFC before indexing |

**Not the `zip` crate:** its fixes for RUSTSEC-2026-0545 to -0548 and -0429 are in 9.0 and
later, which need Rust 1.89; 7.3.0 is the last for 1.85. We would only use reading, but
-0548 (local and central header names differing) is about reading, and `cargo deny` would
need four ignores. A read-only reader of the central directory (stored and deflate only,
no encryption, no ZIP64 past the caps) is about 300 lines and is fuzzed (step 5). Move to
`zip` 9.x when Vesper's Rust is 1.89 or newer.

**Not `pdf-extract`/`lopdf`** (MIT, pure Rust): weaker text from CID fonts and many more
crates; `pdftotext` is the standard, gets Debian security updates (trixie:
25.03.0-5+deb13u4), and runs as a separate program, so its GPL doesn't touch
vesper-search's still-open license. `poppler-utils` is added to the package list in step 6.

### 3. Extraction runs in a separate, stricter sandbox

Every file is untrusted: parsers crash, loop, or allocate without limit; archives can be
bombs; a PDF can be crafted to hit a Poppler bug.

- **The daemon never parses a file.** Its extraction thread (idle priority, like the
  writer) opens the file through its folder's handle with `O_RDONLY | O_NOFOLLOW |
  O_NONBLOCK | O_NOCTTY` (and `O_NOATIME`, falling back without it), checks with `fstat`
  that it is a regular file, under the size cap, and the same inode, size and mtime as the
  index row, and passes **only the file descriptor** to a worker.
- **The worker** is `vesper-search extract-worker`, in its own user unit:
  `vesper-search-extract.socket` (`ListenStream=%t/vesper/extract.sock`, `Accept=yes`,
  `MaxConnections=2`) starts one `vesper-search-extract@.service` per connection, so each
  file (each batch of small text files, see below) gets a fresh process and its own
  cgroup. The daemon sends the fd with `SCM_RIGHTS`; the unit sees no home at all:
  - `ProtectHome=yes`, `ProtectSystem=strict`, `PrivateTmp=yes`, `PrivateNetwork=yes`,
    `RestrictAddressFamilies=AF_UNIX`, `NoNewPrivileges=yes`, `MemoryDenyWriteExecute=yes`,
    `LockPersonality=yes`, `RestrictRealtime=yes`, `RestrictSUIDSGID=yes`,
    `SystemCallArchitectures=native`, `SystemCallFilter=@system-service`;
  - `MemoryMax=768M` with `LimitAS=1G` as a fallback if the memory controller isn't
    delegated, `TasksMax=4`, `LimitFSIZE=0`, `LimitCORE=0`, `LimitNOFILE=32`,
    `LimitCPU=60`, `RuntimeMaxSec=120`;
  - `CPUSchedulingPolicy=idle`, `IOSchedulingClass=idle`, `Nice=19`, `OOMScoreAdjust=1000`;
  - stdout and stderr to `null`: nothing a parser prints reaches a log.
- **In the worker**, before parsing: for our own parsers a seccomp filter written by hand
  with `libc` (as `idle.rs` writes Wayland by hand; no crate) allowing only `read`,
  `write`, `close`, `fstat`, `lseek`, `mmap`/`munmap`/`mremap`/`brk`/`madvise`, `futex`,
  signal returns, `clock_gettime`, `getrandom` and exit; anything else kills the process.
  PDF can't take that filter (`pdftotext` is exec'd with the fd as stdin: `pdftotext -enc
  UTF-8 -l 1000 - -`), so it relies on the unit sandbox above.
- **Caps, enforced by the worker and again by the daemon:**
  - input: `text` files over 16 MiB are skipped (logs, data dumps), and only the first
    2 MiB is read; ZIP formats and PDF up to 256 MiB;
  - ZIP: at most 10,000 entries, only the members the format needs, each read through a
    limit of `min(declared size, 64 MiB)`, 256 MiB inflated in total, nested archives and
    embedded objects ignored; XML depth at most 256;
  - output: 1 MiB of text per file (UTF-8); longer text is cut and the file marked
    "partly indexed";
  - time: 30 s wall clock per file, measured by the daemon, which then closes the
    connection and has systemd stop the instance (`RuntimeMaxSec` is the backstop).
- **The daemon trusts nothing that comes back:** it checks the length-framed reply,
  validates UTF-8, drops control characters, applies the cap, and runs the secret check
  (decision 6) before anything is stored.
- **A file that fails** (crash, timeout, cap, bad reply, encrypted) is recorded with the
  reason, its inode, size and mtime, and the extractor version, and is not tried again
  until one of those changes. A crash loop is impossible by construction.
- **Batching:** a connection carries one file of `office`, `ebook`, `html` or `pdf`, or up
  to 64 small (under 256 KiB) `text` files, so a source tree doesn't start 100,000 units.
- **Tests and the CLI** run the same worker as a direct child (`socketpair`, the worker
  lowering its own rlimits and installing seccomp); only the daemon in the image uses the
  socket unit.

### 4. The index

M3 chose SQLite FTS5 (Debian's `libsqlite3` 3.46). Content goes in **a second database
file**, `$XDG_STATE_HOME/vesper/search/content.sqlite`, beside `index.sqlite`, attached
to the writer's and the reader's connections:

- turning content search off deletes one file and its side files, leaving names alone;
- either schema can change without rebuilding the other;
- its own `application_id` (`VSC1`), owner and mode checks, the same lock, as M3's index.

**Schema** (keys are `entries.id`, so a rename or a moved folder costs nothing):

- `meta`: schema version, the names index's incarnation (a mismatch, after a names rebuild,
  means the content index is rebuilt too), and one extractor version per group.
- `docs(id, ino, size, mtime, grp, ver, state, bytes)`: one row per file tried. `state` is
  `ok`, `partial`, `empty`, or a skip/failure reason.
- `chunks(id INTEGER PRIMARY KEY, doc, seq, text)`: the text in chunks of about 8 KiB,
  split at a paragraph or space. Chunks keep snippets cheap (snippet() reads one chunk,
  not a 1 MiB document) and are the unit M4's embeddings will use.
- `texts`: `fts5(text, content='chunks', content_rowid='id', tokenize="unicode61
  remove_diacritics 2 categories 'L* N* Co M*'")`, `detail=full` (phrases are needed,
  below), kept by triggers as `names` is, with FTS5 `secure-delete` and SQLite
  `secure_delete` on. (`contentless_delete` tables can't take `secure-delete`, per the
  FTS5 docs, so the text is stored: it is also what snippets come from.)
- `pending(id, mtime)`: files waiting for extraction, newest first.

**Text before it is stored** (the same function for documents and queries, so they always
agree, the lesson of M3's "one case folding"):

1. NFC, with combining runs capped at 30 marks (Unicode's stream-safe limit: no
   quadratic reordering on hostile text).
2. Scripts written without spaces (Han, Hiragana, Katakana, Thai, Lao, Khmer, Myanmar):
   a zero-width space (U+200B, a separator for `unicode61`) is put before each base
   character, so each one is a token and a query becomes a phrase of them. That finds any
   substring, like Lucene's CJK bigrams, without a custom tokenizer (rusqlite 0.40 has no
   FTS5 tokenizer API, and an FFI one would be unsafe code in the query path). Snippets
   drop the U+200B again.
3. `unicode61` then folds case and removes Latin diacritics (`résumé` finds `resume`);
   `M*` in its categories keeps Devanagari and other combining marks inside words instead of
   splitting at them. No stemming (Porter is English only).

**Size:** 1 MiB of text per file, and a total budget, default **1 GiB** on disk for
`content.sqlite` (a policy setting). SQLite's own test puts a `detail=full` index at about
45% of the text, so the budget holds roughly 650 MiB of text; step 1 measures ours. The
queue runs newest first; when the budget is reached, a newer file's text replaces the
oldest files' text (their `docs` rows say `evicted`), and a file older than everything
indexed is not added. Status reports it.

**Kept current:**
- The names writer applies events as today. When a file's inode, size or mtime changes,
  or it is deleted, excluded or moved under a skipped folder, its `docs` row and chunks
  are deleted **in the same batch** (old text is not searchable a minute longer than the
  file says), and a changed file is queued.
- At start, rows whose id is no longer in `entries` are deleted (an anti-join), so a crash
  between the two files' commits can't leave text behind.
- An extractor version raised for a group queues that group's files again; their old text
  stays until the new text replaces it (the file itself hasn't changed).
- After deletes, the WAL is checkpointed with M3's retry rules.

**Ranking and snippets:**
- Content is searched when the name text (after filters) has 3 or more characters, or 2
  if it holds a character from the scripts in step 2 above. Up to 8 words; each is a quoted
  phrase, the last one a prefix (`"word"*`), joined with AND, all within one chunk.
- `SELECT ... WHERE texts MATCH ? ORDER BY rank LIMIT 200`, grouped by document in Rust
  (best chunk wins), then the same filters as names (`ext:`, `type:`, `in:`, `file:`;
  `folder:` gives no content results) and the same checks as any result: `showable`, the
  content rules, and the `docs` row still matching the entry's inode, size and mtime.
- A query-time budget: rusqlite's `progress_handler` (feature `hooks`) stops the content
  query after about 25 ms, and the reply then has names only. The names search keeps its
  M3 targets (median 20 ms, p95 50 ms).
- Results: name matches keep their tiers and come first. Content-only results follow,
  by bm25 then newest, at `categoryRelevance` Low and below every name result's
  relevance. Of 20 results, content gets up to 8, and at least 5 whenever it has matches
  (names then keep 15). A file found by both shows once, at its name tier, with the
  snippet.
- Snippet: FTS5 `snippet()` on the best chunk with private marker characters, then in
  Rust: center on the first match, about 80 characters, whitespace collapsed, U+200B and
  control characters removed, the markers dropped (the launcher shows plain text).

### 5. Privacy and power

- **Off by default.** Policy key `content=false`; nothing is opened, queued or created
  until the user turns it on (Settings or `ctl`). Turning on asks first, with a statement
  of what is stored and where (step 4's text).
- **Off deletes.** `SetContent(false)` replies once `content.sqlite` and its side files are
  gone, as `SetEnabled(false)` does; the page confirms first and offers Retry when it
  can't confirm. Turning file search off deletes both indexes.
- **The user chooses** groups (`content_types`, default all that are built) and folders
  whose names are indexed but whose text isn't (`content_exclude`), on top of the names
  exclusions.
- **Never read, whatever the folder settings** (decision 6), checked when queuing, when
  opening, and at query time:
  - anything below a hidden file or folder, even with `hidden=true` for names. That covers
    `~/.ssh`, `~/.gnupg`, `~/.password-store`, `~/.local/share/keyrings`,
    `~/.local/share/kwalletd`, `~/.pki`, `~/.mozilla`, `~/.config/BraveSoftware`,
    `~/.var/app` (Flatpak data, browser profiles included) and the XDG folders;
  - those XDG folders and `$GNUPGHOME`, `$PASSWORD_STORE_DIR` wherever they point, and
    every mount M3 skips (Plasma Vaults, network shares);
  - key and secret files by name: `id_rsa`, `id_dsa`, `id_ecdsa`, `id_ed25519` (and other
    `id_*` without `.pub`), `*.pem *.key *.p12 *.pfx *.kdbx *.kdb *.gpg *.pgp *.asc *.age`,
    `credentials`, `known_hosts`, `authorized_keys`;
  - any text holding a private-key block (`-----BEGIN ... PRIVATE KEY-----`, OpenSSH and
    PGP private key headers): the whole file is dropped, not just the block;
  - folders holding a `CACHEDIR.TAG` (Cargo's `target`, many caches), and folders named
    `node_modules`, `__pycache__` or `site-packages` (owner question 5).
- **Logs:** counts and timings only; no text, snippet, query or path (M3's logging test
  extended to content).
- **Power:** extraction runs only on AC power while the session is idle (M3's sources,
  unknown counts as battery), including the first pass; it pauses within 2 s of input or
  unplugging. Deletes of stale text happen at once, on any power. One worker at a time,
  idle CPU and I/O class, plus a pause between files so NVMe's `none` scheduler doesn't
  hide the load.
- **Disk encryption:** on an unencrypted install the content index is a readable copy of
  the text; the statement says so (as M4's choice screen does for AI data).

### 6. Interfaces

- **Policy file** (`search.conf`, unknown keys already ignored by older builds):
  `content=true|false`, `content_types=text,office,ebook,html,pdf`, `content_exclude=PATH`
  (repeatable, escaped as `exclude`), `content_max_mb=1024`.
- **`org.vesper.Search1`** (methods added, none changed):
  - `Policy()` gains `content`, `contentTypes` (`as`), `contentExcludes` (`as`),
    `contentMaxMb` (`u`).
  - `Status()` gains `content` (`off`, `waiting`, `reading`, `current`, `full`, `paused`,
    `deleting`, `error`), `content_docs`, `content_pending`, `content_failed`,
    `content_bytes`, `content_max_bytes`.
  - `SetContent(b)`, `SetContentTypes(as)`, `AddContentExclude(s)`,
    `RemoveContentExclude(s)`, `SetContentMaxMb(u)`; same path rules and error names as
    the M3 methods; no path or text in error messages.
- **KRunner (`Match`):** content results as above; `subtext` is `“snippet” · ~/Folder`
  (KRunner 6.13 reads only `urls`, `category`, `subtext`, `multiline`, `actions` and
  `icon-data` from a D-Bus match). Ids, `Run` and "Open Containing Folder" are unchanged.
- **Launcher:** no change planned. Its second line elides in the middle (right for paths);
  step 3 checks a snippet with screenshots and, if the middle cut hides the match,
  switches file rows to eliding at the end.
- **`vesper-search ctl content on|off | types LIST | skip PATH | unskip PATH | max MB`**,
  and `ctl status` gains the content lines. Offline, as M3: policy edits go to the file,
  `content off` deletes `content.sqlite` under the writer lock.
- **`vesper-search query`** prints a snippet line under content results.

## Steps (one PR each)

1. **Content store and plain text, offline.** No daemon, D-Bus or image change.
   - `content.sqlite` (schema, `application_id`, owner and mode checks, the incarnation
     link, secure delete), chunking, the text function (NFC, U+200B segmentation), the
     `texts` table and triggers, snippets, ranking of content results and their merge
     with name results (library only).
   - `extract-worker` for the `text` group: the framed protocol, caps, the hand-written
     seccomp filter, self-applied rlimits; the daemon-side checks of a reply.
   - The never-read rules and the secret check, as a module beside `rules.rs`.
   - Policy keys parsed and written (`content` stays false by default).
   - `vesper-search index --content` and `query` on a `--db` given explicitly (tests and
     measurement); with the default index the daemon remains the only writer, as now.
   - Measure on a generated tree (10,000 text files, real-looking prose in several
     scripts): index size per MiB of text, worker throughput direct and per process,
     query time for common, rare and absent words.
   - Tests (Rust, Codex): normalisation agreement (the same text found by its own
     substrings in Latin, accented Latin, Greek, Cyrillic, Devanagari, Chinese, Japanese,
     Thai); phrase and prefix queries; quotes, `*`, `AND`, `NEAR` in a query searched as
     plain text; a deleted document's unique word absent from the bytes of
     `content.sqlite` and its WAL after checkpoint; the incarnation mismatch rebuilds;
     every never-read path and name, including with `hidden=true` and a root inside
     `~/.config`; a private key inside a long text file drops the file. Hostile input to
     the worker: NUL bytes, invalid UTF-8, UTF-16 without BOM, a 3 GiB sparse file, a FIFO
     and a device named `.txt` (refused before the worker), a link swapped in after
     queuing, a file growing or truncated while read, a 20 MiB single line, 100,000
     combining marks. Fault hooks behind a Cargo feature that the `.deb` never enables
     (spin, allocate without end, crash, write garbage, try to `open` a file): the daemon
     side records the failure, never retries an unchanged file, and the `open` case is
     killed by seccomp.
   - Risks: the size factor may be worse than SQLite's email test (the budget default is
     then revised before step 2); `M*` in `categories` could split or join tokens in a way
     tests don't cover for some script.
2. **In the daemon and the image, off.** The extraction thread, the queue, AC and idle,
   live deletes, re-extraction on version change, the budget and eviction; the socket and
   template units; `org.vesper.Search1` additions; `ctl content`; Status counts. In the
   ISO with content off. Tests: Rust on a private bus (turn on, a sentence found, the file
   edited and its old text gone at once, off deleting the file; Status states); worker
   killed mid-file; a `sh` test of both units' sandbox options (as
   `tests/vesper_search_unit_test.sh`). Boot test: `ctl content on`, a file with a unique
   sentence, the sentence found by `query`. VM checks: `ProtectHome=yes` and `MemoryMax`
   in user units on trixie's systemd, the worker unable to see home, start cost per
   connection. Risk: per-connection start cost too high for text-heavy homes (then raise
   the batch size).
3. **In the launcher.** `Match` merges content results with snippets; the 25 ms budget;
   relevance. Tests: the `a(sssida{sv})` reply with snippet subtext, the merge rules, the
   budget (a slow query injected), no text in error replies. Gate: in the VM with 10,000
   documents indexed, `Match` median and p95 within M3's targets with content on.
   Screenshot of a content result for the README.
4. **Settings.** A "Search inside documents" section on the File Search page, shown while
   Vesper's search is in use and on: the switch (off), and before turning on, a dialog:
   "Vesper will read the text of documents in the folders above (text and code for now)
   and keep a copy in an index on this computer, in ~/.local/state/vesper/search. It never
   reads hidden folders, passwords, keys or browser data. It reads only while the computer
   is plugged in and you're away. Nothing leaves this computer. If your disk isn't
   encrypted, the copy is as readable as the files." File-type checkboxes, "Folders whose
   text isn't read", status ("Reading documents, N waiting", "Waiting until you're away",
   "N documents, X MB of Y", "Full: the oldest documents' text makes room"), turn-off
   confirmation with Retry. Tests: the QML test harness of step 3a (each call and its
   arguments, the dialog before `SetContent(true)`, the unconfirmed-delete warning
   outliving Back); README.
5. **Office, EPUB and HTML.** The ZIP reader, the XML walkers, the `office`, `ebook` and
   `html` groups. Tests: real files made by LibreOffice and by `python3 -m zipfile` in the
   test (no binary fixtures committed); hostile ZIPs: a member inflating far past its
   declared size, 1 GiB of zeros, overlapping members, a central directory pointing past
   the end, 100,000 entries, ZIP64 fields, encrypted members, a local header name
   differing from the central one (the central one wins); hostile XML: billion laughs,
   external entities, 10,000-deep nesting, a 50 MiB attribute. A `cargo fuzz` target for
   the reader, run in CI for a fixed time. Risk: XLSX and ODS cell text without layout
   reads poorly in snippets.
6. **PDF.** `poppler-utils` in the package list (the 0440 hook checks `pdftotext`), the
   `pdf` group through the worker. Tests: text PDFs, a scanned PDF (empty, counted), an
   encrypted one, a truncated one, a page-tree loop, 5,000 pages (cut at 1,000), and a
   PDF that makes `pdftotext` run past 30 s (killed, recorded). Risk: Poppler bugs; they
   stay inside the worker unit, and Debian's security updates fix them.

Each step that adds a group raises nothing for files already read: groups start at
version 1, and a version bump re-reads only that group.

## Tests, overall

- Rust tests in `src/vesper-search/tests/`, written by Codex from each step's spec; Linux
  only where seccomp, sockets or D-Bus are involved, portable elsewhere (macOS runs the
  worker without seccomp).
- `tests/*.sh` (POSIX `sh`): the units' sandbox options, the package list and hook checks,
  the Settings page staging.
- Hostile files are generated by the tests in a `mktemp -d` folder, never committed.
- The boot test proves the path end to end (a sentence found in the launcher, step 3).

## Open questions for the owner

1. **Budget:** 1 GiB by default, oldest documents' text dropped first when full. Or stop
   adding when full, or a share of free disk?
2. **PDF in v1** (step 6): adds `pdftotext`, a C parser of untrusted files, inside the
   stricter sandbox. Recommended yes; PDF is the most common document type.
3. **Hidden files:** content never reads hidden files, even when names include them.
   Confirm there should be no way to turn that on.
4. **Changed files wait for idle:** a file edited now is findable by its new text only
   after the next idle period on AC (its old text disappears at once). Alternatively,
   small text files could update on AC while the user is active.
5. **Default skipped folders for text:** `CACHEDIR.TAG` folders, `node_modules`,
   `__pycache__`, `site-packages`. Add or remove any?
6. **Result share:** content results after name results, up to 8 of 20 and at least 5 when
   there are any. Or a separate "In documents" category the launcher shows apart?
7. **Legacy encodings** (Windows-1252, Shift_JIS, GBK): leave out of v1, or add
   `encoding_rs` (adds BSD-3-Clause to the allowed licenses)?

## Checked, and not checked

Checked on 2026-12-19:
- FTS5 (sqlite.org): `contentless_delete` since 3.43 and no `secure-delete` on such tables;
  `secure-delete` since 3.42; `unicode61`'s `remove_diacritics 2` and `categories`
  (default `L* N* Co`, glob forms allowed); trigram needs 3 characters; `detail` sizes
  (743 MiB full, 340 column, 134 none, for 1,636 MiB of email); snippet and highlight need
  the text, so contentless tables can't give snippets.
- crates.io: versions, licenses and MSRVs in the table above; `zip` 7.3.0 is the newest
  for Rust 1.85 and its 2026 advisories are fixed only in 9.x (RustSec); `quick-xml` 0.41.0
  fixes both 2026 advisories.
- docs.rs: rusqlite 0.40's `progress_handler` (feature `hooks`), no FTS5 tokenizer API.
- packages.debian.org: `poppler-utils` 25.03.0-5+deb13u4 and `libkf6filemetadata-bin`
  6.13.0 (its extractor list) in trixie.
- KRunner 6.13 `dbusrunner.cpp`: the six match properties read.

Not checked (each is a step's first task):
- `pdftotext - -` reading a seekable fd on stdin with Poppler 25.03 (the man page says `-`
  reads stdin; not run).
- `ProtectHome=yes`, `MemoryMax=` and `Accept=yes` socket units in trixie's user manager
  (memory controller delegation), and the cost of starting one instance per connection.
- Which types `/usr/share/mime/subclasses` makes subclasses of `text/plain` on trixie.
- Our index size factor; SQLite's figure is for email.
- `miniz_oxide` 0.9 builds with Rust 1.85 (no `rust-version` declared; edition 2021).
