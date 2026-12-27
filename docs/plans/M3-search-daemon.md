# Plan: Milestone 3, Vesper's own file index

Status: v3, plus the 2a and 2b designs. Owner decisions recorded. Reviewed by Opus (v1) and Codex (v2) against
KRunner 6.13, Plasma 6.3.6, kscreenlocker 6.3.6, systemd 257, Linux 6.12 and SQLite's
docs; v3 takes in Codex's findings (most shape step 2). Step 1 is built (PR #11).
Builds on the launcher (PR #9, Milestone 2).

## Goal

Replace Baloo as the launcher's file search with `vesper-search`, a small Rust daemon that
Vesper owns: a file-name index that stays current, does its heavy work only when the
computer is idle and plugged in, never shows a file from a folder the user excluded, and
has a simple settings page. It is also the store that Milestone 4's optional semantic
search builds on.

Roadmap items: Rust indexing daemon (incremental, idle and plugged-in only), D-Bus
interface used by the launcher, settings page for what gets indexed.

## Why not keep Baloo

Baloo works (M2 uses it), but for Vesper it has limits we can't change from outside:

- **Exclusions are not enforced at query time.** A folder excluded after its files were
  indexed keeps showing them until Baloo prunes its index (found in Codex's M2 review).
- **Indexing control is coarse.** It runs on battery unless the user changes it, and
  content indexing is one global switch.
- **Logs.** Its query parser can `qDebug()` the whole search text (M2 turned
  uncategorized debug output off for all Qt apps to stop it).
- **Paths in launch counts.** Its match ids are file URLs, so KRunner's launch counts
  store opened files' paths (accepted in M2). Our runner can use opaque ids instead.
- **No room for M4.** Semantic search needs our own store next to the names (embeddings,
  tags).

The M2 benchmark (`tools/bench/search-bench.sh`) gives the baseline to beat on the owner's
laptop. The switch only happens if `vesper-search` is at least as fast.

## Approach

One Rust binary, `vesper-search`, run per user as a systemd user service.

### Store

SQLite (decision 1), in WAL mode, written by one writer thread only; queries read.

- One `entries` table (files and folders): a parent id plus a name, not full paths, so
  renaming a folder changes one row and no path goes stale. Ids are never reused
  (`AUTOINCREMENT`), and each index has a random incarnation number.
- An FTS5 table over lowercased names (`content=` the entries table, `trigram`
  tokenizer) for substring matching, plus an ordinary index for prefix lookups.
- Search matches names, not paths: "photos/beach" finds nothing (paths are shown, not
  searched).
- Trigram matching is exact substring matching: "invo" finds `Invoice-2026.pdf`,
  "invoce" does not. When nothing can be shown, a fallback ranks names by shared trigrams
  and keeps those within a small edit distance (done in Rust). It is best effort: a typo
  that leaves no trigram in common ("abcde", "abxde") isn't found.
- Query text is always passed to FTS5 as a quoted phrase (with `"` doubled), so `-`, `*`,
  `AND` and quotes in a search are plain characters, not syntax.
- The runner asks KRunner for 3 characters, the same as Baloo's runner
  (`Min-Letter-Count=3`). The library and CLI also take 1 or 2, matching name starts
  only (trigrams need 3).
- Typos allowed: none up to 4 characters (one typo in so few letters matches far too
  much: "taxi" in "syntax"), one up to 7, two from 8. Queries are cut at 255
  characters.
- The index marks itself with SQLite's `application_id`; any other file at the index
  path, even an empty one, is never opened, changed or deleted (step 1 review: `--db`
  pointed at a document used to replace it). FTS5's own `secure-delete` is on, so a
  deleted name's terms leave the index at once, except that a piece of it (three characters
  at most) that began a page of the index can stay as the page's key until the next
  clean-up (see Privacy).

### Ranking, in tiers

1. The name starts with the query: an indexed prefix lookup, `LIMIT`ed.
2. A word in the name starts with it.
3. The name contains it (FTS5).
4. The typo fallback, only if 1 to 3 found nothing that may be shown (so excluded exact
   matches can't hide a visible typo match).

Before all of them come exact names: files and folders whose whole name is the text, or
whose name without its extension is (`budget` for `budget.ods`), with the same folding and
filters. Pages of name starts are newest first, so an old exact name can lie behind
thousands of newer names: when name starts are left unread, exact names are looked up by
themselves on the name index. Among exact names, opened files are first, then whole names.

Within a tier, recently modified files come first, then shorter names. Name starts and
substring matches are each read in pages of 2,000, newest first. Further pages (at most
10) are read only while a page could still add a result that may be shown, which
matters when many indexed files have moved or been excluded since the last crawl. Word
starts (tier 2) are ranked within the substring pages read: an older word start behind
2,000 newer mid-word matches can be missed. The typo fallback takes its candidates by
FTS rank. The query plan of a common term, and whether word starts need their own
lookup, are checked in step 2 before the latency target is promised. Hidden files are
not indexed by default.

### What is indexed

File and folder names (decision 2) under the indexed folders (default: home).

Default exclusions:
- hidden files and folders (which covers `~/.cache`, `~/.local` and `~/.config`);
- Trash;
- network filesystems (nfs, cifs, sshfs and other FUSE network mounts), removable media
  (`/media`, `/run/media`) and Plasma Vaults.

Filesystems are recognised by mount type, not by device number, so btrfs subvolumes in
home are still indexed. Exclusions match whole path components, so `~/Work` does not
exclude `~/Workshop`. The index's own files are never indexed, hidden files included.

Mounts (Codex's review):
- A skipped type mounted *inside* a root is never walked. If the home folder itself is
  on a network filesystem, file search starts **off**, and the settings page says why
  (the user can turn it on). An index on a network filesystem is avoided too: WAL needs
  local shared memory.
- The mount table is read at start and again whenever it changes (`/proc/self/mountinfo`
  signals changes), so a Vault unlocked later is dropped from the watches. inotify does
  not report a mount over a watched folder by itself. An unreadable mount table is an
  error, never "no mounts".
- Bind mounts and other aliases of a folder are indexed once, under the path the user
  chose.
- The walk opens each folder through its parent's handle without following links
  (`openat` with `O_NOFOLLOW`), so a folder swapped for a link while it is walked
  can't lead the walk into another tree. (Step 1 walks by path and checks at query
  time that a result's folder still resolves to itself.)

### Staying current

The daemon calls inotify through `libc` (no extra crate to vendor) and keeps its own map
from watch to folder id.

- **New folder:** add its watch first, then read it, so nothing created in between is
  missed.
- **Applying events:** each event becomes an idempotent upsert, using `stat` at the time
  it is applied. Events are batched every few seconds into one transaction.
- **Renames:** `IN_MOVED_FROM` and `IN_MOVED_TO` are paired by cookie, across batches,
  for a short time. An `IN_MOVED_TO` without a partner is a folder moved in: walk it. An
  `IN_MOVED_FROM` without one is a folder moved out: drop its subtree and its watches.
- **When unsure** (`IN_Q_OVERFLOW`, an unpaired event that can't be placed, a watch that
  can't be added), the affected folder is marked dirty. A dirty folder is walked again:
  its watches and its membership are rebuilt from the disk. After an overflow that means
  the whole root.
- **Sweeps are scoped:** each walk carries a generation number for its scope (a root,
  or a subtree), and only rows in that scope with an older generation are swept, after
  the events queued during the walk are applied. (Step 1's crawl sweeps everything; it
  only ever walks every root.)
- **Crash consistency:** a walk killed midway leaves its scope dirty, and it is walked
  again on the next start. A corrupt database is deleted and rebuilt.
- **Watch limit:** Vesper keeps the kernel's `fs.inotify.max_user_watches` (Linux 6.12
  sets it from RAM; writing a fixed number could lower it). Folders that get no watch
  are listed in the status as "not watched" and walked on each reconcile.

### Idle and plugged-in

1. **First index** (no index yet): walk the indexed folders and add watches, at idle
   priority, even on battery (decision 5).
2. **Every later start:** add the watches from the folder list already in the index, with
   no walk, so searches work at once. Changes made while the daemon wasn't running are
   caught by the next reconcile, except a root that is now another folder: its old rows
   are deleted and it is walked at once.
3. **Reconciles and rebuilds** (walks that `stat` everything): only on AC power and when
   the session is idle. A running reconcile pauses at the next batch when input returns or
   the power is unplugged.
4. **Power:** UPower's `OnBattery`, on the system bus: the initial value, then its change
   signal. If UPower isn't there or restarts, the state is unknown and counts as battery.
   Any client can send a signal straight to the daemon, so only UPower's own (by the
   unique name the bus gives) and name changes from the bus itself count; the same
   holds for the screen locker.
5. **Idle:** the daemon is a Wayland client of KWin's `ext-idle-notify-v1` (what
   KIdleTime uses; on Wayland Plasma answers `GetSessionIdleTime` with NotSupported),
   with a 5-minute timeout. A locked screen (`ScreenSaver.ActiveChanged`, with its
   initial state) counts as idle even when an inhibitor, such as music, is active, but
   only while its signals are subscribed (an unlock must not be missed). Without a
   Wayland connection the session counts as active; a lost one is tried again after
   5 s, doubling to 5 minutes, back to 5 s once the notice is set up. A compositor that
   lacks the protocol at the first connection isn't asked again. (2c: the few Wayland
   messages needed are written by hand in `idle.rs`, no crates; the bus thread reads
   all three sources in its poll loop and `Status` reports `on_ac` and `idle`.)
7. **The routine rescan:** each start queues a walk of every root that waits for AC and
   idle. It isn't marked dirty (the next start queues it again) and doesn't make the
   state "waiting" or count in `walks`: the index isn't known to be behind. A recovery of
   the same root (lost events, say) turns it into one that counts and is kept.
6. **Priority:** only the indexing threads run at idle priority (`SCHED_IDLE` and the
   idle I/O class, set per thread). The thread that answers searches does not, so a busy
   CPU doesn't slow search. The `none` I/O scheduler NVMe drives use ignores I/O
   priority, so the indexing threads also pace themselves.

### Results in the launcher

The daemon is a KRunner D-Bus runner: it implements `org.kde.krunner1` (`Match`,
`Actions`, `Run`, `Teardown`; matches are `a(sssida{sv})`) and installs
`/usr/share/krunner/dbusplugins/vesper-search.desktop`, with Baloo's runner keys under
their full names: `X-KDE-PluginInfo-Name=vesper-search`, `X-Plasma-API=DBus` with the
service and path, `X-Plasma-Request-Actions-Once=true`,
`X-Plasma-Runner-Min-Letter-Count=3`, `X-Plasma-Runner-Unique-Results=true`,
`X-Plasma-Runner-Weak-Results=true`.

Each match keeps what M2 shows today with Baloo:
- the same **categories** as Baloo (Folders, Documents, Images, Audio, Videos and so on,
  from the file type), translated with Baloo's own message catalog
  (`plasma_runner_baloosearch`), since the launcher shows the category on each row;
- the **"Open Containing Folder"** action;
- a `relevance` from its tier and rank;
- an **opaque id**, `vesper:<incarnation>:<row id>`. Row ids are never reused and the
  incarnation changes with a rebuild, so a stale id can't name another file. KRunner's
  launch counts then hold ids, not paths. (Baloo's ids are file URLs, which also let
  KRunner merge them with other runners' file results; the launcher shows no other file
  runner.)

**Trial and switch:** (2c, as built) the launcher's `RunnerModel.runners` allows both
`baloosearch` and `vesper-search`, and the user's `krunnerrc` (`[Plugins]`) turns exactly
one on: Baloo by default, since the plugin is `EnabledByDefault=false`.
`vesper-file-search vesper|baloo` flips both keys with `kwriteconfig6 --notify`, and
KRunner's `RunnerManager` reloads on that notice (its `KConfigWatcher` on the
`Plugins` group, KRunner 6.13), so the launcher, KRunner and Kickoff all use the new one
from the next search, without a restart, and file results never show twice. The old
runner is turned off first, so a switch that stops halfway leaves none on, never both. (v3 planned a launcher config key instead; one
switch in `krunnerrc` covers every KRunner client.) Step 3 flips the default in
`/etc/xdg/krunnerrc` and updates the 0430 hook and the launcher tests together.

### Opening a file

KRunner sends `Run` to the daemon. Before opening, the daemon checks again:
- the id's incarnation and row still exist;
- the current policy still allows the path;
- the path resolves to itself (no folder on the way was swapped for a link since);
- the file still exists.

Otherwise nothing opens. Opening goes through KDE's own opener, `kde-open` (KIO's
`OpenUrlJob`: the default app for the type, the app's arguments, an app that is
already running, folders in Dolphin, the KIO prompt for executables, and its own error
dialog if opening fails). It is started over D-Bus as a transient `app-*` scope of the
user's systemd manager (`StartTransientUnit`), not as a child of the daemon, so it has
the user's normal environment and priority rather than the daemon's sandbox. Focus with
no activation token is checked in the VM.

### Policy and control

- **One policy file**, `~/.config/vesper/search.conf`: on or off, roots, exclusions,
  hidden files. It is replaced atomically (a new file, then a rename) and lives outside
  the index, so a rebuild or a crash can't lose it. The daemon reads it before it
  touches the index or the disk.
- **Off really means off:** with search off, the daemon (started by login, by D-Bus
  activation, or by a direct `Match`) creates no index, walks nothing, answers no matches
  and exits. Turning it off also deletes the index (connections closed first, then the
  database and its `-wal`, `-shm` and `-journal` files). An interrupted delete is
  finished on the next start.
- **One writer:** the daemon owns its D-Bus name, so only one runs per user, and it is
  the only process that writes the index. `vesper-search index` (step 1's CLI) asks
  the daemon when it is running.
- `org.vesper.Search1` on D-Bus: status (including "not watched" folders and mount
  notes), pause, resume, reindex, and changing the policy. A change is written to the
  policy file before the call returns; replies in flight from before it are dropped.
- `vesper-search ctl ...` calls it, and changes the policy file itself when the daemon is
  off, so turning search back on works without the daemon.
- The "File Search" page in Vesper Settings calls `org.vesper.Search1` directly over
  D-Bus (`org.kde.plasma.workspace.dbus`, as the top bar button does). It shows success
  only after the reply, and no folder name goes through a shell.
- D-Bus error replies never include the query, because KRunner logs them.

### Start and stop

- `WantedBy=graphical-session.target`. While Baloo is the default it is not enabled for
  everyone (a second indexer would cost battery for nothing): `vesper-file-search vesper`
  enables it for that user, `baloo` disables it. Step 3 enables it for all users with
  `systemctl --global enable` in the 0440 hook. D-Bus activation goes through the unit
  only (`SystemdService=`, with `Exec=/bin/false`, so it never starts outside the
  sandbox; the ISO ships `dbus-user-session`). Both honour the policy file (above).

### Sandbox (user unit)

- `PrivateNetwork=yes` and `RestrictAddressFamilies=AF_UNIX`. The buses are path
  sockets, so D-Bus still works. `IPAddressDeny` is not used: it needs BPF, which the
  user manager can't load.
- `ProtectSystem=strict` and `ProtectHome=read-only` (through user namespaces, enabled on
  Debian).
- `StateDirectory=vesper/search` with `StateDirectoryMode=0700` (under
  `$XDG_STATE_HOME`), and `ConfigurationDirectory=vesper` for the policy file's folder
  (made 0700 if missing; an existing folder keeps its mode, systemd only notes it).
- `SQLITE_TMPDIR` is the state folder: SQLite needs a writable temp folder, and
  `ProtectSystem=strict` makes `/tmp` read-only. (Found in the VM: without one the index
  failed to open.) Not `PrivateTmp`, which would hide a search folder under `/tmp`.
- The session bus is not filtered: opening a file goes through systemd's
  `StartTransientUnit`, which no D-Bus filter can narrow to `kde-open`. A daemon taken
  over could ask systemd to run something else, as any program in the session can; the
  sandbox bounds what the daemon's own code can do with files and the network.
- Checked in the booted image, not only on paper: a write to home fails; index and WAL
  writes work; both buses and the Wayland connection work; an opened app runs outside
  the unit with its normal environment and priority.

## Packaging and build

This is Vesper's first compiled code. Until now the image only copies QML, scripts and
config files.

- **Source:** `src/vesper-search/`, a Cargo crate with `Cargo.lock` committed and
  `rust-version = "1.85"` (trixie's `rustc`).
- **Libraries:** SQLite is Debian's `libsqlite3` (3.46; trixie's build enables FTS5),
  not bundled. Crates come from crates.io, pinned with checksums in `Cargo.lock`
  (decision 4), checked by `cargo deny` in its own job (it needs the network for the
  advisory database).
- **Build (step 1):** `make deb` and CI build the `.deb` in a `debian:trixie` container;
  CI installs it and runs a search with it. Dependencies come from the binary
  (`dpkg-shlibdeps`).
- **Before it enters the ISO (step 2):**
  - the crates are vendored from `Cargo.lock` (Linux targets only), and the `.deb` is
    built with `--frozen --offline` with the network off, so the build uses exactly the
    pinned sources;
  - the package carries the crates' license notices in `/usr/share/doc/vesper-search/`;
  - the ISO job waits for the Rust job and installs the exact `.deb` it tested (from
    `config/packages.chroot/`).
  - (2c, as built) `make deb` builds a toolchain image (`tools/build/deb-build.Dockerfile`),
    vendors with the network on (`build-deb.sh fetch`), then builds with
    `--network none`: since Milestone 5 a proper Debian package with its source package
    (`docs/plans/updates.md`, "How a package is made"). CI's `deb` job runs the
    same command on the host, installs the result in a fresh trixie container, and hands it
    to the ISO job. The notices are
    `/usr/share/doc/vesper-search/copyright`: every crate of `Cargo.lock` with its copyright
    and license.

Once this pipeline exists, other compiled helpers cost much less. One example is fixed
chip groups for the launcher, which the owner asked about in M2.

## Privacy

- The index holds names and paths, the same kind of data as Baloo's index now. It is
  mode 0600, in a 0700 folder. Its folder must belong to the user and not be writable
  by others, and a new index is built under a temporary name and then linked into
  place, so no other file is ever taken over or replaced.
- vesper-search never stores or logs a query: it logs counts and timings only, and a
  test turns on debug logging and checks that no query or path appears. That covers
  Vesper's parts. KRunner's own window (Alt+Space) keeps its query history per its own
  settings, as it does with Baloo today; Vesper's launcher keeps none (M2).
- Deleting data deletes it, in the files Vesper controls, but **not all of it at once**:
  - SQLite's `secure_delete` and FTS5's `secure-delete` are on, which take a deleted row out
    of its table and the search index;
  - two kinds of traces stay in the index file until a clean-up, up to a week later or more
    if the computer isn't left idle on AC (`Store::clean_names`, `Store::rewrite`):
    - **whole names** of a few deleted files, without their path, in unused space of pages
      that were split while the name was still there. Of 100,000 deleted names out of
      500,000, 70 were still in the file. Newer SQLite no longer leaves them (none were found
      with 3.55.0); trixie's 3.46.1 does;
    - pieces of up to three characters that serve FTS5 as page keys;
  - **the clean-up** has the writer merge the search index with FTS5's own `merge`, in small
    steps, and then write the whole file anew (`VACUUM`). It runs when the session is idle on
    AC with no events or walks waiting, once no name was added for a minute (but it waits ten
    minutes at most), only if a name was deleted or renamed, and at most once a week, counted
    from its start. An index from before this is cleaned once. Excluding a folder doesn't
    start one;
    - once begun, the merge is also carried along by FTS5's automerge, a little with each name
      stored, whether or not the computer is idle: also after the user is back;
    - names added meanwhile don't disturb the merge, and a cap on the work of one clean-up
      (about twice what it takes undisturbed) holds whatever happens;
    - `VACUUM` stops as soon as the user is back, the power goes or a command arrives, except
      while the finished copy is put in place. Stopped three times, it waits for the next
      clean-up, as it does without twice the file's size and 256 MiB free. Stopped or after a
      crash, the index is as it was;
    - at 500,000 names (142 MiB, a fifth deleted; Apple M2 Pro): the merge takes 0.8 s in 92
      steps (median 7 ms, longest 21) and writes 210 MiB; `VACUUM` takes 0.7 s, of which the
      last 0.4 s can't be stopped, writes 320 MiB and needs 218 MiB more disk meanwhile; the
      file shrinks to 106 MiB. The slowest search during it took 21 ms, against 8 before.
      File events wait that long. A slow disk takes longer, not measured;
  - what the disk itself keeps of overwritten or freed blocks is beyond this;
  - deleted rows stop being shown at once;
  - the WAL is checkpointed, and the result is checked: if a reader blocks it, it is
    retried, and finished on the next start if needed;
  - turning file search off deletes the index and its side files, and the settings page
    says so.
- An excluded folder's whole subtree is purged as soon as it is excluded. Query-time and
  `Run`-time checks (current policy, the path resolving to itself, the file existing)
  are a second line of defense. Deletes they find are queued to the writer.
- No network (see Sandbox), no telemetry. Opaque match ids keep paths out of KRunner's
  launch counts.

## Baloo after the switch

Once `vesper-search` is the launcher's file search, Vesper's `/etc/xdg/baloofilerc` turns
Baloo indexing back off (Debian's default), so files aren't indexed twice (decision 3).
What that changes for Dolphin is checked in the VM and reported to the owner first: its
search bar without an index, and the `tags:/` and `timeline:/` views, which read Baloo's
index. If the cost is too high, the other option is to keep Baloo for Dolphin while the
launcher uses vesper-search. A user's own Baloo setting still wins over Vesper's
default. The File Search tile in Vesper Settings opens Vesper's page instead of KDE's.

## Steps (one PR each)

1. **Daemon core (PR #11):**
   - the crate, the store, the crawler, ranking and the typo fallback, and a CLI query;
   - the Rust tests;
   - CI builds the `.deb`, installs it and searches with it, and runs the checks.

   Not in the ISO.
2. **Live index, policy and runner**, in three stacked PRs (split 2026-12-13 to keep each
   reviewable; see "Step 2a" below):
   - **2a, live index:** the policy file, the walk through folder handles, inotify with
     the recovery rules, scoped sweeps, a `daemon` command that keeps the index current,
     the idle-priority indexing thread, mount changes; power and idle as injected
     sources (no UPower or Wayland yet, so routine reconciles don't run).
   - **2b, D-Bus:** `org.kde.krunner1`, `org.vesper.Search1`, `ctl`, opaque ids, `Run`
     through `kde-open`.
   - **2c, in the image:** the unit and sandbox, activation, UPower and idle sources, the
     vendored offline `.deb`, the ISO job, the launcher's trial setting, the boot test.

   Together:
   - the policy file, inotify with the recovery rules, scoped sweeps, AC and idle;
   - `org.kde.krunner1` (categories, the containing-folder action, opaque ids),
     `org.vesper.Search1` and `ctl`;
   - the unit and its sandbox, D-Bus activation, opening through `kde-open`;
   - the vendored, offline `.deb` build, license notices, the ISO job using the tested
     `.deb`.

   In the ISO with search **off for the launcher**: Baloo stays the default, and the
   plugin is disabled, so there are no duplicate file results in the launcher, KRunner or
   Kickoff. `vesper-file-search vesper` switches the user to vesper-search for the
   trial (see Trial and switch). **Gate:** the benchmark below, on the owner's laptop.
   After 2c, before the switch: **2d**, search filters, acronyms and (opt-in) ranking by
   the files you open, in three PRs (see "Step 2d design").
   - **2d-1, schema and filters:** built. Filters work in the index, `Match` and the CLI;
     the launcher still uses Baloo by default.
   - **2d-2, acronyms:** built. Initials are a tier between word starts and substrings,
     and the runner takes queries from 2 characters.
3. **Settings and switch**, in two PRs (split 2026-12-18, so the page can help the trial
   while the switch waits for the benchmark):
   - **3a, the File Search page** (see "Step 3a design"): Vesper Settings' File Search
     tile opens Vesper's own page. It shows which search the launcher uses, lets the user
     try Vesper's (the trial switch, without a terminal) or go back, and, while Vesper's
     is in use, its status and settings over `org.vesper.Search1`. Baloo stays the
     default. Built; where it differs from the design, see "As built" at the end of the
     design.
   - **3b, the switch** (after the benchmark on the owner's laptop): the launcher uses
     vesper-search and the plugin is enabled by default; the 0430 hook and the launcher
     tests change with it; Baloo indexing goes off, after the Dolphin report (decision 3);
     README. The helper's defaults for a missing key flip with it, "Use Baloo" must also
     turn Baloo's indexer back on, and `systemctl --user disable` can't override a unit
     enabled for all users: tests for a fresh profile, an upgraded one, and switching
     back across a new login.

### Step 2a design

v2, after Codex's critique of v1. The rule: an event is a hint to look again, never a
fact to apply. The disk is checked when the hint is applied, so a late or out-of-order
event can't leave a wrong row.

- **One writer thread** owns the write connection. It waits (`poll`) on the inotify fd,
  `/proc/self/mountinfo` (`POLLPRI`/`POLLERR` signal a mount change; `POLLIN` is always
  ready) and a wake-up fd for commands (2b). Events are read as they arrive and applied
  in one transaction about every 2 seconds, or sooner when many are queued.
- **A process lock:** the daemon and `vesper-search index` take an exclusive `flock` on
  the index's folder before opening the index, so only one writes it. `query` with the
  default index follows the policy file (search off: no results).
- **Inode in each row** (schema 4): a folder replaced by another folder (a new inode)
  is a new row with a new id, and its old subtree is deleted. A file replaced by another
  file at the same name (an editor's save) keeps its row and id and takes the new inode,
  as Baloo's path-based ids do (decided after 2b; see below). `Run` checks the inode
  stored now, so an id opens the file at that name once the change is indexed. The
  inode alone tells files and folders apart: the device number is stored but not
  compared, since the same filesystem can get another one at boot (disks found in
  another order, btrfs, LVM).
- **Applying a hint** `(folder id, name)`: the folder's path comes from the index; the
  name is `lstat`ed now. Missing, excluded or hidden: the row and its subtree are deleted
  and their watches dropped. Present: it is upserted; a new folder, or a folder replaced
  by another, is walked.
- **Renames:** a `MOVED_FROM` is paired with the `MOVED_TO` of the same cookie found in the
  same read, or in one more read within 10 ms (the kernel queues the two together).
  Paired: the destination row, if any, is deleted with its subtree, then the moved row
  takes its new parent and name (same id; its subtree and watches follow). Except a
  file over a file (an editor's save): the destination keeps its row and id and takes
  the new file, whose own row goes. Two files swapped (`RENAME_EXCHANGE`), or renamed
  there and back, are each checked on disk where they are, keeping both rows (events in
  between that name neither file are passed over; across two batches, the first file
  gets a new id). If the new place is excluded or hidden, or an exclusion lies inside
  the moved folder, it is handled as a hint (deleted, or walked again). Unpaired: each
  side is a hint.
- **Walks** keep a stack of folder ids, not handles. For each folder: its path is read
  from the index; it is opened from the root down, one `openat` per component with
  `O_NOFOLLOW | O_DIRECTORY`; its inode is checked against the row (a mismatch is a hint
  on its parent; for a root, or one not recorded yet, the rows below it are deleted);
  the watch is added through `/proc/self/fd/N` with `IN_ONLYDIR`; then it is read
  (through the same handle, `fdopendir`, with `fstatat` for each entry) in batches of
  2,000 entries, with queued events applied between batches. No handle is held between folders, so a deep tree can't run
  out of descriptors, and a folder moved meanwhile is read at its new place. A folder
  moved into the scope of a running walk is pushed onto its stack. A folder an event
  deleted is skipped.
- **Generations:** each walk takes a new generation; every write (walk or hint) uses the
  newest one. A walk's sweep deletes rows under its scope with an older generation,
  after all queued events are read and applied, in the transaction that clears its
  dirty mark.
- **Dirty scopes** are stored (a `dirty` table), set when a walk starts or a recovery is
  needed, and cleared only by a completed walk with no overflow since it started; a walk
  killed midway is redone on the next start.
- **Overflow** (`IN_Q_OVERFLOW`): every root is dirty and gets a recovery walk. The watches
  stay (an overflow loses events, not watches), so changes after it are still applied. A
  walk clears its mark only if no overflow happened since it started; otherwise another
  walk is queued.
- **What runs when:** hints, renames, purges for privacy, and walks of a folder that was
  created, moved in or replaced run at once, at idle priority. Recovery walks (an
  overflow, a failed watch, an unfinished walk found at start, a mount change) and
  routine reconciles wait for AC and idle (decision 5: only the first index walks on
  battery). 2a injects power and idle; without a source they count as battery and active.
- **Watches:** `IN_IGNORED`, `IN_DELETE_SELF` and `IN_UNMOUNT` retire the watch and make a
  hint on the folder's parent. A watch that can't be added (`ENOSPC`) is listed as "not
  watched" and its folder is walked on each reconcile. A watch the kernel returns for a
  folder already watched under another path (a bind mount) keeps its first owner, and
  the alias isn't walked.
- **Left for 2b (from Codex's PR review):** the daemon reads the policy at start; live
  changes (Settings, `ctl`) arrive over `org.vesper.Search1` in 2b, which also reloads it
  when the file is replaced. An index deleted while the daemon runs is noticed in 2b
  (the daemon watches its own folder and reopens under the writer lock). 2b's reader
  threads open SQLite directly, not through `open_read`, whose header check would close
  a descriptor and drop the writer's locks.
- **Mounts:** mountinfo is parsed with mount ids. A new mount of a skipped type inside a
  root has its subtree purged at once; any other new, removed or replaced mount inside
  a root marks its folder dirty, and one above a root marks the root dirty (a drive
  mounted again, say).

### Step 2b design

v2, after an Opus critique of v1 (Codex was at its usage limit; it reviews plan and
code with the PR). Checked against KRunner 6.13, KIO 6.13, kde-cli-tools and
plasma-workspace 6.3.

- **Two threads, no shared locks.** The bus thread (normal priority) owns the session
  bus, the signalfd, the policy and the rules it searches with, and a read-only SQLite
  connection. The writer thread is 2a's loop; it lowers its own priority to idle, so a
  lock it held could stall searches: the threads share only atomics (counters, the
  state, a ready epoch) and two channels, each with an eventfd to wake the other side.
  Signals are blocked before any thread starts and read by the bus thread, which also
  covers search being off (no writer).
- **D-Bus library:** the `dbus` crate (libdbus, Debian's), Linux only; two crates, MIT
  or Apache-2.0. Calls are dispatched by hand. The bus thread polls the connection's fd,
  its eventfd, the signalfd and the mount table, then reads and handles every queued
  message. Its own calls (systemd, the file manager) are sent without waiting; replies
  are handled in the same loop, so a slow callee never stalls `Match`. The logic it
  calls (ids, types, icons, the `Run` checks, policy edits) is in portable modules
  tested on macOS.
- **The reader and the index file.** `Store::open` and `delete_index` open and close the
  index file themselves, which drops every POSIX lock SQLite holds on it in this
  process. So: the reader opens SQLite only (`open_beside_writer`), and only after the
  writer has published a ready epoch, which it does once `Store::open` returns. Before
  it closes, deletes or reopens the index, the writer clears the epoch, asks the bus
  thread to drop its reader and waits for the answer.
  Files are only ever deleted in the folder that is locked, through its open descriptor:
  a link on the way may lead to another folder by then, whose index is another process's.
  Side files go only if they are SQLite's (their first bytes); with any other file under
  one of those names nothing is deleted, and the index isn't opened for writing either,
  because SQLite deletes a `-journal` it can't read.
- **Starting:** `RequestName` with `DO_NOT_QUEUE` first; if another instance has the name,
  exit 0. A policy file that doesn't parse leaves the index untouched and the bus up in
  the `error` state (Settings shows the line; `ResetPolicy` writes the default). With
  the writer lock taken (`vesper-search index` running), the state is `busy` and the
  writer retries every 5 s.
- **Names:** service `org.vesper.Search`; `org.kde.krunner1` at `/runner`;
  `org.vesper.Search1` at `/org/vesper/Search`. Both answer `Introspect`.
- **`Match(query)`:** nothing for a query starting with `=` (as Baloo's runner: KRunner's
  calculator), and nothing when search is off or not ready. Otherwise the 2a search over
  the reader with the bus thread's rules and `showable`, at most 20 results (Baloo
  returns up to 10 per category, so the mix of categories differs). Each is
  `(id, name, icon, categoryRelevance, relevance, {urls, subtext, category})`:
  - id `vesper:<incarnation>:<row>`;
  - categoryRelevance as Baloo's runner: Highest (100) when the name, or the name
    without its extension, is the query (case folded), High (70) when the name
    contains it, else Low (30);
  - relevance 0.75 down by 0.01 per result (Baloo starts at 0.75);
  - subtext: the folder, with the home folder shown as `~`;
  - category: the first, in Baloo's runner's order, that the file has: Audio, Images,
    Videos, Spreadsheets, Presentations, Folders, Documents, Archives, Texts, else
    Files. Types come from the mime type as in Baloo's `typesForMimeType`; empty files
    have none (Files).
  - The mime type comes from the name only (shared-mime-info's `globs2`: highest weight,
    then longest pattern; case-insensitive unless `cs`); Baloo's indexer also goes by
    name. The daemon never reads file contents.
  - icon: the mime type's icon (`/usr/share/mime/icons`, else the type with `/` as `-`),
    as `QMimeType::iconName()` gives Baloo's runner.
  - Texts are Baloo's msgids in its catalog `plasma_runner_baloosearch` (Debian ships it
    in plasma-workspace-data), through glibc's `dgettext` after
    `setlocale(LC_MESSAGES, "")` in `main` and UTF-8 output; "Audio" is looked up as
    `ctx\x04Audio`. The language is the one the user manager had at start.
  - Errors from `Match` carry a fixed text (KRunner logs them).
- **`Actions()`:** `openParentDir`, "Open Containing Folder", `document-open-folder`.
  **`Teardown()`** does nothing. **`SetActivationToken`** is accepted and ignored:
  KRunner 6.13 never calls it, and `kde-open` has no token handling.
- **`Run(id, action)`:** the id is parsed; its incarnation must be the reader's (reopened
  first if stale), the row must exist, its path must be allowed by the current rules,
  its folder must resolve to itself, and the name must still be the same file (`lstat`:
  inode and kind as stored). A link must lead somewhere the rules allow.
  Otherwise nothing opens (a count is logged). The path can still change between the
  check and `kde-open` (same-user processes only; they could open the file anyway).
  Then:
  - default: `kde-open -- <absolute path>` (it turns the path into a local URL itself)
    as a transient service of the user's systemd manager: `StartTransientUnit`, mode
    `fail`, `ExecStartEx` with `no-env-expand` (plain `ExecStart` would expand `${...}`
    in a file name), `Type=exec`, `KillMode=process` (the app it starts must not die
    when `kde-open` exits), `CollectMode=inactive-or-failed`, output to `null` (`kde-open`
    may print the path), named
    `app-org.vesper.Search@<random>.service` (the XDG unit name form). A service, not a
    scope: a scope would adopt a child of the daemon, which shares its sandbox (2c).
    Unlike Baloo's runner, `kde-open` doesn't run executables (no open-or-execute
    prompt): a script opens in its app. Names that aren't UTF-8 can't be opened by Qt.
    A desktop entry (`.desktop`) is shown in its folder instead: KIO follows a
    `Type=Link` entry to its target, which the policy may exclude.
  - `openParentDir`: `org.freedesktop.FileManager1.ShowItems([url], "")`, letting D-Bus
    start Dolphin; on an error reply within 30 s, `kde-open` on the folder (as KIO does),
    after the match is checked again against the policy as it is then.
  - Checked in the VM: the opened app runs in its own unit with the normal environment.
- **`org.vesper.Search1`** (Settings, step 3, can only make calls, not receive signals,
  with Plasma 6.3's QML D-Bus module, so it polls `Status` while visible):
  - `Status() → a{sv}`: `state` (`indexing`, `waiting` for AC and idle, `current`,
    `paused`, `off`, `deleting`, `busy`, `error`), `entries` and `folders` (counted when
    asked), `unwatched`, `unreadable`, `walks`, `overflows`, and `reason` (why it is
    off or in error: home on a network filesystem, the policy's bad line, or that searches
    can't open the index). The numbers are 0 while no index is open.
  - `Policy() → a{sv}`: `enabled`, `hidden`, `roots`, `excludes`, as written in the file,
    paths in its escaped form.
  - `SetEnabled(b)`, `SetHidden(b)`, `AddRoot(s)`, `AddExclude(s)` take plain paths (what
    a folder picker gives); `RemoveRoot(s)`, `RemoveExclude(s)` take a path as `Policy`
    returned it. Each edits the current policy, so Settings and `ctl` don't overwrite
    each other. `ResetPolicy()` writes the default. Refused, with
    `org.vesper.Search1.Error.*` and no path in the text: a relative path, `/`, a root
    under `/proc`, `/sys`, `/dev` or `/run`, a root that isn't a folder, and any change
    while the policy file is in error (except `ResetPolicy`).
  - The reply comes after the file is written and the bus thread's rules are swapped,
    so every later `Match` follows the new policy; the writer then purges and walks.
    `SetEnabled(false)` replies only once the index is deleted.
  - `UnwatchedFolders() → as`, `Pause()`, `Resume()` (not kept across restarts; events
    still apply), `Reindex()` (every root walked at once).
- **Policy changes** reach the writer in order, each as a whole policy. Dropped roots,
  new exclusions and (hidden files off) hidden entries are purged at once; new roots, a
  removed exclusion (from its nearest indexed folder) and hidden files on (every root)
  are walked at once, since the user asked. The file is not watched: hand edits are
  read at the next start, as the file says.
- **Off:** the bus thread drops its reader and rules, the writer deletes the index
  under the lock and ends. The bus thread stays, answering `Match` with nothing, and
  exits after 60 s without a call (so D-Bus activation from KRunner in 2c doesn't start
  a process per keystroke). `SetEnabled(true)` starts a writer: a first index.
- **The index deleted while running:** the writer has a second inotify instance on the
  index's folder (the main name deleted or moved, or the folder itself). It then drops
  the index (as above), removes leftover side files under the lock (a stale WAL must
  not join a new index; only files that hold SQLite's headers, or nothing), recreates the folder if needed, and starts again.
- **`ctl`:** `vesper-search ctl status | pause | resume | reindex | on | off | policy |
  add PATH | remove PATH | exclude PATH | include PATH | hidden on|off | reset`. Calls
  are sent with `NO_AUTO_START`; with no daemon (`ServiceUnknown`), policy changes edit
  the file, `off` also deletes the index under the lock, and `pause`, `resume`,
  `reindex` fail with "not running". (`on` takes effect at the next start until 2c's
  unit lets `ctl` start it.) The daemon holds a lock on the policy file
  (`search.conf.lock`, `flock`) for its life; `ctl` takes it before editing the file,
  so an edit never races a starting daemon, and a daemon it can't reach (another
  session bus) makes it fail rather than edit a file the daemon would overwrite.
- **`index`** on the default index while the daemon runs fails with "the daemon keeps
  this index; use vesper-search ctl reindex".
- **Privacy:** no query, path or name in logs or D-Bus errors. Any process of the user
  can call the runner and `Search1` (Flatpak apps with full session-bus access too),
  the same exposure as Baloo's `org.kde.runners.baloo`.
  Since #212 a sandboxed app can't widen the policy or read its folders (`content-search.md`,
  "Sandboxed callers get no text").
- **Decided by the owner after 2b:** an editor's save (a new file renamed over the old,
  or the old deleted and made again within one event batch) keeps the match id, so
  KRunner's launch counts build up as they do with Baloo, whose ids are paths. A file
  deleted in one batch and made again in a later one is a new row with a new id.
  Folders still get a new id when replaced, and a root replaced while the daemon was
  stopped loses its old rows at the next start, which walks it at once. Until the event
  batch is applied (about 2 s), `Run` refuses the old id as changed.
- **Build:** `libdbus-1-dev` and `pkg-config` in the build containers, `dbus-daemon` for
  the tests. Tests: portable modules on macOS and Linux; on Linux a private
  `dbus-daemon` per test (skipped if missing; CI has it) for the bus API, `ctl`, and
  `Run` against stub systemd and `FileManager1` services on that bus.

### Step 2d design: filters, acronyms, files you open

v2 (2026-12-16), after Codex's critique of v1. Ideas credited in `docs/INSPIRATION.md`:
filters from Everything (and Arke), acronyms and ranking by opens from VeloFiles. Three
PRs, in order: **2d-1** schema and filters, **2d-2** acronyms, **2d-3** opens. One schema
bump, in 2d-1, carries every new column and table, so upgrading costs one rebuild (and
one change of KRunner ids), not three.

**Query syntax.** The query (cut to 255 characters, as today) is read left to right into
words: runs of non-spaces, or a double-quoted run (`"Tax Returns"`). An unfinished quote
runs to the end (the user is still typing). A word `key:value` whose key is known and
whose value is valid is a filter; anything else, including an unknown key (`re:`, `C:`)
and a known key with an invalid value (`type:foo`), is name text. The name text is the
remaining words in their original order with their original spacing (the query minus
the filter words, trimmed), so `smoke test` and `a  b` match exactly as today. Keys are
English and case-insensitive; values are lowercased. Filters combine with AND; a key
given twice or with `;`-separated values (`ext:pdf;odt`) takes any of them. At most 8
values per key; extra values and empty ones (`ext:pdf;`) are ignored.

| Filter | Keeps | Valid values |
|---|---|---|
| `ext:<e>[;<e>…]` | files with one of these extensions | letters, digits, `_`, `-`, `+`, at most 16 characters each |
| `file:` | files only | the empty value only (`file:foo` is name text) |
| `folder:` | folders only (Everything's meaning) | the empty value only |
| `type:<kind>[;…]` | files of one of these kinds | `document`, `image`, `audio`, `video`, `archive`, `text`, `presentation`, `spreadsheet` (`mime::kinds`; `document` includes presentations and spreadsheets) |
| `in:<text>` | items with a folder above them (up to and including the indexed root, never the item itself) whose name contains `<text>` | 1 to 64 characters; quoted for spaces (`in:"Tax Returns"`) |

`file:` with `folder:` matches nothing. Invalid filters become name text rather than
errors because the launcher can't show an inert row: a KRunner D-Bus match is always a
result that Enter opens, so a "bad filter" row would be worse than no row. The
launcher's footer help (step 3) lists the keys. `path:` is left out: `in:` covers its
common use, and whole-path matching needs paths stored as text, which the index avoids.

**Schema (one version bump; an older index is rebuilt, as on every bump).** Derived
columns are filled in one place, the store's row writers (`upsert_row`, `put`,
`move_row`), so walks, crawls and live renames can't disagree.
- `ext TEXT NOT NULL`: the lowercased text after the last `.` of a file's name when that
  `.` is neither the first nor the last character; `''` for files without one
  (`.profile`, `name.`, `Makefile`); folders `''` too (dotted folders get no extension).
- `kinds INTEGER NOT NULL`: a bit set of `mime::kinds` from the name, the same `globs2`
  lookup the runner does. Empty files follow the runner's rule (their category is
  "Files", no kind). The index records the `globs2` it was built with (size and mtime in
  `meta`); a changed table makes the next start recompute `kinds` (a batch update, no
  walk). Kind lookup is benchmarked in the first crawl (`type_of` walks the glob list
  per name); if it is too slow, a suffix map from the literal `*.ext` globs goes first.
- `initials TEXT NOT NULL`: one character per word of the name before its extension,
  from the original name (case boundaries need it), then lowercased. Words split at
  characters that aren't letters or digits, at a lowercase-to-uppercase change
  (`InvoiceReport`), and between letters and digits (`report2024`): `invoice-report.pdf`
  gives `ir`, `MyTaxReturn2024.ods` gives `mtr2`.
- Indexes, chosen so each filter-only query reads in order and stops (SQLite's `LIMIT`
  counts rows returned, not rows examined, so an index that only orders isn't enough):
  `(is_dir, mtime, id)`, `(ext, mtime, id)`, `(initials)`, and a table
  `entry_kinds(kind, mtime, id)` (primary key in that order, a row per kind bit, kept by
  the same writers) for `type:`. Several values (`ext:pdf;odt`, `type:image;video`) are
  read as one ordered stream per value, merged newest first in Rust, each stream
  `LIMIT`ed: no temporary sort.

**Where filters apply.**
- With name text: the filters become SQL conditions on every candidate lookup (prefix,
  substring, typo, acronym), so pages aren't spent on rows a filter drops. `in:` is
  checked while resolving paths (each candidate's ancestors are read to build its path
  anyway), and rows it rejects count like rows `keep` rejects, within the existing
  bound of 10 pages of 2,000.
- Without name text: `ext:`, `type:`, `file:` and `folder:` read their index newest
  first, merged as above, with `in:` checked per row; the walk stops at 20 shown or
  20,000 rows read. Results are the newest matches globally, except when `in:` rejects
  most rows read: then they are best effort, which the runner can't show and the plan
  accepts. `in:` alone (no other filter, no name text) shows nothing in v1: a fast
  newest-first listing under folders found by name needs an index of descendants,
  which isn't worth it yet.
- `in:` text of 3 or more characters finds its folders through the FTS trigram table
  (phrase-quoted `MATCH`, joined to `entries` by rowid, `is_dir = 1`); shorter text
  through a bounded `instr` scan of folders only, which are far fewer than files.
  Nested matching folders are deduplicated.

**Acronyms (2d-2).** Name text of 2 to 8 letters and digits, no spaces, also reads
`initials >= q AND initials < q_next` (a binary range on the folded text, like the
existing prefix lookup; no `LIKE`). Prefix-only: predictable, and an index range.
Acronym matches are a tier between word starts and substrings:

1. name starts with the text;
2. a word in the name starts with it;
3. **the name's initials start with it** (new);
4. the name contains it;
5. the typo fallback, only when nothing visible was found in 1 to 4.

Candidates from every source are merged by id, each keeping its best tier, before
filters, `keep` and truncation. KRunner only sends queries of at least the runner's
minimum length, 3 today (`X-Plasma-Runner-Min-Letter-Count` in `vesper-search.desktop`),
so `ir` never arrives. 2d-2 lowers it to 2, which also gives two-letter name starts;
the benchmark checks two-letter queries stay inside the targets (median under 20 ms,
p95 under 50 ms) before it ships. One-letter text never uses acronyms.

**Relevance in the launcher.** The runner gets the parsed name text and each hit's
tier. `category_relevance` uses the name text (not the raw query): Highest for a name
equal to it, High for tiers 1 and 2, Low for 3 and 4 and typos; filter-only results
are High (the user asked for exactly that set), ordered newest first by `relevance`.
KRunner's own launch boost (by match id) still applies on top. The existing tests that
assert substring tier 2 and typo tier 3 move to 3 and 4.

**Files you open (2d-3), off by default.** KRunner already boosts matches it has seen
launched, but only among the results the daemon returns, so a file you open daily that
ranks 40th never reaches it. A daemon-side count fixes that, at a cost: it is a record
of which files you open and when, readable by any program running as you. Vesper is
private by default, so this is **opt-in** (`remember_opens = false` in the policy; the
Settings page in step 3 shows the switch). KRunner's own launch counts are KDE's and
unchanged.

- What counts: a `Run` with the open action whose `StartTransientUnit` call systemd
  accepted, for a file that passes the policy at that moment. Not "open containing
  folder", not a `.desktop` file shown in its folder, not a refused or failed request.
  Whether the app then opened it isn't known (and doesn't need to be).
- The bus thread sends the writer `(incarnation, id)`; the writer, the only writer,
  rechecks the incarnation and the policy and updates `opens(id PRIMARY KEY, score REAL,
  at INTEGER)`, whose rows go with their entry (trigger).
- Frecency: an open sets `score = score * 0.5^((now - at) / 14 days) + 1`, `at = now`.
  Ranking uses the score decayed to the query time; scores below 0.05 count as 0 (one
  open fades out after about 61 days). The writer's maintenance deletes rows whose
  decayed score is below 0.05 and keeps at most 2,000 rows, evicting by score decayed
  to the same instant.
- Ranking: within a tier and typo count, a higher decayed score first, then newer, then
  shorter. Opens never cross tiers and never reorder filter-only results (those stay
  newest first). Candidates: each query also reads the opened rows whose name matches
  the text, through the same filters, so a frequently opened file is found outside the
  first pages.
- Clearing: `ctl forget-opens` and a new `ForgetOpens()` on `org.vesper.Search1` (the
  control interface changes; the runner interface doesn't), and turning the setting off,
  delete the table's rows through the writer, then checkpoint (FTS5 secure-delete and
  the WAL checkpoint already used for deleted names), and bump an opens epoch so a
  queued open from before the clear is dropped. They work with the daemon running or
  stopped (offline, under the writer lock, as other `ctl` edits). `ctl off` deletes the
  index and with it the table; `ctl reset` restores policy defaults, which turns opens
  off and so clears them too.

**Not changed:** results stay names and paths; nothing reads file contents. Other
runners in the launcher see the same text: with the merged runner list, `ext:pdf` can
still bring unrelated rows from other runners (services, settings); the launcher tests
check what actually shows with the real runner list before the README promises
anything.

**Tests.** The parser: keys, quotes (multiword, unfinished), `;`, empty and extra values,
invalid values as name text, unknown keys, repeated spaces preserved, the 255-character
cut. Derived columns: `.profile`, `name.`, `Makefile`, dotted folders, camelCase, digits,
non-Latin letters, one-word names, empty files' kinds, a changed `globs2`. Each filter
alone and combined, with and without name text; filter-only queries reading their
index in order (`EXPLAIN QUERY PLAN`, and a count of rows examined with rare, absent and
common values on SQLite 3.46). `in:` with short and long text, nested matching folders,
the root as ancestor, and the 20,000-row bound. Tier order with an acronym and a
substring match for the same text; merged sources keeping best tiers; relevance values.
Opens: what counts and what doesn't, decay, the cutoff, the cap, a deleted file's row
going with it, `forget-opens` running and stopped, the epoch dropping a queued open,
`reset` clearing, and the setting off by default.

**2d-1 as built** (where it differs from the above, or settles what it left open):
- The `globs2` identity in `meta` is a hash of the file's contents (FNV-1a), not its size
  and mtime: tests inject a table with no file behind it, and a same-size edit is caught.
- `entry_kinds` is kept by triggers on `entries` (insert, delete, update of `kinds` or
  `mtime`), not by the writers: bulk deletes (sweeps, subtrees) keep it in step too. The
  writers fill `ext`, `kinds` and `initials`, and recompute `kinds` whenever the size
  can change (an empty file has none).
- Kind lookup uses a suffix map for the literal `*.ext` patterns (all but 44 of trixie's
  ~1,300), checked against the full scan in a test over the real table. First crawl of
  101,000 files in the trixie VM: 3.0 s before 2d-1, 4.0 s with the new columns and
  indexes but no kinds, 4.6 s with kinds. Index size 291 to 381 bytes per entry.
- Reading the query: `"` anywhere in a word starts or ends a quoted part and is dropped
  from a filter's value; a quote before the colon makes the word name text, and quotes
  in name text are searched literally (as today). A filter word leaves the name text
  with the spaces after it (`a ext:pdf b` is `a b`). A word whose values include an
  invalid one (`type:image;foo`), or has none (`ext:`, `ext:;`), is name text. Repeated
  values count once; `;` doesn't split `in:` values (folder names may hold it).
- With name text, the filters are conditions written with a unary `+` (`+e.ext IN …`),
  so SQLite never picks their index over the name lookup. Without name text, each
  stream's SQL holds only its index's key, and the other filters are checked in Rust, so
  `LIMIT` bounds the rows examined (checked: 20 rows from a common or rare `ext:` take
  the same ~240 VM steps on SQLite 3.46, an absent one 19, no sort).
- `in:` gives a set of folder ids (trigram `MATCH` for 3 characters or more, else an
  `instr` scan over folders only, not otherwise capped); a candidate passes when an
  ancestor's id is in the set, so nested matches need no deduplication. No folder
  found: no results at once.
- Relevance before acronyms (2d-2): Highest for a name equal to the text, High for
  tiers 0 and 1 (name and word starts), Low for substrings and typos; filters alone
  High. Filter-only latency on that tree: about 0.1 ms for 20 results of a rare or common
  value, 0.01 ms for an absent one, 21 ms when `in:` rejects all but 12 of 10,000 rows.

**2d-2 as built:**
- Tiers in the code are 0 to 4 (name start, word start, initials, substring, typo). A
  name found by several lookups keeps its best tier, and a name found by its initials
  or a substring that also starts with the text, or has a word that does, takes that
  tier (`a1` starts with its own initials).
- Paging: a later page holds older matches. Name starts are read on while fewer than
  the limit are shown, initials while fewer than the limit of tiers 0 to 2 are,
  substrings while the results aren't full. Best effort, as substrings have been since
  step 1: an older name found by initials or a substring, which a word start lifts to
  tier 1, isn't looked for once the results are full of lower tiers (finding it would
  mean reading every page).
- Text under 3 characters finds name starts and initials, not word starts or
  substrings (those need trigrams): `re` doesn't find `my-report.pdf`.
- Pages come in the order a tier is ranked (newest, then shorter name, then lower id),
  so names sharing an mtime across a page's edge can't hide the one that ranks first;
  each lookup stops paging on its own rule.

**2d-3 as built:**
- No schema change: the `opens` table and its trigger came with 2d-1.
- The policy key is `remember_opens` (off by default). Settings will show it in step 3;
  until then `ctl opens on|off`, or `SetRememberOpens(b)` on `org.vesper.Search1`.
- The bus thread keeps each counted open's `StartTransientUnit` serial and sends the
  writer `Opened` only when systemd's reply is a success. The folder opened when no file
  manager answers `ShowItems` uses the same call and isn't counted.
- The opens epoch is a counter the bus thread bumps on `ForgetOpens` and whenever the
  policy has remembering off; an open carries the value from its `Run`.
- `ForgetOpens` replies once the writer has deleted the rows, or, with no writer (search
  off, or a bad policy), after deleting them itself under the writer lock. Offline
  `ctl forget-opens` takes only the writer lock (no policy lock, so it creates nothing
  when there is no index). A writer starting with remembering off deletes any rows, so
  a setting turned off by hand in the file is honoured too.
- Decay is computed in Rust (SQLite's math functions aren't always built in); the table
  holds at most 2,001 rows during a write, so reading all of them per query is cheap.
  Opened candidates come from one query with `opens` as the outer loop: name start,
  substring (text of 3 characters or more, as for unopened names) or initials, each
  given the tier the lookups would give it.

**One case folding (after 2d-2, schema 7).** Stored names (`lname`, and so `ext` and
the trigram index), initials, queries and the runner's relevance all fold with
`store::fold_char`. It lowercases one character at a time with Rust (so `Σ` is always
`σ`), treats `İ` as `i`, then maps the 13 lowercase forms that SQLite 3.46's FTS5 folds
further (final sigma, `µ`, `ſ`, the Greek symbol forms; found by folding every letter
and digit both ways). Before, text under 3 characters (matched against `lname` and the
initials) and longer text (trigrams) could disagree: `in:ασ` missed a folder named
`αθηνας` that `in:νασ` found, `ΟΣ` missed the initials of `Ομάδα-Στοιχεία.pdf`, and
`ext:İ` was name text. An older index is rebuilt once.
- Relevance is unchanged in code: tiers 2 to 4 are Low.
- The gate, in the trixie VM on an index of 101,000 entries with realistic names
  (release build, 60 runs each): two-letter queries take 0.1 to 8 ms median, p95 under
  9 ms; the slowest is a name start shared by about 20,000 names (`im` for `IMG_…`).
  Acronym lookups take under 0.4 ms. Three letters and more are unchanged. The owner's
  laptop benchmark still confirms both before the switch (step 3).

### Step 3a design: the File Search page

v2, after Codex's critique (11 findings, all taken; facts on the QML D-Bus module checked
in a trixie VM).

**Where.** Vesper Settings (`/usr/share/vesper/settings/Main.qml`) is one Kirigami
window of tiles. The File Search tile stops opening `kcm_baloofile` and pushes our own
page, `FileSearch.qml` in the same folder, onto the window's page stack. The page has a
visible Back button (the window hides Kirigami's toolbar), reachable by keyboard, and
focus returns to the tile. Baloo's own page stays one button away.

**Which search the launcher uses.**
- Read with `vesper-file-search` (no argument), run in the foreground through Plasma's
  `executable` engine, whose result handler gets the exit code and output. States:
  loading, `baloo`, `vesper`, `both`, `none`, and unreadable (a failure or any other
  output). Vesper's controls only appear for a confirmed `vesper`.
- "Use Vesper's search" and "Use Baloo" run `vesper-file-search vesper` or `baloo`.
  Before the first, the page says what the trial does: it indexes the home folder by
  name, Baloo's index is kept, and going back keeps Vesper's index until search is
  turned off here. "both" and "none" offer both buttons.
- The helper's result is shown as plain messages chosen by the page, not its raw
  output (which can include `systemctl` text with paths). The helper gains distinct
  exit codes: the runner switch failed (nothing changed), or the switch worked but
  starting or stopping the service didn't, or the running launcher couldn't be told and
  keeps the old search until the next login (both shown as a warning with Retry).
- The helper takes a lock (`flock` on a file in `$XDG_RUNTIME_DIR`) around its two
  writes, so two switches at once (two windows, or the CLI) can't leave both runners on.
- While Baloo is in use: one line (Vesper's image indexes file names only, which users
  can change), and "Baloo settings…" (`kcmshell6 kcm_baloofile`). No `Search1` call.

**Talking to the daemon without starting it.**
- Calls go to service `org.vesper.Search`, path `/org/vesper/Search`, interface
  `org.vesper.Search1`, through `org.kde.plasma.workspace.dbus` (from
  `plasma-workspace`; it works in a standalone `qml6` app, checked in the VM).
- Reads never start the daemon. The page first asks the bus for the name's owner
  (`GetNameOwner`) and sends `Status` and `Policy` to that unique name, so a read that
  races the daemon stopping gets an error instead of starting a new one. No owner shows
  "not running" with a Start button (an explicit activation, one `Status` call to the
  well-known name). Only user actions use the well-known name.
- Arguments: the module encodes the whole argument list against the signature, so one
  argument is `arguments: [path], signature: "(s)"` (or `"(b)"`); no-argument calls
  pass neither. (Bare `"s"` sends no arguments; checked in the VM.)
- Replies: `a{sv}` arrives as an object, `as` as a list, but unsigned numbers inside a
  map arrive wrapped as `{value: N}`. One function turns each reply into plain values
  (numbers, booleans, strings, lists of strings) before anything uses it; anything else
  counts as a bad reply.
- Writes only come from user actions (a toggle's `toggled`, not its value being set
  from a reply), so loading a setting never writes it back.

**Polling and races.**
- No signals exist, so the page polls `Status`: every 2 s while indexing, deleting or
  starting, every 10 s otherwise, only while the page is current and the window active,
  and not at all in `off` or `error` (one read on return or activation). Polling stops
  before any switch runs and while the page isn't current.
- One read at a time. Each read and each action carries a generation number; a reply
  from an older generation (before a switch, Back, a new owner, or a newer read) is
  dropped. On return or window activation the page reads the helper first, then the
  owner, then `Policy` and `Status`.
- Controls are disabled while an action is in flight; Back and the search choice stay
  usable, also after a policy error.

**What it shows while Vesper's search is in use.**
- **Status:** starting, indexing, waiting (with why, from `on_ac` and `idle`: "on
  battery" or "while you're using the computer"), up to date, paused, off, deleting,
  busy, or error with `reason` (`reason` can come with `off` too, e.g. home on a
  network filesystem). Counts as "N items, including M folders" (`entries` counts
  both).
- **File search on/off** (`SetEnabled`). Turning it off says first that the index is
  deleted, and asks. If the call fails or times out, the page keeps saying the index
  may not be deleted and offers "Retry deleting the index" (a second `SetEnabled(false)`
  is a retry), even though the switch now reads off.
- **Folders** (`Policy().roots`) and **Skipped folders** (`excludes`), each with Remove
  and "Add…". Each row keeps two strings: the token exactly as `Policy` returned it
  (passed back to `RemoveRoot` / `RemoveExclude`; it can stand for non-UTF-8 bytes) and
  a display label (`~` only for the home folder itself or a path under it, at a `/`).
- **Hidden files** (`SetHidden`).
- **Rank by files you open** (`SetRememberOpens`), and "Forget opened files"
  (`ForgetOpens`, asks first; it replies once the rows are gone). Turning ranking off
  says the list is cleared, without claiming it already is.
- **Pause / Resume** and **Rescan now** (`Reindex`): these queue a command, so the page
  says "requested" and lets the status show the result.
- **Changes may be picked up late** when `unwatched` is above 0: a note that some
  folders couldn't be watched (often the system's watch limit), and the list from
  `UnwatchedFolders()` only when the user expands it.
- **Reset to defaults** (`ResetPolicy`, asks first). With a policy error, the reason and
  only this button.
- **Errors** shown by name: `NotRunning`, `PolicyError`, the path refusals
  (`NotAbsolute`, `SystemFolder`, `NotAFolder`), `NoReply` (timeout: the outcome is
  unknown, the page reads again), `ServiceUnknown` (not running), `Failed`, anything
  else ("couldn't change the setting"). The daemon's messages never include paths, and
  the page adds none.

**Folder dialog.** `FolderDialog` (`QtQuick.Dialogs`, `qml6-module-qtquick-dialogs`,
added to the package list). On accept the page reads `selectedFolder` and takes it only
if it is a `file:` URL with an empty host, no query or fragment, and an absolute path;
the path is percent-decoded once (literal `%`, `#`, spaces, backslashes and Unicode
survive; invalid UTF-8 is refused with a message). The path goes to D-Bus as an
argument, never through a shell.

**Kept as is.** The daemon, `ctl`, the policy file, the D-Bus interface and the
launcher's default (Baloo). No Rust changes.

**Image and hook.** The 0420 hook learns the special tile id `filesearch`, keeps an
explicit check for `kcm_baloofile.so` (the page's button still opens it), and checks
`FileSearch.qml`, `vesper-file-search`, `flock`, and the D-Bus and dialog QML modules.

**Tests.**
- `tests/shell/settings_test.sh`: the tile list and `open()` changes, the hook's new checks
  (with `kcm_baloofile` still required), the offscreen loads staging every sibling QML
  file, and the helper's exit codes and lock.
- A QML test in CI, in a trixie container: `qmltestrunner` (`qt6-declarative-dev-tools`,
  `qml6-module-qttest`) under `dbus-run-session`, offscreen, with a temporary home, the
  real `plasma-workspace` plugin, a fake `vesper-file-search` and a fake
  `org.vesper.Search` (Python, `python3-dbus`) that records the arguments it receives.
  Cases: every control's call and arguments; reads go to the unique name and never
  activate; the Baloo state and a switch make no `Search1` call afterwards; `false`,
  `0`, empty lists and void replies; each error name's message; a delayed reply
  arriving after Back or a switch is dropped; delete failure keeps Retry; the folder URL
  rules (`file://server/share`, `%20`, `#`, Unicode, a query).
- Boot test: drive the page by keyboard (open Vesper Settings, File Search, "Use
  Vesper's search"), then keep the existing proof (an indexed file found and opened),
  switch back the same way, and check the helper's state and the stopped unit through
  the serial marker. Screenshots are supporting evidence.

**As built** (differences from the above):
- The helper's lock covers the service step too, not only the two writes, so two
  switches can't leave the runner and the service disagreeing. It waits up to 30 s,
  and needs `$XDG_RUNTIME_DIR` (no fallback; without it nothing is switched). Exit codes:
  0 done; 1 the switch failed and the launcher keeps its search; 2 usage; 3 switched, but
  the service step failed (the same command again retries it); 4 another switch held
  the lock for 30 s; 5 the switch failed and putting the runners back couldn't be
  confirmed (run it again; the page shows a warning with Retry). A failed switch puts
  the new runner back first and reads it back; the old one goes back on only once the
  new one reads off, so both are never on. Exit 1 always leaves the search the
  launcher had.
- A read (no argument) takes the same lock, shared, so its two reads can't straddle a
  switch and report "both". It waits up to 5 s (exit 4 after that); without a runtime
  folder (a terminal outside a session) it reads without the lock.
- Actions have their own reply bookkeeping, apart from the read generation: a window
  activation during an action queues the re-read until the action replies, and the
  search choice stays usable meanwhile. Vesper's controls work only once a helper read
  on this visit confirmed `vesper`; any re-read disables them at once. A confirmation
  dialog acts only on the visit it opened in, and the folder dialog (a window of its
  own) has the helper read again before the folder is added.
- A turn-off counts as unconfirmed from the moment it is sent, and that outlives Back:
  on return the warning and "Retry deleting the index" stay until a `SetEnabled(false)`
  succeeds. Turning search back on successfully retires them.
- The page is current exactly when it is the page row's current page, and it handles
  Kirigami's own Back (Alt+Left), so every way in or out runs the same start and stop.
  The window gives the search field focus when it is first active (Kirigami 6.13's
  ScrollablePage otherwise hands it to the grid). Tab from Back goes to the choice
  button shown; after a switch, focus moves to it once the helper read says which.
- The unwatched-folders list is cleared on any policy change and when the count is 0.
  Folder names, and the daemon's reasons, are shown as plain text (the policy error's
  reason in a label of its own: InlineMessage has no plain-text option).
- The D-Bus module wraps more than numbers: any value inside a map can arrive as
  `{value: x}`, and so can a top-level string (`GetNameOwner`'s reply); lists arrive as
  list-like objects, not JS arrays. One `unwrap` handles all of them.
- The page is made once and kept (Back pops it without destroying it), so a late reply
  reaches a live page that drops it. The window shows one page at a time
  (`SingleColumn`), also when wide.
- The home folder for `~` labels comes from `QtCore`'s `StandardPaths`; the hook checks
  `QtCore` too.
- The fake daemon in the QML test needs `python3-gi` besides `python3-dbus` (its main
  loop).
- Boot test: Vesper Settings is opened from KRunner (Alt+F2) by one command that first
  removes the helper's lock file and arms guest-side observers, then by keyboard: "file
  search", Enter, and, once the guest reports the lock file back (the page read the
  helper), Tab, Space. Back has focus when the page opens, and Tab goes from it to the
  switch button. For the switch to Vesper's search, an observer armed while Baloo is in
  use waits for the switch to release its lock and reports only if the unit is then
  enabled and active, before any search could start it; the switch back checks it
  disabled and inactive.

## Targets and benchmark (owner's laptop, real home folder)

- **Benchmark:** `search-bench.sh` compares both runners over the same seeded set of
  files (created for the run, then removed), at the same D-Bus boundary. A sample only
  counts if the expected file is in the reply (an empty reply is not a fast search).
  It reports warm searches, a cold start (process not running), and the time to the
  first correct result, as median and p95, also while indexing and while typing fast.
  The Baloo indexer keeps running for the cold Baloo case, as it does in use.
- **Search:** median under 20 ms and p95 under 50 ms, measured inside the daemon from
  receiving `Match` to replying, with the CPU busy. Cold start (D-Bus activation) under
  200 ms.
- **First index** of 500,000 files: under 5 minutes, idle. Reported with its battery
  cost, and so is a later start (watches from the index).
- **Memory:** under 50 MB resident when idle.
- **Index size:** measured on the step 1 prototype (estimated 250 to 400 bytes per file),
  reported with the benchmark.
- **Idle CPU:** none when nothing changes; no polling while files are quiet.

## Tests

- **Rust (`cargo test`)**, in CI in the trixie container (as root: permission tests
  skip there). inotify, mount and D-Bus tests are Linux-only and skip on macOS.
  - **Store, ranking, crawler, CLI:** step 1's tests (PR #11).
  - **Watcher:**
    - create, delete and rename;
    - a folder with contents renamed; moved in from outside; moved out;
    - a rename while its folder is being walked;
    - a delete queued, then a file of the same name created;
    - a file created in a new folder before its watch exists;
    - overflow, injected (a real queue's size is configurable and identical events
      merge); a second overflow during the recovery walk; delivery checked separately
      with a small controlled queue;
    - a watch that can't be added (injected): the folder is reported and walked on
      reconciles;
    - the process killed after a committed batch.
  - **Policy:**
    - search off: no index created and nothing walked after a logout and login, a direct
      `Match`, or a status call;
    - a crash while deleting the index, then a start that finishes it;
    - a policy change written before it is acknowledged;
    - power and idle sources are injectable: a reconcile waits on battery and while
      active, pauses when input returns, and unknown counts as battery.
  - **Ids and Run:** a stale id after delete and recreate, and after a rebuild between
    `Match` and `Run`; a displayed result whose folder was then excluded, or replaced by
    a link; nothing opens in each case.
  - **D-Bus:** `Match` (the `a(sssida{sv})` type, categories, relevance), `Actions`,
    `Run`, `Teardown`, and `org.vesper.Search1`, on a private bus. Activation, the
    sandbox and the cgroup are tested with a real user manager in the booted image. An
    error reply contains no query.
  - **Logging:** a run with debug logging on contains no query text or paths.
- **`tests/shell/*.sh`** (POSIX `sh`, as now):
  - the unit, its sandbox options, the D-Bus plugin and service files;
  - the launcher's file-runner setting;
  - the settings page's D-Bus calls.
- **Boot test:** create a file with a unique name in Konsole, search for it in the
  launcher with the trial setting on, check the reply came from vesper-search with that
  file, and open it (the screenshot is supporting evidence, not the check).
- **VM checklist:**
  - an exclusion added after indexing;
  - the settings page, a rebuild, and turning search off (nothing restarts it);
  - a Vault unlocked after start; home on a network share;
  - the opened app's focus, environment and priority;
  - Dolphin with Baloo off (the report for decision 3).

## Out of scope

- File contents (decision 2): kept for later, on the roadmap under Milestone 4.
- Semantic search and tags (M4).
- Removable drives and network folders.
- Replacing Baloo for Dolphin or other KDE apps.

## Existing users

No installed systems need migrating: Vesper has no update path until Milestone 5's apt
repo. A live session starts with an empty index and builds it in the background.

## Owner decisions (2026-12-10)

All five recommendations accepted:

1. **Index engine: SQLite FTS5**, Debian's `libsqlite3`, with our own typo fallback.
2. **Names and paths only in M3.** Searching inside documents (their text, off by
   default) is kept as a later feature: it is on the roadmap under Milestone 4, next to
   semantic search, and the store is designed so a contents table can be added beside
   the names.
3. **Baloo indexing off after the switch**, once the VM check of Dolphin's search, `tags:/`
   and `timeline:/` has been reported to the owner.
4. **Crates from crates.io**, pinned with checksums, checked with `cargo deny`.
5. **The first index may run on battery**, at idle priority; rescans wait for AC and idle.
   (v3 keeps this narrow, after Codex's review: only the first index walks on battery.
   Later starts take their watches from the index instead of walking.)

## Known issues

- **CVE-2026-119375** (SQLite before 3.54: stale memory from a crafted database + `-wal`
  pair). `cargo deny` flags it through `libsqlite3-sys` (RUSTSEC-2026-0459), but that
  advisory covers the bundled SQLite source, which we don't build. Debian's trixie
  3.46 is affected and marked no-dsa (minor). vesper-search opens only its own index,
  in a folder only the user can write to. Ignored in `deny.toml` with this reason;
  revisit when Debian updates sqlite3 or Vesper moves to Rust 1.89 or newer. The
  runtime issue is tracked against Debian's sqlite3 package, not only the Rust
  advisory.
