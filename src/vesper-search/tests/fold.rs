//! fold.rs
//!
//! Folding letters (case, accents, look-alikes) the same way in names and in searches.
//!
//! Written by Codex, reviewed by Claude.
//!
//! Author: Kayyleb
//! Created: 2026-12-16
//! License: GPL-3.0-or-later

mod common;

use common::{TempDir, filter_table};
use rusqlite::Connection;
use vesper_search::query::parse;
use vesper_search::runner::{HIGHEST, category_relevance};
use vesper_search::search::search;
use vesper_search::store::{Store, fold, fold_char, fold_str, initials_of};

// Special source, uppercase source, common search form.
const FORMS: &[(char, char, char)] = &[
    ('µ', 'Μ', 'μ'),
    ('ſ', 'S', 's'),
    ('\u{345}', 'Ι', 'ι'),
    ('ς', 'Σ', 'σ'),
    ('ϐ', 'Β', 'β'),
    ('ϑ', 'Θ', 'θ'),
    ('ϕ', 'Φ', 'φ'),
    ('ϖ', 'Π', 'π'),
    ('ϰ', 'Κ', 'κ'),
    ('ϱ', 'Ρ', 'ρ'),
    ('ϵ', 'Ε', 'ε'),
    ('ẛ', 'Ṡ', 'ṡ'),
    ('\u{1fbe}', 'Ι', 'ι'),
    ('İ', 'I', 'i'),
];

const NONCHARACTERS: [char; 2] = ['\u{fffe}', '\u{ffff}'];

#[test]
fn noncharacters_fold_to_the_replacement_character() {
    for c in NONCHARACTERS {
        assert_eq!(fold_char(c).collect::<String>(), "\u{fffd}", "{c:?}");
    }
}

#[test]
fn characters_strings_and_name_bytes_share_one_idempotent_fold() {
    let mut sample = String::from("ΟΣ ");
    let mut expected = String::from("οσ ");
    for &(special, upper, canonical) in FORMS {
        for c in [special, upper, canonical] {
            assert_eq!(fold_char(c).collect::<String>(), canonical.to_string(), "{c:?}");
            sample.push(c);
            expected.push(canonical);
        }
    }
    for c in "AbZ9_ÉЯß中".chars() {
        assert_eq!(fold_char(c).collect::<String>(), c.to_lowercase().to_string());
        sample.push(c);
        expected.extend(c.to_lowercase());
    }
    assert_eq!(fold_str(&sample), expected);
    assert_eq!(fold(sample.as_bytes()), expected);
    assert_eq!(fold_str(&fold_str(&sample)), expected);
}

// Ask whether the trigram tokenizer changes any folded letter, digit, or tested noncharacter.
// Pack many three-character names into one row to avoid a search per code point.
#[test]
fn sqlite_preserves_folded_trigrams_for_letters_digits_and_noncharacters() {
    let db = Connection::open_in_memory().unwrap();
    db.execute_batch(
        "CREATE VIRTUAL TABLE names USING fts5(name, tokenize='trigram');
                      CREATE VIRTUAL TABLE tokens USING fts5vocab(names, 'instance');",
    )
    .unwrap();
    let chars = (char::MIN..=char::MAX)
        .filter(|c| c.is_alphanumeric())
        .chain(NONCHARACTERS);
    let mut names = String::new();
    for c in chars.clone() {
        names.push('x');
        names.push_str(&fold_str(&c.to_string()));
        names.push('y');
    }
    db.execute("INSERT INTO names VALUES (?1)", [&names]).unwrap();
    let mut stmt = db
        .prepare("SELECT term FROM tokens WHERE offset % 3 = 0 ORDER BY offset")
        .unwrap();
    let mut terms = stmt.query([]).unwrap();
    for c in chars {
        let term: String = terms.next().unwrap().unwrap().get(0).unwrap();
        assert_eq!(term, fold_str(&format!("x{c}y")), "U+{:04X}", c as u32);
    }
    assert!(terms.next().unwrap().is_none());
}

fn index(t: &TempDir) -> (Store, i64) {
    let store = Store::open_in_memory_with(filter_table()).unwrap();
    let root = store.upsert_root(&t.path("home"), 1).unwrap();
    (store, root)
}

fn put(s: &Store, parent: i64, name: &str, dir: bool) -> i64 {
    s.upsert(parent, name.as_bytes(), dir, 1, 1, 1).unwrap()
}

fn hits(s: &Store, query: &str) -> Vec<(i64, u8)> {
    search(s, query, 20, &|_| true)
        .unwrap()
        .into_iter()
        .map(|h| (h.id, h.tier))
        .collect()
}

#[test]
fn special_and_uppercase_sources_match_by_prefix_and_interior_trigram() {
    let t = TempDir::new();
    let (s, root) = index(&t);
    for &(special, upper, canonical) in FORMS {
        for c in [special, upper] {
            let id = put(&s, root, &format!("x{c}y{c}z"), false);
            for (query, tier) in [
                (format!("x{canonical}"), 0),
                (format!("{canonical}y{canonical}"), 3),
            ] {
                assert_eq!(hits(&s, &query), [(id, tier)], "{query} against {c:?}");
            }
            s.delete_subtree(id).unwrap();
        }
    }
}

#[test]
fn short_and_long_in_filters_match_the_same_final_sigma_folder() {
    let t = TempDir::new();
    let (s, root) = index(&t);
    let folder = put(&s, root, "αθηνας", true);
    let child = put(&s, folder, "report.txt", false);
    put(&s, root, "report.txt", false);
    for q in ["in:ασ report", "in:νας report", "in:νασ report"] {
        assert_eq!(hits(&s, q), [(child, 0)], "{q}");
    }
}

#[test]
fn short_and_long_in_filters_match_folders_with_noncharacters() {
    let t = TempDir::new();
    for c in NONCHARACTERS {
        let (s, root) = index(&t);
        let folder = put(&s, root, &format!("x{c}y"), true);
        let child = put(&s, folder, "report.txt", false);
        put(&s, root, "report.txt", false);

        for query_char in ['\u{fffd}', c] {
            for q in [
                format!("in:x{query_char} report"),
                format!("in:x{query_char}y report"),
            ] {
                assert_eq!(hits(&s, &q), [(child, 0)], "{q:?} against {c:?}");
            }
        }
    }
}

#[test]
fn micro_sign_and_mu_match_the_same_file() {
    let t = TempDir::new();
    let (s, root) = index(&t);
    let id = put(&s, root, "10µF.txt", false);
    for q in ["10μf", "10µf"] {
        assert_eq!(hits(&s, q), [(id, 0)], "{q}");
    }
}

#[test]
fn initials_and_search_text_fold_sigma_and_dotted_i() {
    let t = TempDir::new();
    let (s, root) = index(&t);
    for (name, initials, queries) in [
        ("Ομάδα-Στοιχεία.pdf", "οσ", &["ΟΣ", "ος", "οσ"][..]),
        ("İstanbul-Rapor.pdf", "ir", &["İR", "ir"][..]),
    ] {
        assert_eq!(initials_of(name.as_bytes(), false), initials);
        let id = put(&s, root, name, false);
        for &q in queries {
            assert_eq!(hits(&s, q), [(id, 2)], "{q}");
        }
        if initials == "ir" {
            assert_eq!(hits(&s, "istanbul"), [(id, 0)]);
        }
    }
}

#[test]
fn folded_extensions_are_stored_and_parsed_as_filters() {
    let t = TempDir::new();
    let (s, root) = index(&t);
    for (name, query, ext) in [("x.İ", "ext:İ", "i"), ("x.ς", "ext:Σ", "σ")] {
        let id = put(&s, root, name, false);
        let parsed = parse(query);
        assert!(parsed.text.is_empty(), "{query}");
        assert_eq!(parsed.filters.ext, [ext]);
        assert_eq!(
            s.prefix("x.", 10, 0)
                .unwrap()
                .into_iter()
                .find(|c| c.id == id)
                .unwrap()
                .ext,
            ext
        );
        assert_eq!(hits(&s, query), [(id, 0)]);
    }
}

#[test]
fn folded_exact_stems_have_highest_relevance() {
    for (name, text) in [
        ("ΑΘΗΝΑΣ.txt", "αθηνασ"),
        ("İstanbul.pdf", "istanbul"),
        ("istanbul.pdf", "İstanbul"),
    ] {
        assert_eq!(category_relevance(name, text, 0), HIGHEST, "{name}, {text}");
    }
}

#[test]
fn opening_schema_six_rebuilds_the_index_as_schema_seven() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let store = Store::open_with(&db, filter_table()).unwrap();
    let root = store.upsert_root(&t.path("home"), 1).unwrap();
    put(&store, root, "x.İ", false);
    assert_eq!(store.entry_count().unwrap(), 1);
    let old = store.incarnation().unwrap();
    drop(store);
    Connection::open(&db)
        .unwrap()
        .execute("UPDATE meta SET value = 6 WHERE key = 'schema'", [])
        .unwrap();
    let store = Store::open_with(&db, filter_table()).unwrap();
    assert_eq!(store.entry_count().unwrap(), 0);
    assert_ne!(store.incarnation().unwrap(), old);
    let schema: i64 = Connection::open(&db)
        .unwrap()
        .query_row("SELECT value FROM meta WHERE key = 'schema'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(schema, 7);
}
