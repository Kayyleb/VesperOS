//! live_policy.rs
//!
//! The live engine under a changing policy: what is purged at once, what is walked at
//! once, and what pausing stops.
//!
//! Author: Kayyleb
//! Created: 2026-12-15
//! License: GPL-3.0-or-later

mod common;

use common::{Allow, FakeNotify, TempDir, changed, drain};
use std::fs;
use std::path::{Path, PathBuf};
use vesper_search::live::{Engine, Never};
use vesper_search::policy::Policy;
use vesper_search::store::Store;

type Live = Engine<FakeNotify>;

fn policy(roots: &[&Path], excludes: &[&Path], hidden: bool) -> Policy {
    Policy {
        enabled: true,
        roots: roots.iter().map(|p| p.to_path_buf()).collect(),
        excludes: excludes.iter().map(|p| p.to_path_buf()).collect(),
        hidden,
        remember_opens: false,
        content: false,
        content_max_mb: 1024,
        content_types: None,
        content_snippets: true,
        content_excludes: Vec::new(),
    }
}

/// An engine that has finished its first walk.
fn running(p: &Policy) -> Live {
    let mut e = Engine::start(
        Store::open_in_memory().unwrap(),
        p,
        FakeNotify::default(),
        b"",
        &[],
    )
    .unwrap();
    drain(&mut e, &Never);
    e
}

fn id(e: &Live, path: &Path) -> i64 {
    e.store
        .find(path)
        .unwrap()
        .unwrap_or_else(|| panic!("missing {}", path.display()))
}

fn gone(e: &Live, path: &Path) -> bool {
    e.store.find(path).unwrap().is_none()
}

#[test]
fn a_new_exclusion_is_purged_at_once_with_its_watches() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/keep/a.txt");
    t.file("home/priv/deep/b.txt");
    let mut e = running(&policy(&[&home], &[], false));
    let (priv_id, deep_id) = (id(&e, &home.join("priv")), id(&e, &home.join("priv/deep")));
    let keep_id = id(&e, &home.join("keep"));
    assert!(e.notify.watched.contains(&priv_id) && e.notify.watched.contains(&deep_id));
    let priv_dir = home.join("priv");
    e.set_policy(&policy(&[&home], &[&priv_dir], false), b"").unwrap();
    // No walk, no draining: it is gone already.
    assert!(gone(&e, &priv_dir) && gone(&e, &home.join("priv/deep/b.txt")));
    assert!(e.store.row(priv_id).unwrap().is_none() && e.store.row(deep_id).unwrap().is_none());
    assert!(!e.notify.watched.contains(&priv_id) && !e.notify.watched.contains(&deep_id));
    assert!(e.notify.watched.contains(&keep_id));
    id(&e, &home.join("keep/a.txt"));
    assert!(e.store.excludes().unwrap().contains(&priv_dir));
}

#[test]
fn a_removed_exclusion_is_walked_at_once_even_on_battery() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/keep/a.txt");
    t.file("home/priv/deep/b.txt");
    let priv_dir = home.join("priv");
    let mut e = running(&policy(&[&home], &[&priv_dir], false));
    assert!(gone(&e, &priv_dir));
    assert!(!e.has_work(&Never));
    e.set_policy(&policy(&[&home], &[], false), b"").unwrap();
    assert!(
        e.has_work(&Never),
        "the user asked for it: no waiting for AC power"
    );
    drain(&mut e, &Never);
    id(&e, &home.join("priv/deep/b.txt"));
    assert!(e.notify.watched.contains(&id(&e, &priv_dir)));
    assert!(e.store.excludes().unwrap().is_empty());
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn a_new_root_is_walked_at_once_and_a_dropped_root_is_purged() {
    let t = TempDir::new();
    let home = t.dir("home");
    let extra = t.dir("extra");
    t.file("home/h.txt");
    t.file("extra/sub/x.txt");
    let mut e = running(&policy(&[&home], &[], false));
    assert!(gone(&e, &extra));
    e.set_policy(&policy(&[&home, &extra], &[], false), b"").unwrap();
    assert!(e.has_work(&Never));
    drain(&mut e, &Never);
    id(&e, &extra.join("sub/x.txt"));
    id(&e, &home.join("h.txt"));
    assert_eq!(e.store.roots().unwrap().len(), 2);

    let extra_id = id(&e, &extra);
    let sub_id = id(&e, &extra.join("sub"));
    e.set_policy(&policy(&[&home], &[], false), b"").unwrap();
    assert!(gone(&e, &extra) && gone(&e, &extra.join("sub/x.txt")));
    assert!(e.store.row(extra_id).unwrap().is_none());
    assert!(!e.notify.watched.contains(&extra_id) && !e.notify.watched.contains(&sub_id));
    assert_eq!(e.store.roots().unwrap(), std::slice::from_ref(&home));
    id(&e, &home.join("h.txt"));
    assert!(!e.has_work(&Never));
}

#[test]
fn hidden_files_off_purges_them_and_on_walks_the_roots_again() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/shown.txt");
    t.file("home/.secret");
    t.file("home/.cfg/inner.txt");
    let mut e = running(&policy(&[&home], &[], true));
    id(&e, &home.join(".secret"));
    let cfg_id = id(&e, &home.join(".cfg"));
    id(&e, &home.join(".cfg/inner.txt"));

    e.set_policy(&policy(&[&home], &[], false), b"").unwrap();
    assert!(gone(&e, &home.join(".secret")));
    assert!(gone(&e, &home.join(".cfg")) && gone(&e, &home.join(".cfg/inner.txt")));
    assert!(!e.notify.watched.contains(&cfg_id));
    assert!(!e.store.include_hidden().unwrap());
    id(&e, &home.join("shown.txt"));
    assert!(!e.has_work(&Never));

    e.set_policy(&policy(&[&home], &[], true), b"").unwrap();
    assert!(e.store.include_hidden().unwrap());
    assert!(e.has_work(&Never));
    drain(&mut e, &Never);
    id(&e, &home.join(".secret"));
    id(&e, &home.join(".cfg/inner.txt"));
}

#[test]
fn reindex_makes_every_root_walk_at_once() {
    let t = TempDir::new();
    let home = t.dir("home");
    let extra = t.dir("extra");
    let mut e = running(&policy(&[&home, &extra], &[], false));
    let missed = [t.file("home/deep/late.txt"), t.file("extra/deep/other.txt")];
    assert!(!e.has_work(&Never) && !e.has_work(&Allow));
    for path in &missed {
        assert!(gone(&e, path), "{}", path.display());
    }
    e.reindex().unwrap();
    assert!(e.has_work(&Never), "reindex is urgent: it runs without AC power");
    drain(&mut e, &Never);
    for path in &missed {
        id(&e, path);
    }
    assert!(e.store.dirty().unwrap().is_empty());
}

#[test]
fn pausing_stops_walks_but_events_still_delete_rows() {
    let t = TempDir::new();
    let home = t.dir("home");
    let doomed = t.file("home/doomed.txt");
    t.file("home/stays.txt");
    let mut e = running(&policy(&[&home], &[], false));
    let root = id(&e, &home);
    let late = t.file("home/late.txt");

    e.paused = true;
    e.reindex().unwrap();
    assert!(e.walks_queued() > 0);
    assert!(!e.has_work(&Never) && !e.has_work(&Allow));
    e.step(&Allow, 100).unwrap();
    assert!(gone(&e, &late), "a paused engine walks nothing");
    assert!(e.walks_queued() > 0);

    // The disk changed: the row goes even while paused.
    fs::remove_file(&doomed).unwrap();
    e.queue(vec![changed(root, b"doomed.txt")]);
    e.apply().unwrap();
    assert!(gone(&e, &doomed));
    id(&e, &home.join("stays.txt"));
    assert!(gone(&e, &late));

    // Resuming lets the queued walk run.
    e.paused = false;
    assert!(e.has_work(&Never));
    drain(&mut e, &Never);
    id(&e, &late);
    assert_eq!(e.walks_queued(), 0);
}

#[test]
fn policy_edits_while_paused_still_purge() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/priv/a.txt");
    let mut e = running(&policy(&[&home], &[], false));
    e.paused = true;
    let priv_dir: PathBuf = home.join("priv");
    e.set_policy(&policy(&[&home], &[&priv_dir], false), b"").unwrap();
    assert!(gone(&e, &priv_dir));
    // Walks for new roots wait for resume.
    let extra = t.dir("extra");
    t.file("extra/x.txt");
    e.set_policy(&policy(&[&home, &extra], &[&priv_dir], false), b"")
        .unwrap();
    assert!(!e.has_work(&Never));
    assert!(gone(&e, &extra.join("x.txt")));
    e.paused = false;
    drain(&mut e, &Never);
    id(&e, &extra.join("x.txt"));
}

#[test]
fn removing_a_nested_root_keeps_its_files_under_the_outer_root() {
    let t = TempDir::new();
    let outer = t.dir("A");
    let inner = t.dir("A/B");
    let file = t.file("A/B/deep/keep.txt");
    let mut e = running(&policy(&[&outer, &inner], &[], false));
    id(&e, &file);
    e.set_policy(&policy(&[&outer], &[], false), b"").unwrap();
    drain(&mut e, &Never);
    assert_eq!(e.store.roots().unwrap(), [outer]);
    id(&e, &file);
}

/// Rows at or below `path` reached from the root row of `root`, not by the longest root.
fn under(e: &Live, root: &Path, path: &Path) -> Option<i64> {
    let mut at = e
        .store
        .root_rows()
        .unwrap()
        .into_iter()
        .find(|(_, p)| p == root)
        .unwrap()
        .0;
    for part in path.strip_prefix(root).unwrap().components() {
        at = e
            .store
            .lookup(at, part.as_os_str().as_encoded_bytes())
            .unwrap()?
            .id;
    }
    Some(at)
}

#[test]
fn an_indexed_folder_made_a_root_moves_out_of_the_outer_one() {
    let t = TempDir::new();
    let home = t.dir("home");
    let secret = t.file("home/b/private/secret");
    let keep = t.file("home/b/keep");
    let mut p = policy(&[&home], &[], false);
    let mut e = running(&p);
    let old = [
        id(&e, &t.path("home/b")),
        id(&e, &t.path("home/b/private")),
        id(&e, &secret),
    ];
    p.roots.push(t.path("home/b"));
    e.set_policy(&p, b"").unwrap();
    for row in old {
        assert!(e.store.row(row).unwrap().is_none());
        assert!(!e.notify.watched.contains(&row));
    }
    drain(&mut e, &Never);
    assert_eq!(under(&e, &home, &t.path("home/b")), None);
    id(&e, &keep);
    let private = id(&e, &t.path("home/b/private"));
    p.excludes.push(t.path("home/b/private"));
    e.set_policy(&p, b"").unwrap();
    assert!(e.store.row(private).unwrap().is_none() && !e.notify.watched.contains(&private));
    let left: Vec<_> = vesper_search::search::search(&e.store, "secret", 10, &|_| true).unwrap();
    assert!(left.is_empty(), "{left:?}");

    // An index from before has the rows under the outer root, and none under the new one,
    // whose walk skipped the folder. Put right at the next start, and walked at once: the
    // files were found until now.
    let (root, inner) = (id(&e, &home), id(&e, &t.path("home/b")));
    e.store.delete_children(inner).unwrap();
    let g = e.store.generation().unwrap();
    let b = e.store.upsert(root, b"b", true, 0, 0, g).unwrap();
    e.store.upsert(b, b"private", true, 0, 0, g).unwrap();
    e.store.upsert(b, b"keep", false, 0, 0, g).unwrap();
    assert!(e.store.dirty().unwrap().is_empty());
    let mut e = Engine::start(e.store, &p, FakeNotify::default(), b"", &[]).unwrap();
    assert_eq!(under(&e, &home, &t.path("home/b")), None);
    assert!(e.has_work(&Never), "on battery and in use too");
    drain(&mut e, &Never);
    id(&e, &keep);
    assert_eq!(id(&e, &t.path("home/b")), inner);
    assert!(e.store.dirty().unwrap().is_empty());
    // Once: the next start has nothing to do.
    assert!(
        !Engine::start(e.store, &p, FakeNotify::default(), b"", &[])
            .unwrap()
            .has_work(&Allow)
    );
}
