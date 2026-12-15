//! The files beside an index: orphan side files, the reader opened beside the writer,
//! and turning the index off without a daemon.

mod common;

use common::TempDir;
use rusqlite::Connection;
use std::fs;
use std::path::{Path, PathBuf};
use vesper_search::crawl::crawl;
use vesper_search::delete_index_now;
use vesper_search::rules::Rules;
use vesper_search::store::{self, Error, SIDE_FILES, Store};

fn side(db: &Path, suffix: &str) -> PathBuf {
    let mut name = db.as_os_str().to_owned();
    name.push(suffix);
    PathBuf::from(name)
}

fn make_side_files(db: &Path) {
    for s in SIDE_FILES {
        fs::write(side(db, s), b"stale").unwrap();
    }
}

fn open_error(r: store::Result<Store>) -> Error {
    match r {
        Err(e) => e,
        Ok(_) => panic!("expected an error"),
    }
}

#[test]
fn orphan_side_files_go_when_the_index_is_missing() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    make_side_files(&db);
    assert_eq!(SIDE_FILES, ["-wal", "-shm", "-journal"]);
    store::remove_orphan_side_files(&db).unwrap();
    for s in SIDE_FILES {
        assert!(!side(&db, s).exists(), "{s} should be gone");
    }
    assert!(!db.exists());
    // Nothing there: nothing to do.
    store::remove_orphan_side_files(&db).unwrap();
}

#[test]
fn side_files_stay_while_the_index_exists() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    drop(Store::open(&db).unwrap());
    make_side_files(&db);
    store::remove_orphan_side_files(&db).unwrap();
    for s in SIDE_FILES {
        assert_eq!(fs::read(side(&db, s)).unwrap(), b"stale", "{s}");
    }
    assert!(db.exists());
}

#[test]
fn only_regular_files_are_removed_as_orphans() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    // A folder named like a side file is not SQLite's.
    fs::create_dir(side(&db, "-wal")).unwrap();
    fs::write(side(&db, "-wal").join("keep"), b"x").unwrap();
    fs::write(side(&db, "-shm"), b"stale").unwrap();
    fs::write(t.path("other-wal"), b"not ours").unwrap();
    fs::write(t.path("index.sqlite-other"), b"not ours either").unwrap();
    store::remove_orphan_side_files(&db).unwrap();
    assert!(side(&db, "-wal").is_dir());
    assert!(side(&db, "-wal").join("keep").exists());
    assert!(!side(&db, "-shm").exists());
    assert!(t.path("other-wal").exists());
    assert!(t.path("index.sqlite-other").exists());
}

#[test]
fn a_reader_beside_a_writer_sees_committed_writes() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/first.txt");
    let db = t.path("index.sqlite");
    let writer = Store::open(&db).unwrap();
    let rules = Rules::new(vec![home.clone()], vec![], false);
    crawl(&writer, &rules).unwrap();
    let reader = Store::open_beside_writer(&db).unwrap();
    assert_eq!(reader.entry_count().unwrap(), 1);
    assert_eq!(reader.incarnation().unwrap(), writer.incarnation().unwrap());
    assert!(reader.find(&home.join("first.txt")).unwrap().is_some());
    // More committed by the writer is visible to the reader already open.
    t.file("home/sub/second.txt");
    crawl(&writer, &rules).unwrap();
    assert_eq!(reader.entry_count().unwrap(), 3);
    assert_eq!(reader.folder_count().unwrap(), 1);
    assert!(reader.find(&home.join("sub/second.txt")).unwrap().is_some());
    // And it can't write.
    assert!(reader.set_include_hidden(true).is_err());
}

#[test]
fn folder_count_counts_indexed_folders_without_roots() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/a/b/c.txt");
    t.file("home/d.txt");
    let store = Store::open_in_memory().unwrap();
    assert_eq!(store.folder_count().unwrap(), 0);
    crawl(&store, &Rules::new(vec![home], vec![], false)).unwrap();
    assert_eq!(store.folder_count().unwrap(), 2);
    assert_eq!(store.entry_count().unwrap(), 4);
}

#[test]
fn a_beside_reader_refuses_a_file_that_is_not_an_index() {
    let t = TempDir::new();
    let plain = t.path("plain.sqlite");
    let conn = Connection::open(&plain).unwrap();
    conn.execute_batch("CREATE TABLE t(x); INSERT INTO t VALUES (1);")
        .unwrap();
    drop(conn);
    assert!(matches!(
        open_error(Store::open_beside_writer(&plain)),
        Error::NotAnIndex
    ));
}

#[test]
fn a_beside_reader_refuses_another_schema_version() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    drop(Store::open(&db).unwrap());
    let conn = Connection::open(&db).unwrap();
    conn.execute("UPDATE meta SET value = value + 1 WHERE key = 'schema'", [])
        .unwrap();
    drop(conn);
    assert!(matches!(
        open_error(Store::open_beside_writer(&db)),
        Error::OldSchema
    ));
    // A missing file is an error too, and nothing is created.
    let missing = t.path("missing.sqlite");
    assert!(Store::open_beside_writer(&missing).is_err());
    assert!(!missing.exists());
}

#[test]
fn delete_index_now_removes_the_index_and_its_side_files() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    drop(Store::open(&db).unwrap());
    make_side_files(&db);
    delete_index_now(&db).unwrap();
    assert!(!db.exists());
    for s in SIDE_FILES {
        assert!(!side(&db, s).exists(), "{s}");
    }
    // The folder itself stays, and the lock is released.
    assert!(t.0.exists());
    assert!(store::lock_writer(&db).is_ok());
}

#[test]
fn delete_index_now_clears_orphans_when_only_side_files_are_left() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    make_side_files(&db);
    delete_index_now(&db).unwrap();
    for s in SIDE_FILES {
        assert!(!side(&db, s).exists(), "{s}");
    }
}

#[test]
fn delete_index_now_does_nothing_without_an_index_folder() {
    let t = TempDir::new();
    let db = t.path("no/such/folder/index.sqlite");
    delete_index_now(&db).unwrap();
    assert!(!t.path("no").exists());
    assert_eq!(t.listing(), Vec::<PathBuf>::new());
}

#[test]
fn delete_index_now_leaves_a_file_that_is_not_an_index_and_waits_for_no_one() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    fs::write(&db, b"my own notes").unwrap();
    assert!(delete_index_now(&db).is_err());
    assert_eq!(fs::read(&db).unwrap(), b"my own notes");
    // With the writer lock held elsewhere it refuses rather than deleting.
    let real = t.path("real.sqlite");
    drop(Store::open(&real).unwrap());
    let _lock = store::lock_writer(&real).unwrap();
    assert!(matches!(delete_index_now(&real), Err(Error::InUse)));
    assert!(real.exists());
}
