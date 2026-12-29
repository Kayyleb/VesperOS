//! daemon.rs
//!
//! `vesper-search daemon` (Linux): the file index's service on the session bus.
//!
//! Three threads. The bus thread (`bus`) answers KRunner and `org.vesper.Search1`, reads
//! signals and owns the policy. The writer thread (here) keeps the index current at
//! idle priority: inotify, the mount table, commands from the bus thread. The third opens
//! documents and waits for the helper that reads them (`reading`), if search inside documents
//! is on; the writer tells it which, and stores their text. The first two share
//! only atomics and two channels (a lock held by the idle-priority writer could stall
//! searches). Logs counts and timings only.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

use std::fs;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use crate::content;
use crate::extract::{HELLO_TIME, Kind, Worker};
use crate::inotify::Inotify;
use crate::live::{Engine, Gate, Notify, STEP};
use crate::mime::MimeTable;
use crate::never_read::{Choice, NeverRead};
use crate::policy::{Policy, with_real};
use crate::reading::{self, Names, Readers, Reading, Reason};
use crate::store::{self, Rewrite, Store};
use crate::text_search;

/// How long events wait before they are applied together.
const BATCH: Duration = Duration::from_secs(2);
/// Applied sooner when this many are queued.
const BATCH_EVENTS: usize = 4096;
/// How often to retry emptying the WAL after deletes when a reader blocked it.
const CHECKPOINT_RETRY: Duration = Duration::from_secs(30);
/// How long to wait before deleting the next few texts of deleted files.
const TEXTS_PAUSE: Duration = Duration::from_millis(10);
/// After the first half of a rename, how long to wait for the second.
const PAIR_WAIT: Duration = Duration::from_millis(10);
/// How often to try the writer lock again while another process holds it.
const LOCK_RETRY: Duration = Duration::from_secs(5);
/// How often remembered opens that faded out are deleted, besides at start and with
/// each new open.
const PRUNE_EVERY: Duration = Duration::from_secs(24 * 3600);

pub struct Options {
    pub db: PathBuf,
    pub policy: PathBuf,
    pub home: PathBuf,
    /// Reads documents with helpers of its own, not systemd's: for the tests, where there is no
    /// systemd to ask.
    pub own_helpers: bool,
    /// `/proc`, where a caller's control group is looked up; another in tests.
    pub proc: PathBuf,
}

pub fn run(opts: &Options) -> Result<(), String> {
    // Before any thread: setlocale isn't thread-safe, and blocked signals are inherited.
    crate::i18n::init();
    let signals = signal_fd().map_err(|e| format!("can't set up signals: {e}"))?;
    crate::bus::serve(opts, signals)
}

/// The writer's state, as `Status` reports it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum State {
    Starting = 0,
    /// Another process holds the writer lock (`vesper-search index`).
    Busy,
    Indexing,
    /// Walks are queued but wait for AC power and idle.
    Waiting,
    Current,
    Paused,
}

impl State {
    pub fn name(self) -> &'static str {
        match self {
            State::Starting => "starting",
            State::Busy => "busy",
            State::Indexing => "indexing",
            State::Waiting => "waiting",
            State::Current => "current",
            State::Paused => "paused",
        }
    }

    fn from(n: u8) -> State {
        [
            State::Starting,
            State::Busy,
            State::Indexing,
            State::Waiting,
            State::Current,
            State::Paused,
        ]
        .get(n as usize)
        .copied()
        .unwrap_or(State::Starting)
    }
}

/// What the writer publishes for the bus thread, without locks.
#[derive(Default)]
pub struct Counters {
    state: AtomicU8,
    pub walks: AtomicU64,
    pub unwatched: AtomicU64,
    pub unreadable: AtomicU64,
    pub overflows: AtomicU64,
    /// Non-zero while the index is open and a reader may be opened beside it: which
    /// time it was opened, never the same twice in the daemon's life.
    pub epoch: AtomicU64,
    opened: AtomicU64,
    /// On AC power, as UPower says; false when it doesn't say (counts as battery).
    pub on_ac: AtomicBool,
    /// The user is away: no input for a while, or the screen is locked.
    pub idle: AtomicBool,
    /// Bumped by the bus thread each time opens are forgotten (`ForgetOpens`, or
    /// remembering turned off): an open counted before then is dropped, however late
    /// it reaches the writer.
    pub opens_epoch: AtomicU64,
    /// Search inside documents: `reading::State` and `reading::Reason` as numbers, the files with
    /// a text, those the helper broke on, those waiting, those that can't be found by their text
    /// with a reason to tell, and the bytes of the index in use.
    pub content: AtomicU8,
    pub content_reason: AtomicU8,
    pub content_docs: AtomicU64,
    pub content_failed: AtomicU64,
    pub content_pending: AtomicU64,
    pub content_unread: AtomicU64,
    pub content_bytes: AtomicU64,
}

/// Rescans and recoveries run on AC power with the session idle (set by the bus
/// thread from UPower, the compositor and the screen locker).
struct Conditions(Arc<Counters>);

impl Gate for Conditions {
    fn may_recover(&self) -> bool {
        self.0.on_ac.load(Ordering::Acquire) && self.0.idle.load(Ordering::Acquire)
    }
}

impl Counters {
    pub fn state(&self) -> State {
        State::from(self.state.load(Ordering::Acquire))
    }

    fn set_state(&self, s: State) {
        self.state.store(s as u8, Ordering::Release);
    }

    /// No index is open, so the last one's numbers and state say nothing: until a writer
    /// publishes its own, `Status` reports "starting" (or that search is off) and zeroes.
    pub fn reset(&self) {
        self.set_state(State::Starting);
        for n in [&self.walks, &self.unwatched, &self.unreadable, &self.overflows] {
            n.store(0, Ordering::Relaxed);
        }
        self.set_content(reading::State::Off, Reason::None, content::Counts::default(), 0);
    }

    fn set_content(&self, state: reading::State, reason: Reason, counts: content::Counts, size: u64) {
        self.content_docs.store(counts.texts, Ordering::Relaxed);
        self.content_failed.store(counts.failed, Ordering::Relaxed);
        self.content_pending.store(counts.waiting, Ordering::Relaxed);
        self.content_unread.store(counts.unread, Ordering::Relaxed);
        self.content_bytes.store(size, Ordering::Relaxed);
        self.content_reason.store(reason as u8, Ordering::Relaxed);
        // Last: with "current" the numbers are the last ones.
        self.content.store(state as u8, Ordering::Release);
    }
}

/// From the bus thread to the writer.
pub enum Cmd {
    /// A new policy (resolved paths), whole.
    Policy(Policy),
    Pause,
    Resume,
    Reindex,
    /// Read the documents that wait at once, whether or not the user is away (but on AC power).
    ReadContent,
    /// Search turned off: delete the index and end. Sent after the reader is dropped.
    Off,
    /// The daemon is stopping. Sent after the reader is dropped.
    Stop,
    /// The answer to `Note::DropReader`.
    ReaderDropped,
    /// Power or idle changed (`Counters`): whether walks may run is checked again.
    Conditions,
    /// A file was opened from search (systemd accepted the unit): count it if
    /// remembering is on, the index is still `incarnation`, and no forget came since
    /// `epoch` (`Counters::opens_epoch`).
    Opened {
        incarnation: i64,
        row: i64,
        epoch: u64,
    },
    /// Delete every remembered open; answered with `Note::Forgot`, an error if a reader
    /// kept the WAL from being emptied (the writer retries that; the call can be
    /// repeated). Sent too when remembering is turned off, so a clear queued while the
    /// writer waits survives later policies.
    ForgetOpens,
    /// Delete the text of documents, answered with `Note::TextsDeleted`. Sent after the policy that
    /// turns them off. If a later one has turned them on by then, they are read anew.
    DeleteTexts,
}

/// From the writer to the bus thread.
pub enum Note {
    /// The index is about to be closed or deleted: drop the reader, then answer
    /// `Cmd::ReaderDropped`.
    DropReader,
    /// The index is open (`Counters::epoch` says which time).
    Ready,
    /// After `Cmd::Off`: the index is deleted (or why not). The writer has ended.
    Deleted(Result<(), String>),
    /// The folders that have no watch, by row id.
    Unwatched(Vec<i64>),
    /// After `Cmd::ForgetOpens`: the opens are deleted (or why not).
    Forgot(Result<(), String>),
    /// After `Cmd::DeleteTexts`: the text index is deleted (or why not).
    TextsDeleted(Result<(), String>),
    /// No helper that reads documents answers: have systemd listen for them.
    NeedHelpers,
    /// The writer can't go on.
    Fatal(String),
}

/// A counter descriptor that wakes a `poll` in another thread.
pub struct EventFd(OwnedFd);

impl EventFd {
    pub fn new() -> io::Result<EventFd> {
        // SAFETY: creates a new descriptor, owned below.
        let fd = unsafe { libc::eventfd(0, libc::EFD_CLOEXEC | libc::EFD_NONBLOCK) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: fd is a new descriptor no one else owns.
        Ok(EventFd(unsafe { OwnedFd::from_raw_fd(fd) }))
    }

    pub fn wake(&self) {
        let one: u64 = 1;
        // SAFETY: writes 8 bytes from a valid u64 to our descriptor.
        unsafe { libc::write(self.0.as_raw_fd(), (&one as *const u64).cast(), 8) };
    }

    pub fn drain(&self) {
        let mut n: u64 = 0;
        // SAFETY: reads 8 bytes into a valid u64; non-blocking.
        unsafe { libc::read(self.0.as_raw_fd(), (&mut n as *mut u64).cast(), 8) };
    }

    /// Whether a wake hasn't been drained yet.
    pub fn waits(&self) -> bool {
        let mut fd = [poll_fd(self.raw(), libc::POLLIN)];
        // SAFETY: a valid array of one pollfd; doesn't wait.
        unsafe { libc::poll(fd.as_mut_ptr(), 1, 0) > 0 }
    }

    pub fn raw(&self) -> RawFd {
        self.0.as_raw_fd()
    }
}

/// The bus thread's handle on a running writer.
pub struct Writer {
    tx: Sender<Cmd>,
    wake: Arc<EventFd>,
    join: Option<JoinHandle<()>>,
}

impl Writer {
    pub fn send(&self, cmd: Cmd) {
        let _ = self.tx.send(cmd);
        self.wake.wake();
    }

    /// Waits for the writer to end (after `Stop`, or once it said `Deleted`).
    pub fn join(mut self) {
        if let Some(j) = self.join.take() {
            let _ = j.join();
        }
    }
}

/// What the writer needs, fixed for its life.
#[derive(Clone)]
pub struct WriterSetup {
    pub db: PathBuf,
    /// The file types kinds are stored with (the runner's table).
    pub mime: Arc<MimeTable>,
    pub private: Vec<PathBuf>,
    pub counters: Arc<Counters>,
    pub notes: Sender<Note>,
    pub bus_wake: Arc<EventFd>,
    pub helpers: HelpersFrom,
    /// Lets the search thread at the text index.
    pub gate: Arc<text_search::Gate>,
}

/// Who starts the helpers that read documents.
#[derive(Clone)]
pub enum HelpersFrom {
    /// systemd, when their sockets in this folder are connected to.
    Units(PathBuf),
    /// This program itself, as the command line does.
    Here,
}

impl HelpersFrom {
    /// systemd's, whose sockets are in the user's runtime folder.
    pub fn units() -> HelpersFrom {
        let runtime = std::env::var_os("XDG_RUNTIME_DIR").unwrap_or_default();
        HelpersFrom::Units(runtime.into())
    }

    fn start(&self, kind: Kind) -> io::Result<Worker> {
        match self {
            HelpersFrom::Units(folder) => {
                Worker::connect(&folder.join(crate::extract_unit::socket(kind)), kind, HELLO_TIME)
            }
            HelpersFrom::Here => Worker::spawn(&std::env::current_exe()?, kind),
        }
    }
}

/// Starts a writer for `policy` (resolved paths).
pub fn spawn_writer(setup: WriterSetup, policy: Policy) -> io::Result<Writer> {
    let (tx, rx) = std::sync::mpsc::channel();
    let wake = Arc::new(EventFd::new()?);
    let their_wake = Arc::clone(&wake);
    // Here, not in the thread: at idle priority it may not run for a while, and until then
    // `Status` would report the last writer's state ("current" with no index open).
    setup.counters.reset();
    // Here too: started by the writer, it would get its priority.
    let (helpers, notes, bus_wake) = (
        setup.helpers.clone(),
        setup.notes.clone(),
        Arc::clone(&setup.bus_wake),
    );
    let start = move |kind| {
        helpers.start(kind).inspect_err(|_| {
            let _ = notes.send(Note::NeedHelpers);
            bus_wake.wake();
        })
    };
    let answer_wake = Arc::clone(&wake);
    let readers = Readers::start(start, move || answer_wake.wake())?;
    let join = std::thread::Builder::new()
        .name("vesper-search writer".into())
        .spawn(move || {
            lower_priority();
            let notes = setup.notes.clone();
            let bus_wake = Arc::clone(&setup.bus_wake);
            let mut w = WriterThread {
                setup,
                rx,
                wake: their_wake,
                readers,
                deferred: Vec::new(),
                paused: false,
                choice: Arc::default(),
            };
            if let Err(e) = w.run(policy) {
                let _ = notes.send(Note::Fatal(e));
                bus_wake.wake();
            }
        })?;
    Ok(Writer {
        tx,
        wake,
        join: Some(join),
    })
}

/// How a session with an open index ended.
enum Ended {
    Stop,
    Off,
    /// The index file or its folder went away: start again.
    Gone,
}

struct WriterThread {
    setup: WriterSetup,
    rx: Receiver<Cmd>,
    wake: Arc<EventFd>,
    readers: Readers,
    /// Commands that came while waiting for something else.
    deferred: Vec<Cmd>,
    /// Paused by the user: kept when the index is built again.
    paused: bool,
    /// What the user chose to have read, for whoever asks what may be.
    choice: Arc<Mutex<Choice>>,
}

impl WriterThread {
    /// What is never read, as it is now.
    fn never(&self) -> impl Fn() -> io::Result<NeverRead> + 'static {
        let (choice, table) = (Arc::clone(&self.choice), Arc::clone(&self.setup.mime));
        move || {
            let choice = choice.lock().unwrap_or_else(|e| e.into_inner());
            Ok(NeverRead::system()?.with(&choice, &table))
        }
    }

    fn set_choice(&self, policy: &Policy) {
        *self.choice.lock().unwrap_or_else(|e| e.into_inner()) = policy.choice();
    }

    fn note(&self, n: Note) {
        let _ = self.setup.notes.send(n);
        self.setup.bus_wake.wake();
    }

    fn run(&mut self, mut policy: Policy) -> Result<(), String> {
        let db = self.setup.db.clone();
        loop {
            self.setup.counters.set_state(State::Starting);
            if let Some(dir) = db.parent() {
                if !dir.exists() {
                    fs::create_dir_all(dir).map_err(|e| format!("can't make the index folder: {e}"))?;
                    fs::set_permissions(dir, std::os::unix::fs::PermissionsExt::from_mode(0o700))
                        .map_err(|e| e.to_string())?;
                }
            }
            let Some(lock) = self.lock(&mut policy)? else {
                return Ok(());
            };
            // Before opening: a removal or replacement from here on is seen.
            let index_watch =
                IndexWatch::new(&db).map_err(|e| format!("can't watch the index folder: {e}"))?;
            // A link on the way to the index was changed since it was locked: what is there
            // now is another process's, perhaps. Lock that.
            if !store::is_in(&db, &lock) {
                continue;
            }
            // Its name there: the path itself may be a link by now, to one of another name.
            let name = store::follow_link(&db)
                .map_err(|e| e.private())?
                .file_name()
                .unwrap_or_default()
                .to_owned();
            store::remove_orphans_in(&lock, &name).map_err(|e| e.private())?;
            let store = Store::open_with(&db, Arc::clone(&self.setup.mime)).map_err(|e| e.private())?;
            match self.session(store, &index_watch, &mut policy)? {
                Ended::Stop => return Ok(()),
                Ended::Off => {
                    // Side files too, even without a main file: a WAL left alone holds
                    // names and opens. The text first, as `delete_index_now` does.
                    let mut r = crate::delete_texts_in(&lock, &name, &db)
                        .and_then(|()| store::delete_index_in(&lock, &name, store::APPLICATION_ID))
                        .and_then(|()| store::remove_orphans_in(&lock, &name));
                    let moved = !store::is_in(&db, &lock);
                    drop(lock);
                    if moved {
                        // Another folder is at the path now: no index there either, once
                        // that one is locked.
                        // Whatever happened to the first.
                        r = r.and(crate::delete_index_now(&db));
                    }
                    self.note(Note::Deleted(r.map_err(|e| e.private())));
                    return Ok(());
                }
                Ended::Gone => {
                    eprintln!("vesper-search: the index was removed; building it again");
                    // A file renamed over the index is discarded too: SQLite leaves the
                    // old index's WAL when its file has moved, and that WAL would join
                    // whatever is at the name now. The index is rebuilt from the disk.
                    // All in the folder that is locked. If the path leads elsewhere now, an
                    // index left in the old one stays: its folder was moved, or a link was.
                    let r = if store::is_in(&db, &lock) {
                        store::delete_index_in(&lock, &name, store::APPLICATION_ID)
                    } else {
                        Ok(())
                    };
                    if let Err(e) = r.and_then(|()| store::remove_orphans_in(&lock, &name)) {
                        eprintln!("vesper-search: can't clear the index: {}", e.private());
                    }
                    drop(lock);
                }
            }
        }
    }

    /// Takes the writer lock, retrying while another process holds it. None if told
    /// to stop (or turned off) meanwhile.
    fn lock(&mut self, policy: &mut Policy) -> Result<Option<store::WriterLock>, String> {
        loop {
            match store::lock_writer(&self.setup.db) {
                Ok(l) => return Ok(Some(l)),
                Err(store::Error::InUse) => {}
                Err(e) => return Err(e.private()),
            }
            self.setup.counters.set_state(State::Busy);
            // The other process may have it for long, so nobody waits for that. The texts go once
            // it is done, if the policy still says so. A policy that came before is taken now, or
            // it would undo a newer one that comes meanwhile.
            for cmd in std::mem::take(&mut self.deferred) {
                match cmd {
                    Cmd::DeleteTexts => self.cant_delete_texts("the index is in use".into()),
                    Cmd::Policy(p) => *policy = p,
                    Cmd::Pause => self.paused = true,
                    Cmd::Resume => self.paused = false,
                    other => self.deferred.push(other),
                }
            }
            let until = Instant::now() + LOCK_RETRY;
            while let Some(left) = until.checked_duration_since(Instant::now()) {
                match self.rx.recv_timeout(left) {
                    Ok(Cmd::Stop) => return Ok(None),
                    Ok(Cmd::Off) => {
                        // Nothing open here; the other process holds the index.
                        self.note(Note::Deleted(Err("the index is in use".into())));
                        return Ok(None);
                    }
                    Ok(Cmd::Policy(p)) => *policy = p,
                    Ok(Cmd::Pause) => self.paused = true,
                    Ok(Cmd::Resume) => self.paused = false,
                    Ok(Cmd::ReaderDropped) => {}
                    Ok(other) => self.deferred.push(other),
                    Err(RecvTimeoutError::Timeout) => break,
                    Err(RecvTimeoutError::Disconnected) => return Ok(None),
                }
            }
        }
    }

    /// Clears the epoch and waits until the bus thread has dropped its reader. A
    /// `Stop` or `Off` also ends the wait: the bus thread drops its reader before
    /// sending either.
    fn release_reader(&mut self) -> Option<Cmd> {
        // First: "current" must mean that searches have an index to read.
        self.setup.counters.reset();
        self.setup.counters.epoch.store(0, Ordering::Release);
        self.note(Note::DropReader);
        loop {
            match self.rx.recv() {
                Ok(Cmd::ReaderDropped) => return None,
                Ok(c @ (Cmd::Stop | Cmd::Off)) => return Some(c),
                Ok(Cmd::Policy(p)) => self.deferred.push(Cmd::Policy(p)),
                Ok(other) => self.deferred.push(other),
                Err(_) => return Some(Cmd::Stop),
            }
        }
    }

    fn session(
        &mut self,
        store: Store,
        index_watch: &IndexWatch,
        policy: &mut Policy,
    ) -> Result<Ended, String> {
        // The descriptor that signals mount changes is opened before the table is read,
        // so a mount made in between is either in the table or signalled.
        let mounts =
            fs::File::open("/proc/self/mountinfo").map_err(|e| format!("can't read the mount table: {e}"))?;
        let mut mountinfo =
            fs::read("/proc/self/mountinfo").map_err(|e| format!("can't read the mount table: {e}"))?;
        // Policies and pauses that came while waiting, in the order they came, before
        // the engine starts from them.
        for cmd in std::mem::take(&mut self.deferred) {
            match cmd {
                Cmd::Policy(p) => *policy = p,
                Cmd::Pause => self.paused = true,
                Cmd::Resume => self.paused = false,
                other => self.deferred.push(other),
            }
        }
        let inotify = Inotify::new().map_err(|e| format!("can't start inotify: {e}"))?;
        let started = Instant::now();
        let mut engine = Engine::start(store, policy, inotify, &mountinfo, &self.setup.private)
            .map_err(|e| e.private())?;
        engine.store.let_in(Arc::clone(&self.setup.gate));
        engine.paused = self.paused;
        // Changes made while the daemon wasn't running, found when on AC and idle.
        engine.routine_reconcile().map_err(|e| e.private())?;
        // Off means none kept, even if the setting was turned off while no writer ran;
        // on, the ones that faded out go.
        if !policy.remember_opens {
            forget_opens(&mut engine).map_err(|e| e.private())?;
        }
        prune_opens(&mut engine).map_err(|e| e.private())?;
        let mut pruned = Instant::now();
        eprintln!(
            "vesper-search: started in {} ms, {} folders watched, {} walks queued",
            started.elapsed().as_millis(),
            engine.notify.watches(),
            engine.walks_queued()
        );
        let c = &self.setup.counters;
        c.epoch
            .store(c.opened.fetch_add(1, Ordering::AcqRel) + 1, Ordering::Release);
        self.note(Note::Ready);
        let gate = Conditions(Arc::clone(&self.setup.counters));
        // Now that names can be searched.
        self.set_choice(policy);
        engine.follow_texts(self.never());
        let mut reading = self.reading(&mut engine, policy);
        // At once: texts are checked at each start.
        let mut read_in = Some(Duration::ZERO);
        let mut first_pending: Option<Instant> = None;
        let mut walks_logged = 0;
        let mut unwatched_sent: Option<Vec<i64>> = None;
        let ended = loop {
            let mut end = None;
            for cmd in std::mem::take(&mut self.deferred) {
                if end.is_none() {
                    end = self.command(cmd, &mut engine, policy, &mountinfo, &mut reading)?;
                }
            }
            if let Some(e) = end {
                break e;
            }
            self.publish(&engine, &gate, &mut unwatched_sent);
            self.publish_content(&engine, reading.as_mut());
            let timeout = if engine.has_work(&gate) {
                0
            } else if let Some(t) = first_pending {
                BATCH.saturating_sub(t.elapsed()).as_millis() as i32
            } else if engine.needs_checkpoint {
                CHECKPOINT_RETRY.as_millis() as i32
            } else {
                -1
            };
            // A retry waiting for its time, and the next pruning of faded opens.
            let prune_in = PRUNE_EVERY.saturating_sub(pruned.elapsed());
            let wait = engine.next_retry(&gate).map_or(prune_in, |d| d.min(prune_in));
            // And the next part of cleaning the index.
            let clean_in = engine
                .clean_in(&gate, store::unix_now())
                .map_err(|e| e.private())?;
            // Not while documents are read: each one that is done would end the long part.
            let busy = reading.as_ref().is_some_and(Reading::is_busy);
            let wait = clean_in.filter(|_| !busy).map_or(wait, |d| d.min(wait));
            // And the next document.
            let wait = read_in.map_or(wait, |d: Duration| d.min(wait));
            let wait = if engine.may_clean_texts(&gate, store::unix_now(), busy) {
                Duration::ZERO
            } else {
                wait
            };
            // And the documents' numbers for the status.
            let count_in = reading.as_ref().and_then(Reading::count_in);
            let wait = count_in.map_or(wait, |d| d.min(wait));
            // And the next few texts of deleted files.
            let wait = if engine.needs_checkpoint && engine.store.owes_texts() {
                TEXTS_PAUSE.min(wait)
            } else {
                wait
            };
            let timeout = {
                let ms = wait.as_millis().min(i32::MAX as u128) as i32;
                if timeout < 0 { ms } else { timeout.min(ms) }
            };
            let mut fds = [
                poll_fd(engine.notify.raw_fd(), libc::POLLIN),
                poll_fd(mounts.as_raw_fd(), libc::POLLPRI),
                poll_fd(self.wake.raw(), libc::POLLIN),
                poll_fd(index_watch.raw(), libc::POLLIN),
            ];
            // SAFETY: fds is a valid array of pollfd for its length.
            let n = unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, timeout) };
            if n < 0 && io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
                return Err(format!("poll: {}", io::Error::last_os_error()));
            }
            if fds[3].revents != 0 && index_watch.gone() {
                break Ended::Gone;
            }
            if fds[2].revents != 0 {
                self.wake.drain();
                while let Ok(cmd) = self.rx.try_recv() {
                    if end.is_none() {
                        end = self.command(cmd, &mut engine, policy, &mountinfo, &mut reading)?;
                    } else {
                        self.deferred.push(cmd);
                    }
                }
                if let Some(e) = end {
                    break e;
                }
            }
            if fds[0].revents != 0 {
                let events = engine.notify.read();
                engine.queue(events);
                if engine.awaits_pair() {
                    let mut one = [poll_fd(engine.notify.raw_fd(), libc::POLLIN)];
                    // SAFETY: as above.
                    unsafe { libc::poll(one.as_mut_ptr(), 1, PAIR_WAIT.as_millis() as i32) };
                    let more = engine.notify.read();
                    engine.queue(more);
                }
                if engine.pending() > 0 && first_pending.is_none() {
                    first_pending = Some(Instant::now());
                }
            }
            if fds[1].revents & (libc::POLLPRI | libc::POLLERR) != 0 {
                // New rules first, so queued events under a new Vault mount are skipped.
                mountinfo = fs::read("/proc/self/mountinfo").map_err(|e| e.to_string())?;
                engine
                    .mounts_changed(&mountinfo, policy)
                    .map_err(|e| e.private())?;
            }
            engine.flush_deleted().map_err(|e| e.private())?;
            if pruned.elapsed() >= PRUNE_EVERY {
                prune_opens(&mut engine).map_err(|e| e.private())?;
                pruned = Instant::now();
            }
            let due = first_pending.is_some_and(|t| t.elapsed() >= BATCH)
                || engine.pending() >= BATCH_EVENTS
                || (engine.pending() > 0 && engine.has_work(&gate));
            if due {
                engine.apply().map_err(|e| e.private())?;
                first_pending = None;
            }
            if engine.has_work(&gate) {
                engine.step(&gate, STEP).map_err(|e| e.private())?;
                if engine.status.walks_done != walks_logged && engine.walks_pending() == 0 {
                    walks_logged = engine.status.walks_done;
                    eprintln!(
                        "vesper-search: index current: {} unreadable, {} folders not watched",
                        engine.status.errors,
                        engine.unwatched.len()
                    );
                }
            }
            // Files whose texts may have to go, before anything else is read.
            let settle_in = engine.settle();
            texts_broke(&mut engine, &mut reading);
            if reading.is_none() {
                self.readers.forget();
            }
            // One part each time round, so events, commands and the end of idle are seen
            // between them.
            read_in = reading.as_mut().and_then(|r| self.read(r, &mut engine, &gate));
            // It may have attached the texts just now, or given them their new ids: all are to be
            // looked at then, and on battery nothing else would come round for that.
            let settle_in = settle_in.or_else(|| engine.settle());
            read_in = [read_in, settle_in].into_iter().flatten().min();
            let busy = reading.as_ref().is_some_and(Reading::is_busy);
            let now = store::unix_now();
            if engine.may_clean_texts(&gate, now, busy) && engine.clean_texts(now) {
                eprintln!("vesper-search: cleaned the text index of deleted words");
                // There is space again: for the next document, or to give back to the disk.
                read_in = Some(Duration::ZERO);
            }
            texts_broke(&mut engine, &mut reading);
            if !busy && engine.clean_in(&gate, now).map_err(|e| e.private())? == Some(Duration::ZERO) {
                // The long part stops when the user is back, on battery, or any command waits
                // (stopping, turning search off).
                let (gate, wake) = (Conditions(Arc::clone(&gate.0)), Arc::clone(&self.wake));
                match engine.clean(now, move || !gate.may_recover() || wake.waits()) {
                    Ok(None) => {}
                    Ok(Some(Rewrite::Done)) => {
                        eprintln!("vesper-search: cleaned the index of deleted names")
                    }
                    Ok(Some(Rewrite::Stopped)) => {
                        eprintln!("vesper-search: cleaning the index was stopped")
                    }
                    Ok(Some(Rewrite::NoSpace)) => {
                        eprintln!("vesper-search: not enough disk space to clean the index")
                    }
                    Err(e) => eprintln!("vesper-search: can't clean the index: {}", e.private()),
                }
            }
        };
        match ended {
            Ended::Stop => {
                engine.apply().map_err(|e| e.private())?;
                // What is left is looked at after the next start.
                engine.settle();
                if engine.store.owes_texts() {
                    // Then `checkpoint` tries only once to take deleted names off the disk.
                    engine.store.checkpoint_names().map_err(|e| e.private())?;
                }
                // An error of the text index is none of the names': those are safe.
                engine.needs_checkpoint = true;
                engine.flush_deleted().map_err(|e| e.private())?;
                if let Some(e) = engine.take_texts_error() {
                    eprintln!("vesper-search: the text index: {}", e.private());
                }
                self.setup.counters.epoch.store(0, Ordering::Release);
                drop(engine);
                eprintln!("vesper-search: stopped");
                Ok(Ended::Stop)
            }
            Ended::Off => {
                // The bus thread dropped its reader before sending Off.
                self.setup.counters.epoch.store(0, Ordering::Release);
                drop(engine);
                Ok(Ended::Off)
            }
            Ended::Gone => {
                let next = self.release_reader();
                drop(engine);
                match next {
                    Some(Cmd::Stop) => Ok(Ended::Stop),
                    Some(_) => Ok(Ended::Off),
                    None => Ok(Ended::Gone),
                }
            }
        }
    }

    /// Applies one command. Some if the session ends.
    fn command(
        &mut self,
        cmd: Cmd,
        engine: &mut Engine<Inotify>,
        policy: &mut Policy,
        mountinfo: &[u8],
        reading: &mut Option<Reading>,
    ) -> Result<Option<Ended>, String> {
        match cmd {
            Cmd::Policy(p) => {
                engine.set_policy(&p, mountinfo).map_err(|e| e.private())?;
                let switched = p.content != policy.content;
                let chosen = p.choice() != policy.choice();
                *policy = p;
                if chosen {
                    self.set_choice(policy);
                    if let Err(e) = engine.never_changed() {
                        eprintln!("vesper-search: the text index: {}", e.private());
                    }
                    if let Some(r) = reading {
                        r.never_changed();
                    }
                }
                if switched {
                    *reading = self.reading(engine, policy);
                } else if let Some(r) = reading {
                    r.limits.size = policy.content_max_bytes();
                }
            }
            Cmd::ReadContent => {
                if let Some(r) = reading {
                    // With what happened up to now: a file made just before is meant too.
                    let events = engine.notify.read();
                    engine.queue(events);
                    engine.apply().map_err(|e| e.private())?;
                    r.read_now();
                }
            }
            Cmd::Opened {
                incarnation,
                row,
                epoch,
            } => {
                let current = self.setup.counters.opens_epoch.load(Ordering::Acquire);
                if policy.remember_opens
                    && epoch == current
                    && engine.store.incarnation().map_err(|e| e.private())? == incarnation
                {
                    engine
                        .store
                        .record_open(row, store::unix_now())
                        .map_err(|e| e.private())?;
                    if engine.store.take_deleted() {
                        engine.needs_checkpoint = true;
                    }
                }
            }
            Cmd::ForgetOpens => {
                let result = match forget_opens(engine) {
                    Ok(true) => Ok(()),
                    Ok(false) => Err("the index is busy; try again shortly".to_string()),
                    Err(e) => Err(e.private()),
                };
                self.note(Note::Forgot(result));
            }
            Cmd::DeleteTexts => {
                // Gives up the file that is being read.
                *reading = None;
                match self.delete_texts(engine) {
                    Ok(()) => self.note(Note::TextsDeleted(Ok(()))),
                    Err(e) => self.cant_delete_texts(e.private()),
                }
                if policy.content {
                    *reading = self.reading(engine, policy);
                }
            }
            Cmd::Pause => {
                engine.paused = true;
                self.paused = true;
            }
            Cmd::Resume => {
                engine.paused = false;
                self.paused = false;
            }
            Cmd::Reindex => engine.reindex().map_err(|e| e.private())?,
            Cmd::Off => return Ok(Some(Ended::Off)),
            Cmd::Stop => return Ok(Some(Ended::Stop)),
            Cmd::ReaderDropped | Cmd::Conditions => {}
        }
        Ok(None)
    }

    /// What reads documents, if the policy says that they are read. The text index is opened or
    /// made; if they aren't, it is deleted. No error here stops the names.
    fn reading(&self, engine: &mut Engine<Inotify>, policy: &Policy) -> Option<Reading> {
        let said = |e: store::Error, what: &str| eprintln!("vesper-search: {what}: {}", e.private());
        let c = &self.setup.counters;
        c.set_content(reading::State::Off, Reason::None, content::Counts::default(), 0);
        let path = match content::path_beside(&self.setup.db) {
            Ok(path) => path,
            Err(e) => {
                said(e, "no place for the text index");
                return None;
            }
        };
        if !policy.content {
            if let Err(e) = self.delete_texts(engine) {
                said(e, "can't delete the text index");
            }
            return None;
        }
        // A WAL without its index would keep a new one from being made.
        let attached =
            store::remove_orphan_side_files(&path).and_then(|()| engine.store.attach_content(&path));
        // Texts whose files went while it was closed.
        engine.needs_checkpoint |= engine.store.take_deleted() || engine.store.owes_texts();
        match attached {
            Ok(()) => {
                let mut reading = Reading::new(path, Arc::clone(&self.setup.mime), self.never());
                reading.limits.size = policy.content_max_bytes();
                Some(reading)
            }
            Err(e) => {
                said(e, "can't open the text index");
                c.set_content(
                    reading::State::Error,
                    Reason::NoIndex,
                    content::Counts::default(),
                    0,
                );
                None
            }
        }
    }

    /// Closes the text index and deletes it. What the status says follows from how that went.
    fn delete_texts(&self, engine: &mut Engine<Inotify>) -> store::Result<()> {
        let deleted = engine
            .store
            .detach_content()
            .and_then(|()| content::delete_if_ours(&content::path_beside(&self.setup.db)?));
        self.say_texts_deleted(deleted.is_ok());
        deleted
    }

    fn say_texts_deleted(&self, deleted: bool) {
        let (state, reason) = if deleted {
            (reading::State::Off, Reason::None)
        } else {
            (reading::State::Error, Reason::NotDeleted)
        };
        let none = content::Counts::default();
        self.setup.counters.set_content(state, reason, none, 0);
    }

    fn cant_delete_texts(&self, why: String) {
        self.say_texts_deleted(false);
        self.note(Note::TextsDeleted(Err(why)));
    }

    /// One step of reading documents, after the names' own work: when the next is due.
    fn read(
        &self,
        reading: &mut Reading,
        engine: &mut Engine<Inotify>,
        gate: &Conditions,
    ) -> Option<Duration> {
        let power = gate.0.on_ac.load(Ordering::Acquire);
        let may = power
            && (reading.is_asked() || gate.may_recover())
            && !engine.paused
            && !engine.has_work(gate)
            && !engine.must_clean_texts(store::unix_now())
            // Until then most files have no row, or another one than they will have.
            && engine.store.indexed().unwrap_or(false);
        let names = Names {
            store: &engine.store,
            rules: engine.rules(),
            changes: engine.changes(),
        };
        let next = reading.step(&names, &self.readers, may);
        if let Some(t) = reading.tally() {
            eprintln!(
                "vesper-search: read {} documents, {} skipped, {} failed",
                t.read, t.skipped, t.failed
            );
        }
        // A text that was replaced is in the WAL.
        let owes = engine.store.owes_texts();
        let gone = engine.store.take_deleted();
        engine.needs_checkpoint |= gone || owes;
        // The WAL is emptied at once, not when a retry is due: until then the file is as large as
        // before. Texts that are owed go a few at a time, with a pause.
        if gone && !owes { Some(Duration::ZERO) } else { next }
    }

    fn publish_content(&self, engine: &Engine<Inotify>, reading: Option<&mut Reading>) {
        let Some(reading) = reading else {
            return;
        };
        let (counts, size) = reading.numbers(&engine.store).unwrap_or_else(|e| {
            reading.broke(&engine.store, &e);
            Default::default()
        });
        let (state, reason) = reading.state(engine.paused);
        self.setup.counters.set_content(state, reason, counts, size);
    }

    fn publish(&self, engine: &Engine<Inotify>, gate: &Conditions, sent: &mut Option<Vec<i64>>) {
        let c = &self.setup.counters;
        let state = if engine.paused {
            State::Paused
        } else if engine.has_work(gate) {
            State::Indexing
        } else if engine.waits_for_gate() {
            State::Waiting
        } else {
            State::Current
        };
        c.set_state(state);
        c.walks.store(engine.walks_pending() as u64, Ordering::Relaxed);
        c.unwatched
            .store(engine.unwatched.len() as u64, Ordering::Relaxed);
        c.unreadable.store(engine.status.errors, Ordering::Relaxed);
        c.overflows.store(engine.status.overflows, Ordering::Relaxed);
        let now: Vec<i64> = engine.unwatched.iter().copied().collect();
        if sent.as_ref() != Some(&now) {
            *sent = Some(now.clone());
            self.note(Note::Unwatched(now));
        }
    }
}

/// Deletes every remembered open and checkpoints at once, so the WAL keeps no copy.
/// False if a reader kept the checkpoint from finishing: the writer retries it later.
/// The checkpoint runs even when no row was deleted: an earlier delete (an offline
/// `forget-opens` whose checkpoint a reader blocked) may still be in the WAL.
fn forget_opens(engine: &mut Engine<Inotify>) -> crate::store::Result<bool> {
    engine.store.forget_opens()?;
    engine.store.take_deleted();
    // The names index's alone holds opens: texts still to be deleted don't matter here.
    let done = engine.store.checkpoint_names()?;
    engine.needs_checkpoint = !done || engine.store.has_content();
    Ok(done)
}

/// Tells `reading` of an error for which the engine closed the text index, if there was one.
fn texts_broke(engine: &mut Engine<Inotify>, reading: &mut Option<Reading>) {
    if let Some(e) = engine.take_texts_error() {
        match reading {
            Some(r) => r.broke(&engine.store, &e),
            None => eprintln!("vesper-search: the text index: {}", e.private()),
        }
    }
}

/// Deletes the remembered opens that faded out (and any past the cap), then checkpoints.
fn prune_opens(engine: &mut Engine<Inotify>) -> crate::store::Result<()> {
    if engine.store.prune_opens(store::unix_now())? > 0 {
        engine.store.take_deleted();
        engine.needs_checkpoint = true;
        engine.flush_deleted()?;
    }
    Ok(())
}

/// Notices the index file deleted, moved away or replaced, or its folder: a second inotify
/// instance, so its watch can't collide with the index's own watches (with hidden
/// files on, the index folder may be indexed too). Writes to the index don't wake it.
struct IndexWatch {
    fd: OwnedFd,
    name: Vec<u8>,
}

impl IndexWatch {
    fn new(db: &Path) -> io::Result<IndexWatch> {
        use std::os::unix::ffi::OsStrExt;
        let dir = db
            .parent()
            .ok_or_else(|| io::Error::from(io::ErrorKind::InvalidInput))?;
        let name = db
            .file_name()
            .ok_or_else(|| io::Error::from(io::ErrorKind::InvalidInput))?
            .as_bytes()
            .to_vec();
        // SAFETY: creates a new descriptor, owned below.
        let fd = unsafe { libc::inotify_init1(libc::IN_CLOEXEC | libc::IN_NONBLOCK) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: fd is new and owned only here.
        let fd = unsafe { OwnedFd::from_raw_fd(fd) };
        let cdir = std::ffi::CString::new(dir.as_os_str().as_bytes())?;
        let mask = libc::IN_DELETE
            | libc::IN_MOVED_FROM
            | libc::IN_MOVED_TO
            | libc::IN_DELETE_SELF
            | libc::IN_MOVE_SELF
            | libc::IN_ONLYDIR;
        // SAFETY: valid descriptor and C string.
        if unsafe { libc::inotify_add_watch(fd.as_raw_fd(), cdir.as_ptr(), mask) } < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(IndexWatch { fd, name })
    }

    fn raw(&self) -> RawFd {
        self.fd.as_raw_fd()
    }

    /// Reads what is queued: whether the index or its folder went away.
    fn gone(&self) -> bool {
        let mut buf = [0u8; 4096];
        let mut gone = false;
        let head = std::mem::size_of::<libc::inotify_event>();
        loop {
            // SAFETY: reads into a valid buffer of its length; non-blocking.
            let n = unsafe { libc::read(self.fd.as_raw_fd(), buf.as_mut_ptr().cast(), buf.len()) };
            if n <= 0 {
                return gone;
            }
            let n = n as usize;
            let mut at = 0usize;
            while at + head <= n {
                // SAFETY: the kernel wrote whole events; read_unaligned copes with the
                // byte buffer's alignment.
                let ev: libc::inotify_event = unsafe { std::ptr::read_unaligned(buf[at..].as_ptr().cast()) };
                let name_at = at + head;
                let raw = &buf[name_at.min(n)..(name_at + ev.len as usize).min(n)];
                let name = raw.split(|&b| b == 0).next().unwrap_or_default();
                let whole =
                    libc::IN_DELETE_SELF | libc::IN_MOVE_SELF | libc::IN_IGNORED | libc::IN_Q_OVERFLOW;
                if ev.mask & whole != 0 || name == self.name {
                    gone = true;
                }
                at = name_at + ev.len as usize;
            }
        }
    }
}

/// The index and its side files, and the text index: never indexed, even with hidden files on.
pub fn private_files(db: &Path) -> Vec<PathBuf> {
    let mut out = vec![db.to_path_buf()];
    out.extend(content::path_beside(db));
    if let Ok(real) = fs::canonicalize(db) {
        if real != db {
            out.push(real);
        }
    }
    out
}

/// The policy with its roots resolved, as the index stores paths. An exclusion keeps
/// its own name (a link excluded by name stays out) and adds the folder it leads to.
pub fn resolved(policy: &Policy) -> Policy {
    let mut p = policy.clone();
    for path in p.roots.iter_mut() {
        if let Ok(real) = fs::canonicalize(&*path) {
            *path = real;
        }
    }
    p.excludes = with_real(&policy.excludes);
    p.content_excludes = with_real(&policy.content_excludes);
    p
}

pub fn poll_fd(fd: i32, events: libc::c_short) -> libc::pollfd {
    libc::pollfd {
        fd,
        events,
        revents: 0,
    }
}

/// Idle CPU scheduling and the idle I/O class for the calling thread only: indexing
/// yields to everything else, searches don't.
fn lower_priority() {
    let param = libc::sched_param { sched_priority: 0 };
    // SAFETY: plain syscalls on the calling thread; failure leaves the priority as is.
    unsafe {
        libc::sched_setscheduler(0, libc::SCHED_IDLE, &param);
        const IOPRIO_WHO_PROCESS: libc::c_long = 1;
        const IOPRIO_CLASS_IDLE: libc::c_long = 3;
        libc::syscall(
            libc::SYS_ioprio_set,
            IOPRIO_WHO_PROCESS,
            0,
            IOPRIO_CLASS_IDLE << 13,
        );
    }
}

/// SIGTERM, SIGINT and SIGHUP, delivered through a descriptor the bus thread polls.
/// Blocked here, before any other thread exists, so all threads inherit the mask.
fn signal_fd() -> io::Result<OwnedFd> {
    // SAFETY: the set is zeroed and initialized by sigemptyset before use; the calls
    // only change this thread's signal mask and create a descriptor.
    unsafe {
        let mut set: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut set);
        for s in [libc::SIGTERM, libc::SIGINT, libc::SIGHUP] {
            libc::sigaddset(&mut set, s);
        }
        let rc = libc::pthread_sigmask(libc::SIG_BLOCK, &set, std::ptr::null_mut());
        if rc != 0 {
            return Err(io::Error::from_raw_os_error(rc));
        }
        let fd = libc::signalfd(-1, &set, libc::SFD_CLOEXEC);
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(OwnedFd::from_raw_fd(fd))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A folder of its own for `test`, and the index in it.
    fn place(test: &str) -> (PathBuf, PathBuf) {
        let dir = std::env::temp_dir().join(format!("vesper-{test}-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        fs::set_permissions(&dir, std::os::unix::fs::PermissionsExt::from_mode(0o700)).unwrap();
        let dir = fs::canonicalize(&dir).unwrap();
        let db = dir.join("index.sqlite");
        (dir, db)
    }

    /// A writer that isn't running, and what sends it commands.
    fn writer(db: &Path) -> (WriterThread, Sender<Cmd>) {
        let (tx, rx) = std::sync::mpsc::channel();
        let (notes, _) = std::sync::mpsc::channel();
        let wake = Arc::new(EventFd::new().unwrap());
        let w = WriterThread {
            setup: WriterSetup {
                db: db.to_path_buf(),
                mime: Arc::new(MimeTable::parse(b"50:text/plain:*.txt\n", b"")),
                private: Vec::new(),
                counters: Arc::new(Counters::default()),
                notes,
                bus_wake: Arc::clone(&wake),
                helpers: HelpersFrom::Here,
                gate: text_search::Gate::new(db),
            },
            rx,
            wake,
            readers: Readers::start(|_| Err(io::Error::other("none")), || ()).unwrap(),
            deferred: Vec::new(),
            paused: false,
            choice: Arc::default(),
        };
        (w, tx)
    }

    /// When a folder isn't to be searched any more, what is left of its texts' words goes first.
    #[test]
    fn no_document_is_read_before_a_clean_up_that_was_asked_for() {
        let (dir, db) = place("reading");
        let home = dir.join("home");
        fs::create_dir(&home).unwrap();
        fs::write(home.join("a.txt"), "an armadillo").unwrap();
        let (w, _tx) = writer(&db);
        let policy = Policy::default_for(&home, b"");
        let store = Store::open_with(&db, Arc::clone(&w.setup.mime)).unwrap();
        let mut engine = Engine::start(store, &policy, Inotify::new().unwrap(), b"", &[]).unwrap();
        let gate = Conditions(Arc::clone(&w.setup.counters));
        gate.0.on_ac.store(true, Ordering::Release);
        gate.0.idle.store(true, Ordering::Release);
        while engine.has_work(&gate) {
            engine.step(&gate, STEP).unwrap();
        }
        let content = dir.join("content.sqlite");
        engine.store.attach_content(&content).unwrap();
        let mut reading = Reading::new(content, Arc::clone(&w.setup.mime), move || {
            NeverRead::new(&home, &|_| None)
        });
        reading.read_now();
        engine.store.clean_texts_soon().unwrap();
        for _ in 0..3 {
            w.read(&mut reading, &mut engine, &gate);
            assert!(!reading.is_busy());
        }
        assert!(engine.clean_texts(store::unix_now()));
        w.read(&mut reading, &mut engine, &gate);
        assert!(reading.is_busy());
        fs::remove_dir_all(&dir).unwrap();
    }

    /// "Off" that comes while another process has the index isn't undone by an "on" from before.
    #[test]
    fn a_policy_from_before_the_wait_for_the_index_doesnt_undo_a_newer_one() {
        let (dir, db) = place("policies");
        let with = |content| Policy {
            content,
            ..Policy::default_for(&dir, b"")
        };
        let (mut w, tx) = writer(&db);
        w.deferred = vec![Cmd::Policy(with(true)), Cmd::Pause];
        let held = store::lock_writer(&db).unwrap();
        tx.send(Cmd::Policy(with(false))).unwrap();
        tx.send(Cmd::Resume).unwrap();
        let release = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_secs(1));
            drop(held);
        });
        let mut policy = with(false);
        assert!(w.lock(&mut policy).unwrap().is_some());
        release.join().unwrap();
        assert!(!policy.content && !w.paused && w.deferred.is_empty());
        fs::remove_dir_all(&dir).unwrap();
    }
}
