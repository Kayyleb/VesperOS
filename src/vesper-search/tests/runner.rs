//! runner.rs
//!
//! What the KRunner runner sends and checks: ids, fields, and the checks before a file
//! is opened.
//!
//! Author: Kayyleb
//! Created: 2026-12-15
//! License: GPL-3.0-or-later

mod common;

use common::TempDir;
use std::ffi::OsStr;
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use vesper_search::crawl::crawl;
use vesper_search::mime::MimeTable;
use vesper_search::rules::Rules;
use vesper_search::runner::{
    self, HIGH, HIGHEST, LOW, MATCHES, Refused, category_relevance, file_url, match_id, parse_id, subtext,
};
use vesper_search::store::Store;

#[test]
fn ids_round_trip_including_negative_incarnations() {
    for (inc, row) in [(1, 2), (-7, 5), (i64::MIN, i64::MAX), (i64::MAX, 0), (0, 0)] {
        let id = match_id(inc, row);
        assert!(id.starts_with("vesper:"));
        assert_eq!(parse_id(&id), Some((inc, row)), "{id}");
    }
    assert_eq!(match_id(-7, 5), "vesper:-7:5");
    assert_eq!(parse_id("vesper:-7:5"), Some((-7, 5)));
}

#[test]
fn ids_that_are_not_ours_do_not_parse() {
    for id in [
        "",
        "vesper",
        "vesper:",
        "vesper:1",
        "vesper:1:",
        "vesper::1",
        "vesper::",
        "baloo:1:2",
        "Vesper:1:2",
        " vesper:1:2",
        "vesper:1:2 ",
        "vesper:1:2:3",
        "vesper:a:2",
        "vesper:1:b",
        "vesper:+1:2",
        "vesper:1:+2",
        "vesper:1.5:2",
        "vesper:0x10:2",
        "vesper:-:2",
        "vesper:1:--2",
        "vesper:1-2:3",
        "vesper:99999999999999999999:1",
        "vesper:1:99999999999999999999",
        "vesper:-99999999999999999999:1",
        "/home/u/file",
    ] {
        assert_eq!(parse_id(id), None, "{id:?}");
    }
}

#[test]
fn category_relevance_ranks_exact_then_starts_then_inside_words_and_typos() {
    // The name, the name without its extension, or the part before the first dot.
    assert_eq!(category_relevance("report.pdf", "report.pdf", 0), HIGHEST);
    assert_eq!(category_relevance("report.pdf", "report", 0), HIGHEST);
    assert_eq!(category_relevance("my.report.pdf", "my.report", 0), HIGHEST);
    assert_eq!(category_relevance("my.report.pdf", "my", 0), HIGHEST);
    assert_eq!(category_relevance("Makefile", "makefile", 0), HIGHEST);
    assert_eq!(HIGHEST, 100);
    // The name, or a word in it, starts with it (tiers 0 and 1).
    assert_eq!(category_relevance("report.pdf", "rep", 0), HIGH);
    assert_eq!(category_relevance("my.report.pdf", "report", 1), HIGH);
    assert_eq!(category_relevance("Annual Report.pdf", "REPORT", 1), HIGH);
    assert_eq!(HIGH, 70);
    // By initials (tier 2), inside a word (tier 3), or a typo (tier 4).
    assert_eq!(category_relevance("invoice-report.pdf", "ir", 2), LOW);
    assert_eq!(category_relevance("report.pdf", "port", 3), LOW);
    assert_eq!(category_relevance("report.pdf", ".pdf", 3), LOW);
    assert_eq!(category_relevance("report.pdf", "reprot", 4), LOW);
    assert_eq!(category_relevance("report.pdf", "reports", 4), LOW);
    assert_eq!(LOW, 30);
    // Case-insensitive on both sides, and the text is trimmed.
    assert_eq!(category_relevance("REPORT.PDF", "report", 0), HIGHEST);
    assert_eq!(category_relevance("report.pdf", "  RePoRt \t", 0), HIGHEST);
    assert_eq!(
        category_relevance("Annual Report.pdf", " annual report ", 0),
        HIGHEST
    );
    // Filters alone (no name text): exactly the set asked for.
    assert_eq!(category_relevance("report.pdf", "", 0), HIGH);
}

#[test]
fn subtext_shows_home_as_a_tilde() {
    let home = Path::new("/home/u");
    assert_eq!(subtext(Path::new("/home/u"), home), "~");
    assert_eq!(subtext(Path::new("/home/u/a"), home), "~/a");
    assert_eq!(subtext(Path::new("/home/u/a/b"), home), "~/a/b");
    assert_eq!(subtext(Path::new("/etc"), home), "/etc");
    assert_eq!(subtext(Path::new("/"), home), "/");
    // Whole components only.
    assert_eq!(subtext(Path::new("/home/u2/a"), home), "/home/u2/a");
    assert_eq!(subtext(Path::new("/home"), home), "/home");
}

#[test]
fn file_urls_encode_everything_but_unreserved_characters_and_slashes() {
    let url = |bytes: &[u8]| file_url(Path::new(OsStr::from_bytes(bytes)));
    assert_eq!(url(b"/home/u/a.txt"), "file:///home/u/a.txt");
    assert_eq!(url(b"/A-z_0~9/b.c"), "file:///A-z_0~9/b.c");
    assert_eq!(url(b"/a b"), "file:///a%20b");
    assert_eq!(url(b"/a#b"), "file:///a%23b");
    assert_eq!(url(b"/a%b"), "file:///a%25b");
    assert_eq!(url(b"/a?b"), "file:///a%3Fb");
    assert_eq!(url(b"/a\xffb"), "file:///a%FFb");
    assert_eq!(url(b"/a\nb"), "file:///a%0Ab");
    assert_eq!(url("/caf\u{e9}".as_bytes()), "file:///caf%C3%A9");
    assert_eq!(url(b"/a&b=c+d:e@f"), "file:///a%26b%3Dc%2Bd%3Ae%40f");
}

struct Indexed {
    t: TempDir,
    home: PathBuf,
    store: Store,
}

/// An on-disk index of `home` (which holds `files`, each with a byte of content).
fn indexed(files: &[&str]) -> Indexed {
    let t = TempDir::new();
    let home = t.dir("home");
    for f in files {
        if let Some(dir) = f.strip_suffix('/') {
            t.dir(&format!("home/{dir}"));
        } else {
            t.file(&format!("home/{f}"));
        }
    }
    let store = Store::open(&t.path("index.sqlite")).unwrap();
    // Hidden entries too: what a search shows is up to the rules it is given.
    crawl(&store, &Rules::new(vec![home.clone()], vec![], true)).unwrap();
    Indexed { t, home, store }
}

fn rules(home: &Path, excludes: &[PathBuf]) -> Rules {
    Rules::new(vec![home.to_path_buf()], excludes.to_vec(), false)
}

fn table() -> MimeTable {
    MimeTable::parse(
        b"50:application/pdf:*.pdf\n50:text/plain:*.txt\n",
        b"application/pdf:application-pdf\n",
    )
}

fn id_of(i: &Indexed, rel: &str) -> String {
    let row = i.store.find(&i.home.join(rel)).unwrap().unwrap();
    match_id(i.store.incarnation().unwrap(), row)
}

#[test]
fn matches_carry_ids_ranks_urls_subtext_and_categories() {
    let i = indexed(&[
        "report.pdf",
        "docs/reports-2024.txt",
        "docs/other.bin",
        "my file#1.txt",
    ]);
    let items = runner::matches(&i.store, "report", &rules(&i.home, &[]), &table(), &i.home, false).unwrap();
    assert_eq!(items.len(), 2);
    let inc = i.store.incarnation().unwrap();
    for (rank, item) in items.iter().enumerate() {
        let (got_inc, row) = parse_id(&item.id).unwrap();
        assert_eq!(got_inc, inc);
        let path = i.store.path_of(row, &mut Default::default()).unwrap().unwrap();
        assert_eq!(item.url, file_url(&path));
        assert_eq!(Some(OsStr::new(&item.text)), path.file_name());
        let want = 0.75 - 0.01 * rank as f64;
        assert!(
            (item.relevance - want).abs() < 1e-9,
            "{} vs {want}",
            item.relevance
        );
    }
    let pdf = items.iter().find(|m| m.text == "report.pdf").unwrap();
    assert_eq!(pdf.category_relevance, HIGHEST);
    assert_eq!(pdf.subtext, "~");
    assert_eq!(pdf.icon, "application-pdf");
    assert_eq!(pdf.category, "Documents");
    assert_eq!(pdf.url, file_url(&i.home.join("report.pdf")));
    let txt = items.iter().find(|m| m.text == "reports-2024.txt").unwrap();
    assert_eq!(txt.category_relevance, HIGH);
    assert_eq!(txt.subtext, "~/docs");
    // No icon listed for text/plain: the type with a dash.
    assert_eq!(txt.icon, "text-plain");
    assert_eq!(txt.category, "Documents");
    assert_ne!(pdf.id, txt.id);
    assert_eq!(pdf.id, id_of(&i, "report.pdf"));

    let odd = runner::matches(
        &i.store,
        "my file",
        &rules(&i.home, &[]),
        &table(),
        &i.home,
        false,
    )
    .unwrap();
    assert_eq!(odd.len(), 1);
    assert!(odd[0].url.ends_with("/home/my%20file%231.txt"), "{}", odd[0].url);
}

#[test]
fn folders_and_unknown_files_are_categorized() {
    let i = indexed(&["photos/", "photos/blob.xyz"]);
    let items = runner::matches(&i.store, "photos", &rules(&i.home, &[]), &table(), &i.home, false).unwrap();
    let folder = items.iter().find(|m| m.text == "photos").unwrap();
    assert_eq!(folder.category, "Folders");
    assert_eq!(folder.icon, "inode-directory");
    let blob = runner::matches(&i.store, "blob", &rules(&i.home, &[]), &table(), &i.home, false).unwrap();
    assert_eq!(blob[0].category, "Files");
    assert_eq!(blob[0].icon, "application-octet-stream");
    assert_eq!(blob[0].subtext, "~/photos");
}

#[test]
fn a_query_starting_with_an_equals_sign_is_left_to_the_calculator() {
    let i = indexed(&["=calc", "calc.txt"]);
    let rules = rules(&i.home, &[]);
    let find = |q: &str| runner::matches(&i.store, q, &rules, &table(), &i.home, false).unwrap();
    assert!(find("=calc").is_empty());
    assert!(find("  =calc").is_empty());
    assert!(find("=").is_empty());
    assert!(find("=2+2").is_empty());
    // The same name is found without the sign.
    assert!(find("calc").iter().any(|m| m.text == "=calc"));
}

#[test]
fn at_most_twenty_matches_ranked_down_by_a_hundredth() {
    let names: Vec<String> = (0..MATCHES + 5).map(|n| format!("item{n:02}.txt")).collect();
    let refs: Vec<&str> = names.iter().map(String::as_str).collect();
    let i = indexed(&refs);
    let items = runner::matches(&i.store, "item", &rules(&i.home, &[]), &table(), &i.home, false).unwrap();
    assert_eq!(items.len(), MATCHES);
    assert_eq!(MATCHES, 20);
    assert!((items[0].relevance - 0.75).abs() < 1e-9);
    assert!((items[1].relevance - 0.74).abs() < 1e-9);
    assert!((items[MATCHES - 1].relevance - 0.56).abs() < 1e-9);
    let ids: std::collections::BTreeSet<_> = items.iter().map(|m| &m.id).collect();
    assert_eq!(ids.len(), MATCHES);
}

#[test]
fn excluded_paths_and_hidden_ones_are_not_returned() {
    let i = indexed(&[
        "pub/secret-a.txt",
        "priv/secret-b.txt",
        ".dot/secret-c.txt",
        "secret-d.txt",
    ]);
    let find = |r: &Rules| {
        let mut names: Vec<String> = runner::matches(&i.store, "secret", r, &table(), &i.home, false)
            .unwrap()
            .into_iter()
            .map(|m| m.url[m.url.rfind('/').unwrap() + 1..].to_string())
            .collect();
        names.sort();
        names
    };
    assert_eq!(
        find(&rules(&i.home, &[])),
        ["secret-a.txt", "secret-b.txt", "secret-d.txt"]
    );
    assert_eq!(
        find(&rules(&i.home, &[i.home.join("priv")])),
        ["secret-a.txt", "secret-d.txt"]
    );
    assert_eq!(
        find(&Rules::new(vec![i.home.clone()], vec![], true)),
        ["secret-a.txt", "secret-b.txt", "secret-c.txt", "secret-d.txt"]
    );
    // Roots elsewhere show nothing here.
    assert!(find(&rules(&i.t.path("elsewhere"), &[])).is_empty());
}

fn target(i: &Indexed, id: &str, rules: &Rules) -> Result<PathBuf, Refused> {
    match runner::target(&i.store, id, rules) {
        Ok(r) => r,
        Err(e) => panic!("index error: {e}"),
    }
}

#[test]
fn target_gives_the_path_of_an_indexed_file_and_folder() {
    let i = indexed(&["docs/a.txt"]);
    let r = rules(&i.home, &[]);
    assert_eq!(
        target(&i, &id_of(&i, "docs/a.txt"), &r),
        Ok(i.home.join("docs/a.txt"))
    );
    assert_eq!(target(&i, &id_of(&i, "docs"), &r), Ok(i.home.join("docs")));
}

#[test]
fn target_refuses_ids_that_are_not_ours_or_not_current() {
    let i = indexed(&["a.txt", "b.txt"]);
    let r = rules(&i.home, &[]);
    let inc = i.store.incarnation().unwrap();
    let row = i.store.find(&i.home.join("a.txt")).unwrap().unwrap();
    for id in ["", "nonsense", "baloo:1:2", "vesper:x:y", "/home/u/a.txt"] {
        assert_eq!(target(&i, id, &r), Err(Refused::BadId), "{id:?}");
    }
    // Another index, whatever the row.
    assert_eq!(
        target(&i, &match_id(inc.wrapping_add(1), row), &r),
        Err(Refused::Stale)
    );
    assert_eq!(target(&i, &match_id(-inc, row), &r), Err(Refused::Stale));
    // A row that was never there, and one that was deleted.
    assert_eq!(target(&i, &match_id(inc, 1_000_000), &r), Err(Refused::Stale));
    assert_eq!(target(&i, &match_id(inc, row), &r), Ok(i.home.join("a.txt")));
    i.store.delete_subtree(row).unwrap();
    assert_eq!(target(&i, &match_id(inc, row), &r), Err(Refused::Stale));
}

#[test]
fn target_refuses_what_the_policy_excludes_now() {
    let i = indexed(&["priv/x.txt", "pub/y.txt", ".hidden.txt"]);
    let (x, y, h) = (
        id_of(&i, "priv/x.txt"),
        id_of(&i, "pub/y.txt"),
        id_of(&i, ".hidden.txt"),
    );
    let excluding = rules(&i.home, &[i.home.join("priv")]);
    assert_eq!(target(&i, &x, &excluding), Err(Refused::NotAllowed));
    assert_eq!(target(&i, &y, &excluding), Ok(i.home.join("pub/y.txt")));
    // A root that no longer covers it.
    assert_eq!(
        target(&i, &y, &rules(&i.t.path("elsewhere"), &[])),
        Err(Refused::NotAllowed)
    );
    assert_eq!(target(&i, &h, &rules(&i.home, &[])), Err(Refused::NotAllowed));
}

#[test]
fn target_refuses_a_file_that_was_replaced() {
    let i = indexed(&["a.txt", "docs/"]);
    let r = rules(&i.home, &[]);
    let a = id_of(&i, "a.txt");
    // Replaced by another file (a new inode: the new file exists before the old goes).
    fs::write(i.home.join("a.new"), b"new").unwrap();
    fs::rename(i.home.join("a.new"), i.home.join("a.txt")).unwrap();
    assert_eq!(target(&i, &a, &r), Err(Refused::Changed));
    // A folder replaced by a file of the same name.
    let docs = id_of(&i, "docs");
    fs::remove_dir(i.home.join("docs")).unwrap();
    fs::write(i.home.join("docs"), b"x").unwrap();
    assert_eq!(target(&i, &docs, &r), Err(Refused::Changed));
}

#[test]
fn target_opens_a_file_whose_device_number_changed_at_boot() {
    let i = indexed(&["a.txt"]);
    let r = rules(&i.home, &[]);
    let a = id_of(&i, "a.txt");
    // The same filesystem under another device number (disks found in another order).
    rusqlite::Connection::open(i.t.path("index.sqlite"))
        .unwrap()
        .execute("UPDATE entries SET dev = dev + 1", [])
        .unwrap();
    assert_eq!(target(&i, &a, &r), Ok(i.home.join("a.txt")));
}

#[test]
fn target_refuses_a_file_that_was_deleted_as_changed() {
    let i = indexed(&["b.txt"]);
    let r = rules(&i.home, &[]);
    let b = id_of(&i, "b.txt");
    fs::remove_file(i.home.join("b.txt")).unwrap();
    assert_eq!(target(&i, &b, &r), Err(Refused::Changed));
}

#[test]
fn target_never_returns_a_path_through_a_link_that_replaced_a_folder() {
    let i = indexed(&["docs/secret.txt"]);
    let r = rules(&i.home, &[]);
    let id = id_of(&i, "docs/secret.txt");
    assert_eq!(target(&i, &id, &r), Ok(i.home.join("docs/secret.txt")));
    // docs moves away; a link of that name leads to a folder with a file of the same name.
    let other = i.t.dir("other");
    fs::write(other.join("secret.txt"), b"other").unwrap();
    fs::rename(i.home.join("docs"), i.t.path("moved")).unwrap();
    symlink(&other, i.home.join("docs")).unwrap();
    assert!(fs::metadata(i.home.join("docs/secret.txt")).is_ok());
    let got = target(&i, &id, &r);
    assert!(
        matches!(got, Err(Refused::NotAllowed | Refused::Changed)),
        "returned {got:?}"
    );
}

#[test]
fn target_refuses_a_link_that_leads_to_the_very_same_file_by_another_way() {
    let i = indexed(&["docs/secret.txt"]);
    let r = rules(&i.home, &[]);
    let id = id_of(&i, "docs/secret.txt");
    // docs moves away and a link takes its name, pointing at the moved original: the
    // file at the old path is the same inode, so only the folder check can refuse.
    fs::rename(i.home.join("docs"), i.t.path("moved")).unwrap();
    symlink(i.t.path("moved"), i.home.join("docs")).unwrap();
    let meta = fs::symlink_metadata(i.home.join("docs/secret.txt")).unwrap();
    let moved = fs::symlink_metadata(i.t.path("moved/secret.txt")).unwrap();
    assert_eq!(
        std::os::unix::fs::MetadataExt::ino(&meta),
        std::os::unix::fs::MetadataExt::ino(&moved)
    );
    assert_eq!(target(&i, &id, &r), Err(Refused::NotAllowed));
}

#[test]
fn target_checks_where_an_indexed_symlink_leads_and_returns_the_allowed_link() {
    let i = indexed(&["private/secret.txt", "allowed.txt"]);
    let outside = i.t.file("outside.txt");
    for (name, dest) in [
        ("secret-link", i.home.join("private/secret.txt")),
        ("outside-link", outside),
        ("allowed-link", i.home.join("allowed.txt")),
    ] {
        symlink(dest, i.home.join(name)).unwrap();
    }
    let r = rules(&i.home, &[i.home.join("private")]);
    crawl(&i.store, &r).unwrap();
    for name in ["secret-link", "outside-link"] {
        assert_eq!(
            target(&i, &id_of(&i, name), &r),
            Err(Refused::NotAllowed),
            "{name}"
        );
    }
    assert_eq!(
        target(&i, &id_of(&i, "allowed-link"), &r),
        Ok(i.home.join("allowed-link"))
    );
}

#[test]
fn relevance_follows_the_name_text_and_tier_and_filters_alone_are_high() {
    let i = indexed(&["report.pdf", "my-report.txt", "unreported.pdf", "notes.pdf"]);
    let r = rules(&i.home, &[]);
    let items = runner::matches(&i.store, "report", &r, &table(), &i.home, false).unwrap();
    let rel = |name: &str| items.iter().find(|m| m.text == name).unwrap().category_relevance;
    assert_eq!(rel("report.pdf"), HIGHEST);
    assert_eq!(rel("my-report.txt"), HIGH);
    assert_eq!(rel("unreported.pdf"), LOW);
    // The filter words aren't part of the text the name is compared with.
    let items = runner::matches(&i.store, "report ext:pdf", &r, &table(), &i.home, false).unwrap();
    let names: Vec<&str> = items.iter().map(|m| m.text.as_str()).collect();
    assert_eq!(names, ["report.pdf", "unreported.pdf"]);
    assert_eq!(items[0].category_relevance, HIGHEST);
    let items = runner::matches(&i.store, "ext:pdf", &r, &table(), &i.home, false).unwrap();
    assert_eq!(items.len(), 3);
    assert!(items.iter().all(|m| m.category_relevance == HIGH), "{items:?}");
    assert!(
        runner::matches(&i.store, "in:home", &r, &table(), &i.home, false)
            .unwrap()
            .is_empty()
    );
}

#[test]
fn an_equal_name_is_highest_at_any_tier_and_blank_text_is_high() {
    for tier in 0..=4 {
        assert_eq!(
            category_relevance("Report.PDF", "report", tier),
            HIGHEST,
            "{tier}"
        );
        assert_eq!(category_relevance("a.b.c", "a.b", tier), HIGHEST, "{tier}");
        assert_eq!(category_relevance("a.b.c", "a", tier), HIGHEST, "{tier}");
        assert_eq!(category_relevance("x.pdf", " \t ", tier), HIGH, "{tier}");
    }
    // The extension alone isn't the name; a name with a dot inside isn't cut there for
    // a match in its middle.
    assert_eq!(category_relevance("report.pdf", "pdf", 2), LOW);
    assert_eq!(category_relevance("a.b.c", "b", 1), HIGH);
    assert_eq!(category_relevance("a.b.c", "b", 2), LOW);
}

#[test]
fn filter_only_matches_are_high_and_fall_a_hundredth_per_rank_newest_first() {
    let i = indexed(&[
        "a.pdf",
        "b.pdf",
        "c.pdf",
        "report.txt",
        "docs/",
        "docs/report.pdf",
    ]);
    for (name, mtime) in [
        ("a.pdf", 300),
        ("b.pdf", 100),
        ("c.pdf", 200),
        ("docs/report.pdf", 50),
    ] {
        common::set_mtime(&i.home.join(name), mtime);
    }
    crawl(&i.store, &Rules::new(vec![i.home.clone()], vec![], true)).unwrap();
    let r = rules(&i.home, &[]);
    let items = runner::matches(&i.store, "EXT:PDF  ", &r, &table(), &i.home, false).unwrap();
    let names: Vec<&str> = items.iter().map(|m| m.text.as_str()).collect();
    assert_eq!(names, ["a.pdf", "c.pdf", "b.pdf", "report.pdf"]);
    for (rank, m) in items.iter().enumerate() {
        assert_eq!(m.category_relevance, HIGH, "{}", m.text);
        assert!((m.relevance - (0.75 - 0.01 * rank as f64)).abs() < 1e-9, "{m:?}");
    }
    // The name text alone decides relevance, whatever the filters.
    let one = |q: &str| {
        let items = runner::matches(&i.store, q, &r, &table(), &i.home, false).unwrap();
        assert_eq!(items.len(), 1, "{q}: {items:?}");
        (items[0].text.clone(), items[0].category_relevance)
    };
    assert_eq!(one("in:docs REPORT ext:pdf"), ("report.pdf".into(), HIGHEST));
    assert_eq!(one("repor in:docs file:"), ("report.pdf".into(), HIGH));
    assert_eq!(one("eport in:docs"), ("report.pdf".into(), LOW));
    assert_eq!(one("repoet ext:pdf"), ("report.pdf".into(), LOW));
    assert_eq!(one("report.txt ext:txt"), ("report.txt".into(), HIGHEST));
    // An invalid filter stays in the text: nothing is equal to it.
    assert!(
        runner::matches(&i.store, "report ext:p.df", &r, &table(), &i.home, false)
            .unwrap()
            .is_empty()
    );
    // The calculator's queries, with filters or not.
    for q in ["=ext:pdf", "  =report ext:pdf", "=1+1 folder:"] {
        assert!(
            runner::matches(&i.store, q, &r, &table(), &i.home, false)
                .unwrap()
                .is_empty(),
            "{q}"
        );
    }
}

#[test]
fn desktop_runner_accepts_two_letters() {
    let values: Vec<_> = include_str!("../data/vesper-search.desktop")
        .lines()
        .filter_map(|line| line.strip_prefix("X-Plasma-Runner-Min-Letter-Count="))
        .collect();
    assert_eq!(values, ["2"]);
}

#[test]
fn two_letter_runner_matches_assign_acronyms_low_relevance() {
    let i = indexed(&["ir", "iron.txt", "invoice-report.pdf"]);
    let items = runner::matches(&i.store, "ir", &rules(&i.home, &[]), &table(), &i.home, false).unwrap();
    let mut categories: Vec<_> = items
        .iter()
        .map(|m| (m.text.as_str(), m.category_relevance))
        .collect();
    categories.sort_unstable();
    assert_eq!(
        categories,
        [("invoice-report.pdf", LOW), ("ir", HIGHEST), ("iron.txt", HIGH)]
    );
}
