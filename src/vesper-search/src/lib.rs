//! lib.rs
//!
//! vesper-search: Vesper's file-name index.
//!
//! Milestone 3 (`docs/plans/M3-search-daemon.md`). Step 1: the store, the crawler,
//! ranking with a typo fallback, and a command-line tool. Step 2a: the policy file and
//! the live index (`live`, with inotify and the `daemon` loop on Linux). The KRunner
//! D-Bus runner (2b) and the power and idle sources (2c) come next.
//!
//! Author: Kayyleb
//! Created: 2026-12-10
//! License: GPL-3.0-or-later

#[cfg(target_os = "linux")]
pub mod bus;
pub mod caller;
pub mod confine;
pub mod content;
pub mod crawl;
pub mod ctl;
#[cfg(target_os = "linux")]
pub mod daemon;
pub mod documents;
pub mod epub;
pub mod extract;
#[cfg(target_os = "linux")]
pub mod extract_unit;
pub mod extract_worker;
pub mod fuzzy;
pub mod html;
pub mod i18n;
pub mod idle;
#[cfg(target_os = "linux")]
pub mod inotify;
pub mod live;
pub mod mime;
pub mod never_read;
pub mod office;
pub mod pdf;
pub mod policy;
pub mod query;
pub mod reading;
pub mod rules;
pub mod runner;
pub mod search;
#[cfg(target_os = "linux")]
pub mod sources;
pub mod store;
pub mod text_file;
pub mod text_search;
pub mod walk;
pub mod zip;

use std::fs;
use std::io::Write as _;
use std::path::Path;

use rules::Rules;
use store::Store;

/// Has a panic say only where in our own source it was. The usual message may quote a piece of the
/// string that was worked on: a document, or what was searched for.
pub fn name_no_text_in_panics() {
    std::panic::set_hook(Box::new(|panic| {
        let place = panic
            .location()
            .map(|at| format!(" at {}:{}", at.file(), at.line()));
        let place = place.unwrap_or_default();
        // Not `eprintln!`: that panics when nobody listens, and a second panic ends the process.
        let _ = writeln!(std::io::stderr(), "vesper-search: a bug{place}");
    }));
}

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

/// Turns the index off without the daemon: under the writer lock, deletes the index, the one
/// of documents' text, and any side files left beside them. With no index folder, there is nothing to do.
pub fn delete_index_now(db: &Path) -> store::Result<()> {
    if !db.parent().is_some_and(|d| d.exists()) {
        return Ok(());
    }
    // A link at `db` is followed once, here: after the delete it points at nothing,
    // and the cleanup must still look beside the file it pointed at.
    let linked = std::fs::symlink_metadata(db).is_ok_and(|m| m.file_type().is_symlink());
    if linked && !db.exists() {
        // An earlier `off` deleted what it pointed at and kept the link: nothing to do.
        // (A link to nothing is never followed to make or clean up an index elsewhere.)
        return Ok(());
    }
    let target = store::follow_link(db)?;
    let _lock = store::lock_writer(&target)?;
    // The text first: with the names gone, a link at `db` leads nowhere, and what is left beside
    // its target would never be found again.
    content::delete_if_ours(&content::path_beside(&target)?)?;
    store::delete_index(&target, store::APPLICATION_ID)?;
    store::remove_orphan_side_files(&target)
}

/// Deletes the index of documents' text without the daemon, under the writer lock. The one of
/// names stays.
pub fn delete_texts_now(db: &Path) -> store::Result<()> {
    let linked = std::fs::symlink_metadata(db).is_ok_and(|m| m.file_type().is_symlink());
    if !db.parent().is_some_and(|d| d.exists()) || (linked && !db.exists()) {
        return Ok(());
    }
    let texts = content::path_beside(db)?;
    let _lock = store::lock_writer(db)?;
    // Without an index too: a WAL left alone holds text.
    content::delete_if_ours(&texts)
}

/// Deletes the text index of the names index called `name`, in the folder that is locked for
/// writing. A file of another kind with its name stays. A link is followed if `db`, where the
/// names index was, still leads to that folder.
#[cfg(target_os = "linux")]
pub(crate) fn delete_texts_in(folder: &fs::File, name: &std::ffi::OsStr, db: &Path) -> store::Result<()> {
    let texts = content::name_beside(name);
    match store::delete_index_in(folder, &texts, content::APPLICATION_ID) {
        Err(store::Error::NotAnIndex) if store::is_in(db, folder) => {
            content::delete_if_ours(&store::follow_link(db)?.with_file_name(&texts))
        }
        Err(e) => Err(e),
        Ok(()) => store::remove_orphans_in(folder, &texts),
    }
}

/// Forgets every remembered open without the daemon: under the writer lock, deletes the
/// `opens` rows and checkpoints, so neither the index nor its WAL keeps them. With no
/// index there is nothing to do. An index from another schema version is rebuilt, as
/// any writer does, which forgets them too.
pub fn forget_opens_now(db: &Path) -> store::Result<()> {
    let linked = std::fs::symlink_metadata(db).is_ok_and(|m| m.file_type().is_symlink());
    if !db.parent().is_some_and(|d| d.exists()) || (linked && !db.exists()) {
        return Ok(());
    }
    let target = store::follow_link(db)?;
    let _lock = store::lock_writer(&target)?;
    match std::fs::symlink_metadata(&target) {
        // No index, but a WAL left beside it would still hold opens.
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return store::remove_orphan_side_files(&target);
        }
        Err(e) => return Err(store::Error::Io(e)),
        Ok(_) => {}
    }
    let store = Store::open(&target)?;
    store.forget_opens()?;
    // Always checkpoint: a retry after a busy one must not succeed on an empty delete
    // while the WAL still holds the rows.
    if !store.checkpoint()? {
        return Err(store::Error::Io(std::io::Error::other(
            "the index is busy; try again shortly",
        )));
    }
    Ok(())
}
