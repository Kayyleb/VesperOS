//! texts_clean.rs
//!
//! When the index of documents' texts is cleaned of the last traces of deleted words
//! (`Store::clean_texts`; how, is in `content_cjk.rs`): at most once a week, idle on AC power with
//! nothing left to read, or once on any power when the user has less of their files searched.
//!
//! Author: Kayyleb
//! Created: 2026-12-27
//! License: GPL-3.0-or-later

mod common;

use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use common::{Allow, FakeNotify, TempDir, changed, drain};
use vesper_search::content::{Due, Identity};
use vesper_search::live::{Engine, Never};
use vesper_search::never_read::NeverRead;
use vesper_search::policy::Policy;
use vesper_search::store::{CLEAN_EVERY, Cleaning, Store};

/// A Unix time to count from.
const NOW: i64 = 1_800_000_000;
const WEEK: i64 = CLEAN_EVERY.as_secs() as i64;

/// The names index of `n` files, with the texts' beside it.
fn store(t: &TempDir, n: i64) -> Store {
    let s = Store::open(&t.path("index.sqlite")).unwrap();
    let g = s.begin_crawl().unwrap();
    let root = s.upsert_root(Path::new("/r"), g).unwrap();
    for i in 0..n {
        let stat = vesper_search::store::Stat {
            dev: 1,
            is_dir: false,
            size: 1,
            mtime: 1000,
            ino: 10 + i as u64,
        };
        s.put(root, format!("{i}.txt").as_bytes(), &stat, g).unwrap();
    }
    s.attach_content(&t.path("content.sqlite")).unwrap();
    s
}

fn file(s: &Store, i: i64) -> i64 {
    s.find(&PathBuf::from(format!("/r/{i}.txt"))).unwrap().unwrap()
}

fn put(s: &Store, i: i64, seed: u64) {
    let identity = Identity {
        dev: 1,
        ino: 10 + i as u64,
        size: 1,
        mtime_ns: 1000 * 1_000_000_000,
        ..Identity::default()
    };
    s.put_text(file(s, i), &identity, "text", 1, &words(seed, "a"))
        .unwrap();
}

/// 1,500 generated words that begin with `start`: enough for several pages of the index, so that a
/// clean-up takes more than one step.
fn words(seed: u64, start: &str) -> String {
    let mut n = seed + 1;
    let mut out = String::new();
    for _ in 0..1500 {
        out.push_str(start);
        for _ in 0..8 {
            n = n
                .wrapping_mul(6_364_136_223_846_793_005)
                .wrapping_add(1_442_695_040_888_963_407);
            out.push(char::from(b'a' + (n >> 33) as u8 % 16));
        }
        out.push(' ');
    }
    out
}

/// A clean-up from its first step at `now`; how it ended.
fn clean(s: &Store, now: i64) -> Cleaning {
    (0..10_000)
        .map(|_| s.clean_texts(16, now).unwrap())
        .find(|step| *step != Cleaning::More)
        .unwrap()
}

#[test]
fn a_clean_up_begins_at_most_once_a_week_and_only_after_a_delete() {
    let t = TempDir::new();
    let s = store(&t, 40);
    let due = |now: i64| s.texts_due(now).unwrap();
    (0..40).for_each(|i| put(&s, i, i as u64));
    assert_eq!(s.content_totals().unwrap().0, 40);
    assert_eq!(due(NOW), Due::No, "nothing was deleted");
    s.delete_text(file(&s, 0)).unwrap();
    assert_eq!(due(NOW), Due::Idle);
    assert_eq!(clean(&s, NOW), Cleaning::Clean);
    assert_eq!(due(NOW + WEEK), Due::No, "clean");

    // The next begins a week later. A new text for the same file deletes the old one.
    put(&s, 1, 100);
    assert_eq!(due(NOW + WEEK - 1), Due::No);
    assert_eq!(due(NOW - 1), Due::Idle, "the clock was set back");
    let next = NOW + WEEK;
    assert_eq!(due(next), Due::Idle);
    // Stopped: it goes on whenever it can, and its week counts from when it began.
    assert_eq!(s.clean_texts(1, next).unwrap(), Cleaning::More);
    s.detach_content().unwrap();
    assert_eq!(due(next + 1), Due::No, "closed");
    s.attach_content(&t.path("content.sqlite")).unwrap();
    assert_eq!(due(next + 1), Due::Idle, "under way");
    // What goes meanwhile is left for the next.
    s.delete_text(file(&s, 2)).unwrap();
    assert_eq!(clean(&s, next + 5 * WEEK / 7), Cleaning::Owed);
    assert_eq!(due(next + WEEK - 1), Due::No);
    assert_eq!(due(next + WEEK), Due::Idle);
}

#[test]
fn one_that_is_asked_for_runs_once_at_once() {
    let t = TempDir::new();
    let s = store(&t, 40);
    let due = |now: i64| s.texts_due(now).unwrap();
    (0..40).for_each(|i| put(&s, i, i as u64));
    assert_eq!(s.content_totals().unwrap().0, 40);
    s.delete_text(file(&s, 0)).unwrap();
    assert_eq!(clean(&s, NOW), Cleaning::Clean);
    // Though there was one just now.
    s.delete_text(file(&s, 1)).unwrap();
    assert_eq!(due(NOW + 1), Due::No);
    s.clean_texts_soon().unwrap();
    assert_eq!(due(NOW + 1), Due::Now);
    assert_eq!(s.clean_texts(1, NOW + 1).unwrap(), Cleaning::More);
    // Kept when the daemon stops halfway.
    s.detach_content().unwrap();
    s.attach_content(&t.path("content.sqlite")).unwrap();
    assert_eq!(due(NOW + 2), Due::Now);
    // Traces that are left by what goes meanwhile don't have it begin again.
    s.delete_text(file(&s, 2)).unwrap();
    assert_eq!(clean(&s, NOW + 2), Cleaning::Owed);
    assert_eq!(due(NOW + 2), Due::No);
    assert_eq!(due(NOW + 1 + WEEK), Due::Idle);

    // Asked again while one is under way: that one may have passed the words already.
    let later = NOW + 2 * WEEK;
    assert_eq!(s.clean_texts(1, later).unwrap(), Cleaning::More);
    s.delete_text(file(&s, 3)).unwrap();
    s.clean_texts_soon().unwrap();
    assert_eq!(due(later), Due::Now);
    assert_eq!(clean(&s, later), Cleaning::Owed);
    assert_eq!(due(later), Due::Now);
    assert_eq!(clean(&s, later), Cleaning::Clean);
    assert_eq!(due(later), Due::No);
    // With nothing to clean it is over after a look.
    s.clean_texts_soon().unwrap();
    assert_eq!(clean(&s, later), Cleaning::Clean);
    assert_eq!(due(later), Due::No);
}

struct Home {
    t: TempDir,
    engine: Engine<FakeNotify>,
}

fn policy(home: &Path) -> Policy {
    Policy {
        content: true,
        ..Policy::default_for(home, b"")
    }
}

impl Home {
    /// Documents in `kept` and `gone`; the words of those in `gone` begin with `qz`.
    fn new() -> Home {
        let t = TempDir::new();
        for (dir, start) in [("kept", "a"), ("gone", "qz")] {
            for i in 0..20 {
                fs::write(t.file(&format!("home/{dir}/{i}.txt")), words(i, start)).unwrap();
            }
        }
        let engine = Home::engine(&t, &policy(&t.path("home")));
        let home = Home { t, engine };
        for (dir, start) in [("kept", "a"), ("gone", "qz")] {
            for i in 0..20 {
                let path = home.path(&format!("{dir}/{i}.txt"));
                let id = home.engine.store.find(&path).unwrap().unwrap();
                let identity = Identity::of(&path).unwrap();
                let text = words(i, start);
                home.engine
                    .store
                    .put_text(id, &identity, "text", 1, &text)
                    .unwrap();
            }
        }
        home
    }

    fn engine(t: &TempDir, policy: &Policy) -> Engine<FakeNotify> {
        let store = Store::open(&t.path("index.sqlite")).unwrap();
        let mut e = Engine::start(store, policy, FakeNotify::default(), b"", &[]).unwrap();
        drain(&mut e, &Allow);
        e.store.attach_content(&t.path("content.sqlite")).unwrap();
        let home = t.path("home");
        e.follow_texts(move || NeverRead::new(&home, &|_| None));
        e
    }

    fn path(&self, name: &str) -> PathBuf {
        self.t.path("home").join(name)
    }

    /// All texts that have to go do, as in the daemon's rounds.
    fn settle(&mut self) {
        let until = Instant::now() + Duration::from_secs(20);
        while self.engine.settle() == Some(Duration::ZERO) || self.engine.store.owes_texts() {
            assert!(Instant::now() < until);
            self.engine.needs_checkpoint = true;
            self.engine.flush_deleted().unwrap();
        }
    }

    fn clean(&mut self) {
        while !self.engine.clean_texts(NOW) {
            assert!(self.engine.take_texts_error().is_none());
        }
    }

    /// Pages of the index whose key still has a word of `gone`.
    fn traces(&self) -> i64 {
        rusqlite::Connection::open(self.t.path("content.sqlite"))
            .unwrap()
            .query_row(
                "SELECT count(*) FROM texts_idx WHERE instr(term, CAST('qz' AS BLOB)) > 0",
                [],
                |r| r.get(0),
            )
            .unwrap()
    }
}

#[test]
fn the_weekly_one_waits_until_nothing_else_is_to_be_done() {
    let mut home = Home::new();
    home.settle();
    let kept = home.engine.store.find(&home.path("kept")).unwrap().unwrap();
    assert!(
        !home.engine.may_clean_texts(&Allow, NOW, false),
        "nothing was deleted"
    );
    fs::remove_file(home.path("kept/1.txt")).unwrap();
    home.engine.queue(vec![changed(kept, b"1.txt")]);
    home.engine.apply().unwrap();
    home.settle();
    assert!(home.engine.may_clean_texts(&Allow, NOW, false));
    assert!(!home.engine.must_clean_texts(NOW));

    assert!(
        !home.engine.may_clean_texts(&Never, NOW, false),
        "battery or in use"
    );
    assert!(
        !home.engine.may_clean_texts(&Allow, NOW, true),
        "documents to read"
    );
    home.engine.paused = true;
    assert!(!home.engine.may_clean_texts(&Allow, NOW, false), "paused");
    home.engine.paused = false;
    home.engine.queue(vec![changed(kept, b"2.txt")]);
    assert!(!home.engine.may_clean_texts(&Allow, NOW, false), "an event waits");
    home.engine.apply().unwrap();
    home.engine.reindex().unwrap();
    assert!(!home.engine.may_clean_texts(&Allow, NOW, false), "a walk may run");
    drain(&mut home.engine, &Allow);
    home.settle();
    home.clean();
    assert!(!home.engine.may_clean_texts(&Allow, NOW + WEEK, false));
}

/// On battery, paused and with documents to read; and none is read before.
#[test]
fn a_folder_that_isnt_searched_any_more_has_its_words_cleaned_at_once() {
    let mut home = Home::new();
    home.settle();
    let mut less = policy(&home.path(""));
    less.excludes.push(home.path("gone"));
    home.engine.paused = true;
    home.engine.set_policy(&less, b"").unwrap();
    assert!(home.engine.must_clean_texts(NOW));
    assert!(
        !home.engine.may_clean_texts(&Never, NOW, true),
        "the texts are there still"
    );
    home.settle();
    let left = home.traces();
    assert!(left > 0 || rusqlite::version_number() >= 3_055_000);
    assert!(home.engine.may_clean_texts(&Never, NOW, true));
    home.clean();
    assert_eq!(home.traces(), 0);
    assert!(!home.engine.must_clean_texts(NOW));
    let bytes = fs::read(home.t.path("content.sqlite")).unwrap();
    let word = &words(3, "qz")[..10];
    assert!(!bytes.windows(10).any(|w| w == word.as_bytes()));

    // More of the files, or the same: nothing to clean.
    home.engine.set_policy(&less, b"").unwrap();
    home.engine.set_policy(&policy(&home.path("")), b"").unwrap();
    assert!(!home.engine.must_clean_texts(NOW));
}

/// The daemon ends before the text index was told that less is searched: right after the change,
/// while that index is closed for an error, or in a session in which a clean-up failed.
#[test]
fn a_clean_up_at_once_isnt_forgotten_by_a_stop() {
    let failed = |home: &mut Home| {
        let c = rusqlite::Connection::open(home.t.path("content.sqlite")).unwrap();
        c.execute_batch("ALTER TABLE meta RENAME TO away").unwrap();
        assert!(!home.engine.clean_texts(NOW));
        assert!(home.engine.take_texts_error().is_some());
        c.execute_batch("ALTER TABLE away RENAME TO meta").unwrap();
        drop(c);
        let content = home.t.path("content.sqlite");
        home.engine.store.attach_content(&content).unwrap();
    };
    let closed = |home: &mut Home| home.engine.store.detach_content().unwrap();
    let nothing = |_: &mut Home| ();
    for before in [&nothing as &dyn Fn(&mut Home), &closed, &failed] {
        let mut home = Home::new();
        home.settle();
        before(&mut home);
        let mut less = policy(&home.path(""));
        less.excludes.push(home.path("gone"));
        home.engine.set_policy(&less, b"").unwrap();
        let Home { t, engine } = home;
        drop(engine);
        let engine = Home::engine(&t, &less);
        let mut home = Home { t, engine };
        assert!(home.engine.must_clean_texts(NOW));
        home.settle();
        home.clean();
        assert_eq!(home.traces(), 0);
        // Told, and told once.
        let Home { t, engine } = home;
        drop(engine);
        assert!(!Home::engine(&t, &less).must_clean_texts(NOW));
    }
}

/// Files that change all the time don't hold it up once it has begun: no document is read before.
#[test]
fn one_that_is_asked_for_goes_on_while_files_change() {
    let mut home = Home::new();
    home.settle();
    let kept = home.engine.store.find(&home.path("kept")).unwrap().unwrap();
    let file = home.engine.store.find(&home.path("kept/1.txt")).unwrap().unwrap();
    assert!(home.engine.store.delete_text(file).unwrap());
    home.engine.store.clean_texts_soon().unwrap();
    home.engine.queue(vec![changed(kept, b"2.txt")]);
    assert!(!home.engine.may_clean_texts(&Never, NOW, false), "not begun");
    home.engine.apply().unwrap();
    home.settle();
    assert_eq!(home.engine.store.clean_texts(1, NOW).unwrap(), Cleaning::More);
    home.engine.queue(vec![changed(kept, b"2.txt")]);
    assert!(home.engine.may_clean_texts(&Never, NOW, false));
}

/// The old keys are in the WAL until it is emptied, also after a crash just before that.
#[test]
fn a_clean_up_ends_with_an_empty_wal() {
    let mut home = Home::new();
    home.settle();
    let copy = home.t.dir("copy");
    let files = [
        "index.sqlite",
        "index.sqlite-wal",
        "content.sqlite",
        "content.sqlite-wal",
    ];
    let store = &home.engine.store;
    let delete = |name: &str| {
        let id = store.find(&home.path(name)).unwrap().unwrap();
        assert!(store.delete_text(id).unwrap());
    };
    delete("kept/1.txt");
    while store.clean_texts(64, NOW).unwrap() == Cleaning::More {}
    for name in files {
        fs::copy(home.t.path(name), copy.join(name)).unwrap();
    }
    let after = Store::open(&copy.join("index.sqlite")).unwrap();
    after.take_deleted();
    after.attach_content(&copy.join("content.sqlite")).unwrap();
    assert!(after.take_deleted(), "a checkpoint is owed");

    delete("kept/2.txt");
    store.clean_texts_soon().unwrap();
    home.clean();
    let wal = fs::metadata(home.t.path("content.sqlite-wal")).unwrap();
    assert_eq!(wal.len(), 0);
}

/// What counts as less, also if it was changed while no daemon ran.
#[test]
fn less_is_a_folder_skipped_or_removed_or_no_hidden_files() {
    let less = |from: &dyn Fn(&mut Policy, &Path), to: &dyn Fn(&mut Policy, &Path), running: bool| {
        let t = TempDir::new();
        t.file("home/a/x.txt");
        t.file("other/y.txt");
        let (mut old, mut new) = (policy(&t.path("home")), policy(&t.path("home")));
        from(&mut old, &t.0);
        to(&mut new, &t.0);
        let mut e = Home::engine(&t, &old);
        assert!(!e.must_clean_texts(NOW), "at the first start");
        if running {
            e.set_policy(&new, b"").unwrap();
        } else {
            drop(e);
            e = Home::engine(&t, &new);
        }
        e.must_clean_texts(NOW)
    };
    type Change<'a> = &'a dyn Fn(&mut Policy, &Path);
    let same: Change = &|_, _| ();
    let hidden: Change = &|p, _| p.hidden = true;
    let skipped: Change = &|p, t| p.excludes.push(t.join("home/a"));
    let other: Change = &|p, t| p.roots.push(t.join("other"));
    for running in [true, false] {
        assert!(less(same, skipped, running));
        assert!(less(other, same, running));
        assert!(less(hidden, same, running));
        assert!(!less(same, same, running));
        assert!(!less(skipped, same, running));
        assert!(!less(same, other, running));
        assert!(!less(same, hidden, running));
    }
}

/// A clean-up that fails isn't tried over and over, and reading goes on.
#[test]
fn a_failed_one_is_left_for_the_next_start() {
    let mut home = Home::new();
    home.settle();
    home.engine.store.clean_texts_soon().unwrap();
    assert!(home.engine.must_clean_texts(NOW));
    let c = rusqlite::Connection::open(home.t.path("content.sqlite")).unwrap();
    c.execute_batch("DROP TABLE meta").unwrap();
    assert!(!home.engine.clean_texts(NOW));
    assert!(home.engine.take_texts_error().is_some());
    assert!(!home.engine.store.has_content());
    // Nor when the index is there again, as if nothing had happened.
    let content = home.t.path("content.sqlite");
    home.engine.store.delete_content(&content).unwrap();
    home.engine.store.attach_content(&content).unwrap();
    home.engine.store.clean_texts_soon().unwrap();
    assert!(!home.engine.must_clean_texts(NOW));
    assert!(!home.engine.may_clean_texts(&Allow, NOW, false));
}
