//! store_opens.rs
//!
//! Remembered opens at fixed Unix times. Inspect the stored rows as well as the
//! scores returned to search, so hiding a faded row cannot stand in for deleting it.
//!
//! Author: Kayyleb
//! Created: 2026-12-17
//! License: GPL-3.0-or-later

mod common;

use common::{TempDir, stored_opens};
use rusqlite::Connection;
use vesper_search::store::{Store, decayed};

const DAY: i64 = 86_400;

#[test]
fn decay_halves_every_fourteen_days_and_stops_at_the_floor() {
    let at = 12 * DAY;
    assert_eq!(decayed(3.0, at, at - DAY), 3.0);
    assert_eq!(decayed(3.0, at, at + 14 * DAY), 1.5);
    assert!((decayed(3.0, at, at + 7 * DAY) - 3.0 / 2f64.sqrt()).abs() < 1e-12);
    assert_eq!(decayed(0.05, at, at), 0.05);
    let last = ((14 * DAY) as f64 * 20f64.log2()).floor() as i64;
    for age in [60 * DAY, last] {
        assert!(decayed(1.0, at, at + age) >= 0.05, "age {age}");
    }
    for age in [last + 1, 61 * DAY] {
        assert_eq!(decayed(1.0, at, at + age), 0.0, "age {age}");
    }
}

fn index(t: &TempDir) -> (Store, Connection, i64) {
    let db = t.path("index.sqlite");
    let s = Store::open(&db).unwrap();
    let root = s.upsert_root(&t.path("home"), 1).unwrap();
    (s, Connection::open(db).unwrap(), root)
}

#[test]
fn record_open_requires_a_nonroot_entry_and_decays_before_adding_one() {
    let t = TempDir::new();
    let (s, db, root) = index(&t);
    assert!(!s.record_open(root, 0).unwrap());
    assert!(!s.record_open(root + 1, 0).unwrap());
    assert!(stored_opens(&db).is_empty());
    let a = s.upsert(root, b"a", false, 1, 0, 1).unwrap();
    let b = s.upsert(root, b"b", false, 1, 0, 1).unwrap();
    for id in [a, a, b] {
        assert!(s.record_open(id, 0).unwrap());
    }
    assert_eq!(stored_opens(&db), [(a, 2.0, 0), (b, 1.0, 0)]);
    assert!(s.record_open(b, 14 * DAY).unwrap());
    assert_eq!(stored_opens(&db), [(a, 2.0, 0), (b, 1.5, 14 * DAY)]);
    s.delete_subtree(a).unwrap();
    assert_eq!(stored_opens(&db), [(b, 1.5, 14 * DAY)]);
    assert!(!s.record_open(a, 14 * DAY).unwrap());
}

#[test]
fn open_scores_omits_faded_rows_and_forget_returns_the_number_deleted() {
    let t = TempDir::new();
    let (s, db, root) = index(&t);
    let a = s.upsert(root, b"a", false, 1, 0, 1).unwrap();
    let b = s.upsert(root, b"b", false, 1, 0, 1).unwrap();
    db.execute(
        "INSERT INTO opens VALUES (?1, 1, 0), (?2, 3, ?3)",
        [a, b, 47 * DAY],
    )
    .unwrap();
    assert_eq!(s.open_scores(61 * DAY).unwrap(), [(b, 1.5)].into());
    assert_eq!(s.forget_opens().unwrap(), 2);
    assert!(stored_opens(&db).is_empty());
    assert_eq!(s.forget_opens().unwrap(), 0);
}

#[test]
fn prune_and_record_delete_faded_rows_even_below_the_cap() {
    let t = TempDir::new();
    let (s, db, root) = index(&t);
    let a = s.upsert(root, b"a", false, 1, 0, 1).unwrap();
    let b = s.upsert(root, b"b", false, 1, 0, 1).unwrap();
    assert!(s.record_open(a, 0).unwrap());
    assert_eq!(s.prune_opens(60 * DAY).unwrap(), 0);
    assert_eq!(s.prune_opens(61 * DAY).unwrap(), 1);
    assert!(stored_opens(&db).is_empty());

    assert!(s.record_open(a, 0).unwrap());
    assert!(s.record_open(b, 0).unwrap());
    assert!(s.record_open(b, 61 * DAY).unwrap());
    assert_eq!(stored_opens(&db), [(b, 1.0, 61 * DAY)]);
}

#[test]
fn prune_and_record_enforce_the_cap_by_decayed_score_then_age_then_id() {
    let t = TempDir::new();
    let (s, db, root) = index(&t);
    let new = s.upsert(root, b"new", false, 1, 0, 1).unwrap();
    let now = 70 * DAY;
    // 1,998 high scores leave two slots at the cutoff.
    s.begin().unwrap();
    for n in 0..1998 {
        s.upsert(root, format!("safe-{n}").as_bytes(), false, 1, 0, 1)
            .unwrap();
    }
    let entry = |name: &[u8]| s.upsert(root, name, false, 1, 0, 1).unwrap();
    let recent = entry(b"recent");
    let older_low = entry(b"older-low-id");
    let older_high = entry(b"older-high-id");
    let weakest = entry(b"weakest");
    let faded = entry(b"faded");
    s.commit().unwrap();
    db.execute(
        "INSERT INTO opens SELECT id, 10, ?1 FROM entries WHERE lname LIKE 'safe-%'",
        [now],
    )
    .unwrap();
    db.execute(
        "INSERT INTO opens VALUES (?1, 1, ?6), (?2, 2, ?7), (?3, 2, ?7), (?4, 3, ?8), (?5, 1, 0)",
        [
            recent,
            older_low,
            older_high,
            weakest,
            faded,
            now,
            now - 14 * DAY,
            now - 28 * DAY,
        ],
    )
    .unwrap();
    // The weakest decays to .75. The other three tie at 1, so among the
    // older pair the lower id loses.
    assert_eq!(s.prune_opens(now).unwrap(), 3);
    let kept = stored_opens(&db);
    assert_eq!(kept.len(), 2000);
    assert_eq!(
        &kept[1998..],
        &[(recent, 1.0, now), (older_high, 2.0, now - 14 * DAY)]
    );
    db.execute("INSERT INTO opens VALUES (?1, 1, 0)", [faded])
        .unwrap();
    assert!(s.record_open(new, now).unwrap());
    let kept = stored_opens(&db);
    assert_eq!(kept.len(), 2000);
    assert_eq!(kept.first(), Some(&(new, 1.0, now)));
    assert_eq!(kept.last(), Some(&(recent, 1.0, now)));
}
