//! vesper-search: Vesper's file-name index.
//!
//! Milestone 3 (`docs/plans/M3-search-daemon.md`). Step 1: the store, the crawler,
//! ranking with a typo fallback, and a command-line tool. Step 2a: the policy file and
//! the live index (`live`, with inotify and the `daemon` loop on Linux). The KRunner
//! D-Bus runner (2b) and the power and idle sources (2c) come next.

pub mod crawl;
#[cfg(target_os = "linux")]
pub mod daemon;
pub mod fuzzy;
pub mod i18n;
#[cfg(target_os = "linux")]
pub mod inotify;
pub mod live;
pub mod mime;
pub mod policy;
pub mod rules;
pub mod runner;
pub mod search;
pub mod store;
pub mod walk;

use std::fs;
use std::path::Path;

use rules::Rules;
use store::Store;

/// The rules stored with an index, with the default exclusions and this system's
/// mounts.
pub fn stored_rules(store: &Store) -> store::Result<Rules> {
    Ok(
        Rules::new(store.roots()?, store.excludes()?, store.include_hidden()?)
            .with_default_excludes()
            .with_system_mounts()?,
    )
}

/// Whether a search may show `path` now: the rules allow it, it still exists, and its
/// folder is still where the index found it (no folder on the way was replaced by a
/// link into somewhere else). This is the query-time check; the index may be behind
/// the disk. Roots are stored resolved, so a real path resolves to itself.
pub fn showable(rules: &Rules, path: &Path) -> bool {
    rules.allows(path)
        && fs::symlink_metadata(path).is_ok()
        && path
            .parent()
            .is_some_and(|dir| fs::canonicalize(dir).is_ok_and(|real| real == dir))
}
