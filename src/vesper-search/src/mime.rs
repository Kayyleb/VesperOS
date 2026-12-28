//! mime.rs
//!
//! A file's type from its name, and the category and icon the launcher shows for it,
//! the way Baloo's runner does (so results look the same after the switch).
//!
//! The type comes from shared-mime-info's `globs2` table, by name only: the daemon never
//! reads a file's contents. Baloo's indexer also goes by name.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

use std::cmp::Reverse;
use std::collections::HashMap;
use std::fs;
use std::path::Path;

/// Where shared-mime-info keeps its tables.
pub const MIME_DIR: &str = "/usr/share/mime";

/// The type of a name no pattern matches.
pub const UNKNOWN: &str = "application/octet-stream";
/// The type of a folder.
pub const FOLDER: &str = "inode/directory";

#[derive(Debug)]
struct Glob {
    weight: u32,
    mime: String,
    pattern: String,
    case_sensitive: bool,
}

/// The name patterns of shared-mime-info, and the icons it names.
#[derive(Debug, Default)]
pub struct MimeTable {
    globs: Vec<Glob>,
    icons: Vec<(String, String)>,
    /// The types each type is a kind of (`text/csv` is `text/plain`).
    parents: HashMap<String, Vec<String>>,
    /// Most patterns are a literal suffix (`*.pdf`, `*.tar.gz`): those are found by the
    /// name's suffixes from each `.` (lowercased, and as is for case-sensitive ones),
    /// so a lookup doesn't try every pattern. The index computes a type per file.
    suffixes: HashMap<String, Vec<usize>>,
    cs_suffixes: HashMap<String, Vec<usize>>,
    /// The other patterns, tried one by one.
    others: Vec<usize>,
    identity: i64,
}

impl MimeTable {
    /// Reads `globs2`, `icons` and `subclasses` from `dir`. Missing or unreadable tables give
    /// an empty table: every file is then of the unknown type.
    pub fn load(dir: &Path) -> MimeTable {
        let globs = fs::read(dir.join("globs2")).unwrap_or_default();
        let icons = fs::read(dir.join("icons")).unwrap_or_default();
        let subclasses = fs::read(dir.join("subclasses")).unwrap_or_default();
        MimeTable::parse(&globs, &icons).with_subclasses(&subclasses)
    }

    /// With the contents of `subclasses` (`type parent`). Lines that don't fit are skipped.
    pub fn with_subclasses(mut self, subclasses: &[u8]) -> MimeTable {
        for line in String::from_utf8_lossy(subclasses).lines() {
            if let Some((mime, parent)) = line.split_once(' ') {
                self.parents
                    .entry(mime.to_string())
                    .or_default()
                    .push(parent.trim().to_string());
            }
        }
        self
    }

    /// Whether the type `mime` is `other` or a kind of it, over any number of steps.
    pub fn is_a(&self, mime: &str, other: &str) -> bool {
        let mut seen = vec![mime];
        let mut next = 0;
        while let Some(&at) = seen.get(next) {
            if at == other {
                return true;
            }
            for parent in self.parents.get(at).into_iter().flatten() {
                // A damaged table may go round in a circle.
                if !seen.contains(&parent.as_str()) {
                    seen.push(parent);
                }
            }
            next += 1;
        }
        false
    }

    /// From the contents of `globs2` (`weight:type:pattern[:flags]`) and `icons`
    /// (`type:icon`). Lines that don't fit are skipped.
    pub fn parse(globs2: &[u8], icons: &[u8]) -> MimeTable {
        let mut table = MimeTable::default();
        for line in String::from_utf8_lossy(globs2).lines() {
            if line.starts_with('#') {
                continue;
            }
            let mut parts = line.splitn(4, ':');
            let (Some(weight), Some(mime), Some(pattern)) = (parts.next(), parts.next(), parts.next()) else {
                continue;
            };
            let Ok(weight) = weight.parse() else {
                continue;
            };
            if mime.is_empty() || pattern.is_empty() {
                continue;
            }
            let case_sensitive = parts.next().is_some_and(|f| f.split(',').any(|f| f == "cs"));
            table.globs.push(Glob {
                weight,
                mime: mime.to_string(),
                pattern: if case_sensitive {
                    pattern.to_string()
                } else {
                    pattern.to_lowercase()
                },
                case_sensitive,
            });
        }
        for (i, g) in table.globs.iter().enumerate() {
            let literal = g
                .pattern
                .strip_prefix('*')
                .filter(|rest| rest.starts_with('.') && !rest.contains(['*', '?', '[']));
            match literal {
                Some(rest) if g.case_sensitive => {
                    table.cs_suffixes.entry(rest.to_string()).or_default().push(i)
                }
                Some(rest) => table.suffixes.entry(rest.to_string()).or_default().push(i),
                None => table.others.push(i),
            }
        }
        table.identity = fnv1a(globs2);
        for line in String::from_utf8_lossy(icons).lines() {
            if let Some((mime, icon)) = line.split_once(':') {
                if !mime.is_empty() && !icon.is_empty() {
                    table.icons.push((mime.to_string(), icon.to_string()));
                }
            }
        }
        table
    }

    /// The tables at `/usr/share/mime`.
    pub fn system() -> MimeTable {
        MimeTable::load(Path::new(MIME_DIR))
    }

    /// A number that changes when `globs2` does (a hash of its contents), so an index
    /// can tell that the types it stored are out of date.
    pub fn identity(&self) -> i64 {
        self.identity
    }

    /// The type of a file called `name`: of the patterns that match, the one with the
    /// highest weight, then the longest pattern, then the first listed
    /// (shared-mime-info's rule).
    pub fn type_of(&self, name: &[u8]) -> &str {
        let name = String::from_utf8_lossy(name);
        let lower = name.to_lowercase();
        let mut matched: Vec<usize> = Vec::new();
        for (subject, map) in [(lower.as_str(), &self.suffixes), (&*name, &self.cs_suffixes)] {
            if map.is_empty() {
                continue;
            }
            for (at, _) in subject.match_indices('.') {
                if let Some(found) = map.get(&subject[at..]) {
                    matched.extend(found);
                }
            }
        }
        for &i in &self.others {
            let g = &self.globs[i];
            let subject = if g.case_sensitive { &*name } else { &lower };
            if glob_match(g.pattern.as_bytes(), subject.as_bytes()) {
                matched.push(i);
            }
        }
        matched
            .into_iter()
            .max_by_key(|&i| (self.globs[i].weight, self.globs[i].pattern.len(), Reverse(i)))
            .map_or(UNKNOWN, |i| &self.globs[i].mime)
    }

    /// `type_of` by trying every pattern in turn: what the suffix tables must agree with.
    #[doc(hidden)]
    pub fn type_of_slowly(&self, name: &[u8]) -> &str {
        let name = String::from_utf8_lossy(name);
        let lower = name.to_lowercase();
        let mut best: Option<&Glob> = None;
        for g in &self.globs {
            let subject = if g.case_sensitive { &*name } else { &lower };
            if !glob_match(g.pattern.as_bytes(), subject.as_bytes()) {
                continue;
            }
            let better = match best {
                None => true,
                Some(b) => (g.weight, g.pattern.len()) > (b.weight, b.pattern.len()),
            };
            if better {
                best = Some(g);
            }
        }
        best.map_or(UNKNOWN, |g| &g.mime)
    }

    /// The kinds of a file as a bit set ([`Kind::bit`]), as the runner's category sees
    /// them: none for a folder or an empty file.
    pub fn kind_bits(&self, name: &[u8], is_dir: bool, size: i64) -> i64 {
        if is_dir || size == 0 {
            return 0;
        }
        kinds(self.type_of(name)).iter().fold(0, |bits, k| bits | k.bit())
    }

    /// The icon name for a type: the one `icons` lists, else the type with `/` as `-`
    /// (what `QMimeType::iconName()` gives).
    pub fn icon_of(&self, mime: &str) -> String {
        self.icons
            .iter()
            .find(|(m, _)| m == mime)
            .map_or_else(|| mime.replace('/', "-"), |(_, icon)| icon.clone())
    }
}

/// 64-bit FNV-1a: small, and stable across Rust versions (unlike std's hasher).
fn fnv1a(bytes: &[u8]) -> i64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    h as i64
}

/// `*`, `?` and `[...]` (with `!` or `^` to negate and `a-z` ranges), on bytes.
fn glob_match(pattern: &[u8], name: &[u8]) -> bool {
    let (mut p, mut n) = (0, 0);
    // Where to go back to after a `*`: the pattern after it, and the name position.
    let mut star: Option<(usize, usize)> = None;
    while n < name.len() {
        if p < pattern.len() {
            match pattern[p] {
                b'*' => {
                    star = Some((p + 1, n));
                    p += 1;
                    continue;
                }
                b'?' => {
                    p += 1;
                    n += 1;
                    continue;
                }
                b'[' => {
                    if let Some((matched, end)) = class(&pattern[p..], name[n]) {
                        if matched {
                            p += end;
                            n += 1;
                            continue;
                        }
                    } else if name[n] == b'[' {
                        // An unclosed `[` is a plain character.
                        p += 1;
                        n += 1;
                        continue;
                    }
                }
                c if c == name[n] => {
                    p += 1;
                    n += 1;
                    continue;
                }
                _ => {}
            }
        }
        match star {
            Some((sp, sn)) => {
                star = Some((sp, sn + 1));
                p = sp;
                n = sn + 1;
            }
            None => return false,
        }
    }
    pattern[p..].iter().all(|&c| c == b'*')
}

/// Matches `c` against the class at the start of `pattern` (`[...]`). Returns whether it
/// matched and the class's length, or None if the class isn't closed.
fn class(pattern: &[u8], c: u8) -> Option<(bool, usize)> {
    let mut i = 1;
    let negate = matches!(pattern.get(i), Some(b'!' | b'^'));
    if negate {
        i += 1;
    }
    let mut matched = false;
    let mut first = true;
    loop {
        let &x = pattern.get(i)?;
        if x == b']' && !first {
            return Some((matched != negate, i + 1));
        }
        first = false;
        if pattern.get(i + 1) == Some(&b'-') && pattern.get(i + 2).is_some_and(|&y| y != b']') {
            let y = pattern[i + 2];
            matched |= x <= c && c <= y;
            i += 3;
        } else {
            matched |= x == c;
            i += 1;
        }
    }
}

/// Baloo's file types, from KFileMetaData.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Archive,
    Audio,
    Video,
    Image,
    Document,
    Spreadsheet,
    Presentation,
    Text,
    Folder,
}

impl Kind {
    /// The kind's bit in the index's `kinds` column (folders are never stored there).
    pub fn bit(self) -> i64 {
        1 << self as i64
    }
}

/// The kinds a `type:` filter names, with the file kinds each takes: `document` also
/// takes presentations and spreadsheets.
pub const TYPE_NAMES: &[(&str, &[Kind])] = &[
    (
        "document",
        &[Kind::Document, Kind::Presentation, Kind::Spreadsheet],
    ),
    ("image", &[Kind::Image]),
    ("audio", &[Kind::Audio]),
    ("video", &[Kind::Video]),
    ("archive", &[Kind::Archive]),
    ("text", &[Kind::Text]),
    ("presentation", &[Kind::Presentation]),
    ("spreadsheet", &[Kind::Spreadsheet]),
];

/// Baloo's table of types by exact mime type (from its `typesForMimeType`).
const KINDS: &[(&str, &[Kind])] = {
    use Kind::*;
    &[
        ("text/plain", &[Document]),
        ("application/msword", &[Document]),
        ("application/x-scribus", &[Document]),
        ("application/pdf", &[Document]),
        ("application/postscript", &[Document]),
        ("application/x-dvi", &[Document]),
        ("application/rtf", &[Document]),
        ("application/epub+zip", &[Document]),
        ("application/vnd.amazon.mobi8-ebook", &[Document]),
        ("application/x-mobipocket-ebook", &[Document]),
        ("application/vnd.comicbook-rar", &[Document]),
        ("application/vnd.comicbook+zip", &[Document]),
        ("application/x-cb7", &[Document]),
        ("application/x-cbt", &[Document]),
        ("application/wps-office.doc", &[Document]),
        ("application/wps-office.xls", &[Document, Spreadsheet]),
        ("application/wps-office.pot", &[Document, Presentation]),
        ("application/wps-office.wps", &[Document]),
        ("application/wps-office.docx", &[Document]),
        ("application/wps-office.xlsx", &[Document, Spreadsheet]),
        ("application/wps-office.pptx", &[Document, Presentation]),
        ("text/markdown", &[Document]),
        ("image/vnd.djvu+multipage", &[Document]),
        ("application/x-lyx", &[Document]),
        (
            "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            &[Spreadsheet],
        ),
        ("application/vnd.oasis.opendocument.spreadsheet", &[Spreadsheet]),
        (
            "application/vnd.openxmlformats-officedocument.presentationml.presentation",
            &[Presentation],
        ),
        (
            "application/vnd.openxmlformats-officedocument.presentationml.slideshow",
            &[Presentation],
        ),
        (
            "application/vnd.openxmlformats-officedocument.presentationml.template",
            &[Presentation],
        ),
        ("application/vnd.oasis.opendocument.presentation", &[Presentation]),
        ("application/gzip", &[Archive]),
        ("application/x-tar", &[Archive]),
        ("application/x-tarz", &[Archive]),
        ("application/x-arc", &[Archive]),
        ("application/x-archive", &[Archive]),
        ("application/x-bzip", &[Archive]),
        ("application/x-cpio", &[Archive]),
        ("application/x-lha", &[Archive]),
        ("application/x-lhz", &[Archive]),
        ("application/x-lrzip", &[Archive]),
        ("application/x-lz4", &[Archive]),
        ("application/x-lzip", &[Archive]),
        ("application/x-lzma", &[Archive]),
        ("application/x-lzop", &[Archive]),
        ("application/x-7z-compressed", &[Archive]),
        ("application/x-ace", &[Archive]),
        ("application/x-astrotite-afa", &[Archive]),
        ("application/x-alz", &[Archive]),
        ("application/vnd.android.package-archive", &[Archive]),
        ("application/x-arj", &[Archive]),
        ("application/vnd.ms-cab-compressed", &[Archive]),
        ("application/x-cfs-compressed", &[Archive]),
        ("application/x-dar", &[Archive]),
        ("application/x-lzh", &[Archive]),
        ("application/x-lzx", &[Archive]),
        ("application/vnd.rar", &[Archive]),
        ("application/x-stuffit", &[Archive]),
        ("application/x-stuffitx", &[Archive]),
        ("application/x-tzo", &[Archive]),
        ("application/x-ustar", &[Archive]),
        ("application/x-xar", &[Archive]),
        ("application/x-xz", &[Archive]),
        ("application/x-zoo", &[Archive]),
        ("application/zip", &[Archive]),
        ("application/zlib", &[Archive]),
        ("application/zstd", &[Archive]),
    ]
};

/// The types Baloo gives a file of type `mime` (its `typesForMimeType`).
pub fn kinds(mime: &str) -> Vec<Kind> {
    let mut out = Vec::new();
    for (prefix, kind) in [
        ("audio/", Kind::Audio),
        ("video/", Kind::Video),
        ("image/", Kind::Image),
        ("text/", Kind::Text),
    ] {
        if mime.starts_with(prefix) {
            out.push(kind);
        }
    }
    if mime.contains("document") {
        out.push(Kind::Document);
    }
    if mime.contains("powerpoint") {
        out.extend([Kind::Presentation, Kind::Document]);
    }
    if mime.contains("excel") {
        out.extend([Kind::Spreadsheet, Kind::Document]);
    }
    if mime.starts_with("application/x-") && mime.ends_with("-compressed-tar") {
        out.push(Kind::Archive);
    }
    for (m, ks) in KINDS {
        if *m == mime {
            out.extend_from_slice(ks);
        }
    }
    out
}

/// The categories of Baloo's runner, in the order it checks them. Each holds the
/// message id (English) and its gettext context, if any.
pub const CATEGORIES: &[(Option<Kind>, Option<&str>, &str)] = &[
    (
        Some(Kind::Audio),
        Some("Audio files; translate this as a plural noun in languages with a plural form of the word"),
        "Audio",
    ),
    (Some(Kind::Image), None, "Images"),
    (Some(Kind::Video), None, "Videos"),
    (Some(Kind::Spreadsheet), None, "Spreadsheets"),
    (Some(Kind::Presentation), None, "Presentations"),
    (Some(Kind::Folder), None, "Folders"),
    (Some(Kind::Document), None, "Documents"),
    (Some(Kind::Archive), None, "Archives"),
    (Some(Kind::Text), None, "Texts"),
    (None, None, "Files"),
];

/// The category Baloo's runner shows a result in, as an index into [`CATEGORIES`]:
/// the first in its order that the file has. An empty file has no type (Files).
pub fn category(mime: &str, is_dir: bool, size: i64) -> usize {
    let kinds = if is_dir {
        vec![Kind::Folder]
    } else if size == 0 {
        Vec::new()
    } else {
        kinds(mime)
    };
    CATEGORIES
        .iter()
        .position(|(k, _, _)| k.is_none_or(|k| kinds.contains(&k)))
        .unwrap_or(CATEGORIES.len() - 1)
}
