//! store_files.rs
//!
//! The files beside an index: orphan side files, the reader opened beside the writer,
//! and turning the index off without a daemon.
//!
//! Author: Kayyleb
//! Created: 2026-12-15
//! License: GPL-3.0-or-later

mod common;

use common::{TempDir, sqlite_side_contents};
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
        fs::write(side(db, s), sqlite_side_contents(s)).unwrap();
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
        assert_eq!(fs::read(side(&db, s)).unwrap(), sqlite_side_contents(s), "{s}");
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
    fs::write(side(&db, "-shm"), sqlite_side_contents("-shm")).unwrap();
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

#[test]
fn empty_orphans_and_either_sqlite_wal_magic_are_removed() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    for suffix in SIDE_FILES {
        fs::write(side(&db, suffix), []).unwrap();
    }
    store::remove_orphan_side_files(&db).unwrap();
    for suffix in SIDE_FILES {
        assert!(!side(&db, suffix).exists(), "{suffix}");
    }
    let wal = side(&db, "-wal");
    let mut other_magic = sqlite_side_contents("-wal");
    other_magic[3] = 0x83;
    fs::write(&wal, other_magic).unwrap();
    store::remove_orphan_side_files(&db).unwrap();
    assert!(!wal.exists());
}

#[test]
fn unrelated_or_truncated_side_files_and_byte_swapped_shm_survive_cleanup() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    for (suffix, contents) in [
        ("-wal", b"stale".as_slice()),
        ("-wal", &[0x37, 0x7f, 0x06]),
        ("-shm", &3_007_000u32.swap_bytes().to_ne_bytes()),
        ("-journal", &[0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0]),
    ] {
        let path = side(&db, suffix);
        fs::write(&path, contents).unwrap();
        delete_index_now(&db).unwrap();
        assert_eq!(fs::read(path).unwrap(), contents);
    }
}

#[test]
fn private_open_errors_hide_the_path_and_path_free_errors_keep_their_message() {
    let t = TempDir::new();
    let db = t.path("private-folder/private-index.sqlite");
    let err = open_error(Store::open_beside_writer(&db));
    assert!(err.to_string().contains(db.to_str().unwrap()), "{err}");
    let msg = err.private();
    assert!(
        !msg.is_empty() && !msg.contains("private-folder") && !msg.contains("private-index"),
        "{msg}"
    );
    for err in [
        Error::InUse,
        Error::OldSchema,
        Error::NotAnIndex,
        Error::Unsupported,
        Error::UnsafeFolder,
    ] {
        assert_eq!(err.private(), err.to_string());
    }
}

#[test]
fn a_users_file_under_a_side_files_name_stays_and_so_does_the_index() {
    for suffix in SIDE_FILES {
        let t = TempDir::new();
        let db = t.path("catalog");
        drop(Store::open(&db).unwrap());
        let index = fs::read(&db).unwrap();
        let mine = side(&db, suffix);
        fs::write(&mine, b"my own notes").unwrap();
        // Others that are SQLite's: refusing one keeps them all.
        let other = side(&db, if suffix == "-wal" { "-shm" } else { "-wal" });
        fs::write(&other, b"").unwrap();
        let kept = |what: &str| {
            assert_eq!(fs::read(&mine).unwrap(), b"my own notes", "{suffix}: {what}");
            assert_eq!(fs::read(&db).unwrap(), index, "{suffix}: {what}");
            assert!(other.exists(), "{suffix}: {what}");
        };
        let refused = |r: store::Result<()>| matches!(r, Err(Error::NotAnIndex));
        assert!(refused(store::delete_index(&db, store::APPLICATION_ID)));
        kept("delete");
        assert!(refused(vesper_search::delete_index_now(&db)));
        kept("off");
        // SQLite itself would delete the journal, or write over the others.
        assert!(refused(Store::open(&db).map(drop)));
        kept("open");
        fs::remove_file(&mine).unwrap();
        vesper_search::delete_index_now(&db).unwrap();
        assert!(!db.exists() && !other.exists());
    }
}

#[test]
fn side_files_of_zeros_are_sqlites() {
    // What a crash can leave: a header not written yet.
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    for (suffix, len) in [("-wal", 4096), ("-shm", 32768), ("-journal", 512)] {
        drop(Store::open(&db).unwrap());
        fs::write(side(&db, suffix), vec![0; len]).unwrap();
        drop(Store::open(&db).unwrap());
        fs::write(side(&db, suffix), vec![0; len]).unwrap();
        store::delete_index(&db, store::APPLICATION_ID).unwrap();
        assert!(!db.exists() && !side(&db, suffix).exists(), "{suffix}");
    }
}

/// A WAL index whose header a crash left out, and a journal not synced yet.
#[test]
fn side_files_without_their_first_bytes_are_sqlites() {
    let mut shm = vec![0u8; 32768];
    shm[136..140].copy_from_slice(&1u32.to_ne_bytes());
    let mut journal = sqlite_side_contents("-journal");
    journal[..12].fill(0);
    for (suffix, bytes) in [("-shm", shm), ("-journal", journal)] {
        let t = TempDir::new();
        let db = t.path("index.sqlite");
        drop(Store::open(&db).unwrap());
        fs::write(side(&db, suffix), &bytes).unwrap();
        store::delete_index(&db, store::APPLICATION_ID).unwrap();
        assert!(!side(&db, suffix).exists(), "{suffix}");
    }
}

/// Files that begin as SQLite's do, or with zeros, and aren't: a disk image has no boot code,
/// or its file system starts after 1 KiB or 32 KiB.
#[test]
fn a_disk_image_or_a_near_miss_under_a_side_files_name_stays() {
    let zeros_then = |at: usize| {
        let mut b = vec![0u8; 4 * 32768];
        b[at..at + 5].copy_from_slice(b"image");
        b
    };
    let mut wrong_version = sqlite_side_contents("-wal");
    wrong_version[7] ^= 1;
    let mut no_blocks = sqlite_side_contents("-shm");
    no_blocks.push(0);
    let mut no_sizes = sqlite_side_contents("-journal");
    no_sizes[20..28].fill(0);
    let mut cases: Vec<(&str, Vec<u8>)> = vec![
        ("-wal", wrong_version),
        ("-wal", sqlite_side_contents("-wal")[..8].to_vec()),
        ("-shm", no_blocks),
        ("-journal", no_sizes),
    ];
    for suffix in SIDE_FILES {
        cases.extend([8, 446, 1080, 32768 + 1, 70_000].map(|at| (suffix, zeros_then(at))));
    }
    for (suffix, bytes) in cases {
        let t = TempDir::new();
        let db = t.path("index.sqlite");
        drop(Store::open(&db).unwrap());
        fs::write(side(&db, suffix), &bytes).unwrap();
        let what = format!("{suffix}, {} bytes", bytes.len());
        assert!(
            matches!(
                store::delete_index(&db, store::APPLICATION_ID),
                Err(Error::NotAnIndex)
            ),
            "{what}"
        );
        assert!(
            matches!(open_error(Store::open(&db)), Error::NotAnIndex),
            "{what}"
        );
        assert!(
            fs::read(side(&db, suffix)).unwrap() == bytes && db.exists(),
            "{what}"
        );
    }
}

#[test]
fn deleting_in_a_folder_follows_the_folder_not_its_path() {
    let t = TempDir::new();
    let (a, b) = (t.dir("a"), t.dir("b"));
    let link = t.path("link");
    std::os::unix::fs::symlink(&a, &link).unwrap();
    let db = link.join("index.sqlite");
    drop(Store::open(&db).unwrap());
    let lock = store::lock_writer(&db).unwrap();
    assert!(store::is_in(&db, &lock));
    drop(Store::open(&b.join("index.sqlite")).unwrap());
    fs::remove_file(&link).unwrap();
    std::os::unix::fs::symlink(&b, &link).unwrap();
    assert!(!store::is_in(&db, &lock));
    let name = std::ffi::OsStr::new("index.sqlite");
    store::delete_index_in(&lock, name, store::APPLICATION_ID).unwrap();
    assert!(!a.join("index.sqlite").exists());
    assert!(b.join("index.sqlite").exists());
}
