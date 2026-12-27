//! index.rs
//!
//! The crawler, store and search together, on real files in a temporary folder.
//!
//! Author: Kayyleb
//! Created: 2026-12-10
//! License: GPL-3.0-or-later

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
    let config = t.file("home/.config/notes-app.conf");
    let hidden = t.file("home/.notes-hidden");
    let visible = t.file("home/notes-visible.txt");
    let store = Store::open_in_memory().unwrap();
    let r = rules(&home);
    crawl(&store, &r).unwrap();
    assert_eq!(find(&store, &r, "notes"), set(&[&visible]));

    let with_hidden = Rules::new(vec![home.clone()], vec![], true);
    crawl(&store, &with_hidden).unwrap();
    assert_eq!(
        find(&store, &with_hidden, "notes"),
        set(&[&config, &hidden, &visible])
    );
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
    let hits = search(&store, "work", 10, &|_| true).unwrap();
    assert_eq!(
        hits.iter().map(|h| &h.path).collect::<Vec<_>>(),
        [&home.join("Workshop")]
    );
}

#[test]
fn symlinks_are_indexed_but_never_followed() {
    let t = TempDir::new();
    let home = t.dir("home");
    let target = t.file("outside/target-file.txt");
    t.dir("home/a/b");
    // A loop back up the tree, and a link out of the root.
    let loop_link = t.path("home/a/b/loop");
    symlink(t.path("home/a"), &loop_link).unwrap();
    let link = t.path("home/linked-target");
    symlink(&target, &link).unwrap();
    let store = Store::open_in_memory().unwrap();
    let r = rules(&home);
    let stats = crawl(&store, &r).unwrap();
    // a, a/b, a/b/loop, linked-target: the loop isn't walked.
    assert_eq!(stats.entries, 4);
    assert_eq!(find(&store, &r, "target"), set(&[&link]));
    assert_eq!(find(&store, &r, "loop"), set(&[&loop_link]));
    assert!(!search(&store, "loop", 1, &|_| true).unwrap()[0].is_dir);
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
fn a_root_replaced_between_crawls_gives_its_files_new_ids() {
    let t = TempDir::new();
    let work = t.dir("work");
    t.file("work/report.odt");
    let store = Store::open_in_memory().unwrap();
    let r = rules(&work);
    crawl(&store, &r).unwrap();
    let before = search(&store, "report", 1, &|_| true).unwrap()[0].id;
    // Another folder at the root's path, with a file of the same name.
    fs::rename(&work, t.path("work.old")).unwrap();
    let new = t.file("work/report.odt");
    crawl(&store, &r).unwrap();
    let after = search(&store, "report", 1, &|_| true).unwrap()[0].id;
    assert_ne!(after, before);
    assert_eq!(store.entry_count().unwrap(), 1);
    assert_eq!(find(&store, &r, "report"), set(&[&new]));
}

#[test]
fn a_device_number_changed_between_crawls_keeps_the_ids() {
    let t = TempDir::new();
    let work = t.dir("work");
    let doc = t.file("work/docs/report.odt");
    let db = t.path("index.sqlite");
    let store = Store::open(&db).unwrap();
    let r = rules(&work);
    crawl(&store, &r).unwrap();
    let ids = |s: &Store| [&work, &t.path("work/docs"), &doc].map(|p| s.find(p).unwrap().unwrap());
    let before = ids(&store);
    // The same filesystem under another device number (disks found in another order).
    rusqlite::Connection::open(&db)
        .unwrap()
        .execute("UPDATE entries SET dev = dev + 1", [])
        .unwrap();
    crawl(&store, &r).unwrap();
    assert_eq!(ids(&store), before);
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
    let inside = t.file("home/locked/inside.txt");
    let ok = t.file("home/open/inside-too.txt");
    let store = Store::open_in_memory().unwrap();
    let r = rules(&home);
    crawl(&store, &r).unwrap();
    assert_eq!(find(&store, &r, "inside"), set(&[&inside, &ok]));
    fs::set_permissions(t.path("home/locked"), fs::Permissions::from_mode(0o000)).unwrap();
    let stats = crawl(&store, &r).unwrap();
    fs::set_permissions(t.path("home/locked"), fs::Permissions::from_mode(0o700)).unwrap();
    assert_eq!(stats.errors, 1);
    assert_eq!(stats.swept, 1);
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
        clean: true,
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
    assert_eq!(
        find(&store, &rules(&home), "taxes"),
        set(&[&deleted, &private, &kept])
    );
    // Without a new crawl: one file deleted, one folder excluded.
    fs::remove_file(&deleted).unwrap();
    store.set_excludes(&[t.path("home/Private")]).unwrap();
    let r = stored_rules(&store).unwrap();
    assert_eq!(find(&store, &r, "taxes"), set(&[&kept]));
}

#[test]
fn the_index_file_is_private() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let store = Store::open(&db).unwrap();
    store.begin_crawl().unwrap();
    for f in ["index.sqlite", "index.sqlite-wal", "index.sqlite-shm"] {
        let mode = fs::metadata(t.path(f)).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "{f}");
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
    // Check rollback before a new crawl can repair an accidentally committed row.
    assert_eq!(store.entry_count().unwrap(), 2);
    assert!(store.prefix("cherry", 10, 0).unwrap().is_empty());
    assert_eq!(store.prefix("banana", 10, 0).unwrap().len(), 1);
    let r = rules(&home);
    let stats = crawl(&store, &r).unwrap();
    assert_eq!(stats.swept, 1);
    assert_eq!(find(&store, &r, "notes"), set(&[&a, &c]));
}

#[test]
fn a_corrupt_index_is_deleted_and_rebuilt() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/before-corruption.txt");
    let db = t.path("index.sqlite");
    {
        let store = Store::open(&db).unwrap();
        crawl(&store, &rules(&home)).unwrap();
    }
    // Keep the header page (it says this is our index) and wreck every page after it.
    let mut bytes = fs::read(&db).unwrap();
    assert!(bytes.len() > 4096, "index should be more than one page");
    for b in &mut bytes[4096..] {
        *b = 0xA5;
    }
    fs::write(&db, &bytes).unwrap();
    fs::write(t.path("index.sqlite-wal"), common::sqlite_side_contents("-wal")).unwrap();
    let store = Store::open(&db).unwrap();
    assert_eq!(store.entry_count().unwrap(), 0);
    let f = t.file("home/rebuilt-file.txt");
    crawl(&store, &rules(&home)).unwrap();
    assert_eq!(find(&store, &rules(&home), "rebuilt"), set(&[&f]));
}

#[test]
fn a_file_that_is_not_our_index_is_never_touched() {
    let t = TempDir::new();
    // A document, and another program's SQLite database.
    let doc = t.path("thesis.docx");
    fs::write(&doc, b"PK\x03\x04 my thesis, years of work").unwrap();
    fs::set_permissions(&doc, fs::Permissions::from_mode(0o644)).unwrap();
    let other = t.path("other.sqlite");
    {
        let c = rusqlite::Connection::open(&other).unwrap();
        c.execute_batch("CREATE TABLE t(x); INSERT INTO t VALUES (1);")
            .unwrap();
    }
    fs::set_permissions(&other, fs::Permissions::from_mode(0o640)).unwrap();
    for path in [&doc, &other] {
        let before = fs::read(path).unwrap();
        let mode = fs::metadata(path).unwrap().permissions().mode();
        let err = Store::open(path).err().expect("must refuse");
        assert!(matches!(err, vesper_search::store::Error::NotAnIndex), "{err}");
        assert_eq!(fs::read(path).unwrap(), before, "{} changed", path.display());
        assert_eq!(fs::metadata(path).unwrap().permissions().mode(), mode);
    }
    // An empty file could be anyone's (an empty document): refused and left as it is.
    let empty = t.path("empty.sqlite");
    fs::write(&empty, b"").unwrap();
    fs::set_permissions(&empty, fs::Permissions::from_mode(0o644)).unwrap();
    assert!(matches!(
        Store::open(&empty),
        Err(vesper_search::store::Error::NotAnIndex)
    ));
    assert_eq!(fs::metadata(&empty).unwrap().len(), 0);
    assert_eq!(fs::metadata(&empty).unwrap().permissions().mode() & 0o777, 0o644);
}

#[test]
fn an_index_from_another_schema_version_is_rebuilt() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/old-version-file.txt");
    let db = t.path("index.sqlite");
    {
        let store = Store::open(&db).unwrap();
        crawl(&store, &rules(&home)).unwrap();
        assert_eq!(store.entry_count().unwrap(), 1);
    }
    {
        let c = rusqlite::Connection::open(&db).unwrap();
        c.execute("UPDATE meta SET value = 99 WHERE key = 'schema'", [])
            .unwrap();
    }
    let store = Store::open(&db).unwrap();
    assert_eq!(store.entry_count().unwrap(), 0);
    assert!(store.roots().unwrap().is_empty());
}

#[test]
fn the_index_uses_wal_and_deleted_names_leave_no_trace() {
    let t = TempDir::new();
    let home = t.dir("home");
    let secret = t.file("home/žžžq-private-name.txt");
    for i in 0..50 {
        t.file(&format!("home/filler-{i}.txt"));
    }
    let db = t.path("index.sqlite");
    let store = Store::open(&db).unwrap();
    let r = rules(&home);
    crawl(&store, &r).unwrap();
    {
        let c = rusqlite::Connection::open(&db).unwrap();
        let mode: String = c.query_row("PRAGMA journal_mode", [], |r| r.get(0)).unwrap();
        assert_eq!(mode, "wal");
    }
    assert_eq!(find(&store, &r, "žžžq-private"), set(&[&secret]));
    let before = fs::read(&db).unwrap();
    let marker = "žžžq-private".as_bytes();
    assert!(before.windows(marker.len()).any(|w| w == marker));
    fs::remove_file(&secret).unwrap();
    assert_eq!(crawl(&store, &r).unwrap().swept, 1);
    let mut all = fs::read(&db).unwrap();
    match fs::read(t.path("index.sqlite-wal")) {
        Ok(wal) => all.extend(wal),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => panic!("reading the WAL: {e}"),
    }
    // The name itself, and one of its trigrams: FTS5 stores names as trigram terms, and
    // they stay in its segments until merged. "žžž" can't occur by chance in the file.
    for needle in ["žžžq-private".as_bytes(), "žžž".as_bytes()] {
        assert!(
            !all.windows(needle.len()).any(|w| w == needle),
            "deleted name still in the index files: {}",
            String::from_utf8_lossy(needle)
        );
    }
}

#[test]
fn the_crawler_does_not_store_hidden_or_excluded_entries() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/.hidden-dir/a.txt");
    t.file("home/.hidden-file");
    t.file("home/Excluded/b.txt");
    let kept = t.file("home/kept.txt");
    let store = Store::open_in_memory().unwrap();
    let r = Rules::new(vec![home.clone()], vec![t.path("home/Excluded")], false);
    crawl(&store, &r).unwrap();
    assert_eq!(find(&store, &r, "kept.txt"), set(&[&kept]));
    // Check the stored rows independently of query-time filtering.
    assert_eq!(store.entry_count().unwrap(), 1);
    assert!(search(&store, "excluded", 10, &|_| true).unwrap().is_empty());
    assert!(search(&store, "hidden", 10, &|_| true).unwrap().is_empty());
}

#[test]
fn a_folder_that_becomes_a_file_is_updated() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/shapeshifter/inside.txt");
    let store = Store::open_in_memory().unwrap();
    let r = rules(&home);
    crawl(&store, &r).unwrap();
    assert!(search(&store, "shapeshifter", 1, &|_| true).unwrap()[0].is_dir);
    fs::remove_dir_all(t.path("home/shapeshifter")).unwrap();
    t.file("home/shapeshifter");
    crawl(&store, &r).unwrap();
    let hits = search(&store, "shapeshifter", 10, &|_| true).unwrap();
    assert_eq!(hits.len(), 1);
    assert!(!hits[0].is_dir);
    assert!(search(&store, "inside", 10, &|_| true).unwrap().is_empty());
}

#[test]
fn recrawling_a_renamed_folder_replaces_its_old_paths() {
    let t = TempDir::new();
    let home = t.dir("home");
    let old = t.file("home/Original/nested/report.txt");
    let r = rules(&home);
    let store = Store::open_in_memory().unwrap();
    crawl(&store, &r).unwrap();
    assert_eq!(find(&store, &r, "report"), set(&[&old]));

    fs::rename(home.join("Original"), home.join("Renamed")).unwrap();
    crawl(&store, &r).unwrap();
    // Bypass the existence check: a stale path still in the database must fail.
    let hits = search(&store, "report", 10, &|_| true).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].path, home.join("Renamed/nested/report.txt"));
    assert!(store.prefix("original", 10, 0).unwrap().is_empty());
}

#[test]
fn overlapping_and_repeated_roots_give_one_result_each() {
    let t = TempDir::new();
    let home = t.dir("home");
    let f = t.file("home/sub/overlap-file.txt");
    let store = Store::open_in_memory().unwrap();
    let r = Rules::new(
        vec![home.clone(), t.path("home/sub"), home.clone()],
        vec![],
        false,
    );
    let stats = crawl(&store, &r).unwrap();
    assert_eq!(
        stats.entries, 1,
        "sub is a root of its own, so only the file is an entry"
    );
    assert_eq!(store.roots().unwrap().len(), 2);
    assert_eq!(search(&store, "overlap", 10, &|_| true).unwrap().len(), 1);
    assert_eq!(find(&store, &r, "overlap"), set(&[&f]));
}

#[test]
fn an_excluded_root_is_not_indexed() {
    let t = TempDir::new();
    let home = t.dir("home");
    let file = t.file("home/anything.txt");
    let store = Store::open_in_memory().unwrap();
    let rules = Rules::new(vec![home.clone()], vec![home], false);
    assert!(!rules.allows(&file));
    crawl(&store, &rules).unwrap();
    assert_eq!(store.entry_count().unwrap(), 0);
    assert!(store.roots().unwrap().is_empty());
}

#[test]
fn a_chosen_root_overrides_only_its_part_of_a_mount_or_user_exclusion() {
    let t = TempDir::new();
    let home = t.dir("home");
    let share = t.dir("home/share");
    let chosen = t.dir("home/share/chosen");
    let photo = t.file("home/share/chosen/photo");
    let other = t.file("home/share/other-photo");
    let roots = vec![home.clone(), chosen];
    let mounts = [(share.clone(), "nfs".into())];
    let inside_mount = Rules::new(roots.clone(), vec![], false).with_mounts(&mounts);
    let inside_exclusion = Rules::new(roots, vec![share.clone()], false);
    let entire_mount = Rules::new(vec![home, share], vec![], false).with_mounts(&mounts);
    for (rules, allow_other) in [
        (inside_mount, false),
        (inside_exclusion, false),
        (entire_mount, true),
    ] {
        assert!(rules.allows(&photo));
        assert_eq!(rules.allows(&other), allow_other);
        let store = Store::open_in_memory().unwrap();
        assert_eq!(crawl(&store, &rules).unwrap().errors, 0);
        // Read the indexed paths without applying the query-time rules again.
        let hits: BTreeSet<_> = search(&store, "photo", 10, &|_| true)
            .unwrap()
            .into_iter()
            .map(|h| h.path)
            .collect();
        let expected = if allow_other {
            set(&[&photo, &other])
        } else {
            set(&[&photo])
        };
        assert_eq!(hits, expected);
    }
}

#[test]
fn network_and_vault_mounts_inside_home_are_not_crawled() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/Share/remote-doc.txt");
    t.file("home/Vaults/Diary/entry-doc.txt");
    let local = t.file("home/Games/local-doc.txt");
    let esc = |p: &Path| p.to_str().unwrap().replace(' ', "\\040");
    let mountinfo = format!(
        "1 0 0:1 / {} rw - cifs //nas/share rw\n2 0 0:2 / {} rw - fuse.gocryptfs Diary rw\n3 0 0:3 / {} rw - btrfs /dev/sda3 rw",
        esc(&t.path("home/Share")),
        esc(&t.path("home/Vaults/Diary")),
        esc(&t.path("home/Games"))
    );
    let mounts = vesper_search::rules::parse_mountinfo(&mountinfo);
    let r = rules(&home).with_mounts(&mounts);
    let store = Store::open_in_memory().unwrap();
    crawl(&store, &r).unwrap();
    assert!(search(&store, "remote-doc", 10, &|_| true).unwrap().is_empty());
    assert!(search(&store, "entry-doc", 10, &|_| true).unwrap().is_empty());
    assert_eq!(find(&store, &r, "doc.txt"), set(&[&local]));
}

#[test]
fn a_crawl_killed_after_a_committed_batch_is_redone() {
    let t = TempDir::new();
    let home = t.dir("home");
    let a = t.file("home/apple-fruit.txt");
    let gone = t.file("home/banana-fruit.txt");
    let db = t.path("index.sqlite");
    {
        let store = Store::open(&db).unwrap();
        crawl(&store, &rules(&home)).unwrap();
    }
    fs::remove_file(&gone).unwrap();
    {
        // A crawl that committed one batch, then died before its sweep.
        let store = Store::open(&db).unwrap();
        let g = store.begin_crawl().unwrap();
        store.begin().unwrap();
        let root = store.upsert_root(&home, g).unwrap();
        store.upsert(root, b"apple-fruit.txt", false, 1, 123, g).unwrap();
        store.commit().unwrap();
    }
    let store = Store::open(&db).unwrap();
    assert_eq!(store.prefix("apple-fruit", 10, 0).unwrap()[0].mtime, 123);
    assert_eq!(store.prefix("banana-fruit", 10, 0).unwrap().len(), 1);
    let r = rules(&home);
    let stats = crawl(&store, &r).unwrap();
    assert_eq!(stats.swept, 1);
    assert_eq!(store.entry_count().unwrap(), 1);
    assert_eq!(find(&store, &r, "fruit"), set(&[&a]));
}

#[test]
fn long_and_non_utf8_names_on_disk() {
    let t = TempDir::new();
    let home = t.dir("home");
    let long = t.file(&format!("home/{}.txt", "l".repeat(251)));
    let store = Store::open_in_memory().unwrap();
    let r = rules(&home);
    // Some filesystems (APFS) refuse names that aren't UTF-8; Linux ones accept them.
    use std::os::unix::ffi::OsStrExt;
    let raw = home.join(std::ffi::OsStr::from_bytes(b"caf\xe9-latin1.txt"));
    let made_raw = match fs::write(&raw, b"x") {
        Ok(()) => true,
        #[cfg(target_os = "macos")]
        Err(e) if matches!(e.raw_os_error(), Some(1 | 22 | 92)) => {
            // Darwin can reject the name with EPERM, EINVAL or EILSEQ.
            // The valid long filename above established that this folder is writable.
            eprintln!("skipped the non-UTF-8 name: {e}");
            false
        }
        Err(e) => panic!("creating the non-UTF-8 fixture: {e}"),
    };
    crawl(&store, &r).unwrap();
    assert_eq!(find(&store, &r, &"l".repeat(200)), set(&[&long]));
    if made_raw {
        assert_eq!(find(&store, &r, "latin1"), set(&[&raw]));
    }
}

#[test]
fn delete_index_removes_the_database_and_its_side_files() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    {
        let store = Store::open(&db).unwrap();
        store.begin_crawl().unwrap();
    }
    for s in ["-wal", "-shm", "-journal"] {
        fs::write(
            t.path(&format!("index.sqlite{s}")),
            common::sqlite_side_contents(s),
        )
        .unwrap();
    }
    vesper_search::store::delete_index(&db, vesper_search::store::APPLICATION_ID).unwrap();
    for f in [
        "index.sqlite",
        "index.sqlite-wal",
        "index.sqlite-shm",
        "index.sqlite-journal",
    ] {
        assert!(!t.path(f).exists(), "{f} left behind");
    }
    // Deleting a missing index is fine.
    vesper_search::store::delete_index(&db, vesper_search::store::APPLICATION_ID).unwrap();
}

#[test]
fn interrupted_multi_batch_crawl_preserves_the_first_batch_and_recovers() {
    let t = TempDir::new();
    let home = t.dir("home");
    for d in 0..6 {
        let dir = t.dir(&format!("home/d{d}"));
        for f in 0..1000 {
            fs::write(dir.join(format!("f{d}-{f}.dat")), b"").unwrap();
        }
    }
    let db = t.path("index.sqlite");
    let store = Store::open(&db).unwrap();
    let r = rules(&home);
    let conn = rusqlite::Connection::open(&db).unwrap();
    // Interrupt the second batch of a fresh index. The row id counts inserts
    // regardless of the order in which read_dir returns the fixture files.
    conn.execute_batch(
        "CREATE TRIGGER interrupt_crawl AFTER INSERT ON entries WHEN NEW.id = 5500
         BEGIN SELECT RAISE(ABORT, 'interrupted crawl'); END;",
    )
    .unwrap();
    let error = crawl(&store, &r).unwrap_err();
    assert!(error.to_string().contains("interrupted crawl"), "{error}");
    drop(store);
    conn.execute_batch("DROP TRIGGER interrupt_crawl").unwrap();

    let store = Store::open(&db).unwrap();
    assert_eq!(
        store.entry_count().unwrap(),
        5000,
        "only the completed batch survives"
    );
    let stats = crawl(&store, &r).unwrap();
    assert_eq!(stats.entries, 6006);
    assert_eq!(store.entry_count().unwrap(), 6006);
    assert_eq!(
        find(&store, &r, "f5-999.dat"),
        set(&[&t.path("home/d5/f5-999.dat")])
    );
}

#[test]
fn typo_fallback_runs_after_deleted_and_excluded_matches_are_filtered() {
    let t = TempDir::new();
    let home = t.dir("home");
    let deleted = t.file("home/invoice-old.pdf");
    let excluded = t.file("home/Private/old-invoice.txt");
    let typo = t.file("home/invoixe.pdf");
    let store = Store::open_in_memory().unwrap();
    let r = rules(&home);
    crawl(&store, &r).unwrap();
    assert_eq!(find(&store, &r, "invoice"), set(&[&deleted, &excluded]));

    let filtered = Rules::new(vec![home], vec![t.path("home/Private")], false);
    assert_eq!(find(&store, &filtered, "invoice"), set(&[&deleted]));
    fs::remove_file(deleted).unwrap();
    let hits = search(&store, "invoice", 10, &|p| showable(&filtered, p)).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].path, typo);
    assert_eq!(hits[0].tier, 4);
}

#[test]
fn substring_ranking_uses_one_full_page_when_it_fills_the_limit() {
    let store = Store::open_in_memory().unwrap();
    store.begin().unwrap();
    let g = store.begin_crawl().unwrap();
    let root = store.upsert_root(Path::new("/r"), g).unwrap();
    // Two word starts straddle the end of the first page. The other 1,999
    // candidates rank below either word start, but are newer than both.
    let outside = store.upsert(root, b"outside-memo", false, 1, 0, g).unwrap();
    let last = store.upsert(root, b"last-memo", false, 1, 1, g).unwrap();
    let mut newest = 0;
    for mtime in 2..=2_000 {
        newest = store
            .upsert(root, format!("amemo-{mtime}").as_bytes(), false, 1, mtime, g)
            .unwrap();
    }
    store.commit().unwrap();
    let hits = search(&store, "memo", 2, &|_| true).unwrap();
    assert_eq!(hits.iter().map(|h| h.id).collect::<Vec<_>>(), [last, newest]);
    // Once the other candidates are filtered, the second page must be read.
    let hits = search(&store, "memo", 2, &|p| {
        p.ends_with("last-memo") || p.ends_with("outside-memo")
    })
    .unwrap();
    assert_eq!(hits.iter().map(|h| h.id).collect::<Vec<_>>(), [last, outside]);
}

#[test]
fn paging_finds_an_older_match_until_the_candidate_limit() {
    let t = TempDir::new();
    let home = t.dir("home");
    let last = t.file("home/me-last-memo");
    let outside = t.file("home/me-outside-memo");
    let r = rules(&home);
    let store = Store::open_in_memory().unwrap();
    store.begin().unwrap();
    let g = store.begin_crawl().unwrap();
    let root = store.upsert_root(&home, g).unwrap();
    // Both live rows have known positions. All newer rows represent missing files.
    // "me" exercises only prefix paging, "memo" only substring paging. Neither
    // query is long enough for the typo fallback.
    const PAGE_SIZE: i64 = 2_000;
    const PAGES: i64 = 10;
    store.upsert(root, b"me-outside-memo", false, 1, 0, g).unwrap();
    store.upsert(root, b"me-last-memo", false, 1, 1, g).unwrap();
    for mtime in 2..=PAGE_SIZE * PAGES {
        let name = format!("me-{mtime}-memo");
        store.upsert(root, name.as_bytes(), false, 1, mtime, g).unwrap();
    }
    store.commit().unwrap();

    for (q, tier) in [("me", 0), ("memo", 1)] {
        assert!(showable(&r, &outside));
        let hits = search(&store, q, 2, &|p| showable(&r, p)).unwrap();
        assert_eq!(
            hits.len(),
            1,
            "{q}: positions 20,000 and 20,001 straddle the limit"
        );
        assert_eq!(hits[0].path, last, "{q}");
        assert_eq!(hits[0].tier, tier, "{q}");
    }
}

#[cfg(target_os = "macos")]
#[test]
fn system_mounts_on_macos_leave_the_configured_rules_in_effect() {
    let t = TempDir::new();
    let home = t.dir("home");
    let ordinary = t.file("home/Share/report");
    let private = t.file("home/Private/report");
    let r = Rules::new(vec![home], vec![t.path("home/Private")], false)
        .with_system_mounts()
        .unwrap();
    assert!(r.allows(&ordinary));
    assert!(!r.allows(&private));
    assert!(!r.allows(&t.path("home/.hidden")));
}

// A process-local file descriptor limit gives even root a deterministic open
// failure. A child process keeps that limit away from parallel tests.
#[cfg(any(target_os = "linux", target_os = "macos"))]
#[test]
fn system_mounts_when_the_process_cannot_open_another_file() {
    const CHILD: &str = "VESPER_TEST_MOUNTINFO_FD_LIMIT";
    if std::env::var_os(CHILD).is_some() {
        let home = std::env::current_dir().unwrap();
        let r = rules(&home);
        let normal = home.join("ordinary");
        assert!(r.clone().with_system_mounts().unwrap().allows(&normal));
        let mut files = Vec::new();
        let exhausted = loop {
            match fs::File::open(&normal) {
                Ok(f) => files.push(f),
                Err(e) => break e,
            }
        };
        assert_eq!(exhausted.raw_os_error(), Some(24), "expected EMFILE");
        let result = r.with_system_mounts();
        drop(files);
        #[cfg(target_os = "linux")]
        assert_eq!(result.unwrap_err().raw_os_error(), exhausted.raw_os_error());
        #[cfg(target_os = "macos")]
        assert!(result.unwrap().allows(&normal));
        return;
    }

    let t = TempDir::new();
    t.file("ordinary");
    let out = std::process::Command::new("/bin/sh")
        .args(["-c", r#"ulimit -n 64 && exec "$@""#, "mount-test"])
        .arg(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "system_mounts_when_the_process_cannot_open_another_file",
        ])
        .current_dir(t.path(""))
        .env(CHILD, "1")
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(
        out.status.success(),
        "{stdout}{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(
        stdout.contains("1 passed"),
        "the child test did not run: {stdout}"
    );
}
