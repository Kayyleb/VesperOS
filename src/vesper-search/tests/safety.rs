//! The index never takes over, changes or deletes a file that isn't its own, searches
//! change nothing, and the policy and default exclusions apply at query time.
//! (Codex's PR review of step 1; fixes in ab83b22.)

mod common;

use std::collections::BTreeSet;
use std::fs;
use std::io::ErrorKind;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{PermissionsExt, symlink};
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
    drop(Store::open(&db).unwrap());
    let listed = names(&t.listing());
    assert!(listed.contains(&"index.sqlite".to_string()), "{listed:?}");
    for n in &listed {
        assert!(
            ["index.sqlite", "index.sqlite-wal", "index.sqlite-shm"].contains(&n.as_str()),
            "unexpected file {n}"
        );
    }
    // And it is an index: it opens again as one, with the same incarnation.
    let first = Store::open(&db).unwrap().incarnation().unwrap();
    assert_eq!(Store::open(&db).unwrap().incarnation().unwrap(), first);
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
    let stale = t.file(".index.sqlite.new-0123456789abcdef");
    let stale_wal = t.file(".index.sqlite.new-0123456789abcdef-wal");
    // Not ours: other names, or not 16 hex digits.
    let kept = [
        t.file(".index.sqlite.new-notours"),
        t.file(".other.sqlite.new-0123456789abcdef"),
        t.file(".index.sqlite.new-0123456789abcdef.txt"),
    ];
    drop(Store::open(&db).unwrap());
    assert!(!stale.exists() && !stale_wal.exists());
    for k in &kept {
        assert!(k.exists(), "{}", k.display());
    }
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
fn a_folder_owned_by_another_user_is_refused() {
    if !is_root() {
        eprintln!("skipped: needs root to give a folder to another user");
        return;
    }
    let t = TempDir::new();
    let dir = t.dir("theirs");
    std::os::unix::fs::chown(&dir, Some(65534), None).unwrap();
    assert!(matches!(
        Store::open(&dir.join("index.sqlite")),
        Err(Error::UnsafeFolder)
    ));
}

#[test]
fn an_index_file_owned_by_another_user_is_refused() {
    if !is_root() {
        eprintln!("skipped: needs root to give a file to another user");
        return;
    }
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    drop(Store::open(&db).unwrap());
    fs::set_permissions(&db, fs::Permissions::from_mode(0o644)).unwrap();
    std::os::unix::fs::chown(&db, Some(65534), None).unwrap();
    assert!(matches!(Store::open(&db), Err(Error::UnsafeFolder)));
    assert_eq!(fs::metadata(&db).unwrap().permissions().mode() & 0o777, 0o644);
}

#[test]
fn a_linked_index_is_checked_and_rebuilt_where_it_really_is() {
    let t = TempDir::new();
    let real_dir = t.dir("real");
    let real = real_dir.join("index.sqlite");
    let link = t.path("link.sqlite");
    symlink(&real, &link).unwrap();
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
    assert_eq!(fs::read_link(&link).unwrap(), real);
    assert_eq!(Store::open_read(&real).unwrap().entry_count().unwrap(), 0);
    // The folder that is checked is the real one: a link into a shared folder is refused.
    fs::set_permissions(&real_dir, fs::Permissions::from_mode(0o777)).unwrap();
    assert!(matches!(Store::open(&link), Err(Error::UnsafeFolder)));
    // A link to nothing is refused, not used to make an index somewhere else.
    let dangling = t.path("dangling.sqlite");
    symlink(t.path("nowhere/index.sqlite"), &dangling).unwrap();
    assert!(matches!(Store::open(&dangling), Err(Error::NotAnIndex)));
    assert!(!t.path("nowhere").exists());
}

// 4. delete_index

#[test]
fn delete_index_only_deletes_an_index() {
    let t = TempDir::new();
    let doc = t.path("notes.sqlite");
    let before = foreign_db(&doc);
    assert!(matches!(delete_index(&doc), Err(Error::NotAnIndex)));
    assert_eq!(fs::read(&doc).unwrap(), before);
    let empty = t.file("empty.sqlite");
    fs::write(&empty, b"").unwrap();
    assert!(matches!(delete_index(&empty), Err(Error::NotAnIndex)));
    assert!(empty.exists());

    // No index: nothing is touched, not even files named like its side files.
    let missing = t.path("gone.sqlite");
    let wal = t.file("gone.sqlite-wal");
    delete_index(&missing).unwrap();
    assert!(wal.exists());

    let db = t.path("index.sqlite");
    drop(Store::open(&db).unwrap());
    fs::write(t.path("index.sqlite-journal"), b"").unwrap();
    delete_index(&db).unwrap();
    for suffix in ["", "-wal", "-shm", "-journal"] {
        assert!(!t.path(&format!("index.sqlite{suffix}")).exists(), "{suffix}");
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
    let store = Store::open(&db).unwrap();
    assert_eq!(store.entry_count().unwrap(), 0);
    let incarnation = store.incarnation().unwrap();
    assert!(
        incarnation != 0 && incarnation != 7,
        "kept the old index's {incarnation}"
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
    assert!(reader.set_include_hidden(true).is_err());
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
    let before = fs::read(&db).unwrap();
    let out = ok(cli(&home, &home, &["query", "--db", dbs, "untouched"], None));
    assert_eq!(out.stdout, format!("{}\n", note.display()).as_bytes());
    assert_eq!(fs::read(&db).unwrap(), before, "a query changed the index");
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
            "CREATE TRIGGER no_excludes BEFORE INSERT ON excludes
             BEGIN SELECT RAISE(ABORT, 'excludes refused'); END;",
        )
        .unwrap();
    let err = store
        .set_policy(&[t.path("new")], &[t.path("new/x")], true)
        .unwrap_err();
    assert!(err.to_string().contains("excludes refused"), "{err}");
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
    let store = Store::open_read(&db).unwrap();
    assert_eq!(
        store.substring("trash", 10, 0).unwrap().len(),
        1,
        "indexed the Trash"
    );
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

// 9. Query-time ancestor check

#[test]
fn a_folder_replaced_by_a_link_hides_its_old_results() {
    let t = TempDir::new();
    let home = t.dir("home");
    let indexed = t.file("home/a/ancestor-report.txt");
    t.file("elsewhere/ancestor-report.txt");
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
    let db = t.path("idx/index.sqlite");
    let dbs = db.to_str().unwrap();
    ok(cli(
        &home,
        &home,
        &["index", "--db", dbs, home.to_str().unwrap()],
        None,
    ));
    let out = ok(cli(&home, &home, &["query", "--db", dbs, "-0", "zeta"], None));
    let results: BTreeSet<&[u8]> = out
        .stdout
        .strip_suffix(b"\0")
        .unwrap()
        .split(|&b| b == 0)
        .collect();
    let expected: BTreeSet<&[u8]> =
        BTreeSet::from([odd.as_os_str().as_bytes(), plain.as_os_str().as_bytes()]);
    assert_eq!(results, expected);
}
