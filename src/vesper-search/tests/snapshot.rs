//! snapshot.rs
//!
//! `Store::snapshot` inside another one: they are one transaction, and an error undoes it all.
//!
//! Written by Codex, reviewed by Claude.
//!
//! Author: Kayyleb
//! Created: 2026-12-16
//! License: GPL-3.0-or-later

mod common;

use std::path::Path;

use common::filter_table;
use vesper_search::store::{Error, Store};

#[test]
fn nested_snapshot_shares_the_outer_transaction_and_errors_roll_back() {
    let store = Store::open_in_memory_with(filter_table()).unwrap();
    let generation = store.begin_crawl().unwrap();
    let home = Path::new("/index");
    let root = store.upsert_root(home, generation).unwrap();

    store
        .snapshot(|| {
            store.snapshot(|| store.upsert(root, b"kept", false, 1, 1, generation))?;
            Ok(())
        })
        .unwrap();
    assert!(store.find(&home.join("kept")).unwrap().is_some());
    // A fresh BEGIN succeeds only if the snapshot restored autocommit.
    store.begin().unwrap();
    store.rollback().unwrap();

    let result = store.snapshot(|| {
        store.snapshot(|| store.upsert(root, b"discarded", false, 1, 1, generation))?;
        Err::<(), _>(Error::InUse)
    });
    assert!(matches!(result, Err(Error::InUse)));
    assert!(store.find(&home.join("discarded")).unwrap().is_none());
    store.begin().unwrap();
    store.rollback().unwrap();
}
