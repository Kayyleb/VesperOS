//! search_regressions.rs
//!
//! Faults the search had once and must not have again.
//!
//! Written by Codex, reviewed by Claude.
//!
//! Author: Kayyleb
//! Created: 2026-12-16
//! License: GPL-3.0-or-later

mod common;

use std::cell::Cell;
use std::collections::HashMap;
use std::path::Path;

use common::{TempDir, filter_table};
use vesper_search::query::parse;
use vesper_search::search::search;
use vesper_search::store::Store;

#[test]
fn newest_counts_buffered_heads_against_the_read_limit() {
    let store = Store::open_in_memory_with(filter_table()).unwrap();
    let generation = store.begin_crawl().unwrap();
    let root = store.upsert_root(Path::new("/index"), generation).unwrap();
    let max = 5;
    for i in 0..=max {
        for ext in ["pdf", "txt"] {
            let name = format!("{i}.{ext}");
            store
                .upsert(root, name.as_bytes(), false, 1, i as i64, generation)
                .unwrap();
        }
    }

    let counts = |query, stop_after| {
        let mut visits = 0;
        let read = store
            .newest(&parse(query).filters, max, &mut |_| {
                visits += 1;
                Ok(Some(visits) != stop_after)
            })
            .unwrap();
        (read, visits)
    };
    assert_eq!(counts("ext:pdf", None), (max, max));
    assert_eq!(counts("ext:pdf;txt", None), (max, max - 1));
    assert_eq!(counts("ext:pdf", Some(2)), (2, 2));
    assert_eq!(counts("ext:pdf;txt", Some(2)), (3, 2));
}

#[test]
fn paged_name_search_checks_keep_once_per_entry() {
    let store = Store::open_in_memory_with(filter_table()).unwrap();
    let generation = store.begin_crawl().unwrap();
    let home = Path::new("/index");
    let root = store.upsert_root(home, generation).unwrap();
    let mut calls = HashMap::new();
    // Two full pages of 2,000 newer prefix matches before the only accepted entry.
    store.begin().unwrap();
    for i in 0..=4000 {
        let name = format!("a{i}");
        store
            .upsert(root, name.as_bytes(), false, 1, i, generation)
            .unwrap();
        calls.insert(home.join(name), Cell::new(0));
    }
    store.commit().unwrap();

    let oldest = home.join("a0");
    let hits = search(&store, "a", 1, &|path| {
        let count = &calls[path];
        count.set(count.get() + 1);
        path == oldest
    })
    .unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].path, oldest);
    for (path, count) in calls {
        assert_eq!(count.get(), 1, "keep calls for {}", path.display());
    }
}

#[test]
fn folder_rename_during_keep_is_visible_only_to_the_next_search() {
    let temp = TempDir::new();
    let db = temp.path("index.db");
    let writer = Store::open_with(&db, filter_table()).unwrap();
    let generation = writer.begin_crawl().unwrap();
    let root = writer.upsert_root(Path::new("/index"), generation).unwrap();
    let tax = writer.upsert(root, b"Tax", true, 0, 0, generation).unwrap();
    let archive = writer
        .upsert(root, b"Tax Archive", true, 0, 0, generation)
        .unwrap();
    // Resolve the newer hit first, before the reader has cached the path of Tax.
    writer.upsert(archive, b"a1", false, 1, 2, generation).unwrap();
    writer.upsert(tax, b"a2", false, 1, 1, generation).unwrap();
    let reader = Store::open_beside_writer(&db).unwrap();
    let renamed = Cell::new(false);
    let hits = search(&reader, "a in:Tax", 2, &|_| {
        if !renamed.replace(true) {
            writer.move_row(tax, root, b"Music", generation).unwrap();
        }
        true
    })
    .unwrap();
    let paths: Vec<_> = hits.iter().map(|h| h.path.as_path()).collect();
    assert_eq!(
        paths,
        [Path::new("/index/Tax Archive/a1"), Path::new("/index/Tax/a2")]
    );
    let hits = search(&reader, "a in:Music", 2, &|_| true).unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0].path, Path::new("/index/Music/a2"));
}
