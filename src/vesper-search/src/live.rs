//! live.rs
//!
//! The live index (step 2a): keeps the index current from file events, walks and
//! recovery walks. See "Step 2a design" in `docs/plans/M3-search-daemon.md`.
//!
//! The rule: an event is a hint to look again, never a fact to apply. A hint names a
//! folder (by row id) and a name in it; when it is applied the name is checked on disk,
//! so a late or out-of-order event can't leave a wrong row. Renames whose two halves are
//! both seen keep the row's id (and its subtree and watches); everything else is a hint.
//!
//! The engine doesn't know where events come from (inotify on Linux, or a test). It runs
//! on one thread, which owns the write connection.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

use std::cell::RefCell;
use std::collections::{BTreeSet, HashMap, VecDeque};
use std::ffi::OsStr;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::os::fd::AsFd;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use crate::content::{Due, Identity};
use crate::never_read::{Choice, NeverRead, is_marker};
use crate::policy::Policy;
use crate::rules::{Rules, parse_mountinfo};
use crate::store::{Cleaning, Error, Result, Rewrite, Store};
use crate::walk::{Walk, Watched, Watcher, open_dir, stat_at};

/// What the event source reports, folders named by row id.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    /// Something about `name` in folder `dir` changed (created, deleted, written,
    /// attributes).
    Changed {
        dir: i64,
        name: Vec<u8>,
    },
    MovedFrom {
        dir: i64,
        name: Vec<u8>,
        cookie: u32,
    },
    MovedTo {
        dir: i64,
        name: Vec<u8>,
        cookie: u32,
    },
    /// The watched folder itself was deleted or unmounted; its watch is gone.
    Gone(i64),
    /// Events were lost.
    Overflow,
}

/// A source of events that also adds and drops the watches.
pub trait Notify: Watcher {
    /// The events available now, without waiting.
    fn read(&mut self) -> Vec<Event>;
}

/// Whether recovery walks and reconciles may run now: on AC power and with the session
/// idle (2c reads UPower and the Wayland idle protocol). Unknown counts as no.
pub trait Gate {
    fn may_recover(&self) -> bool;
}

/// No power or idle source: recovery waits.
pub struct Never;

impl Gate for Never {
    fn may_recover(&self) -> bool {
        false
    }
}

/// Where in a batch each name comes up, so that a rename needn't read the whole batch.
#[derive(Default)]
struct Named<'a> {
    /// The second halves of renames, by cookie.
    to_by_cookie: HashMap<u32, VecDeque<usize>>,
    by_name: HashMap<(i64, &'a [u8]), Vec<usize>>,
    /// The events about no name.
    nameless: Vec<usize>,
}

impl Named<'_> {
    /// The events about `name` after event `j`, in order.
    fn after<'b>(&'b self, name: (i64, &'b [u8]), j: usize) -> &'b [usize] {
        let at = self.by_name.get(&name).map_or(&[][..], Vec::as_slice);
        &at[at.partition_point(|&k| k <= j)..]
    }
}

struct Job {
    /// Tells jobs apart (one can move between the queues while it is being finished).
    serial: u64,
    walk: Walk,
    /// The overflow count when the walk started: its dirty mark is cleared only if no
    /// events were lost since.
    epoch: u64,
    /// A routine check (changes made while the daemon wasn't running), not a recovery:
    /// the index isn't known to be behind, so waiting for it isn't "waiting".
    routine: bool,
    /// A retry of a root that couldn't be opened or a walk that couldn't read
    /// everything: not before this time.
    not_before: Option<Instant>,
    /// Retries so far, for the wait before the next.
    tries: u32,
}

impl Job {
    fn new(serial: u64, scope: i64, epoch: u64, routine: bool) -> Job {
        Job {
            serial,
            // Its generation is taken when it starts.
            walk: Walk::new(scope, 0),
            epoch,
            routine,
            not_before: None,
            tries: 0,
        }
    }

    /// Makes it the retry after one that had been tried `tries` times before.
    fn wait(&mut self, tries: u32) {
        self.tries = tries + 1;
        let wait = RETRY_FIRST.saturating_mul(1 << tries.min(6)).min(RETRY_MAX);
        self.not_before = Some(Instant::now() + wait);
    }

    fn due(&self, now: Instant) -> bool {
        self.not_before.is_none_or(|t| now >= t)
    }
}

/// The first wait before retrying a walk that failed, doubled each time up to the last.
const RETRY_FIRST: Duration = Duration::from_secs(60);
const RETRY_MAX: Duration = Duration::from_secs(3600);

/// Counts, for the status (2b) and the logs. No paths or names.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Status {
    pub entries_written: u64,
    pub deleted: u64,
    pub errors: u64,
    pub overflows: u64,
    pub walks_done: u64,
}

/// What a clean-up knows of the names being added.
struct NamesSeen {
    /// The search index's version when last looked at (`Store::names_version`).
    version: Vec<u8>,
    /// Since when it is that.
    since: Instant,
    /// Since when a clean-up could run but for this.
    wanted: Option<Instant>,
}

pub struct Engine<N: Notify> {
    pub store: Store,
    rules: Rules,
    pub notify: N,
    pending: Vec<Event>,
    /// Walks that run at once (the first index, a folder created or moved in).
    urgent: Vec<Job>,
    /// Walks that wait for the gate (recovery, reconciles).
    recovery: Vec<Job>,
    overflows: u64,
    /// Folders without a watch: walked on each reconcile.
    pub unwatched: BTreeSet<i64>,
    /// Those of them tried since `retry_unwatched` last looked.
    newly_unwatched: BTreeSet<i64>,
    /// Rows were deleted and the WAL hasn't been emptied since: deleted names may still
    /// be in it. `flush_deleted` retries until it succeeds.
    pub needs_checkpoint: bool,
    texts_error: Option<Error>,
    /// Makes the rules for what is never read, once documents are read.
    never: Option<Box<dyn Fn() -> std::io::Result<NeverRead>>>,
    /// The private places they had the last time.
    private_places: Vec<PathBuf>,
    /// Events were lost: all texts are to be looked at.
    look_at_all: bool,
    started: Instant,
    /// Paused by the user: no walk runs (events still apply), and no clean-up.
    pub paused: bool,
    /// A clean-up of the index failed: none is tried again in this session.
    clean_failed: bool,
    /// The same for the index of texts.
    texts_clean_failed: bool,
    /// How long no name must have been added before a clean-up goes on ([`QUIET`]; shorter in
    /// tests).
    pub quiet: Duration,
    /// [`QUIET_MOST`], shorter in tests.
    pub quiet_most: Duration,
    names_seen: RefCell<NamesSeen>,
    serials: u64,
    pub status: Status,
    mounts: BTreeSet<(PathBuf, String)>,
    /// The index and its side files, never indexed.
    private: Vec<PathBuf>,
    /// See [`Engine::changes`].
    changes: u64,
}

/// Index pages a clean-up merges per step (`Store::clean_names`). At 500,000 names a step
/// takes 7 to 10 ms at the median and has taken up to 172.
pub const CLEAN_PAGES: u32 = 64;

/// How long no name must have been added before a clean-up begins or goes on, so it doesn't
/// compete with whatever is making files.
pub const QUIET: Duration = Duration::from_secs(60);

/// But it waits no longer than this once it could run: where files come and go all the time,
/// names would stay for good. (Names added don't disturb it: `Store::clean_fts`.)
pub const QUIET_MOST: Duration = Duration::from_secs(600);

/// The key in the names index's `meta` that says that the policy covers less than before and the
/// index of texts hasn't been told (`Store::clean_texts_soon`).
const NARROWED: &str = "narrowed";
/// And the key for what the user chose to have read ([`Policy::choice`]), as a number that differs
/// if that does. Its name is from when there were only folders to choose.
const CONTENT_EXCLUDES: &str = "content_excludes";

/// How long texts are looked into at a time ([`Engine::settle`]).
const SETTLE: Duration = Duration::from_millis(50);

/// How long to wait if it can't be said what is never read, or the text index can't be closed.
const TRY_LATER: Duration = Duration::from_secs(60);

/// Entries a walk reads before queued events are applied again.
pub const STEP: usize = 2000;

impl<N: Notify> Engine<N> {
    /// Opens the live index on `store` with `policy` (search must be on): the policy is
    /// stored and what it no longer covers is purged; then either the first index starts,
    /// or the watches are added from the folders already indexed, without a walk.
    /// `mountinfo` is the text of `/proc/self/mountinfo` (empty elsewhere); `private`
    /// the index file (and the file it links to), never indexed.
    pub fn start(
        store: Store,
        policy: &Policy,
        notify: N,
        mountinfo: &[u8],
        private: &[PathBuf],
    ) -> Result<Engine<N>> {
        let rules = rules_for(policy, mountinfo, private);
        let mut engine = Engine {
            store,
            rules,
            notify,
            pending: Vec::new(),
            urgent: Vec::new(),
            recovery: Vec::new(),
            overflows: 0,
            unwatched: BTreeSet::new(),
            newly_unwatched: BTreeSet::new(),
            needs_checkpoint: false,
            texts_error: None,
            never: None,
            private_places: Vec::new(),
            look_at_all: false,
            started: Instant::now(),
            paused: false,
            clean_failed: false,
            texts_clean_failed: false,
            quiet: QUIET,
            quiet_most: QUIET_MOST,
            names_seen: RefCell::new(NamesSeen {
                version: Vec::new(),
                since: Instant::now(),
                wanted: None,
            }),
            serials: 0,
            status: Status::default(),
            mounts: mount_set(mountinfo),
            private: private.to_vec(),
            changes: 0,
        };
        engine.store.begin()?;
        let added = engine.apply_policy(policy)?;
        let first = !engine.store.indexed()?;
        if first {
            // Whatever is there (an index made by `index`, or one cut short) is walked.
            for (id, _) in engine.store.root_rows()? {
                engine.store.mark_dirty(id)?;
            }
        }
        let replaced = engine.replaced_roots()?;
        // Folders already indexed are watched at once, whether or not a walk follows.
        engine.watch_indexed()?;
        for id in engine.store.dirty()? {
            // The first index, roots the user just added and roots replaced are walked
            // at once.
            engine.schedule(id, first || added.contains(&id) || replaced.contains(&id))?;
        }
        engine.commit()?;
        Ok(engine)
    }

    /// Whether `policy` leaves out something that the stored one has: a folder that isn't searched
    /// any more or is skipped now, or hidden files.
    fn narrows(&self, policy: &Policy) -> Result<bool> {
        let excludes = self.store.excludes()?;
        Ok(self.store.indexed()?
            && (self.store.include_hidden()? && !policy.hidden
                || policy.excludes.iter().any(|p| !excludes.contains(p))
                || self
                    .store
                    .root_rows()?
                    .iter()
                    .any(|(_, root)| !policy.roots.contains(root))))
    }

    /// Stores the policy and makes the index match it: dropped roots, new exclusions and
    /// (if hidden files are now off) hidden entries are purged at once; new roots are
    /// marked dirty and returned. Run inside a transaction.
    fn apply_policy(&mut self, policy: &Policy) -> Result<Vec<i64>> {
        let number = |choice: &Choice| {
            let mut hash = DefaultHasher::new();
            choice.excludes.hash(&mut hash);
            // Without a choice of types it is the number that older versions have stored.
            if let Some(types) = &choice.types {
                // How many too: none at all is a choice as well.
                types.len().hash(&mut hash);
                types.iter().for_each(|g| g.name().hash(&mut hash));
            }
            hash.finish() as i64
        };
        let chosen = number(&policy.choice());
        // An index from before there was one had none.
        let before = self.store.meta(CONTENT_EXCLUDES)?;
        let before = before.unwrap_or_else(|| number(&Choice::default()));
        let others = before != chosen;
        if others {
            self.store.set_meta(CONTENT_EXCLUDES, chosen)?;
        }
        // Also if they are only fewer: then nothing is deleted for it, and the clean-up has only
        // what was deleted before, if anything.
        if policy.content && (others || self.narrows(policy)?) {
            // With the policy: it isn't narrower than the stored one after a restart.
            self.store.set_meta(NARROWED, 1)?;
        }
        self.store
            .set_policy(&policy.roots, &policy.excludes, policy.hidden)?;
        let generation = self.store.generation()?;
        for (id, path) in self.store.root_rows()? {
            if !policy.roots.contains(&path) || self.rules.excludes(&path) {
                self.purge(id)?;
            }
        }
        let root_rows = self.store.root_rows()?;
        // A root inside another is indexed once, as its own. If the outer one has it (it was
        // indexed before it was made a root), those rows and their watches go: they would
        // keep the folder from being watched, and its names from an exclusion's purge.
        let roots: Vec<PathBuf> = self.rules.roots().to_vec();
        let mut shadowed = BTreeSet::new();
        for root in roots {
            for (id, outer) in &root_rows {
                if root != *outer && root.starts_with(outer) {
                    if let Some(row) = self.store.find_below(*id, outer, &root)? {
                        self.purge(row)?;
                        shadowed.insert(root.clone());
                    }
                }
            }
        }
        let known: Vec<PathBuf> = root_rows.into_iter().map(|(_, p)| p).collect();
        let mut added = Vec::new();
        for root in self.rules.roots() {
            // One in the index already, whose files were under the outer root, has no rows of
            // its own yet: walked at once too, or its files are gone from searches meanwhile.
            if self.rules.excludes(root) || known.contains(root) && !shadowed.contains(root) {
                continue;
            }
            let id = self.store.upsert_root(root, generation)?;
            self.store.mark_dirty(id)?;
            added.push(id);
        }
        for path in policy
            .excludes
            .iter()
            .chain(self.rules.skipped_mounts())
            .cloned()
            .collect::<Vec<_>>()
        {
            if let Some(id) = self.store.find(&path)? {
                if self.store.row(id)?.is_some_and(|r| r.parent != 0) {
                    self.purge(id)?;
                }
            }
        }
        if !policy.hidden {
            for d in self.store.purge_hidden()? {
                self.notify.unwatch(d);
            }
        }
        Ok(added)
    }

    /// Roots that are not the folder indexed (another folder put at the path while the
    /// daemon was stopped, or one not recorded yet): the rows below them go now, the
    /// folder there is recorded and they are marked to be walked at once, whatever the
    /// gate. Left for a gated walk, the old names would stay searchable and the new
    /// folder unwatched. Recorded before it is watched, a root that gets rows from
    /// events before its first walk is still told apart from a folder put in its place
    /// later. Run inside a transaction.
    fn replaced_roots(&mut self) -> Result<Vec<i64>> {
        let mut out = Vec::new();
        for (id, path) in self.store.root_rows()? {
            let Some(row) = self.store.row(id)? else {
                continue;
            };
            // Not there: dirty from `watch_indexed`, as before.
            let Ok(st) = open_dir(&path).and_then(|fd| stat_at(fd.as_fd(), b"")) else {
                continue;
            };
            // The inode alone: the device number can change at boot.
            if row.ino == st.ino {
                continue;
            }
            for d in self.store.delete_children(id)? {
                self.notify.unwatch(d);
                self.unwatched.remove(&d);
            }
            self.store.set_ino(id, st.dev, st.ino)?;
            self.store.mark_dirty(id)?;
            out.push(id);
        }
        Ok(out)
    }

    /// Adds a watch for every indexed folder, checking that each is still the folder
    /// the index knows (same inode, reached without links). One that isn't marks its
    /// parent dirty.
    fn watch_indexed(&mut self) -> Result<()> {
        let mut cache = HashMap::new();
        for (id, _, ino) in self.store.folders()? {
            let Some(path) = self.store.path_of(id, &mut cache)? else {
                continue;
            };
            let opened = open_dir(&path).and_then(|fd| Ok((stat_at(fd.as_fd(), b"")?, fd)));
            let watched = match opened {
                // The inode alone: the device number can change at boot.
                Ok((st, fd)) if ino == 0 || st.ino == ino => self.notify.watch(fd.as_fd(), id),
                _ => Watched::Alias, // not the folder indexed: recover from its parent
            };
            match watched {
                Watched::Yes => {}
                Watched::No => {
                    self.unwatched.insert(id);
                    self.newly_unwatched.insert(id);
                }
                Watched::Alias => {
                    let parent = self.store.row(id)?.map_or(0, |r| r.parent);
                    self.store.mark_dirty(if parent == 0 { id } else { parent })?;
                }
            }
        }
        Ok(())
    }

    /// Queues a walk of folder `id`: at once if `urgent`, else when the gate allows.
    fn schedule(&mut self, id: i64, urgent: bool) -> Result<()> {
        // Already queued: a walk that has started reads the folder again (what it read
        // may be out of date now), and a waiting one is made urgent if it must run now.
        if let Some(job) = self.urgent.iter_mut().find(|j| j.walk.scope == id) {
            if job.walk.generation != 0 {
                job.walk.push(id);
            }
            return Ok(());
        }
        if let Some(at) = self.recovery.iter().position(|j| j.walk.scope == id) {
            if self.recovery[at].walk.generation != 0 {
                self.recovery[at].walk.push(id);
            }
            // Asked for again: a retry waiting for its time runs when the gate allows.
            self.recovery[at].not_before = None;
            if self.recovery[at].routine {
                // A routine check that is now a recovery: kept as one across restarts.
                self.recovery[at].routine = false;
                self.store.mark_dirty(id)?;
            }
            if urgent {
                let job = self.recovery.remove(at);
                self.urgent.push(job);
            }
            return Ok(());
        }
        self.store.mark_dirty(id)?;
        self.serials += 1;
        let job = Job::new(self.serials, id, self.overflows, false);
        if urgent {
            self.urgent.push(job);
        } else {
            self.recovery.push(job);
        }
        Ok(())
    }

    /// Commits; rows deleted in the transaction (by whatever path) owe a checkpoint, so
    /// their names leave the WAL.
    fn commit(&mut self) -> Result<()> {
        self.store.commit()?;
        self.changes += 1;
        // The texts follow in a transaction of their own, and nothing before it reads their index.
        let mut settled = self.store.settle_noted();
        if std::mem::take(&mut self.look_at_all) {
            settled = settled.and_then(|()| self.store.note_all_texts());
        }
        if let Err(e) = settled {
            self.texts_broke(e)?;
        }
        if self.store.take_deleted() {
            self.needs_checkpoint = true;
        }
        Ok(())
    }

    fn purge(&mut self, id: i64) -> Result<()> {
        let gone = self.store.delete_subtree(id)?;
        self.status.deleted += 1;
        self.needs_checkpoint = true;
        for d in gone {
            self.notify.unwatch(d);
            self.unwatched.remove(&d);
        }
        Ok(())
    }

    /// After deletes: empties the WAL so deleted names leave the disk. A reader can
    /// block it; then it stays pending and the caller tries again later.
    pub fn flush_deleted(&mut self) -> Result<()> {
        if !self.needs_checkpoint {
            return Ok(());
        }
        match self.store.checkpoint() {
            Ok(done) => self.needs_checkpoint = !done,
            // An error of the names shows again here. If there is none, it is the text index's,
            // and names go on without it.
            Err(e) if self.store.has_content() => {
                self.store.checkpoint_names()?;
                self.texts_broke(e)?;
            }
            Err(e) => return Err(e),
        }
        Ok(())
    }

    /// After an error of the content index: names go on without it.
    fn texts_broke(&mut self, e: Error) -> Result<()> {
        // There is none open if SQLite ended it, as it does after some errors.
        let _ = self.store.rollback();
        self.store.detach_content()?;
        self.texts_error = Some(e);
        Ok(())
    }

    /// Asks again, by `never`, what may be read whenever texts are looked at ([`Engine::settle`]).
    pub fn follow_texts(&mut self, never: impl Fn() -> std::io::Result<NeverRead> + 'static) {
        self.never = Some(Box::new(never));
    }

    /// What may be read has changed: the file of every text is looked at again, and the texts that
    /// may not be kept are deleted. All of them, as a place can be above a root, or above another
    /// one inside it. Call it after [`Engine::set_policy`].
    pub fn never_changed(&mut self) -> Result<()> {
        if !self.store.has_content() {
            // They are when it is opened.
            return Ok(());
        }
        self.store.note_all_texts().or_else(|e| self.texts_broke(e))
    }

    /// Looks at the files of texts that changes were noted of ([`Store::settle`]), for a moment:
    /// call it after the names' own work, on battery and paused too, as it takes away what isn't
    /// to be kept. When to call it again, if there is more.
    pub fn settle(&mut self) -> Option<Duration> {
        self.settle_for(SETTLE)
    }

    /// [`Engine::settle`] for as long as `time`.
    pub fn settle_for(&mut self, time: Duration) -> Option<Duration> {
        if !self.store.has_content() {
            return None;
        }
        let settled = self.settle_until(Instant::now() + time);
        if self.store.take_deleted() {
            self.needs_checkpoint = true;
        }
        settled.unwrap_or_else(|e| match self.texts_broke(e) {
            // At once, for whoever asks for the error.
            Ok(()) => Some(Duration::ZERO),
            // It is still there, and would fail again and again.
            Err(e) => {
                eprintln!("vesper-search: closing the text index: {}", e.private());
                Some(TRY_LATER)
            }
        })
    }

    fn settle_until(&mut self, end: Instant) -> Result<Option<Duration>> {
        let at = self.started.elapsed();
        let wait = self.store.settle_in(at)?;
        if wait != Some(Duration::ZERO) {
            return Ok(wait);
        }
        let Some(never) = &self.never else {
            return Ok(None);
        };
        let Ok(never) = never() else {
            // The home folder can't be seen: nothing is known of any file. Not for lack of one.
            return Ok(Some(TRY_LATER));
        };
        let private: Vec<PathBuf> = never
            .private_below(Path::new("/"))
            .map(Path::to_path_buf)
            .collect();
        self.new_private_places(&private)?;
        self.private_places = private;
        let time = end.saturating_duration_since(Instant::now());
        self.store.settle(&self.rules, &never, &Identity::of, at, time)?;
        self.store.settle_in(self.started.elapsed())
    }

    /// Notes the places that have become private since the last time, by a link or a variable.
    fn new_private_places(&self, private: &[PathBuf]) -> Result<()> {
        for place in private.iter().filter(|p| !self.private_places.contains(p)) {
            if let Some(id) = self.store.find(place)? {
                self.store.note_folder(id)?;
            }
        }
        Ok(())
    }

    /// The error for which the content index was detached, once.
    pub fn take_texts_error(&mut self) -> Option<Error> {
        self.texts_error.take()
    }

    /// Counts what was written to the names index: while it stays, the names have.
    pub fn changes(&self) -> u64 {
        self.changes
    }

    /// The rules as they are now.
    pub fn rules(&self) -> &Rules {
        &self.rules
    }

    pub fn queue(&mut self, events: Vec<Event>) {
        self.pending.extend(events);
    }

    pub fn pending(&self) -> usize {
        self.pending.len()
    }

    /// Whether the last queued event is a rename's first half: the caller reads once
    /// more (briefly) before applying, so its second half is likely in the same batch.
    pub fn awaits_pair(&self) -> bool {
        matches!(self.pending.last(), Some(Event::MovedFrom { .. }))
    }

    /// Applies the queued events in one transaction.
    pub fn apply(&mut self) -> Result<()> {
        if self.pending.is_empty() {
            return Ok(());
        }
        let events = std::mem::take(&mut self.pending);
        self.store.begin()?;
        let result = self.apply_events(events);
        match result {
            Ok(()) => self.commit()?,
            Err(e) => {
                let _ = self.store.rollback();
                return Err(e);
            }
        }
        self.flush_deleted()
    }

    fn apply_events(&mut self, events: Vec<Event>) -> Result<()> {
        let mut used = vec![false; events.len()];
        let mut named = Named::default();
        for (j, e) in events.iter().enumerate() {
            // What marks a folder as private is mostly hidden, so it has no row that changes.
            if let Event::Changed { dir, name }
            | Event::MovedFrom { dir, name, .. }
            | Event::MovedTo { dir, name, .. } = e
            {
                if is_marker(name) {
                    self.store.note_folder(*dir)?;
                }
            }
            match e {
                Event::MovedTo { dir, name, cookie } => {
                    named.to_by_cookie.entry(*cookie).or_default().push_back(j);
                    named.by_name.entry((*dir, name)).or_default().push(j);
                }
                Event::Changed { dir, name } | Event::MovedFrom { dir, name, .. } => {
                    named.by_name.entry((*dir, name)).or_default().push(j);
                }
                Event::Gone(_) | Event::Overflow => named.nameless.push(j),
            }
        }
        let mut last: Option<(i64, Vec<u8>)> = None;
        for i in 0..events.len() {
            if used[i] {
                continue;
            }
            match &events[i] {
                Event::Changed { dir, name } | Event::MovedTo { dir, name, .. } => {
                    // Repeated events for one name (a file being written) are one hint.
                    if last.as_ref() != Some(&(*dir, name.clone())) {
                        self.hint(*dir, name)?;
                        last = Some((*dir, name.clone()));
                    }
                }
                Event::MovedFrom { dir, name, cookie } => {
                    let pair = named.to_by_cookie.get_mut(cookie).and_then(|q| {
                        while q.front().is_some_and(|&j| j < i || used[j]) {
                            q.pop_front();
                        }
                        q.pop_front()
                    });
                    match pair {
                        Some(j) => {
                            used[j] = true;
                            let Event::MovedTo {
                                dir: to,
                                name: to_name,
                                ..
                            } = &events[j]
                            else {
                                unreachable!()
                            };
                            // Two files swapped (renameat2's exchange, as some editors
                            // save) or renamed there and back: each name is checked on
                            // disk where it is, so both keep their rows (and ids).
                            if let Some((back, k)) =
                                self.reciprocal(&events, &used, &named, j, (*dir, name), (*to, to_name))?
                            {
                                used[back] = true;
                                used[k] = true;
                                self.hint(*dir, name)?;
                                self.hint(*to, to_name)?;
                                last = None;
                                continue;
                            }
                            self.moved(*dir, name, *to, to_name)?;
                        }
                        None => self.hint(*dir, name)?,
                    }
                    last = None;
                }
                Event::Gone(id) => {
                    self.unwatched.remove(id);
                    match self.store.row(*id)? {
                        Some(row) if row.parent == 0 => self.schedule(*id, false)?,
                        Some(row) => {
                            if let Some(raw) = self.store.raw_of(*id)? {
                                self.hint(row.parent, &raw)?;
                            }
                        }
                        None => {}
                    }
                    last = None;
                }
                Event::Overflow => {
                    self.overflows += 1;
                    self.status.overflows += 1;
                    for (id, _) in self.store.root_rows()? {
                        self.schedule_again(id)?;
                    }
                    // The walks wait for power; what isn't to be kept doesn't.
                    self.look_at_all = true;
                    last = None;
                }
            }
        }
        Ok(())
    }

    /// The rename after event `j` that goes back the other way, `to` to `from`, between
    /// two files (or names not in the index): the indexes of its two halves. Events in
    /// between that name neither (another process's, queued between the two halves of
    /// an exchange) are passed over; one that names either ends the search.
    fn reciprocal(
        &self,
        events: &[Event],
        used: &[bool],
        named: &Named,
        j: usize,
        from: (i64, &[u8]),
        to: (i64, &[u8]),
    ) -> Result<Option<(usize, usize)>> {
        let next = |name| named.after(name, j).iter().copied().find(|&k| !used[k]);
        let Some(back) = next(from).into_iter().chain(next(to)).min() else {
            return Ok(None);
        };
        // An event about no name (a folder gone, events lost) ends the search too.
        if named.nameless[named.nameless.partition_point(|&k| k <= j)..]
            .first()
            .is_some_and(|&k| k < back)
        {
            return Ok(None);
        }
        let Event::MovedFrom { dir, name, cookie } = &events[back] else {
            return Ok(None);
        };
        if (*dir, name.as_slice()) != to {
            return Ok(None);
        }
        let second = named
            .to_by_cookie
            .get(cookie)
            .and_then(|q| q.iter().copied().find(|&k| k > back && !used[k]));
        let Some((k, Event::MovedTo { dir: d, name: n, .. })) = second.map(|k| (k, &events[k])) else {
            return Ok(None);
        };
        if (*d, n.as_slice()) != from {
            return Ok(None);
        }
        for (dir, name) in [from, to] {
            if self.store.lookup(dir, name)?.is_some_and(|r| r.is_dir) {
                return Ok(None);
            }
        }
        Ok(Some((back, k)))
    }

    /// Like `schedule`, but for a scope that may already have a walk: after an overflow
    /// a running walk can't clear the mark (its epoch is old), so a new walk is queued
    /// unless one already started after the overflow.
    fn schedule_again(&mut self, id: i64) -> Result<()> {
        let fresh = self
            .recovery
            .iter()
            .any(|j| j.walk.scope == id && j.epoch == self.overflows);
        if fresh {
            return Ok(());
        }
        self.store.mark_dirty(id)?;
        // One queued but not started (the routine check, say) reads everything anyway:
        // it now counts, under the new epoch.
        let unstarted = self
            .urgent
            .iter_mut()
            .chain(self.recovery.iter_mut())
            .find(|j| j.walk.scope == id && j.walk.generation == 0);
        if let Some(job) = unstarted {
            job.epoch = self.overflows;
            job.routine = false;
            job.not_before = None;
            return Ok(());
        }
        self.serials += 1;
        self.recovery
            .push(Job::new(self.serials, id, self.overflows, false));
        Ok(())
    }

    /// Checks `name` in folder `dir` on disk now and makes the index match.
    pub fn hint(&mut self, dir: i64, name: &[u8]) -> Result<()> {
        if self.store.row(dir)?.is_none() {
            return Ok(()); // the folder itself is gone; its own event deals with it
        }
        let Some(dir_path) = self.store.path_of(dir, &mut HashMap::new())? else {
            return Ok(());
        };
        let path = dir_path.join(OsStr::from_bytes(name));
        let existing = self.store.lookup(dir, name)?;
        if !self.rules.allows(&path) || self.rules.is_root(&path) {
            if let Some(row) = existing {
                self.purge(row.id)?;
            }
            return Ok(());
        }
        let st = match open_dir(&dir_path).and_then(|fd| stat_at(fd.as_fd(), name)) {
            Ok(st) => st,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                if let Some(row) = existing {
                    self.purge(row.id)?;
                }
                return Ok(());
            }
            Err(_) => {
                // Can't tell (no permission on the way, a folder swapped for a link):
                // the folder is walked again when the gate allows.
                self.schedule(dir, false)?;
                return Ok(());
            }
        };
        let generation = self.store.generation()?;
        let put = self.store.put(dir, name, &st, generation)?;
        self.status.entries_written += 1;
        if !st.is_dir {
            self.store.note_file(put.id, st.ino)?;
        }
        for d in put.gone_dirs {
            self.notify.unwatch(d);
            self.unwatched.remove(&d);
        }
        if st.is_dir && put.fresh {
            // A new folder (created, moved in, or replacing another): read it now.
            self.schedule(put.id, true)?;
        }
        Ok(())
    }

    /// A rename whose two halves were both seen: the row keeps its id, subtree and
    /// watches, if the file now at the new name is the one the row knew. Otherwise
    /// (an exchange of two names, say) both names are simply checked again.
    fn moved(&mut self, from: i64, name: &[u8], to: i64, to_name: &[u8]) -> Result<()> {
        let Some(row) = self.store.lookup(from, name)? else {
            return self.hint(to, to_name);
        };
        let (Some(from_path), Some(dir_path)) = (
            self.store.path_of(from, &mut HashMap::new())?,
            self.store.path_of(to, &mut HashMap::new())?,
        ) else {
            // Moved into a folder the index doesn't know: as if it went away.
            return self.purge(row.id);
        };
        let from_path = from_path.join(OsStr::from_bytes(name));
        let to_path = dir_path.join(OsStr::from_bytes(to_name));
        if !self.rules.allows(&to_path) || self.rules.is_root(&to_path) {
            self.purge(row.id)?;
            if let Some(other) = self.store.lookup(to, to_name)? {
                self.purge(other.id)?;
            }
            return Ok(());
        }
        let same = open_dir(&dir_path)
            .and_then(|fd| stat_at(fd.as_fd(), to_name))
            .is_ok_and(|st| row.ino == 0 || st.ino == row.ino);
        if !same {
            self.hint(from, name)?;
            return self.hint(to, to_name);
        }
        let generation = self.store.generation()?;
        let moved = self.store.move_row(row.id, to, to_name, generation)?;
        for d in moved.gone {
            self.notify.unwatch(d);
            self.unwatched.remove(&d);
        }
        // Its size and time, checked on disk; and whatever is at the old name now.
        self.hint(to, to_name)?;
        self.hint(from, name)?;
        if !row.is_dir || self.store.row(row.id)?.is_none() {
            return Ok(());
        }
        // Exclusions inside the new place: what they cover goes at once.
        for excluded in self.rules.exclusions_below(&to_path) {
            if let Some(id) = self.store.find(&excluded)? {
                if id != row.id {
                    self.purge(id)?;
                }
            }
        }
        // Exclusions inside the old place hid entries that may now be shown: read it.
        if self.rules.excludes_below(&from_path) {
            self.schedule(row.id, true)?;
        }
        // A walk running over the new place must read it too, or its sweep would
        // delete what was below it (rows older than the walk).
        let ancestors = self.ancestors(row.id)?;
        for job in self.urgent.iter_mut().chain(self.recovery.iter_mut()) {
            if ancestors.contains(&job.walk.scope) {
                job.walk.push(row.id);
            }
        }
        Ok(())
    }

    /// The folders above row `id`, up to its root.
    fn ancestors(&self, id: i64) -> Result<Vec<i64>> {
        let mut out = Vec::new();
        let mut current = id;
        for _ in 0..4096 {
            match self.store.row(current)? {
                Some(row) if row.parent != 0 => {
                    out.push(row.parent);
                    current = row.parent;
                }
                _ => break,
            }
        }
        Ok(out)
    }

    /// Whether a walk can run now (`gate` decides for recovery walks).
    pub fn has_work(&self, gate: &dyn Gate) -> bool {
        let now = Instant::now();
        !self.paused
            && (!self.urgent.is_empty() || (gate.may_recover() && self.recovery.iter().any(|j| j.due(now))))
    }

    /// How long until a retry waiting for its time is due, if the gate allows walks.
    pub fn next_retry(&self, gate: &dyn Gate) -> Option<Duration> {
        if self.paused || !gate.may_recover() {
            return None;
        }
        let now = Instant::now();
        self.recovery
            .iter()
            .filter_map(|j| j.not_before)
            .map(|t| t.saturating_duration_since(now))
            .min()
    }

    /// How long until the next part of cleaning the index of what deleted names left in it
    /// should run ([`Engine::clean`]), zero for now, None if none should (`now` is Unix time).
    /// One should if it is due (`Store::names_due`), the gate is open (AC power, session idle)
    /// and nothing else waits, neither events nor walks that may run now; and then once no
    /// name was added for [`QUIET`], or after [`QUIET_MOST`].
    pub fn clean_in(&self, gate: &dyn Gate, now: i64) -> Result<Option<Duration>> {
        let mut seen = self.names_seen.borrow_mut();
        if self.paused
            || self.clean_failed
            || !gate.may_recover()
            || !self.pending.is_empty()
            || self.has_work(gate)
            || !self.store.names_due(now)?
        {
            if !gate.may_recover() {
                seen.wanted = None;
            }
            return Ok(None);
        }
        let version = self.store.names_version()?;
        if seen.version != version {
            seen.version = version;
            seen.since = Instant::now();
        }
        let waited = seen.wanted.get_or_insert_with(Instant::now).elapsed();
        let quiet = self.quiet.saturating_sub(seen.since.elapsed());
        Ok(Some(quiet.min(self.quiet_most.saturating_sub(waited))))
    }

    /// The next part of the clean-up: a step of the merge (`Store::clean_names`) or, after the
    /// last, writing the file anew (`Store::rewrite`), which `stop` can end at any time. None
    /// while there is more to do; else how it ended, with the WAL emptied (or owed, as after
    /// deletes). An error ends it for this session and is the caller's to report: the index is
    /// as it was before this part, and search goes on.
    pub fn clean(&mut self, now: i64, stop: impl Fn() -> bool + Send + 'static) -> Result<Option<Rewrite>> {
        let r = self.clean_part(now, stop);
        if r.is_err() {
            self.clean_failed = true;
        }
        r
    }

    fn clean_part(&mut self, now: i64, stop: impl Fn() -> bool + Send + 'static) -> Result<Option<Rewrite>> {
        let ended = if self.store.rewrite_due()? {
            Some(self.store.rewrite(stop)?)
        } else {
            self.store.clean_names(CLEAN_PAGES, now)?;
            None
        };
        // Its own writes don't count as names added; but once stopped, it waits as long again.
        let seen = self.names_seen.get_mut();
        seen.version = self.store.names_version()?;
        if ended.is_some() {
            seen.since = Instant::now();
            seen.wanted = None;
        }
        // What was deleted is in the WAL until it is emptied.
        if self.store.take_deleted() {
            self.needs_checkpoint = true;
        }
        self.flush_deleted()?;
        Ok(ended)
    }

    /// Whether the index of texts is to be cleaned at once of the words of deleted ones, as the
    /// policy covers less than before. No document is read until that is done.
    pub fn must_clean_texts(&mut self, now: i64) -> bool {
        self.texts_due(now) == Due::Now
    }

    fn texts_due(&mut self, now: i64) -> Due {
        if self.texts_clean_failed || !self.store.has_content() {
            return Due::No;
        }
        let due = || {
            if self.store.meta(NARROWED)?.unwrap_or(0) != 0 {
                // In this order: a crash in between has it cleaned twice, not never.
                self.store.clean_texts_soon()?;
                self.store.set_meta(NARROWED, 0)?;
            }
            self.store.texts_due(now)
        };
        match due() {
            Ok(due) => due,
            Err(e) => {
                self.texts_clean_broke(e);
                Due::No
            }
        }
    }

    fn texts_clean_broke(&mut self, e: Error) {
        self.texts_clean_failed = true;
        if let Err(e) = self.texts_broke(e) {
            eprintln!("vesper-search: closing the text index: {}", e.private());
        }
    }

    /// Whether [`Engine::clean_texts`] has something to do now (`now` is Unix time): not before
    /// all texts that have to go are deleted, and unless it has to be done at once, only while
    /// nothing else waits, the gate is open (AC power, session idle) and no document is there to
    /// read (`reading`).
    pub fn may_clean_texts(&mut self, gate: &dyn Gate, now: i64, reading: bool) -> bool {
        let due = self.texts_due(now);
        let free = self.pending.is_empty() && !self.has_work(gate);
        let may = match due {
            Due::No => false,
            Due::Idle => free && !self.paused && !reading && gate.may_recover(),
            // Once it has begun it goes on though files change all the time: reading waits for it.
            Due::Now => free || self.store.is_cleaning_texts(),
        };
        may && !self.store.owes_texts() && {
            let noted = self.store.settle_in(self.started.elapsed());
            // An error shows where it is asked for next.
            noted.is_ok_and(|wait| wait != Some(Duration::ZERO))
                && self.store.content_current().unwrap_or(false)
        }
    }

    /// The next step of taking the last traces of deleted words out of the index of texts
    /// (`Store::clean_texts`): true once it has ended. After an error, which
    /// [`Engine::take_texts_error`] has, none is tried again in this session.
    pub fn clean_texts(&mut self, now: i64) -> bool {
        match self.store.clean_texts(CLEAN_PAGES, now) {
            Ok(step) => {
                // The old keys are in the WAL until it is emptied.
                self.needs_checkpoint |= self.store.take_deleted();
                if step == Cleaning::More {
                    return false;
                }
                if let Err(e) = self.flush_deleted() {
                    eprintln!("vesper-search: emptying the WAL: {}", e.private());
                }
                true
            }
            Err(e) => {
                self.texts_clean_broke(e);
                false
            }
        }
    }

    /// Whether any walk is queued, runnable or not.
    pub fn walks_queued(&self) -> usize {
        self.urgent.len() + self.recovery.len()
    }

    /// Walks queued that the index needs to be current (not the routine check).
    pub fn walks_pending(&self) -> usize {
        self.urgent.len() + self.recovery.iter().filter(|j| !j.routine).count()
    }

    /// Runs the next walk for up to `budget` entries, in one transaction. A finished
    /// walk is swept once the events queued meanwhile are applied.
    pub fn step(&mut self, gate: &dyn Gate, budget: usize) -> Result<()> {
        if !self.has_work(gate) {
            return Ok(());
        }
        let urgent = !self.urgent.is_empty();
        let mut job = if urgent {
            self.urgent.remove(0)
        } else {
            let now = Instant::now();
            let Some(at) = self.recovery.iter().position(|j| j.due(now)) else {
                return Ok(());
            };
            self.recovery.remove(at)
        };
        self.store.begin()?;
        // Events applied since the last step may have deleted the folder being read
        // (nothing more is written under it) or moved it (its entries are checked
        // against the rules at its new path).
        if let Some(id) = job.walk.current() {
            match self.store.path_of(id, &mut HashMap::new())? {
                Some(path) if self.store.row(id)?.is_some() => job.walk.set_current_path(path),
                _ => job.walk.drop_current(),
            }
        }
        if job.walk.generation == 0 {
            job.walk.generation = self.store.begin_crawl()?;
        }
        let generation = self.store.generation()?;
        let mut watcher = Tracking {
            inner: &mut self.notify,
            unwatched: &mut self.unwatched,
            newly: &mut self.newly_unwatched,
        };
        let stepped = job
            .walk
            .step(&self.store, &self.rules, &mut watcher, generation, budget);
        if let Err(e) = stepped {
            let _ = self.store.rollback();
            // Put it back so it isn't lost; the error is the caller's to report.
            self.requeue(job, urgent);
            return Err(e);
        }
        self.commit()?;
        if !job.walk.is_done() {
            self.requeue(job, urgent);
            return Ok(());
        }
        // Done reading: apply what happened meanwhile, with the walk back in its queue
        // (a folder moved into its scope is pushed onto it and read before the sweep).
        let serial = job.serial;
        self.requeue(job, urgent);
        let more = self.notify.read();
        self.queue(more);
        self.apply()?;
        // Found by serial: applying may have made a queued recovery walk urgent.
        let (job, urgent) = if let Some(at) = self.urgent.iter().position(|j| j.serial == serial) {
            (self.urgent.remove(at), true)
        } else if let Some(at) = self.recovery.iter().position(|j| j.serial == serial) {
            (self.recovery.remove(at), false)
        } else {
            return Ok(());
        };
        if !job.walk.is_done() {
            self.requeue(job, urgent);
            return Ok(());
        }
        // A check of everything finds what no event told of, so the texts are checked as well.
        let all = !urgent || self.store.row(job.walk.scope)?.is_some_and(|r| r.parent == 0);
        self.finish(job)?;
        if all {
            if let Err(e) = self.store.note_all_texts() {
                self.texts_broke(e)?;
            }
        }
        Ok(())
    }

    fn requeue(&mut self, job: Job, urgent: bool) {
        if urgent {
            self.urgent.insert(0, job);
        } else {
            self.recovery.insert(0, job);
        }
    }

    fn finish(&mut self, job: Job) -> Result<()> {
        let stats = job.walk.stats;
        let scope = job.walk.scope;
        self.store.begin()?;
        // Folders that changed between being listed and opened: look at what is there
        // now, before the sweep (which would delete their unrefreshed rows).
        let mut scope_lost = false;
        for id in &stats.lost {
            let (Some(row), Some(raw)) = (self.store.row(*id)?, self.store.raw_of(*id)?) else {
                continue;
            };
            if row.parent == 0 {
                scope_lost |= *id == scope;
                continue;
            }
            self.hint(row.parent, &raw)?;
            // Still the same folder (it came back): read it again.
            if self.store.row(*id)?.is_some_and(|r| r.is_dir) {
                self.schedule(*id, true)?;
            }
        }
        // An incomplete walk sweeps nothing and leaves its scope dirty.
        let (swept, gone) = if stats.incomplete {
            (0, Vec::new())
        } else {
            self.store.sweep_under(scope, job.walk.generation)?
        };
        for d in gone {
            self.notify.unwatch(d);
            self.unwatched.remove(&d);
        }
        if job.epoch == self.overflows && !scope_lost && !stats.incomplete && self.store.row(scope)?.is_some()
        {
            self.store.clear_dirty(scope)?;
        }
        if scope_lost || stats.incomplete {
            // A root that couldn't be opened, or a walk that couldn't read everything:
            // kept across restarts, and tried again later, each time later still (a
            // drive that stays away isn't looked for in a loop).
            if self.store.row(scope)?.is_some() {
                self.store.mark_dirty(scope)?;
            }
            let already = self
                .urgent
                .iter()
                .chain(self.recovery.iter())
                .any(|j| j.walk.scope == scope);
            if !already {
                self.serials += 1;
                let mut retry = Job::new(self.serials, scope, self.overflows, false);
                retry.wait(job.tries);
                self.recovery.push(retry);
            }
        }
        if self.urgent.is_empty() && self.store.dirty()?.is_empty() && !self.store.indexed()? {
            self.store.set_indexed()?;
        }
        self.commit()?;
        self.status.deleted += swept as u64;
        self.status.entries_written += stats.entries;
        self.status.errors += stats.errors;
        self.status.walks_done += 1;
        if swept > 0 {
            self.needs_checkpoint = true;
        }
        self.flush_deleted()?;
        self.retry_unwatched(scope, job.tries)
    }

    /// Queues a walk of every root with a folder that just now got no watch, as no event tells
    /// of what is deleted or made in one: when the gate allows, and each time later, as
    /// retries are. It tries to add the watches again. A routine check, not a recovery: it is
    /// never done, if the kernel's limit is too low. `scope` was walked just now, its `tries`th
    /// retry.
    ///
    /// Only the folders tried since the last call are looked at: all the others' roots have
    /// their walk queued, which tries every folder below again. (There can be very many, and
    /// this runs after each walk, of one new folder too.)
    fn retry_unwatched(&mut self, scope: i64, tries: u32) -> Result<()> {
        // Folders above an unwatched one looked at already.
        let mut seen = BTreeSet::new();
        for id in std::mem::take(&mut self.newly_unwatched) {
            let mut at = id;
            while seen.insert(at) {
                match self.store.row(at)? {
                    Some(row) if row.parent != 0 => at = row.parent,
                    Some(_) => {
                        let mut jobs = self.urgent.iter().chain(&self.recovery);
                        match jobs.find(|j| j.walk.scope == at) {
                            // Not begun: it will try the folder again.
                            Some(j) if j.walk.generation == 0 => {}
                            // It may have read past the folder: looked at again when it ends.
                            Some(_) => {
                                self.newly_unwatched.insert(at);
                            }
                            None => {
                                self.serials += 1;
                                let mut retry = Job::new(self.serials, at, self.overflows, true);
                                retry.wait(if at == scope { tries } else { 0 });
                                self.recovery.push(retry);
                            }
                        }
                    }
                    None => break,
                }
            }
        }
        Ok(())
    }

    /// Makes every retry due now (for tests).
    #[doc(hidden)]
    pub fn retry_now(&mut self) {
        for job in &mut self.recovery {
            job.not_before = None;
        }
    }

    /// Walks every root again, at once (the user asked).
    pub fn reindex(&mut self) -> Result<()> {
        self.store.begin()?;
        for (id, _) in self.store.root_rows()? {
            self.store.mark_dirty(id)?;
            self.schedule(id, true)?;
        }
        self.commit()
    }

    /// A new policy while running. Dropped roots, new exclusions, newly skipped mounts
    /// and (if hidden files went off) hidden entries are purged at once. New roots, a
    /// removed exclusion (from its nearest indexed folder) and hidden files turned on
    /// (every root) are walked at once: the user asked for them.
    pub fn set_policy(&mut self, policy: &Policy, mountinfo: &[u8]) -> Result<()> {
        let old_excludes = self.store.excludes()?;
        let old_hidden = self.store.include_hidden()?;
        let old_roots = self.store.root_rows()?;
        self.rules = rules_for(policy, mountinfo, &self.private);
        self.store.begin()?;
        let added = self.apply_policy(policy)?;
        self.needs_checkpoint = true;
        for id in added {
            self.schedule(id, true)?;
        }
        let mut again = Vec::new();
        if policy.hidden && !old_hidden {
            again.extend(self.store.root_rows()?.into_iter().map(|(id, _)| id));
        }
        for path in old_excludes.iter().filter(|p| !policy.excludes.contains(p)) {
            if !self.rules.roots().iter().any(|r| path.starts_with(r)) {
                continue;
            }
            let mut at: &Path = path;
            while let Some(parent) = at.parent() {
                if let Some(id) = self.store.find(parent)? {
                    again.push(id);
                    break;
                }
                at = parent;
            }
        }
        // A root removed from inside another root: the outer root's walk skipped it, so
        // the folder above it is walked again to take it back in.
        for (_, path) in old_roots.iter().filter(|(_, p)| !policy.roots.contains(p)) {
            if !policy.roots.iter().any(|r| path != r && path.starts_with(r)) {
                continue;
            }
            let mut at: &Path = path;
            while let Some(parent) = at.parent() {
                if let Some(id) = self.store.find(parent)? {
                    again.push(id);
                    break;
                }
                at = parent;
            }
        }
        for id in again {
            self.store.mark_dirty(id)?;
            self.schedule(id, true)?;
        }
        self.commit()
    }

    /// Queues a reconcile of every root (when the gate allows), as a recovery: marked
    /// dirty, so it is done even if the daemon stops first.
    pub fn reconcile(&mut self) -> Result<()> {
        self.store.begin()?;
        for (id, _) in self.store.root_rows()? {
            self.schedule(id, false)?;
        }
        self.commit()
    }

    /// Queues the routine check at each start: every root not already queued is walked
    /// when the gate allows (on AC power, idle), to find changes made while the daemon
    /// wasn't running. Not marked dirty: the next start queues it again anyway.
    pub fn routine_reconcile(&mut self) -> Result<()> {
        for (id, _) in self.store.root_rows()? {
            let queued = self
                .urgent
                .iter()
                .chain(self.recovery.iter())
                .any(|j| j.walk.scope == id);
            if !queued {
                self.serials += 1;
                self.recovery
                    .push(Job::new(self.serials, id, self.overflows, true));
            }
        }
        Ok(())
    }

    /// Whether walks that matter for the index being current wait for the gate (a
    /// recovery, not only the routine check).
    pub fn waits_for_gate(&self) -> bool {
        self.recovery.iter().any(|j| !j.routine)
    }

    /// The mount table changed: a new mount of a skipped type inside a root is purged
    /// at once; any other mount added, removed or replaced inside a root marks its
    /// folder (or the nearest indexed folder above it) dirty, and one above a root
    /// marks that root dirty.
    pub fn mounts_changed(&mut self, mountinfo: &[u8], policy: &Policy) -> Result<()> {
        let new = mount_set(mountinfo);
        let changed: Vec<PathBuf> = new
            .symmetric_difference(&self.mounts)
            .map(|(p, _)| p.clone())
            .collect();
        self.mounts = new;
        self.rules = rules_for(policy, mountinfo, &self.private);
        self.store.begin()?;
        for point in changed {
            // Roots beneath the mount point (a drive mounted again, say): a retry
            // waiting for its time runs when the gate allows.
            let beneath: Vec<PathBuf> = self
                .rules
                .roots()
                .iter()
                .filter(|r| r.starts_with(&point) && **r != point && !self.rules.excludes(r))
                .cloned()
                .collect();
            for root in beneath {
                if let Some(id) = self.store.find(&root)? {
                    self.schedule(id, false)?;
                }
            }
            if !self.rules.roots().iter().any(|r| point.starts_with(r)) {
                continue;
            }
            if self.rules.excludes(&point) {
                if let Some(id) = self.store.find(&point)? {
                    if self.store.row(id)?.is_some_and(|r| r.parent != 0) {
                        self.purge(id)?;
                    }
                }
                continue;
            }
            let mut at: &Path = &point;
            loop {
                if let Some(id) = self.store.find(at)? {
                    self.schedule(id, false)?;
                    break;
                }
                match at.parent() {
                    Some(p) => at = p,
                    None => break,
                }
            }
        }
        self.commit()
    }
}

/// Passes watches through and keeps the engine's "not watched" list current.
struct Tracking<'a, N: Notify> {
    inner: &'a mut N,
    unwatched: &'a mut BTreeSet<i64>,
    newly: &'a mut BTreeSet<i64>,
}

impl<N: Notify> Watcher for Tracking<'_, N> {
    fn watch(&mut self, dir: std::os::fd::BorrowedFd<'_>, id: i64) -> Watched {
        let w = self.inner.watch(dir, id);
        match w {
            Watched::Yes | Watched::Alias => self.unwatched.remove(&id),
            Watched::No => {
                self.newly.insert(id);
                self.unwatched.insert(id)
            }
        };
        w
    }

    fn unwatch(&mut self, id: i64) {
        self.unwatched.remove(&id);
        self.inner.unwatch(id);
    }
}

/// The rules for a policy: its roots, exclusions and hidden setting, the default
/// exclusions, the mounts never walked, and the index's own files.
pub fn rules_for(policy: &Policy, mountinfo: &[u8], private: &[PathBuf]) -> Rules {
    let mut rules = Rules::new(policy.roots.clone(), policy.excludes.clone(), policy.hidden)
        .with_default_excludes()
        .with_mounts(&parse_mountinfo(mountinfo));
    for p in private {
        rules = rules.with_private(p);
    }
    rules
}

/// The mounts in a mountinfo text, by mount point and type, plus the mount id so a
/// mount replaced by another at the same point counts as a change.
fn mount_set(mountinfo: &[u8]) -> BTreeSet<(PathBuf, String)> {
    let mut out = BTreeSet::new();
    for line in mountinfo.split(|&b| b == b'\n') {
        let id = line.split(|&b| b == b' ').next().unwrap_or_default();
        for (point, fstype) in parse_mountinfo(line) {
            out.insert((point, format!("{fstype} {}", String::from_utf8_lossy(id))));
        }
    }
    out
}
