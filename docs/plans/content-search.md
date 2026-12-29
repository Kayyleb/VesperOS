# Plan: search inside documents

Status: draft v3, 2026-12-22. v2 took up a critique of v1 (18 findings); v3 takes up an
independent review of v2 and what step 1a measured (PR #43,
`docs/benchmarks/content-search-1a-results.md`), and since then the owner's decisions of
2026-12-22 and the test of pairs of letters
(`docs/benchmarks/content-search-cjk-results.md`). Codex was at its usage limit for all of it. Library facts were checked on
crates.io, RustSec, sqlite.org, packages.debian.org, Debian's kernel config and KRunner
6.13's source on that date (see "Checked, and not checked" at the end).

Roadmap item (Milestone 4): "Search inside documents (their text), optional and off by
default; works with AI off". It builds on `vesper-search` (`docs/plans/M3-search-daemon.md`)
and needs no AI: it is the "text search" layer that M4's semantic search sits on
(`docs/plans/M4-ai.md`, "Data").

## Goal

Typing a word or phrase in the launcher also finds documents that contain it, with a
short snippet of the text around the match. Off by default. When it is on, Vesper reads
the text of a few document types in the folders the user already indexes, keeps it in a
local index, does that work only on AC power while the user is away, skips secret places
and files that look like secrets, and deletes the index when it is turned off.

## Decisions

### 1. Ours, in vesper-search; not Baloo's content indexing, not KFileMetaData

Baloo already indexes content, and Vesper sets it to names only
(`/etc/xdg/baloofilerc`). Turning that on is not the answer, for the M3 reasons: no
query-time exclusions, indexing on battery, one global switch, and a second index next to
ours.

Reusing Baloo's extractors (KFileMetaData, `libkf6filemetadata-bin` 6.13 in trixie:
plain text, ODF, OOXML, EPUB, Poppler, FB2, MOBI, PO, XML, legacy Office) was considered.

- **For:** many formats at once, maintained by KDE, already installed with Baloo, LGPL.
- **Against:** our first C++/Qt helper and its build; extractors open the file by path
  (we pass an already-checked descriptor); a Qt process per file costs more memory and
  start-up; it loads plugins we don't use (FFmpeg, Exiv2, TagLib) unless filtered; its
  system calls are harder to restrict; behaviour changes with each KF6 update.

**Decision:** our own extractors in Rust for text, ODF, OOXML, EPUB and HTML, and Poppler's
`pdftotext` for PDF (the library KFileMetaData's PDF plugin uses). Revisit KFileMetaData if
users ask for legacy `.doc`, MOBI or FB2.

### 2. Formats, in order

| Group (policy name) | Types | How | Step |
|---|---|---|---|
| `text` | `text/plain` and its subclasses in shared-mime-info (Markdown, source code, shell, JSON, YAML, TOML, CSV, ...), minus HTML, SVG, XML and RTF, and minus mail, calendars and contacts (`.eml .mbox .ics .vcf` and the like, which shared-mime-info also counts as plain text; the owner's decision, below) | UTF-8 (BOM stripped), UTF-16 with a BOM; anything else is skipped | 1b |
| `office` | ODF text, spreadsheet, presentation (`.odt .ods .odp .fodt`); OOXML (`.docx .xlsx .pptx`) | own ZIP reader + `quick-xml` | 4 |
| `ebook` | EPUB 2 and 3 | own ZIP reader, `container.xml` to the OPF spine, XHTML through the stripper for `html` | 4b |
| `html` | `.html .htm .xhtml` | own small stripper (below), not an XML parser | 4b |
| `pdf` | PDF | `pdftotext` from `poppler-utils`, with `poppler-data` for CJK fonts' encodings | 6 |

- The type comes from the name (the daemon's `globs2` table, as for categories).
  Subclasses of `text/plain` are read from `/usr/share/mime/subclasses`, transitively;
  step 1b's test lists what that covers on trixie and adds a short allowlist for any
  common type it misses.
- `text` binary check: a NUL byte in the first 8 KiB, or more than 1% invalid UTF-8,
  skips the file.
- HTML stripper: UTF-8, or UTF-16 with a mark (another `charset` skips the file, unless it has
  only ASCII's letters and that encoding writes those the same); tags dropped;
  `script`, `style` and comments dropped with their contents; unclosed tags end at the
  next `>` or the file's end; numeric references and the HTML 4 named entities decoded,
  others left as text.
- Out of scope: legacy encodings (decided), legacy Office, RTF, OCR of scanned
  PDFs or images, encrypted PDFs or ODF (skipped, counted).

**Libraries** (Rust 1.85, trixie's; licenses within `deny.toml`'s list):

| Crate | Version | License | Why |
|---|---|---|---|
| `quick-xml` | 0.41.0 (newest for 1.85; 0.42 needs 1.86) | MIT | XML events, no DTD or custom entity expansion. 0.41.0 fixes RUSTSEC-2026-0194 and -0195 (quadratic attribute check, namespace allocation). |
| `miniz_oxide` | 0.9.x | MIT OR Zlib OR Apache-2.0 | raw inflate for our ZIP reader |
| `unicode-normalization` | 0.1.26 | (MIT OR Apache-2.0) AND Unicode-3.0 | NFC before indexing |

Landlock and seccomp are done by hand through `libc` (as `idle.rs` does Wayland), no crates.

**Not the `zip` crate:** its fixes for RUSTSEC-2026-0545 to -0548 and -0429 are in 9.0 and
later, which need Rust 1.89; 7.3.0 is the last for 1.85. -0548 (local and central header
names differing) concerns reading, and `cargo deny` would need four ignores. A read-only
reader of the central directory (stored and deflate only, no encryption, ZIP64 only
within the caps) is about 300 lines. Move to `zip` 9.x when Vesper's Rust is 1.89 or newer.

**Not `pdf-extract`/`lopdf`** (MIT, pure Rust): weaker text from CID fonts and many more
crates. `pdftotext` is the standard and runs as a separate program. Debian fixes its serious
bugs, but not all of them: its tracker lists 22 open CVEs for trixie's 25.03.0-5+deb13u4,
one a heap overflow left for later (in the renderer, which text extraction shouldn't
reach). **So the sandbox below is the defence, not the updates.** The same goes for our own
ZIP, XML and HTML parsers: their fixes reach people only through Vesper's package
repository, so steps 4 and 6 don't ship before that works (`docs/plans/updates.md`).

### 3. Extraction in a separate worker, confined three ways

Every file is untrusted: parsers crash, loop or allocate without limit; archives can be
bombs; a PDF can be crafted to hit a Poppler bug. A worker running as the user can reach
the user's files through `/proc/<pid>/root` of any process outside its namespace, and the
session bus through the same path, so systemd's `ProtectHome=` alone confines nothing.
Confinement comes from Landlock and seccomp inside the worker, with the unit's options
as an extra layer.

- **The daemon never parses a file.** Its extraction thread (idle priority) opens the file
  through its folder's handle with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY` (and
  `O_NOATIME`, falling back without it), checks with `fstat` that it is a regular file
  under the size cap and the same file as its row (decision 4, "Kept current"), and
  passes **only the descriptor** to a worker.
- **The worker** is `vesper-search extract-worker`. Two socket units (`Accept=yes`,
  `MaxConnections=2`) start one service per connection, each in its own cgroup:
  `vesper-search-extract@.service` for our own parsers and
  `vesper-search-extract-pdf@.service` for `pdftotext`. Two, because each worker confines
  itself before it reads any request, so what it may do has to follow from which one it
  is, not from the request.
- **Landlock** (Linux 6.12, ABI 6; Debian trixie's kernel has `landlock` first in
  `CONFIG_LSM`, so it is on by default). Before reading any request the worker sets
  `no_new_privs` and a ruleset that handles every filesystem right ABI 6 knows. The
  parsers' worker grants none. The PDF worker grants reading and executing under `/usr`
  and reading `/etc/ld.so.cache`, `/etc/localtime` and `/etc/fonts`, nothing else. With ABI 6
  scoping it also blocks abstract Unix sockets and signals to processes outside the
  sandbox. Landlock also stops ptrace of outside processes. The ruleset survives `exec`,
  so it holds for `pdftotext`. If Landlock isn't available (another kernel, `lsm=` set by
  hand), the worker says so: the daemon then refuses the `pdf` group (Status gives the
  reason) and runs the others, which seccomp alone confines (below).
- **seccomp**, a filter written by hand, checking `AUDIT_ARCH` (x86_64 or aarch64, with
  the numbers from `libc`'s `SYS_*`) and refusing x32 numbers (`__X32_SYSCALL_BIT`);
  on any other architecture the worker refuses to run.
  - Our own parsers: an allowlist of `read`, `write`, `recvmsg`, `sendmsg`, `close`,
    `fstat`, `statx`, `newfstatat` (fd only), `lseek`, `mmap`, `munmap`, `mremap`,
    `mprotect` (exec is refused by `MemoryDenyWriteExecute`), `brk`, `madvise`, `futex`,
    `rt_sigreturn`, `rt_sigprocmask`, `sigaltstack`, `clock_gettime`, `getrandom`,
    `exit`, `exit_group`. Anything else kills the process. No `open` of any kind, so no
    `/proc` path is reachable even without Landlock. The exact list is settled by step
    1b's tests on both architectures' numbers (CI runs x86_64, the ISO's architecture;
    aarch64 is built, not run).
  - Before exec'ing `pdftotext`: a deny-list (`ptrace`, `process_vm_readv`/`writev`,
    `socket`, `socketpair`, `connect`, `bind`, `memfd_create`, `userfaultfd`, `bpf`,
    `perf_event_open`, `keyctl`, `add_key`, `personality`, `mount` family, `unshare`,
    `setns`, `io_uring_setup`, `io_uring_enter`, `io_uring_register`; `clone3` answered
    with `ENOSYS`, so libc falls back to `clone`, whose namespace flags are refused), on
    top of Landlock and the unit's filter. io_uring matters most: `@system-service` allows
    it, and it can open and connect sockets without calling `socket()` or `connect()`.
- **The unit** adds `RestrictAddressFamilies=none` (the worker's one connection comes from
  systemd, so it needs no `socket()`), `InaccessiblePaths=-/run/dbus`, `ProtectHome=yes`,
  `ProtectSystem=strict`, `PrivateTmp=yes`, `PrivateNetwork=yes`, `NoNewPrivileges=yes`,
  `MemoryDenyWriteExecute=yes`, `LockPersonality=yes`, `RestrictRealtime=yes`,
  `RestrictSUIDSGID=yes`, `SystemCallArchitectures=native`,
  `SystemCallFilter=@system-service @sandbox` (in systemd 257 Landlock's and seccomp's own
  calls are only in `@sandbox`; without it the worker would find no Landlock),
  `SystemCallFilter=~@aio` for io_uring, `RestrictNamespaces=yes`, `MemoryMax=768M` with `LimitAS=1G` in case the
  memory controller isn't delegated, `TasksMax=4`, `LimitFSIZE=0`, `LimitCORE=0`,
  `LimitNOFILE=32`, `LimitCPU=60:61`, `RuntimeMaxSec=120`, `Slice=background.slice`, the lowest I/O priority,
  `Nice=19`, `OOMScoreAdjust=1000`, output to `null`, and `PrivatePIDs=yes` (systemd
  257).
- **Protocol:** one descriptor per frame, sent with `SCM_RIGHTS`, plus a header (group,
  caps). The worker answers each file with a length-framed reply and an end marker, then
  waits for the next. A connection carries one file of `office`, `ebook` or
  `pdf`, or up to 64 `text` and `html` files, one at a time, so a crash or
  timeout blames only the file in flight; the rest go back in the queue.
- **Caps, enforced by the worker and again by the daemon:**
  - input: `text` files over 16 MiB are skipped (logs, data dumps) and only the first
    2 MiB is read; ZIP formats and PDF up to 256 MiB;
  - ZIP: at most 10,000 entries, only the members the format needs, each read through a
    limit of `min(declared size, 64 MiB)`, 256 MiB inflated in total, nested archives and
    embedded objects ignored; XML depth at most 256;
  - output: 1 MiB of text per file; longer text is cut and marked "partly indexed";
  - time: 30 s wall clock per file, measured by the daemon, which then kills the worker.
    **Not by the pid from `SO_PEERCRED`:** on a socket systemd listens on, that is the user
    manager itself, and killing it ends the session. The worker's first message is a hello,
    sent before it gets any file, and the daemon (with `SO_PASSPIDFD` set) takes the pidfd
    the kernel attaches to it, checks that its cgroup is one of the two units, and signals
    only that. No hello within 5 s: the connection is closed, and `RuntimeMaxSec` ends
    the worker, as it does whenever the signal can't be sent. A kill because of a pause or
    unplugging isn't a failure: the file goes back in the queue.
- **The daemon trusts nothing that comes back:** it checks the frames, validates UTF-8,
  drops control characters, applies the cap, runs the secret check (decision 5), and
  `fstat`s the file again: if anything changed (decision 4), the text is thrown away and
  the file is queued again.
- **A file that fails** (crash, timeout, cap, bad reply, encrypted) is recorded with the
  reason, its identity (decision 4) and the extractor version, and isn't tried again until
  one of those changes. A crash loop is impossible by construction.
- **Tests and the CLI** run the same worker as a direct child over a `socketpair`, with
  Landlock and seccomp applied by the worker itself; only the daemon in the image uses the
  socket units. A `socketpair` can't show the `SO_PEERCRED` trap or a filter that blocks
  Landlock, so step 2a also tests a stuck file and "Landlock is on" through the real units.

  Settled when the helper was built (step 1b, first half: `confine.rs`, `extract.rs`,
  `extract_worker.rs`, `text_file.rs`):
  - the list of system calls is shorter than the one above: `read`, `write`, `recvmsg`,
    `close`, `brk`, `mmap` without `PROT_EXEC`, `munmap`, `mremap`, `madvise`, `futex`,
    `clock_gettime`, `getrandom`, `rt_sigreturn`, `exit`, `exit_group`. The rest wasn't
    needed;
  - the helper sets its own limits as well (1 GiB of memory, 60 s of processor time, 32
    files, nothing written) and closes what a parent left open. It marks itself as not
    dumpable, since `LimitCORE=0` doesn't stop a dump that goes to systemd-coredump;
  - its hello says which locks hold, and one that isn't locked in is refused on Linux;
  - one helper reads 64 files at most. One that has been taken over can still give wrong
    text for the files after, so whatever it says before it is asked ends it;
  - a file isn't blamed when its helper was told to stop (logout, Ctrl+C) or ran out of
    processor time that earlier files used. After a SIGKILL, which may have been the kernel
    out of memory, the caller tries the file once more with a new helper;
  - the helper's limit on processor time is 60:61 seconds: a signal that says so at the first, or
    running out would look like any SIGKILL. (In its unit, where it is process 1, the kernel
    skips that signal, and it ends at 61.) And a helper that systemd started isn't the daemon's child, so how it ended
    has to come from somewhere else;
  - a long text is cut between two words;
  - the faults aren't behind a Cargo feature: the test program starts itself as a helper with
    a hostile reader, so there is nothing of them in the package to turn on.

  Settled when the helper was put to use (second half: `documents.rs`, `extract::Helpers`):
  - which files are `text`: the types of decision 2's table, minus PostScript, encoded files
    (`uuencode`, BinHex), LDIF, VPN and Citrix settings, and whatever is a picture, a model or
    a playlist by type. Plus about 50 names that trixie has no type for, or a wrong one: `.ts`
    is a translation there, `.mts` a video, `.jsx`, `.swift`, `LICENSE` and `Dockerfile`
    nothing. Not `.conf`, `.ini`, `.cfg` or `.env`: settings, and many hold passwords;
  - everything is asked twice: whether the file may be read, before it is opened and again
    before its text is stored; whether it holds a secret, in the helper (on all it read) and
    here (on what came back); its identity, before and after. A file changed less than 20 ms
    ago waits that long, as a second change could get the same time;
  - a program that keeps a file mapped in memory can change it a second time without the file's
    times changing, until the kernel has written the first change to the disk: after about 35 s
    with its defaults (it writes what is 30 s old and looks every 5 s). So the service reads a
    file only once its own time on the disk is 60 s old, whatever the index has: inotify doesn't
    tell of such changes (#127). Measured on Debian 13 with ext4: four files that were changed
    all the time for 100 s went 18 s at most without a new time. What stays:
    - without the wait (`ctl content now`, `index --content`), with a slow disk or kernel
      settings that keep changes in memory for longer, and in the live session, whose files are
      never written to a disk, a second change can be missed until the file's next one;
    - a change through a mapping is found when the program closes the file, or at the next check
      of all folders;
  - the folder is opened from `/` down without following a link, then the file from it. The
    file has to be on the same mount as its folder (by mount id: on the live session's overlay
    a file has another device number than its folder);
  - a file that isn't text, is too big or holds a secret is remembered as `skipped`, all alike:
    otherwise the index would list the files with secrets. (Since #235 one with a password is
    `locked`, and one without any text `empty`: "Which files couldn't be read" below.) One that the helper broke on has its
    reason (`crashed`, `timeout`, `bad reply`, `killed`). Files in places that are never read
    aren't in it at all;
  - the pass compares all of a file's identity but the device, so a `chmod` or a rename has it
    read again. Keeping the text there ("Kept current" below) is for 2a, which hears of changes
    one by one;
  - a change to what counts as a secret needs a new `Group::version`, or files read before stay;
  - `index --content` and text results in `query` work only with `--db`. The text index of
    `NAME` is `NAME.content` beside it (`content.sqlite` for `index.sqlite`), and `index`
    without `--content` deletes it. A damaged one is made again: each
    `index --content` checks all of it first (`Store::check_content`), as an index that is up to
    date is hardly read. Until then `query` finds names only and says so. 2a can't afford that
    check at every start; it has to act on damage wherever it shows, in a search or a crawl too;
  - texts of deleted files are taken out even when no helper can be started.

  Settled when the helper got its units (step 2a, first part: `extract_unit.rs`,
  `data/vesper-search-extract.socket` and `@.service`), tried on Debian 13 (systemd 257, Linux
  6.12, ARM) by `tests/extract_unit.rs`:
  - with the unit's options alone, before the helper locks itself in: no file in home, not
    through `/proc/PID/root` either (`PrivateUsers=yes` closes it), nor in `/media`, `/mnt` and
    `/srv`, no bus, no socket of any kind, no network, no io_uring, no other
    program, nothing written. `MemoryMax`, `MemorySwapMax` and `TasksMax` hold in the user's manager;
  - **`PrivatePIDs=yes` stays,** though a start takes 48 ms instead of 34 with it: without it a
    helper could end the user's other programs, and a filter on signals isn't enough (`fcntl`
    with `F_SETOWN` has the kernel send one, `prlimit` takes a program's processor time away).
    Its warning in the journal at almost every second start ("Supervising process ... which is
    not our child") is why the unit has `LogLevelMax=err`;
  - a helper that did its work ends by itself when its connection closes. What went wrong with a
    file is in the index, not in the journal;
  - **no idle class** for processor or disk: beside six busy programs a file of 2 MiB ran into its
    30 seconds, and two were enough for no hello at all; beside 24 programs that read from the
    same disk it took 20. In `background.slice`, whose share is a third of the apps', and with
    the lowest usual disk priority it takes less than 0.1 s, and the user's programs still come
    first;
  - a file that ran out of time while its helper hardly got to work (under a quarter of the time
    as processor time) is tried once more before it is blamed;
  - `SO_PASSPIDFD` has to be set before connecting, or the hello may come without its sender
    (a race that no test shows: it is rarely lost);
  - how a helper ended is known to systemd only, so any that ends while it has a file counts as
    `killed`: the file is tried once more, by a new helper that gets it first;
  - the units are in the package, and nothing but the daemon starts the socket.

  Settled when the daemon began to read (step 2a, second part: `reading.rs`), tried with the real
  units on Debian 13 (ARM):
  - **the thread that reads never sees the index.** Below, "One writer" has it read the queue
    through a connection of its own. Instead the writer picks a file, hands over its path, and
    stores what comes back. So the rules are asked by the one thread that knows them, and
    turning search off needs to wait for nobody: a text that comes later has nowhere to go;
  - it has the normal priority, not the idle one: it measures how long a helper takes, and on a
    busy computer it would come late and blame the file;
  - `pending` is the queue. Files that change get there by the triggers. New ones are found by
    looking through all names (`Store::queue_documents`): at the start, and after names have
    changed, once a minute at most and for no more than a hundredth of the time. Files that may
    never be read (a second disk's, say) are found again each time, and that time counts too;
  - a file waits until it hasn't changed for a minute, and once read it isn't read again for an
    hour: a log that is written to all the time would be read all the time. One that can't be
    opened, or changes while it is read, is tried again after ten minutes, then later and later;
  - `ctl content now` has none of these waits, for what is there when it is asked, on AC power;
  - 4 MiB below the size limit the index is full. That is more than one document takes, so the file
    never exceeds it. Free pages inside the file don't count. What happens then came with #115
    ("The size limit" below);
  - when the user is back the file under way is given up within 0.2 s, and stays in the queue;
  - a helper is retired after a minute, before systemd ends it at two (`RuntimeMaxSec`), and
    after two seconds without work;
  - the daemon has systemd start the socket when no helper answers. If none does after four tries,
    `Status` says so and it goes on trying, ten minutes apart at most;
  - an error of the text index ends the reading, not the search by name: a damaged index is made
    again, once a day at most, and after anything else reading rests for ten minutes. Until then
    the index is detached, so that names that change don't meet the error too. Attaching it
    lets go of the texts whose files changed meanwhile, on battery too. If it is the names index
    that is damaged, the texts stay;
  - cleaning the names index waits until the documents are read;
  - measured with 3,300 text files: 65 s for all of them, 20 ms a file with the pause of 10, and
    19 MB of memory for the daemon at the end. Searches by name took 2 ms at the median and 7 at
    most meanwhile (with the start of the program that asked). Told to stop in the middle, on a
    busy computer, it was gone in 0.05 s, its helper too, and went on from there when started
    again;
  - the setting is `content=true` in the policy file, by hand until the calls to change it come.

  Settled when a text began to go with its file (#112):
  - triggers on the names only write down what changed, in a database in memory (`notes`). After
    each commit of the names the texts follow, in a transaction of their own. So an error of the
    text index can't fail a change of a name: that index is detached and made again, as above.
    Changes that concern no text (most) cost it no write, and a lock on it holds the names up for
    0.1 s at most;
  - what the names index can tell (gone, another file, size or time) takes the text out at once,
    under every hard link. The rest is asked of the disk and of the rules between the writer's
    other work, 50 ms at a time, on battery and while paused too: new names and places, files
    an event named, and folders where a file that marks them as private came or went;
  - for a folder that moved, the rules are asked once, then for the private places below it, not
    for each file. All texts below a private one are let go of in one go, however many;
  - a file that can't be seen may have been renamed again, with the event on its way: it gets a
    second look after a second. If it still can't be seen, its text goes and it is queued;
  - every text is looked at again at each start, after a re-key, after events were lost and after
    each walk of everything. The re-key doesn't wait for power any more, only for the first walk;
  - an index whose schema SQLite can't read can't be detached as usual either, and would fail
    every change of a name: it is detached with `writable_schema` on;
  - a folder that becomes private by a link (`~/.ssh` to `dotfiles/ssh`) is noticed when any text is
    looked at next, at a start for one;
  - not noticed until the next start or walk: a change in a folder without a watch; a marker above
    the folders that are searched; an edit through a hard link that isn't in the index.

### 4. The index

M3 chose SQLite FTS5 (Debian's `libsqlite3` 3.46). Content goes in **a second database
file**, `$XDG_STATE_HOME/vesper/search/content.sqlite`, beside `index.sqlite`, attached to
the writer's connection and to a separate read-only connection (decision 6):

- turning content search off deletes one file and its side files, leaving names alone;
- either schema can change without rebuilding the other;
- its own `application_id` (`VSC1`), and the same owner, mode and lock checks as M3's
  index. `store::existing`, `delete_index` and `remove_orphan_side_files` take the
  expected id instead of assuming `VSR1`.
- The state folder gets a `CACHEDIR.TAG`. Backup tools skip it only when told to (borg,
  restic and tar each need an option), so a backup may keep a copy of the text after "Off
  deletes"; the dialog says so.
- Created with `auto_vacuum=INCREMENTAL` (it can't be added later without rewriting the
  file), so that deleting text can shrink the file, in small steps.

**One writer.** The writer thread's one connection writes both files. The extraction
thread only reads the queue through its own read-only connection and sends results to the
writer over a channel, applied in the writer's batches. Checkpoints name both schemas
(`PRAGMA main.wal_checkpoint(TRUNCATE)` and `PRAGMA content.wal_checkpoint(TRUNCATE)`;
`Store::checkpoint` today runs only the bare form, which checkpoints main). Turning content
off: the extraction thread stops and kills any worker, the readers and the writer detach
`content`, and then the file and its side files are deleted under the writer lock.

**Schema:**

- `meta`: schema version, the names index's incarnation, one extractor version per group.
- `docs(id, entry, dev, ino, size, mtime_ns, ctime_ns, grp, ver, state, bytes)`: one row
  per file tried: its text's own id, which never changes, and the file's `entries.id`
  (`entry`). So a rename or a moved folder costs nothing, and a names rebuild
  changes only these small rows. `state` is
  `ok`, `partial`, `empty`, `evicted`, or a skip or failure reason.
- `bodies(id, text)`: the text itself, one row per document (id = `docs.id`), as it was
  read apart from step 1 below. Snippets are cut from it, and M4 cuts its embedding chunks
  from it; this index has none.
- `texts`: the FTS5 index of the same documents, contentless: `fts5(text, content='',
  tokenize="unicode61 remove_diacritics 2 categories 'L* N* Co M*'")`, `detail=full`
  (phrases are needed, below), FTS5 `secure-delete` and SQLite `secure_delete` on. One row
  per document means every word of a query can be anywhere in it. A text is taken out with
  FTS5's `'delete'` command, which needs the same words that were put in, so what splits
  them is fixed by the schema version and the Unicode versions kept in `meta`; an index
  with others is made again. `secure-delete` leaves some deleted words as page keys, which
  `Store::clean_index` removes (below, "Kept current"). (`contentless_delete` tables can't take `secure-delete`, per
  the FTS5 docs.)
- `pending(id, mtime)`: files waiting for extraction, newest first.

**A text goes with its file's row.** While the content index is attached, two TEMP triggers
on `entries` set `docs.entry` to NULL in the same transaction as a row's deletion, or as a
change of its inode, size or time to something else than the text was read with; the changed
file is queued. So no search shows the text from then on, whatever path the change took
(an event, a walk, an exclusion, a removed root), and `Store::checkpoint` deletes such texts
before it empties the WALs. The two files' WALs don't commit as one: attaching compares
`docs` with `entries` once more, for a crash in between.

**Text before it is stored** (the same function for documents and queries, so they always
agree, the lesson of M3's "one case folding"):

1. Control characters dropped (line ends stay), combining runs capped at 30 marks
   (Unicode's stream-safe limit: no quadratic reordering on hostile text), then NFC. This
   is what `bodies` keeps.
2. For the index only: letters of scripts written without spaces (Han, Hiragana, Katakana,
   Thai, Lao, Khmer, Myanmar) and Hangul become **overlapping pairs** (`東京都` is `東京 京都
   都`), like Lucene's CJK bigrams, so any piece of two letters or more is a phrase of
   pairs. A letter keeps its marks; a run goes on over one line end (not in Korean) and
   over zero-width characters. Full-width Latin and half-width Katakana become ordinary
   letters. The text is split before FTS5 gets it, not by a tokenizer of our own (rusqlite
   0.40 has no FTS5 tokenizer API, and an FFI one would be unsafe code reading untrusted
   text). Measured against single letters, triples and FTS5's trigram tokenizer in
   `docs/benchmarks/content-search-cjk-results.md`.
3. The index's text is folded with `store::fold_char`, as names and queries are, then
   `unicode61` folds it again and removes Latin diacritics (`résumé` finds `resume`). Its own
   folding goes by older Unicode tables, without the capitals of Georgian, for example, so
   text in those was never found (content schema 3; names were always folded with
   `fold_char`, so their index doesn't change);
   `M*` in its categories keeps Devanagari and other combining marks inside words. No
   stemming (Porter is English only).

**Size:** 1 MiB of text per file. Measured at 1.74 bytes of file per byte of text (1.81
before pairs), so the default budget of 1 GiB of file holds about 590 MiB of text. The budget counts the
file.

The size limit (#115, `Store::evict` and `Reading::fit`):
- `content_max_mb` in the policy, 64 to 65536, 1024 unless changed; `vesper-search ctl content limit MB`
  and `SetContentMaxMb`. Not for sandboxed apps: a lower one deletes texts, a higher one keeps more.
- When a document newer than the oldest one in the index is to be read and there is no room, the texts
  of the oldest go, a sixteenth of the limit at a time: each time the index is written anew (#217).
  The oldest are those whose files changed longest ago. Their rows stay, as `evicted`.
- `floor` in the text index is when the newest dropped file changed, or the oldest one there if none
  had to go. No file as old is read, or older ones would fill the space that the next new one needs.
  It is lifted, and the dropped files are read again, when the limit is raised or less than about
  two thirds of it are used.
- A lower limit is kept to at once, on battery too: texts are dropped, the index is cleaned, and the free
  pages are given back, 4 MiB at a time.
- With 3,000 documents on Debian and a limit of 64 MiB, the file was never larger than 60 MiB. Lowered from
  1024 with 98 MiB in use, on battery, the file was within it after 2.2 s, and status and searches took
  at most 7 ms meanwhile.
- After a clean-up that failed nothing is dropped until the daemon starts again, so a lower limit waits
  too. No text is added meanwhile that has no room.
- `vesper-search index --content` has no limit: it is for an index of one's own.

**Kept current** (each change below removes the text in the same writer batch as the
event or the policy change, and a test checks the file's bytes and its WAL after the
checkpoint). One trace outlives that: a deleted word that began a page of the index stays
as the page's key, whole or its first letters, until `Store::clean_index` has merged the
index, in small steps (6.6 s and up to 3 GiB of writing for a file of 1 GiB, about 3 ms a
step; longer if one word has a huge list of places). Texts stored meanwhile don't disturb
it, and the work of one clean-up has a cap. Step 2a runs it:

- when the session is idle on AC and the queue is empty, only if a text was deleted since
  the last time, and at most once a week, counted from when a clean-up starts (so one that
  is interrupted over and over doesn't begin again every day). Editing a file counts as a
  delete, so there is nearly always something to clean;
- once, on any power, when the user narrows what is read (a group, a folder, a lower budget)
  or clears the index: after all its deletes are done, with extraction paused meanwhile.

Settled when it was built (#114, `Store::clean_texts` and `Engine::may_clean_texts`):
- the time a clean-up began is kept in the text index, so an index that is made again starts anew;
  one that was stopped goes on at the next idle moment, also after a restart;
- traces that one leaves (texts deleted meanwhile, or its cap) wait for the next week, also if it
  was asked for at once;
- "at once" is stored with the policy, then in the text index, so a stop of the daemon doesn't lose
  it. It is asked for when the policy leaves out more than the one stored: a folder skipped or no
  longer searched, or hidden files off, also if that was changed while no daemon ran. It runs on
  battery and while paused, after all texts that have to go are deleted, and no document is read
  until it has ended. Once it has begun, files that change all the time don't hold it up. A lower
  size limit asks for it too (#115), and so does another choice of file types (#113);
- turning document search off needs none, as it deletes the file;
- one that fails isn't tried again until the daemon starts again.

Much text at once (#217). With `secure-delete` on, each portion of 64 KB writes most pages of the
index again, as common words are on all of them: skipping a folder with half of 3,000 documents
wrote 8.4 GB for an index of 94 MB. So more than 1 MB, or a 64th of the file if that is more, is
deleted in bulk: `secure-delete` is off meanwhile, so FTS5 only notes that the texts are gone, and
a clean-up "at once" writes the index anew without them.
- The texts themselves (`bodies`) are gone from the file as before; their words stay in the index
  until that clean-up has ended. How far it is is kept in the text index, so it goes on after a
  stop or a crash.
- If the clean-up ends at its cap, another follows at once, four in all at most. So it does if FTS5
  kept the notes: it drops them only when it merges into the index's top level, and not if a large
  text has just brought all segments down to a lower one.
- If a clean-up fails, the words stay until the daemon starts again, like the traces above.
- `vesper-search index` does the clean-up itself, as no daemon does for an index of one's own.

**This is a trade-off for privacy that the owner can change:** up to a week in which a few
deleted words, without their text or their file, can still be read out of the index file by
someone who has it, against the writing an SSD wears with. The Settings text doesn't promise
more than that.

**Deleted text in unused space of split pages.** The file-name index was found to keep whole
deleted names there, which only writing the file anew removes; its clean-up ends with a
`VACUUM` (`docs/plans/M3-search-daemon.md`, "Privacy"). The text index's own tables are less
prone to it: texts are only ever added at the end, so their pages aren't split in the middle.
In a test with 6,000 generated texts, 1,200 of them deleted, nothing was left after the
merge. That is one test, not proof, and nothing is built for it (still so with #114, the first of these).
The options:

- leave it so, and say no more than "deleted text leaves the index; traces of single words may
  stay for a week";
- `VACUUM` here too, at most once a week. For a file of 1 GiB: 11 s on an M2 Pro (many times
  that on a slow disk), 2 GiB more disk space meanwhile, and about 3 GiB written besides the
  merge's. It can't be done in steps, and while it runs no text is stored;
- if the space isn't there, or for a budget well above 1 GiB, delete the index and read the
  documents again: slower by far, but it needs no space.

What removes a text:

- A file's identity is `dev`, `ino`, `size`, `mtime_ns` and `ctime_ns`, from `lstat`
  (M3's `entries.mtime` is whole seconds, too coarse: an edit within a second at the same
  size would keep old text). A row whose identity no longer matches has its text deleted
  at once and is queued, with two exceptions. **Only `ctime_ns` differs:** a rename, `chmod`,
  or a tag or rating set in Dolphin changes it without changing the text; the text stays.
  (The stored `ctime_ns` stays as it was when the file was read, so `index --content` and a names
  rebuild after which `dev` differs too read such a file again. A program can write a file and put
  its old mtime back, which looks the same; the next full re-read by extractor version catches it, and
  that is accepted.) **`dev` differs:** device numbers can change at boot (btrfs, LVM, disk
  order), so `dev` only breaks ties between files that agree on everything else.
- Deleted files, files moved into an excluded or skipped folder, and renames: the content
  rules are checked after every upsert and move of a row with text, not only the names rules.
  `mv Taxes .Taxes` keeps the names row when `hidden=true` (`live.rs`'s `moved()` keeps
  the id when the names rules allow the new path), but its text and every descendant's
  text goes.
- Narrowing a setting: unticking a group, `AddContentExclude`, a lower budget (2b), or
  content off.
- **Between reading a file and storing its text**, the rules can change: its parent folder
  is renamed (`mv Taxes .Taxes`, which doesn't touch the file) or excluded. So the writer
  checks again, in the same transaction as the insert: the file's current path from
  `entries`, the content rules for it, and a policy generation number taken when the file
  was queued. If any differs, the text is dropped. `put_text` itself refuses a text whose file
  is gone or isn't what was read any more (it looks at the file itself), and queues it again.
- **An edit within the same second that keeps the size** leaves the row in `entries` as it was,
  so nothing there says the text is old. So the `docs` identity is compared with the file at every
  change event, not only the row.
- **Damage found while deleting texts** is an error of `checkpoint`, which must not end the
  writer's session, file names included: the content index is made again.
- **After attaching and after a re-key** texts may wait to be deleted, and nothing starts that by
  itself: the daemon calls `take_deleted` right after both and sets `needs_checkpoint` by it.
- Taking texts out is slow (45 s for 500 documents with 28 MiB of text), so `checkpoint` does a
  little per call and says that more is left; the writer does its other work in between.
- At every start, on any power: each `docs` row is `lstat`ed through its path from
  `entries` (a few thousand calls per second at idle priority), and the content rules are
  applied to that path again (offline `ctl content skip` edits them while the daemon is
  down). Rows whose file is gone, changed or no longer allowed lose their text. Files deleted while the daemon was down don't wait for
  M3's reconcile walk, which waits for AC and idle. Rows whose id is no longer in
  `entries` (a crash between the two files' commits) are deleted too.
- At query time, each content result's `docs` identity is compared with the `lstat` that
  `showable` already does, not with `entries`.
- An extractor version raised for a group queues that group's files again; their old text
  stays until the new text replaces it (the file hasn't changed).
- A names rebuild (a new incarnation, at each M3 schema bump) gives `docs` rows
  their new ids by matching `ino`, `size` and `mtime` (`dev` breaks ties). `entries` has the
  time in whole seconds, so each file that matches is `lstat`ed: `mtime_ns` must be the
  same, and `dev` or `ctime_ns` too. Rows that match nothing, or more than one file, are
  deleted with their text, and a file that matched and got no text is queued. The text itself isn't
  touched: 1a's first version reinserted it, which took about 70 times as long as building
  the index.

**Queries and ranking:**

- Content is searched when the name text (after filters) has 3 or more characters, or 2
  if it holds a letter from the scripts in step 2 above. One such letter alone isn't
  searched, and in a longer query is left out until the next is typed: every pair it
  starts would have to be read, 11 to 72 ms at the median. At most 8 words, and
  24 parts (such letters, or words) over all of them; the rest is ignored. Each word is
  a quoted phrase, joined with AND. The last word is a prefix from 3
  characters, with `prefix='3'` in the FTS5 table (1a: 8% more disk space).
- Filters go into the SQL, joined to `main.entries` (`ext:` on `e.ext`, `type:` on
  `e.kinds`), so `LIMIT` counts only rows that pass them. `in:` is checked in Rust with
  more pages read while results are short, as M3 does, within the time budget. `folder:`
  gives no content results.
- **Common words:** `ORDER BY rank` scores every match. After 15 ms the ranked query is
  abandoned and the rest of the budget reads matches in rowid order (FTS5 stops at the
  `LIMIT`), so common words still show documents, just not the best-ranked ones.
- **Latency:** content runs on its own reader thread with its own read-only connection, started
  when `Match` arrives, in parallel with the names search on the bus thread. The reply waits for
  it until 30 ms after `Match` arrived. Content that isn't ready by then is left out of that
  reply, and KRunner takes one reply per query, so it doesn't appear later either. Targets with
  content on: `Match` median under 25 ms and p95 under 50 ms (M3's p95). The names search alone
  keeps M3's median of 20 ms. **A time target alone can be met by finding nothing**, so step 3's
  gate also needs a hit rate: at least 95% of queries that have a matching document show one,
  for common words, rare words and phrases, on amd64 with two slow cores and a cold cache. If
  that fails, content becomes a second KRunner runner with its own, longer deadline (KRunner
  merges results with equal ids from both), so names never wait for it.
- **Chinese, Japanese, Thai and Korean:** with pairs, phrases of 2 to 8 letters fit the
  budget and all were found in the generated corpus
  (`docs/benchmarks/content-search-cjk-results.md`). Step 3's hit rate gate covers them too, on
  the slow machine and with a cold cache.
- Results: name matches keep their tiers and come first. Content-only results follow,
  by bm25 then newest, at `categoryRelevance` Low and below every name result's
  relevance. Of 20 results, content gets up to 8, and at least 5 whenever it has matches.
  A file found by both shows once, at its name tier, with the snippet.
- **Snippets:** cut in Rust, per result, in order, while the 30 ms lasts (the deadline is
  also checked inside a long document); a result past it shows its folder only. Not FTS5's
  `snippet()`, which 1a measured at hundreds of milliseconds and more on a 1 MiB document.
  The snippet is centred on the first
  match, about 80 characters, whitespace collapsed, and U+200B, control characters and
  bidi controls (U+200E, U+200F, U+202A to U+202E, U+2066 to U+2069) removed.

### 5. Privacy and power

- **Off by default.** Policy key `content=false`. Nothing is opened, queued or created
  until the user turns it on (Settings or `ctl`). Turning on asks first, with a statement
  of what is stored and where (step 5's text).
- **Off deletes.** `SetContent(false)` replies once `content.sqlite` and its side files are
  gone, as `SetEnabled(false)` does. The page confirms first and offers Retry when it
  can't confirm. Turning file search off deletes both indexes. A daemon starting with
  `content=false` deletes any `content.sqlite` it finds.
- **Switching to Baloo** (`vesper-file-search baloo`, which stops the service and keeps
  the names index) also turns content off and deletes `content.sqlite`. Once the service
  has stopped it runs the offline `vesper-search ctl content off`. Otherwise the text
  would stay with nothing on screen to delete it, and files deleted later would keep
  their text there. The Settings page says so before the switch. Tests cover the helper
  doing it and a daemon start cleaning up. (Decided by the owner.)

  Settled when it could be turned on and off (#113, first part):
  - the setting is saved first, then the text is deleted, so a daemon that is stopped in between
    does it at its next start. The folder is flushed after the delete;
  - the reply says whether the text is gone: `Error.Failed` if it isn't, with the setting off all the
    same. `Status` says `error` and why until it is, also with file search off. Turning it off
    again tries again, and so does every other change of the policy, whose reply doesn't wait for
    it. If another process has the index, that is the answer within 5 s, and the text goes when the
    daemon gets the index;
  - on again before the delete was done: the text is deleted all the same, and documents are read
    anew. Not if "off" was answered with "in use": then the text is kept and used;
  - deleting both indexes begins with the text: with the names gone, a link to an index elsewhere
    leads nowhere, and text beside its target would never be found. So text that has to stay keeps
    the names too, until a try that works;
  - a `content.sqlite` that isn't recognized as ours (its header overwritten, say) isn't deleted,
    as before, and "off" succeeds;
  - `ctl content off` without the daemon deletes the text even if the policy can't be read or
    written, and then fails with that error, as the setting may still be on. That has an exit code of
    its own (3), and `vesper-file-search baloo` goes on: trying again wouldn't help;
  - `vesper-file-search baloo` has an exit code of its own (7) for text that may be left, and
    Settings offers Retry. It is not told before the switch: Settings can't turn document search on
    yet (step 5);
  - `vesper-search query` shows files found by their text when the setting is on. The launcher
    doesn't yet (step 3);
  - the file types have a call of their own (below).

  Folders whose files are found by name but whose text isn't read (#113, second part):
  - `content_exclude=` in the policy, `vesper-search ctl content exclude|include PATH`, and
    `AddContentExclude` and `RemoveContentExclude`. A sandboxed app may add one, not take one out;
  - they count as private places (`NeverRead::with`), so all that holds for `~/.ssh` holds for them:
    moving a file in takes its text away, and a query asks again. Links are followed when the policy
    is read or changed, as for the folders left out by name;
  - leaving one out has the file of every text looked at again, which deletes its texts at once, on
    battery and paused too, then the index is cleaned. Any other change of the list does so too;
  - taking one in again has its files read the next time documents are, whenever they were read last.

  The types of documents that are read (#113, last part), `text` and `office` today:
  - `content_types=` in the policy, `vesper-search ctl content types LIST|all`, and
    `SetContentTypes`, which takes the whole list. A sandboxed app can't call it, not even with a
    shorter list: it isn't told what it would replace;
  - no choice means all, those that a later version can read too, and choosing all types is no
    choice. Whoever chose fewer isn't given a new type by an update;
  - `NeverRead` has them beside the folders, so they hold wherever those do: before a file is
    opened, before its text is stored, when a file gets another name, and in each query;
  - a type that isn't chosen any more has its texts deleted at once, as with the folders, and its
    files don't wait in the queue. Chosen again, they are read the next time documents are;
  - an empty list and unknown names are refused (`Error.UnknownType`): to read nothing there is
    `content off`. In the file an unknown name is passed over, so an older version still starts
    after a newer one wrote it. If no known one is left, nothing is read;
  - what counts is the type a text was read as and the one its file has by its name now: neither
    may be left out. A query knows only the name, so until the daemon has looked at a file that was
    renamed to a type that is still chosen, its old text can be shown;
  - a version before 0.1.15 doesn't know the key and reads all types. If it saves the policy, the
    choice is gone, also for a later version.
- **The user chooses** groups (`content_types`, default all that are built) and folders
  whose names are indexed but whose text isn't (`content_exclude`), on top of the names
  exclusions.
- **Never read, whatever the folder settings.** Checked when queuing, when opening, on
  every rename (decision 4) and at query time:
  - anything below a hidden file or folder, even with `hidden=true` for names. That covers
    `~/.ssh`, `~/.gnupg`, `~/.password-store`, `~/.local/share/keyrings`,
    `~/.local/share/kwalletd`, `~/.pki`, `~/.mozilla`, `~/.config/BraveSoftware`,
    `~/.var/app` (Flatpak data, browser profiles included) and the XDG folders;
  - the XDG folders, `$GNUPGHOME` and `$PASSWORD_STORE_DIR` wherever they point. This is
    best effort: the daemon has the user manager's environment, which often lacks
    variables set in shell start-up files. So folders are also recognised by what they
    hold: a folder with `.gpg-id` (pass), `pubring.kbx`, `trustdb.gpg` or
    `private-keys-v1.d` is never read, nor anything below it;
  - every mount M3 skips (Plasma Vaults, network shares), and anything on another drive:
    USB sticks, external and second drives, so any filesystem other than home's own (the
    owner's decision). An unlocked LUKS or VeraCrypt drive looks like any ext4 disk, and
    its text would land in `~/.local/state`, perhaps on a disk that isn't encrypted;
  - by name (case-insensitive, `-`, `_` and spaces counted alike): `id_rsa`, `id_dsa`,
    `id_ecdsa`, `id_ed25519` and other `id_*` without `.pub`; `*.pem *.key *.p12 *.pfx
    *.kdbx *.kdb *.gpg *.pgp *.asc *.age *.ovpn`; `credentials`, `known_hosts`,
    `authorized_keys`; names holding `password`, `passwd`, `recovery code`,
    `backup code` or `2fa` (Brave's export is `Brave Passwords.csv`);
  - by content, dropping the whole file:
    - a private-key block (`-----BEGIN ... PRIVATE KEY-----`, OpenSSH and PGP private key
      headers);
    - a first line of a CSV or TSV that names both a password column and a user or login
      column (the exports of Brave and Chrome, Firefox, Bitwarden and KeePassXC);
    - a token with a known prefix: `ghp_`, `gho_`, `github_pat_`, `glpat-`, `AKIA` with 16
      upper-case letters or digits, `xoxb-`/`xoxp-`/`xoxa-`, `sk-` or `sk_live_` with 20
      or more letters, digits, `-` or `_` after it (today's keys look like `sk-proj-...`
      and `sk-ant-...`), at least one of them a digit;
  - folders holding a `CACHEDIR.TAG` whose first line is the standard's signature (Cargo's
    `target`, many caches; an empty file of that name doesn't count), and folders named
    `node_modules`, `__pycache__` or `site-packages`.

  The patterns are best effort (the names are English), and the Settings text says so.

  Settled when it was built (step 1c, `never_read.rs`):
  - the lists above also cover what a hidden folder in home links to (`~/.ssh` kept in
    `~/dotfiles/ssh`), and only the way to home itself doesn't count as hidden;
  - `password`, `passwd`, `2fa`, the two codes and the three login names count for folders
    too (`Passwords/bank.txt`), `id_*` and the key extensions for files only. The login
    names count with any ending (`known_hosts.old`, `credentials.csv`), the codes also
    written as one word;
  - a password export's other column may also be an email or an account;
  - PuTTY's, OpenVPN's and age's private keys count as private keys, `otpauth://` links with
    a secret as tokens, and so do GitHub's and Slack's other prefixes. All but `sk-` need 16
    more characters, so that a text may name them;
  - a password export may be JSON too (Bitwarden, Proton Pass), and `bitwarden_export` is a
    name that isn't read. `2fa` inside a UUID or a long hexadecimal number doesn't count;
  - a folder that can't be checked, or is reached through a link, isn't read. A btrfs
    subvolume other than home's counts as another drive;
  - for the steps that use it: the reader checks all the text it read, before the cut, and the
    daemon checks what it gets again. Files are opened with `O_NOFOLLOW`. A variable that
    points at home itself (`XDG_DATA_HOME=$HOME`) means nothing is read, and
    `content_reason` has to say so.
- **Sandboxed callers get no text.** Any process with session-bus access can call
  `org.kde.krunner1.Match`, Flatpak apps given the whole bus too. Their sandbox would
  otherwise be bypassed: a document's text would reach them past the app's file
  permissions. The bus thread asks the bus for the caller's process
  (`GetConnectionUnixProcessID`). A caller counts as sandboxed if its cgroup
  (`/proc/<pid>/cgroup`) is an `app-flatpak-*` or `snap.*` unit. Only that: the
  daemon's own sandbox puts it in a user namespace, from which `/proc/<pid>/root` of any
  other program can't be read, so looking for `.flatpak-info` would fail for Plasma and
  Flatpak apps alike. If the cgroup can't be read, the caller counts as sandboxed. A sandboxed
  or not-yet-identified caller gets name results only. The first `Match` from a new caller
  is answered with names while the bus is asked.

  Settled when the check was built (#212, `caller.rs`), before there is any text to give:
  - a sandboxed app can't widen or turn on anything, whether or not document search is on, as what
    it changes today would count when the user turns it on: `SetEnabled`, `SetHidden` and
    `SetRememberOpens` with true, `AddRoot`, `RemoveExclude`, `ResetPolicy`. `Policy` and
    `UnwatchedFolders` are refused too: they list folders, also those the user keeps out. The
    error is `org.freedesktop.DBus.Error.AccessDenied`. The calls to come join the list:
    `SetContentTypes`, `RemoveContentExclude`, `SetContentMaxMb`. `SetContent(true)` is on it since
    #113;
  - what narrows stays allowed, and so do `Match`, `Status`, `Pause`, `Resume`, `Reindex` and
    `ReadContentNow`, which only has what the user turned on read sooner;
  - control calls wait in one queue while a caller is looked up, so that "off" isn't done before
    the "on" that was asked for first. The bus gets 2 s to answer, or 10 s while there is still
    something from it to read. A caller that has left by then widens nothing;
  - on Debian 13 a Flatpak app's calls come from its `xdg-dbus-proxy`, or from the app with
    `--socket=session-bus`. Both are in the app's own `app-flatpak-*` unit;
  - no boundary for an app that was given the whole session bus: it can have systemd start a program
    outside its sandbox. Nor for one that may write the user's settings (`--filesystem=home`): it
    can edit `search.conf`, which counts from the daemon's next start. Nor for one started where the
    user has no systemd: Flatpak makes no unit there;
  - programs started from a Snap's terminal are in its unit, so they are refused too, `ctl` as well.
- **Logs:** counts and timings only; no text, snippet, query or path (M3's logging test
  extended to content). The user manager logs each worker instance's start and stop;
  step 2a measures that on a first pass and tries `LogLevelMax=` on the template.
- **Power:** extraction runs only on AC power while the session is idle (M3's sources,
  5 minutes; unknown counts as battery), including the first pass. It pauses within 2 s
  of input or unplugging. `ctl content now` reads the queue at once, still only on AC,
  as M3's `Reindex` walks at once because the user asked. The boot test and the latency
  gate use it, so the image needs no test-only idle switch. Deletes of stale text happen
  at once, on any power. **What that means for people:** an edited document can't be found
  by its text until the computer has next been idle on AC; the Settings text says so. One worker at a time, after the user's programs (decision 3), plus a pause
  between files so NVMe's `none` scheduler doesn't hide the load.
- **Memory:** the daemon with content on stays under 80 MB idle (M3's is 50 MB); measured in
  2a, as 1a didn't.
- **Disk encryption:** on an unencrypted install the content index is a readable copy of
  the text, and the statement says so (as M4's choice screen does for AI data).

### 6. Interfaces

- **Policy file** (`search.conf`; older builds already ignore unknown keys):
  `content=true|false`, `content_types=text,office,ebook,html,pdf`, `content_exclude=PATH`
  (repeatable, escaped as `exclude`), `content_max_mb=1024`, `content_snippets=true|false`
  (show the matching text in results, default true).
- **`org.vesper.Search1`** (methods added, none changed):
  - `Policy()` gains `content`, `content_types` (`as`), `content_excludes` (`as`),
    `content_max_mb` (`u`), `content_snippets` (`b`).
  - `Status()` gains `content` (`off`, `waiting`, `reading`, `current`, `full`, `paused`,
    `deleting`, `error`), `content_docs`, `content_pending`, `content_failed`,
    `content_bytes`, `content_max_bytes`, and `content_reason` (for example "PDF needs
    Landlock").
  - `UnreadDocuments()` gives the files that can't be found by their text (#235): `paths` and
    `reasons` (`as`, one for each path), `more` and `unnamed` (`t`). `Status()` has the number of
    those with a reason as `content_unread`.
  - `SetContent(b)`, `SetContentTypes(as)`, `AddContentExclude(s)`,
    `RemoveContentExclude(s)`, `SetContentMaxMb(u)`, `SetContentSnippets(b)`, `ReadContentNow()`. They follow the
    M3 path rules and error names, with no path or text in error messages, and refuse
    sandboxed callers as above.
- **KRunner (`Match`):** content results as above; `subtext` is `“snippet” · ~/Folder`, or
  the folder alone when the user hides the matching text (`content_snippets=false`)
  (KRunner 6.13 reads only `urls`, `category`, `subtext`, `multiline`, `actions` and
  `icon-data` from a D-Bus match). Ids, `Run` and "Open Containing Folder" are unchanged.
- **Launcher:** no change planned. Its second line elides in the middle (right for paths).
  Step 3 checks a snippet with screenshots and, if the middle cut hides the match,
  switches file rows to eliding at the end.
- **`vesper-search ctl content on|off|now | types LIST | snippets on|off | exclude PATH | include PATH | limit
  MB`**. `ctl status` gains the content lines. Offline it works as in M3: policy edits go
  to the file, and `content off` deletes `content.sqlite` under the writer lock.
- **`vesper-search query`** prints a snippet line under content results.

## Steps (one PR each)

Every step's PR updates the README for what it ships, and only that.

1. **Offline: store, worker, rules.** No daemon, D-Bus or image change.
   - **1a, store and query** (done: PR #43; results in
     `docs/benchmarks/content-search-1a-results.md`). `content.sqlite` (schema, `VSC1`, `existing` and the delete
     functions taking the id, the incarnation link, secure delete, both checkpoints),
     the text function, `texts`, the query builder, filters in SQL, the ranked and rowid
     fallback reads, snippets, the merge with name results (library only; text comes
     from the tests). Measurement on a generated corpus (10,000 documents of
     realistic prose in several scripts, sizes from 1 KiB to 1 MiB): index size per MiB
     of text, with and without `prefix='3'`; query time for common, rare and absent
     words, 3-character prefixes, two-word queries, CJK phrases; `snippet()` time on
     1 MiB documents. Tests (Rust, Codex):
     - normalisation agreement: the same text found by its own substrings in Latin,
       accented Latin, Greek, Cyrillic, Devanagari, Chinese, Japanese, Thai;
     - two words far apart in one document found; phrases and prefixes;
     - `"`, `*`, `AND`, `NEAR` in a query searched as plain text;
     - `ext:` with every match of the first 200 being another type;
     - a deleted document's unique word absent from the bytes of `content.sqlite` and its
       WAL after both checkpoints;
     - `delete_index` refusing a `VSR1` file at the content path and the reverse;
     - re-keying after a names rebuild;
     - snippet markers and bidi controls in a document not leaking into snippets.
   - **1b, worker** (built, in two halves: the helper and the side that asks it, then
     `index --content`, opening files, the second `fstat` and the failure record). `extract-worker` for the `text` group: protocol (one descriptor per
     frame, acknowledged per file), caps, Landlock, the seccomp allowlist and the
     pre-exec deny-list, the daemon-side reply checks and second `fstat`, the failure
     record; `vesper-search index --content` and `query` on an explicit `--db`. Fault
     hooks behind a Cargo feature the `.deb` never enables (spin, allocate without end,
     crash, write garbage, `open` a file, open a canary through `/proc/<parent>/root`,
     `socket()`, connect to the session bus through `/proc/<pid>/root`, signal the
     parent). Tests:
     - each hook is killed or refused, the failure is recorded, and an unchanged file is
       never retried;
     - a crash in file 3 of a batch blames file 3 only;
     - hostile input: NUL bytes, invalid UTF-8, UTF-16 without a BOM, a 3 GiB sparse
       file, a FIFO and a device named `.txt` (refused before the worker), a link
       swapped in after queuing, a file growing, truncated or rewritten at the same size
       within a second while read, a 20 MiB single line, 100,000 combining marks;
     - the filter's syscall list on x86_64 in CI. aarch64 numbers are checked against
       `libc` at compile time.

     Risks: Rust's standard library calling a system call missing from the list. The
     tests find those, and the list grows only by reviewed calls.
   - **1c, never-read rules and secret checks** (built: `never_read.rs`), as a module beside `rules.rs`. Tests:
     every path, marker file, name and content pattern above, including with `hidden=true`,
     a root inside `~/.config`, `$GNUPGHOME` pointing outside home, `Brave Passwords.csv`
     in `~/Downloads`, a key block 900 KiB into a text file, and near-misses that must
     still be read (`sk-` followed by a short word, a CSV with a "password policy"
     column but no user column).
2. **In the daemon and the image, off.**
   - **2a.** The extraction thread and queue, results through the writer, AC and idle,
     `ctl content now`, deletes on change, narrowing and rename, the start-up `lstat`
     check, the index clean-up after deletes (above), re-extraction on a version change, a fixed cap at the default; the two socket
     and template units; `org.vesper.Search1` additions; the sandboxed-caller check;
     `ctl content`; `vesper-file-search baloo` turning content off; `CACHEDIR.TAG`.
     Content is off in the ISO.
     - Rust tests on a private bus: turn on, a sentence found; the file edited and its
       old text gone at once; `mv` to a hidden name; a group unticked; off deleting the
       file; a daemon started with `content=false` and a leftover file; Status states; a
       worker killed mid-file; a fake sandboxed caller (a cgroup path injected) getting
       names only and `SetContent(true)` refused; a parent folder hidden or excluded while
       a file is being read (its text never stored); a rename and a `chmod` keeping the
       text.
     - `sh` tests: both units' sandbox options (as `tests/shell/vesper_search_unit_test.sh`), the
       helper's Baloo switch running `content off`.
     - Boot test: `ctl content on`, a file with a unique sentence, `ctl content now`, the
       sentence found by `query`.
     - Through the real socket units (VM): a file that never finishes is killed and the
       session lives on; the worker reports Landlock active; io_uring refused in the PDF
       worker.
     - VM checks: from inside a real worker unit, a canary in home unreadable through
       `/proc/<daemon pid>/root`, no session or system bus reachable; `MemoryMax` and
       `RestrictAddressFamilies=none` in trixie's user manager; `PrivatePIDs=yes`;
       instance start cost and journal lines per thousand files.

     Risks: per-connection cost too high for text-heavy homes (then the batch grows,
     still one descriptor per frame); the start-up `lstat` pass on a large index.
   - **2b, budget and eviction:** `content_max_mb`, a newer file's text replacing the
     oldest's (`evicted`), a file older than everything indexed not added, a lower budget
     evicting at once, and the file on disk shrinking (1a: that takes FTS5's `merge` as
     well as `incremental_vacuum`, or half the space stays). Tests: the order, the file's size
     staying under the budget and falling after it is lowered, an evicted file's text gone
     from the bytes.
3. **In the launcher.** `Match` merges content results with snippets; the content reader
   thread; the 15 ms and 30 ms budgets; relevance. Tests: the `a(sssida{sv})` reply with
   snippet subtext, the merge rules, a slow content query injected (names reply on time
   without content), no text in error replies. Gate, in the VM with 10,000 documents
   read through `ctl content now`: `Match` median under 25 ms and p95 under 50 ms with
   content on, and the hit rate above, cold cache included. A screenshot of a content
   result for the README.

   **As built (#116, `text_search.rs`):**
   - the thread looks for any match until 24 ms, not 30: what it found by then still has to reach
     the reply, which waits until 30 ms for it and for the snippets, sent one by one;
   - nobody may have the text index open when the writer deletes it, or the text stays on the disk.
     So the thread's connection is behind a gate that the writer's store opens once it has attached
     the index and closes before it detaches it, or when it is dropped. The writer waits for a
     search under way, 30 ms at most unless the disk stalls, but only then;
   - what may be shown is asked at each query, with the policy and the places left out of now;
   - after an error the names go on alone, the log says it once, and the writer makes a damaged index
     again when it next has something to do;
   - `<` in a snippet becomes `‹`: KRunner's own window repeats a line that was cut off in a tooltip,
     where Qt would take a tag in it for HTML;
   - in the launcher a line with a snippet is cut off at its end, others in the middle as before;
   - the gate's numbers are met on arm64, with two processors held at half speed and a cold cache:
     half of the answers within 19 ms, 95% within 32 ms, and nearly every query shows a document
     (`docs/benchmarks/launcher-text-results.md`). amd64, which the gate names, is still to be
     measured;
   - the matching text can be hidden since #229 (`content_snippets=false`, `ctl content snippets
     off`): then none is read for the results, and nobody waits for it. A sandboxed app may hide it,
     not show it. The index is the same either way. A version before 0.1.16 shows the text all the
     same, and forgets the choice when it next saves the settings.
4. **Office files** (before Settings, so the first version people see finds more than text
   and code; EPUB and HTML followed as 4b). The ZIP reader, the XML walkers, the HTML stripper.
   - Fixtures: a few small real files made once by LibreOffice, Word Online and Calibre,
     committed with a script that regenerates the LibreOffice ones; hostile archives
     built by the tests with a small test-only ZIP writer (stored and deflate through
     `miniz_oxide`), so CI and macOS need no LibreOffice.
   - Hostile ZIPs: a member inflating far past its declared size, 1 GiB of zeros,
     overlapping members, a central directory pointing past the end, 100,000 entries,
     ZIP64 fields, encrypted members, a local header name differing from the central one
     (the central one wins).
   - Hostile XML: billion laughs, external entities, 10,000-deep nesting, a 50 MiB
     attribute. Hostile HTML: unclosed tags, `<script>` holding `</p>`, unknown entities,
     a `windows-1252` charset.
   - A stable-Rust random-input loop over the ZIP reader and the stripper: a fixed-seed
     PRNG, no crate, a time limit in CI. `cargo fuzz` needs nightly, so it can only come
     later, in a separate pinned job.

   Risk: XLSX and ODS cell text without layout reads poorly in snippets.

   As built (#117): `zip.rs`, `office.rs`, `tests/office.rs`.
   - Read are the text, tables (a row is a line, with tabs between the cells), headers and
     footers, notes, comments, speaker notes, and the words in text boxes, diagrams and charts
     (LibreOffice's charts not: they are documents of their own inside the file).
     Left out are deleted text, slide numbers and placeholders, macros, templates, and what is
     only there for programs older than Office 2010.
   - Numbers in cells have at most four decimals. A date in an Excel file is found only as the
     number that Excel keeps for it; in LibreOffice's files it is as shown.
   - A helper that read an office file reads no other file. Limits: 256 MiB a file, 10,000
     members, 64 MiB unpacked of one and 256 MiB of all, 256 elements inside each other.
   - The helper may now also call `pread64`: a ZIP archive's list is at its end.
   - A document with a table row that has a password's heading and a user's, in English, is
     never kept, wherever that row is. So "Forgot password" beside "User guide" keeps a document
     out too. Not noticed: a table with its headings one below the other (User, bob; Password, …).
   - The Microsoft files are from the Open XML SDK's tests (MIT), not from Word Online: those
     are by the programs themselves, and of several versions.
   - All 713 Word, Excel and PowerPoint files in those tests were read, but for three encrypted
     ones; what LibreOffice made of 404 of them has nearly the same words.
   - This shouldn't go out in a release before Vesper's package repository can deliver fixes to
     it (`docs/plans/updates.md`).

   **4b. EPUB books and web pages** (#118): `html.rs`, `epub.rs`, `tests/pages.rs`.
   - A page's text comes in lines as it is laid out by its tags, a table's row on one line.
     Styles aren't looked at, so text that they hide is found too. No page is refused for being
     badly written. By XML's rules (`<script/>` is a whole element) if it begins with `<?xml`,
     whatever its name. Scripts, styles, comments and templates end where they do in a browser,
     also in the odd spellings that browsers accept. `noscript`, frames and what is written only
     in an attribute (`alt`) are left out, and how a word is read, printed small above it in
     Japanese and Chinese.
   - A page may name another encoding than UTF-8 only if that makes no difference to its letters.
   - Pages are as large as text files may be (16 MiB) and are read whole, as a saved one can
     begin with megabytes of styles. They share a helper with text files: reading them is our own
     safe Rust alone, with no unpacking.
   - A book is its title, its authors and its chapters in reading order. Chapters that are locked
     by a shop, are in another encoding or have no text are left out; without any other, as in
     most comics, the book is skipped. What isn't in the reading order isn't read, nor are
     entities a book defines itself.
   - Passwords in a table keep a page or a book out, as in office documents.
   - Without a choice of types (`content_types`), search inside documents also reads these once
     this version is there: that is what "all" means (#113).
   - Not read: `.mhtml`, FB2, MOBI and Kindle's formats.
   - Tried with 1,581 pages of documentation and the 37 sample books of the EPUB 3 project that
     are under 8 MB: all pages and 31 books have the same words in the same order as with
     Python's own HTML parser, one book is split differently where letters are placed one by one,
     and five have only pictures or drawings for pages and are skipped. The slowest book took a
     third of a second.
5. **Settings.** A "Search inside documents" section on the File Search page, shown while
   Vesper's search is in use and on: the switch (off), and before turning on, a dialog:
   "Vesper will read the text of documents in the folders listed on this page (text, code, office files, PDFs, EPUB books and saved web pages for now)
   and keep a copy in an index on this computer, in ~/.local/state/vesper/search. It
   doesn't read hidden folders or other drives, and it skips key files and files that look like password
   exports or tokens, but it can't recognise every secret: skip folders that hold them. It
   reads only while the computer is plugged in and you're away. Nothing leaves this
   computer, but a backup of your home folder may include the copy. If your disk isn't encrypted, the copy is as readable as the files."
   A "Show matching text in results" switch, on by default: off, results show file names only
   and no text is read for them. File-type checkboxes, "Folders whose text isn't read", status ("Reading documents, N
   waiting", "Waiting until you're away", "N documents, X MB of Y", "Full: the oldest
   documents' text makes room", the `content_reason`), a turn-off confirmation with
   Retry, and the Baloo switch's note. Tests: the QML harness of M3 step 3a (each call and
   its arguments, the dialog before `SetContent(true)`, the unconfirmed-delete warning
   outliving Back).
   Done (#119, #113 and #229), with these choices:
   - the size limit stays a matter of `ctl content limit`; the page shows how much of it is used;
   - the warning about text that may still be there also comes from what the daemon says, so it
     is there after a restart too; after a switch to Baloo that couldn't confirm it, the page itself
     remembers it while Settings is open;
   - with a `vesper-search` that can't do it, the section isn't shown; types of documents that the
     page has no name for are kept as they are;
   - the page is longer than its window now: it follows the keyboard, and the result of an action
     is shown at the window's lower edge.

   **Which files couldn't be read (#235).** The page's number opens a list, and
   `vesper-search ctl content unread` prints it: the file, and in plain words that it has a
   password, has no text (only pictures, perhaps), is too big, had to make room, or that its
   reader broke on it. Settled:
   - **files that may hold passwords or keys aren't in it.** The index doesn't know them: they
     are `skipped`, as are files that aren't such documents after all, have too much in them, or an
     encoding that isn't read. All of these are one number under the list, with a line that says
     what they may be. The more harmless ones are told apart, the more of the others hold secrets:
     among text files nothing changed; among PDFs, office documents and books those with a password
     or without text are told apart now, and what is left is damaged, false or secret. That was
     accepted: only the index has it, which whoever can read can read the files too;
   - any app may ask for `Status()`, a sandboxed one too, so `content_unread` counts only files with
     a reason. With the others in it, an app could keep a file out (`AddContentExclude`) and see from
     the number that it was one of them. So with only such files, the page has no button;
   - after the names index was made again, nothing is listed until the texts have their new ids;
   - "too big" is told by the file's size, which the index has anyway, and says nothing about what
     is in the file: it wasn't opened;
   - that a document has a password is in the index, as anybody sees it who opens the file;
   - text files with nothing in them aren't counted, nor are files of which only the first part is
     searched;
   - at most 500 files are named, those that were looked at last;
   - files that wait to be read, an error of the disk too, are under "waits to be read";
   - a sandboxed app is refused, as for the lists of folders;
   - the readers of PDFs, office documents and books have a new version (`Group::version`), so those
     files are read once more: until now, those with a password were `skipped`. As with every such
     change, an index that is nearly full may lose its oldest texts then, as the words of the old
     ones take up room until they are cleaned out; and a file older than what a full index has isn't
     read again before there is room;
   - the page doesn't change the list while the keyboard is in it, only after that.
6. **PDF** (#120): `pdf.rs`, `tests/pdf.rs`. `poppler-utils` and `poppler-data` in the package list (the 0440 hook checks
   `pdftotext`); the `pdf` group through its own worker with its Landlock grant; refused when
   Landlock is missing. Tests: text PDFs, a scanned PDF (empty, counted), an encrypted one,
   a truncated one, a page-tree loop, 5,000 pages (cut at 1,000), a CJK PDF. Timeouts use
   a fake `pdftotext` through the fault hook (a real PDF can't be relied on to take 30 s).
   The fake also tries the `/proc` and bus escapes after `exec`. Risk: Poppler bugs; they
   stay inside the worker (Debian fixes some of them, decision 2).

   As built:
   - The two packages come with `vesper-search`, which depends on them.
   - Landlock gives back `/usr/lib`, `/usr/share/poppler`, `/usr/share/zoneinfo` and
     `/etc/ld.so.cache` to read, and `pdftotext` to run: nothing else of `/usr` or `/etc`, as
     nothing else was opened. Seccomp refuses what leads around Landlock: sockets, `io_uring`,
     shared memory, other processes and their limits, namespaces and mounts, and changing who may
     open a file or its dates. `clone3` gives "no such call", since its flags can't be looked at,
     and so do calls newer than Linux 6.12.
   - A second filter is set just before `pdftotext` starts. It may start no other process, which
     could outlive it, nor take back that it ends with its helper, and have no pair of sockets:
     `socketpair` itself is needed to start a program, but a pair for datagrams can send to any
     socket that has a name, the journal's for one, and neither Landlock nor the unit's
     `RestrictAddressFamilies` stops that. It can't mark or lock the user's file through its
     open descriptor either (`ioctl`, `flock`, most of `fcntl`).
   - Not closed when started without systemd (`vesper-search index --content`): it can ask whether a
     path exists, and a file's size and dates. It has no way to send that anywhere but into the text.
   - The two units are the same but for the helper's name and `LimitCORE`. That is 1 for PDFs:
     when dumps go to a program, the kernel ignores 0 and takes 1 for "none", and `pdftotext`
     can't be marked as not to be dumped.
   - Each PDF gets a new helper. The one for other files stays. If only the helper for PDFs can't
     be started, PDFs wait and all else is read.
   - Without Landlock or `pdftotext`, PDFs aren't opened, texts read before are deleted, and
     `Status` and Settings say why.
   - A scan counts as read, with no text. One that needs a password to open, or is too damaged, is
     skipped; one that only forbids copying is read.
   - A table of passwords has no tabs in a PDF's text, so its headings are looked for: lines of
     nothing but such words ("Site, User name, Password"). One with other headings isn't noticed.
   - Measured (arm64 VM): 5,000 pages in 0.6 s and 25 MB of memory, a 200 MB scan in 0.1 s and
     270 MB, 1 GB of spaces packed into 1 MB in 5.3 s and 17 MB.

Each group starts at extractor version 1; a version bump re-reads only that group.

## Tests, overall

- Rust tests in `src/vesper-search/tests/`, written by Codex from each step's spec; Linux
  only where Landlock, seccomp, sockets or D-Bus are involved, portable elsewhere (macOS
  runs the worker unconfined, for the parsers only).
- `tests/shell/*.sh` (POSIX `sh`): the units' sandbox options, the package list and hook checks,
  the helper's Baloo switch, the Settings page staging.
- Hostile files are generated by the tests in a `mktemp -d` folder; only step 4's few real
  documents are committed.
- The boot test proves the path end to end (a sentence found in the launcher, step 3).

## Owner decisions (2026-12-21)

All ten suggestions accepted: a 1 GiB budget, oldest documents' text dropped first; PDF
in v1; hidden files never read, no override; changed files re-read only when idle on AC;
default skipped folders `CACHEDIR.TAG` folders, `node_modules`, `__pycache__`,
`site-packages`; content results after name results, up to 8 of 20 and at least 5; no
legacy encodings in v1; secret-looking files skipped by the name and content patterns;
the Baloo switch deletes the text index; sandboxed apps keep name results but get no
document text. Implementation may start before Codex critiques this plan; Codex reviews
plan and code when it can.

Decided on 2026-12-22:

- **Other drives aren't read:** no text from files on USB sticks, external or second
  drives. Their file names can still be found as M3 does.
- **Mail and calendar files aren't read** (`.eml`, `.mbox`, `.ics` and the like, contacts
  included).
- **Results show the matching text by default,** and Settings gets a switch that hides it,
  so that only file names show.
- **Chinese, Japanese and Thai:** pairs of letters were to be tested before more of
  document search is built. Done: they are what the index uses now
  (`docs/benchmarks/content-search-cjk-results.md`).

## To confirm with the owner

Nothing open.

## Checked, and not checked

Checked on 2026-12-19:
- FTS5 (sqlite.org): `contentless_delete` since 3.43, and no `secure-delete` on such
  tables; `secure-delete` since 3.42; `unicode61`'s `remove_diacritics 2` and
  `categories` (default `L* N* Co`, glob forms allowed); trigram needs 3 characters;
  `detail` sizes (743 MiB full, 340 column, 134 none, for 1,636 MiB of email); snippet and
  highlight need the text.
- crates.io and RustSec: versions, licenses and minimum Rust versions in the table;
  `zip` 7.3.0 is the newest for Rust 1.85 and its 2026 advisories are fixed only in 9.x;
  `quick-xml` 0.41.0 fixes both 2026 advisories.
- docs.rs: rusqlite 0.40's `progress_handler` (feature `hooks`) and `InterruptHandle`;
  no FTS5 tokenizer API.
- Debian: `poppler-utils` 25.03.0-5+deb13u4 and `libkf6filemetadata-bin` 6.13.0 (its
  extractor list) in trixie; the trixie kernel's config (`debian/6.12/trixie` on salsa)
  has `CONFIG_SECURITY_LANDLOCK=y` and `landlock` first in `CONFIG_LSM`.
- KRunner 6.13 `dbusrunner.cpp`: the six match properties read.
- In this repo: `idle::TIMEOUT` is 5 minutes and the boot test runs 420 s; `Match` is
  answered on the bus thread; `walk.rs` stores `st_mtime` in seconds; `live.rs`'s
  `moved()` purges only when the names rules refuse the new path; `Store::checkpoint`
  runs a bare `wal_checkpoint`; `existing`/`delete_index` accept only `VSR1`;
  `vesper-file-search baloo` disables and stops the service and deletes nothing.

Checked on the trixie dev VM (arm64, same packages as the amd64 image), 2026-12-19:
- `pdftotext - -` (Poppler 25.03.0) reads a PDF on stdin and prints its text. For a
  simple PDF it opened `/etc/ld.so.cache`, `/etc/localtime`, libraries under `/lib/<arch>`
  (merged /usr, so `/usr`), and `/usr/share`; it probed `/etc/gnutls` (absent). The
  Landlock grant is `/usr`, `/etc/ld.so.cache`, `/etc/localtime`, `/etc/fonts`; step 6
  traces a PDF with embedded and missing fonts before fixing it.
- systemd 257.13 user manager: a user service with `RestrictAddressFamilies=none` is
  refused even `AF_UNIX` sockets; `PrivatePIDs=yes` works (the process is pid 1), with a
  journal line "Supervising process … which is not our child" per run (count it with the
  journal-noise measurement in 2a).
- dbus-daemon 1.16.6: `GetConnectionCredentials` returns `ProcessFD`, so the caller check
  uses the pidfd and the pid-reuse race doesn't apply.
- shared-mime-info 2.4 lists 197 subclasses of `text/plain`, including `text/html`,
  `application/rtf`, `application/xml`, `text/csv` and `text/markdown`: the plain-text
  group must exclude HTML, RTF and XML (their own steps, or skipped) rather than take every
  subclass.
- `miniz_oxide` 0.9.1 builds and round-trips with Rust 1.85.1.

Not checked (each is a step's first task):
- The memory `pdftotext` uses for a large PDF on stdin (the cap is 768 MiB for the unit).
