//! live.rs
//!
//! The live index with a stand-in for inotify: first and later starts, events, renames, and when
//! it walks folders again.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

mod common;

use common::{Allow, FakeNotify, TempDir, changed, drain, is_root};
use std::collections::BTreeSet;
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::Path;
use vesper_search::live::{Engine, Event, Never};
use vesper_search::policy::Policy;
use vesper_search::store::Store;
use vesper_search::walk::Watched;

type Live = Engine<FakeNotify>;

fn start(store: Store, policy: &Policy) -> Live {
    Engine::start(store, policy, FakeNotify::default(), b"", &[]).unwrap()
}

fn indexed(t: &TempDir) -> Live {
    let mut e = start(
        Store::open_in_memory().unwrap(),
        &Policy::default_for(&t.dir("home"), b""),
    );
    drain(&mut e, &Never);
    e
}

fn id(e: &Live, path: &Path) -> i64 {
    e.store
        .find(path)
        .unwrap()
        .unwrap_or_else(|| panic!("missing {}", path.display()))
}

fn apply(e: &mut Live, events: Vec<Event>) {
    e.queue(events);
    e.apply().unwrap();
    assert_eq!(e.pending(), 0);
}

fn pair(from: i64, name: &[u8], to: i64, new_name: &[u8]) -> Vec<Event> {
    pair_with_cookie(from, name, to, new_name, 42)
}

fn pair_with_cookie(from: i64, name: &[u8], to: i64, new_name: &[u8], cookie: u32) -> Vec<Event> {
    vec![
        Event::MovedFrom {
            dir: from,
            name: name.into(),
            cookie,
        },
        Event::MovedTo {
            dir: to,
            name: new_name.into(),
            cookie,
        },
    ]
}

#[test]
fn first_start_walks_on_battery_later_starts_restore_watches_and_gate_dirty_scopes() {
    let t = TempDir::new();
    t.file("home/parent/sub/leaf");
    let p = Policy::default_for(&t.path("home"), b"");
    let db = t.path("index.sqlite");
    let mut e = start(Store::open(&db).unwrap(), &p);
    let root = id(&e, &t.path("home"));
    assert_eq!(e.store.dirty().unwrap(), [root]);
    assert!(e.has_work(&Never) && !e.store.indexed().unwrap());
    e.step(&Never, 1).unwrap();
    assert!(!e.store.indexed().unwrap());
    drain(&mut e, &Never);
    let parent = id(&e, &t.path("home/parent"));
    let sub = id(&e, &t.path("home/parent/sub"));
    assert!(e.store.indexed().unwrap() && e.store.dirty().unwrap().is_empty());
    drop(e);
    let offline = t.file("home/parent/offline");
    let e = start(Store::open(&db).unwrap(), &p);
    assert_eq!(e.notify.watched, BTreeSet::from([root, parent, sub]));
    assert_eq!(e.walks_queued(), 0);
    assert_eq!(e.store.find(&offline).unwrap(), None);
    e.store.mark_dirty(parent).unwrap();
    drop(e);
    let mut e = start(Store::open(&db).unwrap(), &p);
    e.step(&Never, 100).unwrap();
    assert_eq!(e.store.find(&offline).unwrap(), None);
    assert!(!e.has_work(&Never) && e.has_work(&Allow));
    drain(&mut e, &Allow);
    id(&e, &offline);
    assert!(e.store.dirty().unwrap().is_empty());

    fs::rename(t.path("home/parent/sub"), t.path("held")).unwrap();
    let replacement = t.file("home/parent/sub/new");
    let mut e = start(e.store, &p);
    assert_eq!(e.store.dirty().unwrap(), [parent]);
    assert!(!e.notify.watched.contains(&sub));
    assert!(!e.has_work(&Never));
    drain(&mut e, &Allow);
    id(&e, &replacement);
    assert!(e.store.row(sub).unwrap().is_none());
}

#[test]
fn new_policy_purges_immediately_and_only_the_added_root_walks_on_battery() {
    let t = TempDir::new();
    for path in [
        "home/.hidden/note",
        "home/private/note",
        "home/stay/note",
        "old/note",
        "added/note",
    ] {
        t.file(path);
    }
    let mut p = Policy::default_for(&t.path("home"), b"");
    p.hidden = true;
    p.roots.push(t.path("old"));
    let mut e = start(Store::open_in_memory().unwrap(), &p);
    drain(&mut e, &Never);
    let removed: Vec<_> = [
        "home/.hidden",
        "home/.hidden/note",
        "home/private",
        "home/private/note",
        "old",
        "old/note",
    ]
    .iter()
    .map(|path| id(&e, &t.path(path)))
    .collect();
    let stay = id(&e, &t.path("home/stay/note"));
    let home = id(&e, &t.path("home"));
    e.store.mark_dirty(home).unwrap();
    p.roots[1] = t.path("added");
    p.excludes.push(t.path("home/private"));
    p.hidden = false;
    let mut e = start(e.store, &p);
    for gone in removed {
        assert!(e.store.row(gone).unwrap().is_none());
    }
    assert_eq!(id(&e, &t.path("home/stay/note")), stay);
    assert_eq!(
        BTreeSet::from_iter(e.store.roots().unwrap()),
        BTreeSet::from_iter(p.roots.clone())
    );
    assert_eq!(e.store.excludes().unwrap(), p.excludes);
    assert!(!e.store.include_hidden().unwrap());
    assert_eq!(e.store.find(&t.path("added/note")).unwrap(), None);
    drain(&mut e, &Never);
    id(&e, &t.path("added/note"));
    assert_eq!(e.store.dirty().unwrap(), [home]);
    assert!(e.has_work(&Allow));
}

#[test]
fn queued_hints_restat_coalesce_and_walk_new_folders_ahead_of_recovery() {
    let t = TempDir::new();
    let old = t.file("home/note");
    let mut e = indexed(&t);
    let original = id(&e, &old);
    let root = id(&e, &t.path("home"));
    // Keep a hard link so unlink/recreate cannot recycle the original inode.
    fs::hard_link(&old, t.path("held")).unwrap();
    fs::remove_file(&old).unwrap();
    e.queue(vec![changed(root, b"note")]);
    assert_eq!(e.pending(), 1);
    t.file("home/note");
    e.queue(vec![changed(root, b"note")]);
    assert!(e.pending() > 0);
    assert!(!e.awaits_pair());
    let before = e.status.entries_written;
    e.apply().unwrap();
    assert_eq!(e.status.entries_written, before + 1);
    // Deleted and made again at the same name: the same row, now the new file.
    assert_eq!(id(&e, &old), original);
    let row = e.store.row(original).unwrap().unwrap();
    assert_eq!(row.ino, fs::symlink_metadata(&old).unwrap().ino());
    assert_ne!(row.ino, fs::symlink_metadata(t.path("held")).unwrap().ino());

    e.reconcile().unwrap();
    t.dir("home/new");
    apply(&mut e, vec![changed(root, b"new")]);
    let leaf = t.file("home/new/deep/leaf");
    let new = id(&e, &t.path("home/new"));
    assert!(!e.notify.watched.contains(&new));
    e.step(&Allow, 16).unwrap();
    id(&e, &leaf);
    assert_eq!(e.store.dirty().unwrap(), [root]);
    let deep = id(&e, &t.path("home/new/deep"));
    assert!(e.notify.watched.contains(&deep));
    fs::remove_dir_all(t.path("home/new")).unwrap();
    apply(&mut e, vec![changed(root, b"new")]);
    for gone in [new, deep] {
        assert!(e.store.row(gone).unwrap().is_none());
        assert!(!e.notify.watched.contains(&gone));
    }
    assert!(e.status.deleted > 0);
}

#[test]
fn hints_for_hidden_excluded_or_nested_roots_remove_stale_child_rows() {
    let t = TempDir::new();
    for dir in [".hidden", "excluded", "nested"] {
        t.dir(&format!("home/{dir}"));
    }
    let mut p = Policy::default_for(&t.path("home"), b"");
    p.roots.push(t.path("home/nested"));
    p.excludes.push(t.path("home/excluded"));
    let mut e = start(Store::open_in_memory().unwrap(), &p);
    drain(&mut e, &Never);
    let root = id(&e, &t.path("home"));
    let nested_root = id(&e, &t.path("home/nested"));
    let generation = e.store.generation().unwrap();
    for name in [&b".hidden"[..], b"excluded", b"nested"] {
        let stale = e.store.upsert(root, name, true, 0, 0, generation).unwrap();
        let child = e.store.upsert(stale, b"old", true, 0, 0, generation).unwrap();
        e.notify.watched.extend([stale, child]);
        apply(&mut e, vec![changed(root, name)]);
        for gone in [stale, child] {
            assert!(e.store.row(gone).unwrap().is_none());
            assert!(!e.notify.watched.contains(&gone));
        }
    }
    assert_eq!(id(&e, &t.path("home/nested")), nested_root);
}

#[test]
fn rename_keeps_source_ids_and_watches_and_removes_destination_subtree() {
    let t = TempDir::new();
    t.file("home/src/deep/kept");
    t.file("home/parent/dst/stale/obsolete");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    let parent = id(&e, &t.path("home/parent"));
    let src = id(&e, &t.path("home/src"));
    let deep = id(&e, &t.path("home/src/deep"));
    let kept = id(&e, &t.path("home/src/deep/kept"));
    let dst = id(&e, &t.path("home/parent/dst"));
    let stale = id(&e, &t.path("home/parent/dst/stale"));
    fs::remove_dir_all(t.path("home/parent/dst")).unwrap();
    fs::rename(t.path("home/src"), t.path("home/parent/dst")).unwrap();
    let mut events = pair(root, b"src", parent, b"dst");
    let to = events.pop().unwrap();
    e.queue(events);
    assert!(e.awaits_pair());
    e.queue(vec![to]);
    assert!(!e.awaits_pair());
    e.apply().unwrap();
    for (rel, expected) in [("", src), ("deep", deep), ("deep/kept", kept)] {
        assert_eq!(id(&e, &t.path("home/parent/dst").join(rel)), expected);
    }
    assert_eq!(e.notify.watched, BTreeSet::from([root, parent, src, deep]));
    assert!(e.store.row(dst).unwrap().is_none() && e.store.row(stale).unwrap().is_none());
    assert!(e.store.lookup(root, b"src").unwrap().is_none());
    assert_eq!(e.walks_queued(), 0);
}

#[test]
fn rename_to_hidden_excluded_or_unknown_parent_purges_the_tree() {
    for target in [".hidden", "excluded", "unknown"] {
        let t = TempDir::new();
        t.file("home/from/sub/file");
        let mut p = Policy::default_for(&t.path("home"), b"");
        p.excludes.push(t.path("home/excluded"));
        let mut e = start(Store::open_in_memory().unwrap(), &p);
        drain(&mut e, &Never);
        let root = id(&e, &t.path("home"));
        let from = id(&e, &t.path("home/from"));
        let sub = id(&e, &t.path("home/from/sub"));
        let (parent, path) = if target == "unknown" {
            (i64::MAX, t.path("outside"))
        } else {
            (root, t.path("home").join(target))
        };
        fs::rename(t.path("home/from"), path).unwrap();
        apply(&mut e, pair(root, b"from", parent, target.as_bytes()));
        assert!(e.store.row(from).unwrap().is_none() && e.store.row(sub).unwrap().is_none());
        assert_eq!(e.notify.watched, BTreeSet::from([root]));
    }
}

#[test]
fn rename_with_exclusion_inside_purges_it_at_once_and_drops_its_watches() {
    let t = TempDir::new();
    t.file("home/before/private/secret");
    t.file("home/before/keep");
    let mut p = Policy::default_for(&t.path("home"), b"");
    p.excludes.push(t.path("home/after/private"));
    let mut e = start(Store::open_in_memory().unwrap(), &p);
    drain(&mut e, &Never);
    let root = id(&e, &t.path("home"));
    let private = id(&e, &t.path("home/before/private"));
    let secret = id(&e, &t.path("home/before/private/secret"));
    let keep = id(&e, &t.path("home/before/keep"));
    fs::rename(t.path("home/before"), t.path("home/after")).unwrap();
    apply(&mut e, pair(root, b"before", root, b"after"));
    // Purged in the rename itself, before any walk.
    assert!(e.store.row(secret).unwrap().is_none());
    assert!(e.store.row(private).unwrap().is_none() && !e.notify.watched.contains(&private));
    drain(&mut e, &Never);
    assert!(e.store.row(private).unwrap().is_none() && !e.notify.watched.contains(&private));
    assert_eq!(id(&e, &t.path("home/after/keep")), keep);
}

#[test]
fn mismatched_move_cookies_are_independent_disk_hints() {
    let t = TempDir::new();
    t.file("home/old/keep");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    let old = id(&e, &t.path("home/old"));
    fs::rename(t.path("home/old"), t.path("home/new")).unwrap();
    apply(
        &mut e,
        vec![
            Event::MovedFrom {
                dir: root,
                name: b"old".into(),
                cookie: 10,
            },
            Event::MovedTo {
                dir: root,
                name: b"new".into(),
                cookie: 11,
            },
        ],
    );
    assert!(e.store.row(old).unwrap().is_none());
    assert_ne!(id(&e, &t.path("home/new")), old);
    drain(&mut e, &Never);
    id(&e, &t.path("home/new/keep"));
}

#[test]
fn gone_child_is_restatted_but_gone_root_waits_for_recovery() {
    let t = TempDir::new();
    t.file("home/dir/leaf");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    let dir = id(&e, &t.path("home/dir"));
    fs::remove_dir_all(t.path("home/dir")).unwrap();
    apply(&mut e, vec![Event::Gone(dir)]);
    assert!(e.store.row(dir).unwrap().is_none());
    assert_eq!(e.walks_queued(), 0);
    let offline = t.file("home/new");
    apply(&mut e, vec![Event::Gone(root)]);
    assert!(!e.has_work(&Never) && e.has_work(&Allow));
    assert_eq!(e.store.dirty().unwrap(), [root]);
    drain(&mut e, &Allow);
    id(&e, &offline);
}

#[test]
fn second_overflow_during_recovery_preserves_dirty_mark_until_next_walk() {
    let t = TempDir::new();
    t.file("home/one");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    let first_count = e.status.walks_done;
    apply(&mut e, vec![Event::Overflow]);
    assert_eq!(e.store.dirty().unwrap(), [root]);
    assert!(!e.has_work(&Never));
    e.step(&Allow, 1).unwrap();
    assert_eq!(e.status.walks_done, first_count);
    apply(&mut e, vec![Event::Overflow]);
    assert_eq!(e.status.overflows, 2);
    e.step(&Allow, 100).unwrap();
    assert_eq!(e.status.walks_done, first_count + 1);
    assert_eq!(e.store.dirty().unwrap(), [root]);
    assert!(e.has_work(&Allow) && !e.has_work(&Never));
    let late = t.file("home/late");
    drain(&mut e, &Allow);
    assert_eq!(e.status.walks_done, first_count + 2);
    assert!(e.store.dirty().unwrap().is_empty());
    id(&e, &late);
}

#[test]
fn overflow_and_reconcile_cover_every_root_and_watch_failures_remain_searchable() {
    let t = TempDir::new();
    let first = t.file("home/first");
    t.file("other/second");
    let mut p = Policy::default_for(&t.path("home"), b"");
    p.roots.push(t.path("other"));
    let mut e = start(Store::open_in_memory().unwrap(), &p);
    let home = id(&e, &t.path("home"));
    let other = id(&e, &t.path("other"));
    e.notify.outcomes.insert(home, Watched::No);
    drain(&mut e, &Never);
    assert_eq!(e.unwatched, BTreeSet::from([home]));
    id(&e, &first);
    let roots = BTreeSet::from([home, other]);
    for overflow in [true, false] {
        if overflow {
            apply(&mut e, vec![Event::Overflow]);
        } else {
            e.reconcile().unwrap();
        }
        assert_eq!(BTreeSet::from_iter(e.store.dirty().unwrap()), roots);
        let late = t.file(if overflow { "home/lost" } else { "home/offline" });
        assert!(!e.has_work(&Never));
        drain(&mut e, &Allow);
        id(&e, &late);
    }
}

#[test]
fn index_and_sqlite_side_files_stay_private_during_walk_and_hints() {
    let t = TempDir::new();
    let mut p = Policy::default_for(&t.dir("home"), b"");
    p.hidden = true;
    let db = t.path("home/.index");
    let s = Store::open(&db).unwrap();
    fs::File::create(t.path("home/.index-journal")).unwrap();
    let public = t.file("home/.index-backup");
    let mut e = Engine::start(s, &p, FakeNotify::default(), b"", &[db]).unwrap();
    drain(&mut e, &Never);
    let root = id(&e, &t.path("home"));
    for name in [".index", ".index-wal", ".index-shm", ".index-journal"] {
        let path = t.path("home").join(name);
        assert!(path.is_file());
        assert_eq!(e.store.find(&path).unwrap(), None);
        apply(&mut e, vec![changed(root, name.as_bytes())]);
        assert_eq!(e.store.find(&path).unwrap(), None);
    }
    id(&e, &public);
}

#[test]
fn rename_while_reading_a_subtree_keeps_ids_and_discovers_the_remaining_entries() {
    let t = TempDir::new();
    t.file("home/folder/sub/one");
    t.file("home/folder/sub/two");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    let folder = id(&e, &t.path("home/folder"));
    let sub = id(&e, &t.path("home/folder/sub"));
    let one = id(&e, &t.path("home/folder/sub/one"));
    t.file("home/folder/sub/offline");
    e.reconcile().unwrap();
    for _ in 0..3 {
        e.step(&Allow, 1).unwrap();
    } // root, folder, first entry of sub
    assert!(e.has_work(&Allow));
    fs::rename(t.path("home/folder"), t.path("home/renamed")).unwrap();
    apply(&mut e, pair(root, b"folder", root, b"renamed"));
    drain(&mut e, &Allow);
    for (name, expected) in [
        ("home/renamed", folder),
        ("home/renamed/sub", sub),
        ("home/renamed/sub/one", one),
    ] {
        assert_eq!(id(&e, &t.path(name)), expected);
    }
    id(&e, &t.path("home/renamed/sub/offline"));
    assert!(e.notify.watched.contains(&sub));
}

#[test]
fn moved_subtree_joins_the_destination_walk_even_on_its_final_event_read() {
    // The destination listing is over once the walk has reached anchor/one.
    // The only way to visit the incoming folder is through the move notification.
    for final_read in [false, true] {
        let t = TempDir::new();
        t.file("src/tree/keep");
        t.file("dst/anchor/one");
        let mut p = Policy::default_for(&t.path("src"), b"");
        p.roots.push(t.path("dst"));
        let mut e = start(Store::open_in_memory().unwrap(), &p);
        drain(&mut e, &Never);
        let src = id(&e, &t.path("src"));
        let dst = id(&e, &t.path("dst"));
        let keep = id(&e, &t.path("src/tree/keep"));
        let tree = id(&e, &t.path("src/tree"));
        apply(&mut e, vec![Event::Gone(dst)]);
        e.step(&Allow, 1).unwrap();
        e.step(&Allow, 1).unwrap();
        assert!(e.has_work(&Allow));
        fs::rename(t.path("src/tree"), t.path("dst/incoming")).unwrap();
        let events = pair(src, b"tree", dst, b"incoming");
        if final_read {
            e.notify.incoming = events;
        } else {
            apply(&mut e, events);
        }
        drain(&mut e, &Allow);
        assert_eq!(id(&e, &t.path("dst/incoming")), tree);
        assert_eq!(
            e.store.find(&t.path("dst/incoming/keep")).unwrap(),
            Some(keep),
            "incoming child's id after final_read={final_read}"
        );
    }
}

#[test]
fn final_read_precedes_sweep_so_a_move_out_retains_its_stale_source_id() {
    let t = TempDir::new();
    t.file("src/original");
    t.dir("dst");
    let mut p = Policy::default_for(&t.path("src"), b"");
    p.roots.push(t.path("dst"));
    let mut e = start(Store::open_in_memory().unwrap(), &p);
    drain(&mut e, &Never);
    let src = id(&e, &t.path("src"));
    let dst = id(&e, &t.path("dst"));
    let original = id(&e, &t.path("src/original"));
    apply(&mut e, vec![Event::Gone(src)]);
    fs::rename(t.path("src/original"), t.path("dst/arrived")).unwrap();
    e.notify.incoming = pair(src, b"original", dst, b"arrived");
    drain(&mut e, &Allow);
    assert_eq!(id(&e, &t.path("dst/arrived")), original);
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn lost_folder_is_restatted_and_its_replacement_gets_an_urgent_walk() {
    let t = TempDir::new();
    t.file("home/sub/old");
    let mut e = indexed(&t);
    let sub = id(&e, &t.path("home/sub"));
    e.reconcile().unwrap();
    e.step(&Allow, 1).unwrap();
    fs::rename(t.path("home/sub"), t.path("held")).unwrap();
    let replacement = t.file("home/sub/new");
    e.step(&Allow, 16).unwrap();
    assert!(e.store.row(sub).unwrap().is_none());
    assert!(!e.notify.watched.contains(&sub));
    assert!(e.has_work(&Never));
    drain(&mut e, &Never);
    id(&e, &replacement);
    assert!(e.store.find(&t.path("home/sub/old")).unwrap().is_none());
}

#[test]
fn deleting_the_folder_currently_open_cannot_write_orphan_rows() {
    let t = TempDir::new();
    t.file("home/sub/one");
    t.file("home/sub/two");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    let sub = id(&e, &t.path("home/sub"));
    e.reconcile().unwrap();
    e.step(&Allow, 1).unwrap();
    e.step(&Allow, 1).unwrap(); // sub has an open reader and one unread entry
    fs::rename(t.path("home/sub"), t.path("outside")).unwrap();
    apply(&mut e, vec![changed(root, b"sub")]);
    drain(&mut e, &Allow);
    assert_eq!(e.store.entry_count().unwrap(), 0);
    assert!(!e.notify.watched.contains(&sub));
}

#[test]
fn failed_hint_rolls_back_earlier_rows_in_the_batch() {
    let t = TempDir::new();
    let p = Policy::default_for(&t.dir("home"), b"");
    let db = t.path("index.sqlite");
    let mut e = start(Store::open(&db).unwrap(), &p);
    drain(&mut e, &Never);
    let root = id(&e, &t.path("home"));
    t.file("home/first");
    t.file("home/fault");
    let sql = rusqlite::Connection::open(&db).unwrap();
    sql.execute_batch(
        "CREATE TRIGGER fail_hint BEFORE INSERT ON entries WHEN NEW.lname='fault'
        BEGIN SELECT RAISE(ABORT, 'injected error'); END;",
    )
    .unwrap();
    e.queue(vec![changed(root, b"first"), changed(root, b"fault")]);
    assert!(e.apply().unwrap_err().to_string().contains("injected error"));
    assert!(e.store.lookup(root, b"first").unwrap().is_none());
    sql.execute_batch("DROP TRIGGER fail_hint").unwrap();
    apply(&mut e, vec![changed(root, b"first"), changed(root, b"fault")]);
    id(&e, &t.path("home/first"));
    id(&e, &t.path("home/fault"));
}

#[cfg(target_os = "linux")]
#[test]
fn changed_mounts_purge_skipped_trees_or_gate_the_nearest_folder() {
    use std::os::unix::ffi::OsStrExt;
    fn mount(id: u32, path: &Path, kind: &str) -> Vec<u8> {
        let mut line = format!("{id} 1 0:2 / ").into_bytes();
        for &b in path.as_os_str().as_bytes() {
            match b {
                b' ' | b'\\' | b'\n' | b'\t' => line.extend(format!("\\{b:03o}").bytes()),
                _ => line.push(b),
            }
        }
        line.extend(format!(" rw - {kind} fixture rw\n").bytes());
        line
    }
    let t = TempDir::new();
    let point = t.dir("home/parent/mount point");
    let leaf = t.file("home/parent/mount point/file");
    let p = Policy::default_for(&t.path("home"), b"");
    let mut e = indexed(&t);
    let mounted = id(&e, &point);
    let parent = id(&e, &t.path("home/parent"));
    let skipped = mount(20, &point, "nfs4");
    e.mounts_changed(&skipped, &p).unwrap();
    assert!(e.store.row(mounted).unwrap().is_none() && !e.notify.watched.contains(&mounted));
    assert_eq!(e.walks_queued(), 0);
    e.mounts_changed(b"", &p).unwrap();
    assert_eq!(e.store.dirty().unwrap(), [parent]);
    assert!(!e.has_work(&Never));
    drain(&mut e, &Allow);
    id(&e, &leaf);
    let mounted = id(&e, &point);
    for mount_id in [30, 31] {
        // ordinary mount, then same point and type with a new id
        let text = mount(mount_id, &point, "ext4");
        e.mounts_changed(&text, &p).unwrap();
        assert_eq!(e.store.dirty().unwrap(), [mounted]);
        assert!(!e.has_work(&Never));
        drain(&mut e, &Allow);
        e.mounts_changed(&text, &p).unwrap();
        assert_eq!(e.walks_queued(), 0);
    }
    let e = Engine::start(e.store, &p, FakeNotify::default(), &skipped, &[]).unwrap();
    assert_eq!(e.store.find(&leaf).unwrap(), None);
    assert!(e.store.row(mounted).unwrap().is_none());
}
#[test]
fn first_index_waits_for_all_urgent_roots_and_for_overflow_recovery() {
    let t = TempDir::new();
    t.file("home/first");
    t.file("other/second");
    let mut policy = Policy::default_for(&t.path("home"), b"");
    policy.roots.push(t.path("other"));
    let mut e = start(Store::open_in_memory().unwrap(), &policy);
    e.step(&Never, 10).unwrap();
    assert_eq!(e.status.walks_done, 1);
    assert!(!e.store.indexed().unwrap());
    // Lose events while the remaining urgent walk is finishing.
    e.notify.incoming.push(Event::Overflow);
    drain(&mut e, &Never);
    assert_eq!(e.status.walks_done, 2);
    assert_eq!(e.store.dirty().unwrap().len(), 2);
    assert!(!e.store.indexed().unwrap());
    e.step(&Allow, 1).unwrap();
    e.step(&Never, 10).unwrap();
    assert_eq!(e.status.walks_done, 2);
    drain(&mut e, &Allow);
    assert_eq!(e.status.walks_done, 4);
    assert!(e.store.indexed().unwrap());
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn renaming_the_active_walk_scope_rechecks_exclusions_at_its_new_path() {
    let t = TempDir::new();
    let mut policy = Policy::default_for(&t.dir("home"), b"");
    policy.excludes.push(t.path("home/after/secret"));
    let mut e = start(Store::open_in_memory().unwrap(), &policy);
    drain(&mut e, &Never);
    let root = id(&e, &t.path("home"));
    t.file("home/before/secret");
    t.file("home/before/public");
    apply(&mut e, vec![changed(root, b"before")]);
    let scope = id(&e, &t.path("home/before"));
    e.step(&Never, 1).unwrap();
    assert!(e.has_work(&Never));
    fs::rename(t.path("home/before"), t.path("home/after")).unwrap();
    apply(&mut e, pair(root, b"before", root, b"after"));
    drain(&mut e, &Never);
    assert_eq!(id(&e, &t.path("home/after")), scope);
    id(&e, &t.path("home/after/public"));
    assert!(e.store.lookup(scope, b"secret").unwrap().is_none());
}

#[test]
fn a_watch_restored_on_reconcile_leaves_the_unwatched_set() {
    let t = TempDir::new();
    t.file("home/leaf");
    let p = Policy::default_for(&t.path("home"), b"");
    let mut e = start(Store::open_in_memory().unwrap(), &p);
    let root = id(&e, &t.path("home"));
    e.notify.outcomes.insert(root, Watched::No);
    drain(&mut e, &Never);
    assert!(e.unwatched.contains(&root));
    e.notify.outcomes.insert(root, Watched::Yes);
    e.reconcile().unwrap();
    drain(&mut e, &Allow);
    assert!(e.notify.watched.contains(&root));
    assert!(!e.unwatched.contains(&root));
}

#[test]
fn cli_crawl_restores_all_watches_without_a_startup_walk() {
    let t = TempDir::new();
    t.file("home/sub/deep/leaf");
    let db = t.path("index.sqlite");
    let home = t.path("home");
    let output = t.index(&db, &home);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let s = Store::open(&db).unwrap();
    assert!(s.indexed().unwrap());
    let generation = s.generation().unwrap();
    let offline = t.file("home/sub/offline");
    let e = start(s, &Policy::default_for(&home, b""));
    assert_eq!(e.walks_queued(), 0);
    assert_eq!(e.store.generation().unwrap(), generation);
    assert_eq!(e.store.find(&offline).unwrap(), None);
    assert_eq!(
        e.notify.watched,
        BTreeSet::from([
            id(&e, &home),
            id(&e, &home.join("sub")),
            id(&e, &home.join("sub/deep"))
        ])
    );
}

#[test]
fn interrupted_first_index_restores_watches_on_the_finished_root_before_walking() {
    let t = TempDir::new();
    let mut p = Policy::default_for(&t.path("a"), b"");
    p.roots.push(t.path("b"));
    for root in &p.roots {
        fs::create_dir_all(root.join("sub")).unwrap();
    }
    let db = t.path("index.sqlite");
    let mut e = start(Store::open(&db).unwrap(), &p);
    e.step(&Never, 16).unwrap();
    let dirty = e.store.dirty().unwrap();
    assert_eq!(dirty.len(), 1);
    assert!(!e.store.indexed().unwrap());
    let done = p.roots.iter().find(|r| id(&e, r) != dirty[0]).unwrap();
    let sub = id(&e, &done.join("sub"));
    let expected = BTreeSet::from([sub, id(&e, done), dirty[0]]);
    drop(e);
    let offline = done.join("sub/offline");
    fs::write(&offline, b"x").unwrap();
    let mut e = start(Store::open(&db).unwrap(), &p);
    assert_eq!(e.notify.watched, expected);
    assert_eq!(e.walks_queued(), 2);
    assert_eq!(e.store.find(&offline).unwrap(), None);
    drain(&mut e, &Never);
    id(&e, &offline);
    for root in &p.roots {
        id(&e, &root.join("sub"));
    }
    assert!(e.store.indexed().unwrap());
}

#[test]
fn rename_leaving_an_exclusion_promotes_the_folders_queued_recovery() {
    let t = TempDir::new();
    t.file("home/before/private/leaf");
    let mut p = Policy::default_for(&t.path("home"), b"");
    p.excludes.push(t.path("home/before/private"));
    let mut e = start(Store::open_in_memory().unwrap(), &p);
    drain(&mut e, &Never);
    let root = id(&e, &t.path("home"));
    let folder = id(&e, &t.path("home/before"));
    assert!(e.store.lookup(folder, b"private").unwrap().is_none());
    e.store.mark_dirty(folder).unwrap();
    let mut e = start(e.store, &p);
    assert_eq!(e.walks_queued(), 1);
    assert!(!e.has_work(&Never));
    fs::rename(t.path("home/before"), t.path("home/after")).unwrap();
    apply(&mut e, pair(root, b"before", root, b"after"));
    assert_eq!(e.walks_queued(), 1);
    assert!(e.has_work(&Never));
    drain(&mut e, &Never);
    assert_eq!(id(&e, &t.path("home/after")), folder);
    id(&e, &t.path("home/after/private/leaf"));
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn exchange_of_two_indexed_files_leaves_both_names_with_their_disk_identity() {
    let t = TempDir::new();
    let a = t.file("home/a");
    let b = t.file("home/b");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    let tmp = t.path("tmp");
    fs::rename(&a, &tmp).unwrap();
    fs::rename(&b, &a).unwrap();
    fs::rename(tmp, &b).unwrap();
    let ids = [id(&e, &a), id(&e, &b)];
    let mut events = pair_with_cookie(root, b"a", root, b"b", 1);
    events.extend(pair_with_cookie(root, b"b", root, b"a", 2));
    apply(&mut e, events);
    // Each name keeps its id (as for a save over it) and has the file now there.
    for (path, want) in [(&a, ids[0]), (&b, ids[1])] {
        assert_eq!(id(&e, path), want);
        let row = e.store.row(want).unwrap().unwrap();
        let disk = fs::metadata(path).unwrap();
        assert_eq!((row.dev, row.ino), (disk.dev(), disk.ino()));
    }
    assert_eq!(e.store.entry_count().unwrap(), 2);
}

#[test]
fn an_exchange_with_another_event_between_its_halves_keeps_both_ids() {
    let t = TempDir::new();
    let a = t.file("home/a");
    let b = t.file("home/b");
    t.file("home/c");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    let tmp = t.path("swap");
    fs::rename(&a, &tmp).unwrap();
    fs::rename(&b, &a).unwrap();
    fs::rename(tmp, &b).unwrap();
    let ids = [id(&e, &a), id(&e, &b)];
    let mut events = pair_with_cookie(root, b"a", root, b"b", 1);
    // Another process's change, queued between the exchange's two halves.
    events.push(changed(root, b"c"));
    events.extend(pair_with_cookie(root, b"b", root, b"a", 2));
    apply(&mut e, events);
    for (path, want) in [(&a, ids[0]), (&b, ids[1])] {
        assert_eq!(id(&e, path), want);
        let row = e.store.row(want).unwrap().unwrap();
        assert_eq!(row.ino, fs::metadata(path).unwrap().ino());
    }
    assert_eq!(e.store.entry_count().unwrap(), 3);
}

#[test]
fn a_file_renamed_there_and_back_keeps_its_id_and_the_name_it_left_goes() {
    let t = TempDir::new();
    let a = t.file("home/a");
    let b = t.file("home/b");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    let a_id = id(&e, &a);
    let b_id = id(&e, &b);
    // a over b, then b back to a: a is the original file, b is gone.
    fs::rename(&a, &b).unwrap();
    fs::rename(&b, &a).unwrap();
    let mut events = pair_with_cookie(root, b"a", root, b"b", 1);
    events.extend(pair_with_cookie(root, b"b", root, b"a", 2));
    apply(&mut e, events);
    assert_eq!(id(&e, &a), a_id);
    assert!(e.store.row(b_id).unwrap().is_none());
    assert_eq!(e.store.entry_count().unwrap(), 1);
}

#[test]
fn a_save_over_a_name_asks_for_a_checkpoint_for_the_name_that_went() {
    let t = TempDir::new();
    t.file("home/report.odt");
    let tmp = t.file("home/report.odt.new");
    let db = t.path("index.sqlite");
    let mut e = start(
        Store::open(&db).unwrap(),
        &Policy::default_for(&t.path("home"), b""),
    );
    drain(&mut e, &Never);
    let root = id(&e, &t.path("home"));
    let tmp_id = id(&e, &tmp);
    assert!(!e.needs_checkpoint);
    // A reader holding an older snapshot keeps the checkpoint from finishing.
    let mut reader = rusqlite::Connection::open(&db).unwrap();
    let snapshot = reader.transaction().unwrap();
    snapshot
        .query_row("SELECT count(*) FROM entries", [], |r| r.get::<_, i64>(0))
        .unwrap();
    fs::rename(&tmp, t.path("home/report.odt")).unwrap();
    apply(&mut e, pair(root, b"report.odt.new", root, b"report.odt"));
    assert!(e.store.row(tmp_id).unwrap().is_none());
    assert!(
        e.needs_checkpoint,
        "the temp name's row went: a checkpoint is owed"
    );
    snapshot.commit().unwrap();
    e.flush_deleted().unwrap();
    assert!(!e.needs_checkpoint);
    assert_eq!(fs::metadata(t.path("index.sqlite-wal")).unwrap().len(), 0);
}

#[test]
fn a_root_replaced_while_stopped_is_cleared_and_walked_at_start_whatever_the_gate() {
    let t = TempDir::new();
    let p = Policy::default_for(&t.path("work"), b"");
    let old = t.file("work/report.odt");
    t.file("work/old-plans/budget.ods");
    let mut e = start(Store::open_in_memory().unwrap(), &p);
    drain(&mut e, &Never);
    let old_id = id(&e, &old);
    let old_dir = id(&e, &t.path("work/old-plans"));
    let root = id(&e, &t.path("work"));
    // Another folder at the root's path, holding a file of the same name.
    fs::rename(t.path("work"), t.path("work.old")).unwrap();
    let new = t.file("work/report.odt");
    let new_dir = t.dir("work/new-plans");
    let store = e.store;
    // The daemon's gate: no routine walk runs.
    let mut e = start(store, &p);
    drain(&mut e, &Never);
    assert_eq!(id(&e, &t.path("work")), root);
    assert_ne!(id(&e, &new), old_id);
    assert!(e.store.row(old_id).unwrap().is_none());
    assert!(e.store.row(old_dir).unwrap().is_none());
    assert!(e.store.substring("budget", 10, 0).unwrap().is_empty());
    assert_eq!(e.notify.watched, BTreeSet::from([root, id(&e, &new_dir)]));
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn a_walk_that_clears_a_replaced_root_asks_for_a_checkpoint() {
    let t = TempDir::new();
    t.file("work/secret-plan.txt");
    let p = Policy::default_for(&t.path("work"), b"");
    let db = t.path("index.sqlite");
    let mut e = start(Store::open(&db).unwrap(), &p);
    drain(&mut e, &Never);
    // Replaced while running, with no event for it: only a walk finds out.
    fs::rename(t.path("work"), t.path("work.old")).unwrap();
    t.file("work/other.txt");
    assert!(!e.needs_checkpoint);
    // A reader holding an older snapshot keeps the checkpoint from finishing.
    let mut reader = rusqlite::Connection::open(&db).unwrap();
    let snapshot = reader.transaction().unwrap();
    snapshot
        .query_row("SELECT count(*) FROM entries", [], |r| r.get::<_, i64>(0))
        .unwrap();
    e.reconcile().unwrap();
    drain(&mut e, &Allow);
    assert!(e.store.substring("secret", 10, 0).unwrap().is_empty());
    assert!(
        e.needs_checkpoint,
        "the old root's rows went: a checkpoint is owed"
    );
    snapshot.commit().unwrap();
    e.flush_deleted().unwrap();
    assert!(!e.needs_checkpoint);
    assert_eq!(fs::metadata(t.path("index.sqlite-wal")).unwrap().len(), 0);
}

#[test]
fn a_root_watched_before_its_first_walk_and_replaced_while_stopped_gives_new_ids() {
    let t = TempDir::new();
    let p = Policy::default_for(&t.dir("work"), b"");
    let mut e = start(Store::open_in_memory().unwrap(), &p);
    let root = id(&e, &t.path("work"));
    assert!(e.notify.watched.contains(&root));
    // Made before the walk reached the root: its event adds the row.
    let old = t.file("work/report.odt");
    apply(&mut e, vec![changed(root, b"report.odt")]);
    let old_id = id(&e, &old);
    // Stopped before the walk ran; another folder put at the root's path.
    fs::rename(t.path("work"), t.path("work.old")).unwrap();
    let new = t.file("work/report.odt");
    let mut e = start(e.store, &p);
    drain(&mut e, &Never);
    assert_ne!(id(&e, &new), old_id);
    assert!(e.store.row(old_id).unwrap().is_none());
}

#[test]
fn a_root_watched_before_its_first_walk_keeps_the_ids_its_events_gave() {
    let t = TempDir::new();
    let p = Policy::default_for(&t.dir("work"), b"");
    let mut e = start(Store::open_in_memory().unwrap(), &p);
    let root = id(&e, &t.path("work"));
    let doc = t.file("work/report.odt");
    apply(&mut e, vec![changed(root, b"report.odt")]);
    let doc_id = id(&e, &doc);
    // Stopped before the walk ran; the same folder is there at the next start.
    let mut e = start(e.store, &p);
    drain(&mut e, &Never);
    assert_eq!(id(&e, &doc), doc_id);
}

#[test]
fn a_device_number_changed_at_boot_keeps_watches_and_ids() {
    let t = TempDir::new();
    let doc = t.file("home/docs/report.odt");
    let p = Policy::default_for(&t.path("home"), b"");
    let db = t.path("index.sqlite");
    let mut e = start(Store::open(&db).unwrap(), &p);
    drain(&mut e, &Never);
    let paths = [t.path("home"), t.path("home/docs"), doc.clone()];
    let ids = paths.clone().map(|p| id(&e, &p));
    drop(e);
    // The same filesystem under another device number (disks found in another order).
    rusqlite::Connection::open(&db)
        .unwrap()
        .execute("UPDATE entries SET dev = dev + 1", [])
        .unwrap();
    let mut e = start(Store::open(&db).unwrap(), &p);
    assert_eq!(e.notify.watched, BTreeSet::from([ids[0], ids[1]]));
    assert_eq!(e.walks_queued(), 0);
    // A rename seen whole keeps the id, before any walk has refreshed the row.
    let docs = ids[1];
    let renamed = t.path("home/docs/final.odt");
    fs::rename(&doc, &renamed).unwrap();
    apply(&mut e, pair(docs, b"report.odt", docs, b"final.odt"));
    assert_eq!(id(&e, &renamed), ids[2]);
    e.reconcile().unwrap();
    drain(&mut e, &Allow);
    assert_eq!([&paths[0], &paths[1], &renamed].map(|p| id(&e, p)), ids);
}

#[test]
fn recovery_sweeps_a_row_written_while_queued_then_deleted_without_an_event() {
    let t = TempDir::new();
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    e.reconcile().unwrap();
    let late = t.file("home/late");
    apply(&mut e, vec![changed(root, b"late")]);
    let stale = id(&e, &late);
    fs::remove_file(late).unwrap();
    assert!(!e.has_work(&Never));
    drain(&mut e, &Allow);
    assert!(e.store.row(stale).unwrap().is_none());
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn lstat_denied_mid_walk_preserves_unseen_rows_and_leaves_scope_dirty() {
    if is_root() {
        eprintln!("skipping permission injection as root");
        return;
    }
    let t = TempDir::new();
    let home = t.dir("home");
    let a = t.file("home/a");
    let b = t.file("home/b");
    let gone = t.file("home/gone");
    let mut e = indexed(&t);
    let root = id(&e, &home);
    let ids = [id(&e, &a), id(&e, &b), id(&e, &gone)];
    fs::remove_file(gone).unwrap();
    e.reconcile().unwrap();
    e.step(&Allow, 1).unwrap(); // one entry read, one still to stat through the open directory
    fs::set_permissions(&home, fs::Permissions::from_mode(0o400)).unwrap();
    drain(&mut e, &Allow);
    fs::set_permissions(&home, fs::Permissions::from_mode(0o700)).unwrap();
    assert!(e.status.errors > 0);
    assert_eq!(e.store.dirty().unwrap(), [root]);
    for row in ids {
        assert!(e.store.row(row).unwrap().is_some());
    }
    e.reconcile().unwrap();
    drain(&mut e, &Allow);
    assert!(e.store.row(ids[2]).unwrap().is_none());
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn purge_keeps_checkpoint_pending_until_the_read_transaction_ends() {
    let t = TempDir::new();
    let path = t.file("home/purged");
    let db = t.path("index.sqlite");
    let mut e = start(
        Store::open(&db).unwrap(),
        &Policy::default_for(&t.path("home"), b""),
    );
    drain(&mut e, &Never);
    let root = id(&e, &t.path("home"));
    let purged = id(&e, &path);
    assert!(!e.needs_checkpoint);
    let mut reader = rusqlite::Connection::open(&db).unwrap();
    let snapshot = reader.transaction().unwrap();
    let visible = || {
        snapshot
            .query_row("SELECT count(*) FROM entries WHERE id=?1", [purged], |row| {
                row.get::<_, i64>(0)
            })
            .unwrap()
    };
    assert_eq!(visible(), 1);
    fs::remove_file(path).unwrap();
    apply(&mut e, vec![changed(root, b"purged")]);
    assert!(e.store.row(purged).unwrap().is_none());
    assert!(e.needs_checkpoint);
    e.flush_deleted().unwrap();
    assert!(e.needs_checkpoint);
    assert_eq!(visible(), 1);
    snapshot.commit().unwrap();
    let wal = t.path("index.sqlite-wal");
    assert!(fs::metadata(&wal).unwrap().len() > 0);
    e.flush_deleted().unwrap();
    assert!(!e.needs_checkpoint);
    assert_eq!(fs::metadata(wal).unwrap().len(), 0);
}

#[test]
fn rename_on_the_final_recovery_read_indexes_the_newly_allowed_child() {
    let t = TempDir::new();
    t.file("home/before/keep");
    t.file("home/before/private/leaf");
    let mut p = Policy::default_for(&t.path("home"), b"");
    p.excludes.push(t.path("home/before/private"));
    let mut e = start(Store::open_in_memory().unwrap(), &p);
    drain(&mut e, &Never);
    let root = id(&e, &t.path("home"));
    let folder = id(&e, &t.path("home/before"));
    e.store.mark_dirty(folder).unwrap();
    let mut e = start(e.store, &p);
    e.step(&Allow, 2).unwrap(); // both names read under the old rules; EOF comes next
    fs::rename(t.path("home/before"), t.path("home/after")).unwrap();
    e.notify.incoming = pair(root, b"before", root, b"after");
    e.step(&Allow, 16).unwrap();
    drain(&mut e, &Never);
    id(&e, &t.path("home/after/private/leaf"));
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn a_save_that_renames_a_new_file_over_the_old_keeps_the_old_id() {
    let t = TempDir::new();
    let doc = t.file("home/report.odt");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    let original = id(&e, &doc);
    // How editors save: write a new file beside it, then rename it over the old one.
    fs::write(t.path("home/report.odt.new"), b"new contents, longer").unwrap();
    apply(&mut e, vec![changed(root, b"report.odt.new")]);
    let tmp = id(&e, &t.path("home/report.odt.new"));
    fs::rename(t.path("home/report.odt.new"), &doc).unwrap();
    apply(&mut e, pair(root, b"report.odt.new", root, b"report.odt"));
    assert_eq!(id(&e, &doc), original);
    let row = e.store.row(original).unwrap().unwrap();
    assert_eq!(row.ino, fs::symlink_metadata(&doc).unwrap().ino());
    assert!(e.store.row(tmp).unwrap().is_none());
    assert!(e.store.lookup(root, b"report.odt.new").unwrap().is_none());
    let hits = e.store.substring("report", 10, 0).unwrap();
    assert_eq!(hits.iter().map(|h| h.id).collect::<Vec<_>>(), [original]);
}

#[test]
fn a_folder_replaced_by_a_new_folder_still_gets_a_new_id() {
    let t = TempDir::new();
    t.file("home/album/one.jpg");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    let album = id(&e, &t.path("home/album"));
    let one = id(&e, &t.path("home/album/one.jpg"));
    fs::rename(t.path("home/album"), t.path("held")).unwrap();
    t.file("home/album/two.jpg");
    apply(&mut e, vec![changed(root, b"album")]);
    drain(&mut e, &Never);
    assert_ne!(id(&e, &t.path("home/album")), album);
    assert!(e.store.row(one).unwrap().is_none());
    id(&e, &t.path("home/album/two.jpg"));
}

#[test]
fn a_save_from_a_new_file_the_index_never_saw_keeps_the_old_id() {
    let t = TempDir::new();
    let doc = t.file("home/report.odt");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    let original = id(&e, &doc);
    // The new file is written and renamed over before any event for it is applied.
    fs::write(t.path("home/report.odt.new"), b"saved again, a bit longer").unwrap();
    fs::rename(t.path("home/report.odt.new"), &doc).unwrap();
    apply(&mut e, pair(root, b"report.odt.new", root, b"report.odt"));
    assert_eq!(id(&e, &doc), original);
    assert_eq!(
        e.store.row(original).unwrap().unwrap().ino,
        fs::symlink_metadata(&doc).unwrap().ino()
    );
    assert!(e.store.lookup(root, b"report.odt.new").unwrap().is_none());
}

#[test]
fn a_file_moved_over_a_file_in_another_folder_keeps_the_destination_id() {
    let t = TempDir::new();
    t.file("home/a/x.txt");
    let dest = t.file("home/b/x.txt");
    let mut e = indexed(&t);
    let a = id(&e, &t.path("home/a"));
    let b = id(&e, &t.path("home/b"));
    let moving = id(&e, &t.path("home/a/x.txt"));
    let kept = id(&e, &dest);
    fs::rename(t.path("home/a/x.txt"), &dest).unwrap();
    apply(&mut e, pair(a, b"x.txt", b, b"x.txt"));
    assert_eq!(id(&e, &dest), kept);
    assert!(e.store.row(moving).unwrap().is_none());
    assert!(e.store.lookup(a, b"x.txt").unwrap().is_none());
    assert_eq!(
        e.store.row(kept).unwrap().unwrap().ino,
        fs::symlink_metadata(&dest).unwrap().ino()
    );
}

#[test]
fn a_full_walk_after_a_save_keeps_the_id_and_the_row() {
    let t = TempDir::new();
    let doc = t.file("home/notes.txt");
    let mut e = indexed(&t);
    let original = id(&e, &doc);
    // Saved while no events were read (as after an overflow): only a walk sees it.
    fs::write(t.path("home/notes.txt.new"), b"v2").unwrap();
    fs::rename(t.path("home/notes.txt.new"), &doc).unwrap();
    e.reconcile().unwrap();
    drain(&mut e, &Allow);
    assert_eq!(id(&e, &doc), original);
    assert_eq!(
        e.store.row(original).unwrap().unwrap().ino,
        fs::symlink_metadata(&doc).unwrap().ino()
    );
}

#[test]
fn a_link_replaced_by_a_file_at_the_same_name_keeps_the_id() {
    let t = TempDir::new();
    let target = t.file("home/target.txt");
    std::os::unix::fs::symlink(&target, t.path("home/shortcut")).unwrap();
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    let original = id(&e, &t.path("home/shortcut"));
    fs::remove_file(t.path("home/shortcut")).unwrap();
    fs::write(t.path("home/shortcut"), b"now a plain file").unwrap();
    apply(&mut e, vec![changed(root, b"shortcut")]);
    assert_eq!(id(&e, &t.path("home/shortcut")), original);
    assert_eq!(
        e.store.row(original).unwrap().unwrap().ino,
        fs::symlink_metadata(t.path("home/shortcut")).unwrap().ino()
    );
}

#[test]
fn the_routine_rescan_waits_for_the_gate_without_counting_as_behind() {
    let t = TempDir::new();
    t.file("home/first.txt");
    let mut e = indexed(&t);
    // Made while no events were read.
    let missed = t.file("home/missed.txt");
    e.routine_reconcile().unwrap();
    assert_eq!(e.walks_queued(), 1);
    assert_eq!(e.walks_pending(), 0);
    assert!(!e.waits_for_gate());
    assert!(e.store.dirty().unwrap().is_empty());
    assert!(!e.has_work(&Never));
    // Queued once only.
    e.routine_reconcile().unwrap();
    assert_eq!(e.walks_queued(), 1);
    drain(&mut e, &Never);
    assert!(e.store.find(&missed).unwrap().is_none());
    drain(&mut e, &Allow);
    id(&e, &missed);
    assert_eq!(e.walks_queued(), 0);
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn a_recovery_of_a_root_with_a_routine_rescan_queued_counts_and_is_kept() {
    let t = TempDir::new();
    t.file("home/first.txt");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    e.routine_reconcile().unwrap();
    // A recovery of the same root (as after lost events): now owed, and marked dirty
    // so it survives a restart.
    e.reconcile().unwrap();
    assert_eq!(e.walks_queued(), 1);
    assert_eq!(e.walks_pending(), 1);
    assert!(e.waits_for_gate());
    assert_eq!(e.store.dirty().unwrap(), [root]);
    drain(&mut e, &Allow);
    assert!(e.store.dirty().unwrap().is_empty());
    assert!(!e.waits_for_gate());
}

#[test]
fn the_routine_rescan_skips_a_root_already_queued() {
    let t = TempDir::new();
    t.file("home/first.txt");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    e.reconcile().unwrap();
    e.routine_reconcile().unwrap();
    assert_eq!(e.walks_queued(), 1);
    assert!(e.waits_for_gate());
    assert_eq!(e.store.dirty().unwrap(), [root]);
}

#[test]
fn a_missing_root_is_retried_later_not_in_a_loop() {
    let t = TempDir::new();
    t.file("home/first.txt");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    // The drive is away: the routine rescan can't open the root.
    fs::rename(t.path("home"), t.path("away")).unwrap();
    e.routine_reconcile().unwrap();
    drain(&mut e, &Allow);
    // One retry, waiting about a minute; kept across restarts and counted as owed.
    assert_eq!(e.walks_queued(), 1);
    assert!(!e.has_work(&Allow));
    let wait = e.next_retry(&Allow).expect("a retry");
    assert!(wait > std::time::Duration::from_secs(50) && wait <= std::time::Duration::from_secs(60));
    assert_eq!(e.next_retry(&Never), None);
    assert_eq!(e.walks_pending(), 1);
    assert!(e.waits_for_gate());
    assert_eq!(e.store.dirty().unwrap(), [root]);
    // Asked for again (a mount appeared, say): due at once, and the drive is back.
    fs::rename(t.path("away"), t.path("home")).unwrap();
    let back = t.file("home/while-away.txt");
    e.reconcile().unwrap();
    assert!(e.has_work(&Allow) && !e.has_work(&Never));
    drain(&mut e, &Allow);
    id(&e, &back);
    assert_eq!(e.walks_queued(), 0);
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn an_incomplete_routine_rescan_is_kept_and_retried_later() {
    if is_root() {
        eprintln!("skipping permission injection as root");
        return;
    }
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/a");
    t.file("home/b");
    let gone = t.file("home/gone");
    let mut e = indexed(&t);
    let root = id(&e, &home);
    let gone_id = id(&e, &gone);
    fs::remove_file(&gone).unwrap();
    e.routine_reconcile().unwrap();
    assert!(e.store.dirty().unwrap().is_empty());
    e.step(&Allow, 1).unwrap();
    fs::set_permissions(&home, fs::Permissions::from_mode(0o400)).unwrap();
    drain(&mut e, &Allow);
    fs::set_permissions(&home, fs::Permissions::from_mode(0o700)).unwrap();
    // Nothing swept, the scope now dirty (so a restart finishes it) and a retry due later.
    assert!(e.store.row(gone_id).unwrap().is_some());
    assert_eq!(e.store.dirty().unwrap(), [root]);
    assert_eq!(e.walks_pending(), 1);
    assert!(!e.has_work(&Allow));
    assert!(e.next_retry(&Allow).is_some());
    e.reconcile().unwrap();
    drain(&mut e, &Allow);
    assert!(e.store.row(gone_id).unwrap().is_none());
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn an_overflow_promotes_the_queued_routine_rescan_instead_of_adding_a_walk() {
    let t = TempDir::new();
    t.file("home/first.txt");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    e.routine_reconcile().unwrap();
    apply(&mut e, vec![Event::Overflow]);
    assert_eq!(e.walks_queued(), 1);
    assert_eq!(e.walks_pending(), 1);
    assert_eq!(e.store.dirty().unwrap(), [root]);
    let done = e.status.walks_done;
    let late = t.file("home/late.txt");
    drain(&mut e, &Allow);
    assert_eq!(e.status.walks_done, done + 1);
    id(&e, &late);
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn a_root_that_cant_be_opened_for_lack_of_access_is_retried_later() {
    if is_root() {
        eprintln!("skipping permission injection as root");
        return;
    }
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/first.txt");
    let mut e = indexed(&t);
    let root = id(&e, &home);
    // No access when the walk opens the root.
    fs::set_permissions(&home, fs::Permissions::from_mode(0o000)).unwrap();
    e.routine_reconcile().unwrap();
    drain(&mut e, &Allow);
    fs::set_permissions(&home, fs::Permissions::from_mode(0o700)).unwrap();
    // A retry later, kept across restarts, as for a root that is missing.
    assert_eq!(e.walks_pending(), 1);
    assert!(!e.has_work(&Allow));
    assert!(e.next_retry(&Allow).is_some());
    assert_eq!(e.store.dirty().unwrap(), [root]);
    // Access is back (no event says so): the retry finds what is there.
    let back = t.file("home/while-denied.txt");
    e.reconcile().unwrap();
    drain(&mut e, &Allow);
    id(&e, &back);
    assert_eq!(e.walks_queued(), 0);
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn a_mount_above_a_root_wakes_its_waiting_retry() {
    use std::os::unix::ffi::OsStrExt;
    let t = TempDir::new();
    t.file("home/first.txt");
    let p = Policy::default_for(&t.path("home"), b"");
    let mut e = indexed(&t);
    // The drive holding the root is away: the retry waits about a minute.
    fs::rename(t.path("home"), t.path("away")).unwrap();
    e.routine_reconcile().unwrap();
    drain(&mut e, &Allow);
    assert!(!e.has_work(&Allow) && e.next_retry(&Allow).is_some());
    // Mounted again, at the folder above the root.
    fs::rename(t.path("away"), t.path("home")).unwrap();
    let back = t.file("home/while-away.txt");
    let mut line = b"30 1 0:2 / ".to_vec();
    line.extend_from_slice(t.0.as_os_str().as_bytes());
    line.extend_from_slice(b" rw - ext4 fixture rw\n");
    e.mounts_changed(&line, &p).unwrap();
    assert!(e.has_work(&Allow) && !e.has_work(&Never));
    drain(&mut e, &Allow);
    id(&e, &back);
    assert_eq!(e.walks_queued(), 0);
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn a_checkpoint_blocked_at_start_is_tried_again() {
    let t = TempDir::new();
    let gone = t.file("home/gone");
    let db = t.path("index.sqlite");
    let p = Policy::default_for(&t.path("home"), b"");
    let mut e = start(Store::open(&db).unwrap(), &p);
    drain(&mut e, &Never);
    let reader = rusqlite::Connection::open(&db).unwrap();
    reader
        .execute_batch("BEGIN; SELECT count(*) FROM entries;")
        .unwrap();
    // Deleted, and the daemon ends before the reader lets the WAL be emptied.
    e.store.delete_subtree(id(&e, &gone)).unwrap();
    drop(e);
    let mut e = start(Store::open(&db).unwrap(), &p);
    assert!(e.needs_checkpoint, "still owed");
    drop(reader);
    e.flush_deleted().unwrap();
    assert!(!e.needs_checkpoint);
    assert_eq!(fs::metadata(t.path("index.sqlite-wal")).unwrap().len(), 0);
    // With nothing owed, none is asked for.
    drop(e);
    assert!(!start(Store::open(&db).unwrap(), &p).needs_checkpoint);
}

#[test]
fn a_folder_without_a_watch_is_read_again_later_and_later_until_it_has_one() {
    let t = TempDir::new();
    let gone = t.file("home/sub/gone");
    let mut e = indexed(&t);
    let root = id(&e, &t.path("home"));
    let sub = id(&e, &t.path("home/sub"));
    e.notify.outcomes.insert(sub, Watched::No);
    e.routine_reconcile().unwrap();
    drain(&mut e, &Allow);
    assert!(e.unwatched.contains(&sub));
    // Not owed, as the routine check isn't: the state says "current", and a restart checks.
    assert_eq!((e.walks_queued(), e.walks_pending()), (1, 0));
    assert!(!e.has_work(&Allow) && e.store.dirty().unwrap().is_empty());
    let mut waits = Vec::new();
    for _ in 0..9 {
        waits.push(e.next_retry(&Allow).unwrap().as_secs_f64().round() as u64);
        assert_eq!(e.next_retry(&Never), None);
        e.retry_now();
        drain(&mut e, &Allow);
    }
    assert_eq!(waits, [60, 120, 240, 480, 960, 1920, 3600, 3600, 3600]);

    // No event tells of a delete there; the next look does, and adds the watch.
    fs::remove_file(&gone).unwrap();
    let new = t.file("home/sub/new");
    e.notify.outcomes.insert(sub, Watched::Yes);
    e.retry_now();
    drain(&mut e, &Allow);
    assert!(e.store.find(&gone).unwrap().is_none());
    id(&e, &new);
    assert!(e.unwatched.is_empty() && e.notify.watched.contains(&sub));
    assert_eq!(e.walks_queued(), 0);
    assert_eq!(id(&e, &t.path("home")), root);
}

#[test]
fn many_renames_in_one_batch_are_paired_each_with_its_own() {
    let t = TempDir::new();
    let n = 3000;
    for i in 0..n {
        t.file(&format!("home/old-{i}"));
    }
    let (a, b) = (t.file("home/swap-a"), t.file("home/swap-b"));
    let mut e = Engine::start(
        Store::open_in_memory().unwrap(),
        &Policy::default_for(&t.path("home"), b""),
        FakeNotify::default(),
        b"",
        &[],
    )
    .unwrap();
    while e.has_work(&Never) {
        e.step(&Never, 1000).unwrap();
    }
    let root = id(&e, &t.path("home"));
    let old: Vec<i64> = (0..n)
        .map(|i| id(&e, &t.path(&format!("home/old-{i}"))))
        .collect();
    let swapped = (id(&e, &a), id(&e, &b));
    // Two files exchanged, the halves at the two ends of the batch.
    let mut events = pair_with_cookie(root, b"swap-a", root, b"swap-b", 1);
    for i in 0..n {
        let (from, to) = (format!("old-{i}"), format!("new-{i}"));
        fs::rename(t.path("home").join(&from), t.path("home").join(&to)).unwrap();
        events.extend(pair_with_cookie(
            root,
            from.as_bytes(),
            root,
            to.as_bytes(),
            10 + i,
        ));
    }
    let held = t.path("held");
    fs::rename(&a, &held).unwrap();
    fs::rename(&b, &a).unwrap();
    fs::rename(&held, &b).unwrap();
    events.extend(pair_with_cookie(root, b"swap-b", root, b"swap-a", 2));
    let at = std::time::Instant::now();
    apply(&mut e, events);
    eprintln!("applied in {} ms", at.elapsed().as_millis());
    for (i, old) in old.into_iter().enumerate() {
        assert_eq!(id(&e, &t.path(&format!("home/new-{i}"))), old);
    }
    assert_eq!((id(&e, &a), id(&e, &b)), swapped, "each name kept its row");
    assert_eq!(e.store.entry_count().unwrap(), i64::from(n) + 2);
}
