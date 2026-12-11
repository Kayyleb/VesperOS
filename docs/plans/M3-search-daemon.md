# Plan: Milestone 3, Vesper's own file index

Status: v2, owner decisions recorded; revised after a second-opinion review (Opus) against KRunner 6.13, Plasma
6.3.6, kscreenlocker 6.3.6, systemd 257, Linux 6.12 and SQLite's docs. Codex's review is
still to come. Builds on the launcher (PR #9, Milestone 2).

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

The M2 benchmark (`tools/search-bench.sh`) gives the baseline to beat on the owner's
laptop. The switch only happens if `vesper-search` is at least as fast.

## Approach

One Rust binary, `vesper-search`, run per user as a systemd user service.

### Store

SQLite (decision 1), in WAL mode, written by one writer thread only; queries read.

- `dirs(id, parent, name)` and `files(id, dir, name, kind, size, mtime, gen)`: a parent
  id plus a name, not full paths, so renaming a folder changes one row and no path goes
  stale.
- An FTS5 table over names (`content=` the files table, `trigram` tokenizer) for
  substring matching, plus an ordinary index on the lowercased name for prefix lookups.
- Trigram matching is exact substring matching: "invo" finds `Invoice-2026.pdf`,
  "invoce" does not. When a query finds nothing, a fallback ranks names by shared
  trigrams and keeps those within a small edit distance (done in Rust), so a typo still
  finds the file.
- Query text is always passed to FTS5 as a quoted phrase (with `"` doubled), so `-`, `*`,
  `AND` and quotes in a search are plain characters, not syntax.
- Queries need 3 characters, the same as Baloo's runner (`Min-Letter-Count=3`).
- Typos allowed: none up to 4 characters (one typo in so few letters matches far too
  much: "taxi" in "syntax"), one up to 7, two from 8. Queries are cut at 255
  characters.
- The index marks itself with SQLite's `application_id`; a file at the index path that
  isn't one is never opened, changed or deleted (step 1 review: `--db` pointed at a
  document used to replace it). FTS5's own `secure-delete` is on, so a deleted name's
  terms leave the index at once.

### Ranking, in tiers

1. The name starts with the query: an indexed prefix lookup, `LIMIT`ed.
2. A word in the name starts with it.
3. The name contains it (FTS5).
4. The typo fallback, only if 1 to 3 found nothing.

Within a tier, recently modified files come first, then shorter paths. A common 3-letter
query stops after the first tiers fill the 20 results, so it never ranks tens of
thousands of rows. Hidden files are not indexed by default.

### What is indexed

File and folder names (decision 2) under the indexed folders (default: home).

Default exclusions:
- hidden files and folders (which covers `~/.cache`, `~/.local` and `~/.config`);
- Trash;
- network filesystems (nfs, cifs, sshfs and other FUSE network mounts), removable media
  (`/media`, `/run/media`) and Plasma Vaults.

Filesystems are recognised by mount type, not by device number, so btrfs subvolumes in
home are still indexed. Exclusions match whole path components, so `~/Work` does not
exclude `~/Workshop`.

### Staying current

The daemon uses the `inotify` crate directly and keeps its own map from watch to folder
id, which makes renames exact.

- **New folder:** add its watch first, then read it, so nothing created in between is
  missed.
- **Applying events:** each event becomes an idempotent upsert, using `stat` at the time
  it is applied. Events are batched every few seconds into one transaction.
- **Folder moved in from outside** (`IN_MOVED_TO` with no matching `IN_MOVED_FROM`):
  crawl it and watch it.
- **Folder moved out** (`IN_MOVED_FROM` with no matching `IN_MOVED_TO`): drop its
  subtree and its watches.
- **`IN_Q_OVERFLOW`:** reconcile, comparing mtimes, on the next chance the policy allows.
- **Crash consistency:** every crawl has a generation number. Rows it doesn't see are
  swept at its end, so a killed crawl simply resumes on the next start. A corrupt
  database is deleted and rebuilt.
- **Watch limit:** Vesper ships `/etc/sysctl.d/60-vesper-inotify.conf` raising
  `fs.inotify.max_user_watches` to 524288. Linux 6.12's default is 1% of RAM divided by
  the cost of one watch, clamped between 8192 and 1048576, and the limit is shared with
  Dolphin and IDEs. Folders beyond the limit are rescanned on each reconcile. On battery
  they can be stale until the next one on AC.

### Idle and plugged-in

1. **Every start:** walk the indexed folders and add watches, at idle CPU priority, even
   on battery. inotify only reports changes in folders that already have a watch, so
   without this walk a session on battery would never get file results (decision 5). The
   first crawl of a new home is this same walk.
2. **Reconciles and rebuilds** (stat-heavy rescans): only on AC power (UPower's
   `OnBattery`) and when the session is idle.
3. **Idle:** the daemon is a Wayland client of KWin's `ext-idle-notify-v1`, the same
   protocol KIdleTime uses. On Wayland, Plasma answers
   `org.freedesktop.ScreenSaver.GetSessionIdleTime` with NotSupported. A locked screen
   also counts as idle (`ScreenSaver.ActiveChanged`). Idle inhibitors, such as a playing
   video, keep the session "active", so a reconcile waits.
4. **Priority:** the unit sets `CPUSchedulingPolicy=idle`, `Nice=19` and
   `IOSchedulingClass=idle`, all allowed in a user unit. The `none` I/O scheduler NVMe
   drives use ignores I/O priority, so batching and pacing in the daemon keep the I/O
   light there.

### Results in the launcher

The daemon is a KRunner D-Bus runner: it implements `org.kde.krunner1` and installs
`/usr/share/krunner/dbusplugins/vesper-search.desktop`, copying the keys of Baloo's
runner file:

- `X-KDE-PluginInfo-Name=vesper-search`;
- `X-Plasma-API=DBus`, plus the service and path;
- `X-Plasma-Request-Actions-Once=true`;
- `Min-Letter-Count=3`;
- `Unique-Results` and `Weak-Results`.

Each match:
- has `category` "Files", so the launcher's group heading stays the same;
- maps its tier and rank onto `relevance`;
- has an opaque id (the file's row id), so KRunner's launch counts no longer hold paths.

The launcher's `RunnerModel.runners` swaps `baloosearch` for `vesper-search` (Kicker
applies the list to the merged model). The list only selects among enabled plugins, so
the plugin's `EnabledByDefault` decides whether it is on.

### Opening a file

KRunner sends `Run` to the daemon. The daemon must not start the app itself, because the
app would inherit the daemon's sandbox, idle priority and cgroup: no network, a read-only
home, and killed when the daemon stops. Instead it asks systemd to start the app in its
own transient `app-*` unit over D-Bus (`StartTransientUnit`), as KIO does, with the
default app for the file's type. A test checks that the launched app is not in
`vesper-search.service`'s cgroup.

### Control and settings

- `org.vesper.Search1` on D-Bus: status, pause, resume, reindex, folders and exclusions.
  A CLI, `vesper-search ctl ...`, calls it.
- D-Bus error replies never include the query, because KRunner logs them.
- A "File Search" page in Vesper Settings calls `vesper-search ctl`. The page runs
  commands through a shell. Folder paths are user text, so they are passed hex-encoded
  and decoded by `ctl`, never put into the shell line. A test covers `'`, `$()` and
  newlines in paths.

### Start and stop

- `WantedBy=graphical-session.target`, enabled for all users with
  `systemctl --global enable` in a build hook. D-Bus activation goes through the unit
  (`SystemdService=vesper-search.service`).
- Turning file search off stops the unit and disables the runner in KRunner's config.
  Otherwise the next search would D-Bus-activate it again.

### Sandbox (user unit)

- `PrivateNetwork=yes` and `RestrictAddressFamilies=AF_UNIX`. The bus socket is a path,
  so D-Bus still works. `IPAddressDeny` is not used: it needs BPF, which the user manager
  can't load.
- `ProtectSystem=strict` and `ProtectHome=read-only` (through user namespaces, enabled on
  Debian).
- `StateDirectory=vesper/search` with `StateDirectoryMode=0700`: the index lives in
  `~/.local/state/vesper/search/` and is the only writable place.

## Packaging and build

This is Vesper's first compiled code. Until now the image only copies QML, scripts and
config files.

- **Source:** `src/vesper-search/`, a Cargo crate with `Cargo.lock` committed and
  `rust-version = "1.85"` (trixie's `rustc`).
- **Build:** a `.deb` built in the same `debian:trixie` container as the ISO, installed
  from `config/packages.chroot/`. `make deb` builds it, and `make iso` depends on it.
- **Libraries:** SQLite is Debian's `libsqlite3` (3.46, FTS5 enabled; to confirm), not
  bundled, so it gets Debian's security updates. Crates come from crates.io, pinned with
  checksums in `Cargo.lock` (decision 4).
- **CI:** `~/.cargo` and `target/` are cached, since the ISO workflow runs on every push.
  `cargo test`, `cargo clippy` and `cargo deny` (licenses and advisories, installed in
  CI) run in a separate job.

Once this pipeline exists, other compiled helpers cost much less. One example is fixed
chip groups for the launcher, which the owner asked about in M2.

## Privacy

- The index holds names and paths, the same kind of data as Baloo's index now. It is
  mode 0600, in a 0700 folder.
- Queries are never stored or logged. The daemon logs counts and timings only. A test
  turns on debug logging and checks that no query or path appears.
- Deleting data really deletes it:
  - `PRAGMA secure_delete` is on, with a checkpoint after purges.
  - Removing the index removes the database and its `-wal` and `-shm` files.
  - Turning file search off deletes the index, and the settings page says so.
- An excluded folder's whole subtree is purged as soon as it is excluded. Query-time
  checks (a match against current exclusions, and a `stat`) are a second line of defense
  for anything missed. Deletes they find are queued to the writer, not done on the query
  path.
- No network (see Sandbox), no telemetry. Opaque match ids keep paths out of KRunner's
  launch counts.

## Baloo after the switch

Once `vesper-search` is the launcher's file search, Vesper's `/etc/xdg/baloofilerc` turns
Baloo indexing back off (Debian's default), so files aren't indexed twice (decision 3).
What that changes for Dolphin is checked in the VM before the owner decides: its search
bar, and probably the `tags:/` and `timeline:/` views, which read Baloo's index. The File
Search tile in Vesper Settings opens Vesper's page instead of KDE's.

## Steps (one PR each)

1. **Daemon core:**
   - the crate, the store, the crawler, ranking and the typo fallback, and a CLI query;
   - the Rust tests;
   - CI builds the `.deb` and runs the checks.

   Not in the ISO yet.
2. **Live index, policy and runner:**
   - inotify, the AC and idle policy, a minimal `org.vesper.Search1` and `ctl`;
   - `org.kde.krunner1`, the unit and its sandbox, D-Bus activation, the sysctl file.

   In the ISO with the runner plugin **disabled by default**, so there are no duplicate
   file results next to Baloo in the launcher, KRunner or Kickoff. `ctl enable` turns it
   on in a session for testing, and `search-bench.sh` gains `--runner baloo|vesper`.
   **Gate:** the benchmark on the owner's laptop.
3. **Switch and settings:**
   - the settings page;
   - the launcher uses `vesper-search` and the plugin is enabled by default;
   - Baloo indexing goes off (if the owner agrees);
   - README.

## Targets (owner's laptop, real home folder)

- **Search:** median under 20 ms, measured inside the daemon from receiving `Match` to
  replying. The `gdbus` timing from `search-bench.sh` is also reported, though starting
  `gdbus` adds its own few ms. Cold start (D-Bus activation) under 200 ms.
- **First crawl** of 500,000 files: under 5 minutes, idle.
- **Memory:** under 50 MB resident when idle.
- **Index size:** set after the step 1 prototype (estimated 250 to 400 bytes per file).
- **Idle CPU:** none when nothing changes; no polling while files are quiet.

## Tests

- **Rust (`cargo test`)**, in CI in the trixie container. The inotify, mount-type and
  D-Bus tests are Linux-only and are skipped with a message on macOS. Cases:
  - **Store:**
    - insert, update, delete and rename;
    - the ranking tiers and the typo fallback;
    - queries containing FTS5 syntax characters;
    - case folding of non-ASCII names;
    - names with newlines and other non-UTF-8 bytes.
  - **Crawler, on generated temp trees:**
    - exclusions by component, and hidden files;
    - symlink loops;
    - network-type mounts skipped while another filesystem in home is not;
    - unreadable folders;
    - a crawl killed midway, then resumed;
    - a corrupt database, rebuilt.
  - **Watcher:**
    - create, delete and rename;
    - a folder with contents renamed;
    - a folder moved in from outside and one moved out;
    - a file created in a new folder before its watch exists;
    - a burst above 16,384 events, which overflows the queue and triggers a reconcile;
    - the watch-limit fallback.
  - **Exclusions:** a file indexed then excluded, and one deleted, are never returned,
    and an excluded subtree is purged at once.
  - **Policy:** power and idle sources are injectable. A reconcile waits on battery and
    while the session is active; watches are added on battery.
  - **D-Bus:** `Match`, `Run` and `Actions`, and `org.vesper.Search1`, on a private bus
    (`dbus-daemon --session` in the test). The app opened by `Run` is outside the
    daemon's cgroup. An error reply contains no query.
  - **Logging:** a run with debug logging on contains no query text or paths.
- **`tests/*.sh`** (POSIX `sh`, as now):
  - the unit, sandbox options and sysctl file;
  - the D-Bus plugin and service files;
  - the launcher's `runners` list;
  - the settings page's commands, with the quoting cases.
- **Boot test:** after the desktop is up:
  - type a file with a unique name into existence in Konsole;
  - search for it in the launcher;
  - check the result appears, using a frame difference against a search for a name that
    doesn't exist.
- **VM checklist:**
  - an exclusion added after indexing;
  - the settings page, and a rebuild;
  - turning search off: no restart on the next search;
  - Dolphin with Baloo off.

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

## Known issues

- **CVE-2026-119375** (SQLite before 3.54: stale memory from a crafted database + `-wal`
  pair). `cargo deny` flags it through `libsqlite3-sys` (RUSTSEC-2026-0459), but that
  advisory covers the bundled SQLite source, which we don't build. Debian's trixie
  3.46 is affected and marked no-dsa (minor). vesper-search opens only its own index,
  in a folder only the user can write to. Ignored in `deny.toml` with this reason;
  revisit when Debian updates sqlite3 or Vesper moves to Rust 1.89 or newer.
