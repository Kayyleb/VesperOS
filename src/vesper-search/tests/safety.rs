//! safety.rs
//!
//! The index never takes over, changes or deletes a file that isn't its own, searches
//! change nothing, and the policy and default exclusions apply at query time.
//! Regression coverage for ab83b22 and 3e4cbf2.
//!
//! Author: Kayyleb
//! Created: 2026-12-10
//! License: GPL-3.0-or-later

mod common;

use std::collections::BTreeSet;
use std::fs;
use std::io::{ErrorKind, Read, Seek};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use common::{TempDir, is_root};
use rusqlite::Connection;
use vesper_search::crawl::crawl;
use vesper_search::rules::{Rules, parse_mountinfo};
use vesper_search::search::search;
use vesper_search::store::{APPLICATION_ID, Error, SCHEMA_VERSION, Store, delete_index};
use vesper_search::{showable, stored_rules};

fn names(paths: &[PathBuf]) -> Vec<String> {
    paths
        .iter()
        .map(|p| p.file_name().unwrap().to_string_lossy().into_owned())
        .collect()
}

fn find(store: &Store, q: &str) -> BTreeSet<PathBuf> {
    let rules = stored_rules(store).unwrap();
    search(store, q, 50, &|p| showable(&rules, p))
        .unwrap()
        .into_iter()
        .map(|h| h.path)
        .collect()
}

/// The CLI with HOME set to `home`, run in `cwd`, with no XDG folders from outside.
fn cli(home: &Path, cwd: &Path, args: &[&str], data_home: Option<&Path>) -> Output {
    let mut c = Command::new(env!("CARGO_BIN_EXE_vesper-search"));
    c.args(args)
        .current_dir(cwd)
        .env("HOME", home)
        .env_remove("XDG_STATE_HOME")
        .env_remove("XDG_DATA_HOME");
    if let Some(d) = data_home {
        c.env("XDG_DATA_HOME", d);
    }
    c.output().unwrap()
}

fn ok(out: Output) -> Output {
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    out
}

/// Another program's SQLite database, with a row in it.
fn foreign_db(path: &Path) -> Vec<u8> {
    let c = Connection::open(path).unwrap();
    c.execute_batch("CREATE TABLE notes(t TEXT); INSERT INTO notes VALUES ('theirs');")
        .unwrap();
    drop(c);
    fs::read(path).unwrap()
}

// 1. Creation

#[test]
fn creating_an_index_leaves_no_staging_file() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let first = Store::open(&db).unwrap().incarnation().unwrap();
    assert_ne!(first, 0);
    let listed = names(&t.listing());
    assert!(listed.contains(&"index.sqlite".to_string()), "{listed:?}");
    for n in &listed {
        assert!(
            ["index.sqlite", "index.sqlite-wal", "index.sqlite-shm"].contains(&n.as_str()),
            "unexpected file {n}"
        );
    }
    // And it is an index: it opens again as one, with the same incarnation.
    assert_eq!(Store::open_read(&db).unwrap().incarnation().unwrap(), first);
}

#[test]
fn killing_creation_leaves_only_staging_files_and_the_next_open_recovers() {
    let t = TempDir::new();
    let home = t.dir("home");
    let dir = t.dir("state");
    let db = dir.join("index.sqlite");
    // The kernel kills the child on its first nonempty SQLite write.
    // The child alone inherits the file size limit, and core dumps are disabled.
    let out = Command::new("/bin/sh")
        .args(["-c", r#"ulimit -c 0 && ulimit -f 0 && exec "$@""#, "create-test"])
        .arg(env!("CARGO_BIN_EXE_vesper-search"))
        .args(["index", "--db"])
        .arg(&db)
        .arg(&home)
        .env("HOME", &home)
        .env_remove("XDG_DATA_HOME")
        .current_dir(&dir)
        .output()
        .unwrap();
    assert_eq!(out.status.signal(), Some(libc::SIGXFSZ), "{out:?}");
    let leftovers: Vec<_> = fs::read_dir(&dir).unwrap().map(|e| e.unwrap().path()).collect();
    assert!(!leftovers.is_empty());
    for path in &leftovers {
        assert!(
            path.file_name()
                .unwrap()
                .as_bytes()
                .starts_with(b".index.sqlite.new-"),
            "{path:?}"
        );
    }
    let incarnation = Store::open(&db).unwrap().incarnation().unwrap();
    assert_ne!(incarnation, 0);
    for path in leftovers {
        assert_eq!(
            fs::symlink_metadata(path).unwrap_err().kind(),
            ErrorKind::NotFound
        );
    }
}

#[test]
fn leftover_side_files_without_an_index_are_refused_and_kept() {
    for suffix in ["-wal", "-shm", "-journal"] {
        let t = TempDir::new();
        let db = t.path("index.sqlite");
        let side = t.path(&format!("index.sqlite{suffix}"));
        fs::write(&side, b"someone else's").unwrap();
        assert!(matches!(Store::open(&db), Err(Error::NotAnIndex)), "{suffix}");
        assert_eq!(fs::read(&side).unwrap(), b"someone else's", "{suffix}");
        assert!(!db.exists(), "{suffix}: created the index anyway");
        assert_eq!(t.listing(), [side], "{suffix}");
    }
    // A side file that is a link to nothing: refused, and the link is kept.
    let t = TempDir::new();
    let wal = t.path("index.sqlite-wal");
    symlink(t.path("nowhere"), &wal).unwrap();
    assert!(matches!(
        Store::open(&t.path("index.sqlite")),
        Err(Error::NotAnIndex)
    ));
    assert!(fs::symlink_metadata(&wal).unwrap().file_type().is_symlink());
    assert!(!t.path("nowhere").exists());
}

#[test]
fn a_crashed_creates_staging_files_are_removed() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let kept = [
        t.file(".index.sqlite.new-0123456789abcde"),
        t.file(".index.sqlite.new-0123456789abcdef0"),
        t.file(".index.sqlite.new-0123456789abcdeg"),
        t.file(".other.sqlite.new-0123456789abcdef"),
        t.file(".index.sqlite.new-0123456789abcdef.txt"),
    ];
    let link = t.path(".index.sqlite.new-aaaaaaaaaaaaaaaa");
    symlink(&kept[0], &link).unwrap();
    let directory = t.dir(".index.sqlite.new-bbbbbbbbbbbbbbbb");
    // Both a fresh create and a reopen sweep staging files, including orphan side files.
    for _ in 0..2 {
        let stale = [
            t.file(".index.sqlite.new-0123456789abcdef"),
            t.file(".index.sqlite.new-0123456789abcdef-wal"),
            t.file(".index.sqlite.new-0123456789abcdef-shm"),
            t.file(".index.sqlite.new-fedcba9876543210-journal"),
        ];
        drop(Store::open(&db).unwrap());
        for p in stale {
            assert_eq!(fs::symlink_metadata(p).unwrap_err().kind(), ErrorKind::NotFound);
        }
        for k in &kept {
            assert_eq!(fs::read(k).unwrap(), b"x");
        }
        assert_eq!(fs::read_link(&link).unwrap(), kept[0]);
        assert!(directory.is_dir());
    }
    // A crash after publication can leave two names for the same completed index.
    let incarnation = Store::open_read(&db).unwrap().incarnation().unwrap();
    let stale_link = t.path(".index.sqlite.new-1111111111111111");
    fs::hard_link(&db, &stale_link).unwrap();
    assert_eq!(Store::open(&db).unwrap().incarnation().unwrap(), incarnation);
    assert_eq!(
        fs::symlink_metadata(stale_link).unwrap_err().kind(),
        ErrorKind::NotFound
    );
}

// 2. file: names are names

#[test]
fn a_db_name_starting_with_file_colon_is_taken_literally() {
    let t = TempDir::new();
    let home = t.dir("home");
    let note = t.file("home/literal-name-note.txt");
    let work = t.dir("work");
    let other = work.join("x.db");
    let before = foreign_db(&other);
    ok(cli(
        &home,
        &work,
        &["index", "--db", "file:x.db", home.to_str().unwrap()],
        None,
    ));
    assert_eq!(fs::read(&other).unwrap(), before, "the URI's target was changed");
    assert!(work.join("file:x.db").is_file(), "no literal file:x.db");
    let out = ok(cli(
        &home,
        &work,
        &["query", "--db", "file:x.db", "literal-name"],
        None,
    ));
    assert_eq!(out.stdout, format!("{}\n", note.display()).as_bytes());
    assert_eq!(fs::read(&other).unwrap(), before);
}

// 3. The index folder

#[test]
fn a_folder_others_can_write_to_is_refused_unless_sticky() {
    let t = TempDir::new();
    for (mode, allowed) in [
        (0o777, false),
        (0o775, false),
        (0o757, false),
        (0o1777, true),
        (0o755, true),
        (0o700, true),
    ] {
        let dir = t.dir(&format!("d{mode:o}"));
        fs::set_permissions(&dir, fs::Permissions::from_mode(mode)).unwrap();
        let result = Store::open(&dir.join("index.sqlite"));
        if allowed {
            assert!(result.is_ok(), "{mode:o}: {:?}", result.err());
        } else {
            assert!(matches!(result, Err(Error::UnsafeFolder)), "{mode:o}");
            assert!(
                fs::read_dir(&dir).unwrap().next().is_none(),
                "{mode:o}: wrote files"
            );
        }
    }
}

#[test]
fn folder_ownership_is_checked_independently_of_mode() {
    let t = TempDir::new();
    let dir = t.dir("folder");
    let db = dir.join("index.sqlite");
    drop(Store::open(&db).unwrap());
    delete_index(&db, APPLICATION_ID).unwrap();
    assert!(fs::read_dir(&dir).unwrap().next().is_none());
    if !is_root() {
        eprintln!("foreign folder ownership needs root");
        return;
    }
    drop(Store::open(&db).unwrap());
    std::os::unix::fs::chown(&dir, Some(65534), None).unwrap();
    assert!(matches!(Store::open_read(&db), Err(Error::UnsafeFolder)));
    assert!(matches!(Store::open(&db), Err(Error::UnsafeFolder)));
}

#[test]
fn only_an_owned_index_is_made_private_on_reopen() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let incarnation = Store::open(&db).unwrap().incarnation().unwrap();
    fs::set_permissions(&db, fs::Permissions::from_mode(0o644)).unwrap();
    assert_eq!(Store::open(&db).unwrap().incarnation().unwrap(), incarnation);
    assert_eq!(fs::metadata(&db).unwrap().mode() & 0o777, 0o600);
    if !is_root() {
        eprintln!("foreign index ownership needs root");
        return;
    }
    fs::set_permissions(&db, fs::Permissions::from_mode(0o644)).unwrap();
    let before = fs::read(&db).unwrap();
    std::os::unix::fs::chown(&db, Some(65534), None).unwrap();
    let link = t.path("link.sqlite");
    symlink(&db, &link).unwrap();
    let journal = t.file("index.sqlite-journal");
    assert!(matches!(Store::open_read(&link), Err(Error::UnsafeFolder)));
    assert!(matches!(
        delete_index(&link, APPLICATION_ID),
        Err(Error::UnsafeFolder)
    ));
    assert_eq!(fs::read_link(&link).unwrap(), db);
    assert_eq!(fs::read(journal).unwrap(), b"x");
    assert!(matches!(Store::open(&db), Err(Error::UnsafeFolder)));
    assert_eq!(fs::read(&db).unwrap(), before);
    assert_eq!(fs::metadata(&db).unwrap().permissions().mode() & 0o777, 0o644);
}

#[test]
fn a_linked_index_is_checked_and_rebuilt_where_it_really_is() {
    let t = TempDir::new();
    let real_dir = t.dir("real");
    let real = real_dir.join("index.sqlite");
    let link = t.path("link.sqlite");
    symlink("real/index.sqlite", &link).unwrap();
    let unrelated = t.file("link.sqlite-journal");
    // An index of an older version, reached through the link, is rebuilt in place.
    let c = Connection::open(&real).unwrap();
    c.execute_batch(&format!(
        "PRAGMA application_id = {APPLICATION_ID};
         CREATE TABLE meta(key TEXT PRIMARY KEY, value INTEGER NOT NULL);
         INSERT INTO meta VALUES ('schema', 2);"
    ))
    .unwrap();
    drop(c);
    let store = Store::open(&link).unwrap();
    assert_eq!(store.entry_count().unwrap(), 0);
    drop(store);
    assert!(
        fs::symlink_metadata(&link).unwrap().file_type().is_symlink(),
        "the link was replaced"
    );
    assert_eq!(fs::read_link(&link).unwrap(), Path::new("real/index.sqlite"));
    assert_eq!(fs::read(&unrelated).unwrap(), b"x");
    assert_eq!(Store::open_read(&real).unwrap().entry_count().unwrap(), 0);
    // The folder that is checked is the real one: a link into a shared folder is refused.
    fs::set_permissions(&real_dir, fs::Permissions::from_mode(0o777)).unwrap();
    assert!(matches!(Store::open(&link), Err(Error::UnsafeFolder)));
    // A link to nothing is refused, not used to make an index somewhere else.
    let dangling = t.path("dangling.sqlite");
    symlink("nowhere", &dangling).unwrap();
    assert!(matches!(Store::open(&dangling), Err(Error::NotAnIndex)));
    assert_eq!(fs::read_link(dangling).unwrap(), Path::new("nowhere"));
    assert!(!t.path("nowhere").exists());
}

// 4. delete_index

#[test]
fn deleting_through_a_link_checks_the_real_folder_and_only_removes_target_files() {
    let t = TempDir::new();
    let dir = t.dir("real");
    let db = dir.join("index.sqlite");
    drop(Store::open(&db).unwrap());
    let before = fs::read(&db).unwrap();
    let link = t.path("link");
    let target = Path::new("real/index.sqlite");
    symlink(target, &link).unwrap();
    let suffixes = ["-wal", "-shm", "-journal"];
    let real_sides = suffixes.map(|s| t.file(&format!("real/index.sqlite{s}")));
    let link_sides = suffixes.map(|s| t.file(&format!("link{s}")));
    for (side, s) in real_sides.iter().zip(suffixes) {
        fs::write(side, common::sqlite_side_contents(s)).unwrap();
    }

    for side in link_sides.iter().chain(&real_sides) {
        fs::set_permissions(side, fs::Permissions::from_mode(0o600)).unwrap();
    }
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o775)).unwrap();
    assert!(matches!(Store::open_read(&link), Err(Error::UnsafeFolder)));
    assert!(matches!(
        delete_index(&link, APPLICATION_ID),
        Err(Error::UnsafeFolder)
    ));
    assert_eq!(fs::read(&db).unwrap(), before);
    for (side, s) in real_sides.iter().zip(suffixes) {
        assert_eq!(fs::read(side).unwrap(), common::sqlite_side_contents(s));
    }

    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    delete_index(&link, APPLICATION_ID).unwrap();
    assert!(fs::read_dir(&dir).unwrap().next().is_none());
    assert_eq!(fs::read_link(&link).unwrap(), target);
    for side in &link_sides {
        assert_eq!(fs::read(side).unwrap(), b"x");
    }

    // The same link now dangles. Side files under either name must survive.
    for side in &real_sides {
        fs::write(side, b"orphan").unwrap();
        fs::set_permissions(side, fs::Permissions::from_mode(0o600)).unwrap();
    }
    assert!(matches!(
        delete_index(&link, APPLICATION_ID),
        Err(Error::NotAnIndex)
    ));
    assert!(!db.exists());
    assert_eq!(fs::read_link(&link).unwrap(), target);
    for side in real_sides {
        assert_eq!(fs::read(side).unwrap(), b"orphan");
    }
    for side in link_sides {
        assert_eq!(fs::read(side).unwrap(), b"x");
    }
}

#[test]
fn delete_index_only_deletes_an_index() {
    let t = TempDir::new();
    let doc = t.path("notes.sqlite");
    let before = foreign_db(&doc);
    let sides = ["-wal", "-shm", "-journal"].map(|s| t.file(&format!("notes.sqlite{s}")));
    assert!(matches!(
        delete_index(&doc, APPLICATION_ID),
        Err(Error::NotAnIndex)
    ));
    assert_eq!(fs::read(&doc).unwrap(), before);
    for side in sides {
        assert_eq!(fs::read(side).unwrap(), b"x");
    }
    let empty = t.file("empty.sqlite");
    fs::write(&empty, b"").unwrap();
    assert!(matches!(
        delete_index(&empty, APPLICATION_ID),
        Err(Error::NotAnIndex)
    ));
    assert!(empty.exists());

    // No index: nothing is touched, not even files named like its side files.
    let missing = t.path("gone.sqlite");
    let sides = ["-wal", "-shm", "-journal"].map(|s| t.file(&format!("gone.sqlite{s}")));
    delete_index(&missing, APPLICATION_ID).unwrap();
    for side in sides {
        assert_eq!(fs::read(side).unwrap(), b"x");
    }
}

#[test]
fn a_folder_under_a_side_files_name_keeps_the_index_for_a_retry() {
    for suffix in ["-wal", "-shm", "-journal"] {
        let t = TempDir::new();
        let db = t.path("index.sqlite");
        drop(Store::open(&db).unwrap());
        let before = fs::read(&db).unwrap();
        // Not a file of SQLite's: nothing is deleted.
        let side = t.path(&format!("index.sqlite{suffix}"));
        if side.exists() {
            fs::remove_file(&side).unwrap();
        }
        fs::create_dir(&side).unwrap();
        assert!(
            matches!(delete_index(&db, APPLICATION_ID), Err(Error::NotAnIndex)),
            "{suffix}"
        );
        assert_eq!(fs::read(&db).unwrap(), before);
        fs::remove_dir(side).unwrap();
        delete_index(&db, APPLICATION_ID).unwrap();
        assert!(t.listing().is_empty());
    }
}

// 5. Schema version before DDL

#[test]
fn an_older_index_is_rebuilt_not_failed() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let c = Connection::open(&db).unwrap();
    c.execute_batch(&format!(
        "PRAGMA application_id = {APPLICATION_ID};
         CREATE TABLE meta(key TEXT PRIMARY KEY, value INTEGER NOT NULL);
         INSERT INTO meta VALUES ('schema', 2), ('incarnation', 7);
         CREATE TABLE entries(id INTEGER PRIMARY KEY, parent INTEGER);
         INSERT INTO entries VALUES (1, 0);"
    ))
    .unwrap();
    drop(c);
    let old_inode = fs::File::open(&db).unwrap();
    let store = Store::open(&db).unwrap();
    assert_eq!(store.entry_count().unwrap(), 0);
    assert_ne!(store.incarnation().unwrap(), 0);
    // Holding the old inode prevents reuse. Rebuild identity is deterministic.
    assert_ne!(
        old_inode.metadata().unwrap().ino(),
        fs::metadata(&db).unwrap().ino()
    );
    drop(store);
    let schema: i64 = Connection::open(&db)
        .unwrap()
        .query_row("SELECT value FROM meta WHERE key = 'schema'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(schema, SCHEMA_VERSION);
}

// 6. Read-only opening

#[test]
fn readers_check_the_folder_before_returning_results() {
    let t = TempDir::new();
    let home = t.dir("home");
    let note = t.file("home/test-note");
    let dir = t.dir("state");
    let db = dir.join("index.sqlite");
    let path = db.to_str().unwrap();
    ok(cli(&home, &home, &["index", "--db", path, "."], None));
    let query = || cli(&home, &home, &["query", "--db", path, "test-note"], None);
    assert_eq!(ok(query()).stdout, format!("{}\n", note.display()).as_bytes());
    for mode in [0o775, 0o757] {
        fs::set_permissions(&dir, fs::Permissions::from_mode(mode)).unwrap();
        assert!(
            matches!(Store::open_read(&db), Err(Error::UnsafeFolder)),
            "{mode:o}"
        );
        // Checked before the file is read: even a missing index is refused here.
        assert!(matches!(
            Store::open_read(&dir.join("missing")),
            Err(Error::UnsafeFolder)
        ));
        let out = query();
        assert_eq!(out.status.code(), Some(1));
        assert!(out.stdout.is_empty());
    }
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o1777)).unwrap();
    assert_eq!(ok(query()).stdout, format!("{}\n", note.display()).as_bytes());
    assert!(
        matches!(Store::open_read(&dir.join("missing")), Err(Error::Io(e)) if e.kind() == ErrorKind::NotFound)
    );
}

#[test]
fn open_read_creates_and_changes_nothing() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let err = Store::open_read(&db).err().unwrap();
    assert!(
        matches!(&err, Error::Io(e) if e.kind() == ErrorKind::NotFound),
        "{err}"
    );
    assert!(t.listing().is_empty(), "created files");

    let empty = t.path("empty.sqlite");
    fs::write(&empty, b"").unwrap();
    assert!(matches!(Store::open_read(&empty), Err(Error::NotAnIndex)));
    assert_eq!(fs::metadata(&empty).unwrap().len(), 0);
    let doc = t.path("doc.sqlite");
    let before = foreign_db(&doc);
    assert!(matches!(Store::open_read(&doc), Err(Error::NotAnIndex)));
    assert_eq!(fs::read(&doc).unwrap(), before);

    // An index of an older version is reported, not rebuilt.
    let old = t.path("old.sqlite");
    let c = Connection::open(&old).unwrap();
    c.execute_batch(&format!(
        "PRAGMA application_id = {APPLICATION_ID};
         CREATE TABLE meta(key TEXT PRIMARY KEY, value INTEGER NOT NULL);
         INSERT INTO meta VALUES ('schema', 2);"
    ))
    .unwrap();
    drop(c);
    let before = fs::read(&old).unwrap();
    let listed = t.listing();
    assert!(matches!(Store::open_read(&old), Err(Error::OldSchema)));
    assert_eq!(fs::read(&old).unwrap(), before);
    assert_eq!(t.listing(), listed);

    // An index opened for reading can't be written, even by its owner or root.
    let db = t.path("index.sqlite");
    drop(Store::open(&db).unwrap());
    let reader = Store::open_read(&db).unwrap();
    let error = reader.set_include_hidden(true).unwrap_err();
    assert!(
        matches!(error, Error::Sql(ref e) if e.sqlite_error_code() == Some(rusqlite::ErrorCode::ReadOnly)),
        "{error}"
    );
    assert!(!reader.include_hidden().unwrap());
}

#[test]
fn a_query_leaves_the_index_bytes_alone() {
    let t = TempDir::new();
    let home = t.dir("home");
    let note = t.file("home/untouched-note.txt");
    let db = t.path("idx/index.sqlite");
    let dbs = db.to_str().unwrap();
    ok(cli(
        &home,
        &home,
        &["index", "--db", dbs, home.to_str().unwrap()],
        None,
    ));
    // The new result exists only in committed WAL frames when the query runs.
    let wal_only = t.file("home/wal-only-note");
    let writer = Store::open(&db).unwrap();
    let generation = writer.begin_crawl().unwrap();
    let root = writer.upsert_root(&home, generation).unwrap();
    writer
        .upsert(root, b"wal-only-note", false, 1, 0, generation)
        .unwrap();
    let wal = t.path("idx/index.sqlite-wal");
    let wal_before = fs::read(&wal).unwrap();
    assert!(wal_before.len() > 32, "expected committed WAL frames");
    // Closing a plain descriptor for the index here would release the writer's
    // POSIX locks. Keep it open for both snapshots and until the writer closes.
    let mut index_file = fs::File::open(&db).unwrap();
    let mut before = Vec::new();
    index_file.read_to_end(&mut before).unwrap();
    let out = ok(cli(&home, &home, &["query", "--db", dbs, "wal-only"], None));
    assert_eq!(out.stdout, format!("{}\n", wal_only.display()).as_bytes());
    index_file.rewind().unwrap();
    let mut after = Vec::new();
    index_file.read_to_end(&mut after).unwrap();
    assert_eq!(after, before, "a query changed the index");
    assert_eq!(fs::read(&wal).unwrap(), wal_before, "a query changed the WAL");
    drop(writer);
    // A read-only index can still be searched, and keeps its mode (opening it for
    // writing would set 0600).
    fs::set_permissions(&db, fs::Permissions::from_mode(0o400)).unwrap();
    let out = ok(cli(&home, &home, &["query", "--db", dbs, "untouched"], None));
    assert_eq!(out.stdout, format!("{}\n", note.display()).as_bytes());
    assert_eq!(fs::metadata(&db).unwrap().permissions().mode() & 0o777, 0o400);
}

// 7. Policy

#[test]
fn a_dropped_root_stops_showing_before_any_crawl() {
    let t = TempDir::new();
    let a = t.dir("a");
    let b = t.dir("b");
    let in_a = t.file("a/policy-note-a.txt");
    let in_b = t.file("b/policy-note-b.txt");
    let store = Store::open(&t.path("index.sqlite")).unwrap();
    let roots = vec![a.clone(), b.clone()];
    store.set_policy(&roots, &[], false).unwrap();
    crawl(&store, &Rules::new(roots, vec![], false)).unwrap();
    assert_eq!(find(&store, "policy-note"), BTreeSet::from([in_a.clone(), in_b]));
    let rows = store.entry_count().unwrap();
    store.set_policy(std::slice::from_ref(&a), &[], false).unwrap();
    assert_eq!(store.entry_count().unwrap(), rows, "rows are still there");
    assert_eq!(find(&store, "policy-note"), BTreeSet::from([in_a]));
}

#[test]
fn a_policy_with_no_roots_shows_nothing() {
    let t = TempDir::new();
    let a = t.dir("a");
    t.file("a/empty-policy-note.txt");
    let store = Store::open(&t.path("index.sqlite")).unwrap();
    store.set_policy(std::slice::from_ref(&a), &[], false).unwrap();
    crawl(&store, &Rules::new(vec![a.clone()], vec![], false)).unwrap();
    assert_eq!(find(&store, "empty-policy").len(), 1);
    store.set_policy(&[], &[], false).unwrap();
    assert!(store.roots().unwrap().is_empty());
    assert!(find(&store, "empty-policy").is_empty());
}

#[test]
fn a_fresh_reader_applies_replaced_exclusions_and_hidden_policy_to_existing_rows() {
    let t = TempDir::new();
    let root = t.dir("home");
    let hidden = t.file("home/.hidden/policy-hit");
    let private = t.file("home/Private/policy-hit");
    let ordinary = t.file("home/Privateer/policy-hit");
    let db = t.path("index.sqlite");
    let roots = [root.clone()];
    let store = Store::open(&db).unwrap();
    crawl(&store, &Rules::new(vec![root.clone()], vec![], true)).unwrap();
    let rows = store.entry_count().unwrap();
    drop(store);
    let query = || {
        let reader = Store::open_read(&db).unwrap();
        assert_eq!(reader.entry_count().unwrap(), rows);
        find(&reader, "policy-hit")
    };
    Store::open(&db)
        .unwrap()
        .set_policy(&roots, &[root.join("Private")], true)
        .unwrap();
    assert_eq!(query(), BTreeSet::from([hidden.clone(), ordinary.clone()]));
    Store::open(&db).unwrap().set_policy(&roots, &[], false).unwrap();
    assert_eq!(query(), BTreeSet::from([private.clone(), ordinary.clone()]));
    Store::open(&db).unwrap().set_policy(&roots, &[], true).unwrap();
    assert_eq!(query(), BTreeSet::from([hidden, private, ordinary]));
}

#[test]
fn set_policy_is_all_or_nothing() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let store = Store::open(&db).unwrap();
    let (old_root, old_ex) = (t.path("old"), t.path("old/private"));
    store
        .set_policy(
            std::slice::from_ref(&old_root),
            std::slice::from_ref(&old_ex),
            false,
        )
        .unwrap();
    Connection::open(&db)
        .unwrap()
        .execute_batch(
            "CREATE TRIGGER refuse_policy BEFORE UPDATE ON meta WHEN NEW.key = 'policy'
             BEGIN SELECT RAISE(ABORT, 'policy refused'); END;",
        )
        .unwrap();
    let err = store
        .set_policy(&[t.path("new")], &[t.path("new/x")], true)
        .unwrap_err();
    assert!(err.to_string().contains("policy refused"), "{err}");
    assert_eq!(store.roots().unwrap(), [old_root]);
    assert_eq!(store.excludes().unwrap(), [old_ex]);
    assert!(!store.include_hidden().unwrap());
}

// 8. Default exclusions

#[test]
fn the_trash_is_never_indexed_or_shown() {
    let t = TempDir::new();
    let home = t.dir("home");
    let shown = t.file("home/.config/trash-test-kept");
    t.file("home/.local/share/Trash/files/trash-test-gone");
    let db = t.path("idx/index.sqlite");
    let dbs = db.to_str().unwrap();
    ok(cli(
        &home,
        &home,
        &["index", "--hidden", "--db", dbs, home.to_str().unwrap()],
        None,
    ));
    let out = ok(cli(&home, &home, &["query", "--db", dbs, "trash"], None));
    assert_eq!(out.stdout, format!("{}\n", shown.display()).as_bytes());
    let store = Store::open(&db).unwrap();
    assert_eq!(
        store.substring("trash", 10, 0).unwrap().len(),
        1,
        "indexed the Trash"
    );
    // Leave real, queryable rows for Trash. Only the reader's default exclusion
    // can hide them now. The CLI above indexed with hidden files enabled.
    crawl(&store, &Rules::new(vec![home.clone()], vec![], true)).unwrap();
    assert!(
        store
            .substring("trash", 10, 0)
            .unwrap()
            .iter()
            .any(|c| c.lname == "trash-test-gone")
    );
    drop(store);
    let out = ok(cli(&home, &home, &["query", "--db", dbs, "trash-test"], None));
    assert_eq!(out.stdout, format!("{}\n", shown.display()).as_bytes());
}

#[test]
fn xdg_data_home_moves_the_trash() {
    let t = TempDir::new();
    let home = t.dir("home");
    let data = t.dir("home/data");
    let default_place = t.file("home/.local/share/Trash/files/xdg-trash-old");
    t.file("home/data/Trash/files/xdg-trash-new");
    let db = t.path("idx/index.sqlite");
    let dbs = db.to_str().unwrap();
    let args = ["index", "--hidden", "--db", dbs, home.to_str().unwrap()];
    ok(cli(&home, &home, &args, Some(&data)));
    let out = ok(cli(
        &home,
        &home,
        &["query", "--db", dbs, "xdg-trash"],
        Some(&data),
    ));
    assert_eq!(out.stdout, format!("{}\n", default_place.display()).as_bytes());
}

#[test]
fn removable_media_is_excluded_below_a_root_but_not_as_one() {
    let under_slash = Rules::new(vec![PathBuf::from("/")], vec![], false).with_default_excludes();
    assert!(!under_slash.allows(Path::new("/media/usb/photo.jpg")));
    assert!(!under_slash.allows(Path::new("/run/media/u/usb/photo.jpg")));
    assert!(under_slash.allows(Path::new("/srv/photo.jpg")));
    assert!(under_slash.allows(Path::new("/media-backup/photo.jpg")));
    assert!(under_slash.allows(Path::new("/run/media-backup/photo.jpg")));
    let usb = Rules::new(vec![PathBuf::from("/media/usb")], vec![], false).with_default_excludes();
    assert!(usb.allows(Path::new("/media/usb/photo.jpg")));
    let run = Rules::new(vec![PathBuf::from("/run/media/u/usb")], vec![], false).with_default_excludes();
    assert!(run.allows(Path::new("/run/media/u/usb/photo.jpg")));
    // A root that is exactly one of them: the user chose it.
    for root in ["/media", "/run/media"] {
        let r = Rules::new(vec![PathBuf::from(root)], vec![], false).with_default_excludes();
        assert!(r.allows(&Path::new(root).join("usb/photo.jpg")), "{root}");
    }
}

#[test]
fn overlapping_roots_can_select_all_or_part_of_removable_media() {
    for media in [Path::new("/media"), Path::new("/run/media")] {
        let usb = media.join("usb");
        let rules = Rules::new(vec!["/".into(), usb.clone()], vec![], false).with_default_excludes();
        assert!(rules.allows(&usb.join("photo.jpg")));
        assert!(!rules.allows(&media.join("other/x")));
        let rules = Rules::new(vec!["/".into(), media.into()], vec![], false).with_default_excludes();
        assert!(rules.allows(&media.join("x")));
    }
}

#[test]
fn a_chosen_root_can_select_all_or_part_of_the_trash() {
    let t = TempDir::new();
    let home = t.dir("home");
    let trash = t.dir("home/Trash");
    let chosen = t.dir("home/Trash/chosen");
    let photo = t.file("home/Trash/chosen/photo");
    let other = t.file("home/Trash/other-photo");
    let db = t.path("index.sqlite");
    let db = db.to_str().unwrap();
    for root in [&chosen, &trash] {
        ok(cli(
            &home,
            &home,
            &["index", "--db", db, ".", root.to_str().unwrap()],
            Some(&home),
        ));
        let out = ok(cli(&home, &home, &["query", "--db", db, "photo"], Some(&home)));
        let paths: BTreeSet<_> = String::from_utf8(out.stdout)
            .unwrap()
            .lines()
            .map(PathBuf::from)
            .collect();
        let expected = if root == &trash {
            BTreeSet::from([photo.clone(), other.clone()])
        } else {
            BTreeSet::from([photo.clone()])
        };
        assert_eq!(paths, expected);
    }
}

// 9. Query-time ancestor check

#[test]
fn a_folder_replaced_by_a_link_hides_its_old_results() {
    let t = TempDir::new();
    let home = t.dir("home");
    let indexed = t.file("home/a/nested/ancestor-report.txt");
    t.file("elsewhere/nested/ancestor-report.txt");
    let store = Store::open(&t.path("index.sqlite")).unwrap();
    store.set_policy(std::slice::from_ref(&home), &[], false).unwrap();
    crawl(&store, &Rules::new(vec![home.clone()], vec![], false)).unwrap();
    assert_eq!(find(&store, "ancestor-report"), BTreeSet::from([indexed.clone()]));
    fs::rename(t.path("home/a"), t.path("home/a-old")).unwrap();
    symlink(t.path("elsewhere"), t.path("home/a")).unwrap();
    // The path still exists (through the link), but it isn't the file that was indexed.
    assert!(indexed.exists());
    assert!(find(&store, "ancestor-report").is_empty());
}

// 10. mountinfo bytes

#[test]
fn mountinfo_with_a_non_utf8_mount_point_still_parses() {
    let mut text = b"36 1 0:30 / / rw - ext4 /dev/sda1 rw\n".to_vec();
    text.extend_from_slice(b"40 36 0:40 / /home/u/caf\xe9 rw - nfs4 srv:/x rw\n");
    text.extend_from_slice(b"41 36 0:41 / /home/u/Vault rw - fuse.gocryptfs v rw\n");
    let mounts = parse_mountinfo(&text);
    assert_eq!(mounts.len(), 3);
    assert_eq!(mounts[1].0.as_os_str().as_bytes(), b"/home/u/caf\xe9");
    assert_eq!(mounts[1].1, "nfs4");
    assert_eq!(
        mounts[2],
        (PathBuf::from("/home/u/Vault"), "fuse.gocryptfs".to_string())
    );
}

// 11. CLI output

#[test]
fn a_missing_root_is_reported_without_its_path() {
    let t = TempDir::new();
    let home = t.dir("home");
    let missing = t.path("home/secret-project-folder");
    let db = t.path("idx/index.sqlite");
    let out = cli(
        &home,
        &home,
        &["index", "--db", db.to_str().unwrap(), missing.to_str().unwrap()],
        None,
    );
    assert_eq!(out.status.code(), Some(1));
    assert!(out.stdout.is_empty());
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("not a folder"), "{err}");
    assert!(!t.path("idx").exists(), "failed later than the root check");
    assert!(!err.contains("secret-project"), "{err}");
    assert!(!err.contains(home.to_str().unwrap()), "{err}");
}

#[test]
fn query_dash_zero_keeps_a_newline_in_a_name_whole() {
    let t = TempDir::new();
    let home = t.dir("home");
    let odd = t.file("home/first line\nsecond-zeta.txt");
    let plain = t.file("home/plain-zeta.txt");
    #[cfg(target_os = "linux")]
    let raw = home.join(std::ffi::OsStr::from_bytes(b"raw-\xff-zeta"));
    #[cfg(target_os = "linux")]
    fs::write(&raw, b"x").unwrap();
    let db = t.path("idx/index.sqlite");
    let dbs = db.to_str().unwrap();
    ok(cli(
        &home,
        &home,
        &["index", "--db", dbs, home.to_str().unwrap()],
        None,
    ));
    let out = ok(cli(&home, &home, &["query", "--db", dbs, "-0", "zeta"], None));
    let mut results: Vec<&[u8]> = out
        .stdout
        .strip_suffix(b"\0")
        .unwrap()
        .split(|&b| b == 0)
        .collect();
    results.sort_unstable();
    let expected = [
        odd.as_os_str().as_bytes(),
        plain.as_os_str().as_bytes(),
        #[cfg(target_os = "linux")]
        raw.as_os_str().as_bytes(),
    ];
    assert_eq!(results, expected);
}
