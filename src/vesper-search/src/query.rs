//! query.rs
//!
//! What the search box holds: name text and filters (`ext:pdf`, `type:image`, `file:`,
//! `folder:`, `in:Projects`).
//!
//! The query is read left to right into words: runs of non-spaces, in which a `"`
//! starts or ends a quoted part that may hold spaces (`in:"Tax Returns"`; an unfinished
//! quote runs to the end). A word `key:value` with a known key and a valid value is a
//! filter; any other word is name text. Invalid filters are name text rather than
//! errors, because the launcher can't show an inert "bad filter" row.
//!
//! Author: Kayyleb
//! Created: 2026-12-16
//! License: GPL-3.0-or-later

use crate::mime::TYPE_NAMES;
use crate::store::fold_char;

/// Longer queries are cut to this many characters (no file name is longer; it also
/// bounds the typo fallback's work).
pub const MAX_QUERY: usize = 255;
/// Values kept per key; more are ignored.
pub const MAX_VALUES: usize = 8;
/// The longest `ext:` value, in characters.
pub const MAX_EXT: usize = 16;
/// The longest `in:` value, in characters.
pub const MAX_IN: usize = 64;

/// Filters combine with AND; the values of one key with OR.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Filters {
    /// Extensions, folded, without the dot.
    pub ext: Vec<String>,
    /// `type:` values, as names from [`TYPE_NAMES`].
    pub types: Vec<String>,
    /// `file:`: files only.
    pub file: bool,
    /// `folder:`: folders only.
    pub folder: bool,
    /// `in:` texts, folded: an item matches if a folder above it has one in its name.
    pub within: Vec<String>,
}

impl Filters {
    pub fn is_empty(&self) -> bool {
        *self == Filters::default()
    }

    /// `file:` with `folder:`: nothing can match.
    pub fn impossible(&self) -> bool {
        self.file && self.folder
    }

    /// The `kinds` bits any of which a file must have, or 0 for no `type:` filter.
    pub fn kind_mask(&self) -> i64 {
        self.types
            .iter()
            .filter_map(|t| TYPE_NAMES.iter().find(|(name, _)| name == t))
            .flat_map(|(_, kinds)| kinds.iter())
            .fold(0, |mask, k| mask | k.bit())
    }

    /// Whether a row passes every filter but `in:` (which needs its folders).
    pub fn admits(&self, is_dir: bool, ext: &str, kinds: i64) -> bool {
        let mask = self.kind_mask();
        !(self.file && is_dir
            || self.folder && !is_dir
            || !self.ext.is_empty() && (is_dir || !self.ext.iter().any(|e| e == ext))
            || mask != 0 && kinds & mask == 0)
    }
}

/// A parsed query.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Query {
    /// The name text, folded (`store::fold_str`): the query without its filter words, trimmed, with
    /// the spacing between the remaining words kept (each filter word goes with the
    /// spaces after it).
    pub text: String,
    pub filters: Filters,
}

/// Reads a query. Keys are English and case-insensitive; values are folded.
pub fn parse(query: &str) -> Query {
    // Folded as it is cut, so a huge paste costs no more than its first characters.
    let q: String = query.trim().chars().flat_map(fold_char).take(MAX_QUERY).collect();
    let mut out = Query::default();
    let mut text = String::new();
    let mut rest = q.as_str();
    loop {
        let start = rest.len() - rest.trim_start().len();
        text.push_str(&rest[..start]);
        rest = &rest[start..];
        if rest.is_empty() {
            break;
        }
        let end = word_end(rest);
        let word = &rest[..end];
        let spaces = rest[end..].len() - rest[end..].trim_start().len();
        if add_filter(&mut out.filters, word) {
            // The filter word goes with the spaces after it.
            rest = &rest[end + spaces..];
        } else {
            text.push_str(word);
            rest = &rest[end..];
        }
    }
    out.text = text.trim().to_string();
    out
}

/// Where the word at the start of `s` ends: the first whitespace outside quotes.
fn word_end(s: &str) -> usize {
    let mut quoted = false;
    for (i, c) in s.char_indices() {
        if c == '"' {
            quoted = !quoted;
        } else if c.is_whitespace() && !quoted {
            return i;
        }
    }
    s.len()
}

/// Adds `word` to `filters` if it is a valid filter; false if it is name text.
fn add_filter(filters: &mut Filters, word: &str) -> bool {
    let Some((key, value)) = word.split_once(':') else {
        return false;
    };
    // A quote before the colon makes the word plain text.
    if key.contains('"') {
        return false;
    }
    let value = value.replace('"', "");
    let list = || value.split(';').filter(|v| !v.is_empty());
    match key {
        "ext" => {
            let valid = |v: &str| {
                v.chars().count() <= MAX_EXT && v.chars().all(|c| c.is_alphanumeric() || "_-+".contains(c))
            };
            if list().next().is_none() || !list().all(valid) {
                return false;
            }
            list().for_each(|v| add_value(&mut filters.ext, v));
        }
        "type" => {
            let valid = |v: &str| TYPE_NAMES.iter().any(|(name, _)| *name == v);
            if list().next().is_none() || !list().all(valid) {
                return false;
            }
            list().for_each(|v| add_value(&mut filters.types, v));
        }
        "file" | "folder" if !value.is_empty() => return false,
        "file" => filters.file = true,
        "folder" => filters.folder = true,
        "in" => {
            let n = value.chars().count();
            if n == 0 || n > MAX_IN {
                return false;
            }
            add_value(&mut filters.within, &value);
        }
        _ => return false,
    }
    true
}

/// Adds a value once, up to [`MAX_VALUES`].
fn add_value(values: &mut Vec<String>, v: &str) {
    if values.len() < MAX_VALUES && !values.iter().any(|x| x == v) {
        values.push(v.to_string());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mime::Kind;

    fn text(q: &str) -> String {
        parse(q).text
    }

    #[test]
    fn plain_text_is_kept_as_typed_but_trimmed_and_lowercased() {
        assert_eq!(text("smoke test"), "smoke test");
        assert_eq!(text("  A  b  "), "a  b");
        assert_eq!(text("\"Tax Returns\""), "\"tax returns\"");
        assert!(parse("Report").filters.is_empty());
    }

    #[test]
    fn filter_words_leave_the_name_text_with_its_spacing() {
        let q = parse("smoke ext:pdf test");
        assert_eq!(q.text, "smoke test");
        assert_eq!(q.filters.ext, ["pdf"]);
        assert_eq!(text("ext:pdf  a  b"), "a  b");
        assert_eq!(text("a  b ext:pdf"), "a  b");
        assert_eq!(text("a ext:pdf  b"), "a b");
        assert_eq!(text("ext:pdf"), "");
    }

    #[test]
    fn keys_are_case_insensitive_and_values_lowercased() {
        let q = parse("EXT:PDF Type:Image FOLDER: In:Work");
        assert_eq!(q.filters.ext, ["pdf"]);
        assert_eq!(q.filters.types, ["image"]);
        assert!(q.filters.folder);
        assert_eq!(q.filters.within, ["work"]);
        assert_eq!(q.text, "");
    }

    #[test]
    fn values_split_at_semicolons_and_repeated_keys_add_up() {
        let q = parse("ext:pdf;odt; ext:md;pdf type:image;video");
        assert_eq!(q.filters.ext, ["pdf", "odt", "md"]);
        assert_eq!(q.filters.types, ["image", "video"]);
        let many = parse("ext:a;b;c;d;e;f;g;h;i;j");
        assert_eq!(many.filters.ext.len(), MAX_VALUES);
        assert_eq!(many.text, "");
    }

    #[test]
    fn invalid_values_and_unknown_keys_are_name_text() {
        for q in [
            "type:foo",
            "type:image;foo",
            "ext:",
            "ext:;",
            "ext:p.df",
            "ext:abcdefghijklmnopq",
            "file:foo",
            "folder:x",
            "in:",
            "re:invoice",
            "c:\\users",
            "\"ext:pdf\"",
        ] {
            let p = parse(q);
            assert!(p.filters.is_empty(), "{q}");
            assert_eq!(p.text, q.to_lowercase(), "{q}");
        }
        assert_eq!(parse("ext:abcdefghijklmnop").filters.ext.len(), 1);
        assert_eq!(
            parse("ext:c++;tar-gz;x_y;ü").filters.ext,
            ["c++", "tar-gz", "x_y", "ü"]
        );
        let long = format!("in:{}", "x".repeat(MAX_IN + 1));
        assert_eq!(parse(&long).text, long);
        assert_eq!(
            parse(&format!("in:{}", "x".repeat(MAX_IN))).filters.within.len(),
            1
        );
    }

    #[test]
    fn quotes_hold_spaces_and_an_unfinished_quote_runs_to_the_end() {
        let q = parse("budget in:\"Tax Returns\" ext:ods");
        assert_eq!(q.filters.within, ["tax returns"]);
        assert_eq!(q.filters.ext, ["ods"]);
        assert_eq!(q.text, "budget");
        let typing = parse("budget in:\"Tax Ret");
        assert_eq!(typing.filters.within, ["tax ret"]);
        assert_eq!(typing.text, "budget");
        assert_eq!(text("\"two words\" ext:pdf"), "\"two words\"");
        assert_eq!(text("\"unfinished ext:pdf"), "\"unfinished ext:pdf");
    }

    #[test]
    fn file_and_folder_take_only_the_empty_value() {
        assert!(parse("file:").filters.file);
        assert!(parse("folder:").filters.folder);
        let both = parse("file: folder:").filters;
        assert!(both.impossible());
    }

    #[test]
    fn the_query_is_cut_before_it_is_read() {
        let q = format!("{} ext:pdf", "a".repeat(250));
        // 250 + 5 characters: the cut leaves "ext:", which is name text.
        let p = parse(&q);
        assert!(p.filters.is_empty());
        assert_eq!(p.text, format!("{} ext:", "a".repeat(250)));
    }

    #[test]
    fn document_takes_presentations_and_spreadsheets() {
        let f = parse("type:document").filters;
        let mask = f.kind_mask();
        for k in [Kind::Document, Kind::Presentation, Kind::Spreadsheet] {
            assert_ne!(mask & k.bit(), 0);
        }
        assert_eq!(mask & Kind::Image.bit(), 0);
        assert_eq!(parse("report").filters.kind_mask(), 0);
    }

    #[test]
    fn admits_checks_every_filter_but_in() {
        let f = parse("ext:pdf type:document").filters;
        let doc = Kind::Document.bit();
        assert!(f.admits(false, "pdf", doc));
        assert!(!f.admits(false, "odt", doc));
        assert!(!f.admits(false, "pdf", 0));
        assert!(!f.admits(true, "pdf", doc));
        assert!(parse("folder:").filters.admits(true, "", 0));
        assert!(!parse("folder:").filters.admits(false, "", 0));
        assert!(!parse("file:").filters.admits(true, "", 0));
        assert!(parse("in:x").filters.admits(true, "", 0));
    }
}
