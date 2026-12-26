//! store.rs
//!
//! On-disk store guarantees across transactions and reopens.
//!
//! Author: Kayyleb
//! Created: 2026-12-10
//! License: GPL-3.0-or-later

mod common;

use std::fs;
use std::io::ErrorKind;
use std::os::unix::fs::symlink;
use std::path::Path;

use common::TempDir;
use rusqlite::Connection;
use vesper_search::crawl::crawl;
use vesper_search::rules::Rules;
use vesper_search::store::{APPLICATION_ID, SCHEMA_VERSION, Store, delete_index};

#[test]
fn a_fresh_index_commits_schema_and_nonzero_incarnation() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let store = Store::open(&db).unwrap();
    let reader = Connection::open(&db).unwrap();
    // Read both keys in one snapshot without reopening the index through Store.
    let (schema, incarnation): (i64, i64) = reader
        .query_row(
            "SELECT s.value, i.value FROM meta AS s CROSS JOIN meta AS i
             WHERE s.key = 'schema' AND i.key = 'incarnation'",
            [],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .unwrap();
    assert_eq!(schema, SCHEMA_VERSION);
    assert_ne!(incarnation, 0);
    assert_eq!(incarnation, store.incarnation().unwrap());
}

#[test]
fn opening_a_current_schema_index_restores_a_missing_incarnation() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let store = Store::open(&db).unwrap();
    let editor = Connection::open(&db).unwrap();
    assert_eq!(
        editor
            .execute("DELETE FROM meta WHERE key = 'incarnation'", [])
            .unwrap(),
        1
    );
    let schema: i64 = editor
        .query_row("SELECT value FROM meta WHERE key = 'schema'", [], |row| {
            row.get(0)
        })
        .unwrap();
    assert_eq!(schema, SCHEMA_VERSION);
    drop(editor);
    drop(store);

    let store = Store::open(&db).unwrap();
    let incarnation = store.incarnation().unwrap();
    assert_ne!(
        incarnation, 0,
        "opening the index did not restore its incarnation"
    );
    drop(store);
    assert_eq!(Store::open(&db).unwrap().incarnation().unwrap(), incarnation);
}

#[test]
fn a_failed_incarnation_write_rolls_back_the_schema_version() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    drop(Store::open(&db).unwrap());
    let reader = Connection::open(&db).unwrap();
    // Recreate the state just before metadata initialization, with a statement-level
    // failure on the second write. Only the transaction can roll back the first write.
    reader
        .execute_batch(
            "DELETE FROM meta;
             CREATE TRIGGER fail_incarnation BEFORE INSERT ON meta
             WHEN NEW.key = 'incarnation'
             BEGIN SELECT RAISE(ABORT, 'incarnation write failed'); END;",
        )
        .unwrap();
    let error = Store::open(&db).err().unwrap();
    assert!(error.to_string().contains("incarnation write failed"), "{error}");
    let keys: i64 = reader
        .query_row("SELECT count(*) FROM meta", [], |row| row.get(0))
        .unwrap();
    assert_eq!(keys, 0);
}

#[test]
fn creating_an_index_requires_a_free_directory_entry() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let missing = t.path("missing-target");
    // Reading this pathname gives ENOENT, but exclusive creation must refuse it.
    symlink(&missing, &db).unwrap();
    assert!(Store::open(&db).is_err());
    assert_eq!(fs::read_link(&db).unwrap(), missing);
    assert_eq!(
        fs::symlink_metadata(&missing).unwrap_err().kind(),
        ErrorKind::NotFound
    );
}

fn wal_size(path: &Path) -> u64 {
    match fs::metadata(path) {
        Ok(m) => m.len(),
        Err(e) if e.kind() == ErrorKind::NotFound => 0,
        Err(e) => panic!("cannot inspect {}: {e}", path.display()),
    }
}

#[test]
fn a_reader_blocks_sweep_cleanup_until_the_next_open() {
    let t = TempDir::new();
    let home = t.dir("home");
    let gone = t.file("home/gone.txt");
    let db = t.path("index.sqlite");
    let wal = t.path("index.sqlite-wal");
    let store = Store::open(&db).unwrap();
    let rules = Rules::new(vec![home], vec![], false);
    assert!(crawl(&store, &rules).unwrap().clean);

    store.begin_crawl().unwrap();
    assert!(wal_size(&wal) > 0);
    assert!(store.checkpoint().unwrap());
    assert_eq!(wal_size(&wal), 0);

    let reader = Connection::open(&db).unwrap();
    reader.execute_batch("BEGIN").unwrap();
    let entries = || {
        reader
            .query_row("SELECT count(*) FROM entries WHERE parent != 0", [], |row| {
                row.get::<_, i64>(0)
            })
            .unwrap()
    };
    assert_eq!(entries(), 1);
    fs::remove_file(gone).unwrap();
    let stats = crawl(&store, &rules).unwrap();
    assert_eq!(stats.swept, 1);
    assert!(!stats.clean);
    assert_eq!(entries(), 1, "the reader still sees the swept row");
    assert_eq!(store.entry_count().unwrap(), 0);
    drop(store);

    // Keep this connection alive after releasing its snapshot. Closing the last
    // connection could truncate the WAL on its own and mask a missing checkpoint.
    reader.execute_batch("COMMIT").unwrap();
    assert!(wal_size(&wal) > 0, "the next open must have work to do");
    let reopened = Store::open(&db).unwrap();
    assert_eq!(wal_size(&wal), 0);
    assert_eq!(reopened.entry_count().unwrap(), 0);
}

#[test]
fn replacing_excludes_respects_the_callers_transaction() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let store = Store::open(&db).unwrap();
    let previous = [t.path("a"), t.path("b")];
    let replacement = [t.path("b"), t.path("c")];
    store.set_excludes(&previous).unwrap();
    store.set_excludes(&replacement).unwrap();
    assert_eq!(store.excludes().unwrap(), replacement);
    store.begin().unwrap();
    store.set_excludes(&previous).unwrap();
    assert_eq!(store.excludes().unwrap(), previous);
    drop(store);
    assert_eq!(Store::open(&db).unwrap().excludes().unwrap(), replacement);
}

#[test]
fn a_failed_insert_rolls_back_the_whole_exclusion_replacement() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let store = Store::open(&db).unwrap();
    let previous = [t.path("old")];
    store.set_excludes(&previous).unwrap();
    let conn = Connection::open(&db).unwrap();
    // Fail the second INSERT, after the old list was deleted and the first new
    // path inserted. ABORT rolls back only that statement in SQLite.
    conn.execute_batch(
        "CREATE TRIGGER fail_second BEFORE INSERT ON excludes
         WHEN (SELECT count(*) FROM excludes) = 1
         BEGIN SELECT RAISE(ABORT, 'second exclusion'); END;",
    )
    .unwrap();
    let error = store.set_excludes(&[t.path("one"), t.path("two")]).unwrap_err();
    assert!(error.to_string().contains("second exclusion"), "{error}");
    assert_eq!(store.excludes().unwrap(), previous);
    drop(store);
    assert_eq!(Store::open(&db).unwrap().excludes().unwrap(), previous);
}

#[test]
fn swept_ids_are_never_reissued() {
    let t = TempDir::new();
    let store = Store::open(&t.path("index.sqlite")).unwrap();
    let home = t.dir("home");
    let g = store.begin_crawl().unwrap();
    let root = store.upsert_root(&home, g).unwrap();
    let first = store.upsert(root, b"first", false, 1, 1, g).unwrap();
    let last = store.upsert(root, b"last", false, 1, 1, g).unwrap();
    let next = store.begin_crawl().unwrap();
    assert_eq!(store.upsert_root(&home, next).unwrap(), root);
    assert_eq!(store.sweep(next).unwrap(), 2);
    assert_eq!(store.entry_count().unwrap(), 0);
    let new = store.upsert(root, b"new", false, 1, 1, next).unwrap();
    assert!(
        new > root.max(first).max(last),
        "reissued {new} after {root}, {first}, {last}"
    );
}

#[test]
fn incarnation_survives_reopen_and_changes_on_rebuild() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let store = Store::open(&db).unwrap();
    let original = store.incarnation().unwrap();
    assert_ne!(original, 0);
    let home = t.dir("home");
    store.upsert_root(&home, store.begin_crawl().unwrap()).unwrap();
    drop(store);

    let reopened = Store::open(&db).unwrap();
    assert_eq!(reopened.incarnation().unwrap(), original);
    assert_eq!(reopened.roots().unwrap(), [home]);
    drop(reopened);

    delete_index(&db, APPLICATION_ID).unwrap();
    let rebuilt = Store::open(&db).unwrap();
    let new = rebuilt.incarnation().unwrap();
    assert_ne!(new, 0);
    assert_ne!(new, original);
    assert!(rebuilt.roots().unwrap().is_empty());
}

#[test]
fn reopening_with_another_globs2_recomputes_kinds_without_a_walk() {
    use std::sync::Arc;
    use vesper_search::mime::MimeTable;
    use vesper_search::search::search;
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let home = t.dir("home");
    t.file("home/song.mp3");
    t.file("home/a.pdf");
    let pdf_only = Arc::new(MimeTable::parse(b"50:application/pdf:*.pdf\n", b""));
    let with_audio = Arc::new(MimeTable::parse(
        b"50:application/pdf:*.pdf\n50:audio/mpeg:*.mp3\n",
        b"",
    ));
    let store = Store::open_with(&db, Arc::clone(&pdf_only)).unwrap();
    crawl(&store, &Rules::new(vec![home.clone()], vec![], false)).unwrap();
    let names = |s: &Store, q: &str| -> Vec<String> {
        search(s, q, 20, &|_| true)
            .unwrap()
            .iter()
            .map(|h| h.path.file_name().unwrap().to_string_lossy().into_owned())
            .collect()
    };
    assert!(names(&store, "type:audio").is_empty());
    assert_eq!(names(&store, "type:document"), ["a.pdf"]);
    drop(store);
    // The file is gone from disk: only a recompute, not a walk, can give it its kind.
    fs::remove_file(home.join("song.mp3")).unwrap();
    let store = Store::open_with(&db, with_audio).unwrap();
    assert_eq!(names(&store, "type:audio"), ["song.mp3"]);
    let globs2: i64 = Connection::open(&db)
        .unwrap()
        .query_row("SELECT value FROM meta WHERE key = 'globs2'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(
        globs2,
        MimeTable::parse(b"50:application/pdf:*.pdf\n50:audio/mpeg:*.mp3\n", b"").identity()
    );
}
