//! texts_bulk.rs
//!
//! Deleting much text at once from the index of documents' texts: in bulk, which writes far less,
//! and with nothing of it left in the file afterwards, also after a stop at any point.
//!
//! Author: Kayyleb
//! Created: 2026-12-27
//! License: GPL-3.0-or-later

mod common;

use std::fs;
use std::path::PathBuf;

use common::TempDir;
use rusqlite::Connection;
use vesper_search::content::{Due, Identity};
use vesper_search::store::{Cleaning, Store};

const NOW: i64 = 1_800_000_000;
const DOCS: i64 = 400;

/// 400 documents of 10 KB. The words of the even ones begin with `qz`; those of the others, with
/// `k`. All have words in common, as texts do.
struct Index {
    t: TempDir,
    store: Option<Store>,
}

impl Index {
    fn new() -> Index {
        Index::with(DOCS, 5000)
    }

    /// `docs` of them, with `words` different words of each kind.
    fn with(docs: i64, words: u64) -> Index {
        let t = TempDir::new();
        let s = Store::open(&t.path("index.sqlite")).unwrap();
        s.attach_content(&t.path("content.sqlite")).unwrap();
        let index = Index { t, store: Some(s) };
        Connection::open(index.t.path("index.sqlite"))
            .unwrap()
            .execute_batch(&format!(
                "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {DOCS})
                 INSERT INTO entries(id, parent, raw, lname, is_dir, size, mtime, gen, ext, kinds, initials)
                 SELECT i, 999999, CAST('f' || i AS BLOB), 'f' || i, 0, 0, 0, 0, '', 0, '' FROM n"
            ))
            .unwrap();
        let mut n = 7u64;
        let mut next = |below: u64| {
            n = n
                .wrapping_mul(6_364_136_223_846_793_005)
                .wrapping_add(1_442_695_040_888_963_407);
            (n >> 33) % below
        };
        let s = index.store();
        s.begin().unwrap();
        for i in 1..=docs {
            let start = if i % 2 == 0 { "qz" } else { "k" };
            let own = if i % 2 == 0 { "gone" } else { "number" };
            let mut text = format!("{start}{own}{i} ");
            while text.len() < 10_000 {
                // One of 5,000 words.
                text.push_str(&format!("{start}{:x} common{} ", next(words) * 7_919, next(50)));
            }
            s.put_text(i, &Identity::default(), "text", 1, &text).unwrap();
        }
        s.commit().unwrap();
        assert!(s.checkpoint().unwrap());
        index
    }

    fn store(&self) -> &Store {
        self.store.as_ref().unwrap()
    }

    fn content(&self) -> PathBuf {
        self.t.path("content.sqlite")
    }

    /// As after a crash or a stop.
    fn again(&mut self) {
        drop(self.store.take());
        let s = Store::open(&self.t.path("index.sqlite")).unwrap();
        s.attach_content(&self.content()).unwrap();
        self.store = Some(s);
    }

    /// Lets go of the texts of the documents that `which` says, as when their files are deleted.
    fn let_go(&self, which: &str) {
        Connection::open(self.content())
            .unwrap()
            .execute(&format!("UPDATE docs SET entry = NULL WHERE {which}"), [])
            .unwrap();
    }

    /// Deletes what is owed; in how many portions.
    fn delete(&self) -> usize {
        let mut n = 0;
        while self.store().owes_texts() {
            self.store().checkpoint().unwrap();
            n += 1;
        }
        n
    }

    /// `key` in `meta`, 0 if it isn't there.
    fn meta(&self, key: &str) -> i64 {
        Connection::open(self.content())
            .unwrap()
            .query_row(
                "SELECT coalesce(max(value), 0) FROM meta WHERE key = ?1",
                [key],
                |r| r.get(0),
            )
            .unwrap()
    }

    fn secure(&self) -> bool {
        Connection::open(self.content())
            .unwrap()
            .query_row("SELECT v FROM texts_config WHERE k = 'secure-delete'", [], |r| {
                r.get(0)
            })
            .unwrap()
    }

    /// Cleans until none is wanted at once; in how many steps.
    fn clean(&self) -> usize {
        let mut steps = 0;
        while self.store().texts_due(NOW).unwrap() == Due::Now {
            self.store().clean_texts(16, NOW).unwrap();
            steps += 1;
            assert!(steps < 10_000);
        }
        assert!(self.store().checkpoint().unwrap());
        steps
    }

    /// How often a word of the deleted texts is in the file or its WAL. FTS5 leaves out what a word
    /// has in common with the one before it, here `qz`.
    fn left(&self) -> usize {
        let mut wal = self.content().into_os_string();
        wal.push("-wal");
        [self.content(), wal.into()]
            .iter()
            .map(|p| fs::read(p).unwrap_or_default())
            .map(|b| b.windows(4).filter(|w| *w == b"gone").count())
            .sum()
    }

    fn sound(&self) {
        self.store().check_content().unwrap();
        let c = Connection::open(self.content()).unwrap();
        c.execute("INSERT INTO texts(texts) VALUES ('integrity-check')", [])
            .unwrap();
        assert!(self.secure());
        let keys: i64 = c
            .query_row(
                "SELECT count(*) FROM texts_idx WHERE instr(term, CAST('qz' AS BLOB)) > 0",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(keys, 0);
    }

    /// How many texts have `word`, as FTS5 says.
    fn found(&self, word: &str) -> i64 {
        Connection::open(self.content())
            .unwrap()
            .query_row("SELECT count(*) FROM texts WHERE texts MATCH ?1", [word], |r| {
                r.get(0)
            })
            .unwrap()
    }
}

#[test]
fn much_text_is_deleted_in_bulk_and_nothing_of_it_is_left() {
    let index = Index::new();
    assert_eq!((index.found("qzgone2"), index.found("knumber1")), (1, 1));
    assert!(index.left() > 0);
    index.let_go("entry % 2 = 0");
    // 2 MB, of which 64 KB at a time would take more than 30.
    let portions = index.delete();
    assert!((2..10).contains(&portions), "{portions}");
    assert!(index.secure(), "again, for what is deleted from now on");
    assert_eq!((index.found("qzgone2"), index.found("common1")), (0, 200));
    assert!(index.clean() > 1);
    assert_eq!(index.left(), 0);
    index.sound();
    assert_eq!(index.meta("bulk"), 0);
    assert_eq!((index.found("qzgone2"), index.found("knumber1")), (0, 1));
}

/// A few are taken out of their pages at once, which writes less than a clean-up.
#[test]
fn little_text_isnt() {
    let index = Index::new();
    index.let_go("entry <= 180 AND entry % 2 = 0");
    assert!(index.delete() > 10);
    assert_eq!(index.meta("bulk"), 0);
    assert_eq!(index.store().texts_due(NOW).unwrap(), Due::Idle);
    assert!(
        !index
            .t
            .path("content.sqlite-wal")
            .metadata()
            .is_ok_and(|m| m.len() > 0)
    );
    let bytes = fs::read(index.content()).unwrap();
    assert!(!bytes.windows(8).any(|w| w == b"qzgone2 "));
}

/// It goes on where it was: while texts are deleted, before the clean-up and in it.
#[test]
fn a_stop_at_any_point_leaves_nothing_behind() {
    for point in 0..4 {
        let mut index = Index::new();
        index.let_go("entry % 2 = 0");
        match point {
            0 => {
                assert!(!index.store().checkpoint().unwrap());
                assert!(!index.secure());
            }
            // The last portion, but not yet its end.
            1 => {
                index.delete();
                let c = Connection::open(index.content()).unwrap();
                c.execute_batch(
                    "UPDATE meta SET value = 1 WHERE key = 'bulk';
                     INSERT INTO texts(texts, rank) VALUES ('secure-delete', 0)",
                )
                .unwrap();
            }
            2 => {
                index.delete();
            }
            _ => {
                index.delete();
                assert_eq!(index.store().clean_texts(1, NOW).unwrap(), Cleaning::More);
            }
        }
        index.again();
        // As after each start.
        index.delete();
        index.store().checkpoint().unwrap();
        assert_eq!(index.store().texts_due(NOW).unwrap(), Due::Now, "{point}");
        index.clean();
        assert_eq!(index.left(), 0, "{point}");
        index.sound();
        assert_eq!(index.found("knumber1"), 1);
    }
}

/// The last portion is gone, but the end of it failed (a full disk), and a clean-up comes first.
#[test]
fn a_clean_up_before_the_end_of_a_bulk_delete_doesnt_end_it() {
    let index = Index::new();
    index.let_go("entry % 2 = 0");
    index.delete();
    let c = Connection::open(index.content()).unwrap();
    c.execute_batch(
        "UPDATE meta SET value = 1 WHERE key = 'bulk';
         INSERT INTO texts(texts, rank) VALUES ('secure-delete', 0)",
    )
    .unwrap();
    while index.store().clean_texts(64, NOW).unwrap() == Cleaning::More {}
    assert!(!index.secure());
    index.store().checkpoint().unwrap();
    assert!(index.secure());
    assert_eq!(index.store().texts_due(NOW).unwrap(), Due::Now);
    index.clean();
    assert_eq!((index.left(), index.meta("bulk")), (0, 0));
    index.sound();
}

/// A large text brings FTS5's older segments down to its own level. Merged from there, below
/// levels that are empty, they keep the notes of what was deleted, words and all.
fn after_a_large_text() -> Index {
    let index = Index::with(120, 40);
    index.store().delete_text(1).unwrap();
    assert!(index.store().checkpoint().unwrap());
    index.store().clean_texts_soon().unwrap();
    index.clean();
    let mut large = String::new();
    for i in 0..110_000u64 {
        large.push_str(&format!("w{:x} ", i * 7_919));
    }
    index
        .store()
        .put_text(DOCS, &Identity::default(), "text", 1, &large)
        .unwrap();
    assert!(index.store().checkpoint().unwrap());
    index.let_go(&format!("entry != {DOCS} AND entry IS NOT NULL"));
    index.delete();
    index
}

#[test]
fn nothing_is_left_when_a_large_text_has_come_just_before() {
    let index = after_a_large_text();
    index.clean();
    assert_eq!(index.left(), 0);
    index.sound();
    assert_eq!(index.meta("bulk"), 0);
    assert_eq!(index.found("w1eef"), 1);

    // The last of the tries: what it leaves is the weekly clean-up's.
    let index = after_a_large_text();
    Connection::open(index.content())
        .unwrap()
        .execute("UPDATE meta SET value = 5 WHERE key = 'bulk'", [])
        .unwrap();
    index.clean();
    assert!(index.left() > 0);
    let due = |days: i64| index.store().texts_due(NOW + days * 24 * 3600).unwrap();
    assert_eq!((due(1), due(8)), (Due::No, Due::Idle));
}

/// A clean-up that was under way may have passed the words already: another follows.
#[test]
fn bulk_during_a_clean_up_has_another_one_follow() {
    for soon in [false, true] {
        let index = Index::new();
        index.store().delete_text(1).unwrap();
        if soon {
            index.store().clean_texts_soon().unwrap();
        }
        assert_eq!(index.store().clean_texts(1, NOW).unwrap(), Cleaning::More);
        index.let_go("entry % 2 = 0");
        index.delete();
        index.clean();
        assert_eq!(index.left(), 0);
        index.sound();
        assert_eq!(index.meta("bulk"), 0);
    }
}

/// Nor is one enough that begins while texts are still being deleted.
#[test]
fn a_clean_up_that_begins_too_early_has_another_one_follow() {
    let index = Index::new();
    index.let_go("entry % 2 = 0");
    assert!(!index.store().checkpoint().unwrap());
    assert_eq!(index.store().clean_texts(1, NOW).unwrap(), Cleaning::More);
    index.delete();
    index.clean();
    assert_eq!(index.left(), 0);
    index.sound();
}

/// One that ends at its cap is followed by another, but not for ever.
#[test]
fn a_clean_up_that_was_cut_short_is_tried_again() {
    let index = Index::new();
    index.let_go("entry % 2 = 0");
    index.delete();
    let c = Connection::open(index.content()).unwrap();
    let cut = || {
        assert_eq!(index.store().texts_due(NOW).unwrap(), Due::Now);
        assert_eq!(index.store().clean_texts(1, NOW).unwrap(), Cleaning::More);
        c.execute("UPDATE meta SET value = 1 WHERE key = 'work'", [])
            .unwrap();
        assert_eq!(index.store().clean_texts(1, NOW).unwrap(), Cleaning::Owed);
    };
    cut();
    assert!(index.meta("bulk") > 0);
    for _ in 0..3 {
        cut();
    }
    assert_eq!(
        index.store().texts_due(NOW + 1).unwrap(),
        Due::No,
        "it has to end"
    );
    // Next week, then.
    assert_eq!(index.store().texts_due(NOW + 8 * 24 * 3600).unwrap(), Due::Idle);

    let index = Index::new();
    index.let_go("entry % 2 = 0");
    index.delete();
    let c = Connection::open(index.content()).unwrap();
    assert_eq!(index.store().clean_texts(1, NOW).unwrap(), Cleaning::More);
    c.execute("UPDATE meta SET value = 1 WHERE key = 'work'", [])
        .unwrap();
    assert_eq!(index.store().clean_texts(1, NOW).unwrap(), Cleaning::Owed);
    index.clean();
    assert_eq!(index.left(), 0);
    index.sound();
}
