//! reading.rs
//!
//! Reading documents in the background, for the daemon: which file is read next, when, and when
//! not. `docs/plans/content-search.md`, step 2a.
//!
//! Two threads share the work. The writer's, which has the index, picks a file and later stores
//! its text ([`Reading`]). Another opens the file and has a helper read it ([`Readers`]): that
//! can take half a minute, and changes of names mustn't wait for it. That one gets a path and
//! gives back a text; it never sees the index. One file is under way at a time.
//!
//! What waits is in the index itself (`pending`), so it is still known after a restart. Files that
//! change get there by themselves (`Store::settle_noted`); new ones are found by looking
//! through all names, now and then, after some have changed.
//!
//! Whatever goes wrong here ends here: search by name goes on.
//!
//! Author: Kayyleb
//! Created: 2026-12-26
//! License: GPL-3.0-or-later

use std::cell::RefCell;
use std::collections::HashMap;
use std::io;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::time::{Duration, Instant};

use crate::content::{Counts, Due, Identity};
use crate::documents::{Done, Text, group_of, keep, look, read_file};
use crate::extract::{Group, Helpers, Kind, Outcome, Worker};
use crate::mime::MimeTable;
use crate::never_read::NeverRead;
use crate::rules::Rules;
use crate::store::{Error, Result, Store, remove_orphan_side_files, unix_now};
use crate::text_search::Key;

/// How long a helper is kept without a file to read.
const REST: Duration = Duration::from_secs(2);
/// How often the numbers for the status are counted while they change.
const COUNT: Duration = Duration::from_secs(1);
/// Room left below the size limit: more than the largest text takes in the index, words and all.
const ROOM: u64 = 4 << 20;
/// Free pages given back to the disk at a time (4 KiB each).
const TRIM_PAGES: u32 = 1024;
/// Files looked at in one step, if none of them has to be read.
const LOOKS: usize = 100;
/// How often what waits for its time is looked at again.
const AGAIN: Duration = Duration::from_secs(60);
/// The first wait after no helper could be started, doubled each time up to the last.
const HELPER_FIRST: Duration = Duration::from_secs(1);
const HELPER_MOST: Duration = Duration::from_secs(600);
/// After that many times without a helper, the status says so.
const HELPER_TRIES: u32 = 4;
/// How long reading stops after an error of the index (a full disk, say).
const ERROR_WAIT: Duration = Duration::from_secs(600);
/// How long after a damaged index was made again it may be once more.
const REMAKE: Duration = Duration::from_secs(24 * 3600);

/// When and how much is read. Other numbers are for tests.
#[derive(Debug, Clone)]
pub struct Limits {
    /// The size of the content index's file, in bytes: when it is reached, the texts of the
    /// oldest files make room for newer ones.
    pub size: u64,
    /// A file is left alone until it hasn't changed for so long.
    pub settled: Duration,
    /// How long a file that was read isn't read again, whatever happens to it: a log that is
    /// written to all the time would be, all the time.
    pub again: Duration,
    /// The first wait before a file that couldn't be opened, or changed while it was read, is
    /// tried again. Doubled each time, up to a day.
    pub later: Duration,
    /// How long after looking through all names they are looked through again, if some changed.
    /// Or longer, if it takes long.
    pub search: Duration,
    /// Looking for documents takes one part in so many of the time, at most.
    pub share: u32,
    /// Between two files.
    pub pause: Duration,
}

impl Limits {
    /// The size at which old texts are dropped before more are stored.
    fn full(&self) -> u64 {
        self.size.saturating_sub(ROOM)
    }

    /// And the size they are dropped to. A sixteenth at a time, as each time the index is written
    /// anew ([`Store::evict`]).
    fn low(&self) -> u64 {
        self.full().saturating_sub(self.size / 16)
    }

    /// Below this there is room for older files again. Well below `low`, or they would be read
    /// after each time, to be dropped the next.
    fn roomy(&self) -> u64 {
        self.low() / 4 * 3
    }
}

impl Default for Limits {
    fn default() -> Limits {
        Limits {
            size: 1 << 30,
            settled: Duration::from_secs(60),
            again: Duration::from_secs(3600),
            later: Duration::from_secs(600),
            search: Duration::from_secs(60),
            share: 100,
            pause: Duration::from_millis(10),
        }
    }
}

/// What reading is doing, for `Status`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[repr(u8)]
pub enum State {
    #[default]
    Off = 0,
    /// Documents wait until the computer is plugged in and nobody uses it.
    Waiting,
    Reading,
    /// All is read that can be.
    Current,
    /// The index has reached its size, and documents wait.
    Full,
    Paused,
    /// See [`Reason`].
    Error,
}

/// Why nothing is read, or not as much as one would think. It never says which file.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[repr(u8)]
pub enum Reason {
    #[default]
    None = 0,
    NoHelper,
    NoIndex,
    IndexError,
    PrivateHome,
    /// Turned off, but texts are still there.
    NotDeleted,
    /// All but PDFs ([`crate::pdf::is_possible`]).
    NoPdf,
    /// The helper for PDFs can't be started; the other one can.
    NoPdfHelper,
}

impl State {
    const ALL: [State; 7] = [
        State::Off,
        State::Waiting,
        State::Reading,
        State::Current,
        State::Full,
        State::Paused,
        State::Error,
    ];

    pub fn name(self) -> &'static str {
        match self {
            State::Off => "off",
            State::Waiting => "waiting",
            State::Reading => "reading",
            State::Current => "current",
            State::Full => "full",
            State::Paused => "paused",
            State::Error => "error",
        }
    }

    pub fn from_number(n: u8) -> State {
        Self::ALL.get(usize::from(n)).copied().unwrap_or_default()
    }
}

impl Reason {
    const ALL: [Reason; 8] = [
        Reason::None,
        Reason::NoHelper,
        Reason::NoIndex,
        Reason::IndexError,
        Reason::PrivateHome,
        Reason::NotDeleted,
        Reason::NoPdf,
        Reason::NoPdfHelper,
    ];

    pub fn text(self) -> Option<&'static str> {
        match self {
            Reason::None => None,
            Reason::NoHelper => Some("the helper that reads documents can't be started"),
            Reason::NoIndex => Some("the index for the text of documents can't be opened"),
            Reason::IndexError => Some("the text of documents can't be stored; tried again later"),
            Reason::PrivateHome => Some(
                "nothing in the home folder is read: it is left out, or marked as a place for keys, caches or programs' data",
            ),
            Reason::NotDeleted => Some("the text of documents can't be deleted; turn it off again"),
            Reason::NoPdf => Some("PDFs aren't read: that needs pdftotext, and Landlock in the kernel"),
            Reason::NoPdfHelper => Some("PDFs aren't read: the helper for them can't be started"),
        }
    }

    pub fn from_number(n: u8) -> Reason {
        Self::ALL.get(usize::from(n)).copied().unwrap_or_default()
    }
}

// ---- The thread that reads ----

struct Task {
    number: u64,
    path: PathBuf,
    group: Group,
    never: Arc<NeverRead>,
    /// When true, it is given up. Each has its own, so the next can't have this one go on.
    stop: Arc<AtomicBool>,
}

struct Answer {
    number: u64,
    read: io::Result<Option<Text>>,
}

/// The thread that opens documents and has them read. It ends when this is dropped, giving up the
/// file it has.
pub struct Readers {
    tasks: Sender<Task>,
    answers: Receiver<Answer>,
    /// The last task's.
    stop: RefCell<Arc<AtomicBool>>,
}

impl Readers {
    /// Starts it. Helpers are started with `start`, and `wake` is called after each answer.
    ///
    /// Not from a thread of the lowest priority, which it would get too: it measures how long a
    /// helper takes, and on a busy computer it would come late and blame the file.
    pub fn start(
        start: impl FnMut(Kind) -> io::Result<Worker> + Send + 'static,
        wake: impl Fn() + Send + 'static,
    ) -> io::Result<Readers> {
        let (tasks, todo) = channel::<Task>();
        let (tell, answers) = channel();
        std::thread::Builder::new()
            .name("vesper-search reader".into())
            .spawn(move || {
                let mut helpers = Helpers::new(start);
                loop {
                    let task = match todo.recv_timeout(REST) {
                        Ok(task) => task,
                        Err(RecvTimeoutError::Timeout) => {
                            helpers.rest();
                            match todo.recv() {
                                Ok(task) => task,
                                Err(_) => return,
                            }
                        }
                        Err(RecvTimeoutError::Disconnected) => return,
                    };
                    helpers.stop_by(task.stop);
                    let read = read_file(&task.path, task.group, &task.never, &mut |file, group| {
                        helpers.read(file, group)
                    });
                    let number = task.number;
                    if tell.send(Answer { number, read }).is_err() {
                        return;
                    }
                    wake();
                }
            })?;
        Ok(Readers {
            tasks,
            answers,
            stop: RefCell::default(),
        })
    }

    /// Forgets the texts that nobody waits for any more: call it when there is no [`Reading`].
    pub fn forget(&self) {
        while self.answers.try_recv().is_ok() {}
    }
}

impl Drop for Readers {
    fn drop(&mut self) {
        self.stop.borrow().store(true, Ordering::Release);
    }
}

// ---- The thread that has the index ----

/// The file being read.
struct UnderWay {
    id: i64,
    path: PathBuf,
    group: Group,
    stop: Arc<AtomicBool>,
}

/// Not before this time, and how often it was put off before.
struct Wait {
    until: Instant,
    tries: u32,
}

impl Wait {
    fn after(first: Duration, tries: u32, most: Duration) -> Wait {
        Wait {
            until: Instant::now() + first.saturating_mul(1 << tries.min(16)).min(most),
            tries: tries + 1,
        }
    }

    fn is_over(&self) -> bool {
        Instant::now() >= self.until
    }

    fn left(&self) -> Duration {
        self.until.saturating_duration_since(Instant::now())
    }
}

/// What has been read since it was last said.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Tally {
    pub read: u64,
    pub skipped: u64,
    pub failed: u64,
}

/// Which documents are to be read, and what comes of them. The content index at `path` has to be
/// attached to the store that the calls get. After an error it no longer is, until reading goes on.
pub struct Reading {
    path: PathBuf,
    table: Arc<MimeTable>,
    look_up: Box<dyn Fn() -> io::Result<NeverRead>>,
    never: Option<Arc<NeverRead>>,
    pub limits: Limits,
    /// The number of the last task. Answers to others are of a [`Reading`] before this one.
    number: u64,
    under_way: Option<UnderWay>,
    /// Files that aren't read before a certain time, though they are in the queue.
    put_off: HashMap<i64, Wait>,
    /// Since when (Unix time) everything is to be read at once, because the user asked.
    now: Option<i64>,
    /// `Engine::changes` when the names were last looked through, and when they may be again.
    looked: Option<u64>,
    next_look: Instant,
    next_file: Instant,
    no_helper: Option<Wait>,
    /// The same for PDFs, which wait alone.
    no_pdf_helper: Option<Wait>,
    broken: Option<Wait>,
    /// When it was made again, because it was damaged.
    remade: Option<Instant>,
    /// It is passing over files that aren't to be read, and isn't through yet.
    passing: bool,
    /// Counting failed the last time.
    uncounted: bool,
    /// Time spent on files that weren't to be read, since there was last nothing left.
    refusing: Duration,
    full: bool,
    /// The bytes in use when last looked.
    used: u64,
    private_home: bool,
    misses_pdf: bool,
    /// Whether there was something to read when last asked.
    eligible: bool,
    /// All that may be read by now was, when last asked.
    done: bool,
    /// Names have changed since they were last looked through.
    changed: bool,
    counts: Counts,
    size: u64,
    /// When they were last counted.
    counted: Option<Instant>,
    /// Reading changed them since, or something else did.
    stale: bool,
    outdated: bool,
    /// The names' changes when the numbers were last found to be out of date.
    seen: u64,
    tally: Tally,
}

/// What a step needs to know of the names.
pub struct Names<'a> {
    pub store: &'a Store,
    pub rules: &'a Rules,
    /// `Engine::changes`.
    pub changes: u64,
}

impl Reading {
    /// `never` makes the rules for what is never read; it is asked again before each look through
    /// the names.
    pub fn new(
        path: PathBuf,
        table: Arc<MimeTable>,
        never: impl Fn() -> io::Result<NeverRead> + 'static,
    ) -> Reading {
        let now = Instant::now();
        Reading {
            path,
            table,
            look_up: Box::new(never),
            never: None,
            limits: Limits::default(),
            number: random_start(),
            under_way: None,
            put_off: HashMap::new(),
            now: None,
            looked: None,
            next_look: now,
            next_file: now,
            no_helper: None,
            no_pdf_helper: None,
            broken: None,
            remade: None,
            passing: false,
            uncounted: false,
            refusing: Duration::ZERO,
            full: false,
            used: 0,
            private_home: false,
            misses_pdf: false,
            eligible: false,
            done: false,
            changed: true,
            counts: Counts::default(),
            size: 0,
            counted: None,
            stale: true,
            outdated: false,
            seen: 0,
            tally: Tally::default(),
        }
    }

    /// Everything that is there by now is read at once, whether or not somebody uses the
    /// computer, and whatever was put off is tried again.
    pub fn read_now(&mut self) {
        self.now = Some(unix_now());
        self.put_off.clear();
        self.looked = None;
        self.next_look = Instant::now();
        self.no_helper = None;
        self.no_pdf_helper = None;
        self.broken = None;
    }

    /// Whether [`Reading::read_now`] was called and not all of it is read.
    pub fn is_asked(&self) -> bool {
        self.now.is_some()
    }

    /// Whether a file is being read, or would be now.
    pub fn is_busy(&self) -> bool {
        self.under_way.is_some() || self.eligible
    }

    /// Has the file under way given up; it stays in the queue.
    pub fn stop(&mut self) {
        self.eligible = false;
        self.done = false;
        if let Some(file) = &self.under_way {
            file.stop.store(true, Ordering::Release);
        }
    }

    /// Does the next small thing, if there is one: stores the text that came, and if it `may`
    /// (on AC power, and so on), looks for documents or has the next one read. When to call it
    /// again, unless [`Readers`] or somebody else wakes the caller before.
    pub fn step(&mut self, names: &Names<'_>, readers: &Readers, may: bool) -> Option<Duration> {
        match self.try_step(names, readers, may) {
            Ok(again) => again,
            Err(e) => {
                self.broke(names.store, &e);
                Some(self.broken.as_ref().map_or(Duration::ZERO, Wait::left))
            }
        }
    }

    /// Call it after an error of the content index, wherever it showed. A damaged one is made
    /// again, once a day at most. Otherwise reading stops for a while, and until then the index is
    /// detached: it is part of every change of a name, and must not have those fail too. What
    /// changes meanwhile is noticed when it is attached again.
    pub fn broke(&mut self, store: &Store, e: &Error) {
        eprintln!("vesper-search: the text index: {}", e.private());
        // SQLite may have ended the transaction itself; and it may be open still.
        let _ = store.rollback();
        self.stop();
        self.under_way = None;
        (self.stale, self.looked) = (true, None);
        // It reads the names too. If they are what is damaged, the texts are not to go for it.
        let names = match store.check_entries() {
            Err(e) if e.needs_rebuild() => {
                eprintln!("vesper-search: the names index is damaged: {}", e.private());
                false
            }
            _ => true,
        };
        if names && e.needs_rebuild() && self.remade.is_none_or(|t| t.elapsed() > REMAKE) {
            match self.make_again(store) {
                Ok(()) => {
                    self.remade = Some(Instant::now());
                    self.broken = None;
                    return;
                }
                Err(e) => eprintln!("vesper-search: making the text index again: {}", e.private()),
            }
        }
        if let Err(e) = store.detach_content() {
            eprintln!("vesper-search: closing the text index: {}", e.private());
        }
        self.broken = Some(Wait::after(ERROR_WAIT, 0, ERROR_WAIT));
    }

    fn make_again(&mut self, store: &Store) -> Result<()> {
        store.delete_content(&self.path)?;
        store.attach_content(&self.path)?;
        // All of them are to be read again, those just read too.
        self.put_off.clear();
        self.next_look = Instant::now();
        Ok(())
    }

    fn try_step(&mut self, names: &Names<'_>, readers: &Readers, may: bool) -> Result<Option<Duration>> {
        while let Ok(answer) = readers.answers.try_recv() {
            if answer.number == self.number {
                if let Some(file) = self.under_way.take() {
                    self.answered(names, file, answer.read)?;
                }
            }
        }
        self.changed = self.looked != Some(names.changes);
        if self.seen != names.changes {
            // A file that changed lost its text, or its place in the queue, by a trigger.
            self.seen = names.changes;
            self.outdated = true;
        }
        self.passing = false;
        // A search met it. An index that is up to date is hardly read here.
        if let Some(e) = names.store.key.get().and_then(Key::take_damaged) {
            return Err(e);
        }
        if !names.store.has_content() {
            // Whether or not it may read: the texts of files that went meanwhile are to go.
            if let Some(wait) = self.broken.as_ref().filter(|w| !w.is_over()) {
                self.eligible = false;
                return Ok(Some(wait.left()));
            }
            // A WAL without its index would keep a new one from being made.
            remove_orphan_side_files(&self.path)?;
            names.store.attach_content(&self.path)?;
            self.broken = None;
            self.put_off.clear();
            (self.stale, self.looked, self.next_look) = (true, None, Instant::now());
        }
        // After the names were made anew, once all are there. Whether or not it may read, as until
        // then nobody asks whether the texts may be kept.
        if names.store.indexed()? && !names.store.content_current()? {
            names.store.rekey_content()?;
            self.stale = true;
        }
        // Nor for keeping to the size: the user may have lowered it.
        if self.fit(names.store)? {
            return Ok(Some(Duration::ZERO));
        }
        if !may {
            self.stop();
            return Ok(None);
        }
        if self.under_way.is_some() {
            return Ok(None);
        }
        for wait in [&self.broken, &self.no_helper].into_iter().flatten() {
            if !wait.is_over() {
                self.eligible = false;
                return Ok(Some(wait.left()));
            }
        }
        self.broken = None;
        if self.never.is_none() || (self.changed && Instant::now() >= self.next_look) {
            self.look_through(names)?;
        }
        let full = names.store.content_size()? > self.limits.full();
        let pause = self.next_file.saturating_duration_since(Instant::now());
        for _ in 0..LOOKS {
            let Some(id) = self.next(names.store)? else {
                self.finished();
                if self.changed {
                    return Ok(Some(self.next_look.saturating_duration_since(Instant::now())));
                }
                // Those that are put off, or changed just now.
                let waits = names.store.next_document(&|_, _| true)?.is_some();
                return Ok(waits.then_some(AGAIN));
            };
            self.done = false;
            if !pause.is_zero() {
                self.eligible = true;
                return Ok(Some(pause));
            }
            let started = Instant::now();
            if let Some(file) = self.look_at(names, id)? {
                // Without a helper for it, it must not keep the others waiting.
                if let (Kind::Pdf, Some(wait)) = (file.group.kind(), &self.no_pdf_helper) {
                    if !wait.is_over() {
                        let (until, tries) = (wait.until, self.put_off.get(&id).map_or(0, |w| w.tries));
                        self.put_off.insert(id, Wait { until, tries });
                        names.store.queue_document(id)?;
                        continue;
                    }
                }
                if full {
                    let store = names.store;
                    store.close_floor()?;
                    self.full = true;
                    self.stale = true;
                    if self.next(store)? != Some(id) {
                        // Older than all that is there.
                        continue;
                    }
                    // Those dropped before may still take up their space.
                    let going = store.owes_texts() || store.texts_due(unix_now())? == Due::Now;
                    if !going && store.evict(self.limits.low())? == 0 {
                        self.finished();
                    }
                    // It is read when the space is there: the daemon deletes and cleans first. Until
                    // then nothing is under way.
                    self.eligible = false;
                    return Ok(None);
                }
                self.eligible = true;
                self.send(readers, file);
                return Ok(None);
            }
            self.refusing += started.elapsed();
        }
        self.passing = true;
        Ok(Some(Duration::ZERO))
    }

    /// Keeps the index within its size when the user changed it, and its file. True if there is
    /// more to do at once.
    fn fit(&mut self, store: &Store) -> Result<bool> {
        if !store.content_current()? {
            return Ok(false);
        }
        store.set_limit(self.limits.size)?;
        let used = store.content_size()?;
        // A clean-up makes it smaller, and nothing else may come round for the status. Not at each of
        // its steps.
        self.outdated |= self.used != used;
        self.used = used;
        let floor = store.floor()?.is_some();
        if floor && used < self.limits.roomy() {
            store.open_floor()?;
            self.stale = true;
        }
        self.full = store.floor()?.is_some();
        // What was dropped before takes up space until it is deleted and cleaned away. A weekly
        // clean-up may wait for days, and what is dropped here has it go on at once.
        if store.owes_texts() || store.texts_due(unix_now())? == Due::Now {
            return Ok(false);
        }
        if used > self.limits.size && store.evict(self.limits.low())? > 0 {
            self.full = true;
            self.stale = true;
            return Ok(false);
        }
        let file = store.content_file_size()?;
        if file <= self.limits.size || used >= file {
            return Ok(false);
        }
        let left = store.release_free_pages(TRIM_PAGES)?;
        Ok(left > 0 && store.content_file_size()? > self.limits.size)
    }

    /// Nothing is left that can be read now.
    fn finished(&mut self) {
        (self.eligible, self.done) = (false, true);
        self.now = None;
        // Files that may never be read (on another disk, say) are found again by each look through
        // the names, so the time for them counts as part of it.
        let wait = std::mem::take(&mut self.refusing) * self.limits.share;
        self.next_look = self.next_look.max(Instant::now() + wait);
    }

    /// What may be read has changed: it is asked again before the next file, and all names are
    /// looked through for those that may be read now, whenever they were read before. A file under
    /// way isn't kept.
    pub fn never_changed(&mut self) {
        self.never = None;
        self.put_off.clear();
        // PDFs may be out now, and then nobody misses their helper. If not, this is soon found again.
        self.no_pdf_helper = None;
    }

    /// Looks through all names for documents that aren't in the queue.
    fn look_through(&mut self, names: &Names<'_>) -> Result<()> {
        let started = Instant::now();
        let never = (self.look_up)()?;
        self.private_home = never.is_home_private();
        self.misses_pdf = never.misses_pdf();
        // Files of a type that isn't read would only be passed over, each time again.
        let wanted = |name: &[u8]| group_of(&self.table, name).filter(|&g| never.reads(g.name()));
        names
            .store
            .queue_documents(&|name| wanted(name).map(|g| (g.name(), g.version())))?;
        self.never = Some(Arc::new(never));
        self.looked = Some(names.changes);
        self.changed = false;
        // At most a hundredth of the time goes into looking.
        let wait = self.limits.search.max(started.elapsed() * self.limits.share);
        self.next_look = Instant::now() + wait;
        let again = self.limits.again;
        // Those that are over by long, so that this doesn't grow.
        self.put_off
            .retain(|_, w| !w.is_over() || w.until.elapsed() < again);
        self.stale = true;
        Ok(())
    }

    /// The file to read next.
    fn next(&self, store: &Store) -> Result<Option<i64>> {
        let now = unix_now();
        store.next_document(&|id, mtime| {
            self.is_settled(mtime, now) && self.put_off.get(&id).is_none_or(Wait::is_over)
        })
    }

    /// Whether a file that changed at `mtime` may be read `now`, both in Unix time.
    fn is_settled(&self, mtime: i64, now: i64) -> bool {
        // What has changed since somebody asked waits as always: or a file that is written to all
        // the time would keep this going.
        let settled = now.saturating_sub(self.limits.settled.as_secs() as i64);
        let until = self.now.map_or(settled, |asked| asked.max(settled));
        // One from the future says that the clock was wrong.
        mtime <= until || mtime > now
    }

    /// Leaves entry `id` alone if its file changed just now, by its own time (`file`): nobody
    /// tells of changes that a program makes to a file it keeps in memory, so the index may have
    /// an older one. And two such changes can have the same time, until the kernel has written
    /// the first to the disk, half a minute later. Read in between, the second would be missed.
    fn wait_for(&mut self, store: &Store, id: i64, file: &Identity) -> Result<bool> {
        let (mtime, now) = (file.mtime_ns.div_euclid(1_000_000_000), unix_now());
        if self.is_settled(mtime, now) {
            return Ok(false);
        }
        let wait = self
            .limits
            .settled
            .saturating_sub(Duration::from_secs((now - mtime) as u64));
        let tries = self.put_off.get(&id).map_or(0, |w| w.tries);
        let until = Instant::now() + wait.max(Duration::from_secs(1));
        self.put_off.insert(id, Wait { until, tries });
        store.queue_document(id)?;
        Ok(true)
    }

    /// Looks at entry `id`: whether it has to be read. If not, it is done with.
    fn look_at(&mut self, names: &Names<'_>, id: i64) -> Result<Option<UnderWay>> {
        self.stale = true;
        let store = names.store;
        let Some(path) = store.path_of(id, &mut HashMap::new())? else {
            store.unqueue_document(id)?;
            return Ok(None);
        };
        let name = path.file_name().unwrap_or_default().as_encoded_bytes();
        let (Some(group), Some(never)) = (group_of(&self.table, name), &self.never) else {
            store.delete_text(id)?;
            return Ok(None);
        };
        let may = names.rules.allows(&path) && never.file(&path).is_none();
        match look(store, id, &path, group, may)? {
            None => {
                if let Some(file) = Identity::of_file(&path) {
                    if self.wait_for(store, id, &file)? {
                        return Ok(None);
                    }
                }
                Ok(Some(UnderWay {
                    id,
                    path,
                    group,
                    stop: Arc::default(),
                }))
            }
            Some(Done::Later) => {
                self.put_off(store, id)?;
                Ok(None)
            }
            Some(_) => {
                store.unqueue_document(id)?;
                Ok(None)
            }
        }
    }

    fn send(&mut self, readers: &Readers, file: UnderWay) {
        let Some(never) = self.never.clone() else {
            return;
        };
        self.number += 1;
        readers.stop.replace(Arc::clone(&file.stop));
        let sent = readers.tasks.send(Task {
            number: self.number,
            path: file.path.clone(),
            group: file.group,
            never,
            stop: Arc::clone(&file.stop),
        });
        if sent.is_ok() {
            self.under_way = Some(file);
        }
    }

    /// The wait after no helper for such files could be started.
    fn none_for(&mut self, group: Group) -> &mut Option<Wait> {
        match group.kind() {
            Kind::Own => &mut self.no_helper,
            Kind::Pdf => &mut self.no_pdf_helper,
        }
    }

    /// What came of the file that was under way.
    fn answered(&mut self, names: &Names<'_>, file: UnderWay, read: io::Result<Option<Text>>) -> Result<()> {
        self.stale = true;
        let (store, id) = (names.store, file.id);
        let read = match read {
            Ok(read) => read,
            // No helper: none of the files for it can be read, and this one has nothing to do with it.
            Err(_) => {
                store.queue_document(id)?;
                if !file.stop.load(Ordering::Acquire) {
                    let none = self.none_for(file.group);
                    let tries = none.as_ref().map_or(0, |w| w.tries);
                    *none = Some(Wait::after(HELPER_FIRST, tries, HELPER_MOST));
                }
                return Ok(());
            }
        };
        if matches!(&read, Some(text) if text.outcome == Outcome::NotTried) {
            // Given up, because the user is back.
            return store.queue_document(id);
        }
        *self.none_for(file.group) = None;
        self.next_file = Instant::now() + self.limits.pause;
        if self.never.is_none() {
            // What may be read changed meanwhile, for this one perhaps. It is asked again first.
            return store.queue_document(id);
        }
        if let Some(text) = &read {
            // Changed after it was looked at.
            if self.wait_for(store, id, &text.identity)? {
                return Ok(());
            }
        }
        // It may be somewhere else by now, or not to be indexed any more. What its folder says is
        // asked again by `keep`.
        let path = store.path_of(id, &mut HashMap::new())?;
        let same = path.as_ref() == Some(&file.path) && names.rules.allows(&file.path);
        let done = match (read, &self.never) {
            (Some(text), Some(never)) if same => keep(store, never, id, &file.path, file.group, text)?,
            _ => Done::Later,
        };
        match done {
            Done::Later => return self.put_off(store, id),
            Done::Read { .. } => self.tally.read += 1,
            Done::Kept | Done::Skipped => self.tally.skipped += 1,
            Done::Failed => self.tally.failed += 1,
        }
        self.put_off
            .insert(id, Wait::after(self.limits.again, 0, self.limits.again));
        Ok(())
    }

    /// Leaves entry `id` in the queue, for later.
    fn put_off(&mut self, store: &Store, id: i64) -> Result<()> {
        const DAY: Duration = Duration::from_secs(24 * 3600);
        let tries = self.put_off.get(&id).map_or(0, |w| w.tries);
        self.put_off
            .insert(id, Wait::after(self.limits.later, tries, DAY));
        store.queue_document(id)
    }

    /// What it is doing, `paused` by the user or not.
    pub fn state(&self, paused: bool) -> (State, Reason) {
        let gone = |wait: &Option<Wait>| wait.as_ref().is_some_and(|w| w.tries >= HELPER_TRIES);
        let less = if self.private_home {
            Reason::PrivateHome
        } else if self.misses_pdf {
            Reason::NoPdf
        } else if gone(&self.no_pdf_helper) {
            Reason::NoPdfHelper
        } else {
            Reason::None
        };
        if paused {
            (State::Paused, less)
        } else if self.broken.is_some() {
            (State::Error, Reason::IndexError)
        } else if gone(&self.no_helper) {
            (State::Error, Reason::NoHelper)
        } else if self.is_busy() {
            (State::Reading, less)
        } else if self.full {
            (State::Full, less)
        } else if !self.done && (self.counts.waiting > 0 || self.changed) {
            (State::Waiting, less)
        } else {
            (State::Current, less)
        }
    }

    /// The index in numbers, and the bytes its file has in use: as they are once documents have
    /// been read, and a second old at most while they are, or while files change.
    /// [`Reading::count_in`] says when to ask again.
    pub fn numbers(&mut self, store: &Store) -> Result<(Counts, u64)> {
        if !store.has_content() {
            // Nothing can be counted until reading goes on, and then it is.
            (self.counts, self.size) = (Counts::default(), 0);
            (self.stale, self.outdated) = (false, false);
        } else if self.count_in().is_some_and(|wait| wait.is_zero()) {
            // An error isn't to be met again at once.
            (self.counted, self.uncounted) = (Some(Instant::now()), true);
            self.counts = store.content_counts()?;
            self.size = store.content_size()?;
            (self.stale, self.outdated, self.uncounted) = (false, false, false);
        }
        Ok((self.counts, self.size))
    }

    /// When the numbers can be counted again; None if they are right.
    pub fn count_in(&self) -> Option<Duration> {
        if self.stale && !self.is_busy() && !self.uncounted && !self.passing {
            return Some(Duration::ZERO);
        }
        let wait = |t: Instant| COUNT.saturating_sub(t.elapsed());
        (self.stale || self.outdated).then(|| self.counted.map_or(Duration::ZERO, wait))
    }

    /// What was read since this was last asked, once reading has come to an end; None before, and
    /// if nothing was.
    pub fn tally(&mut self) -> Option<Tally> {
        if self.is_busy() || self.tally == Tally::default() {
            return None;
        }
        Some(std::mem::take(&mut self.tally))
    }
}

impl Drop for Reading {
    /// Gives up the file under way.
    fn drop(&mut self) {
        self.stop();
    }
}

/// A number from which tasks are counted, another for each [`Reading`].
fn random_start() -> u64 {
    crate::store::random_nonzero().unsigned_abs() >> 8
}
