//! vesper-search: Vesper's file-name index.
//!
//! Step 1 of Milestone 3 (`docs/plans/M3-search-daemon.md`): the store, the crawler,
//! ranking with a typo fallback, and a command-line tool. The live index (inotify), the
//! KRunner D-Bus runner and the power policy come in step 2.

pub mod crawl;
pub mod fuzzy;
pub mod rules;
pub mod search;
pub mod store;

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
