//! runner.rs
//!
//! What the KRunner runner sends and checks, apart from D-Bus itself: match ids, the
//! fields of each match, and the checks before a file is opened.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

use std::collections::HashMap;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use crate::content::{self, Shown};
use crate::mime::{self, CATEGORIES, MimeTable};
use crate::query::{Query, parse};
use crate::rules::Rules;
use crate::search::{Hit, search_query};
use crate::store::{Result, Store, fold_str};
use crate::{i18n, showable};

/// Results per `Match`.
pub const MATCHES: usize = 20;

/// The one action, as Baloo's runner offers it: id, message id, icon.
pub const OPEN_FOLDER: (&str, &str, &str) =
    ("openParentDir", "Open Containing Folder", "document-open-folder");

/// KRunner's `QueryMatch::CategoryRelevance` values that Baloo's runner uses.
pub const HIGHEST: i32 = 100;
pub const HIGH: i32 = 70;
pub const LOW: i32 = 30;

/// One result, as `org.kde.krunner1.Match` returns it (`a(sssida{sv})`).
#[derive(Debug, Clone, PartialEq)]
pub struct Item {
    pub id: String,
    pub text: String,
    pub icon: String,
    pub category_relevance: i32,
    pub relevance: f64,
    pub url: String,
    pub subtext: String,
    pub category: String,
}

/// `vesper:<incarnation>:<row>`. Rows are never reused and a rebuilt index has a new
/// incarnation, so an id never names another file; KRunner's launch counts hold these,
/// not paths.
pub fn match_id(incarnation: i64, row: i64) -> String {
    format!("vesper:{incarnation}:{row}")
}

/// The incarnation and row of a match id, if it is one of ours.
pub fn parse_id(id: &str) -> Option<(i64, i64)> {
    let rest = id.strip_prefix("vesper:")?;
    let (inc, row) = rest.split_once(':')?;
    let digits = |s: &str| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit() || b == b'-');
    if !digits(inc) || !digits(row) {
        return None;
    }
    Some((inc.parse().ok()?, row.parse().ok()?))
}

/// For a hit of `tier` (as in `search`) found by the name text `text`: Highest when
/// the name, or the name without its extension, is the text (as Baloo's runner); High
/// when the name or a word in it starts with the text; Low for a match by initials,
/// inside a word, or with a typo. A query of filters alone (no text) is High: the user asked for exactly that
/// set.
pub fn category_relevance(name: &str, text: &str, tier: u8) -> i32 {
    let name = fold_str(name);
    let text = fold_str(text.trim());
    if text.is_empty() {
        return HIGH;
    }
    let first_dot = name.split('.').next().unwrap_or(&name);
    let last_dot = name.rsplit_once('.').map_or(name.as_str(), |(b, _)| b);
    if name == text || first_dot == text || last_dot == text {
        HIGHEST
    } else if tier <= 1 {
        HIGH
    } else {
        LOW
    }
}

/// The folder shown under a result: `~` for the home folder, as Baloo's runner shows it.
pub fn subtext(dir: &Path, home: &Path) -> String {
    let shown = match dir.strip_prefix(home) {
        Ok(rest) if rest.as_os_str().is_empty() => PathBuf::from("~"),
        Ok(rest) => Path::new("~").join(rest),
        Err(_) => dir.to_path_buf(),
    };
    String::from_utf8_lossy(shown.as_os_str().as_bytes()).into_owned()
}

/// A `file://` URL for `path`, percent-encoding every byte but unreserved characters
/// and `/`, so any name (spaces, `#`, `%`, bytes that aren't UTF-8) survives.
pub fn file_url(path: &Path) -> String {
    let mut out = String::from("file://");
    for &b in path.as_os_str().as_bytes() {
        if b.is_ascii_alphanumeric() || b"-._~/".contains(&b) {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// What a result shows, for a file at `path`.
pub struct Look {
    pub icon: String,
    pub category: String,
}

/// The icon and translated category of a file or folder.
pub fn look(table: &MimeTable, path: &Path, is_dir: bool, size: i64) -> Look {
    let mime = if is_dir {
        mime::FOLDER
    } else {
        table.type_of(path.file_name().map_or(b"" as &[u8], |n| n.as_bytes()))
    };
    let (_, ctx, msgid) = CATEGORIES[mime::category(mime, is_dir, size)];
    Look {
        icon: table.icon_of(mime),
        category: i18n::tr(ctx, msgid),
    }
}

/// The results for `query` by name, best first. `rules` is the current policy; `home` is shown
/// as `~`.
pub fn matches(
    store: &Store,
    query: &str,
    rules: &Rules,
    table: &MimeTable,
    home: &Path,
    opens: bool,
) -> Result<Vec<Item>> {
    let Some(query) = asked(query) else {
        return Ok(Vec::new());
    };
    let names = by_name(store, &query, rules, opens)?;
    items(store, &query, content::merge(names, &[], MATCHES), table, home)
}

/// What is searched for, if anything: as Baloo's runner, a query starting with `=` is left to the
/// calculator.
pub fn asked(query: &str) -> Option<Query> {
    (!query.trim_start().starts_with('=')).then(|| parse(query))
}

/// The files and folders found by name.
pub fn by_name(store: &Store, query: &Query, rules: &Rules, opens: bool) -> Result<Vec<Hit>> {
    search_query(store, query, MATCHES, &|p| showable(rules, p), opens)
}

/// What is sent for the results `shown`. Those found by their text alone come after all others.
pub fn items(
    store: &Store,
    query: &Query,
    shown: Vec<Shown>,
    table: &MimeTable,
    home: &Path,
) -> Result<Vec<Item>> {
    let incarnation = store.incarnation()?;
    let one = |(rank, Shown { hit: h, snippet, .. }): (usize, Shown)| {
        let name = h
            .path
            .file_name()
            .map(|n| String::from_utf8_lossy(n.as_bytes()).into_owned())
            .unwrap_or_default();
        let look = look(table, &h.path, h.is_dir, h.size);
        let folder = h.path.parent().map(|d| subtext(d, home)).unwrap_or_default();
        let by_text = h.tier == content::CONTENT_TIER;
        Item {
            id: match_id(incarnation, h.id),
            category_relevance: if by_text {
                LOW
            } else {
                category_relevance(&name, &query.text, h.tier)
            },
            // The last by name has 0.56.
            relevance: if by_text { 0.5 } else { 0.75 } - 0.01 * rank as f64,
            url: file_url(&h.path),
            subtext: match snippet {
                // KRunner's own window shows a line that was cut off in a tooltip, where Qt takes
                // text with a tag in it for HTML, pictures from the web included.
                Some(text) => format!(
                    "\u{201c}{}\u{201d} \u{b7} {folder}",
                    text.replace('<', "\u{2039}")
                ),
                None => folder,
            },
            text: name,
            icon: look.icon,
            category: look.category,
        }
    };
    Ok(shown.into_iter().enumerate().map(one).collect())
}

/// Why `Run` opened nothing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refused {
    /// Not one of our ids.
    BadId,
    /// From another index (rebuilt since), or the row is gone.
    Stale,
    /// The current policy doesn't allow it, or a folder on the way changed.
    NotAllowed,
    /// The name is now another file, or nothing.
    Changed,
}

/// The path to open for match `id`, after checking again that it may be opened now:
/// the id is from this index and its row exists, the policy allows the path, its folder
/// resolves to itself, and the name is still the file that was indexed.
pub fn target(store: &Store, id: &str, rules: &Rules) -> Result<std::result::Result<PathBuf, Refused>> {
    let Some((incarnation, row)) = parse_id(id) else {
        return Ok(Err(Refused::BadId));
    };
    if incarnation != store.incarnation()? {
        return Ok(Err(Refused::Stale));
    }
    let Some(entry) = store.row(row)? else {
        return Ok(Err(Refused::Stale));
    };
    let Some(path) = store.path_of(row, &mut HashMap::new())? else {
        return Ok(Err(Refused::Stale));
    };
    if !rules.allows(&path) {
        return Ok(Err(Refused::NotAllowed));
    }
    let Some(meta) = std::fs::symlink_metadata(&path)
        .ok()
        // The inode, not the device number, which can change at boot.
        .filter(|m| m.ino() == entry.ino && m.is_dir() == entry.is_dir)
    else {
        return Ok(Err(Refused::Changed));
    };
    // A link opens what it points to: that must be allowed too.
    if meta.file_type().is_symlink() && !std::fs::canonicalize(&path).is_ok_and(|real| showable(rules, &real))
    {
        return Ok(Err(Refused::NotAllowed));
    }
    // A folder on the way replaced by a link: the path no longer leads where it did.
    if !showable(rules, &path) {
        return Ok(Err(Refused::NotAllowed));
    }
    Ok(Ok(path))
}
