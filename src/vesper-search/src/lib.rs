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

/// The rules stored with an index, with this system's mounts.
pub fn stored_rules(store: &Store) -> store::Result<Rules> {
    Ok(Rules::new(store.roots()?, store.excludes()?, store.include_hidden()?).with_system_mounts()?)
}

/// Whether a search may show `path` now: the rules allow it and it still exists.
/// This is the query-time check; the index may be behind the disk.
pub fn showable(rules: &Rules, path: &Path) -> bool {
    rules.allows(path) && fs::symlink_metadata(path).is_ok()
}
