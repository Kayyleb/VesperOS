// Written by Codex, reviewed by Claude.

mod common;

use common::TempDir;
use std::path::Path;
use vesper_search::query::parse;
use vesper_search::search::search;
use vesper_search::store::{Lookup, Store};

struct Index {
    store: Store,
    root: i64,
    generation: i64,
}

impl Index {
    fn new(t: &TempDir) -> Self {
        let store = Store::open_in_memory().unwrap();
        let generation = store.begin_crawl().unwrap();
        let root = store.upsert_root(&t.path("home"), generation).unwrap();
        Self {
            store,
            root,
            generation,
        }
    }

    fn put(&self, parent: i64, name: &str, dir: bool, mtime: i64) -> i64 {
        self.store
            .upsert(parent, name.as_bytes(), dir, 1, mtime, self.generation)
            .unwrap()
    }

    fn file(&self, name: &str, mtime: i64) -> i64 {
        self.put(self.root, name, false, mtime)
    }

    fn hits(&self, q: &str, limit: usize, keep: &dyn Fn(&Path) -> bool) -> Vec<(i64, u8)> {
        search(&self.store, q, limit, keep)
            .unwrap()
            .into_iter()
            .map(|h| (h.id, h.tier))
            .collect()
    }

    fn all(&self, q: &str) -> Vec<(i64, u8)> {
        self.hits(q, 20, &|_| true)
    }
}

#[test]
fn initials_match_only_at_the_start_after_query_normalization() {
    let t = TempDir::new();
    let i = Index::new(&t);
    let ir = i.file("invoice-report.pdf", 3);
    let irb = i.file("invoice-report-backup", 2);
    let ir2 = i.file("invoice-report2024.txt", 1);
    i.file("extra-invoice-report.pdf", 4);
    for q in ["ir", "IR", "ir "] {
        assert_eq!(i.all(q), [(ir, 2), (irb, 2), (ir2, 2)], "{q:?}");
    }
    assert_eq!(i.all("ir2"), [(ir2, 2)]);
    for q in ["irp", "i r", "i-r", "i.r", "i_r", "i/r"] {
        assert!(i.all(q).is_empty(), "{q}");
    }
}

#[test]
fn acronym_length_counts_characters_and_includes_two_through_eight() {
    let t = TempDir::new();
    let i = Index::new(&t);
    i.file(".profile", 0);
    assert!(i.all("p").is_empty());
    let long = i.file("Élan-Bay-Cove-Dune-Elm-Fern-Glen-Hill-Isle", 1);
    for q in ["éb", "ébc", "ébcd", "ébcde", "ébcdef", "ébcdefg", "ébcdefgh"] {
        assert_eq!(i.all(q), [(long, 2)], "{q}");
    }
    assert!(i.all("ébcdefghi").is_empty());
}

#[test]
fn digit_unicode_and_folder_initials_are_searchable() {
    let t = TempDir::new();
    let i = Index::new(&t);
    for (name, q) in [
        ("MyTaxReturn2024.ods", "mtr2"),
        ("report2024.pdf", "r2"),
        ("2024-report", "2r"),
        ("IMG_20260301.jpg", "i2"),
        ("Ελληνικά-Αρχεία.txt", "εα"),
        ("Tax-Return.", "tr"),
    ] {
        let id = i.file(name, 1);
        assert_eq!(i.all(q), [(id, 2)], "{name}");
    }
    let folder = i.put(i.root, "My.Folder", true, 1);
    i.file("Misc.folder", 2);
    assert_eq!(i.all("mf"), [(folder, 2)]);
}

#[test]
fn word_start_lookup_requires_three_characters() {
    let t = TempDir::new();
    let i = Index::new(&t);
    let prefix = i.file("RecentEdits.txt", 1);
    let word = i.file("my-report.pdf", 2);
    assert_eq!(i.all("re"), [(prefix, 0)]);
    assert_eq!(i.all("rep"), [(word, 1)]);
}

#[test]
fn overlapping_lookups_keep_the_best_tier_and_rank_ties() {
    let t = TempDir::new();
    let i = Index::new(&t);
    let word_by_initials = i.file("river-event-review", 1);
    assert_eq!(i.all("re"), [(word_by_initials, 1)]);
    let digit = i.file("a1.txt", 1);
    assert_eq!(i.all("a1"), [(digit, 0)]);
    let prefix = i.file("abc.txt", 1);
    let word = i.file("atlas-bay-cove-abc.txt", 2);
    let newest = i.file("atlas-bay-cabc.txt", 5);
    let first = i.file("ax-by-cz", 3);
    let second = i.file("aa-bb-cc", 3);
    let longer = i.file("alpha-beta-cove", 3);
    let inside = i.file("zabc", 10);
    assert_eq!(
        i.all("abc"),
        [
            (prefix, 0),
            (word, 1),
            (newest, 2),
            (first, 2),
            (second, 2),
            (longer, 2),
            (inside, 3)
        ]
    );
}

#[test]
fn filters_narrow_acronym_results() {
    let t = TempDir::new();
    let i = Index::new(&t);
    let work = i.put(i.root, "Work", true, 1);
    let pdf = i.put(work, "invoice-report.pdf", false, 3);
    let folder = i.put(i.root, "Inventory Records", true, 2);
    let txt = i.put(work, "input-record.txt", false, 1);
    assert_eq!(i.all("ir ext:pdf"), [(pdf, 2)]);
    assert_eq!(i.all("ir folder:"), [(folder, 2)]);
    assert_eq!(i.all("ir in:Work"), [(pdf, 2), (txt, 2)]);
}

#[test]
fn only_a_visible_acronym_suppresses_ranked_typos() {
    let t = TempDir::new();
    let i = Index::new(&t);
    let name = "Alpha-Bay-Cove-Dune-Elm-Fern-Glen-Hill";
    let acronym = i.file(name, 1);
    let close = i.file("abcxefgh", 2);
    let farther = i.file("abcxeygh", 3);
    assert_eq!(i.all("abcdefgh"), [(acronym, 2)]);
    assert_eq!(
        i.hits("abcdefgh", 10, &|p| !p.ends_with(name)),
        [(close, 4), (farther, 4)]
    );
}

#[test]
fn paging_returns_the_newest_visible_acronyms() {
    let t = TempDir::new();
    let i = Index::new(&t);
    let mut expected = Vec::new();
    for n in 0..2500 {
        let stem = if n < 400 {
            "invoice-report"
        } else {
            "inventory-record"
        };
        let id = i.file(&format!("{stem}-{n}"), n);
        if (397..400).contains(&n) {
            expected.push((id, 2));
        }
    }
    expected.reverse();
    assert_eq!(
        i.hits("ir", 3, &|p| p
            .file_name()
            .unwrap()
            .to_str()
            .unwrap()
            .starts_with("invoice-")),
        expected
    );
}

#[test]
fn later_acronym_page_promotes_an_existing_substring_hit() {
    let t = TempDir::new();
    let i = Index::new(&t);
    let target = "atlas-bay-cabc";
    let older = i.file(target, 0);
    for n in 1..=2000 {
        i.file(&format!("alpha-beta-cove-{n}"), n);
    }
    // The substring lookup sees the target on page one, the initials lookup on page two.
    assert_eq!(i.hits("abc", 1, &|p| p.ends_with(target)), [(older, 2)]);
}

#[test]
fn acronym_query_plans_search_the_initials_range_with_every_filter() {
    let store = Store::open_in_memory().unwrap();
    for q in [
        "ir",
        "ir ext:pdf",
        "ir folder:",
        "ir file:",
        "ir type:document",
        "ir in:Work",
        "ir ext:pdf type:document file:",
    ] {
        let plan = store.query_plan(Lookup::Acronym, &parse(q).filters).unwrap();
        assert!(
            plan.iter()
                .any(|s| s.contains("SEARCH") && s.contains("entries_initials (initials>? AND initials<?)")),
            "{q}: {plan:?}"
        );
        assert!(
            plan.iter().all(|s| !s.starts_with("SCAN")
                && !["entries_ext", "entries_dir", "entry_kinds"]
                    .iter()
                    .any(|index| s.contains(index))),
            "{q}: {plan:?}"
        );
    }
}

#[test]
fn initials_with_a_word_start_rank_first_on_the_same_page_and_when_paging() {
    let t = TempDir::new();
    let i = Index::new(&t);
    let older = i.file("river-event-review", 0);
    let newer = i.file("river-event", 1);
    let newest = i.file("rising-east", 2);
    let expected = [(older, 1), (newest, 2), (newer, 2)];
    assert_eq!(i.hits("re", 3, &|_| true), expected);

    // Fill the first initials page, leaving only the two newer names visible on it.
    for n in 3..=2000 {
        i.file(&format!("river-event-{n}"), n);
    }
    assert_eq!(
        i.hits("re", 3, &|p| p.ends_with("river-event-review")
            || p.ends_with("river-event")
            || p.ends_with("rising-east")),
        expected
    );
}

#[test]
fn acronym_paging_stops_after_ten_pages() {
    let t = TempDir::new();
    let i = Index::new(&t);
    let beyond = "invoice-report-0";
    let boundary = "invoice-report-1";
    i.file(beyond, 0);
    let last = i.file(boundary, 1);
    for n in 2..=20_000 {
        i.file(&format!("invoice-report-{n}"), n);
    }
    assert_eq!(
        i.hits("ir", 2, &|p| p.ends_with(beyond) || p.ends_with(boundary)),
        [(last, 2)]
    );
}

fn shortest_at_page_boundary(query: &str, stem: &str, shortest: &str, tier: u8) {
    let t = TempDir::new();
    let i = Index::new(&t);
    for n in 0..2000 {
        i.file(&format!("{stem}{n}"), 1);
    }
    let expected = i.file(shortest, 1);
    assert_eq!(i.hits(query, 1, &|_| true), [(expected, tier)]);
}

#[test]
fn tied_initials_page_returns_the_shortest_name() {
    shortest_at_page_boundary("ir", "invoice-report", "i-r9", 2);
}

#[test]
fn tied_name_start_page_returns_the_shortest_name() {
    shortest_at_page_boundary("ir", "iron", "irz", 0);
}

#[test]
fn tied_substring_page_returns_the_shortest_name() {
    shortest_at_page_boundary("abc", "xabcdef", "zabc", 3);
}

#[test]
fn settled_substring_lookup_stops_while_initials_keep_paging() {
    let t = TempDir::new();
    let i = Index::new(&t);
    for n in 1..=2000 {
        i.file(&format!("xabc{n}"), n);
        i.file(&format!("alpha-beta-cove-{n}"), n);
    }
    let initials = i.file("atlas-bay-cove", 0);
    i.file("draft-abc", 0);

    // Page one fills the limit with a substring. Only initials need another page.
    // Reading both would let the older word start outrank the visible initials.
    // This pins the cost bound, and with it a limitation the plan documents (paging
    // is best effort for word starts found by other lookups). If paging ever becomes
    // exact, `draft-abc` (tier 1) wins: replace this test, don't keep it as a goal.
    assert_eq!(
        i.hits("abc", 1, &|p| !p
            .file_name()
            .unwrap()
            .to_str()
            .unwrap()
            .starts_with("alpha-")),
        [(initials, 2)]
    );
}
