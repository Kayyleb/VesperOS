//! store_live.rs
//!
//! What the live index asks of the store: rows that are refreshed, moved and swept, and the
//! writer lock.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

mod common;

use common::TempDir;
use rusqlite::Connection;
use std::collections::BTreeSet;
use std::path::Path;
use vesper_search::store::{Error, Stat, Store, lock_writer};

fn stat(ino: u64, is_dir: bool) -> Stat {
    Stat {
        dev: 1,
        ino,
        is_dir,
        size: 12,
        mtime: 34,
    }
}

#[test]
fn put_refreshes_in_place_until_a_known_inode_or_kind_changes() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let s = Store::open(&db).unwrap();
    let root = s.upsert_root(Path::new("/r"), 1).unwrap();
    let first = s.put(root, b"tree", &stat(0, true), 1).unwrap();
    assert!(first.fresh && first.gone_dirs.is_empty());
    for ino in [13, 13, 0, 13] {
        let refresh = s.put(root, b"tree", &stat(ino, true), 2).unwrap();
        assert!(!refresh.fresh && refresh.gone_dirs.is_empty());
        assert_eq!(refresh.id, first.id);
        assert_eq!(s.row(first.id).unwrap().unwrap().ino, ino);
    }
    let updated = Stat {
        mtime: 93,
        size: 41,
        ..stat(13, true)
    };
    let refresh = s.put(root, b"tree", &updated, 3).unwrap();
    assert_eq!(refresh.id, first.id);
    let stored: (i64, i64, i64) = Connection::open(&db)
        .unwrap()
        .query_row(
            "SELECT size, mtime, gen FROM entries WHERE id=?1",
            [first.id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap();
    assert_eq!(stored, (41, 93, 3));
    let sub = s.put(first.id, b"branch", &stat(42, true), 1).unwrap().id;
    let leaf = s.put(sub, b"obsolete", &stat(7, false), 1).unwrap().id;
    assert_eq!(s.substring("solete", 10, 0).unwrap()[0].id, leaf);
    let other = s.put(root, b"tree", &stat(14, true), 3).unwrap();
    assert!(other.fresh);
    assert_ne!(other.id, first.id);
    assert_eq!(
        BTreeSet::from_iter(other.gone_dirs),
        BTreeSet::from([first.id, sub])
    );
    for id in [first.id, sub, leaf] {
        assert!(s.row(id).unwrap().is_none());
    }
    assert!(s.substring("solete", 10, 0).unwrap().is_empty());
    let file = s.put(root, b"tree", &stat(14, false), 4).unwrap();
    assert!(file.fresh);
    assert_ne!(file.id, other.id);
    assert_eq!(file.gone_dirs, [other.id]);
    assert_eq!(s.substring("ree", 10, 0).unwrap()[0].id, file.id);
}

#[test]
fn move_replaces_the_destination_and_updates_full_text_search() {
    let s = Store::open_in_memory().unwrap();
    let root = s.upsert_root(Path::new("/r"), 1).unwrap();
    let src = s.put(root, b"original", &stat(1, true), 1).unwrap().id;
    let child = s.put(src, b"kept", &stat(2, false), 1).unwrap().id;
    let parent = s.put(root, b"parent", &stat(3, true), 1).unwrap().id;
    let dest = s.put(parent, b"target", &stat(4, true), 1).unwrap().id;
    let stale = s.put(dest, b"discard", &stat(5, true), 1).unwrap().id;
    s.mark_dirty(stale).unwrap();
    let moved = s.move_row(src, parent, b"target", 2).unwrap();
    assert!(moved.replaced);
    assert_eq!(BTreeSet::from_iter(moved.gone), BTreeSet::from([dest, stale]));
    assert!(s.dirty().unwrap().is_empty());
    assert!(s.lookup(root, b"original").unwrap().is_none());
    assert_eq!(s.lookup(parent, b"target").unwrap().unwrap().id, src);
    assert_eq!(s.raw_of(src).unwrap().unwrap(), b"target");
    assert_eq!(s.find(Path::new("/r/parent/target/kept")).unwrap(), Some(child));
    for needle in ["rigin", "iscar"] {
        assert!(s.substring(needle, 10, 0).unwrap().is_empty());
    }
    let hits = s.substring("arge", 10, 0).unwrap();
    assert_eq!(hits.iter().map(|r| r.id).collect::<Vec<_>>(), [src]);
}

#[test]
fn sweep_is_strictly_scoped_and_a_stale_ancestor_takes_its_new_children() {
    let s = Store::open_in_memory().unwrap();
    let old = s.begin_crawl().unwrap();
    let root = s.upsert_root(Path::new("/r"), old).unwrap();
    let scope = s.put(root, b"scope", &stat(1, true), old).unwrap().id;
    let outside = s.put(root, b"outside", &stat(2, true), old).unwrap().id;
    let stale = s.put(scope, b"stale", &stat(3, true), old).unwrap().id;
    let cutoff = s.begin_crawl().unwrap();
    let current = s.put(scope, b"current", &stat(4, true), cutoff).unwrap().id;
    let new = s.begin_crawl().unwrap();
    let newer = s.put(current, b"newer", &stat(5, false), new).unwrap().id;
    let branch = s.put(stale, b"branch", &stat(6, true), new).unwrap().id;
    let child = s.put(branch, b"leaf", &stat(7, false), new).unwrap().id;
    for id in [branch, scope, outside] {
        s.mark_dirty(id).unwrap();
    }
    let (count, dirs) = s.sweep_under(scope, cutoff).unwrap();
    assert_eq!(count, 3);
    assert_eq!(BTreeSet::from_iter(dirs), BTreeSet::from([stale, branch]));
    for id in [root, scope, outside, current, newer] {
        assert!(s.row(id).unwrap().is_some());
    }
    for id in [branch, child, stale] {
        assert!(s.row(id).unwrap().is_none());
    }
    assert_eq!(
        BTreeSet::from_iter(s.dirty().unwrap()),
        BTreeSet::from([scope, outside])
    );
    s.clear_dirty(scope).unwrap();
    assert_eq!(s.dirty().unwrap(), [outside]);
}

#[test]
fn nested_roots_choose_the_longest_component_prefix_and_rollback_is_atomic() {
    let s = Store::open_in_memory().unwrap();
    let outer = s.upsert_root(Path::new("/r"), 1).unwrap();
    let inner = s.upsert_root(Path::new("/r/in"), 1).unwrap();
    let leaf = s.put(inner, b"leaf", &stat(7, false), 1).unwrap().id;
    let beside = s.put(outer, b"inside", &stat(8, false), 1).unwrap().id;
    assert_eq!(s.find(Path::new("/r/in/leaf")).unwrap(), Some(leaf));
    assert_eq!(s.find(Path::new("/r/inside")).unwrap(), Some(beside));
    assert_eq!(s.find(Path::new("/rr")).unwrap(), None);
    let g = s.generation().unwrap();
    s.begin().unwrap();
    assert!(s.begin_crawl().unwrap() > g);
    s.delete_subtree(inner).unwrap();
    s.mark_dirty(outer).unwrap();
    s.set_indexed().unwrap();
    s.rollback().unwrap();
    assert_eq!(s.generation().unwrap(), g);
    assert_eq!(s.find(Path::new("/r/in/leaf")).unwrap(), Some(leaf));
    assert!(!s.indexed().unwrap() && s.dirty().unwrap().is_empty());
}

#[test]
fn writer_lock_excludes_another_process_and_releases_on_drop() {
    let t = TempDir::new();
    let home = t.dir("home");
    let db = t.path("index.sqlite");
    let lock = lock_writer(&db).unwrap();
    let refused = t.index(&db, &home);
    assert_eq!(refused.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&refused.stderr).contains("being written by another process"));
    assert!(!db.exists());
    drop(lock);
    assert!(t.index(&db, &home).status.success());
}

#[test]
fn opening_schema_three_rebuilds_with_new_incarnation_and_no_old_rows() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let s = Store::open(&db).unwrap();
    let old = s.incarnation().unwrap();
    s.upsert_root(&t.0, 1).unwrap();
    drop(s);
    let editor = Connection::open(&db).unwrap();
    editor
        .execute_batch("DROP TABLE dirty; ALTER TABLE entries DROP COLUMN ino;")
        .unwrap();
    assert_eq!(
        editor
            .execute("UPDATE meta SET value=3 WHERE key='schema'", [])
            .unwrap(),
        1
    );
    drop(editor);
    let s = Store::open(&db).unwrap();
    assert_ne!(old, s.incarnation().unwrap());
    assert!(s.root_rows().unwrap().is_empty());
    let schema: i64 = Connection::open(&db)
        .unwrap()
        .query_row("SELECT value FROM meta WHERE key='schema'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(schema, vesper_search::store::SCHEMA_VERSION);
}

#[test]
fn writer_lock_conflicts_through_a_db_symlink_in_a_different_directory() {
    let t = TempDir::new();
    let home = t.dir("home");
    let db = t.dir("real").join("index.sqlite");
    drop(Store::open(&db).unwrap());
    let alias = t.dir("other").join("alias.sqlite");
    std::os::unix::fs::symlink(&db, &alias).unwrap();
    for (holder, contender) in [(&alias, &db), (&db, &alias)] {
        let _lock = lock_writer(holder).unwrap();
        let refused = t.index(contender, &home);
        assert_eq!(refused.status.code(), Some(1));
        assert!(String::from_utf8_lossy(&refused.stderr).contains("being written by another process"));
    }
    assert!(t.index(&alias, &home).status.success());
}

#[test]
fn a_folder_seen_under_another_device_number_with_its_inode_keeps_its_row() {
    // The same filesystem can get another device number at boot: the inode decides.
    let s = Store::open_in_memory().unwrap();
    let root = s.upsert_root(Path::new("/r"), 1).unwrap();
    let original = stat(42, true);
    let old = s.put(root, b"tree", &original, 1).unwrap().id;
    let leaf = s.put(old, b"leaf", &stat(13, false), 1).unwrap().id;
    let renumbered = Stat {
        dev: original.dev + 1,
        ..original
    };
    let again = s.put(root, b"tree", &renumbered, 2).unwrap();
    assert!(!again.fresh && again.gone_dirs.is_empty());
    assert_eq!(again.id, old);
    assert!(s.row(leaf).unwrap().is_some());
    let row = s.row(old).unwrap().unwrap();
    assert_eq!((row.dev, row.ino), (renumbered.dev, original.ino));
    // Another inode is another folder.
    let other = s.put(root, b"tree", &stat(43, true), 3).unwrap();
    assert!(other.fresh);
    assert_eq!(other.gone_dirs, [old]);
    assert!(s.row(leaf).unwrap().is_none());
}

#[test]
fn the_writer_lock_is_free_at_once_though_a_program_is_just_being_started() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let lock = lock_writer(&db).unwrap();
    // What a new process has until it runs its program: the same open folder.
    let copy = lock.try_clone().unwrap();
    assert!(matches!(lock_writer(&db), Err(Error::InUse)));
    drop(lock);
    drop(lock_writer(&db).unwrap());
    drop(copy);
}

#[test]
fn index_from_before_the_device_column_can_be_indexed_again() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let leaf = t.file("home/leaf");
    let home = t.path("home");
    assert!(t.index(&db, &home).status.success());
    let conn = Connection::open(&db).unwrap();
    conn.execute_batch("ALTER TABLE entries DROP COLUMN dev; UPDATE meta SET value=4 WHERE key='schema';")
        .unwrap();
    drop(conn);
    let output = t.index(&db, &home);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(Store::open_read(&db).unwrap().find(&leaf).unwrap().is_some());
}

#[test]
fn a_file_replaced_by_another_file_keeps_its_row_and_takes_the_new_identity() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let s = Store::open(&db).unwrap();
    let root = s.upsert_root(Path::new("/r"), 1).unwrap();
    let first = s.put(root, b"notes.txt", &stat(7, false), 1).unwrap();
    assert!(first.fresh);
    for (dev, ino) in [(1, 8), (2, 8), (2, 0)] {
        let saved = Stat {
            dev,
            ino,
            size: 99,
            ..stat(ino, false)
        };
        let again = s.put(root, b"notes.txt", &saved, 2).unwrap();
        assert!(!again.fresh && again.gone_dirs.is_empty());
        assert_eq!(again.id, first.id);
        let row = s.row(first.id).unwrap().unwrap();
        assert_eq!((row.dev, row.ino), (dev, ino));
    }
    let size: i64 = Connection::open(&db)
        .unwrap()
        .query_row("SELECT size FROM entries WHERE id=?1", [first.id], |r| r.get(0))
        .unwrap();
    assert_eq!(size, 99);
    let hits = s.substring("notes", 10, 0).unwrap();
    assert_eq!(hits.iter().map(|h| h.id).collect::<Vec<_>>(), [first.id]);
}

#[test]
fn a_file_moved_over_a_file_leaves_the_destination_row_with_the_new_file() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let s = Store::open(&db).unwrap();
    let root = s.upsert_root(Path::new("/r"), 1).unwrap();
    let doc = s.put(root, b"report.odt", &stat(1, false), 1).unwrap().id;
    // Written on another filesystem than the original (dev 9, not 1): the device is
    // taken over too.
    let tmp_stat = Stat {
        size: 4321,
        mtime: 777,
        dev: 9,
        ..stat(2, false)
    };
    let tmp = s.put(root, b".report.tmp", &tmp_stat, 1).unwrap().id;
    let moved = s.move_row(tmp, root, b"report.odt", 5).unwrap();
    assert!(moved.gone.is_empty());
    assert!(moved.replaced);
    assert_eq!(s.lookup(root, b"report.odt").unwrap().unwrap().id, doc);
    assert!(s.row(tmp).unwrap().is_none());
    assert!(s.lookup(root, b".report.tmp").unwrap().is_none());
    let row = s.row(doc).unwrap().unwrap();
    assert_eq!((row.ino, row.dev), (2, 9));
    let stored: (i64, i64, i64) = Connection::open(&db)
        .unwrap()
        .query_row("SELECT size, mtime, gen FROM entries WHERE id=?1", [doc], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })
        .unwrap();
    assert_eq!(stored, (4321, 777, 5));
    // No posting left for the temp name in the full-text table itself.
    let postings: i64 = Connection::open(&db)
        .unwrap()
        .query_row("SELECT count(*) FROM names WHERE names MATCH 'tmp'", [], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(postings, 0);
    assert!(s.substring("tmp", 10, 0).unwrap().is_empty());
    let hits = s.substring("report", 10, 0).unwrap();
    assert_eq!(hits.iter().map(|h| h.id).collect::<Vec<_>>(), [doc]);
}

#[test]
fn a_file_moved_over_a_folder_or_a_folder_over_a_file_replaces_the_row() {
    let s = Store::open_in_memory().unwrap();
    let root = s.upsert_root(Path::new("/r"), 1).unwrap();
    let folder = s.put(root, b"a", &stat(1, true), 1).unwrap().id;
    let inside = s.put(folder, b"inside", &stat(2, false), 1).unwrap().id;
    let file = s.put(root, b"b", &stat(3, false), 1).unwrap().id;
    let moved = s.move_row(file, root, b"a", 2).unwrap();
    assert!(moved.replaced);
    assert_eq!(moved.gone, [folder]);
    assert_eq!(s.lookup(root, b"a").unwrap().unwrap().id, file);
    assert!(s.row(folder).unwrap().is_none() && s.row(inside).unwrap().is_none());
    let dir = s.put(root, b"c", &stat(4, true), 2).unwrap().id;
    let moved = s.move_row(dir, root, b"a", 3).unwrap();
    assert!(moved.replaced && moved.gone.is_empty());
    assert_eq!(s.lookup(root, b"a").unwrap().unwrap().id, dir);
    assert!(s.row(file).unwrap().is_none());
}
