//! names_clean.rs
//!
//! The clean-up of the file-name index: FTS5's secure-delete leaves pieces of deleted names
//! (three characters at most) as page keys; `Store::clean_names` takes them out, and the
//! engine runs it when idle on AC with nothing else to do, at most once a week.
//!
//! Author: Kayyleb
//! Created: 2026-12-22
//! License: GPL-3.0-or-later

mod common;

use common::{Allow, FakeNotify, TempDir, changed, drain};
use std::path::Path;
use std::time::{Duration, Instant};
use vesper_search::content::{self, Identity};
use vesper_search::live::{Engine, Event, Never, QUIET, QUIET_MOST};
use vesper_search::policy::Policy;
use vesper_search::query::parse;
use vesper_search::search;
use vesper_search::store::{CLEAN_EVERY, Cleaning, Rewrite, Stat, Store};

/// A Unix time to count from.
const NOW: i64 = 1_800_000_000;
const WEEK: i64 = CLEAN_EVERY.as_secs() as i64;

fn raw(db: &Path) -> rusqlite::Connection {
    rusqlite::Connection::open(db).unwrap()
}

fn meta(db: &Path, key: &str) -> Option<i64> {
    raw(db)
        .query_row("SELECT value FROM meta WHERE key = ?1", [key], |r| r.get(0))
        .ok()
}

/// Generated letters, the same every time.
struct Letters(u64);

impl Letters {
    fn name(&mut self, of: &[u8]) -> Vec<u8> {
        (0..14)
            .map(|_| {
                self.0 = self
                    .0
                    .wrapping_mul(6_364_136_223_846_793_005)
                    .wrapping_add(1_442_695_040_888_963_407);
                of[(self.0 >> 33) as usize % of.len()]
            })
            .collect()
    }
}

fn stat(is_dir: bool, ino: u64) -> Stat {
    Stat {
        dev: 1,
        is_dir,
        size: 1,
        mtime: 1000,
        ino,
    }
}

/// Adds folder `name` under `root` with `n` files; only `gone` names have the letters q, w,
/// x and z. Returns the folder's id.
fn fill(s: &Store, root: i64, name: &str, n: usize, gone: bool, seed: u64) -> i64 {
    let g = s.generation().unwrap();
    s.begin().unwrap();
    let dir = s.put(root, name.as_bytes(), &stat(true, seed), g).unwrap().id;
    let mut letters = Letters(seed);
    for i in 0..n {
        let of: &[u8] = if gone {
            b"qwxz0123456789"
        } else {
            b"abcdefghijklmnop0123456789"
        };
        s.put(dir, &letters.name(of), &stat(false, seed + 1 + i as u64), g)
            .unwrap();
    }
    s.commit().unwrap();
    dir
}

/// That a test has something to clean: SQLite before 3.55 leaves traces of what is deleted.
/// Later ones may leave none; then the rest of the test still holds, with less to show.
fn leaves_traces(any: bool) {
    assert!(any || rusqlite::version_number() >= 3_055_000, "nothing to clean");
}

/// Page keys of the names index with a letter only the deleted names had.
fn traces(db: &Path) -> usize {
    let c = raw(db);
    let mut st = c.prepare("SELECT term FROM names_idx").unwrap();
    st.query_map([], |r| r.get::<_, Vec<u8>>(0))
        .unwrap()
        .filter(|k| k.as_ref().unwrap().iter().any(|b| b"qwxz".contains(b)))
        .count()
}

/// The index matches `entries` (FTS5 compares them with rank 1) and has no made-up row.
fn sound(db: &Path) {
    let c = raw(db);
    c.execute("INSERT INTO names(names, rank) VALUES ('integrity-check', 1)", [])
        .unwrap();
    let (rows, entries): (i64, i64) = c
        .query_row(
            "SELECT (SELECT count(*) FROM names_docsize), (SELECT count(*) FROM entries)",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(rows, entries);
}

fn clean(s: &Store) -> usize {
    (1..10_000)
        .find(|_| s.clean_names(4, NOW).unwrap() != Cleaning::More)
        .unwrap()
}

/// The whole clean-up, begun at `now`.
fn clean_all(s: &Store, now: i64) {
    while s.clean_names(64, now).unwrap() == Cleaning::More {}
    assert_eq!(s.rewrite(|| false).unwrap(), Rewrite::Done);
}

/// Whether nothing is to be done now, later or after a wait.
fn may_clean(e: &Engine<FakeNotify>, now: i64) -> bool {
    e.clean_in(&Allow, now).unwrap().is_some()
}

fn engine(t: &TempDir) -> Engine<FakeNotify> {
    let policy = Policy::default_for(&t.path("home"), b"");
    let store = Store::open(&t.path("index.sqlite")).unwrap();
    let mut e = Engine::start(store, &policy, FakeNotify::default(), b"", &[]).unwrap();
    drain(&mut e, &Never);
    e.quiet = Duration::ZERO;
    e
}

/// How often `what` is in the index's file and its WAL.
fn in_files(db: &Path, what: &[u8]) -> usize {
    let mut wal = db.as_os_str().to_owned();
    wal.push("-wal");
    [db.to_owned(), wal.into()]
        .iter()
        .map(|p| std::fs::read(p).unwrap_or_default())
        .map(|b| b.windows(what.len()).filter(|w| *w == what).count())
        .sum()
}

fn opened(t: &TempDir) -> (Store, i64) {
    let s = Store::open(&t.path("index.sqlite")).unwrap();
    let g = s.begin_crawl().unwrap();
    let root = s.upsert_root(Path::new("/r"), g).unwrap();
    (s, root)
}

#[test]
fn cleaning_the_names_takes_out_the_last_traces_of_deleted_ones() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let (s, root) = opened(&t);
    fill(&s, root, "kept", 8000, false, 1);
    let gone = fill(&s, root, "gone", 1000, true, 100_000);
    assert!(!s.names_due(NOW).unwrap(), "nothing was deleted");
    assert_eq!(clean(&s), 1);
    assert_eq!(meta(&db, "cleaned"), None, "which doesn't count as a clean-up");

    s.delete_subtree(gone).unwrap();
    assert!(s.checkpoint().unwrap());
    leaves_traces(traces(&db) > 0);
    assert!(s.names_due(NOW).unwrap());
    s.take_deleted();
    let steps = clean(&s);
    assert!(steps > 5, "in steps: {steps}");
    assert!(
        s.take_deleted(),
        "a checkpoint is owed: the keys are still in the WAL"
    );
    assert!(s.checkpoint().unwrap());
    assert_eq!(traces(&db), 0);
    sound(&db);

    // An index of one segment, a crash halfway, and a search meanwhile.
    let gone = fill(&s, root, "gone", 1000, true, 200_000);
    fill(&s, root, "xxx-report", 1, false, 300_000);
    s.delete_subtree(gone).unwrap();
    assert_eq!(s.clean_names(1, NOW + WEEK).unwrap(), Cleaning::More);
    drop(s);
    let s = Store::open(&db).unwrap();
    assert!(s.names_due(NOW + WEEK).unwrap(), "one under way goes on");
    let hits = search::search(&s, "xxx", 10, &|_| true).unwrap();
    assert_eq!(hits.len(), 1, "the made-up name is never found");
    clean(&s);
    assert!(s.checkpoint().unwrap());
    assert_eq!(traces(&db), 0);
    sound(&db);
}

#[test]
fn a_clean_up_begins_at_most_once_a_week_and_only_after_a_delete_or_rename() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let (s, root) = opened(&t);
    let g = s.generation().unwrap();
    let id = s.put(root, b"first.txt", &stat(false, 5), g).unwrap().id;
    s.put(root, b"first.txt", &stat(false, 5), g).unwrap();
    assert!(!s.names_due(NOW).unwrap(), "added and seen again");
    s.move_row(id, root, b"second.txt", g).unwrap();
    assert!(s.names_due(NOW).unwrap(), "renamed");
    clean_all(&s, NOW);
    assert!(!s.names_due(NOW + WEEK).unwrap(), "nothing since");
    s.delete_subtree(id).unwrap();
    assert!(!s.names_due(NOW + 1).unwrap());
    assert!(!s.names_due(NOW + WEEK - 1).unwrap());
    assert!(s.names_due(NOW + WEEK).unwrap());
    // Kept over a restart. A clock set back doesn't put it off for good.
    drop(s);
    let s = Store::open(&db).unwrap();
    assert!(!s.names_due(NOW + WEEK - 1).unwrap());
    assert!(s.names_due(NOW - 1).unwrap());
    // A rolled-back delete isn't one.
    clean_all(&s, NOW);
    s.begin().unwrap();
    let id = s.put(root, b"third.txt", &stat(false, 6), g).unwrap().id;
    s.delete_subtree(id).unwrap();
    s.rollback().unwrap();
    assert!(!s.names_due(NOW + WEEK).unwrap());
}

/// An index made before clean-ups were may hold traces already.
#[test]
fn an_older_index_is_due_once() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    drop(opened(&t));
    raw(&db)
        .execute("DELETE FROM meta WHERE key = 'stale'", [])
        .unwrap();
    let s = Store::open(&db).unwrap();
    assert!(s.names_due(NOW).unwrap());
    clean_all(&s, NOW);
    drop(s);
    assert!(!Store::open(&db).unwrap().names_due(NOW + WEEK).unwrap());
}

/// The two indexes keep their own marks, though both have a table `meta`.
#[test]
fn names_and_texts_are_marked_apart() {
    let t = TempDir::new();
    let (s, root) = opened(&t);
    s.attach_content(&t.path("content.sqlite")).unwrap();
    let g = s.generation().unwrap();
    let st = stat(false, 5);
    let id = s.put(root, b"a.txt", &st, g).unwrap().id;
    let identity = Identity {
        ino: st.ino,
        size: st.size,
        mtime_ns: st.mtime * 1_000_000_000,
        ..Identity::default()
    };
    s.put_text(id, &identity, "text", 1, "some words").unwrap();
    s.delete_text(id).unwrap();
    assert!(s.index_stale().unwrap() && !s.names_due(NOW).unwrap());
    while s.clean_index(64).unwrap() == Cleaning::More {}
    s.delete_subtree(id).unwrap();
    assert!(!s.index_stale().unwrap() && s.names_due(NOW).unwrap());
    clean_all(&s, NOW);
    assert!(!s.index_stale().unwrap());
    assert_eq!(content::match_expr("some words").map(|_| ()), Some(()));
    assert!(
        content::search_content(&s, &parse("words"), 5, &|_| true, content::Budget::unlimited())
            .unwrap()
            .hits
            .is_empty()
    );
}

#[test]
fn the_engine_cleans_when_idle_on_ac_with_nothing_else_to_do() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/kept.txt");
    let mut e = engine(&t);
    let root = e.store.find(&home).unwrap().unwrap();
    let gone = fill(&e.store, root, "gone", 100, true, 100_000);
    assert!(!may_clean(&e, NOW), "nothing was deleted");
    e.store.delete_subtree(gone).unwrap();
    assert_eq!(e.clean_in(&Allow, NOW).unwrap(), Some(Duration::ZERO));

    assert_eq!(e.clean_in(&Never, NOW).unwrap(), None, "on battery or in use");
    e.paused = true;
    assert!(!may_clean(&e, NOW), "paused");
    e.paused = false;
    e.queue(vec![changed(root, b"kept.txt")]);
    assert!(!may_clean(&e, NOW), "an event waits");
    e.apply().unwrap();
    e.reindex().unwrap();
    assert!(!may_clean(&e, NOW), "a walk may run");
}

/// Names added put it off; a file that is only written again doesn't.
#[test]
fn a_clean_up_waits_until_no_name_was_added_for_a_while() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/log.txt");
    let mut e = engine(&t);
    assert_eq!(
        (QUIET, QUIET_MOST),
        (Duration::from_secs(60), Duration::from_secs(600))
    );
    assert_eq!(e.quiet_most, QUIET_MOST);
    e.quiet = Duration::from_millis(400);
    let root = e.store.find(&home).unwrap().unwrap();
    let kept = fill(&e.store, root, "kept", 3000, false, 1);
    let gone = fill(&e.store, root, "gone", 100, true, 100_000);
    e.store.delete_subtree(gone).unwrap();
    let wait = |e: &Engine<FakeNotify>| e.clean_in(&Allow, NOW).unwrap().unwrap();
    let ready = |e: &Engine<FakeNotify>| {
        let until = Instant::now() + Duration::from_secs(20);
        while !wait(e).is_zero() {
            assert!(Instant::now() < until);
            std::thread::sleep(Duration::from_millis(10));
        }
    };
    let add = |e: &Engine<FakeNotify>, name: &str| {
        let g = e.store.generation().unwrap();
        e.store.put(kept, name.as_bytes(), &stat(false, 9), g).unwrap();
    };
    assert!(wait(&e) > Duration::from_millis(100));
    ready(&e);
    add(&e, "added.txt");
    assert!(wait(&e) > Duration::from_millis(100), "a name was added");
    ready(&e);
    std::fs::write(home.join("log.txt"), "longer").unwrap();
    e.queue(vec![changed(root, b"log.txt")]);
    e.apply().unwrap();
    assert!(wait(&e).is_zero(), "only written again");
    assert_eq!(e.clean(NOW, || false).unwrap(), None);
    assert!(wait(&e).is_zero(), "its own step isn't a name added");
    add(&e, "halfway.txt");
    assert!(!wait(&e).is_zero(), "also between its steps");

    // But where names never stop coming it doesn't wait for good.
    e.quiet_most = Duration::from_millis(1500);
    assert_eq!(
        e.clean_in(&Never, NOW).unwrap(),
        None,
        "counted from here: idle on AC"
    );
    let begun = Instant::now();
    let mut i = 0;
    while !wait(&e).is_zero() {
        assert!(begun.elapsed() < Duration::from_secs(20));
        i += 1;
        add(&e, &format!("busy {i}.txt"));
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(begun.elapsed() >= Duration::from_millis(1400));
}

fn segments(db: &Path) -> i64 {
    raw(db)
        .query_row("SELECT count(DISTINCT segid) FROM names_idx", [], |r| r.get(0))
        .unwrap()
}

/// Names added between steps, each a new segment of the index, don't make the merge begin
/// again: it takes as long as alone, leaves no trace, and its start is kept, over restarts.
#[test]
fn names_added_between_its_steps_dont_disturb_a_clean_up() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let (s, root) = opened(&t);
    let kept = fill(&s, root, "kept", 8000, false, 1);
    let first = fill(&s, root, "gone", 1000, true, 100_000);
    let second = fill(&s, root, "gone too", 1000, true, 200_000);
    s.delete_subtree(first).unwrap();
    let alone = clean(&s);
    assert_eq!(s.rewrite(|| false).unwrap(), Rewrite::Done);
    s.delete_subtree(second).unwrap();
    assert!(s.checkpoint().unwrap());
    leaves_traces(traces(&db) > 0);
    drop(s);
    let now = NOW + WEEK;
    let mut steps = 1;
    let ended = loop {
        let s = Store::open(&db).unwrap();
        match s.clean_names(4, now + steps as i64).unwrap() {
            Cleaning::More => steps += 1,
            ended => break ended,
        }
        assert!(
            steps < 2 * alone,
            "no end after {steps} steps, {alone} undisturbed"
        );
        assert_eq!(meta(&db, "cleaned"), Some(now + 1), "its start, not each step");
        assert!(segments(&db) < 50, "{}", segments(&db));
        let g = s.generation().unwrap();
        s.put(kept, format!("more {steps}").as_bytes(), &stat(false, 7), g)
            .unwrap();
    };
    assert_eq!(ended, Cleaning::Clean);
    let s = Store::open(&db).unwrap();
    assert!(s.checkpoint().unwrap());
    assert_eq!(traces(&db), 0);
    sound(&db);
}

/// The cap on a clean-up's work, counted over restarts: it ends there with the rest owed, the
/// file is still written anew, and the next begins a week later.
#[test]
fn a_clean_up_ends_at_its_cap() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let (s, root) = opened(&t);
    fill(&s, root, "kept", 8000, false, 1);
    let gone = fill(&s, root, "gone", 1000, true, 100_000);
    s.delete_subtree(gone).unwrap();
    assert_eq!(s.clean_names(4, NOW).unwrap(), Cleaning::More);
    let cap = meta(&db, "work").unwrap();
    let pages: i64 = raw(&db)
        .query_row("SELECT count(*) FROM names_data", [], |r| r.get(0))
        .unwrap();
    assert!(
        (pages..1000 + 10 * pages).contains(&cap),
        "{cap} for {pages} pages"
    );
    drop(s);
    let s = Store::open(&db).unwrap();
    assert_eq!(s.clean_names(4, NOW).unwrap(), Cleaning::More);
    assert!(meta(&db, "work").unwrap() < cap, "each step counts");
    // As if the rest had been used up.
    raw(&db)
        .execute("UPDATE meta SET value = 1 WHERE key = 'work'", [])
        .unwrap();
    assert_eq!(s.clean_names(4, NOW).unwrap(), Cleaning::Owed);
    sound(&db);
    assert_eq!(s.rewrite(|| false).unwrap(), Rewrite::Done);
    assert!(!s.names_due(NOW + WEEK - 1).unwrap());
    assert!(s.names_due(NOW + WEEK).unwrap());
    clean_all(&s, NOW + WEEK);
    assert!(s.checkpoint().unwrap());
    assert_eq!(traces(&db), 0);
}

/// Whole names of deleted files lie unused in split pages, where neither secure-delete nor the
/// merge reaches; writing the file anew leaves none, in the file or its WAL.
#[test]
fn no_whole_name_of_a_deleted_file_stays_in_the_file() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let home = t.dir("home");
    let mut e = engine(&t);
    let root = e.store.find(&home).unwrap().unwrap();
    // Added in turns, as a home grows, so pages hold both kinds when they are split.
    let g = e.store.generation().unwrap();
    let (kept, gone) = (
        fill(&e.store, root, "kept", 1, false, 1),
        fill(&e.store, root, "gone", 1, true, 50),
    );
    let mut letters = Letters(5);
    e.store.begin().unwrap();
    for i in 0..32_000u64 {
        if i % 500 == 499 {
            e.store.commit().unwrap();
            e.store.begin().unwrap();
        }
        let (dir, tail) = if i % 2 == 0 {
            (gone, "-qzwxqzwx")
        } else {
            (kept, "-kept")
        };
        let mut name = letters.name(b"abcdefghijklmnop0123456789");
        name.extend_from_slice(tail.as_bytes());
        e.store.put(dir, &name, &stat(false, 100 + i), g).unwrap();
    }
    e.store.commit().unwrap();
    e.store.delete_subtree(gone).unwrap();
    assert!(e.store.checkpoint().unwrap());
    e.store.take_deleted();
    let left = in_files(&db, b"-qzwxqzwx") > 0;
    leaves_traces(left);
    let mut merged = false;
    let ended = loop {
        if let Some(ended) = e.clean(NOW, || false).unwrap() {
            break ended;
        }
        if e.store.rewrite_due().unwrap() {
            merged = true;
            assert!(
                !left || in_files(&db, b"-qzwxqzwx") > 0,
                "the merge doesn't reach them"
            );
        }
    };
    assert!(merged);
    assert_eq!(ended, Rewrite::Done);
    assert!(!e.needs_checkpoint);
    let wal = std::fs::metadata(t.path("index.sqlite-wal")).map_or(0, |m| m.len());
    assert_eq!(wal, 0, "the WAL was emptied");
    assert_eq!(in_files(&db, b"-qzwxqzwx"), 0);
    assert_eq!(traces(&db), 0);
    sound(&db);
    assert!(!may_clean(&e, NOW + WEEK));
    // Everything else is as it was: a search, a new name, a delete.
    assert_eq!(e.store.entry_count().unwrap(), 16_002);
    t.file("home/after.txt");
    e.queue(vec![changed(root, b"after.txt")]);
    e.apply().unwrap();
    let hits = search::search(&e.store, "after", 10, &|_| true).unwrap();
    assert_eq!(hits.len(), 1);
    e.store.delete_subtree(hits[0].id).unwrap();
    assert!(may_clean(&e, NOW + WEEK), "marked as before");
}

/// Stopped or out of space, it changes nothing, and it isn't begun without end.
#[test]
fn writing_the_file_anew_can_be_stopped_and_needs_space() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let home = t.dir("home");
    let mut e = engine(&t);
    let root = e.store.find(&home).unwrap().unwrap();
    fill(&e.store, root, "kept", 5000, false, 1);
    let gone = fill(&e.store, root, "gone", 100, true, 100_000);
    e.store.delete_subtree(gone).unwrap();
    let merge = |e: &mut Engine<FakeNotify>, now: i64| {
        while !e.store.rewrite_due().unwrap() {
            assert_eq!(e.clean(now, || false).unwrap(), None);
        }
    };
    merge(&mut e, NOW);
    let before = std::fs::read(&db).unwrap().len();
    e.quiet = Duration::from_millis(250);
    for (tries, looks) in [(1, 0), (2, 5), (3, 30)] {
        // Long enough since the last: only the stop itself makes it wait again.
        std::thread::sleep(Duration::from_millis(300));
        assert_eq!(e.clean_in(&Allow, NOW).unwrap(), Some(Duration::ZERO));
        let asked = std::sync::atomic::AtomicUsize::new(0);
        let stop = move || asked.fetch_add(1, std::sync::atomic::Ordering::Relaxed) >= looks;
        let ended = e.clean(NOW, stop).unwrap();
        assert_eq!(ended, Some(Rewrite::Stopped), "after {looks} looks");
        if tries < 3 {
            let wait = e.clean_in(&Allow, NOW).unwrap().unwrap();
            assert!(!wait.is_zero(), "it waits again");
        }
        sound(&db);
        assert_eq!(std::fs::read(&db).unwrap().len(), before);
    }
    assert!(!may_clean(&e, NOW + 60), "three times, then no more this week");
    assert!(may_clean(&e, NOW + WEEK), "still owed");
    // Not enough space: not begun, and owed.
    merge(&mut e, NOW + WEEK);
    let size = std::fs::metadata(&db).unwrap().len();
    let asked = e.store.rewrite_within(2 * size, || panic!("begun")).unwrap();
    assert_eq!(asked, Rewrite::NoSpace);
    assert!(!may_clean(&e, NOW + WEEK + 60));
    assert!(may_clean(&e, NOW + 2 * WEEK));
    merge(&mut e, NOW + 2 * WEEK);
    let plenty = 2 * size + (1 << 30);
    assert_eq!(e.store.rewrite_within(plenty, || false).unwrap(), Rewrite::Done);
    sound(&db);
}

/// An index whose merge is done and whose file waits to be written anew, for the last time.
fn at_the_last_try(t: &TempDir) -> Store {
    let (s, root) = opened(t);
    fill(&s, root, "kept", 5000, false, 1);
    let gone = fill(&s, root, "gone", 100, true, 100_000);
    s.delete_subtree(gone).unwrap();
    while s.clean_names(64, NOW).unwrap() == Cleaning::More {}
    for _ in 0..2 {
        assert_eq!(s.rewrite(|| true).unwrap(), Rewrite::Stopped);
    }
    assert!(s.checkpoint().unwrap());
    assert_eq!(meta(&t.path("index.sqlite"), "rewrite"), Some(1));
    s
}

/// However the last try ends, short of success, the rest is owed to the next clean-up.
#[test]
fn a_last_try_that_fails_isnt_forgotten() {
    // Its folder can't be looked at: nothing was tried.
    let t = TempDir::new();
    let s = at_the_last_try(&t);
    let away = t.0.with_extension("away");
    std::fs::rename(&t.0, &away).unwrap();
    let looked = s.rewrite(|| panic!("begun"));
    std::fs::rename(&away, &t.0).unwrap();
    assert!(looked.is_err());
    assert!(s.rewrite_due().unwrap());
    drop(s);

    // Damage in the file, which VACUUM meets.
    let db = t.path("index.sqlite");
    let (page, size): (u64, u64) = raw(&db)
        .query_row(
            "SELECT rootpage, (SELECT page_size FROM pragma_page_size)
             FROM sqlite_master WHERE name = 'entries_initials'",
            [],
            |r| Ok((r.get::<_, i64>(0)? as u64, r.get::<_, i64>(1)? as u64)),
        )
        .unwrap();
    let s = Store::open(&db).unwrap();
    s.checkpoint().unwrap();
    drop(s);
    let file = std::fs::OpenOptions::new().write(true).open(&db).unwrap();
    std::os::unix::fs::FileExt::write_all_at(&file, &vec![0xFF; size as usize], (page - 1) * size).unwrap();
    let s = Store::open(&db).unwrap();
    assert!(s.rewrite(|| false).is_err());
    assert!(!s.rewrite_due().unwrap());
    assert!(!s.names_due(NOW + 60).unwrap());
    assert!(s.names_due(NOW + WEEK).unwrap());
}

/// A last try that succeeds leaves owed what was: nothing, or names deleted during the merge.
#[test]
fn a_last_try_that_succeeds_leaves_owed_what_was() {
    for deleted_meanwhile in [false, true] {
        let t = TempDir::new();
        let s = at_the_last_try(&t);
        if deleted_meanwhile {
            let kept = s.find(Path::new("/r/kept")).unwrap().unwrap();
            s.delete_children(kept).unwrap();
        }
        assert_eq!(s.rewrite(|| false).unwrap(), Rewrite::Done);
        assert_eq!(s.names_due(NOW + WEEK).unwrap(), deleted_meanwhile);
        sound(&t.path("index.sqlite"));
    }
}

/// Run by the test below in a process of its own, which it kills in the middle of a VACUUM.
#[test]
fn child_that_stays_in_a_vacuum() {
    let Some(db) = std::env::var_os("VESPER_VACUUM_CHILD") else {
        return;
    };
    let s = Store::open(Path::new(&db)).unwrap();
    let _ = s.rewrite(|| {
        println!("in it");
        std::thread::sleep(Duration::from_secs(60));
        false
    });
}

#[test]
fn a_kill_during_the_last_try_isnt_forgotten() {
    use std::io::{BufRead, BufReader};
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    drop(at_the_last_try(&t));
    let mut child = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "child_that_stays_in_a_vacuum", "--nocapture"])
        .env("VESPER_VACUUM_CHILD", &db)
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let out = BufReader::new(child.stdout.take().unwrap());
    let began = out.lines().any(|l| l.unwrap().contains("in it"));
    child.kill().unwrap();
    child.wait().unwrap();
    assert!(began);
    let s = Store::open(&db).unwrap();
    assert!(!s.rewrite_due().unwrap());
    assert!(!s.names_due(NOW + 60).unwrap());
    assert!(s.names_due(NOW + WEEK).unwrap());
    sound(&db);
}

/// Run by the test below in a process of its own, which it kills.
#[test]
fn child_that_cleans_without_end() {
    let Some(db) = std::env::var_os("VESPER_CLEAN_CHILD") else {
        return;
    };
    let s = Store::open(Path::new(&db)).unwrap();
    println!("ready");
    let root = s.find(Path::new("/r")).unwrap().unwrap();
    let mut i = 0;
    loop {
        let gone = fill(&s, root, "gone", 50, true, 1_000_000 + 100 * i);
        s.delete_subtree(gone).unwrap();
        clean_all(&s, NOW + i as i64 * WEEK);
        s.checkpoint().unwrap();
        i += 1;
    }
}

/// Killed at any moment of a merge, a VACUUM or a checkpoint, the index is whole.
#[test]
fn a_crash_during_a_clean_up_leaves_the_index_whole() {
    use std::io::{BufRead, BufReader};
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let (s, root) = opened(&t);
    fill(&s, root, "kept", 8000, false, 1);
    drop(s);
    for wait in [5, 20, 45, 80, 130, 190, 260, 340] {
        let mut child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "child_that_cleans_without_end", "--nocapture"])
            .env("VESPER_CLEAN_CHILD", &db)
            .stdout(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let out = BufReader::new(child.stdout.take().unwrap());
        assert!(out.lines().any(|l| l.unwrap().contains("ready")));
        std::thread::sleep(Duration::from_millis(wait));
        child.kill().unwrap();
        child.wait().unwrap();
        // Whatever it was doing, finished here.
        let s = Store::open(&db).unwrap();
        let ok: String = raw(&db)
            .query_row("PRAGMA integrity_check", [], |r| r.get(0))
            .unwrap();
        assert_eq!(ok, "ok", "killed after {wait} ms");
        if let Some(gone) = s.find(Path::new("/r/gone")).unwrap() {
            s.delete_subtree(gone).unwrap();
        }
        while s.clean_names(64, NOW).unwrap() == Cleaning::More {}
        assert!(s.checkpoint().unwrap());
        sound(&db);
        assert_eq!(s.entry_count().unwrap() - s.folder_count().unwrap(), 8000);
        assert_eq!(
            std::fs::read_dir(&t.0).unwrap().count(),
            3,
            "nothing left beside it"
        );
    }
}

#[test]
fn a_clean_up_finishes_though_names_go_meanwhile_and_the_next_takes_those() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let home = t.dir("home");
    let mut e = engine(&t);
    let root = e.store.find(&home).unwrap().unwrap();
    fill(&e.store, root, "kept", 30_000, false, 1);
    let first = fill(&e.store, root, "gone", 1000, true, 100_000);
    let second = fill(&e.store, root, "gone too", 1000, true, 200_000);
    e.store.delete_subtree(first).unwrap();
    // To the end, or for `steps`: whether it finished.
    let run = |e: &mut Engine<FakeNotify>, now: i64, steps: usize| {
        (0..steps).any(|_| {
            assert!(may_clean(e, now));
            e.clean(now, || false).unwrap() == Some(Rewrite::Done)
        })
    };
    assert!(!run(&mut e, NOW, 2), "more than two steps");
    e.store.delete_subtree(second).unwrap();
    assert!(run(&mut e, NOW, 10_000));
    assert!(!e.needs_checkpoint, "the WAL was emptied");
    assert!(!may_clean(&e, NOW + 60), "once a week, counted from its start");
    assert!(may_clean(&e, NOW + WEEK), "the second's names are owed");
    assert!(run(&mut e, NOW + WEEK, 10_000));
    assert_eq!(traces(&db), 0);
    sound(&db);
    assert!(!may_clean(&e, NOW + 3 * WEEK));
}

/// A failed clean-up isn't tried again in the session, and the engine goes on.
#[test]
fn a_failed_clean_up_is_left_for_the_next_start() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let home = t.dir("home");
    t.file("home/kept.txt");
    let mut e = engine(&t);
    let root = e.store.find(&home).unwrap().unwrap();
    let gone = fill(&e.store, root, "gone", 10, true, 100_000);
    e.store.delete_subtree(gone).unwrap();
    raw(&db)
        .execute_batch(
            "CREATE TRIGGER fail BEFORE INSERT ON meta WHEN new.key = 'cleaning'
             BEGIN SELECT RAISE(ABORT, 'fail'); END",
        )
        .unwrap();
    assert!(may_clean(&e, NOW));
    assert!(e.clean(NOW, || false).is_err());
    assert!(!may_clean(&e, NOW));
    raw(&db).execute_batch("DROP TRIGGER fail").unwrap();
    sound(&db);
    assert_eq!(meta(&db, "cleaned"), None, "nothing of it is kept");
    t.file("home/later.txt");
    e.queue(vec![changed(root, b"later.txt")]);
    e.apply().unwrap();
    assert!(e.store.find(&home.join("later.txt")).unwrap().is_some());
    drop(e);
    assert!(may_clean(&engine(&t), NOW));
}

/// A renamed file's old name is owed a checkpoint and a clean-up as a deleted one's is, a
/// change of case only too: `lname`, which the search index holds, stays the same then.
#[test]
fn an_old_name_goes_after_a_rename_to_an_unused_one() {
    for new_name in ["merger.odt", "zq-secret-offer.odt"] {
        let t = TempDir::new();
        let db = t.path("index.sqlite");
        let old = t.file("home/Zq-Secret-Offer.odt");
        let mut e = engine(&t);
        let root = e.store.find(&t.path("home")).unwrap().unwrap();
        let id = e.store.find(&old).unwrap().unwrap();
        assert!(e.store.checkpoint().unwrap());
        assert_eq!(meta(&db, "stale"), Some(0));
        assert!(!e.needs_checkpoint && in_files(&db, b"Zq-Secret-Offer") > 0);
        let reader = raw(&db);
        reader
            .execute_batch("BEGIN; SELECT count(*) FROM entries;")
            .unwrap();

        std::fs::rename(&old, t.path("home").join(new_name)).unwrap();
        if old.exists() {
            eprintln!("skipped {new_name}: this disk ignores case, so the old name is there still");
            continue;
        }
        let (name, to) = (b"Zq-Secret-Offer.odt".to_vec(), new_name.as_bytes().to_vec());
        e.queue(vec![
            Event::MovedFrom {
                dir: root,
                name,
                cookie: 7,
            },
            Event::MovedTo {
                dir: root,
                name: to,
                cookie: 7,
            },
        ]);
        e.apply().unwrap();
        assert_eq!(e.store.raw_of(id).unwrap().unwrap(), new_name.as_bytes());
        assert!(e.needs_checkpoint, "{new_name}: owed while a reader blocks it");
        assert_eq!(meta(&db, "stale"), Some(1), "{new_name}");
        drop(reader);
        e.flush_deleted().unwrap();
        assert!(!e.needs_checkpoint);
        assert!(may_clean(&e, NOW));
        let ended = loop {
            if let Some(ended) = e.clean(NOW, || false).unwrap() {
                break ended;
            }
        };
        assert_eq!(ended, Rewrite::Done);
        assert!(!e.needs_checkpoint);
        assert_eq!(in_files(&db, b"Zq-Secret-Offer"), 0, "{new_name}");
        sound(&db);
    }
}
