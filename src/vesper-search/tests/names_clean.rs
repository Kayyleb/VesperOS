//! The clean-up of the file-name index: FTS5's secure-delete leaves pieces of deleted names
//! (three characters at most) as page keys; `Store::clean_names` takes them out, and the
//! engine runs it when idle on AC with nothing else to do, at most once a week.

mod common;

use common::{Allow, FakeNotify, TempDir, changed, drain};
use std::path::Path;
use vesper_search::content::{self, Identity};
use vesper_search::live::{Engine, Never};
use vesper_search::policy::Policy;
use vesper_search::query::parse;
use vesper_search::search;
use vesper_search::store::{CLEAN_EVERY, Stat, Store};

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
    (1..10_000).find(|_| !s.clean_names(4, NOW).unwrap()).unwrap()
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
    assert!(traces(&db) > 0, "secure-delete alone leaves some");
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
    assert!(s.clean_names(1, NOW + WEEK).unwrap());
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
    while s.clean_names(64, NOW).unwrap() {}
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
    while s.clean_names(64, NOW).unwrap() {}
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
    while s.clean_names(64, NOW).unwrap() {}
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
    let id = s.put(root, b"a.txt", &stat(false, 5), g).unwrap().id;
    s.put_text(id, &Identity::default(), "text", 1, "some words")
        .unwrap();
    s.delete_text(id).unwrap();
    assert!(s.index_stale().unwrap() && !s.names_due(NOW).unwrap());
    while s.clean_index(64).unwrap() {}
    s.delete_subtree(id).unwrap();
    assert!(!s.index_stale().unwrap() && s.names_due(NOW).unwrap());
    while s.clean_names(64, NOW).unwrap() {}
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
    let db = t.path("index.sqlite");
    let home = t.dir("home");
    t.file("home/kept.txt");
    let policy = Policy::default_for(&home, b"");
    let mut e = Engine::start(
        Store::open(&db).unwrap(),
        &policy,
        FakeNotify::default(),
        b"",
        &[],
    )
    .unwrap();
    drain(&mut e, &Never);
    let root = e.store.find(&home).unwrap().unwrap();
    fill(&e.store, root, "kept", 100, false, 1);
    let gone = fill(&e.store, root, "gone", 100, true, 100_000);
    assert!(!e.may_clean(&Allow, NOW).unwrap(), "nothing was deleted");
    e.store.delete_subtree(gone).unwrap();
    assert!(e.may_clean(&Allow, NOW).unwrap());

    assert!(!e.may_clean(&Never, NOW).unwrap(), "on battery or in use");
    e.paused = true;
    assert!(!e.may_clean(&Allow, NOW).unwrap(), "paused");
    e.paused = false;
    e.queue(vec![changed(root, b"kept.txt")]);
    assert!(!e.may_clean(&Allow, NOW).unwrap(), "an event waits");
    e.apply().unwrap();
    e.reindex().unwrap();
    assert!(!e.may_clean(&Allow, NOW).unwrap(), "a walk may run");
}

#[test]
fn a_clean_up_finishes_though_names_go_meanwhile_and_the_next_takes_those() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let home = t.dir("home");
    let policy = Policy::default_for(&home, b"");
    let mut e = Engine::start(
        Store::open(&db).unwrap(),
        &policy,
        FakeNotify::default(),
        b"",
        &[],
    )
    .unwrap();
    drain(&mut e, &Never);
    let root = e.store.find(&home).unwrap().unwrap();
    fill(&e.store, root, "kept", 30_000, false, 1);
    let first = fill(&e.store, root, "gone", 1000, true, 100_000);
    let second = fill(&e.store, root, "gone too", 1000, true, 200_000);
    e.store.delete_subtree(first).unwrap();
    // To the end, or for `steps`: whether it finished.
    let run = |e: &mut Engine<FakeNotify>, now: i64, steps: usize| {
        (0..steps).any(|_| e.may_clean(&Allow, now).unwrap() && e.clean(now).unwrap())
    };
    assert!(!run(&mut e, NOW, 2), "more than two steps");
    e.store.delete_subtree(second).unwrap();
    assert!(run(&mut e, NOW, 10_000));
    assert!(!e.needs_checkpoint, "the WAL was emptied");
    assert!(
        !e.may_clean(&Allow, NOW + 60).unwrap(),
        "once a week, counted from its start"
    );
    assert!(
        e.may_clean(&Allow, NOW + WEEK).unwrap(),
        "the second's names are owed"
    );
    assert!(run(&mut e, NOW + WEEK, 10_000));
    assert_eq!(traces(&db), 0);
    sound(&db);
    assert!(!e.may_clean(&Allow, NOW + 3 * WEEK).unwrap());
}

/// A failed clean-up isn't tried again in the session, and the engine goes on.
#[test]
fn a_failed_clean_up_is_left_for_the_next_start() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let home = t.dir("home");
    t.file("home/kept.txt");
    let policy = Policy::default_for(&home, b"");
    let mut e = Engine::start(
        Store::open(&db).unwrap(),
        &policy,
        FakeNotify::default(),
        b"",
        &[],
    )
    .unwrap();
    drain(&mut e, &Never);
    let root = e.store.find(&home).unwrap().unwrap();
    let gone = fill(&e.store, root, "gone", 10, true, 100_000);
    e.store.delete_subtree(gone).unwrap();
    raw(&db)
        .execute_batch(
            "CREATE TRIGGER fail BEFORE INSERT ON meta WHEN new.key = 'cleaning'
             BEGIN SELECT RAISE(ABORT, 'fail'); END",
        )
        .unwrap();
    assert!(e.may_clean(&Allow, NOW).unwrap());
    assert!(e.clean(NOW).is_err());
    assert!(!e.may_clean(&Allow, NOW).unwrap());
    raw(&db).execute_batch("DROP TRIGGER fail").unwrap();
    sound(&db);
    assert_eq!(meta(&db, "cleaned"), None, "nothing of it is kept");
    t.file("home/later.txt");
    e.queue(vec![changed(root, b"later.txt")]);
    e.apply().unwrap();
    assert!(e.store.find(&home.join("later.txt")).unwrap().is_some());
    drop(e);
    let e = Engine::start(
        Store::open(&db).unwrap(),
        &policy,
        FakeNotify::default(),
        b"",
        &[],
    )
    .unwrap();
    assert!(e.may_clean(&Allow, NOW).unwrap());
}
