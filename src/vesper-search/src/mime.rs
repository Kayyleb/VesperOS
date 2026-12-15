//! A file's type from its name, and the category and icon the launcher shows for it,
//! the way Baloo's runner does (so results look the same after the switch).
//!
//! The type comes from shared-mime-info's `globs2` table, by name only: the daemon never
//! reads a file's contents. Baloo's indexer also goes by name.

use std::fs;
use std::path::Path;

/// Where shared-mime-info keeps its tables.
pub const MIME_DIR: &str = "/usr/share/mime";

/// The type of a name no pattern matches.
pub const UNKNOWN: &str = "application/octet-stream";
/// The type of a folder.
pub const FOLDER: &str = "inode/directory";

struct Glob {
    weight: u32,
    mime: String,
    pattern: String,
    case_sensitive: bool,
}

/// The name patterns of shared-mime-info, and the icons it names.
#[derive(Default)]
pub struct MimeTable {
    globs: Vec<Glob>,
    icons: Vec<(String, String)>,
}

impl MimeTable {
    /// Reads `globs2` and `icons` from `dir`. Missing or unreadable tables give an empty
    /// table: every file is then of the unknown type.
    pub fn load(dir: &Path) -> MimeTable {
        let globs = fs::read(dir.join("globs2")).unwrap_or_default();
        let icons = fs::read(dir.join("icons")).unwrap_or_default();
        MimeTable::parse(&globs, &icons)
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
        for line in String::from_utf8_lossy(icons).lines() {
            if let Some((mime, icon)) = line.split_once(':') {
                if !mime.is_empty() && !icon.is_empty() {
                    table.icons.push((mime.to_string(), icon.to_string()));
                }
            }
        }
        table
    }

    /// The type of a file called `name`: of the patterns that match, the one with the
    /// highest weight, then the longest pattern (shared-mime-info's rule).
    pub fn type_of(&self, name: &[u8]) -> &str {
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

    /// The icon name for a type: the one `icons` lists, else the type with `/` as `-`
    /// (what `QMimeType::iconName()` gives).
    pub fn icon_of(&self, mime: &str) -> String {
        self.icons
            .iter()
            .find(|(m, _)| m == mime)
            .map_or_else(|| mime.replace('/', "-"), |(_, icon)| icon.clone())
    }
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
