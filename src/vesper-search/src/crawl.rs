//! crawl.rs
//!
//! The full crawl: walk every root, add or refresh every entry the rules allow, then
//! sweep the ones that are gone. Symbolic links are indexed by name but never followed.
//!
//! Author: Kayyleb
//! Created: 2026-12-10
//! License: GPL-3.0-or-later

use std::fs;
use std::os::unix::fs::MetadataExt;

use crate::rules::Rules;
use crate::store::{Result, Store};
use crate::walk::{NoWatch, Walk};

/// Entries written per transaction.
const BATCH: usize = 5000;

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Stats {
    /// Entries added or refreshed.
    pub entries: u64,
    /// Roots, folders or entries that couldn't be read (skipped).
    pub errors: u64,
    /// Entries removed because this crawl didn't see them.
    pub swept: usize,
    /// Whether the WAL was emptied afterwards (false: a reader held it; retried on the
    /// next open).
    pub clean: bool,
}

pub fn crawl(store: &Store, rules: &Rules) -> Result<Stats> {
    let mut stats = Stats::default();
    let generation = store.begin_crawl()?;
    let mut incomplete = false;
    for root in rules.roots() {
        if rules.excludes(root) {
            continue;
        }
        let (dev, ino) = match fs::symlink_metadata(root) {
            Ok(m) if m.is_dir() => (m.dev(), m.ino()),
            _ => {
                stats.errors += 1;
                continue;
            }
        };
        store.begin()?;
        let root_id = store.upsert_root(root, generation)?;
        // Another folder at the root's path (by inode: the device number can change at
        // boot), or one never recorded: the old rows and ids go.
        if store.row(root_id)?.is_some_and(|old| old.ino != ino) {
            store.delete_children(root_id)?;
        }
        store.set_ino(root_id, dev, ino)?;
        let mut walk = Walk::new(root_id, generation);
        while !walk.is_done() {
            walk.step(store, rules, &mut NoWatch, generation, BATCH)?;
            store.commit()?;
            store.begin()?;
        }
        store.commit()?;
        stats.entries += walk.stats.entries;
        // A folder that changed while it was being listed can't be confirmed.
        stats.errors += walk.stats.errors + walk.stats.lost.len() as u64;
        incomplete |= walk.stats.incomplete;
    }
    // A walk that missed entries (a listing or lstat that failed partway) can't tell
    // gone from unseen: nothing is swept, and the next crawl tries again.
    if !incomplete {
        stats.swept = store.sweep(generation)?;
        // The daemon can start from this index: it adds watches instead of walking.
        store.set_indexed()?;
    }
    stats.clean = store.checkpoint()?;
    Ok(stats)
}
