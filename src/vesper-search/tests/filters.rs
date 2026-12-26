//! filters.rs
//!
//! Searching with filters: with name text, alone, `in:`, the bound on rows read, and the
//! query plans behind them.
//!
//! Author: Kayyleb
//! Created: 2026-12-16
//! License: GPL-3.0-or-later

mod common;

use std::path::{Path, PathBuf};

use common::{TempDir, crawl_root, filter_table, set_mtime};
use vesper_search::query::parse;
use vesper_search::search::{FILTER_ROWS, Hit, search};
use vesper_search::store::{Lookup, Store};

/// A home folder of `entries` (a name ending in `/` is a folder), each with the given
/// mtime, crawled into an in-memory index with the fixed filter table.
struct Tree {
    _t: TempDir,
    home: PathBuf,
    store: Store,
}

fn tree(entries: &[(&str, u64)]) -> Tree {
    let t = TempDir::new();
    let home = t.dir("home");
    for (rel, _) in entries {
        match rel.strip_suffix('/') {
            Some(dir) => t.dir(&format!("home/{dir}")),
            None => t.file(&format!("home/{rel}")),
        };
    }
    // Deepest first, so a folder's time isn't changed by setting its children's.
    let mut by_depth: Vec<_> = entries.to_vec();
    by_depth.sort_by_key(|(rel, _)| std::cmp::Reverse(rel.trim_end_matches('/').matches('/').count()));
    for (rel, mtime) in by_depth {
        set_mtime(&home.join(rel.trim_end_matches('/')), mtime);
    }
    let store = Store::open_in_memory_with(filter_table()).unwrap();
    crawl_root(&store, &home);
    Tree { _t: t, home, store }
}

impl Tree {
    fn hits(&self, q: &str, limit: usize, keep: &dyn Fn(&Path) -> bool) -> Vec<(String, u8)> {
        search(&self.store, q, limit, keep)
            .unwrap()
            .iter()
            .map(|h| (self.rel(h), h.tier))
            .collect()
    }

    fn rel(&self, h: &Hit) -> String {
        h.path
            .strip_prefix(&self.home)
            .unwrap()
            .to_string_lossy()
            .into_owned()
    }

    /// The results' paths, in order.
    fn find(&self, q: &str) -> Vec<String> {
        self.hits(q, 50, &|_| true).into_iter().map(|(p, _)| p).collect()
    }

    /// The results' paths, sorted, for checks that don't depend on order.
    fn set(&self, q: &str) -> Vec<String> {
        let mut v = self.find(q);
        v.sort();
        v
    }

    fn id(&self, rel: &str) -> i64 {
        self.store.find(&self.home.join(rel)).unwrap().unwrap()
    }
}

fn all(_: &Path) -> bool {
    true
}

fn named(v: &[(&str, u8)]) -> Vec<(String, u8)> {
    v.iter().map(|(p, t)| (p.to_string(), *t)).collect()
}

fn report_tree() -> Tree {
    tree(&[
        ("report.pdf", 10),
        ("report.png", 20),
        ("reports/", 30),
        ("annual-report.odp", 40),
        ("unreported.pdf", 50),
        ("notes.txt", 60),
        ("invoice.pdf", 5),
        ("invoice.png", 6),
        ("invoce.png", 7),
    ])
}

#[test]
fn each_filter_narrows_the_name_matches_and_keeps_their_tiers() {
    let t = report_tree();
    let q = |q: &str| t.hits(q, 50, &all);
    assert_eq!(
        q("report"),
        named(&[
            ("report.png", 0),
            ("report.pdf", 0),
            ("reports", 0),
            ("annual-report.odp", 1),
            ("unreported.pdf", 3),
        ])
    );
    assert_eq!(
        q("report ext:pdf"),
        named(&[("report.pdf", 0), ("unreported.pdf", 3)])
    );
    assert_eq!(
        q("report type:document"),
        named(&[("report.pdf", 0), ("annual-report.odp", 1), ("unreported.pdf", 3)])
    );
    assert_eq!(q("report type:image"), named(&[("report.png", 0)]));
    assert_eq!(q("report folder:"), named(&[("reports", 0)]));
    assert_eq!(
        q("report file:"),
        named(&[
            ("report.png", 0),
            ("report.pdf", 0),
            ("annual-report.odp", 1),
            ("unreported.pdf", 3),
        ])
    );
    assert_eq!(
        q("file: report EXT:ODP;pdf"),
        named(&[("report.pdf", 0), ("annual-report.odp", 1), ("unreported.pdf", 3)])
    );
    assert!(q("report ext:txt").is_empty());
    // An invalid filter is name text, which matches nothing here.
    assert!(q("report type:foo").is_empty());
}

#[test]
fn the_typo_fallback_runs_when_filters_drop_every_exact_match() {
    let t = report_tree();
    let q = |q: &str| t.hits(q, 50, &all);
    // "invoce.png" matches exactly but isn't a pdf: the fallback finds the pdf, a typo away.
    assert_eq!(q("invoce ext:pdf"), named(&[("invoice.pdf", 4)]));
    assert_eq!(q("invoce type:document"), named(&[("invoice.pdf", 4)]));
    assert_eq!(q("invoce"), named(&[("invoce.png", 0)]));
    assert_eq!(q("invoce type:image"), named(&[("invoce.png", 0)]));
    assert!(q("invoce folder:").is_empty());
}

#[test]
fn filters_alone_list_matches_newest_first_then_highest_id() {
    let t = tree(&[
        ("a.pdf", 100),
        ("b.png", 300),
        ("c.pdf", 300),
        ("d.txt", 200),
        ("e.png", 50),
        ("f.pdf", 300),
        ("sub/", 400),
        ("sub/g.txt", 250),
        ("h.bin", 500),
    ]);
    // The expected order: mtime, then id, both highest first (three files share 300).
    let order = |names: &[&str]| {
        let mut v: Vec<(i64, i64, String)> = names
            .iter()
            .map(|n| {
                let m = std::fs::metadata(t.home.join(n)).unwrap();
                (std::os::unix::fs::MetadataExt::mtime(&m), t.id(n), n.to_string())
            })
            .collect();
        v.sort_by_key(|a| std::cmp::Reverse((a.0, a.1)));
        v.into_iter().map(|(.., n)| n).collect::<Vec<_>>()
    };
    let want = order(&["a.pdf", "b.png", "c.pdf", "d.txt", "e.png", "f.pdf", "sub/g.txt"]);
    let mut ties = want[..3].to_vec();
    ties.sort();
    assert_eq!(
        ties,
        ["b.png", "c.pdf", "f.pdf"],
        "the newest three share an mtime"
    );
    assert_eq!(t.find("ext:pdf;png;txt"), want);
    // The order doesn't depend on the order of the values.
    assert_eq!(t.find("ext:txt;png;pdf"), want);
    assert_eq!(t.find("ext:pdf"), order(&["a.pdf", "c.pdf", "f.pdf"]));
    assert_eq!(
        t.find("type:image;text"),
        order(&["b.png", "d.txt", "e.png", "sub/g.txt"])
    );
    assert_eq!(
        t.find("file:"),
        order(&[
            "a.pdf",
            "b.png",
            "c.pdf",
            "d.txt",
            "e.png",
            "f.pdf",
            "sub/g.txt",
            "h.bin"
        ])
    );
    // Folders: never the root.
    assert_eq!(t.find("folder:"), ["sub"]);
    // At most `limit`, all tier 0.
    let hits = t.hits("ext:pdf;png;txt", 3, &all);
    assert_eq!(hits.iter().map(|(p, _)| p.clone()).collect::<Vec<_>>(), want[..3]);
    assert!(hits.iter().all(|&(_, tier)| tier == 0));
    // Trailing spaces and tabs after the filters change nothing.
    assert_eq!(t.find(" ext:pdf;png;txt \t "), want);
}

#[test]
fn an_entry_with_several_asked_kinds_is_listed_once() {
    let t = tree(&[("notes.txt", 3), ("slides.odp", 2), ("pic.png", 1)]);
    // notes is a document and text, slides a document and a presentation.
    assert_eq!(
        t.find("type:document;text;presentation"),
        ["notes.txt", "slides.odp"]
    );
    assert_eq!(t.find("type:presentation;document"), ["notes.txt", "slides.odp"]);
    // The store gives each once per kind asked for; the search drops the repeats.
    let f = parse("type:document;text;presentation").filters;
    let mut ids = Vec::new();
    let read = t
        .store
        .newest(&f, 100, &mut |c| {
            ids.push(c.id);
            Ok(true)
        })
        .unwrap();
    assert_eq!(read, 4);
    assert_eq!(ids.len(), 4);
    ids.sort();
    ids.dedup();
    assert_eq!(ids.len(), 2);
}

#[test]
fn rejections_by_keep_are_skipped_without_ending_the_list() {
    let t = tree(&[
        ("p1.pdf", 1),
        ("p2.pdf", 2),
        ("p3.pdf", 3),
        ("p4.pdf", 4),
        ("p5.pdf", 5),
        ("p6.pdf", 6),
    ]);
    let newest_three = |p: &Path| !["p4.pdf", "p5.pdf", "p6.pdf"].iter().any(|n| p.ends_with(n));
    let got: Vec<String> = t
        .hits("ext:pdf", 2, &newest_three)
        .into_iter()
        .map(|(p, _)| p)
        .collect();
    assert_eq!(got, ["p3.pdf", "p2.pdf"]);
    let only_oldest = |p: &Path| p.ends_with("p1.pdf");
    assert_eq!(t.hits("file:", 20, &only_oldest), named(&[("p1.pdf", 0)]));
}

#[test]
fn contradictory_filters_find_nothing() {
    let t = report_tree();
    for q in [
        "folder: ext:pdf",
        "file: folder:",
        "folder: file:",
        "folder: type:image",
        "report file: folder:",
        "report folder: ext:pdf",
        "folder: report type:document",
    ] {
        assert!(t.find(q).is_empty(), "{q}");
    }
}

fn tax_tree() -> Tree {
    tree(&[
        ("Tax Returns/", 10),
        ("Tax Returns/2024/", 11),
        ("Tax Returns/2024/return.pdf", 12),
        ("Tax Returns/notes.txt", 13),
        ("archive/", 20),
        ("archive/old tax/", 21),
        ("archive/old tax/Tax Returns/", 22),
        ("archive/old tax/Tax Returns/x.pdf", 23),
        ("return.pdf", 30),
        ("Taxi/", 40),
        ("Taxi/ride.pdf", 41),
        ("zq.pdf", 50),
        ("report.pdf", 60),
    ])
}

#[test]
fn in_keeps_items_with_a_matching_folder_above_them() {
    let t = tax_tree();
    // Long text (3 characters or more), quoted words; nested matches give each item once.
    assert_eq!(
        t.find("in:\"tax returns\" ext:pdf"),
        ["archive/old tax/Tax Returns/x.pdf", "Tax Returns/2024/return.pdf"]
    );
    assert_eq!(
        t.find("in:TAX ext:pdf"),
        [
            "Taxi/ride.pdf",
            "archive/old tax/Tax Returns/x.pdf",
            "Tax Returns/2024/return.pdf"
        ]
    );
    // Short text (1 or 2 characters).
    assert_eq!(t.find("in:20 ext:pdf"), ["Tax Returns/2024/return.pdf"]);
    assert_eq!(
        t.set("in:x file:"),
        [
            "Tax Returns/2024/return.pdf",
            "Tax Returns/notes.txt",
            "Taxi/ride.pdf",
            "archive/old tax/Tax Returns/x.pdf",
        ]
    );
    // Several values: any of them.
    assert_eq!(
        t.set("in:2024 in:taxi ext:pdf"),
        ["Tax Returns/2024/return.pdf", "Taxi/ride.pdf"]
    );
    // With name text, and with a quote still open.
    assert_eq!(
        t.find("return in:\"tax returns\""),
        ["Tax Returns/2024/return.pdf"]
    );
    assert_eq!(t.find("return in:\"Tax Ret"), ["Tax Returns/2024/return.pdf"]);
    // Without in:, the other return.pdf and the folders match too.
    assert_eq!(
        t.find("return"),
        [
            "return.pdf",
            "Tax Returns/2024/return.pdf",
            "archive/old tax/Tax Returns",
            "Tax Returns"
        ]
    );
}

#[test]
fn the_root_is_a_folder_above_everything() {
    let t = tax_tree();
    let pdfs = [
        "Tax Returns/2024/return.pdf",
        "Taxi/ride.pdf",
        "archive/old tax/Tax Returns/x.pdf",
        "report.pdf",
        "return.pdf",
        "zq.pdf",
    ];
    assert_eq!(t.set("in:hom ext:pdf"), pdfs);
    assert_eq!(t.set("in:ho ext:pdf"), pdfs);
    assert_eq!(
        t.set("in:\"home\" r ext:pdf"),
        [
            "Tax Returns/2024/return.pdf",
            "Taxi/ride.pdf",
            "report.pdf",
            "return.pdf"
        ]
    );
}

#[test]
fn a_folder_is_not_kept_for_its_own_name() {
    let t = tax_tree();
    // Only folders with a matching folder above: not "Tax Returns", "Taxi" or
    // "archive/old tax" themselves.
    assert_eq!(
        t.set("in:tax folder:"),
        ["Tax Returns/2024", "archive/old tax/Tax Returns"]
    );
    assert_eq!(
        t.set("in:ta folder:"),
        ["Tax Returns/2024", "archive/old tax/Tax Returns"]
    );
    assert_eq!(t.find("taxi in:taxi"), Vec::<String>::new());
}

#[test]
fn in_naming_no_folder_or_standing_alone_shows_nothing() {
    let t = tax_tree();
    for q in [
        "in:tax",
        "in:tax in:2024",
        "in:\"tax returns\"",
        "in:nowhere ext:pdf",
        "in:nowhere folder:",
        "return in:nowhere",
        "return in:nowhere ext:pdf",
        // Files aren't folders, whatever their names: long and short text.
        "in:report ext:pdf",
        "in:zq ext:pdf",
        "in:zq file:",
    ] {
        assert!(t.find(q).is_empty(), "{q}: {:?}", t.find(q));
    }
}

/// An index of `newer` pdfs in `other/` (mtimes 10 and up) and one older pdf in `keep/`.
fn bound_store(newer: usize) -> Store {
    let s = Store::open_in_memory_with(filter_table()).unwrap();
    let g = s.begin_crawl().unwrap();
    let root = s.upsert_root(Path::new("/r"), g).unwrap();
    let keep = s.upsert(root, b"keep", true, 0, 1, g).unwrap();
    let other = s.upsert(root, b"other", true, 0, 1, g).unwrap();
    s.upsert(keep, b"old.pdf", false, 1, 0, g).unwrap();
    s.begin().unwrap();
    for i in 0..newer {
        s.upsert(other, format!("{i}.pdf").as_bytes(), false, 1, 10 + i as i64, g)
            .unwrap();
    }
    s.commit().unwrap();
    s
}

fn names(s: &Store, q: &str) -> Vec<String> {
    search(s, q, 20, &all)
        .unwrap()
        .iter()
        .map(|h| h.path.to_string_lossy().into_owned())
        .collect()
}

#[test]
fn filters_alone_read_at_most_twenty_thousand_rows() {
    assert_eq!(FILTER_ROWS, 20_000);
    let pdfs = parse("ext:pdf").filters;
    // 20,000 newer matches: the old one would be row 20,001.
    let s = bound_store(FILTER_ROWS);
    assert!(names(&s, "ext:pdf in:keep").is_empty());
    let read = s.newest(&pdfs, FILTER_ROWS, &mut |_| Ok(true)).unwrap();
    assert_eq!(read, FILTER_ROWS);
    // With name text, the candidate pages find it.
    assert_eq!(names(&s, "old ext:pdf in:keep"), ["/r/keep/old.pdf"]);
    // 19,999 newer: it is the 20,000th row read.
    let s = bound_store(FILTER_ROWS - 1);
    assert_eq!(names(&s, "ext:pdf in:keep"), ["/r/keep/old.pdf"]);
    assert_eq!(names(&s, "type:document in:keep"), ["/r/keep/old.pdf"]);
    assert_eq!(names(&s, "file: in:keep"), ["/r/keep/old.pdf"]);
    // Every row when the bound is higher; fewer when visit stops it.
    let read = s.newest(&pdfs, FILTER_ROWS + 5, &mut |_| Ok(true)).unwrap();
    assert_eq!(read, FILTER_ROWS);
    let mut seen = 0;
    let read = s
        .newest(&pdfs, FILTER_ROWS, &mut |_| {
            seen += 1;
            Ok(seen < 7)
        })
        .unwrap();
    assert_eq!((read, seen), (7, 7));
    // An absent value reads nothing.
    let none = parse("ext:zzz").filters;
    assert_eq!(s.newest(&none, FILTER_ROWS, &mut |_| Ok(true)).unwrap(), 0);
}

fn plan(s: &Store, lookup: Lookup, q: &str) -> Vec<String> {
    s.query_plan(lookup, &parse(q).filters).unwrap()
}

/// No step reads a whole table (a virtual table's scan is its own index lookup).
fn no_full_scan(plan: &[String], q: &str) {
    for line in plan {
        assert!(
            !line.starts_with("SCAN") || line.contains("VIRTUAL TABLE"),
            "{q}: {plan:?}"
        );
    }
}

#[test]
fn filter_only_queries_read_their_index_in_order() {
    let t = report_tree();
    for (q, index) in [
        ("ext:pdf", "USING INDEX entries_ext (ext=?)"),
        ("ext:pdf;png;txt", "USING INDEX entries_ext (ext=?)"),
        ("ext:pdf type:image folder:", "USING INDEX entries_ext (ext=?)"),
        ("file:", "USING INDEX entries_dir (is_dir=?)"),
        ("folder:", "USING INDEX entries_dir (is_dir=?)"),
        ("folder: in:x", "USING INDEX entries_dir (is_dir=?)"),
    ] {
        let p = plan(&t.store, Lookup::Newest, q);
        assert!(p.iter().any(|l| l.contains(index)), "{q}: {p:?}");
        assert!(!p.iter().any(|l| l.contains("TEMP B-TREE")), "{q}: {p:?}");
        no_full_scan(&p, q);
    }
    for q in ["type:image", "type:document", "type:image;audio file:"] {
        let p = plan(&t.store, Lookup::Newest, q);
        assert!(
            p[0].contains("k USING PRIMARY KEY (kind=?)"),
            "{q}: entry_kinds first: {p:?}"
        );
        assert!(
            p.iter().any(|l| l.contains("e USING INTEGER PRIMARY KEY")),
            "{q}: {p:?}"
        );
        assert!(!p.iter().any(|l| l.contains("TEMP B-TREE")), "{q}: {p:?}");
        no_full_scan(&p, q);
    }
}

#[test]
fn filters_never_drive_the_name_lookups() {
    let t = report_tree();
    for q in [
        "ext:pdf",
        "ext:pdf;odp",
        "type:image",
        "file:",
        "folder:",
        "ext:pdf type:document file:",
    ] {
        let p = plan(&t.store, Lookup::Prefix, q);
        assert!(p.iter().any(|l| l.contains("entries_lname")), "{q}: {p:?}");
        assert!(
            !p.iter()
                .any(|l| l.contains("entries_ext") || l.contains("entries_dir")),
            "{q}: {p:?}"
        );
        no_full_scan(&p, q);
        for lookup in [Lookup::Substring, Lookup::Trigrams] {
            let p = plan(&t.store, lookup, q);
            assert!(
                p.iter().any(|l| l.contains("VIRTUAL TABLE")),
                "{lookup:?} {q}: {p:?}"
            );
            assert!(
                !p.iter()
                    .any(|l| l.contains("entries_ext") || l.contains("entries_dir")),
                "{lookup:?} {q}: {p:?}"
            );
            no_full_scan(&p, q);
        }
    }
}

#[test]
fn opened_candidates_obey_filters_and_visibility() {
    let t = tree(&[
        ("Work/report.pdf", 1),
        ("Work/report.png", 2),
        ("Work/reports/", 3),
        ("Other/report.pdf", 4),
    ]);
    let now = vesper_search::store::unix_now();
    for path in [
        "Work/report.pdf",
        "Work/report.png",
        "Work/reports",
        "Other/report.pdf",
    ] {
        t.store.record_open(t.id(path), now).unwrap();
    }
    assert_eq!(t.find("report ext:pdf"), ["Other/report.pdf", "Work/report.pdf"]);
    assert_eq!(t.find("report type:image"), ["Work/report.png"]);
    assert_eq!(t.find("report folder:"), ["Work/reports"]);
    assert_eq!(
        t.find("report file:"),
        ["Other/report.pdf", "Work/report.png", "Work/report.pdf"]
    );
    assert_eq!(
        t.find("report in:Work"),
        ["Work/report.png", "Work/report.pdf", "Work/reports"]
    );
    assert_eq!(
        t.hits("report ext:pdf", 10, &|p| !p.ends_with("Other/report.pdf")),
        named(&[("Work/report.pdf", 0)])
    );
}

#[test]
fn filter_only_queries_ignore_open_scores() {
    let t = tree(&[("report-new.pdf", 10), ("report-old.pdf", 1)]);
    t.store
        .record_open(t.id("report-old.pdf"), vesper_search::store::unix_now())
        .unwrap();
    assert_eq!(t.find("report ext:pdf"), ["report-old.pdf", "report-new.pdf"]);
    for q in ["ext:pdf", "type:document", "file:"] {
        assert_eq!(t.find(q), ["report-new.pdf", "report-old.pdf"], "{q}");
    }
}
