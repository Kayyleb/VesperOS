//! The crawler, store and search together, on real files in a temporary folder.

mod common;

use std::collections::BTreeSet;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};

use common::{TempDir, is_root};
use vesper_search::crawl::crawl;
use vesper_search::rules::Rules;
use vesper_search::search::search;
use vesper_search::store::Store;
use vesper_search::{showable, stored_rules};

fn rules(home: &Path) -> Rules {
    Rules::new(vec![home.to_path_buf()], vec![], false)
}

/// Every path a query finds, through the same query-time check the tool uses.
fn find(store: &Store, rules: &Rules, q: &str) -> BTreeSet<PathBuf> {
    search(store, q, 1000, &|p| showable(rules, p))
        .unwrap()
        .into_iter()
        .map(|h| h.path)
        .collect()
}

fn set(paths: &[&PathBuf]) -> BTreeSet<PathBuf> {
    paths.iter().map(|p| p.to_path_buf()).collect()
}

#[test]
fn indexes_files_and_folders_by_name() {
    let t = TempDir::new();
    let home = t.dir("home");
    let report = t.file("home/Documents/Quarterly Report.odt");
    let docs = t.path("home/Documents");
    let store = Store::open_in_memory().unwrap();
    let r = rules(&home);
    let stats = crawl(&store, &r).unwrap();
    assert_eq!(stats.entries, 2);
    assert_eq!(stats.errors, 0);
    assert_eq!(find(&store, &r, "quarterly"), set(&[&report]));
    assert_eq!(find(&store, &r, "documents"), set(&[&docs]));
    assert_eq!(find(&store, &r, "report.o"), set(&[&report]));
}

#[test]
fn hidden_entries_are_skipped_unless_included() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/.config/notes-app.conf");
    t.file("home/.notes-hidden");
    let visible = t.file("home/notes-visible.txt");
    let store = Store::open_in_memory().unwrap();
    let r = rules(&home);
    crawl(&store, &r).unwrap();
    assert_eq!(find(&store, &r, "notes"), set(&[&visible]));

    let with_hidden = Rules::new(vec![home.clone()], vec![], true);
    crawl(&store, &with_hidden).unwrap();
    assert_eq!(find(&store, &with_hidden, "notes").len(), 3);
}

#[test]
fn exclusions_skip_whole_components_only() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/Work/plan-secret.txt");
    let kept = t.file("home/Workshop/plan-bench.txt");
    let store = Store::open_in_memory().unwrap();
    let r = Rules::new(vec![home.clone()], vec![t.path("home/Work")], false);
    crawl(&store, &r).unwrap();
    assert_eq!(find(&store, &r, "plan"), set(&[&kept]));
    // The excluded folder itself isn't indexed either.
    assert!(find(&store, &r, "work").iter().all(|p| !p.ends_with("Work")));
}

#[test]
fn symlinks_are_indexed_but_never_followed() {
    let t = TempDir::new();
    let home = t.dir("home");
    let target = t.file("outside/target-file.txt");
    t.dir("home/a/b");
    // A loop back up the tree, and a link out of the root.
    symlink(t.path("home/a"), t.path("home/a/b/loop")).unwrap();
    let link = t.path("home/linked-target");
    symlink(&target, &link).unwrap();
    let store = Store::open_in_memory().unwrap();
    let r = rules(&home);
    let stats = crawl(&store, &r).unwrap();
    // a, a/b, a/b/loop, linked-target: the loop isn't walked.
    assert_eq!(stats.entries, 4);
    assert_eq!(find(&store, &r, "target"), set(&[&link]));
    assert_eq!(find(&store, &r, "loop").len(), 1);
}

#[test]
fn names_with_newlines_and_spaces_round_trip() {
    let t = TempDir::new();
    let home = t.dir("home");
    let odd = t.file("home/line one\nline two.txt");
    let store = Store::open_in_memory().unwrap();
    let r = rules(&home);
    crawl(&store, &r).unwrap();
    assert_eq!(find(&store, &r, "line two"), set(&[&odd]));
}

#[test]
fn a_second_crawl_sweeps_deleted_entries_and_keeps_ids() {
    let t = TempDir::new();
    let home = t.dir("home");
    let keep = t.file("home/keep-me.txt");
    let gone = t.file("home/gone/delete-me.txt");
    let store = Store::open_in_memory().unwrap();
    let r = rules(&home);
    crawl(&store, &r).unwrap();
    let before = search(&store, "keep-me", 1, &|_| true).unwrap()[0].id;
    fs::remove_file(&gone).unwrap();
    fs::remove_dir(t.path("home/gone")).unwrap();
    let stats = crawl(&store, &r).unwrap();
    assert_eq!(stats.swept, 2);
    assert_eq!(store.entry_count().unwrap(), 1);
    assert_eq!(search(&store, "keep-me", 1, &|_| true).unwrap()[0].id, before);
    assert_eq!(find(&store, &r, "me.txt"), set(&[&keep]));
}

#[test]
fn a_root_dropped_from_the_rules_is_swept() {
    let t = TempDir::new();
    let a = t.dir("a");
    let b = t.dir("b");
    t.file("a/alpha-file.txt");
    let beta = t.file("b/beta-file.txt");
    let store = Store::open_in_memory().unwrap();
    crawl(&store, &Rules::new(vec![a.clone(), b.clone()], vec![], false)).unwrap();
    let only_b = Rules::new(vec![b.clone()], vec![], false);
    crawl(&store, &only_b).unwrap();
    assert_eq!(store.roots().unwrap(), vec![b.clone()]);
    assert_eq!(find(&store, &only_b, "file"), set(&[&beta]));
    assert!(search(&store, "alpha", 10, &|_| true).unwrap().is_empty());
}

#[test]
fn unreadable_folders_are_counted_and_skipped() {
    if is_root() {
        eprintln!("skipped: permissions don't apply to root");
        return;
    }
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/locked/inside.txt");
    let ok = t.file("home/open/inside-too.txt");
    fs::set_permissions(t.path("home/locked"), fs::Permissions::from_mode(0o000)).unwrap();
    let store = Store::open_in_memory().unwrap();
    let r = rules(&home);
    let stats = crawl(&store, &r).unwrap();
    fs::set_permissions(t.path("home/locked"), fs::Permissions::from_mode(0o700)).unwrap();
    assert_eq!(stats.errors, 1);
    assert_eq!(find(&store, &r, "inside"), set(&[&ok]));
}

#[test]
fn a_missing_root_is_an_error_not_a_crash() {
    let t = TempDir::new();
    let store = Store::open_in_memory().unwrap();
    let stats = crawl(&store, &rules(&t.path("missing"))).unwrap();
    assert_eq!(stats, vec_stats(0, 1, 0));
}

fn vec_stats(entries: u64, errors: u64, swept: usize) -> vesper_search::crawl::Stats {
    vesper_search::crawl::Stats {
        entries,
        errors,
        swept,
    }
}

#[test]
fn deleted_and_newly_excluded_files_are_never_shown() {
    let t = TempDir::new();
    let home = t.dir("home");
    let deleted = t.file("home/old-taxes.pdf");
    let private = t.file("home/Private/taxes-2026.pdf");
    let kept = t.file("home/taxes-public.pdf");
    let db = t.path("index.sqlite");
    let store = Store::open(&db).unwrap();
    crawl(&store, &rules(&home)).unwrap();
    // Without a new crawl: one file deleted, one folder excluded.
    fs::remove_file(&deleted).unwrap();
    store.set_excludes(&[t.path("home/Private")]).unwrap();
    let r = stored_rules(&store).unwrap();
    assert_eq!(find(&store, &r, "taxes"), set(&[&kept]));
    assert!(!find(&store, &r, "taxes").contains(&private));
}

#[test]
fn the_index_file_is_private() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let store = Store::open(&db).unwrap();
    store.begin_crawl().unwrap();
    for f in ["index.sqlite", "index.sqlite-wal", "index.sqlite-shm"] {
        let p = t.path(f);
        if p.exists() {
            assert_eq!(
                fs::metadata(&p).unwrap().permissions().mode() & 0o777,
                0o600,
                "{f}"
            );
        }
    }
}

#[test]
fn a_crawl_killed_midway_is_redone_by_the_next_one() {
    let t = TempDir::new();
    let home = t.dir("home");
    let a = t.file("home/apple-notes.txt");
    let gone = t.file("home/banana-notes.txt");
    let db = t.path("index.sqlite");
    {
        let store = Store::open(&db).unwrap();
        crawl(&store, &rules(&home)).unwrap();
    }
    fs::remove_file(&gone).unwrap();
    let c = t.file("home/cherry-notes.txt");
    {
        // A crawl that dies before committing: its writes are rolled back.
        let store = Store::open(&db).unwrap();
        let g = store.begin_crawl().unwrap();
        store.begin().unwrap();
        let root = store.upsert_root(&home, g).unwrap();
        store.upsert(root, b"cherry-notes.txt", false, 1, 1, g).unwrap();
        // Dropped here without commit, as if killed.
    }
    let store = Store::open(&db).unwrap();
    let r = rules(&home);
    let stats = crawl(&store, &r).unwrap();
    assert_eq!(stats.swept, 1);
    assert_eq!(find(&store, &r, "notes"), set(&[&a, &c]));
}

#[test]
fn a_corrupt_index_is_deleted_and_rebuilt() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    fs::write(
        &db,
        b"this is not a database, just some bytes that are long enough".repeat(100),
    )
    .unwrap();
    fs::write(t.path("index.sqlite-wal"), b"stale").unwrap();
    let store = Store::open(&db).unwrap();
    assert_eq!(store.entry_count().unwrap(), 0);
    let home = t.dir("home");
    let f = t.file("home/rebuilt-file.txt");
    crawl(&store, &rules(&home)).unwrap();
    assert_eq!(find(&store, &rules(&home), "rebuilt"), set(&[&f]));
}

#[test]
fn delete_index_removes_the_database_and_its_side_files() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    {
        let store = Store::open(&db).unwrap();
        store.begin_crawl().unwrap();
    }
    fs::write(t.path("index.sqlite-wal"), b"x").unwrap();
    fs::write(t.path("index.sqlite-shm"), b"x").unwrap();
    vesper_search::store::delete_index(&db).unwrap();
    for f in [
        "index.sqlite",
        "index.sqlite-wal",
        "index.sqlite-shm",
        "index.sqlite-journal",
    ] {
        assert!(!t.path(f).exists(), "{f} left behind");
    }
    // Deleting a missing index is fine.
    vesper_search::store::delete_index(&db).unwrap();
}

#[test]
fn more_entries_than_one_batch() {
    let t = TempDir::new();
    let home = t.dir("home");
    for d in 0..6 {
        let dir = t.dir(&format!("home/d{d}"));
        for f in 0..1000 {
            fs::write(dir.join(format!("f{d}-{f}.dat")), b"").unwrap();
        }
    }
    let store = Store::open_in_memory().unwrap();
    let r = rules(&home);
    let stats = crawl(&store, &r).unwrap();
    assert_eq!(stats.entries, 6006);
    assert_eq!(store.entry_count().unwrap(), 6006);
    assert_eq!(find(&store, &r, "f5-999.dat").len(), 1);
}
