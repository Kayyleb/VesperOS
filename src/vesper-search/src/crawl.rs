//! The full crawl: walk every root, add or refresh every entry the rules allow, then
//! sweep the ones that are gone. Symbolic links are indexed by name but never followed.

use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::PathBuf;

use crate::rules::Rules;
use crate::store::{Result, Store};

/// Entries written per transaction.
const BATCH: u64 = 5000;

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
    store.begin()?;
    let mut pending = 0;
    for root in rules.roots() {
        if rules.excludes(root) {
            continue;
        }
        match fs::symlink_metadata(root) {
            Ok(m) if m.is_dir() => {}
            _ => {
                stats.errors += 1;
                continue;
            }
        }
        let root_id = store.upsert_root(root, generation)?;
        let mut stack: Vec<(i64, PathBuf)> = vec![(root_id, root.clone())];
        while let Some((dir_id, dir)) = stack.pop() {
            let Ok(items) = fs::read_dir(&dir) else {
                // Unreadable: its old entries are swept, as they can't be confirmed.
                stats.errors += 1;
                continue;
            };
            for item in items {
                let Ok(item) = item else {
                    stats.errors += 1;
                    continue;
                };
                let name = item.file_name();
                if rules.skips_name(name.as_bytes()) {
                    continue;
                }
                let path = item.path();
                // A root inside another root is walked once, as its own root.
                if rules.excludes(&path) || rules.is_root(&path) {
                    continue;
                }
                // lstat: a link to a folder is an entry, not a folder to walk into.
                let Ok(meta) = item.metadata() else {
                    stats.errors += 1;
                    continue;
                };
                let is_dir = meta.file_type().is_dir();
                let size = i64::try_from(meta.len()).unwrap_or(i64::MAX);
                let id = store.upsert(dir_id, name.as_bytes(), is_dir, size, meta.mtime(), generation)?;
                stats.entries += 1;
                pending += 1;
                if pending >= BATCH {
                    store.commit()?;
                    store.begin()?;
                    pending = 0;
                }
                if is_dir {
                    stack.push((id, path));
                }
            }
        }
    }
    store.commit()?;
    stats.swept = store.sweep(generation)?;
    stats.clean = store.checkpoint()?;
    Ok(stats)
}
