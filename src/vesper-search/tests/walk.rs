//! walk.rs
//!
//! Walking folders: links, folders replaced or moved meanwhile, and the limit on each step.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

mod common;

use common::{FakeNotify, TempDir, is_root};
use std::collections::BTreeSet;
use std::fs;
use std::io::ErrorKind;
use std::os::fd::AsFd;
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use vesper_search::rules::Rules;
use vesper_search::store::Store;
use vesper_search::walk::{DirReader, Walk, Watched, open_dir, stat_at};

#[test]
fn directory_operations_use_the_open_folder_and_lstat_links() {
    let t = TempDir::new();
    let real = t.dir("real/sub");
    symlink(t.path("real"), t.path("link")).unwrap();
    assert!(open_dir(&t.path("link/sub")).is_err());
    let fd = open_dir(&t.0).unwrap();
    assert_eq!(
        stat_at(fd.as_fd(), b"").unwrap().ino,
        fs::metadata(&t.0).unwrap().ino()
    );
    let link = stat_at(fd.as_fd(), b"link").unwrap();
    assert!(!link.is_dir);
    assert_eq!(link.ino, fs::symlink_metadata(t.path("link")).unwrap().ino());
    assert!(real.is_dir());
    let names = DirReader::new(fd)
        .unwrap()
        .collect::<Result<BTreeSet<_>, _>>()
        .unwrap();
    assert_eq!(names, BTreeSet::from([b"link".to_vec(), b"real".to_vec()]));
}

#[test]
fn open_dir_rejects_parent_and_dot_components() {
    let t = TempDir::new();
    t.dir("sub");
    for tail in ["sub/..", "./sub", "sub/."] {
        let err = open_dir(&t.path(tail)).expect_err(tail);
        assert_eq!(err.kind(), ErrorKind::InvalidInput, "{tail}");
    }
}

struct Fixture {
    temp: TempDir,
    store: Store,
    rules: Rules,
    walk: Walk,
    notify: FakeNotify,
    root: i64,
}

impl Fixture {
    fn new() -> Self {
        let temp = TempDir::new();
        let home = temp.dir("home");
        let store = Store::open_in_memory().unwrap();
        let generation = store.begin_crawl().unwrap();
        let root = store.upsert_root(&home, generation).unwrap();
        Self {
            temp,
            store,
            rules: Rules::new(vec![home], vec![], false),
            walk: Walk::new(root, generation),
            notify: FakeNotify::default(),
            root,
        }
    }

    fn step(&mut self, budget: usize) {
        self.store.begin().unwrap();
        self.walk
            .step(
                &self.store,
                &self.rules,
                &mut self.notify,
                self.walk.generation,
                budget,
            )
            .unwrap();
        self.store.commit().unwrap();
    }

    fn listed_folder(&mut self) -> i64 {
        self.temp.file("home/sub/leaf");
        self.step(1);
        assert!(!self.walk.is_done());
        let id = self.store.lookup(self.root, b"sub").unwrap().unwrap().id;
        assert!(!self.notify.watched.contains(&id));
        id
    }
}

#[test]
fn replaced_folder_is_lost_and_neither_link_nor_new_inode_is_read() {
    for link in [true, false] {
        let mut f = Fixture::new();
        let id = f.listed_folder();
        fs::rename(f.temp.path("home/sub"), f.temp.path("held")).unwrap();
        if link {
            symlink(f.temp.path("held"), f.temp.path("home/sub")).unwrap();
        } else {
            f.temp.file("home/sub/other");
        }
        f.step(10);
        assert!(f.walk.is_done());
        assert_eq!(f.walk.stats.lost, [id]);
        assert_eq!(f.walk.stats.entries, 1);
        assert_eq!(f.store.entry_count().unwrap(), 1);
        assert!(!f.notify.watched.contains(&id));
    }
}

#[test]
fn queued_rename_uses_the_new_path_and_a_deleted_row_is_skipped() {
    for delete in [false, true] {
        let mut f = Fixture::new();
        let id = f.listed_folder();
        fs::rename(f.temp.path("home/sub"), f.temp.path("home/new")).unwrap();
        if delete {
            f.store.delete_subtree(id).unwrap();
        } else {
            f.store.move_row(id, f.root, b"new", f.walk.generation).unwrap();
        }
        f.step(10);
        assert!(f.walk.is_done());
        assert!(f.walk.stats.lost.is_empty());
        assert_eq!(f.walk.stats.errors, 0);
        assert_eq!(f.notify.watched.contains(&id), !delete);
        if delete {
            assert_eq!(f.store.entry_count().unwrap(), 0);
        } else {
            assert_eq!(f.store.find(&f.temp.path("home/new")).unwrap(), Some(id));
            assert!(f.store.lookup(id, b"leaf").unwrap().is_some());
        }
    }
}

#[test]
fn queued_folder_moved_under_an_exclusion_or_hidden_name_is_purged() {
    for name in ["private", ".hidden"] {
        let mut f = Fixture::new();
        let id = f.listed_folder();
        let dest = f.temp.path(&format!("home/{name}"));
        f.rules = Rules::new(
            vec![f.temp.path("home")],
            vec![f.temp.path("home/private")],
            false,
        );
        fs::rename(f.temp.path("home/sub"), dest).unwrap();
        f.store
            .move_row(id, f.root, name.as_bytes(), f.walk.generation)
            .unwrap();
        f.step(10);
        assert!(f.store.row(id).unwrap().is_none());
        assert!(f.walk.is_done());
    }
}

#[test]
fn budget_bounds_each_step_and_the_final_index_is_the_same() {
    let mut results = Vec::new();
    for budget in [1, 100] {
        let mut f = Fixture::new();
        let names = ["a", "sub", "sub/b", "sub/deep", "sub/deep/c"];
        for path in ["home/a", "home/sub/b", "home/sub/deep/c"] {
            f.temp.file(path);
        }
        assert_eq!(f.store.row(f.root).unwrap().unwrap().ino, 0);
        let mut calls = 0;
        while !f.walk.is_done() {
            let before = f.walk.stats.entries;
            f.step(budget);
            calls += 1;
            assert!(f.walk.stats.entries - before <= budget as u64);
            assert!(calls < 16);
        }
        assert_eq!(
            f.store.row(f.root).unwrap().unwrap().ino,
            fs::metadata(f.temp.path("home")).unwrap().ino()
        );
        assert_eq!(f.walk.stats.entries, 5);
        assert_eq!(f.store.entry_count().unwrap(), 5);
        assert_eq!(calls == 1, budget == 100);
        let rows: Vec<_> = names
            .iter()
            .map(|name| {
                let id = f
                    .store
                    .find(&f.temp.path(&format!("home/{name}")))
                    .unwrap()
                    .unwrap();
                f.store.row(id).unwrap().unwrap().is_dir
            })
            .collect();
        results.push((rows, f.walk.stats));
    }
    assert_eq!(results[0], results[1]);
}

#[test]
fn alias_skips_contents_and_a_refused_watch_still_reads_them() {
    for outcome in [Watched::Alias, Watched::No] {
        let mut f = Fixture::new();
        let id = f.listed_folder();
        f.notify.outcomes.insert(id, outcome);
        f.step(10);
        assert!(f.walk.is_done());
        assert_eq!(
            f.store.lookup(id, b"leaf").unwrap().is_some(),
            outcome == Watched::No
        );
        let expected = if outcome == Watched::No { vec![id] } else { vec![] };
        assert_eq!(f.walk.stats.unwatched, expected);
    }
}

#[test]
fn unreadable_queued_folder_counts_as_an_error() {
    if is_root() {
        eprintln!("skipping EACCES assertion as root");
        return;
    }
    let mut f = Fixture::new();
    let id = f.listed_folder();
    fs::set_permissions(f.temp.path("home/sub"), fs::Permissions::from_mode(0o000)).unwrap();
    f.step(10);
    assert_eq!(f.walk.stats.errors, 1);
    assert!(f.walk.stats.lost.is_empty());
    assert!(f.store.lookup(id, b"leaf").unwrap().is_none());
}
