//! query.rs
//!
//! The query language as seen by callers of the public parser.
//!
//! Author: Kayyleb
//! Created: 2026-12-16
//! License: GPL-3.0-or-later

use vesper_search::mime::Kind;
use vesper_search::query::{MAX_EXT, MAX_IN, MAX_QUERY, MAX_VALUES, parse};

#[test]
fn trimming_and_case_folding_precede_the_character_limit() {
    assert_eq!(MAX_QUERY, 255);
    let stem = "ä".repeat(250);
    let q = parse(&format!("  {} EXT:PDF ", stem.to_uppercase()));
    assert_eq!(q.text, format!("{stem} ext:"));
    assert!(q.filters.is_empty());
    // Capital dotted I folds to one character, leaving room for the final x.
    let stem = "a".repeat(253);
    let q = parse(&format!("{stem}İX"));
    assert_eq!(q.text, format!("{stem}ix"));
}

#[test]
fn removing_a_filter_consumes_its_following_whitespace() {
    for (raw, text, ext) in [
        ("smoke ext:pdf test", "smoke test", true),
        (" a  b ", "a  b", false),
        ("ext:PDF  a  b", "a  b", true),
        ("a ext:pdf  b", "a b", true),
        ("a\t\text:pdf\n b", "a\t\tb", true),
        (" EXT:PDF \t ", "", true),
    ] {
        let q = parse(raw);
        assert_eq!(q.text, text, "{raw:?}");
        assert_eq!(q.filters.ext, if ext { vec!["pdf"] } else { vec![] }, "{raw:?}");
    }
}

#[test]
fn quotes_can_start_mid_word_and_an_open_quote_reaches_the_end() {
    let q = parse(r#"A"Two Words"B In:Big" Tax "Box in:"Tax Ret"#);
    assert_eq!(q.text, r#"a"two words"b"#);
    assert_eq!(q.filters.within, ["big tax box", "tax ret"]);
    for raw in [
        r#""ext:pdf""#,
        r#"ex"t":pdf"#,
        "re:x",
        r"c:\users",
        "http://x",
        r#"type:"bad value""#,
    ] {
        let q = parse(raw);
        assert!(q.filters.is_empty(), "{raw}");
        assert_eq!(q.text, raw);
    }
}

#[test]
fn extension_and_type_lists_accept_only_wholly_valid_words() {
    assert_eq!(MAX_EXT, 16);
    let longest = "ü".repeat(16);
    let q = parse(&format!("EXT:;Ü;C++;;tar-gz;x_2;{longest};"));
    assert_eq!(q.filters.ext, ["ü", "c++", "tar-gz", "x_2", &longest]);
    assert!(q.text.is_empty());
    let names = [
        "document",
        "image",
        "audio",
        "video",
        "archive",
        "text",
        "presentation",
        "spreadsheet",
    ];
    let q = parse(&format!("TyPe:;{}; TYPE:IMAGE", names.join(";")));
    assert_eq!(q.filters.types, names);
    assert!(q.text.is_empty());
    for invalid in [
        "ext:",
        "ext:;",
        "ext:pdf;a.b",
        &format!("ext:{longest}ü"),
        "type:image;foo",
        "type:;",
        "type:foo",
    ] {
        let q = parse(invalid);
        assert!(q.filters.is_empty(), "{invalid}");
        assert_eq!(q.text, invalid);
    }
}

#[test]
fn folder_names_are_single_values_of_at_most_sixty_four_characters() {
    assert_eq!(MAX_IN, 64);
    let longest = "界".repeat(64);
    let q = parse(&format!("in:A in:B In:\"A; B\" in:{longest}"));
    assert_eq!(q.filters.within, ["a", "b", "a; b", &longest]);
    assert!(q.text.is_empty());
    for raw in ["in:", "in:\"\"", &format!("in:{longest}z")] {
        let q = parse(raw);
        assert_eq!(q.text, raw);
        assert!(q.filters.is_empty());
    }
}

#[test]
fn each_key_keeps_its_first_eight_distinct_values_across_words() {
    assert_eq!(MAX_VALUES, 8);
    let q = parse(
        "a ext:A;b;a;c;d ext:d;e;f;g ext:h;i ext:j in:A in:b in:a in:c in:d in:e in:f in:g in:h in:i type:IMAGE b",
    );
    let first = ["a", "b", "c", "d", "e", "f", "g", "h"];
    assert_eq!(q.filters.ext, first);
    assert_eq!(q.filters.within, first);
    assert_eq!(q.filters.types, ["image"]);
    assert_eq!(q.text, "a b");
}

#[test]
fn file_and_folder_flags_and_kind_masks_control_admission() {
    for raw in ["file:foo", "folder:foo"] {
        let q = parse(raw);
        assert_eq!(q.text, raw);
        assert!(q.filters.is_empty());
    }
    let f = parse("FILE: Folder:").filters;
    assert!(f.file && f.folder && f.impossible());
    assert!(!f.admits(false, "", 0) && !f.admits(true, "", 0));
    let f = parse("File: ext:pdf;odp type:document in:desk").filters;
    let mask = Kind::Document.bit() | Kind::Spreadsheet.bit() | Kind::Presentation.bit();
    assert_eq!(f.kind_mask(), mask);
    assert!(!f.impossible());
    assert!(f.admits(false, "odp", Kind::Presentation.bit()));
    assert!(!f.admits(true, "pdf", mask));
    assert!(!f.admits(false, "png", mask));
    assert!(!f.admits(false, "pdf", Kind::Image.bit()));
    let folders = parse("folder:").filters;
    assert!(folders.admits(true, "", 0));
    assert!(!folders.admits(false, "", 0));
}

#[test]
fn quotes_are_dropped_from_filter_values() {
    let q = parse(r#"ext:"PDF" type:"image;VIDEO" in:"a"b file:"""#);
    assert_eq!(q.filters.ext, ["pdf"]);
    assert_eq!(q.filters.types, ["image", "video"]);
    assert_eq!(q.filters.within, ["ab"]);
    assert!(q.filters.file);
    assert!(q.text.is_empty());
    // A space inside quotes is part of the value, which `ext:` doesn't allow.
    let q = parse(r#"ext:"pd f" x"#);
    assert!(q.filters.is_empty());
    assert_eq!(q.text, r#"ext:"pd f" x"#);
}

#[test]
fn any_unicode_whitespace_separates_words() {
    // No-break space, ideographic space, a line break.
    let q = parse("a\u{a0}ext:pdf\u{3000}b\nfolder:\u{a0}");
    assert_eq!(q.text, "a\u{a0}b");
    assert_eq!(q.filters.ext, ["pdf"]);
    assert!(q.filters.folder);
    // Inside quotes it stays part of the value.
    assert_eq!(parse("in:\"a\u{3000}b\"").filters.within, ["a\u{3000}b"]);
}

#[test]
fn a_word_with_only_extra_values_still_counts_as_a_filter() {
    let q = parse("x ext:a;b;c;d;e;f;g;h y ext:i;j z ext:a in:1 in:2 in:3 in:4 in:5 in:6 in:7 in:8 in:9 w");
    assert_eq!(q.filters.ext, ["a", "b", "c", "d", "e", "f", "g", "h"]);
    assert_eq!(q.filters.within.len(), 8);
    assert_eq!(q.text, "x y z w");
    // But an invalid piece makes even such a word name text.
    let q = parse("ext:a;b;c;d;e;f;g;h ext:i;j.k");
    assert_eq!(q.filters.ext.len(), 8);
    assert_eq!(q.text, "ext:i;j.k");
}
