//! reading.rs
//!
//! Reading documents in the background: which come first, when nothing is read, and that a file
//! which breaks its helper, changes or moves harms nothing but itself. The helper is the real one
//! or, for those that break, this program. The daemon around it is in `bus_content.rs`.
//!
//! Author: Kayyleb
//! Created: 2026-12-26
//! License: GPL-3.0-or-later

mod common;

use std::fs;
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{Receiver, channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use common::{Allow, FakeNotify, TempDir, changed, drain, set_mtime};
use vesper_search::content::{Budget, Due, Shown, search_content};
use vesper_search::extract::{End, Group, Kind, Worker};
use vesper_search::extract_worker;
use vesper_search::live::{Engine, Event};
use vesper_search::mime::MimeTable;
use vesper_search::never_read::{Choice, NeverRead};
use vesper_search::policy::{Policy, with_real};
use vesper_search::query::parse;
use vesper_search::reading::{Limits, Names, Readers, Reading, Reason, State};
use vesper_search::rules::Rules;
use vesper_search::store::{Cleaning, Store, unix_now};
use vesper_search::text_search::{Gate, TextSearch};

const NOW: i64 = 1_800_000_000;
const PROGRAM: &str = env!("CARGO_BIN_EXE_vesper-search");

/// Before `main`, as the helper has one thread (see `extract.rs`).
#[used]
#[cfg_attr(target_os = "linux", unsafe(link_section = ".init_array"))]
#[cfg_attr(target_os = "macos", unsafe(link_section = "__DATA,__mod_init_func"))]
static BEFORE_MAIN: extern "C" fn() = helper;

/// This program as a helper that some files break.
extern "C" fn helper() {
    if std::env::var_os("VESPER_TEST_HELPER").is_none() {
        return;
    }
    extract_worker::run(&mut |_, file, text| {
        let mut bytes = [0; 64];
        // By hand: the usual way asks for the file's size first, which isn't allowed.
        let n = { file }.read(&mut bytes).unwrap();
        match &bytes[..n] {
            // SAFETY: a crash is what is wanted.
            b"crash" => unsafe { std::ptr::null_mut::<u8>().write_volatile(1) },
            b"spin" => loop {
                std::hint::spin_loop();
            },
            other => text.push_str(std::str::from_utf8(other).unwrap()),
        }
        End::All
    })
}

fn breakable() -> io::Result<Worker> {
    let mut command = Command::new(std::env::current_exe()?);
    command.env("VESPER_TEST_HELPER", "1");
    Worker::start(command, Duration::from_secs(10))
}

fn table() -> Arc<MimeTable> {
    let globs = b"50:text/plain:*.txt\n50:image/png:*.png\n\
        50:application/vnd.oasis.opendocument.text-flat-xml:*.fodt\n50:application/pdf:*.pdf\n";
    Arc::new(MimeTable::parse(globs, b""))
}

/// Without any waits but those between tries, which a test sets where they matter.
fn at_once() -> Limits {
    Limits {
        settled: Duration::ZERO,
        again: Duration::from_secs(3600),
        later: Duration::from_secs(3600),
        search: Duration::ZERO,
        share: 0,
        pause: Duration::ZERO,
        ..Limits::default()
    }
}

/// What the user wants to have read.
type Chosen = Arc<Mutex<Choice>>;

fn never(home: &Path, chosen: &Chosen) -> impl Fn() -> io::Result<NeverRead> + 'static {
    let (home, chosen) = (home.to_path_buf(), Arc::clone(chosen));
    move || Ok(NeverRead::new(&home, &|_| None)?.with(&chosen.lock().unwrap(), &table()))
}

fn reading(content: PathBuf, home: &Path, chosen: &Chosen) -> Reading {
    let mut reading = Reading::new(content, table(), never(home, chosen));
    reading.limits = at_once();
    reading
}

/// A home folder, its names and their index, and what reads its documents.
struct Home {
    dir: TempDir,
    engine: Engine<FakeNotify>,
    reading: Reading,
    readers: Readers,
    woken: Receiver<()>,
    chosen: Chosen,
    /// Search roots inside home.
    roots: Vec<&'static str>,
}

impl Home {
    /// `files` are names and texts; each changed a second after the one before, long ago.
    fn new(files: &[(&str, &str)]) -> Home {
        Home::with(files, || Worker::spawn(Path::new(PROGRAM), Kind::Own))
    }

    fn with(files: &[(&str, &str)], mut start: impl FnMut() -> io::Result<Worker> + Send + 'static) -> Home {
        let dir = TempDir::new();
        let home = dir.dir("home");
        for (i, (name, text)) in files.iter().enumerate() {
            write(&home.join(name), text);
            set_mtime(&home.join(name), 1_000_000_000 + i as u64);
        }
        let store = Store::open_with(&dir.path("index.sqlite"), table()).unwrap();
        let mut engine = Engine::start(store, &policy(&home, &[]), FakeNotify::default(), b"", &[]).unwrap();
        drain(&mut engine, &Allow);
        let content = dir.path("content.sqlite");
        engine.store.attach_content(&content).unwrap();
        let chosen = Chosen::default();
        engine.follow_texts(never(&home, &chosen));
        let reading = reading(content, &home, &chosen);
        let (wake, woken) = channel();
        let readers = Readers::start(
            move |_| start(),
            move || {
                let _ = wake.send(());
            },
        )
        .unwrap();
        Home {
            dir,
            engine,
            reading,
            readers,
            woken,
            chosen,
            roots: Vec::new(),
        }
    }

    /// Has its documents read by other helpers.
    fn rewire(&mut self, start: impl FnMut(Kind) -> io::Result<Worker> + Send + 'static) {
        let (wake, woken) = channel();
        self.readers = Readers::start(start, move || {
            let _ = wake.send(());
        })
        .unwrap();
        self.woken = woken;
    }

    fn path(&self, name: &str) -> PathBuf {
        self.dir.path("home").join(name)
    }

    fn step(&mut self, may: bool) -> Option<Duration> {
        let names = Names {
            store: &self.engine.store,
            rules: self.engine.rules(),
            changes: self.engine.changes(),
        };
        self.reading.step(&names, &self.readers, may)
    }

    /// Steps until a file is under way.
    fn send(&mut self) {
        for _ in 0..100 {
            if self.step(true).is_none() && self.reading.is_busy() {
                return;
            }
        }
        panic!("nothing is read");
    }

    /// Steps, as the daemon does, until there is nothing to read.
    fn read(&mut self) {
        let until = Instant::now() + Duration::from_secs(20);
        loop {
            assert!(Instant::now() < until, "still reading");
            let again = self.step(true);
            if self.reading.is_busy() {
                let wait = again.unwrap_or(Duration::from_secs(20));
                let _ = self.woken.recv_timeout(wait);
            } else if again.is_some_and(|wait| wait < Duration::from_secs(1)) {
                std::thread::sleep(again.unwrap());
            } else {
                return;
            }
        }
    }

    /// Has the text in `folders` not read, as the daemon does.
    fn choose(&mut self, folders: &[&str]) {
        self.choose_types(folders, None);
    }

    /// And only documents of these types.
    fn choose_types(&mut self, folders: &[&str], types: Option<&[Group]>) {
        let folders: Vec<PathBuf> = folders.iter().map(|f| self.path(f)).collect();
        let mut policy = policy(&self.path(""), &[]);
        policy.roots.extend(self.roots.iter().map(|f| self.path(f)));
        policy.content_excludes = with_real(&folders);
        policy.content_types = types.map(<[Group]>::to_vec);
        self.engine.set_policy(&policy, b"").unwrap();
        *self.chosen.lock().unwrap() = policy.choice();
        self.engine.never_changed().unwrap();
        self.reading.never_changed();
    }

    /// Looks at what was noted, as the daemon does on battery too.
    fn settle(&mut self) {
        while self
            .engine
            .settle()
            .is_some_and(|wait| wait < Duration::from_secs(3))
        {
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    /// As when the daemon starts again, with another limit.
    fn restart(&mut self, limit: u64) {
        let content = self.dir.path("content.sqlite");
        self.engine.store.detach_content().unwrap();
        self.engine.store.attach_content(&content).unwrap();
        self.reading = reading(content, &self.path(""), &self.chosen);
        self.reading.limits.size = limit;
    }

    /// Deletes what was let go of and cleans the index, as the daemon does. False if there was
    /// nothing to do.
    fn clean(&self) -> bool {
        let store = &self.engine.store;
        let owed = store.owes_texts();
        while store.owes_texts() {
            store.checkpoint().unwrap();
        }
        let due = store.texts_due(NOW).unwrap() == Due::Now;
        while store.texts_due(NOW).unwrap() == Due::Now {
            store.clean_texts(64, NOW).unwrap();
        }
        assert!(store.checkpoint().unwrap());
        owed || due
    }

    /// Reads and cleans in turn until there is nothing to do.
    fn read_and_clean(&mut self) {
        let until = Instant::now() + Duration::from_secs(60);
        loop {
            assert!(Instant::now() < until, "it doesn't end");
            self.read();
            if !self.clean() {
                assert!(self.used() <= self.reading.limits.size);
                return;
            }
        }
    }

    fn used(&self) -> u64 {
        self.engine.store.content_size().unwrap()
    }

    fn on_disk(&self) -> u64 {
        assert!(self.engine.store.checkpoint().unwrap());
        fs::metadata(self.dir.path("content.sqlite")).unwrap().len()
    }

    /// Which of the files `0.txt` to `n.txt` have a text.
    fn kept(&self, n: usize) -> Vec<usize> {
        (0..n)
            .filter(|i| self.doc(&format!("{i}.txt")).as_deref() == Some("ok"))
            .collect()
    }

    /// Tells the engine that something about `name`, right in the home folder, changed.
    fn event(&mut self, name: &str) {
        self.event_in("", name);
    }

    /// The same in one of its folders.
    fn event_in(&mut self, folder: &str, name: &str) {
        let folder = self.engine.store.find(&self.path(folder)).unwrap().unwrap();
        self.engine.queue(vec![changed(folder, name.as_bytes())]);
        self.engine.apply().unwrap();
        drain(&mut self.engine, &Allow);
    }

    /// Renames a file at the top of home, as the kernel tells of it: its entry stays.
    fn rename(&mut self, from: &str, to: &str) {
        fs::rename(self.path(from), self.path(to)).unwrap();
        let dir = self.engine.store.find(&self.path("")).unwrap().unwrap();
        let (name, new) = (from.as_bytes().to_vec(), to.as_bytes().to_vec());
        self.engine.queue(vec![
            Event::MovedFrom { dir, name, cookie: 7 },
            Event::MovedTo {
                dir,
                name: new,
                cookie: 7,
            },
        ]);
        self.engine.apply().unwrap();
        drain(&mut self.engine, &Allow);
    }

    fn state(&mut self) -> State {
        self.reading.numbers(&self.engine.store).unwrap();
        self.reading.state(false).0
    }

    /// Files with a text, that broke the helper, that wait.
    fn counts(&mut self) -> (u64, u64, u64) {
        let c = self.engine.store.content_counts().unwrap();
        (c.texts, c.failed, c.waiting)
    }

    fn doc(&self, name: &str) -> Option<String> {
        let id = self.engine.store.find(&self.path(name)).unwrap()?;
        self.engine.store.doc(id).unwrap().map(|doc| doc.state)
    }

    fn found(&self, word: &str) -> bool {
        let found = search_content(
            &self.engine.store,
            &parse(word),
            20,
            &|_| true,
            Budget::unlimited(),
        );
        !found.unwrap().hits.is_empty()
    }
}

fn write(path: &Path, text: &str) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, text).unwrap();
}

fn policy(home: &Path, excludes: &[PathBuf]) -> Policy {
    Policy {
        enabled: true,
        roots: vec![home.to_path_buf()],
        excludes: excludes.to_vec(),
        hidden: false,
        remember_opens: false,
        content: true,
        content_max_mb: 1024,
        content_types: None,
        content_snippets: true,
        content_excludes: Vec::new(),
    }
}

#[test]
fn documents_are_read_and_found_by_their_text() {
    let mut home = Home::new(&[
        ("old.txt", "an armadillo"),
        ("a/new.txt", "a pangolin"),
        ("a/picture.png", "a capybara"),
        ("empty.txt", ""),
        ("binary.txt", "\0\0"),
    ]);
    assert_eq!(home.state(), State::Waiting);
    home.read();
    assert!(home.found("armadillo") && home.found("pangolin") && !home.found("capybara"));
    assert_eq!(home.counts(), (2, 0, 0));
    assert_eq!(home.state(), State::Current);
    let tally = home.reading.tally().unwrap();
    assert_eq!((tally.read, tally.skipped, tally.failed), (3, 1, 0));
    assert_eq!(home.reading.tally(), None, "said once");
    // Nothing changed, nothing to do.
    assert_eq!(home.step(true), None);
}

#[test]
fn the_newest_document_is_read_first() {
    let mut home = Home::new(&[("1.txt", "one"), ("3/3.txt", "three"), ("2.txt", "two")]);
    // The last one of the list changed last.
    for (texts, newest) in [(1, "two"), (2, "three"), (3, "one")] {
        home.send();
        home.woken.recv_timeout(Duration::from_secs(20)).unwrap();
        home.step(false);
        assert_eq!(home.counts().0, texts);
        assert!(home.found(newest), "{newest}");
    }
}

#[test]
fn nothing_is_read_unless_it_may() {
    let started = Arc::new(AtomicUsize::new(0));
    let count = Arc::clone(&started);
    let mut home = Home::with(&[("a.txt", "a word")], move || {
        count.fetch_add(1, Ordering::SeqCst);
        breakable()
    });
    for _ in 0..5 {
        assert_eq!(home.step(false), None);
    }
    assert_eq!(home.state(), State::Waiting);
    assert_eq!((home.counts(), started.load(Ordering::SeqCst)), ((0, 0, 0), 0));
    home.read();
    assert_eq!((home.counts(), started.load(Ordering::SeqCst)), ((1, 0, 0), 1));
}

#[test]
fn a_file_under_way_is_given_up_when_the_user_is_back_and_isn_t_blamed() {
    let mut home = Home::with(&[("other.txt", "a word"), ("slow.txt", "spin")], breakable);
    home.send();
    common::wait_until_read(&home.path("slow.txt"));
    assert_eq!(home.state(), State::Reading);
    let back = Instant::now();
    home.step(false);
    home.woken.recv_timeout(Duration::from_secs(20)).unwrap();
    assert!(back.elapsed() < Duration::from_secs(2), "{:?}", back.elapsed());
    home.step(false);
    assert!(!home.reading.is_busy());
    assert_eq!((home.counts(), home.state()), ((0, 0, 2), State::Waiting));
    // The next time it is read again, and so is the other one.
    write(&home.path("slow.txt"), "fast now");
    home.event("slow.txt");
    home.read();
    assert_eq!(home.counts(), (2, 0, 0));
}

#[test]
fn a_file_that_breaks_its_helper_is_noted_and_no_other() {
    let mut home = Home::with(
        &[("1.txt", "first"), ("2.txt", "crash"), ("3.txt", "third")],
        breakable,
    );
    home.read();
    assert_eq!(home.counts(), (2, 1, 0));
    assert_eq!(home.doc("2.txt").as_deref(), Some("crashed"));
    assert!(home.found("first") && home.found("third"));
    assert_eq!(home.reading.tally().unwrap().failed, 1);

    // Not again while it is the same, whatever else changes.
    write(&home.path("4.txt"), "fourth");
    home.event("4.txt");
    home.read();
    let tally = home.reading.tally().unwrap();
    assert_eq!((tally.read, tally.failed), (1, 0));
}

#[test]
fn a_file_changed_just_now_waits_unless_somebody_asks() {
    let mut home = Home::new(&[("old.txt", "armadillo")]);
    home.reading.limits.settled = Duration::from_secs(3600);
    write(&home.path("fresh.txt"), "pangolin");
    home.event("fresh.txt");
    home.read();
    assert!(home.found("armadillo") && !home.found("pangolin"));
    assert_eq!(home.counts(), (1, 0, 1));
    // It is only waited for, so there is a next time without anybody waking the daemon.
    assert!(home.step(true).is_some());

    home.reading.read_now();
    assert!(home.reading.is_asked());
    home.read();
    assert!(home.found("pangolin") && !home.reading.is_asked());
    assert_eq!((home.counts(), home.state()), ((2, 0, 0), State::Current));

    // One that changes after that isn't what was asked for.
    let later = home.path("later.txt");
    write(&later, "capybara");
    set_mtime(&later, unix_now() as u64 - 60);
    home.event("later.txt");
    home.read();
    assert!(!home.found("capybara"));
}

/// Nobody tells of changes to a file that a program keeps in memory, and two of them can have
/// the same time.
#[test]
fn a_file_changed_without_a_word_waits_by_its_own_time() {
    let started = Arc::new(AtomicUsize::new(0));
    let count = Arc::clone(&started);
    let mut home = Home::with(&[("mapped.txt", "armadillo")], move || {
        count.fetch_add(1, Ordering::Relaxed);
        Worker::spawn(Path::new(PROGRAM), Kind::Own)
    });
    home.reading.limits.settled = Duration::from_secs(10);
    let file = home.path("mapped.txt");
    let just_now = unix_now() as u64;
    for text in ["pangolin", "okapi"] {
        write(&file, text);
        set_mtime(&file, just_now);
        home.read();
        assert_eq!(home.counts(), (0, 0, 1), "it stays in the queue");
    }
    assert_eq!(started.load(Ordering::Relaxed), 0, "nobody opened it");
    let until = Instant::now() + Duration::from_secs(40);
    while !home.found("okapi") {
        assert!(Instant::now() < until, "never read");
        std::thread::sleep(Duration::from_millis(100));
        home.read();
    }
    let waited = unix_now() as u64 - just_now;
    assert!(waited >= 10 && !home.found("pangolin"), "{waited} s");
    assert_eq!(home.counts(), (1, 0, 0));
}

/// The same between the look at it and its reading.
#[test]
fn a_file_changed_without_a_word_as_it_is_read_waits_too() {
    let mut home = Home::with(&[("mapped.txt", "armadillo")], || {
        std::thread::sleep(Duration::from_millis(700));
        Worker::spawn(Path::new(PROGRAM), Kind::Own)
    });
    // The first task has the file open and waits for its helper; the second opens it after that.
    home.send();
    home.restart(1 << 30);
    home.reading.limits.settled = Duration::from_secs(3600);
    home.send();
    write(&home.path("mapped.txt"), "pangolin");
    home.read();
    assert_eq!(home.counts(), (0, 0, 1));
    assert!(!home.found("armadillo") && !home.found("pangolin"));
}

/// While somebody waits for all that was there, one that changed since isn't held up for long.
#[test]
fn a_file_that_settled_since_somebody_asked_is_read() {
    let mut home = Home::new(&[("a.txt", "armadillo")]);
    home.reading.limits.settled = Duration::from_secs(1);
    home.reading.read_now();
    std::thread::sleep(Duration::from_secs(4));
    write(&home.path("b.txt"), "pangolin");
    // Changed after somebody asked, and long enough ago.
    set_mtime(&home.path("b.txt"), unix_now() as u64 - 2);
    home.event("b.txt");
    home.send();
    let _ = home.woken.recv_timeout(Duration::from_secs(20));
    home.step(false);
    assert!(home.reading.is_asked() && home.found("pangolin"));
}

#[test]
fn the_numbers_follow_changes_of_files_without_counting_all_the_time() {
    let mut home = Home::new(&[("a.txt", "armadillo"), ("b.txt", "pangolin")]);
    home.read();
    let numbers = |home: &mut Home| {
        let (c, _) = home.reading.numbers(&home.engine.store).unwrap();
        (c.texts, c.waiting)
    };
    assert_eq!((numbers(&mut home), home.reading.count_in()), ((2, 0), None));
    write(&home.path("a.txt"), "armadillo two");
    home.event("a.txt");
    home.step(false);
    // Counted just now, so not yet; but it says when.
    let wait = home.reading.count_in().expect("to be counted again");
    assert!(!wait.is_zero() && wait <= Duration::from_secs(1), "{wait:?}");
    assert_eq!(numbers(&mut home), (2, 0));
    std::thread::sleep(wait);
    assert_eq!((numbers(&mut home), home.reading.count_in()), ((1, 1), None));
}

#[test]
fn a_file_that_changes_all_the_time_is_not_read_all_the_time() {
    let mut home = Home::new(&[("log.txt", "first")]);
    home.read();
    assert!(home.found("first"));
    for i in 0..3 {
        write(&home.path("log.txt"), &format!("line {i}"));
        home.event("log.txt");
        home.read();
    }
    assert_eq!(home.reading.tally().unwrap().read, 1);
    // The old text went with the change; the new one waits.
    assert!(!home.found("first") && !home.found("line"));
    assert_eq!(home.counts().2, 1);
    home.reading.read_now();
    home.read();
    assert!(home.found("line"));
}

#[test]
fn a_folder_the_user_chose_has_no_text_but_is_found_by_name() {
    let mut home = Home::new(&[
        ("a.txt", "an armadillo"),
        ("diary/b.txt", "a pangolin"),
        ("diary/2026/c.txt", "a narwhal"),
        ("diary2/d.txt", "a capybara"),
    ]);
    home.read_and_clean();
    assert_eq!(home.counts(), (4, 0, 0));

    home.choose(&["diary"]);
    // Also while nothing may be read.
    while home.engine.settle().is_some() {}
    assert!(!home.found("pangolin") && !home.found("narwhal"));
    assert!(home.found("armadillo") && home.found("capybara"));
    assert!(home.engine.must_clean_texts(NOW), "their words are to go at once");
    home.read_and_clean();
    assert_eq!((home.counts(), home.state()), ((2, 0, 0), State::Current));
    let bytes = fs::read(home.dir.path("content.sqlite")).unwrap();
    assert!(!bytes.windows(7).any(|w| w == b"angolin" || w == b"narwhal"));
    assert!(
        home.engine
            .store
            .find(&home.path("diary/b.txt"))
            .unwrap()
            .is_some()
    );
    // Nor is a new file there read, or one that moves in.
    write(&home.path("diary/e.txt"), "a gazelle");
    fs::rename(home.path("a.txt"), home.path("diary/a.txt")).unwrap();
    home.event("a.txt");
    home.event_in("diary", "a.txt");
    home.event_in("diary", "e.txt");
    home.settle();
    home.read_and_clean();
    assert!(
        home.engine
            .store
            .find(&home.path("diary/a.txt"))
            .unwrap()
            .is_some()
    );
    assert!(!home.found("gazelle") && !home.found("armadillo"));
    assert!(home.found("capybara"));

    // Only a folder in it, then none.
    home.choose(&["diary/2026"]);
    home.read_and_clean();
    assert!(home.found("pangolin") && home.found("armadillo") && !home.found("narwhal"));
    home.choose(&[]);
    home.read_and_clean();
    assert!(home.found("narwhal"));
}

/// Whatever the place is: above the search root, home itself, a folder with a root of its own inside,
/// a link, a single file.
#[test]
fn no_text_is_left_below_any_chosen_place() {
    let link = |home: &Home| {
        std::os::unix::fs::symlink(home.path("diary"), home.path("link")).unwrap();
    };
    for (place, left) in [
        ("/", 0),
        ("..", 0),
        ("", 0),
        ("diary", 1),
        ("link", 1),
        ("diary/b.txt", 2),
        ("not there", 3),
    ] {
        let mut home = Home::new(&[
            ("a.txt", "an armadillo"),
            ("diary/b.txt", "a pangolin"),
            ("diary/in/c.txt", "a narwhal"),
        ]);
        link(&home);
        // `diary/in` is a root of its own.
        home.roots = vec!["diary/in"];
        home.choose(&[]);
        drain(&mut home.engine, &Allow);
        home.read_and_clean();
        assert_eq!(home.counts().0, 3, "{place}");
        // `..` is refused by the policy: the folder above is meant.
        let above = home.path("").parent().unwrap().to_path_buf();
        let chosen = if place == ".." {
            above.to_str().unwrap()
        } else {
            place
        };
        home.choose(&[chosen]);
        home.settle();
        assert_eq!(home.counts().0, left, "{place}");
        home.read_and_clean();
        assert_eq!(home.counts().0, left, "{place}");
        home.choose(&[]);
        home.read_and_clean();
        assert_eq!(home.counts().0, 3, "{place}");
    }
}

#[test]
fn a_place_chosen_again_after_the_index_was_closed_has_no_text() {
    let mut home = Home::new(&[("diary/b.txt", "a pangolin")]);
    home.read_and_clean();
    home.choose(&["diary"]);
    home.settle();
    assert_eq!(home.counts().0, 0);
    // Off, taken in again, on, left out again.
    home.engine.store.detach_content().unwrap();
    home.choose(&[]);
    home.restart(1 << 30);
    home.read_and_clean();
    assert!(home.found("pangolin"));
    home.choose(&["diary"]);
    home.settle();
    assert_eq!(home.counts().0, 0);
}

/// The policy was changed while no daemon ran, and the index is from before there were such places.
#[test]
fn places_chosen_before_the_start_have_their_words_cleaned_at_once() {
    let mut home = Home::new(&[("diary/b.txt", "a pangolin"), ("a.txt", "an armadillo")]);
    home.read_and_clean();
    assert!(!home.engine.must_clean_texts(NOW));
    rusqlite::Connection::open(home.dir.path("index.sqlite"))
        .unwrap()
        .execute("DELETE FROM meta WHERE key = 'content_excludes'", [])
        .unwrap();
    home.choose(&["diary"]);
    assert!(home.engine.must_clean_texts(NOW));
}

/// Another file that is being read when the list changes is read right after, not much later.
#[test]
fn a_file_under_way_elsewhere_is_read_all_the_same() {
    let mut home = Home::new(&[("other/b.txt", "a pangolin"), ("diary/a.txt", "a narwhal")]);
    home.reading.limits.later = Duration::from_secs(3600);
    home.send();
    home.woken.recv_timeout(Duration::from_secs(20)).unwrap();
    home.choose(&["diary"]);
    home.read_and_clean();
    home.choose(&["nowhere"]);
    home.send();
    home.woken.recv_timeout(Duration::from_secs(20)).unwrap();
    home.choose(&["other/nothing"]);
    home.read_and_clean();
    assert!(home.found("pangolin") && home.found("narwhal"));
}

#[test]
fn a_file_under_way_isnt_kept_if_its_folder_is_chosen_meanwhile() {
    let mut home = Home::new(&[("diary/b.txt", "a pangolin")]);
    home.send();
    home.woken.recv_timeout(Duration::from_secs(20)).unwrap();
    home.choose(&["diary"]);
    home.read_and_clean();
    assert!(!home.found("pangolin"));
    assert_eq!((home.counts().0, home.doc("diary/b.txt")), (0, None));
    home.choose(&[]);
    home.reading.read_now();
    home.read_and_clean();
    assert!(home.found("pangolin"));
}

/// A LibreOffice document in one XML file.
fn letter(text: &str) -> String {
    format!(
        r#"<?xml version="1.0"?><office:document xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" office:mimetype="application/vnd.oasis.opendocument.text"><office:body><office:text><text:p>{text}</text:p></office:text></office:body></office:document>"#
    )
}

#[test]
fn a_type_that_isnt_chosen_any_more_has_its_texts_deleted_at_once() {
    let mut home = Home::new(&[
        ("a.txt", "an armadillo"),
        ("b.fodt", &letter("a pangolin")),
        ("diary/c.fodt", &letter("a narwhal")),
        ("diary/d.txt", "a capybara"),
    ]);
    home.read_and_clean();
    assert_eq!(home.counts(), (4, 0, 0));

    home.choose_types(&[], Some(&[Group::Text]));
    // Also while nothing may be read.
    home.settle();
    assert!(!home.found("pangolin") && !home.found("narwhal"));
    assert!(home.found("armadillo") && home.found("capybara"));
    assert!(home.engine.must_clean_texts(NOW), "their words are to go at once");
    home.read_and_clean();
    assert_eq!((home.counts(), home.state()), ((2, 0, 0), State::Current));
    let bytes = fs::read(home.dir.path("content.sqlite")).unwrap();
    assert!(!bytes.windows(7).any(|w| w == b"angolin" || w == b"narwhal"));
    // Still found by name.
    let store = &home.engine.store;
    assert!(store.find(&home.path("b.fodt")).unwrap().is_some());
    // Nor is a new one read, or a text file that becomes one.
    write(&home.path("e.fodt"), &letter("a gazelle"));
    home.event("e.fodt");
    home.rename("a.txt", "a.fodt");
    assert!(home.doc("a.fodt").is_some());
    home.settle();
    assert!(!home.found("armadillo"));
    home.read_and_clean();
    assert!(!home.found("gazelle") && !home.found("armadillo"));
    // The folders count beside the types.
    home.choose_types(&["diary"], Some(&[Group::Office]));
    home.read_and_clean();
    assert!(home.found("pangolin") && home.found("gazelle"));
    assert!(!home.found("narwhal") && !home.found("capybara"));

    home.choose(&[]);
    home.read_and_clean();
    assert!(home.found("narwhal") && home.found("capybara") && home.found("pangolin"));
}

/// Its text was read before, as what it was then, and nothing may be read now.
#[test]
fn a_file_with_another_name_by_now_keeps_no_text_of_a_type_that_isnt_chosen() {
    // No document any more, and one of the type that is still chosen.
    for name in ["b.old", "b.txt"] {
        let mut home = Home::new(&[("b.fodt", &letter("a pangolin"))]);
        home.read_and_clean();
        home.rename("b.fodt", name);
        home.settle();
        assert!(home.found("pangolin"), "{name}");
        home.choose_types(&[], Some(&[Group::Text]));
        home.settle();
        assert_eq!(home.counts().0, 0, "{name}");
        // Then it is read as what it is.
        home.read_and_clean();
        assert_eq!(home.counts().0, u64::from(name == "b.txt"), "{name}");
    }
}

/// Files that are only passed over would be so at each look through the names.
#[test]
fn files_of_a_type_that_isnt_chosen_dont_wait_to_be_read() {
    let mut home = Home::new(&[("b.fodt", &letter("a pangolin")), ("a.txt", "an armadillo")]);
    home.choose_types(&[], Some(&[Group::Text]));
    home.send();
    // The newest comes first, and nothing is behind it.
    let store = &home.engine.store;
    let newest = store.next_document(&|_, _| true).unwrap();
    assert_eq!(newest, store.find(&home.path("a.txt")).unwrap());
    let others = store.next_document(&|id, _| Some(id) != newest).unwrap();
    assert_eq!(others, None);
    home.read_and_clean();
    assert_eq!((home.counts(), home.doc("b.fodt")), ((1, 0, 0), None));
}

#[test]
fn a_file_under_way_isnt_kept_if_its_type_isnt_chosen_any_more() {
    let mut home = Home::new(&[("b.fodt", &letter("a pangolin"))]);
    home.send();
    home.woken.recv_timeout(Duration::from_secs(20)).unwrap();
    home.choose_types(&[], Some(&[Group::Text]));
    home.read_and_clean();
    assert_eq!((home.counts().0, home.doc("b.fodt")), (0, None));
}

/// Changed in the file while no daemon ran. And a version that knew no types yet has left the
/// number of the folders alone, which is no change.
#[test]
fn types_chosen_before_the_start_have_their_words_cleaned_at_once() {
    use std::hash::{DefaultHasher, Hash, Hasher};
    let mut home = Home::new(&[("b.fodt", &letter("a pangolin")), ("a.txt", "an armadillo")]);
    home.read_and_clean();
    let number = {
        let mut hash = DefaultHasher::new();
        Vec::<PathBuf>::new().hash(&mut hash);
        hash.finish() as i64
    };
    rusqlite::Connection::open(home.dir.path("index.sqlite"))
        .unwrap()
        .execute(
            "INSERT OR REPLACE INTO meta(key, value) VALUES ('content_excludes', ?1)",
            [number],
        )
        .unwrap();
    home.choose(&[]);
    assert!(!home.engine.must_clean_texts(NOW));
    home.choose_types(&[], Some(&[Group::Text]));
    assert!(home.engine.must_clean_texts(NOW));
}

/// The file may name only types that this version doesn't know.
#[test]
fn a_choice_without_any_known_type_leaves_no_text() {
    let mut home = Home::new(&[("b.fodt", &letter("a pangolin")), ("a.txt", "an armadillo")]);
    home.read_and_clean();
    home.choose_types(&[], Some(&[]));
    home.settle();
    assert_eq!(home.counts().0, 0);
    assert!(home.engine.must_clean_texts(NOW));
}

/// 200 KB, with words that only it has.
fn long(name: &str) -> String {
    let words: Vec<String> = (0..20_000).map(|i| format!("{name}x{i}")).collect();
    words.join(" ")
}

/// `n` files `0.txt` and so on, the last one the newest, and room for a few of them.
fn too_many(n: usize) -> Home {
    let texts: Vec<(String, String)> = (0..n)
        .map(|i| (format!("{i}.txt"), long(&format!("d{i}"))))
        .collect();
    let files: Vec<(&str, &str)> = texts.iter().map(|(n, t)| (n.as_str(), t.as_str())).collect();
    let mut home = Home::new(&files);
    // 4 MiB of it are kept free for one more document.
    home.reading.limits.size = 8 << 20;
    home
}

#[test]
fn a_full_index_has_the_newest_documents() {
    let mut home = too_many(20);
    home.read_and_clean();
    let kept = home.kept(20);
    assert!((3..18).contains(&kept.len()), "{kept:?}");
    // The newest of them, without a gap, and nothing was dropped for an older one.
    assert_eq!(kept, (20 - kept.len()..20).collect::<Vec<_>>());
    assert_eq!(home.state(), State::Full);
    assert!(home.found("d19x5") && !home.found("d0x5"));
    let floor = home.engine.store.floor().unwrap();
    assert!(floor.is_some());
    // Not even if somebody asks, and that doesn't stay asked for. Nor is it asked again and again.
    home.reading.read_now();
    home.read_and_clean();
    assert_eq!((home.kept(20), home.reading.is_asked()), (kept.clone(), false));
    assert_eq!(home.step(true), None);

    // A little more room is used too.
    home.reading.limits.size = 9 << 20;
    home.read_and_clean();
    let more = home.kept(20);
    assert!(more.len() > kept.len(), "{more:?}");
    assert_eq!(more, (20 - more.len()..20).collect::<Vec<_>>());

    home.reading.limits.size = 1 << 30;
    home.read_and_clean();
    assert_eq!((home.counts(), home.state()), ((20, 0, 0), State::Current));
    assert_eq!(home.engine.store.floor().unwrap(), None);
}

#[test]
fn a_new_document_takes_the_place_of_the_oldest() {
    let mut home = too_many(20);
    home.read_and_clean();
    let before = home.kept(20);
    let old = format!("d{}x", before[0]);
    assert!(home.found(&format!("{old}5")));
    write(&home.path("new.txt"), &long("fresh"));
    home.event("new.txt");
    home.reading.read_now();
    home.read();
    // Once, though the space isn't there before they are deleted.
    let less = home.kept(20);
    assert!(less.len() < before.len());
    for _ in 0..5 {
        home.step(true);
    }
    assert_eq!(home.kept(20), less);
    home.read_and_clean();
    assert!(home.found("freshx5"));
    assert_eq!(home.doc("new.txt").as_deref(), Some("ok"));
    let after = home.kept(20);
    // Those that are gone are the oldest, and no older one came in.
    assert!(!after.is_empty() && after.len() < before.len());
    assert_eq!(after, before[before.len() - after.len()..]);
    assert_eq!(
        home.doc(&format!("{}.txt", before[0])).as_deref(),
        Some("evicted")
    );
    assert_eq!(home.counts().1, 0, "none of them failed");
    assert!(!home.found(&format!("{old}5")));
    let bytes = fs::read(home.dir.path("content.sqlite")).unwrap();
    assert!(!bytes.windows(old.len()).any(|w| w == old.as_bytes()));
    assert!(home.on_disk() <= 8 << 20);

    // One that was dropped and is written to again is new.
    write(&home.path(&format!("{}.txt", before[0])), "back again");
    home.event(&format!("{}.txt", before[0]));
    home.reading.read_now();
    home.read_and_clean();
    assert!(home.found("back"));
}

#[test]
fn a_document_older_than_all_others_pushes_none_out() {
    let mut home = too_many(20);
    home.read_and_clean();
    let before = home.kept(20);
    write(&home.path("old.txt"), "an old armadillo");
    set_mtime(&home.path("old.txt"), 900_000_000);
    home.event("old.txt");
    home.reading.read_now();
    home.read_and_clean();
    assert_eq!((home.kept(20), home.doc("old.txt")), (before, None));
    assert_eq!(home.state(), State::Full);
    assert_eq!(home.step(true), None, "not again and again");
}

/// On battery too, and at once.
#[test]
fn a_lower_limit_drops_the_oldest_and_shrinks_the_file() {
    let mut home = too_many(40);
    home.reading.limits.size = 64 << 20;
    home.read_and_clean();
    assert_eq!(home.kept(40).len(), 40);
    assert!(home.on_disk() > 8 << 20);

    home.reading.limits.size = 8 << 20;
    home.step(false);
    assert!(home.engine.store.owes_texts());
    assert_eq!(home.engine.store.texts_due(NOW).unwrap(), Due::Now);
    let kept = home.kept(40);
    assert!(!kept.is_empty() && kept.len() < 40);
    assert_eq!(kept, (40 - kept.len()..40).collect::<Vec<_>>());
    home.reading.numbers(&home.engine.store).unwrap();
    assert!(home.clean());
    assert!(home.on_disk() > 8 << 20, "only the space inside is free");
    // That is given back in steps, which end.
    assert!(!home.engine.store.take_deleted());
    let mut steps = 0;
    while home.step(false).is_some() {
        steps += 1;
        assert!(steps < 1000);
    }
    assert!(
        home.engine.store.take_deleted(),
        "or the daemon wouldn't empty the WAL"
    );
    assert!(home.on_disk() <= 8 << 20, "{}", home.on_disk());
    // And the status says so, though nothing is read.
    std::thread::sleep(Duration::from_millis(1100));
    let used = home.used();
    assert_eq!(home.reading.numbers(&home.engine.store).unwrap().1, used);
    home.read_and_clean();
    assert_eq!(home.kept(40), kept);
    // One older than those isn't read, though there is a little room.
    write(&home.path("old.txt"), "an old armadillo");
    set_mtime(&home.path("old.txt"), 1_000_000_000);
    home.event("old.txt");
    home.reading.read_now();
    home.read_and_clean();
    assert_eq!(home.doc("old.txt"), None);
    assert!(home.found("d39x5") && !home.found("d0x5"));
    assert_eq!(home.counts().1, 0);

    // The same after a restart: nothing more is dropped, and the older ones aren't read.
    let kept = home.kept(40);
    home.restart(8 << 20);
    home.read_and_clean();
    assert_eq!(home.kept(40), kept);
    // One with a higher limit reads them.
    home.restart(64 << 20);
    home.read_and_clean();
    assert_eq!(home.kept(40).len(), 40);
}

/// The weekly clean-up waits while the user is there, for days perhaps. Who changes the limit is.
#[test]
fn a_lower_limit_doesnt_wait_for_a_weekly_clean_up() {
    let mut home = too_many(40);
    home.reading.limits.size = 64 << 20;
    home.read_and_clean();
    fs::remove_file(home.path("39.txt")).unwrap();
    home.event("39.txt");
    let store = &home.engine.store;
    while store.owes_texts() {
        store.checkpoint().unwrap();
    }
    assert_eq!(store.clean_texts(4, NOW).unwrap(), Cleaning::More);
    assert_eq!(store.texts_due(NOW).unwrap(), Due::Idle);

    home.reading.limits.size = 8 << 20;
    home.step(false);
    assert!(home.engine.store.owes_texts());
    assert_eq!(home.engine.store.texts_due(NOW).unwrap(), Due::Now);
    assert!(home.clean());
    while home.step(false).is_some() {}
    assert!(home.on_disk() <= 8 << 20);
    assert!(!home.kept(39).is_empty() && home.kept(39).len() < 39);
}

/// As from one archive: none of them has a better right than the others, so what is there stays.
#[test]
fn many_files_of_one_second_neither_starve_newer_ones_nor_drop_each_other() {
    let mut home = too_many(20);
    for i in 0..20 {
        set_mtime(&home.path(&format!("{i}.txt")), 1_000_000_000);
        home.event(&format!("{i}.txt"));
    }
    home.read_and_clean();
    let kept = home.kept(20);
    assert!((3..18).contains(&kept.len()), "{kept:?}");
    assert!((0..20).all(|i| home.doc(&format!("{i}.txt")).as_deref() != Some("evicted")));
    home.reading.read_now();
    home.read_and_clean();
    assert_eq!(home.kept(20), kept);
    write(&home.path("new.txt"), "a narwhal");
    home.event("new.txt");
    home.reading.read_now();
    home.read_and_clean();
    assert!(home.found("narwhal"));
}

/// Looking for documents again and again must not write the queue anew each time.
#[test]
fn documents_that_wait_for_room_cost_no_writing() {
    let mut home = too_many(20);
    home.read_and_clean();
    assert!(home.counts().2 > 0);
    home.engine.store.checkpoint().unwrap();
    let wal = home.dir.path("content.sqlite-wal");
    assert_eq!(fs::metadata(&wal).unwrap().len(), 0);
    write(&home.path("picture.png"), "not a document");
    home.event("picture.png");
    home.read();
    assert_eq!(fs::metadata(&wal).unwrap().len(), 0);
}

/// If a clean-up failed, what was dropped stays in the way, and nothing is under way.
#[test]
fn while_there_is_no_room_the_state_is_full_not_reading() {
    let mut home = too_many(20);
    home.reading.limits.pause = Duration::from_millis(50);
    home.read_and_clean();
    for i in 0..6 {
        let name = format!("new{i}.txt");
        write(&home.path(&name), &long(&format!("fresh{i}")));
        home.event(&name);
    }
    home.reading.read_now();
    home.read();
    assert!(home.clean());
    // Some are read, then there is no room for the next one, right after a pause.
    home.read();
    assert!(home.doc("new5.txt").is_some() || home.doc("new0.txt").is_some());
    assert_eq!(home.engine.store.texts_due(NOW).unwrap(), Due::Now);
    for _ in 0..3 {
        home.step(true);
    }
    assert!(!home.reading.is_busy());
    assert_eq!(home.state(), State::Full);
}

/// Once much of it is gone, older documents are read.
#[test]
fn older_documents_come_back_when_there_is_room() {
    let mut home = too_many(20);
    home.read_and_clean();
    let kept = home.kept(20);
    assert!(home.doc("0.txt").is_none_or(|state| state == "evicted"));
    for i in &kept[1..] {
        fs::remove_file(home.path(&format!("{i}.txt"))).unwrap();
        home.event(&format!("{i}.txt"));
    }
    home.read_and_clean();
    home.read_and_clean();
    let now = home.kept(20);
    assert!(now.contains(&(kept[0] - 1)), "{kept:?} {now:?}");
    assert!(now.len() > 1);
}

#[test]
fn without_a_helper_nothing_is_blamed_and_it_is_tried_again() {
    let works = Arc::new(AtomicBool::new(false));
    let now = Arc::clone(&works);
    let mut home = Home::with(&[("a.txt", "one"), ("b.txt", "two")], move || {
        if now.load(Ordering::SeqCst) {
            breakable()
        } else {
            Err(io::ErrorKind::NotFound.into())
        }
    });
    // The first two waits are one and two seconds.
    let until = Instant::now() + Duration::from_secs(20);
    while home.state() != State::Error {
        assert!(Instant::now() < until);
        let wait = home.step(true).unwrap_or(Duration::from_secs(1));
        let _ = home.woken.recv_timeout(wait);
    }
    assert_eq!(home.reading.state(false).1, Reason::NoHelper);
    assert_eq!(home.counts(), (0, 0, 2));
    works.store(true, Ordering::SeqCst);
    home.reading.read_now();
    home.read();
    assert_eq!((home.counts(), home.state()), ((2, 0, 0), State::Current));
}

/// Something is done to the files while one of them is being read: `meanwhile` runs when the
/// helper is started for it.
fn read_while(name: &str, meanwhile: impl Fn(&Path) + Send + 'static) -> Home {
    let place = Arc::new(Mutex::new(None::<PathBuf>));
    let theirs = Arc::clone(&place);
    let mut home = Home::with(&[(name, "armadillo")], move || {
        if let Some(home) = theirs.lock().unwrap().take() {
            meanwhile(&home);
        }
        Worker::spawn(Path::new(PROGRAM), Kind::Own)
    });
    *place.lock().unwrap() = Some(home.path(""));
    home.read();
    home
}

#[test]
fn a_file_that_moves_or_changes_while_it_is_read_keeps_no_text() {
    let mut hidden = read_while("Taxes/a.txt", |home| {
        fs::rename(home.join("Taxes"), home.join(".Taxes")).unwrap();
    });
    assert_eq!((hidden.counts(), hidden.found("armadillo")), ((0, 0, 1), false));
    let mut changed = read_while("a.txt", |home| write(&home.join("a.txt"), "pangolin"));
    assert_eq!((changed.counts(), changed.found("armadillo")), ((0, 0, 1), false));
    let mut key = read_while("a/a.txt", |home| write(&home.join("a/.gpg-id"), "x"));
    assert_eq!((key.counts(), key.found("armadillo")), ((0, 0, 1), false));
}

#[test]
fn a_folder_excluded_while_a_file_in_it_is_read_keeps_no_text() {
    let mut home = Home::new(&[("Taxes/a.txt", "armadillo")]);
    home.send();
    let excluded = policy(&home.path(""), &[home.path("Taxes")]);
    home.engine.set_policy(&excluded, b"").unwrap();
    home.woken.recv_timeout(Duration::from_secs(20)).unwrap();
    home.read();
    assert_eq!((home.counts(), home.found("armadillo")), ((0, 0, 0), false));
}

#[test]
fn a_name_that_is_no_document_any_more_loses_its_text() {
    let mut home = Home::new(&[("a.txt", "armadillo"), ("b.txt", "pangolin")]);
    home.read();
    let store = &home.engine.store;
    let (root, a) = (
        store.find(&home.path("")).unwrap().unwrap(),
        store.find(&home.path("a.txt")).unwrap().unwrap(),
    );
    fs::rename(home.path("a.txt"), home.path("a.png")).unwrap();
    let generation = store.generation().unwrap();
    store.move_row(a, root, b"a.png", generation).unwrap();
    home.event("a.png");
    home.read();
    assert!(!home.found("armadillo") && home.found("pangolin"));
    assert!(
        home.engine.store.owes_texts(),
        "for the next checkpoint to delete"
    );
    assert_eq!(home.counts(), (1, 0, 0));
}

#[test]
fn names_are_looked_through_again_only_now_and_then() {
    let mut home = Home::new(&[("a.txt", "armadillo")]);
    home.reading.limits.search = Duration::from_millis(1500);
    home.read();
    write(&home.path("b.txt"), "pangolin");
    home.event("b.txt");
    home.read();
    assert!(!home.found("pangolin"));
    let wait = home.step(true).expect("a next time");
    assert!(wait <= Duration::from_millis(1500));
    std::thread::sleep(wait);
    home.read();
    assert!(home.found("pangolin"));
}

#[test]
fn a_damaged_text_index_is_made_again_and_names_stay() {
    let mut home = Home::new(&[("a.txt", "armadillo")]);
    home.read();
    // What a damaged page can look like: something else than what was stored.
    let db = rusqlite::Connection::open(home.dir.path("content.sqlite")).unwrap();
    db.execute("UPDATE docs SET grp = x'ff'", []).unwrap();
    drop(db);
    write(&home.path("b.txt"), "pangolin");
    home.event("b.txt");
    home.read();
    assert!(home.found("armadillo") && home.found("pangolin"));
    assert_eq!(home.counts(), (2, 0, 0));
    assert!(home.engine.store.find(&home.path("a.txt")).unwrap().is_some());

    // But not over and over.
    let db = rusqlite::Connection::open(home.dir.path("content.sqlite")).unwrap();
    db.execute("UPDATE docs SET grp = x'ff'", []).unwrap();
    drop(db);
    home.event("b.txt");
    home.read();
    assert!(home.step(true).unwrap() > Duration::from_secs(60));
    assert_eq!(home.reading.state(false), (State::Error, Reason::IndexError));
}

#[test]
fn a_home_folder_for_keys_is_not_read_and_the_status_says_why() {
    let mut home = Home::new(&[(".gpg-id", "x"), ("a.txt", "armadillo")]);
    home.read();
    assert_eq!(home.counts(), (0, 0, 0));
    assert_eq!(home.reading.state(false).1, Reason::PrivateHome);
    assert!(Reason::PrivateHome.text().is_some());
}

/// PDFs have a helper of their own: when only that one can't be started, they wait alone.
#[test]
fn without_the_helper_for_pdfs_all_else_is_read() {
    let works = Arc::new(AtomicBool::new(false));
    // The PDFs are the newest, so they come first.
    let mut home = Home::new(&[("a.txt", "armadillo"), ("b.pdf", "pangolin"), ("c.pdf", "okapi")]);
    let now = Arc::clone(&works);
    home.rewire(move |kind| {
        if kind == Kind::Own || now.load(Ordering::SeqCst) {
            breakable()
        } else {
            Err(io::ErrorKind::NotFound.into())
        }
    });
    let (folder, chosen) = (home.path(""), Arc::clone(&home.chosen));
    home.reading = Reading::new(home.dir.path("content.sqlite"), table(), move || {
        let never = NeverRead::new(&folder, &|_| None)?.if_pdf_can_be_read(true);
        Ok(never.with(&chosen.lock().unwrap(), &table()))
    });
    home.reading.limits = at_once();
    let until = Instant::now() + Duration::from_secs(30);
    while home.reading.state(false).1 != Reason::NoPdfHelper {
        assert!(Instant::now() < until, "{:?}", home.reading.state(false));
        assert_ne!(home.state(), State::Error);
        if home.step(true).is_none_or(|wait| !wait.is_zero()) {
            let _ = home.woken.recv_timeout(Duration::from_millis(100));
        }
    }
    assert!(home.found("armadillo"), "it didn't wait for them");
    assert_eq!(home.counts(), (1, 0, 2), "they wait, and nothing is blamed");

    // Taken out, they aren't missed.
    home.chosen.lock().unwrap().types = Some(vec![Group::Text]);
    home.reading.never_changed();
    let (_, why) = home.reading.state(false);
    assert_ne!(why, Reason::NoPdfHelper, "at once, not when it next reads");
    home.read();
    assert_eq!(home.reading.state(false), (State::Current, Reason::None));
    home.chosen.lock().unwrap().types = None;
    home.reading.never_changed();

    works.store(true, Ordering::SeqCst);
    home.reading.read_now();
    home.read();
    assert!(home.found("pangolin") && home.found("okapi"));
    assert_eq!(home.reading.state(false), (State::Current, Reason::None));
}

/// Without Landlock (or `pdftotext`) PDFs aren't even opened, texts read earlier go, and the status
/// says so to those who would have them read.
#[test]
fn where_pdfs_can_not_be_read_safely_they_are_not_read_at_all() {
    let started = Arc::new(Mutex::new(Vec::new()));
    let mut home = Home::new(&[("a.txt", "armadillo"), ("b.pdf", "pangolin")]);
    let kinds = Arc::clone(&started);
    home.rewire(move |kind| {
        kinds.lock().unwrap().push(kind);
        breakable()
    });
    let possible = Arc::new(AtomicBool::new(false));
    let (folder, chosen, now) = (home.path(""), Arc::clone(&home.chosen), Arc::clone(&possible));
    home.reading = Reading::new(home.dir.path("content.sqlite"), table(), move || {
        let never = NeverRead::new(&folder, &|_| None)?.if_pdf_can_be_read(now.load(Ordering::SeqCst));
        Ok(never.with(&chosen.lock().unwrap(), &table()))
    });
    home.reading.limits = at_once();

    home.read();
    assert!(home.found("armadillo") && !home.found("pangolin"));
    assert_eq!(home.counts(), (1, 0, 0), "it isn't waiting either");
    assert_eq!(
        *started.lock().unwrap(),
        [Kind::Own],
        "no helper was asked for it"
    );
    assert_eq!(home.reading.state(false), (State::Current, Reason::NoPdf));

    possible.store(true, Ordering::SeqCst);
    home.reading.never_changed();
    home.read();
    assert!(home.found("armadillo") && home.found("pangolin"));
    assert_eq!(home.reading.state(false), (State::Current, Reason::None));
    assert!(started.lock().unwrap().contains(&Kind::Pdf));

    possible.store(false, Ordering::SeqCst);
    home.reading.never_changed();
    home.read();
    assert!(home.found("armadillo") && !home.found("pangolin"));

    // Nobody misses what they didn't choose.
    home.chosen.lock().unwrap().types = Some(vec![Group::Text]);
    home.reading.never_changed();
    home.read();
    assert_eq!(home.reading.state(false), (State::Current, Reason::None));
}

#[test]
fn a_rebuilt_names_index_keeps_the_texts() {
    let mut home = Home::new(&[("a.txt", "armadillo"), ("b.txt", "pangolin")]);
    home.read();
    let p = policy(&home.path(""), &[]);
    let store = Store::open_with(&home.dir.path("other.sqlite"), table()).unwrap();
    // The text index belongs to one names index at a time.
    home.engine.store.detach_content().unwrap();
    home.engine = Engine::start(store, &p, FakeNotify::default(), b"", &[]).unwrap();
    drain(&mut home.engine, &Allow);
    let content = home.dir.path("content.sqlite");
    home.engine.store.attach_content(&content).unwrap();
    home.reading = reading(content, &home.path(""), &home.chosen);
    home.read();
    assert!(home.found("armadillo") && home.found("pangolin"));
    assert_eq!(home.reading.tally(), None, "none was read again");
}

#[test]
fn numbers_become_states_and_reasons() {
    for state in [
        State::Off,
        State::Waiting,
        State::Reading,
        State::Current,
        State::Full,
        State::Paused,
        State::Error,
    ] {
        assert_eq!(State::from_number(state as u8), state);
    }
    for reason in [
        Reason::None,
        Reason::NoHelper,
        Reason::NoIndex,
        Reason::IndexError,
        Reason::PrivateHome,
        Reason::NotDeleted,
        Reason::NoPdf,
        Reason::NoPdfHelper,
    ] {
        assert_eq!(Reason::from_number(reason as u8), reason);
    }
    assert_eq!(State::from_number(200), State::Off);
}

/// Does to the text index what a bad disk can do.
fn damage(home: &Home, sql: &str) {
    let db = rusqlite::Connection::open(home.dir.path("content.sqlite")).unwrap();
    db.execute_batch(sql).unwrap();
}

/// An index that is up to date is hardly read by the writer, so a search meets damage first.
#[test]
fn damage_that_a_search_meets_has_the_index_made_again() {
    let mut home = Home::new(&[("a.txt", "armadillo"), ("b.txt", "pangolin")]);
    home.read();
    let gate = Gate::new(&home.dir.path("index.sqlite"));
    home.engine.store.let_in(Arc::clone(&gate));
    let content = home.dir.path("content.sqlite");
    home.engine.store.attach_content(&content).unwrap();
    let place = home.path("");
    let search = TextSearch::start(gate, Box::new(move |_| NeverRead::new(&place, &|_| None))).unwrap();
    let rules = Arc::new(Rules::new(vec![home.path("")], Vec::new(), false));
    let ask = || {
        let asked = search.ask(
            &parse("armadillo"),
            (20, true),
            &rules,
            &Arc::default(),
            Instant::now(),
        );
        asked.merge(Vec::new(), 20)
    };
    let snippet = |shown: &[Shown]| shown.first().and_then(|s| s.snippet.clone());
    for _ in 0..200 {
        if snippet(&ask()).is_some() {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    damage(&home, "UPDATE bodies SET text = CAST(x'ff' AS TEXT)");
    // Found, but its text can't be read. A busy computer may not get that far in time.
    for _ in 0..20 {
        assert_eq!(snippet(&ask()), None);
        std::thread::sleep(Duration::from_millis(10));
    }
    home.read();
    for _ in 0..200 {
        if snippet(&ask()).is_some() {
            return;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    panic!("the text is still damaged");
}

#[test]
fn a_text_that_can_t_be_deleted_ends_neither_the_names_nor_the_reading() {
    let mut home = Home::new(&[("a.txt", "armadillo"), ("b.txt", "pangolin")]);
    home.read();
    // Not UTF-8 any more: noticed when it is to be deleted, as its file has changed.
    damage(&home, "UPDATE bodies SET text = CAST(x'ff' AS TEXT)");
    write(&home.path("a.txt"), "capybara");
    home.event("a.txt");
    write(&home.path("c.txt"), "narwhal");
    home.event("c.txt");
    assert!(home.engine.store.find(&home.path("c.txt")).unwrap().is_some());
    let e = home.engine.take_texts_error().expect("an error of the texts");
    assert!(home.engine.take_texts_error().is_none() && !home.engine.store.has_content());
    home.reading.broke(&home.engine.store, &e);
    home.read();
    for word in ["capybara", "pangolin", "narwhal"] {
        assert!(home.found(word), "{word}");
    }

    // The second time that day it isn't made again, but names go on, and so does stopping.
    damage(&home, "UPDATE bodies SET text = CAST(x'ff' AS TEXT)");
    write(&home.path("a.txt"), "dugong");
    home.event("a.txt");
    let e = home.engine.take_texts_error().expect("an error of the texts");
    home.reading.broke(&home.engine.store, &e);
    assert_eq!(home.reading.state(false), (State::Error, Reason::IndexError));
    write(&home.path("d.txt"), "okapi");
    home.event("d.txt");
    assert!(home.engine.store.find(&home.path("d.txt")).unwrap().is_some());
    home.engine.flush_deleted().unwrap();
    assert!(home.engine.take_texts_error().is_none());
}

#[test]
fn numbers_that_can_t_be_counted_are_not_asked_for_all_the_time() {
    let mut home = Home::new(&[("a.txt", "armadillo")]);
    damage(&home, "DROP TABLE pending");
    home.step(false);
    assert!(home.reading.numbers(&home.engine.store).is_err());
    let wait = home.reading.count_in().expect("another try");
    assert!(wait > Duration::from_millis(500), "{wait:?}");
}

#[test]
fn reading_comes_back_after_the_text_index_could_not_be_made_again() {
    use std::os::unix::fs::PermissionsExt;
    let mut home = Home::new(&[("a.txt", "armadillo"), ("b.txt", "pangolin")]);
    home.read();
    let folder = home.dir.0.clone();
    let mode = |mode| fs::set_permissions(&folder, fs::Permissions::from_mode(mode)).unwrap();
    let before = fs::metadata(&folder).unwrap().permissions().mode();
    damage(&home, "UPDATE docs SET grp = x'ff'");
    write(&home.path("b.txt"), "narwhal");
    home.event("b.txt");
    // Others could write there, so no index is made or opened.
    mode(0o777);
    common::wait_for("the error", || {
        home.step(true);
        home.reading.state(false) == (State::Error, Reason::IndexError)
    });
    assert!(!home.engine.store.has_content());
    // A file that changes meanwhile, without the index noticing.
    write(&home.path("a.txt"), "capybara");
    home.event("a.txt");
    mode(before);
    // As after the wait of ten minutes.
    home.reading.read_now();
    home.read();
    assert!(home.found("capybara") && home.found("narwhal") && !home.found("armadillo"));
    assert_eq!((home.counts(), home.state()), ((2, 0, 0), State::Current));
}

#[test]
fn a_text_index_detached_for_a_while_lets_go_of_what_changed() {
    let mut home = Home::new(&[("a.txt", "armadillo"), ("b.txt", "pangolin")]);
    home.read();
    let full = rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_FULL);
    let e = rusqlite::Error::SqliteFailure(full, None).into();
    home.reading.broke(&home.engine.store, &e);
    assert!(!home.engine.store.has_content());
    assert_eq!(home.reading.numbers(&home.engine.store).unwrap().1, 0);
    assert!(home.step(true).unwrap() > Duration::from_secs(60));
    write(&home.path("a.txt"), "capybara");
    home.event("a.txt");
    fs::remove_file(home.path("b.txt")).unwrap();
    home.event("b.txt");
    home.reading.read_now();
    home.read();
    assert!(home.found("capybara") && !home.found("armadillo") && !home.found("pangolin"));
    assert_eq!(home.counts(), (1, 0, 0));
}

#[test]
fn time_for_files_that_are_never_read_counts_as_looking() {
    // How long it waits before the next look, with 300 files in `folder`: the least of three.
    let wait = |folder: &str| {
        let names: Vec<String> = (0..300).map(|i| format!("{folder}/{i}.txt")).collect();
        let files: Vec<(&str, &str)> = names.iter().map(|n| (n.as_str(), "")).collect();
        let mut home = Home::new(&files);
        home.read();
        home.reading.limits.share = 10_000;
        let mut one = |i: usize| {
            write(&home.path(&format!("{i}.png")), "");
            home.event(&format!("{i}.png"));
            // For the look before.
            home.reading.read_now();
            home.read();
            write(&home.path(&format!("{i}-2.png")), "");
            home.event(&format!("{i}-2.png"));
            home.step(true).expect("a next time")
        };
        (0..3).map(&mut one).min().unwrap()
    };
    // Those that were read are only names in a list; the others are looked for on the disk.
    let (read, refused) = (wait("texts"), wait("passwords"));
    assert!(refused > read * 3, "{read:?} {refused:?}");
}

#[test]
fn dropping_it_gives_up_the_file_under_way() {
    let mut home = Home::with(&[("slow.txt", "spin")], breakable);
    home.send();
    common::wait_until_read(&home.path("slow.txt"));
    let content = home.dir.path("content.sqlite");
    let place = home.path("");
    home.reading = reading(content, &place, &home.chosen);
    let dropped = Instant::now();
    home.woken.recv_timeout(Duration::from_secs(20)).unwrap();
    assert!(
        dropped.elapsed() < Duration::from_secs(2),
        "{:?}",
        dropped.elapsed()
    );
    home.readers.forget();
    // The file isn't blamed.
    assert_eq!((home.counts(), home.doc("slow.txt")), ((0, 0, 1), None));
}

#[test]
fn an_answer_to_the_one_before_is_not_taken() {
    let go = Arc::new(AtomicBool::new(false));
    let theirs = Arc::clone(&go);
    let mut home = Home::with(&[("a.txt", "armadillo")], move || {
        while !theirs.load(Ordering::SeqCst) {
            std::thread::sleep(Duration::from_millis(5));
        }
        breakable()
    });
    home.send();
    // Off and on again, before the first file was given up.
    home.reading = reading(home.dir.path("content.sqlite"), &home.path(""), &home.chosen);
    home.send();
    go.store(true, Ordering::SeqCst);
    for _ in 0..2 {
        home.woken.recv_timeout(Duration::from_secs(20)).unwrap();
        home.step(true);
    }
    assert!(home.found("armadillo"));
    let third = home.woken.recv_timeout(Duration::from_millis(700));
    assert!(third.is_err(), "it was read once more");
}

#[test]
fn a_file_whose_row_moves_while_it_is_read_keeps_no_text() {
    let mut home = Home::new(&[("a.txt", "armadillo")]);
    home.send();
    let store = &home.engine.store;
    let root = store.find(&home.path("")).unwrap().unwrap();
    let a = store.find(&home.path("a.txt")).unwrap().unwrap();
    // The names index says so first; at the old name on disk everything is as it was.
    store
        .move_row(a, root, b"b.txt", store.generation().unwrap())
        .unwrap();
    home.woken.recv_timeout(Duration::from_secs(20)).unwrap();
    home.step(false);
    assert_eq!((home.counts(), home.found("armadillo")), ((0, 0, 1), false));
}

#[test]
fn the_helper_goes_when_there_is_nothing_more_to_read() {
    let pid = Arc::new(AtomicUsize::new(0));
    let theirs = Arc::clone(&pid);
    let mut home = Home::with(&[("a.txt", "armadillo")], move || {
        let worker = breakable()?;
        theirs.store(worker.pid() as usize, Ordering::SeqCst);
        Ok(worker)
    });
    home.read();
    let pid = pid.load(Ordering::SeqCst) as libc::pid_t;
    // SAFETY: takes numbers only; asks whether there is such a process.
    common::wait_for("the helper to go", || unsafe { libc::kill(pid, 0) } != 0);
}

#[test]
fn numbers_are_not_counted_after_each_step_over_refused_files() {
    let names: Vec<String> = (0..450).map(|i| format!("passwords/{i}.txt")).collect();
    let files: Vec<(&str, &str)> = names.iter().map(|n| (n.as_str(), "")).collect();
    let mut home = Home::new(&files);
    home.reading.numbers(&home.engine.store).unwrap();
    let mut steps = 0;
    while home.step(true) == Some(Duration::ZERO) {
        steps += 1;
        let wait = home.reading.count_in().expect("they have changed");
        assert!(!wait.is_zero(), "step {steps}");
    }
    assert!(steps >= 3, "{steps}");
    // And they are right at the end.
    assert_eq!(home.state(), State::Current);
    assert_eq!(home.reading.count_in(), None);
}

#[test]
fn damage_in_the_names_does_not_delete_the_texts() {
    for damage in [
        "UPDATE entries SET mtime = 'x' WHERE raw = CAST('c.txt' AS BLOB)",
        // A folder's name, which only the path of a file in it meets.
        "UPDATE entries SET raw = 'folder' WHERE raw = CAST('folder' AS BLOB)",
    ] {
        let mut home = Home::new(&[("a.txt", "armadillo"), ("folder/b.txt", "pangolin")]);
        home.read();
        write(&home.path("c.txt"), "narwhal");
        home.event("c.txt");
        write(&home.path("folder/b.txt"), "pangolin two");
        home.engine.reindex().unwrap();
        drain(&mut home.engine, &Allow);
        let db = rusqlite::Connection::open(home.dir.path("index.sqlite")).unwrap();
        assert_eq!(db.execute(damage, []).unwrap(), 1);
        drop(db);
        home.reading.read_now();
        common::wait_for("the error", || {
            home.step(true);
            home.reading.state(false) == (State::Error, Reason::IndexError)
        });
        let db = rusqlite::Connection::open(home.dir.path("content.sqlite")).unwrap();
        let texts: i64 = db
            .query_row("SELECT count(*) FROM bodies WHERE text = 'armadillo'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(texts, 1, "{damage}");
    }
}

#[test]
fn a_detached_index_comes_back_on_battery_too() {
    let mut home = Home::new(&[("a.txt", "armadillo"), ("b.txt", "pangolin")]);
    home.read();
    let full = rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_FULL);
    let e = rusqlite::Error::SqliteFailure(full, None).into();
    home.reading.broke(&home.engine.store, &e);
    // It says when, though it may not read.
    assert!(home.step(false).unwrap() > Duration::from_secs(60));
    fs::remove_file(home.path("b.txt")).unwrap();
    home.event("b.txt");
    // As after the wait.
    home.reading.read_now();
    assert_eq!(home.step(false), None);
    assert!(home.engine.store.has_content());
    while home.engine.store.owes_texts() {
        home.engine.needs_checkpoint = true;
        home.engine.flush_deleted().unwrap();
    }
    assert!(home.found("armadillo") && !home.found("pangolin"));
}
