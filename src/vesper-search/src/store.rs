//! store.rs
//!
//! The index: one SQLite database in WAL mode.
//!
//! Every file and folder is a row in `entries`, stored as a parent id plus its name, so a
//! rename changes one row. An indexed root has parent 0 and its full path as its name.
//! `names` is an FTS5 trigram index over the folded names (`fold`), kept in step by triggers.
//! Each crawl has a generation number: rows it doesn't see keep an older one and are
//! swept when it finishes, so a crawl that is killed midway is simply redone.
//!
//! Author: Kayyleb
//! Created: 2026-12-10
//! License: GPL-3.0-or-later

use std::cell::{Cell, OnceCell};
use std::collections::HashMap;
use std::ffi::{CString, OsStr, OsString};
use std::fmt;
use std::fs::{self, File, OpenOptions, Permissions};
use std::io::{self, Read};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use rusqlite::types::Value;
use rusqlite::{Connection, ErrorCode, OpenFlags, OptionalExtension, params, params_from_iter};

use crate::mime::MimeTable;
use crate::query::Filters;
use crate::text_search::{Gate, Key};

/// Bumped when the schema changes; an index with another version is rebuilt.
pub const SCHEMA_VERSION: i64 = 7;

/// Marks the names index stale in the same transaction whenever a name leaves `entries`, by
/// whatever path (`Store::clean_names`). A temporary trigger, made for each connection that
/// writes, so an index made before it needs no other schema.
const STALE_TRIGGERS: &str = "
CREATE TEMP TRIGGER names_stale_ad AFTER DELETE ON main.entries BEGIN
    UPDATE meta SET value = 1 WHERE key = 'stale' AND value != 1;
END;
CREATE TEMP TRIGGER names_stale_au AFTER UPDATE OF raw ON main.entries
    WHEN old.raw != new.raw BEGIN
    UPDATE meta SET value = 1 WHERE key = 'stale' AND value != 1;
END;
";

/// The FTS5 index of the names, for [`Store::clean_names`].
const NAMES: FtsIndex = FtsIndex {
    schema: "main",
    table: "names",
};

/// The row of a made-up name that [`Store::clean_names`] adds to `names` while it works.
/// `entries` has none with it (they number from 1), so no search shows it.
const FILLER: i64 = 0;

/// How often [`Store::checkpoint`] tries, with longer waits between, before a reader wins.
const TRIES: u32 = 5;

/// At most one clean-up of the names index begins in this time ([`Store::names_due`]), and one of
/// the texts' ([`Store::texts_due`]).
pub const CLEAN_EVERY: Duration = Duration::from_secs(7 * 24 * 3600);

/// The most work one clean-up may do ([`Store::clean_fts`]), as rows of FTS5's tables, a page
/// each, written or deleted per page the index had when it began. Undisturbed it takes 3 to 4.
const CLEAN_WORK: i64 = 8;
/// The key in `meta` that says that the last clean-up ended at its cap, or merged without the
/// index's top level ([`tops`]): notes of deleted texts may still be there.
pub(crate) const CUT_SHORT: &str = "cut_short";
/// What a clean-up may do besides, for a small index.
const CLEAN_WORK_MIN: i64 = 1000;

/// How often one clean-up may begin writing the file anew ([`Store::rewrite`]): stopped that
/// often, it waits for the next.
const REWRITES: i64 = 3;

/// Free disk space [`Store::rewrite`] leaves alone.
const SPACE_MARGIN: u64 = 256 << 20;

/// The files SQLite keeps beside a database, by suffix.
pub const SIDE_FILES: [&str; 3] = ["-wal", "-shm", "-journal"];

/// SQLite's `application_id` for a vesper-search names index ("VSR1"), so a file that
/// isn't one is never replaced. The content index has its own (`content::APPLICATION_ID`).
pub const APPLICATION_ID: i32 = 0x5653_5231;

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS excludes(path BLOB PRIMARY KEY);
CREATE TABLE IF NOT EXISTS roots(path BLOB PRIMARY KEY);
CREATE TABLE IF NOT EXISTS entries(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    parent INTEGER NOT NULL,
    raw BLOB NOT NULL,
    lname TEXT NOT NULL,
    is_dir INTEGER NOT NULL,
    size INTEGER NOT NULL,
    mtime INTEGER NOT NULL,
    gen INTEGER NOT NULL,
    ino INTEGER NOT NULL DEFAULT 0,
    dev INTEGER NOT NULL DEFAULT 0,
    ext TEXT NOT NULL,
    kinds INTEGER NOT NULL,
    initials TEXT NOT NULL,
    UNIQUE(parent, raw));
CREATE TABLE IF NOT EXISTS dirty(id INTEGER PRIMARY KEY);
CREATE INDEX IF NOT EXISTS entries_lname ON entries(lname);
CREATE INDEX IF NOT EXISTS entries_gen ON entries(gen);
CREATE INDEX IF NOT EXISTS entries_dir ON entries(is_dir, mtime, id);
CREATE INDEX IF NOT EXISTS entries_ext ON entries(ext, mtime, id);
CREATE INDEX IF NOT EXISTS entries_initials ON entries(initials);
CREATE TABLE IF NOT EXISTS entry_kinds(
    kind INTEGER NOT NULL,
    mtime INTEGER NOT NULL,
    id INTEGER NOT NULL,
    PRIMARY KEY(kind, mtime, id)) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS opens(id INTEGER PRIMARY KEY, score REAL NOT NULL, at INTEGER NOT NULL);
CREATE VIRTUAL TABLE IF NOT EXISTS names
    USING fts5(lname, content='entries', content_rowid='id', tokenize='trigram');
CREATE TRIGGER IF NOT EXISTS entries_ai AFTER INSERT ON entries BEGIN
    INSERT INTO names(rowid, lname) VALUES (new.id, new.lname);
END;
CREATE TRIGGER IF NOT EXISTS entries_ad AFTER DELETE ON entries BEGIN
    INSERT INTO names(names, rowid, lname) VALUES ('delete', old.id, old.lname);
END;
CREATE TRIGGER IF NOT EXISTS entries_au AFTER UPDATE OF lname ON entries BEGIN
    INSERT INTO names(names, rowid, lname) VALUES ('delete', old.id, old.lname);
    INSERT INTO names(rowid, lname) VALUES (new.id, new.lname);
END;
CREATE TRIGGER IF NOT EXISTS entries_kinds_ai AFTER INSERT ON entries WHEN new.kinds != 0 BEGIN
    INSERT INTO entry_kinds(kind, mtime, id)
        SELECT b, new.mtime, new.id FROM (SELECT column1 AS b FROM (VALUES KIND_BITS)) WHERE new.kinds & b;
END;
CREATE TRIGGER IF NOT EXISTS entries_kinds_ad AFTER DELETE ON entries WHEN old.kinds != 0 BEGIN
    DELETE FROM entry_kinds WHERE mtime = old.mtime AND id = old.id
        AND kind IN (SELECT b FROM (SELECT column1 AS b FROM (VALUES KIND_BITS)) WHERE old.kinds & b);
END;
CREATE TRIGGER IF NOT EXISTS entries_kinds_au AFTER UPDATE OF kinds, mtime ON entries
    WHEN old.kinds != new.kinds OR old.mtime != new.mtime BEGIN
    DELETE FROM entry_kinds WHERE mtime = old.mtime AND id = old.id
        AND kind IN (SELECT b FROM (SELECT column1 AS b FROM (VALUES KIND_BITS)) WHERE old.kinds & b);
    INSERT INTO entry_kinds(kind, mtime, id)
        SELECT b, new.mtime, new.id FROM (SELECT column1 AS b FROM (VALUES KIND_BITS)) WHERE new.kinds & b;
END;
CREATE TRIGGER IF NOT EXISTS entries_opens_ad AFTER DELETE ON entries BEGIN
    DELETE FROM opens WHERE id = old.id;
END;
";

/// An open's weight halves every 14 days (step 2d-3).
pub const OPENS_HALF_LIFE: i64 = 14 * 86_400;
/// A decayed score below this counts as 0, and its row is deleted: one open fades out
/// after about 61 days.
pub const OPENS_FLOOR: f64 = 0.05;
/// At most this many rows in `opens`; past it the lowest decayed scores go.
pub const OPENS_MAX: usize = 2000;

/// A score set to `score` at `at`, decayed to `now` (Unix seconds); 0 below
/// [`OPENS_FLOOR`]. A time after `now` (the clock went back) counts as `now`.
pub fn decayed(score: f64, at: i64, now: i64) -> f64 {
    let age = now.saturating_sub(at).max(0) as f64;
    let s = score * 0.5f64.powf(age / OPENS_HALF_LIFE as f64);
    if s.is_finite() && s >= OPENS_FLOOR { s } else { 0.0 }
}

/// Now, in Unix seconds (0 if the clock is before 1970).
pub fn unix_now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_secs() as i64)
}

/// The bits a `kinds` value can hold (one per `mime::Kind` but folders), for the
/// triggers that keep `entry_kinds` in step with `entries`.
const KIND_BITS: &str = "(1), (2), (4), (8), (16), (32), (64), (128)";

#[derive(Debug)]
pub enum Error {
    Sql(rusqlite::Error),
    Io(io::Error),
    /// The index was made by another schema version.
    OldSchema,
    /// This SQLite lacks FTS5, its trigram tokenizer or secure-delete (needs 3.42 or newer).
    Unsupported,
    /// The file exists and is not a vesper-search index; it is left alone.
    NotAnIndex,
    /// The index's folder (or the index) belongs to someone else, or others can write
    /// to it, so they could swap the files under us.
    UnsafeFolder,
    /// Another process (the search service, or another `index`) is writing the index.
    InUse,
}

impl Error {
    /// For the daemon's log: no file names (SQLite's open errors carry the path).
    pub fn private(&self) -> String {
        match self {
            Error::Sql(rusqlite::Error::SqliteFailure(e, _)) => {
                format!("index database: {:?} ({})", e.code, e.extended_code)
            }
            Error::Sql(_) => "index database: error".into(),
            Error::Io(e) => format!("index database: {:?}", e.kind()),
            other => other.to_string(),
        }
    }

    /// True when the database can't be used and should be deleted and rebuilt.
    pub fn needs_rebuild(&self) -> bool {
        match self {
            Error::OldSchema => true,
            Error::Sql(rusqlite::Error::SqliteFailure(e, _)) => {
                matches!(e.code, ErrorCode::DatabaseCorrupt | ErrorCode::NotADatabase)
            }
            // SQLite keeps no checksums: damage may leave a row that isn't what was stored.
            Error::Sql(rusqlite::Error::Utf8Error(..) | rusqlite::Error::InvalidColumnType(..)) => true,
            _ => false,
        }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Sql(e) => write!(f, "index database: {e}"),
            Error::Io(e) => write!(f, "index database: {e}"),
            Error::OldSchema => write!(f, "index database: made by another version"),
            Error::NotAnIndex => {
                write!(
                    f,
                    "the index file, or one beside it, exists and is not a vesper-search index; left it alone"
                )
            }
            Error::InUse => write!(
                f,
                "the index is being written by another process (the search service?)"
            ),
            Error::UnsafeFolder => write!(
                f,
                "the index folder must belong to you and not be writable by others"
            ),
            Error::Unsupported => {
                write!(
                    f,
                    "this SQLite lacks FTS5 with trigrams and secure-delete (needs SQLite 3.42 or newer)"
                )
            }
        }
    }
}

impl std::error::Error for Error {}

impl From<rusqlite::Error> for Error {
    fn from(e: rusqlite::Error) -> Self {
        Error::Sql(e)
    }
}

impl From<io::Error> for Error {
    fn from(e: io::Error) -> Self {
        Error::Io(e)
    }
}

pub type Result<T> = std::result::Result<T, Error>;

/// A possible search result, before its path is known.
#[derive(Debug, Clone)]
pub struct Candidate {
    pub id: i64,
    pub lname: String,
    pub is_dir: bool,
    pub mtime: i64,
    pub size: i64,
    pub ext: String,
    pub kinds: i64,
}

/// How much of a name a text is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Named {
    /// All of it.
    Whole,
    /// All but the extension (a file's: `ext_of`).
    Stem,
    /// Part of it, or nothing.
    Part,
}

impl Candidate {
    /// How much of this name the folded `text` is.
    pub fn named(&self, text: &str) -> Named {
        let rest = self.lname.strip_prefix(text);
        if rest == Some("") {
            Named::Whole
        } else if !self.ext.is_empty() && rest.and_then(|r| r.strip_prefix('.')) == Some(&self.ext) {
            Named::Stem
        } else {
            Named::Part
        }
    }
}

/// The columns of a [`Candidate`], from `entries e`.
const CANDIDATE: &str = "e.id, e.lname, e.is_dir, e.mtime, e.size, e.ext, e.kinds";

/// A merge of segments that FTS5 has begun and not finished.
#[derive(Debug, PartialEq, Eq)]
struct Merge {
    inputs: usize,
    first_input: i64,
    output: i64,
}

impl Merge {
    /// Tells it from any later merge: a segment number is used again only once it is free,
    /// and the two aren't free at once while there is what they were merged into.
    fn id(&self) -> i64 {
        (self.first_input << 16) | self.output
    }
}

/// The levels of an FTS5 index, from its structure record: 4 bytes of a counter, then numbers
/// (levels, segments, a write counter; for each level how many of its segments are being merged,
/// how many it has, and for each its number, first and last page). For each level, how many are
/// being merged and the numbers of all. None if it doesn't read as that.
fn levels(record: &[u8]) -> Option<Vec<(usize, Vec<i64>)>> {
    let mut rest = record.get(4..)?;
    // The form for `contentless_delete` tables, which has more numbers.
    if rest.starts_with(&[0xFF, 0, 0, 1]) {
        return None;
    }
    // SQLite's variable-length integer.
    let mut number = || -> Option<i64> {
        let mut v = 0i64;
        for i in 0..9 {
            let (&b, tail) = rest.split_first()?;
            rest = tail;
            if i == 8 {
                return Some((v << 8) | i64::from(b));
            }
            v = (v << 7) | i64::from(b & 0x7F);
            if b < 0x80 {
                return Some(v);
            }
        }
        None
    };
    let (levels, _segments, _writes) = (number()?, number()?, number()?);
    let mut all: Vec<(usize, Vec<i64>)> = Vec::new();
    for _ in 0..levels {
        let (merging, count) = (number()?, number()?);
        let mut ids = Vec::new();
        for _ in 0..count {
            ids.push(number()?);
            number()?;
            number()?;
        }
        all.push((usize::try_from(merging).ok()?, ids));
    }
    Some(all)
}

/// Whether the top level of an FTS5 index has a segment. A merge into it leaves out FTS5's notes
/// of what was deleted; one into a lower level copies them, as if older segments might come after
/// it. A full merge goes to the top, unless all segments were on one lower level already, with
/// empty ones above: a large text can bring older segments down to its own.
fn tops(record: &[u8]) -> bool {
    levels(record).is_some_and(|all| all.last().is_some_and(|(_, ids)| !ids.is_empty()))
}

/// The merges under way in an FTS5 index, from its structure record. The output is the last
/// segment of the next level. None if it doesn't read as that.
fn merges(record: &[u8]) -> Option<Vec<Merge>> {
    let all = levels(record)?;
    let mut out = Vec::new();
    for (i, (inputs, ids)) in all.iter().enumerate() {
        if *inputs > 0 {
            out.push(Merge {
                inputs: *inputs,
                first_input: *ids.first()?,
                output: *all.get(i + 1)?.1.last()?,
            });
        }
    }
    Some(out)
}

/// Bytes free for this user on the disk that holds `folder`.
fn free_space(folder: &Path) -> Result<u64> {
    let path = std::ffi::CString::new(folder.as_os_str().as_bytes())
        .map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
    // SAFETY: zero is a valid value of every field of the plain struct.
    let mut st: libc::statvfs = unsafe { std::mem::zeroed() };
    // SAFETY: a valid C string and a valid struct to fill.
    if unsafe { libc::statvfs(path.as_ptr(), &mut st) } != 0 {
        return Err(io::Error::last_os_error().into());
    }
    // The fields' types differ between systems.
    #[allow(clippy::unnecessary_cast)]
    Ok((st.f_bavail as u64).saturating_mul(st.f_frsize as u64))
}

/// An FTS5 table that [`Store::clean_fts`] can clean, in a schema whose `meta` keeps its
/// state.
pub(crate) struct FtsIndex {
    pub schema: &'static str,
    pub table: &'static str,
}

/// What `meta` says of an FTS5 index.
pub(crate) struct FtsState {
    /// Words were deleted since the last clean-up began, so page keys may still hold some.
    pub stale: bool,
    /// A clean-up is under way.
    pub cleaning: bool,
}

/// How far a clean-up of an FTS5 index is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Cleaning {
    /// Another step is needed.
    More,
    /// Finished, and no trace is left (or there was nothing to do).
    Clean,
    /// Ended with traces left: something was deleted meanwhile, or it reached its cap. They
    /// wait for the next clean-up, not to be begun at once.
    Owed,
}

/// What became of writing the names index's file anew ([`Store::rewrite`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Rewrite {
    Done,
    /// Stopped halfway, the file as it was: to be tried again, or, after a few times, left for
    /// the next clean-up.
    Stopped,
    /// Not enough free disk space: left for the next clean-up.
    NoSpace,
}

impl FtsState {
    pub fn any(&self) -> bool {
        self.stale || self.cleaning
    }
}

pub struct Store {
    /// Lets the search thread at the text index while it is attached here (the daemon's writer).
    /// Before `conn`, so that a store that is dropped closes that thread's connection first.
    pub(crate) key: OnceCell<Key>,
    pub(crate) conn: Connection,
    /// Rows were deleted since `take_deleted` was last called.
    deleted: Cell<bool>,
    /// Gives each file its kinds (`kinds` column); empty for a read-only store.
    mime: Arc<MimeTable>,
    /// The content index is attached as schema `content` (`content.rs`).
    pub(crate) content: Cell<bool>,
    /// The notes of what changed for it are attached too, as schema `notes`.
    pub(crate) notes: Cell<bool>,
    /// The index's folder, for a writer of a file.
    folder: Option<PathBuf>,
}

/// The columns derived from a name, written by every row writer so walks, crawls and
/// live renames agree.
struct Derived {
    lname: String,
    ext: String,
    kinds: i64,
    initials: String,
}

/// What the live index knows of a row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Row {
    pub id: i64,
    pub parent: i64,
    pub is_dir: bool,
    /// The inode number when it was last seen; 0 if not known.
    pub ino: u64,
    /// The filesystem's device number when it was last seen. Not compared: the same
    /// filesystem can get another number at the next boot (disks found in another order,
    /// btrfs, LVM), so the inode alone tells a replaced file or folder.
    pub dev: u64,
}

/// What `lstat` said about an entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Stat {
    pub dev: u64,
    pub is_dir: bool,
    pub size: i64,
    pub mtime: i64,
    pub ino: u64,
}

/// The result of `put`.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Put {
    pub id: i64,
    /// A new row: there was none, or the old one was a folder that is now another
    /// folder (another inode) or a file, or a file that is now a folder; the old row
    /// was deleted with its subtree.
    pub fresh: bool,
    /// Folders deleted on the way (their watches must go).
    pub gone_dirs: Vec<i64>,
}

/// The rows below `?1` (not `?1` itself), as the recursive table `sub`.
const SUBTREE: &str = "sub(id) AS (
    SELECT id FROM entries WHERE parent = ?1
    UNION ALL SELECT e.id FROM entries e JOIN sub ON e.parent = sub.id)";

/// Lossy UTF-8 form of a name, folded as it is searched ([`fold_str`]).
pub fn fold(raw: &[u8]) -> String {
    fold_str(&String::from_utf8_lossy(raw))
}

/// Text folded as the index searches it: names, initials and queries alike.
pub fn fold_str(text: &str) -> String {
    text.chars().flat_map(fold_char).collect()
}

/// One character folded: Rust's lowercasing, one character at a time (so `Σ` is always
/// `σ`, never the final `ς`), with `İ` as plain `i`, then the lowercase forms SQLite's
/// FTS5 folds further. The trigram index folds what it is given; folding the same way
/// here means a name matches text the same through trigrams (3 characters or more)
/// and through `lname` and the initials (shorter text). The forms are those where
/// SQLite 3.46's fold differs from Rust's lowercasing, over every letter and digit,
/// and the noncharacters U+FFFE and U+FFFF, which its tokenizer reads as U+FFFD.
pub fn fold_char(c: char) -> impl Iterator<Item = char> {
    let lower = if c == '\u{130}' {
        'i'.to_lowercase()
    } else {
        c.to_lowercase()
    };
    lower.map(|l| match l {
        '\u{b5}' => '\u{3bc}',                 // micro sign: mu
        '\u{17f}' => 's',                      // long s
        '\u{345}' => '\u{3b9}',                // combining ypogegrammeni: iota
        '\u{3c2}' => '\u{3c3}',                // final sigma: sigma
        '\u{3d0}' => '\u{3b2}',                // beta symbol
        '\u{3d1}' => '\u{3b8}',                // theta symbol
        '\u{3d5}' => '\u{3c6}',                // phi symbol
        '\u{3d6}' => '\u{3c0}',                // pi symbol
        '\u{3f0}' => '\u{3ba}',                // kappa symbol
        '\u{3f1}' => '\u{3c1}',                // rho symbol
        '\u{3f5}' => '\u{3b5}',                // lunate epsilon
        '\u{1e9b}' => '\u{1e61}',              // long s with dot above
        '\u{1fbe}' => '\u{3b9}',               // prosgegrammeni: iota
        '\u{fffe}' | '\u{ffff}' => '\u{fffd}', // noncharacters
        other => other,
    })
}

/// The extension the index stores for a name folded with [`fold`]: the text after the
/// last `.` when that `.` is neither the first nor the last character; empty for
/// folders and for names without one (`.profile`, `name.`, `Makefile`).
pub fn ext_of(lname: &str, is_dir: bool) -> &str {
    match lname.rfind('.') {
        Some(at) if !is_dir && at > 0 && at + 1 < lname.len() => &lname[at + 1..],
        _ => "",
    }
}

/// The initials the index stores for a name: the first character of each word of the
/// name without its extension, folded ([`fold_char`]). Words split at characters that aren't
/// letters or digits, where a lowercase letter meets an uppercase one
/// (`InvoiceReport`), and between letters and digits (`report2024`), so the case of the
/// original name matters: `MyTaxReturn2024.ods` gives `mtr2`.
pub fn initials_of(raw: &[u8], is_dir: bool) -> String {
    let name = String::from_utf8_lossy(raw);
    let stem = match name.rfind('.') {
        Some(at) if !is_dir && at > 0 && at + 1 < name.len() => &name[..at],
        _ => &name[..],
    };
    let mut out = String::new();
    let mut prev: Option<char> = None;
    for c in stem.chars() {
        if !c.is_alphanumeric() {
            prev = None;
            continue;
        }
        let starts =
            prev.is_none_or(|p| p.is_lowercase() && c.is_uppercase() || p.is_numeric() != c.is_numeric());
        if starts {
            out.extend(fold_char(c));
        }
        prev = Some(c);
    }
    out
}

/// User text as one FTS5 phrase: its characters are matched literally, never as syntax.
pub fn phrase(text: &str) -> String {
    format!("\"{}\"", text.replace('"', "\"\""))
}

/// The schema version stored in an index, if it has one yet.
pub(crate) fn stored_schema(conn: &Connection) -> Result<Option<i64>> {
    let has_meta: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'meta')",
        [],
        |r| r.get(0),
    )?;
    if !has_meta {
        return Ok(None);
    }
    Ok(conn
        .query_row("SELECT value FROM meta WHERE key = 'schema'", [], |r| r.get(0))
        .optional()?)
}

/// A random number that is never 0 (0 means "no incarnation").
pub(crate) fn random_nonzero() -> i64 {
    match random_i64() {
        0 => 1,
        n => n,
    }
}

/// Eight random bytes from the kernel, or a mix of time and process id without it.
fn random_i64() -> i64 {
    let mut b = [0u8; 8];
    if File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut b))
        .is_ok()
    {
        return i64::from_ne_bytes(b);
    }
    let t = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos() as i64)
        .unwrap_or(0);
    t ^ (i64::from(std::process::id()) << 32)
}

/// Deletes the index and the files SQLite keeps beside it. Close every connection to
/// it first. Only an index with the application id `id` is deleted ([`APPLICATION_ID`]
/// for the names index, `content::APPLICATION_ID` for the content index; anything else:
/// `NotAnIndex`), and only with side files that are SQLite's: with any other file under
/// one of their names, nothing is. The side files go first, so an interrupted delete can be
/// finished by calling this again. With no index there, nothing is touched.
pub fn delete_index(path: &Path, id: i32) -> Result<()> {
    let path = follow_link(path)?;
    match open_folder(&path) {
        Ok(folder) => delete_index_in(&folder, name_of(&path)?, id),
        Err(Error::Io(e)) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e),
    }
}

/// [`delete_index`] of the index called `name` in this very folder ([`lock_writer`]'s),
/// wherever its path leads by now.
pub fn delete_index_in(folder: &File, name: &OsStr, id: i32) -> Result<()> {
    match look(folder, name)? {
        Found::Nothing => return Ok(()),
        Found::Other => return Err(Error::NotAnIndex),
        Found::File(f, uid) => {
            if !matches!(kind_of(&f, id)?, Existing::Ours) {
                return Err(Error::NotAnIndex);
            }
            check_folder_is(&folder.metadata()?)?;
            if uid != euid() {
                return Err(Error::UnsafeFolder);
            }
        }
    }
    let sides = SIDE_FILES.map(|suffix| with_suffix(Path::new(name), suffix));
    for (side, suffix) in sides.iter().zip(SIDE_FILES) {
        match look(folder, side.as_os_str())? {
            Found::Nothing => {}
            Found::File(f, uid) if uid == euid() && looks_like_sqlite(&f, suffix) => {}
            _ => return Err(Error::NotAnIndex),
        }
    }
    for side in &sides {
        unlink_in(folder, side.as_os_str())?;
    }
    unlink_in(folder, name)?;
    // So that a power failure can't bring them back.
    Ok(folder.sync_all()?)
}

/// With no index at `path`, removes side files left beside it (from an index deleted
/// by hand while in use): a stale WAL must never join a new index. Call with the
/// writer lock held. Nothing is touched if any file is there. (It needs no application
/// id: it acts only when there is no file at all.)
pub fn remove_orphan_side_files(path: &Path) -> Result<()> {
    let path = follow_link(path)?;
    remove_orphans_in(&open_folder(&path)?, name_of(&path)?)
}

/// [`remove_orphan_side_files`] of the index called `name` in this very folder.
pub fn remove_orphans_in(folder: &File, name: &OsStr) -> Result<()> {
    check_folder_is(&folder.metadata()?)?;
    if !matches!(look(folder, name)?, Found::Nothing) {
        return Ok(());
    }
    for suffix in SIDE_FILES {
        let side = with_suffix(Path::new(name), suffix);
        // Anything else under that name isn't SQLite's: leave it, and creating the
        // index will refuse.
        if let Found::File(f, uid) = look(folder, side.as_os_str())? {
            if looks_like_sqlite(&f, suffix) {
                if uid != euid() {
                    return Err(Error::UnsafeFolder);
                }
                unlink_in(folder, side.as_os_str())?;
            }
        }
    }
    Ok(())
}

/// The name and the folder of the index at `path` (absolute, not a link).
pub(crate) fn name_of(path: &Path) -> Result<&OsStr> {
    path.file_name().ok_or(Error::NotAnIndex)
}

fn open_folder(path: &Path) -> Result<File> {
    Ok(File::open(path.parent().ok_or(Error::NotAnIndex)?)?)
}

/// Whether the index at `path` is in `folder`: a link on the way there may have been changed
/// since `folder` was opened, or the folder moved.
pub fn is_in(path: &Path, folder: &File) -> bool {
    let there = follow_link(path).and_then(|p| Ok(open_folder(&p)?.metadata()?));
    match (there, folder.metadata()) {
        (Ok(a), Ok(b)) => (a.dev(), a.ino()) == (b.dev(), b.ino()),
        _ => false,
    }
}

/// What a name in a folder is.
enum Found {
    Nothing,
    /// A regular file, and its owner.
    File(File, u32),
    /// A folder, a link, a device.
    Other,
}

fn c_name(name: &OsStr) -> io::Result<CString> {
    CString::new(name.as_bytes()).map_err(|_| io::ErrorKind::InvalidInput.into())
}

/// Opens `name` in `folder` for reading, without following a link or waiting for a pipe.
fn look(folder: &File, name: &OsStr) -> Result<Found> {
    let name = c_name(name)?;
    let flags = libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC;
    // SAFETY: a valid descriptor and C string.
    let fd = unsafe { libc::openat(folder.as_raw_fd(), name.as_ptr(), flags) };
    if fd < 0 {
        let e = io::Error::last_os_error();
        return match e.raw_os_error() {
            Some(libc::ENOENT) => Ok(Found::Nothing),
            // A link, or a socket.
            Some(libc::ELOOP | libc::ENXIO | libc::EOPNOTSUPP) => Ok(Found::Other),
            _ => Err(e.into()),
        };
    }
    // SAFETY: a new descriptor no one else owns.
    let file = unsafe { File::from_raw_fd(fd) };
    let m = file.metadata()?;
    Ok(if m.is_file() {
        Found::File(file, m.uid())
    } else {
        Found::Other
    })
}

fn unlink_in(folder: &File, name: &OsStr) -> Result<()> {
    let name = c_name(name)?;
    // SAFETY: a valid descriptor and C string.
    if unsafe { libc::unlinkat(folder.as_raw_fd(), name.as_ptr(), 0) } != 0 {
        let e = io::Error::last_os_error();
        if e.kind() != io::ErrorKind::NotFound {
            return Err(e.into());
        }
    }
    Ok(())
}

/// Whether a side file holds what SQLite writes there (or nothing), so a file of the
/// user's that happens to share the name is never removed. A crash can leave a file of zeros
/// (a header not written yet), and a WAL index without its header, which is written last. But
/// a disk image can begin with many zeros too, so more than the start is read.
fn looks_like_sqlite(f: &File, suffix: &str) -> bool {
    // The WAL's header has 32 bytes, a journal's 28; the WAL index's two copies of its header
    // and its locks 136, and then come the WAL's page numbers.
    let mut head = [0u8; 140];
    let (Ok(n), Ok(len)) = (read_start(f, &mut head), f.metadata().map(|m| m.len())) else {
        return false;
    };
    let native = |at: usize| u32::from_ne_bytes([head[at], head[at + 1], head[at + 2], head[at + 3]]);
    let big = |at: usize| u32::from_be_bytes([head[at], head[at + 1], head[at + 2], head[at + 3]]);
    let size = |at: usize, least: u32| big(at).is_power_of_two() && (least..=65536).contains(&big(at));
    let known = match suffix {
        "-wal" => {
            n >= 32 && matches!(big(0), 0x377f_0682 | 0x377f_0683) && big(4) == 3_007_000 && size(8, 512)
        }
        // In the machine's byte order, in blocks of 32 KiB.
        "-shm" => {
            n == head.len()
                && len % 32768 == 0
                && (native(0) == 3_007_000 || head[..136].iter().all(|&b| b == 0) && native(136) != 0)
        }
        // The magic bytes are zeros until the journal is synced; the disk's sector size and
        // the page size are there from the start.
        "-journal" => {
            n >= 28
                && (head[..8] == [0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7] || head[..12] == [0; 12])
                && size(20, 32)
                && size(24, 512)
        }
        _ => false,
    };
    known || only_zeros(f)
}

/// Fills `buf` from the start of the file, as far as the file goes.
fn read_start(f: &File, buf: &mut [u8]) -> io::Result<usize> {
    use std::os::unix::fs::FileExt;
    let mut n = 0;
    while n < buf.len() {
        match f.read_at(&mut buf[n..], n as u64)? {
            0 => break,
            k => n += k,
        }
    }
    Ok(n)
}

/// Whether the file is empty or holds nothing but zeros.
fn only_zeros(f: &File) -> bool {
    use std::os::unix::fs::FileExt;
    let (mut buf, mut at) = (vec![0u8; 65536], 0);
    loop {
        match f.read_at(&mut buf, at) {
            Ok(0) => return true,
            Ok(k) if buf[..k].iter().all(|&b| b == 0) => at += k as u64,
            _ => return false,
        }
    }
}

/// Refuses an index (`NotAnIndex`) with a file beside it, under a side file's name, that isn't
/// SQLite's: opened for writing, SQLite would write over a `-wal` or `-shm` and take a
/// `-journal` for its own, and delete it.
pub(crate) fn check_side_files(path: &Path) -> Result<()> {
    let folder = open_folder(path)?;
    for suffix in SIDE_FILES {
        match look(&folder, name_of(&with_suffix(path, suffix))?)? {
            Found::Nothing => {}
            Found::File(f, _) if looks_like_sqlite(&f, suffix) => {}
            _ => return Err(Error::NotAnIndex),
        }
    }
    Ok(())
}

/// The writer lock of an index ([`lock_writer`]): its folder, open and locked until this is
/// dropped.
#[derive(Debug)]
pub struct WriterLock(File);

impl std::ops::Deref for WriterLock {
    type Target = File;

    fn deref(&self) -> &File {
        &self.0
    }
}

impl Drop for WriterLock {
    fn drop(&mut self) {
        // Closing isn't enough: a program that another thread starts just now has the folder
        // open too, until it runs, and with it the lock.
        // SAFETY: a plain flock on a descriptor we own. An error leaves it to the closing.
        unsafe { libc::flock(self.0.as_raw_fd(), libc::LOCK_UN) };
    }
}

/// Takes the writer lock for the index at `path`: an exclusive `flock` on its folder,
/// held until the returned handle is dropped. The daemon and the `index` command take
/// it, so only one process writes an index. `InUse` if another holds it.
pub fn lock_writer(path: &Path) -> Result<WriterLock> {
    // The folder of the file SQLite will open (a link at `path` followed once, as in
    // `open`), so two paths to one index take one lock.
    let path = follow_link(path)?;
    let folder = open_folder(&path)?;
    // SAFETY: as above.
    if unsafe { libc::flock(folder.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        let e = io::Error::last_os_error();
        return Err(if e.kind() == io::ErrorKind::WouldBlock {
            Error::InUse
        } else {
            e.into()
        });
    }
    Ok(WriterLock(folder))
}

pub(crate) fn with_suffix(path: &Path, suffix: &str) -> PathBuf {
    let mut name = path.as_os_str().to_owned();
    name.push(suffix);
    PathBuf::from(name)
}

/// SQLite opens exactly this file: no URI parsing (a name starting with "file:" is a
/// name), and never creating one.
pub(crate) fn open_flags(read_only: bool) -> OpenFlags {
    let mode = if read_only {
        OpenFlags::SQLITE_OPEN_READ_ONLY
    } else {
        OpenFlags::SQLITE_OPEN_READ_WRITE
    };
    mode | OpenFlags::SQLITE_OPEN_NO_MUTEX
}

/// Creates a database at `path` without ever replacing a file: it is built by `init`
/// under a random name in the same folder, then given its real name with a hard link,
/// which fails if anything appeared there meanwhile. A crash leaves at most a stray
/// `.NAME.new-*` file, never an empty or half-made index at `path`. Leftover side files
/// at `path` (someone else's, or ours from an interrupted delete) are refused. Returns
/// once `path` holds a database with the application id `id` (this one, or one another
/// process created first); anything else there is `NotAnIndex`.
pub(crate) fn create_file(path: &Path, id: i32, init: impl FnOnce(Connection) -> Result<()>) -> Result<()> {
    if SIDE_FILES
        .iter()
        .any(|s| fs::symlink_metadata(with_suffix(path, s)).is_ok())
    {
        return Err(Error::NotAnIndex);
    }
    let dir = path.parent().ok_or(Error::NotAnIndex)?;
    let name = path.file_name().ok_or(Error::NotAnIndex)?;
    let mut tmp_name = OsString::from(".");
    tmp_name.push(name);
    tmp_name.push(format!(".new-{:016x}", random_i64() as u64));
    let tmp = dir.join(tmp_name);
    // 0600 before SQLite opens it; its WAL and shared-memory files copy the mode.
    OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)?;
    let built = Connection::open_with_flags(&tmp, open_flags(false))
        .map_err(Error::from)
        // Closing the only connection (init takes it) empties the WAL into the file.
        .and_then(init)
        .and_then(|()| fs::hard_link(&tmp, path).map_err(Error::from));
    for suffix in [""].iter().chain(&SIDE_FILES) {
        let _ = fs::remove_file(with_suffix(&tmp, suffix));
    }
    match built {
        Ok(()) => Ok(()),
        // Another process created it first: use it only if it is one of ours.
        Err(Error::Io(e)) if e.kind() == io::ErrorKind::AlreadyExists => match existing(path, id)? {
            Existing::Ours => Ok(()),
            _ => Err(Error::NotAnIndex),
        },
        Err(e) => Err(e),
    }
}

/// Removes `.NAME.new-<16 hex digits>` files (and their side files) that a create
/// killed midway left beside the index. The name has a random part only this code
/// makes; such a file is a database nothing else can know the name of.
pub(crate) fn remove_stale_staging(path: &Path) {
    let (Some(dir), Some(name)) = (path.parent(), path.file_name()) else {
        return;
    };
    let mut prefix = OsString::from(".");
    prefix.push(name);
    prefix.push(".new-");
    let prefix = prefix.as_bytes();
    let Ok(items) = fs::read_dir(dir) else {
        return;
    };
    for item in items.flatten() {
        let n = item.file_name();
        let Some(rest) = n.as_bytes().strip_prefix(prefix) else {
            continue;
        };
        let hex = rest.get(..16).unwrap_or(rest);
        let suffix = &rest[hex.len()..];
        let ours = hex.len() == 16
            && hex.iter().all(u8::is_ascii_hexdigit)
            && (suffix.is_empty() || SIDE_FILES.iter().any(|s| s.as_bytes() == suffix));
        if ours && item.file_type().is_ok_and(|t| t.is_file()) {
            let _ = fs::remove_file(item.path());
        }
    }
}

fn euid() -> u32 {
    // SAFETY: geteuid has no preconditions and cannot fail.
    unsafe { libc::geteuid() }
}

/// The index's folder must be one only the user (or root) controls: owned by the user
/// or root, and not writable by others unless sticky (like /tmp, where others can't
/// rename or delete the user's files). Otherwise someone else could swap the index or
/// its side files between our checks. Only the folder holding the index is checked,
/// not the ones above it (as ssh does for its own folder).
pub(crate) fn check_folder(dir: &Path) -> Result<()> {
    check_folder_is(&fs::metadata(dir)?)
}

fn check_folder_is(m: &fs::Metadata) -> Result<()> {
    let owner_ok = m.uid() == euid() || m.uid() == 0;
    let mode = m.mode();
    let shared = mode & 0o022 != 0 && mode & 0o1000 == 0;
    if !owner_ok || shared {
        return Err(Error::UnsafeFolder);
    }
    Ok(())
}

/// The index file must be the user's own.
pub(crate) fn check_owner(path: &Path) -> Result<()> {
    if fs::metadata(path)?.uid() != euid() {
        return Err(Error::UnsafeFolder);
    }
    Ok(())
}

/// The absolute path, with a link at it followed once. SQLite keeps the side files next
/// to the real file, so the checks, a rebuild and a delete all act on that one. A link
/// to nothing is refused (it would make the index somewhere else).
pub fn follow_link(path: &Path) -> Result<PathBuf> {
    let path = std::path::absolute(path)?;
    if fs::symlink_metadata(&path).is_ok_and(|m| m.file_type().is_symlink()) {
        return fs::canonicalize(&path).map_err(|_| Error::NotAnIndex);
    }
    Ok(path)
}

/// What a path holds, from the first bytes of its SQLite header.
pub(crate) enum Existing {
    /// No file.
    Nothing,
    /// An empty file: not ours to take over (it may be someone's empty document).
    Empty,
    /// A vesper-search index with the application id asked for.
    Ours,
    /// Anything else: another program's database, a document, the other index.
    Other,
}

/// What `path` holds, `Ours` only for a SQLite database with the application id `id`.
pub(crate) fn existing(path: &Path, id: i32) -> io::Result<Existing> {
    let file = match File::open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Existing::Nothing),
        Err(e) => return Err(e),
    };
    kind_of(&file, id)
}

fn kind_of(mut file: &File, id: i32) -> io::Result<Existing> {
    let mut header = [0u8; 72];
    let mut n = 0;
    while n < header.len() {
        match file.read(&mut header[n..])? {
            0 => break,
            k => n += k,
        }
    }
    Ok(if n == 0 {
        Existing::Empty
    } else if n == header.len() && &header[..16] == b"SQLite format 3\0" && header[68..72] == id.to_be_bytes()
    {
        Existing::Ours
    } else {
        Existing::Other
    })
}

/// What `move_row` did.
pub struct Moved {
    /// Folders deleted (the name's old occupant's), to unwatch.
    pub gone: Vec<i64>,
    /// Whether a row was deleted: the name's old occupant, or the moving file's own.
    pub replaced: bool,
}

fn candidate(r: &rusqlite::Row<'_>) -> rusqlite::Result<Candidate> {
    Ok(Candidate {
        id: r.get(0)?,
        lname: r.get(1)?,
        is_dir: r.get(2)?,
        mtime: r.get(3)?,
        size: r.get(4)?,
        ext: r.get(5)?,
        kinds: r.get(6)?,
    })
}

/// The candidate lookups, for their SQL and query plans.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Lookup {
    /// Name starts: `?1` and `?2` bound the name, `?3` and `?4` are limit and offset.
    Prefix,
    /// Whole names: `?1` and `?2` are the name, `?3` and `?4` limit and offset.
    Whole,
    /// Names without their extension: `?1` is the text and a dot, `?2` the text and the
    /// character after a dot, `?3` and `?4` are limit and offset.
    Stem,
    /// Substrings: `?1` the FTS5 phrase, `?2` and `?3` limit and offset.
    Substring,
    /// Initials starts: `?1` and `?2` bound the initials, `?3` and `?4` are limit and
    /// offset.
    Acronym,
    /// The typo fallback: `?1` the FTS5 expression, `?2` the limit.
    Trigrams,
    /// A query of filters alone (`Store::newest`): one stream, `?1` the key, `?2` the limit.
    Newest,
}

impl Lookup {
    /// The SQL, with the filters' conditions and their values (numbered after the
    /// lookup's own parameters). `Newest` gives one stream's SQL and the stream keys.
    fn sql(self, filters: &Filters) -> (String, Vec<Value>) {
        let (cond, values) = match self {
            Lookup::Prefix | Lookup::Whole | Lookup::Stem | Lookup::Acronym => conditions(filters, 5),
            Lookup::Substring => conditions(filters, 4),
            Lookup::Trigrams => conditions(filters, 3),
            Lookup::Newest => return newest_sql(filters).unwrap_or_default(),
        };
        let sql = match self {
            Lookup::Prefix => format!(
                "SELECT {CANDIDATE} FROM entries e
                 WHERE e.lname >= ?1 AND e.lname < ?2 AND e.parent != 0{cond}
                 ORDER BY e.mtime DESC, length(e.lname), e.id LIMIT ?3 OFFSET ?4"
            ),
            Lookup::Whole => format!(
                "SELECT {CANDIDATE} FROM entries e
                 WHERE e.lname >= ?1 AND e.lname <= ?2 AND e.parent != 0{cond}
                 ORDER BY e.mtime DESC, length(e.lname), e.id LIMIT ?3 OFFSET ?4"
            ),
            Lookup::Stem => format!(
                "SELECT {CANDIDATE} FROM entries e
                 WHERE e.lname >= ?1 AND e.lname < ?2 AND e.parent != 0
                     AND e.ext != '' AND length(e.lname) = length(?1) + length(e.ext){cond}
                 ORDER BY e.mtime DESC, length(e.lname), e.id LIMIT ?3 OFFSET ?4"
            ),
            Lookup::Acronym => format!(
                "SELECT {CANDIDATE} FROM entries e
                 WHERE e.initials >= ?1 AND e.initials < ?2 AND e.parent != 0{cond}
                 ORDER BY e.mtime DESC, length(e.lname), e.id LIMIT ?3 OFFSET ?4"
            ),
            Lookup::Substring => format!(
                "SELECT {CANDIDATE} FROM names JOIN entries e ON e.id = names.rowid
                 WHERE names MATCH ?1 AND e.parent != 0{cond} ORDER BY e.mtime DESC, length(e.lname), e.id LIMIT ?2 OFFSET ?3"
            ),
            _ => format!(
                "SELECT {CANDIDATE} FROM names JOIN entries e ON e.id = names.rowid
                 WHERE names MATCH ?1 AND e.parent != 0{cond} ORDER BY names.rank LIMIT ?2"
            ),
        };
        (sql, values)
    }
}

/// One stream's SQL for a query of filters alone, and a key per stream: the index of
/// `ext:`, else `type:` (one stream per kind bit), else `file:` or `folder:`. None when
/// no filter has an index. Each reads its index in order, so `LIMIT` bounds the rows
/// examined, not only those returned.
fn newest_sql(filters: &Filters) -> Option<(String, Vec<Value>)> {
    let mask = filters.kind_mask();
    if !filters.ext.is_empty() {
        Some((
            format!(
                "SELECT {CANDIDATE} FROM entries e WHERE e.ext = ?1 AND e.parent != 0
                 ORDER BY e.mtime DESC, e.id DESC LIMIT ?2"
            ),
            filters.ext.iter().map(|e| Value::from(e.clone())).collect(),
        ))
    } else if mask != 0 {
        Some((
            // CROSS JOIN keeps entry_kinds the outer loop, read in its key order.
            format!(
                "SELECT {CANDIDATE} FROM entry_kinds k CROSS JOIN entries e ON e.id = k.id
                 WHERE k.kind = ?1 ORDER BY k.mtime DESC, k.id DESC LIMIT ?2"
            ),
            (0..8)
                .map(|b| 1i64 << b)
                .filter(|b| mask & b != 0)
                .map(Value::from)
                .collect(),
        ))
    } else if filters.file != filters.folder {
        Some((
            format!(
                "SELECT {CANDIDATE} FROM entries e WHERE e.is_dir = ?1 AND e.parent != 0
                 ORDER BY e.mtime DESC, e.id DESC LIMIT ?2"
            ),
            vec![Value::from(filters.folder)],
        ))
    } else {
        None
    }
}

/// SQL conditions for `filters` (all but `in:`) on the candidate lookups' `entries e`,
/// with their values, numbered from `?first`. A unary `+` keeps each from being used as
/// an index, so the name lookup stays the one that drives the query.
pub(crate) fn conditions(filters: &Filters, first: usize) -> (String, Vec<Value>) {
    let mut sql = String::new();
    let mut values: Vec<Value> = Vec::new();
    if !filters.ext.is_empty() {
        let marks: Vec<String> = (0..filters.ext.len())
            .map(|i| format!("?{}", first + i))
            .collect();
        sql.push_str(&format!(" AND +e.ext IN ({})", marks.join(", ")));
        values.extend(filters.ext.iter().map(|e| Value::from(e.clone())));
    }
    let mask = filters.kind_mask();
    if mask != 0 {
        sql.push_str(&format!(" AND e.kinds & {mask} != 0"));
    }
    match (filters.file, filters.folder) {
        (true, true) => sql.push_str(" AND 0"),
        (true, false) => sql.push_str(" AND NOT +e.is_dir"),
        (false, true) => sql.push_str(" AND +e.is_dir"),
        (false, false) => {}
    }
    (sql, values)
}

impl Store {
    /// Opens the index at `path` for writing, or creates it if there is no file there.
    /// A corrupt index, or one from another schema version, is deleted and created again
    /// empty. Any other existing file, even an empty one, is never touched: that is an
    /// error. Cleanup a previous run left unfinished (see `checkpoint`) is retried here.
    ///
    /// Use this for the process's first connection to the index: it reads the file's
    /// header itself, and closing that file would drop SQLite's locks held by another
    /// connection in the same process (step 2's readers are opened by the writer).
    pub fn open(path: &Path) -> Result<Store> {
        Self::open_with(path, Arc::new(MimeTable::system()))
    }

    /// `open`, with the table that gives files their kinds. An index whose kinds came
    /// from another `globs2` has them recomputed here (no walk).
    pub fn open_with(path: &Path, mime: Arc<MimeTable>) -> Result<Store> {
        let path = follow_link(path)?;
        let dir = path.parent().ok_or(Error::NotAnIndex)?;
        check_folder(dir)?;
        remove_stale_staging(&path);
        let store = match existing(&path, APPLICATION_ID)? {
            Existing::Other | Existing::Empty => return Err(Error::NotAnIndex),
            Existing::Nothing => Self::create(&path, &mime)?,
            Existing::Ours => match Self::open_ours(&path, &mime) {
                Err(e) if e.needs_rebuild() => {
                    delete_index(&path, APPLICATION_ID)?;
                    Self::create(&path, &mime)?
                }
                other => other?,
            },
        };
        store.refresh_kinds()?;
        if !store.checkpoint()? {
            // Still owed to whoever goes on writing (`take_deleted`).
            store.note_deleted(1);
        }
        Ok(store)
    }

    /// Opens an existing index for searching only: nothing is created, changed or
    /// rebuilt, and a missing index is `Io(NotFound)`. The same first-connection rule
    /// as `open` applies.
    pub fn open_read(path: &Path) -> Result<Store> {
        let path = follow_link(path)?;
        // The same checks as the writer: a search reads only an index the user owns,
        // in a folder no one else can change. The folder first, so an unsafe one is
        // reported as that whatever the file holds (a missing folder is NotFound).
        check_folder(path.parent().ok_or(Error::NotAnIndex)?)?;
        match existing(&path, APPLICATION_ID)? {
            Existing::Nothing => return Err(io::Error::from(io::ErrorKind::NotFound).into()),
            Existing::Other | Existing::Empty => return Err(Error::NotAnIndex),
            Existing::Ours => {}
        }
        check_owner(&path)?;
        let conn = Connection::open_with_flags(&path, open_flags(true))?;
        conn.busy_timeout(Duration::from_secs(5))?;
        let id: i32 = conn.query_row("PRAGMA application_id", [], |r| r.get(0))?;
        if id != APPLICATION_ID {
            return Err(Error::NotAnIndex);
        }
        if stored_schema(&conn)? != Some(SCHEMA_VERSION) {
            return Err(Error::OldSchema);
        }
        Ok(Store {
            key: OnceCell::new(),
            conn,
            deleted: Cell::new(false),
            mime: Arc::default(),
            content: Cell::new(false),
            notes: Cell::new(false),
            folder: None,
        })
    }

    /// A second, read-only connection to an index this process already has open with
    /// [`Store::open`] (the daemon's search thread). SQLite opens the file itself: no
    /// other descriptor on it is opened or closed here, since closing one would drop the
    /// POSIX locks SQLite holds for the writer in the same process. The owner and folder
    /// checks were done when the writer opened it.
    pub fn open_beside_writer(path: &Path) -> Result<Store> {
        let conn = Connection::open_with_flags(path, open_flags(true))?;
        conn.busy_timeout(Duration::from_secs(5))?;
        let id: i32 = conn.query_row("PRAGMA application_id", [], |r| r.get(0))?;
        if id != APPLICATION_ID {
            return Err(Error::NotAnIndex);
        }
        if stored_schema(&conn)? != Some(SCHEMA_VERSION) {
            return Err(Error::OldSchema);
        }
        Ok(Store {
            key: OnceCell::new(),
            conn,
            deleted: Cell::new(false),
            mime: Arc::default(),
            content: Cell::new(false),
            notes: Cell::new(false),
            folder: None,
        })
    }

    /// From now on `gate` is open whenever the text index is attached here, and closed for good when
    /// this store is dropped. To be called before it is attached.
    pub fn let_in(&self, gate: Arc<Gate>) {
        let _ = self.key.set(Key(gate));
    }

    pub fn open_in_memory() -> Result<Store> {
        Self::open_in_memory_with(Arc::new(MimeTable::system()))
    }

    pub fn open_in_memory_with(mime: Arc<MimeTable>) -> Result<Store> {
        Self::init(Connection::open_in_memory()?, &mime)
    }

    /// Creates a new index at `path` without ever replacing a file ([`create_file`]).
    fn create(path: &Path, mime: &Arc<MimeTable>) -> Result<Store> {
        create_file(path, APPLICATION_ID, |conn| Self::init(conn, mime).map(drop))?;
        Self::open_ours(path, mime)
    }

    fn open_ours(path: &Path, mime: &Arc<MimeTable>) -> Result<Store> {
        check_owner(path)?;
        check_side_files(path)?;
        fs::set_permissions(path, Permissions::from_mode(0o600))?;
        let mut store = Self::init(Connection::open_with_flags(path, open_flags(false))?, mime)?;
        store.folder = path.parent().map(Path::to_path_buf);
        Ok(store)
    }

    fn init(conn: Connection, mime: &Arc<MimeTable>) -> Result<Store> {
        conn.busy_timeout(Duration::from_secs(5))?;
        // Mark a new index as ours before WAL mode, so the id goes straight into the file's
        // header (in WAL mode it would sit in the -wal file until a checkpoint).
        let id: i32 = conn.query_row("PRAGMA application_id", [], |r| r.get(0))?;
        if id == 0 {
            conn.execute_batch(&format!("PRAGMA application_id = {APPLICATION_ID}"))?;
        }
        // A file that isn't a database fails here, with SQLITE_NOTADB.
        let _mode: String = conn.query_row("PRAGMA journal_mode=WAL", [], |r| r.get(0))?;
        // Check the version before running this version's SQL on an older index.
        let schema = stored_schema(&conn)?;
        if schema.is_some_and(|v| v != SCHEMA_VERSION) {
            return Err(Error::OldSchema);
        }
        conn.execute_batch("PRAGMA synchronous=NORMAL; PRAGMA secure_delete=ON;")?;
        if let Err(e) = conn.execute_batch(&SCHEMA.replace("KIND_BITS", KIND_BITS)) {
            let text = e.to_string();
            if text.contains("no such module") || text.contains("no such tokenizer") {
                return Err(Error::Unsupported);
            }
            return Err(e.into());
        }
        // FTS5 keeps a deleted name's terms in its segments until they are merged, unless
        // secure-delete is on (SQLite 3.42 and later; trixie has 3.46).
        if let Err(e) = conn.execute("INSERT INTO names(names, rank) VALUES ('secure-delete', 1)", []) {
            let e = Error::from(e);
            // A damaged index fails here too: that one is rebuilt, not reported as old.
            return Err(if e.needs_rebuild() { e } else { Error::Unsupported });
        }
        let store = Store {
            key: OnceCell::new(),
            conn,
            deleted: Cell::new(false),
            mime: Arc::clone(mime),
            content: Cell::new(false),
            notes: Cell::new(false),
            folder: None,
        };
        store.conn.execute_batch(STALE_TRIGGERS)?;
        match schema {
            None => {
                // Both in one transaction: an index never exists without its incarnation.
                store.begin()?;
                store.set_meta("schema", SCHEMA_VERSION)?;
                store.set_meta("incarnation", random_nonzero())?;
                store.set_meta("globs2", mime.identity())?;
                store.set_meta("stale", 0)?;
                store.commit()?;
            }
            Some(SCHEMA_VERSION) => {
                // An index left half-made by an older build gets its incarnation now.
                if store.meta("incarnation")?.unwrap_or(0) == 0 {
                    store.set_meta("incarnation", random_nonzero())?;
                }
                // Made before clean-ups were: names may have been deleted from it.
                if store.meta("stale")?.is_none() {
                    store.set_meta("stale", 1)?;
                }
            }
            Some(_) => return Err(Error::OldSchema),
        }
        Ok(store)
    }

    /// Recomputes every file's kinds if they came from another `globs2` than this
    /// store's table (shared-mime-info was updated): one batch update, no walk, in its
    /// own transaction. Returns whether it did.
    pub fn refresh_kinds(&self) -> Result<bool> {
        let identity = self.mime.identity();
        if self.meta("globs2")? == Some(identity) {
            return Ok(false);
        }
        self.begin()?;
        let result = (|| -> Result<()> {
            // In pages by id, so memory stays small however big the index.
            let mut page = self.conn.prepare_cached(
                "SELECT id, raw, size, kinds FROM entries
                 WHERE id > ?1 AND parent != 0 AND NOT is_dir ORDER BY id LIMIT 5000",
            )?;
            let mut update = self
                .conn
                .prepare_cached("UPDATE entries SET kinds = ?2 WHERE id = ?1")?;
            let mut last = 0;
            loop {
                let rows: Vec<(i64, Vec<u8>, i64, i64)> = page
                    .query_map([last], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
                    .collect::<rusqlite::Result<_>>()?;
                let Some(&(id, ..)) = rows.last() else {
                    break;
                };
                last = id;
                for (id, raw, size, old) in rows {
                    let kinds = self.mime.kind_bits(&raw, false, size);
                    if kinds != old {
                        update.execute(params![id, kinds])?;
                    }
                }
            }
            self.set_meta("globs2", identity)
        })();
        match result {
            Ok(()) => self.commit()?,
            Err(e) => {
                let _ = self.rollback();
                return Err(e);
            }
        }
        Ok(true)
    }

    fn derive(&self, name: &[u8], is_dir: bool, size: i64) -> Derived {
        let lname = fold(name);
        Derived {
            ext: ext_of(&lname, is_dir).to_string(),
            kinds: self.mime.kind_bits(name, is_dir, size),
            initials: initials_of(name, is_dir),
            lname,
        }
    }

    /// Replaces what is indexed in one step: roots, exclusions and hidden files, all of
    /// the new policy or none of it. Searches use these at once, before a crawl catches
    /// up (a dropped root's files stop showing immediately).
    pub fn set_policy(&self, roots: &[PathBuf], excludes: &[PathBuf], hidden: bool) -> Result<()> {
        self.atomic(|| {
            self.conn.execute("DELETE FROM roots", [])?;
            for r in roots {
                self.conn.execute(
                    "INSERT OR IGNORE INTO roots(path) VALUES (?1)",
                    [r.as_os_str().as_bytes()],
                )?;
            }
            self.set_excludes(excludes)?;
            self.set_include_hidden(hidden)?;
            // Marks that a policy exists, so an empty root list means "no roots".
            self.set_meta("policy", 1)
        })
    }

    pub(crate) fn meta(&self, key: &str) -> Result<Option<i64>> {
        Ok(self
            .conn
            .query_row("SELECT value FROM meta WHERE key = ?1", [key], |r| r.get(0))
            .optional()?)
    }

    pub(crate) fn set_meta(&self, key: &str, value: i64) -> Result<()> {
        self.conn.execute(
            "INSERT INTO meta(key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![key, value],
        )?;
        Ok(())
    }

    /// Starts a write transaction; writes in one are much faster than one at a time.
    pub fn begin(&self) -> Result<()> {
        // IMMEDIATE begins to write in every database that is attached, so an error of the content
        // index would be one of the names. The writer lock keeps other writers away.
        self.conn.execute_batch(if self.content.get() {
            "BEGIN"
        } else {
            "BEGIN IMMEDIATE"
        })?;
        Ok(())
    }

    pub fn commit(&self) -> Result<()> {
        self.conn.execute_batch("COMMIT")?;
        Ok(())
    }

    pub fn rollback(&self) -> Result<()> {
        self.conn.execute_batch("ROLLBACK")?;
        Ok(())
    }

    /// Runs `f` whole or not at all: in a savepoint, so inside the caller's transaction or
    /// as its own. An error of `f` has to be passed on: the caller's own transaction
    /// may still hold half of the step, if SQLite refused to undo it.
    pub(crate) fn atomic<T>(&self, f: impl FnOnce() -> Result<T>) -> Result<T> {
        let outermost = self.conn.is_autocommit();
        self.conn.execute_batch("SAVEPOINT whole")?;
        let r = f().and_then(|v| {
            self.conn.execute_batch("RELEASE whole")?;
            Ok(v)
        });
        if r.is_err() {
            // Fails harmlessly when SQLite has rolled back the whole transaction itself.
            // In a damaged database `ROLLBACK TO` can fail and leave the transaction open;
            // `ROLLBACK` always ends it.
            let _ = self.conn.execute_batch(if outermost {
                "ROLLBACK"
            } else {
                "ROLLBACK TO whole; RELEASE whole"
            });
        }
        r
    }

    // ---- Cleaning an FTS5 index ----

    pub(crate) fn fts_meta(&self, index: &FtsIndex, key: &str) -> Result<Option<i64>> {
        let sql = format!("SELECT value FROM {}.meta WHERE key = ?1", index.schema);
        Ok(self
            .conn
            .prepare_cached(&sql)?
            .query_row([key], |r| r.get(0))
            .optional()?)
    }

    pub(crate) fn set_fts_meta(&self, index: &FtsIndex, key: &str, value: i64) -> Result<()> {
        let sql = format!(
            "INSERT INTO {}.meta(key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            index.schema
        );
        self.conn.prepare_cached(&sql)?.execute(params![key, value])?;
        Ok(())
    }

    /// Whether `index` may hold traces of deleted words, and is being cleaned of them.
    pub(crate) fn fts_state(&self, index: &FtsIndex) -> Result<FtsState> {
        Ok(FtsState {
            stale: self.fts_meta(index, "stale")?.unwrap_or(0) != 0,
            cleaning: self.fts_meta(index, "cleaning")?.unwrap_or(0) != 0,
        })
    }

    pub(crate) fn set_stale(&self, index: &FtsIndex, stale: bool) -> Result<()> {
        self.set_fts_meta(index, "stale", i64::from(stale))
    }

    /// One step of taking the last traces of deleted words out of `index`.
    ///
    /// FTS5's secure-delete takes a word out of its page but leaves the page's key (the word
    /// that began it, or as many letters as tell it from the one before) in the `_idx` table.
    /// Only writing the page again makes a new key, so this merges the whole index into one
    /// segment with FTS5's own `merge`, about `pages` pages of 4 KiB per step. It is never
    /// done by editing FTS5's tables.
    ///
    /// `put` adds a row to the index and `take` removes it if it is there: FTS5 leaves an
    /// index of one segment as it is, so there must be another. A crash halfway loses
    /// nothing; the next call goes on.
    ///
    /// Only the first step asks for the whole index (a negative `merge`); the others go on with
    /// the merge under way (a positive one). Asked again after words were added, FTS5 begins
    /// again with what it had merged as part of the input: with a word added every step it
    /// never ends, and each step leaves two more segments, up to 2,000, where every write
    /// fails with "disk full". `usermerge` is 2, its least: with more, a positive merge does
    /// nothing while the one under way has no more segments than those words made. It has
    /// finished when FTS5's record of its segments ([`merges`], only read) no longer has it,
    /// not when nothing is left to merge, which with words added every step never comes.
    ///
    /// Whatever happens, one clean-up has a cap on its work in all, kept in `meta` from the
    /// first step on: `CLEAN_WORK` times the index's pages. At the cap it ends with traces
    /// left, as when words were deleted meanwhile (which may leave some in the part already
    /// merged). The next clean-up takes those; its caller must not begin it at once, or there
    /// is no cap.
    ///
    /// A step always finishes the word it is at, so one with a huge list of places makes it
    /// long: 387 ms and a WAL of 99 MiB with 150 documents of one repeated letter.
    pub(crate) fn clean_fts(
        &self,
        index: &FtsIndex,
        pages: u32,
        put: impl Fn() -> Result<()>,
        take: impl Fn() -> Result<()>,
    ) -> Result<Cleaning> {
        self.atomic(|| {
            let state = self.fts_state(index)?;
            if !state.any() {
                return Ok(Cleaning::Clean);
            }
            let FtsIndex { schema, table } = index;
            if !state.cleaning {
                // The last page number each segment has a key for: about its pages.
                let size: i64 = self.conn.query_row(
                    &format!(
                        "SELECT coalesce(sum(last), 0)
                         FROM (SELECT max(pgno >> 1) AS last FROM {schema}.{table}_idx GROUP BY segid)"
                    ),
                    [],
                    |r| r.get(0),
                )?;
                take()?;
                put()?;
                self.conn.execute(
                    &format!("INSERT INTO {schema}.{table}({table}, rank) VALUES ('usermerge', 2)"),
                    [],
                )?;
                self.set_fts_meta(index, "cleaning", 1)?;
                self.set_fts_meta(index, "work", CLEAN_WORK_MIN + CLEAN_WORK * size)?;
                // Last, since `take` may have set it.
                self.set_stale(index, false)?;
            }
            let pages = i64::from(pages.max(1));
            let changes =
                || -> Result<i64> { Ok(self.conn.query_row("SELECT total_changes()", [], |r| r.get(0))?) };
            let before = changes()?;
            self.conn
                .prepare_cached(&format!(
                    "INSERT INTO {schema}.{table}({table}, rank) VALUES ('merge', ?1)"
                ))?
                .execute([if state.cleaning { pages } else { -pages }])?;
            let work = changes()? - before;
            let left = self.fts_meta(index, "work")?.unwrap_or(0) - work;
            self.set_fts_meta(index, "work", left)?;
            // FTS5's documented sign that it did nothing.
            let idle = work < 2;
            let structure = self.fts_structure(index)?;
            if !state.cleaning {
                self.set_fts_meta(index, "tops", i64::from(tops(&structure)))?;
            }
            let finished = match merges(&structure) {
                None => idle,
                Some(all) if state.cleaning => {
                    let ours = self.fts_meta(index, "merge")?;
                    !all.iter().any(|m| Some(m.id()) == ours)
                }
                Some(all) => {
                    let ours = all.iter().max_by_key(|m| m.inputs).map(Merge::id);
                    self.set_fts_meta(index, "merge", ours.unwrap_or(0))?;
                    ours.is_none()
                }
            };
            if !finished && !idle && left > 0 {
                return Ok(Cleaning::More);
            }
            let whole = finished && self.fts_meta(index, "tops")? == Some(1);
            self.set_fts_meta(index, CUT_SHORT, i64::from(!whole))?;
            let stale = !finished || self.fts_state(index)?.stale;
            take()?;
            self.set_stale(index, stale)?;
            self.set_fts_meta(index, "cleaning", 0)?;
            // The old keys are still in the WAL.
            self.note_deleted(1);
            Ok(if stale { Cleaning::Owed } else { Cleaning::Clean })
        })
    }

    /// FTS5's record of an index's segments (row 10 of its `_data` table); only read.
    fn fts_structure(&self, index: &FtsIndex) -> Result<Vec<u8>> {
        let FtsIndex { schema, table } = index;
        Ok(self
            .conn
            .prepare_cached(&format!("SELECT block FROM {schema}.{table}_data WHERE id = 10"))?
            .query_row([], |r| r.get(0))
            .optional()?
            .unwrap_or_default())
    }

    /// Whether a clean-up of the names index should run at `now` (Unix time): one is under
    /// way, or names were deleted or renamed since the last and [`CLEAN_EVERY`] has passed
    /// since that one began.
    pub fn names_due(&self, now: i64) -> Result<bool> {
        let state = self.fts_state(&NAMES)?;
        // A start in the future: the clock was set back, so it says nothing.
        let recent = self
            .meta("cleaned")?
            .is_some_and(|at| at <= now && now - at < CLEAN_EVERY.as_secs() as i64);
        Ok(state.cleaning || self.rewrite_due()? || state.stale && !recent)
    }

    /// Changes whenever names are added to the search index (FTS5's own record of its
    /// segments, only compared). A file that only grows or is written again doesn't change it.
    pub fn names_version(&self) -> Result<Vec<u8>> {
        self.fts_structure(&NAMES)
    }

    /// One step, about `pages` pages, of taking the last traces of deleted names out of the
    /// search index (pieces of three characters at most, which FTS5's secure-delete leaves as
    /// page keys). How it works: `Store::clean_fts`. `now` is kept as the time of a clean-up that begins, for
    /// [`Store::names_due`]. Once it ends, [`Store::rewrite`] is due.
    pub fn clean_names(&self, pages: u32, now: i64) -> Result<Cleaning> {
        self.atomic(|| {
            let state = self.fts_state(&NAMES)?;
            if !state.any() {
                return Ok(Cleaning::Clean);
            }
            if !state.cleaning {
                self.set_meta("cleaned", now)?;
            }
            let step = self.clean_fts(
                &NAMES,
                pages,
                || {
                    self.conn
                        .execute("INSERT INTO names(rowid, lname) VALUES (?1, 'xxx')", [FILLER])?;
                    Ok(())
                },
                || {
                    self.conn.execute(
                        "INSERT INTO names(names, rowid, lname)
                         SELECT 'delete', id, 'xxx' FROM names_docsize WHERE id = ?1",
                        [FILLER],
                    )?;
                    Ok(())
                },
            )?;
            if step != Cleaning::More {
                self.set_meta("rewrite", REWRITES)?;
            }
            Ok(step)
        })
    }

    /// Whether [`Store::rewrite`] is the clean-up's next part.
    pub fn rewrite_due(&self) -> Result<bool> {
        Ok(self.folder.is_some() && self.meta("rewrite")?.unwrap_or(0) > 0)
    }

    /// Writes the index's file anew (`VACUUM`), the last part of a clean-up. SQLite's
    /// secure-delete zeroes a deleted row, but not the copies of rows that lie unused in a page
    /// since it was split: whole names, of files deleted later. A page written anew has none.
    ///
    /// The new file is made in a temporary one, then goes through the WAL: it needs twice the
    /// file's size free, checked first, and writes three times that. Searches go on
    /// meanwhile; this connection does nothing else. `stop` is asked all the time while the
    /// temporary file is made; putting it in place, at the end, isn't stopped. Stopped, or
    /// after a crash, the index is as it was. Then call [`Store::checkpoint`]: until the WAL is
    /// emptied, the old pages are still in the file.
    pub fn rewrite(&self, stop: impl Fn() -> bool + Send + 'static) -> Result<Rewrite> {
        match &self.folder {
            Some(folder) => self.rewrite_within(free_space(folder)?, stop),
            None => Ok(Rewrite::Done),
        }
    }

    /// [`Store::rewrite`] with `free` bytes of disk space (for tests).
    #[doc(hidden)]
    pub fn rewrite_within(&self, free: u64, stop: impl Fn() -> bool + Send + 'static) -> Result<Rewrite> {
        let tries = self.meta("rewrite")?.unwrap_or(0);
        if tries <= 0 {
            return Ok(Rewrite::Done);
        }
        let pages: i64 = self.conn.query_row("PRAGMA main.page_count", [], |r| r.get(0))?;
        let page: i64 = self.conn.query_row("PRAGMA main.page_size", [], |r| r.get(0))?;
        let needs = 2 * (pages * page) as u64 + SPACE_MARGIN;
        if free < needs {
            // Left for the next clean-up, a week after this one began.
            self.atomic(|| {
                self.set_meta("rewrite", 0)?;
                self.set_stale(&NAMES, true)
            })?;
            return Ok(Rewrite::NoSpace);
        }
        // Counted before it begins, so a crash counts too; and after the last try the rest is
        // the next clean-up's, however that try ends.
        let stale = self.fts_state(&NAMES)?.stale;
        self.atomic(|| {
            self.set_meta("rewrite", tries - 1)?;
            self.set_stale(&NAMES, stale || tries == 1)
        })?;
        self.conn.progress_handler(1000, Some(stop))?;
        let made = self.conn.execute_batch("VACUUM main");
        self.conn.progress_handler(1000, None::<fn() -> bool>)?;
        match made {
            Ok(()) => {
                self.atomic(|| {
                    self.set_meta("rewrite", 0)?;
                    // Names deleted during the merge are still owed.
                    self.set_stale(&NAMES, stale)
                })?;
                self.note_deleted(1);
                Ok(Rewrite::Done)
            }
            Err(rusqlite::Error::SqliteFailure(e, _)) if e.code == ErrorCode::OperationInterrupted => {
                Ok(Rewrite::Stopped)
            }
            Err(e) => Err(e.into()),
        }
    }

    /// The generation number for a new crawl.
    pub fn begin_crawl(&self) -> Result<i64> {
        let generation = self.meta("gen")?.unwrap_or(0) + 1;
        self.set_meta("gen", generation)?;
        Ok(generation)
    }

    /// Adds or refreshes an indexed root folder. Its name is its full path.
    pub fn upsert_root(&self, path: &Path, generation: i64) -> Result<i64> {
        let raw = path.as_os_str().as_bytes();
        let name = path.file_name().map_or(raw, |n| n.as_bytes());
        self.upsert_row(0, raw, name, true, 0, 0, generation)
    }

    /// Adds or refreshes the entry `raw` in folder `parent`; returns its id. An existing
    /// entry keeps its id.
    pub fn upsert(
        &self,
        parent: i64,
        raw: &[u8],
        is_dir: bool,
        size: i64,
        mtime: i64,
        generation: i64,
    ) -> Result<i64> {
        self.upsert_row(parent, raw, raw, is_dir, size, mtime, generation)
    }

    /// `name` is the entry's own name: `raw` itself, or a root's last component.
    #[allow(clippy::too_many_arguments)]
    fn upsert_row(
        &self,
        parent: i64,
        raw: &[u8],
        name: &[u8],
        is_dir: bool,
        size: i64,
        mtime: i64,
        generation: i64,
    ) -> Result<i64> {
        let d = self.derive(name, is_dir, size);
        let mut st = self.conn.prepare_cached(
            "INSERT INTO entries(parent, raw, lname, is_dir, size, mtime, gen, ext, kinds, initials)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
             ON CONFLICT(parent, raw) DO UPDATE SET
                 is_dir = excluded.is_dir, size = excluded.size,
                 mtime = excluded.mtime, gen = excluded.gen, ext = excluded.ext,
                 kinds = excluded.kinds, initials = excluded.initials
             RETURNING id",
        )?;
        Ok(st.query_row(
            params![
                parent, raw, d.lname, is_dir, size, mtime, generation, d.ext, d.kinds, d.initials
            ],
            |r| r.get(0),
        )?)
    }

    /// Deletes every entry an earlier crawl saw and the crawl `generation` did not.
    /// Returns how many were deleted. Their bytes leave the WAL at the next checkpoint.
    pub fn sweep(&self, generation: i64) -> Result<usize> {
        let n = self
            .conn
            .execute("DELETE FROM entries WHERE gen < ?1", [generation])?;
        self.note_deleted(n);
        Ok(n)
    }

    pub(crate) fn note_deleted(&self, rows: usize) {
        if rows > 0 {
            self.deleted.set(true);
        }
    }

    /// Whether rows were deleted or renamed since the last call, or `open` couldn't empty the
    /// WAL: their names stay in the WAL until
    /// a checkpoint, so the caller owes one once the deletion is committed.
    pub fn take_deleted(&self) -> bool {
        self.deleted.replace(false) || self.owes_texts()
    }

    /// Moves everything from the WAL into the database and empties the WAL, so deleted
    /// rows leave no copy there (secure_delete has zeroed them in the database, and
    /// FTS5's secure-delete removed their terms, all but some page keys: see
    /// `Store::clean_fts`). Both indexes, each by name, when the
    /// content index is attached. Returns false if a reader kept either from finishing
    /// after a few tries; `open` tries again next time.
    ///
    /// With texts owed (deleted and changed files', [`Store::owes_texts`]), it empties the
    /// names index's WAL if it can at once, deletes a few of the texts and returns false while
    /// more are left: taking a text out can take a second for each MiB, so the caller does its
    /// other work between calls.
    pub fn checkpoint(&self) -> Result<bool> {
        self.settle_noted()?;
        if self.texts_owed()? {
            self.empty_wal("main", 1)?;
            self.remove_owed_texts()?;
            if self.texts_owed()? {
                return Ok(false);
            }
        }
        self.end_bulk()?;
        let names = self.checkpoint_names()?;
        let done = (!self.content.get() || self.empty_wal("content", TRIES)?) && names;
        if done {
            // Nothing deleted so far is in a WAL, those texts included.
            self.deleted.set(false);
        }
        Ok(done)
    }

    /// [`Store::checkpoint`] of the names index alone, whatever the content index owes.
    pub fn checkpoint_names(&self) -> Result<bool> {
        self.empty_wal("main", TRIES)
    }

    /// Empties the WAL of `schema`; false if a reader kept it from that `tries` times.
    fn empty_wal(&self, schema: &str, tries: u32) -> Result<bool> {
        // No busy waiting inside each try (it would wait the whole 5-second timeout for
        // a reader); a few short tries instead, about 0.3 s in all.
        self.conn.busy_timeout(Duration::ZERO)?;
        let mut done = false;
        for attempt in 0..tries {
            if attempt > 0 {
                std::thread::sleep(Duration::from_millis(20 << (attempt - 1)));
            }
            let sql = format!("PRAGMA {schema}.wal_checkpoint(TRUNCATE)");
            let busy: i64 = self.conn.query_row(&sql, [], |r| r.get(0))?;
            done = busy == 0;
            if done {
                break;
            }
        }
        self.conn.busy_timeout(Duration::from_secs(5))?;
        Ok(done)
    }

    /// A random number chosen when this index was created. Ids handed out by one index
    /// are never valid in another (step 2 puts it in the runner's match ids).
    pub fn incarnation(&self) -> Result<i64> {
        Ok(self.meta("incarnation")?.unwrap_or(0))
    }

    /// Reads all of the names' rows, but not their search index: an error if one can't be.
    pub(crate) fn check_entries(&self) -> Result<()> {
        let mut st = self
            .conn
            .prepare("SELECT id, parent, ino, size, mtime, is_dir, raw FROM main.entries")?;
        let mut rows = st.query([])?;
        while let Some(row) = rows.next()? {
            for number in 0..5 {
                row.get::<_, i64>(number)?;
            }
            row.get::<_, bool>(5)?;
            // As `path_of` reads it, for an error that says the same.
            row.get::<_, Vec<u8>>(6)?;
        }
        Ok(())
    }

    /// Indexed folders, roots not counted.
    pub fn folder_count(&self) -> Result<i64> {
        Ok(self.conn.query_row(
            "SELECT count(*) FROM entries WHERE parent != 0 AND is_dir",
            [],
            |r| r.get(0),
        )?)
    }

    pub fn entry_count(&self) -> Result<i64> {
        Ok(self
            .conn
            .query_row("SELECT count(*) FROM entries WHERE parent != 0", [], |r| r.get(0))?)
    }

    /// The root folders of the policy (`set_policy`). Before any policy is set (an
    /// index built through the library alone), the roots that were crawled.
    pub fn roots(&self) -> Result<Vec<PathBuf>> {
        let sql = if self.meta("policy")?.is_some() {
            "SELECT path FROM roots ORDER BY rowid"
        } else {
            "SELECT raw FROM entries WHERE parent = 0 ORDER BY id"
        };
        let mut st = self.conn.prepare(sql)?;
        let rows = st.query_map([], |r| r.get::<_, Vec<u8>>(0))?;
        Ok(rows
            .map(|r| r.map(|b| PathBuf::from(OsString::from_vec(b))))
            .collect::<rusqlite::Result<_>>()?)
    }

    /// Replaces the exclusion list in one step: all of the new list or none of it.
    pub fn set_excludes(&self, paths: &[PathBuf]) -> Result<()> {
        self.atomic(|| {
            self.conn.execute("DELETE FROM excludes", [])?;
            for p in paths {
                self.conn.execute(
                    "INSERT OR IGNORE INTO excludes(path) VALUES (?1)",
                    [p.as_os_str().as_bytes()],
                )?;
            }
            Ok(())
        })
    }

    pub fn excludes(&self) -> Result<Vec<PathBuf>> {
        let mut st = self.conn.prepare("SELECT path FROM excludes ORDER BY path")?;
        let rows = st.query_map([], |r| r.get::<_, Vec<u8>>(0))?;
        Ok(rows
            .map(|r| r.map(|b| PathBuf::from(OsString::from_vec(b))))
            .collect::<rusqlite::Result<_>>()?)
    }

    pub fn set_include_hidden(&self, include: bool) -> Result<()> {
        self.set_meta("hidden", i64::from(include))
    }

    pub fn include_hidden(&self) -> Result<bool> {
        Ok(self.meta("hidden")? == Some(1))
    }

    /// Counts an open of entry `id` at `now` (Unix seconds): its score decays to `now`
    /// and gains 1. Then rows that faded out are deleted and at most [`OPENS_MAX`] kept.
    /// False, and nothing changed, if the entry is gone (or is a root). The writer is
    /// the only caller; deleted rows are reported by `take_deleted`.
    pub fn record_open(&self, id: i64, now: i64) -> Result<bool> {
        self.atomic(|| {
            let exists = self
                .conn
                .query_row(
                    "SELECT 1 FROM entries WHERE id = ?1 AND parent != 0",
                    [id],
                    |_| Ok(()),
                )
                .optional()?
                .is_some();
            if !exists {
                return Ok(false);
            }
            let old: Option<(f64, i64)> = self
                .conn
                .query_row("SELECT score, at FROM opens WHERE id = ?1", [id], |r| {
                    Ok((r.get(0)?, r.get(1)?))
                })
                .optional()?;
            let score = old.map_or(0.0, |(s, at)| decayed(s, at, now)) + 1.0;
            self.conn.execute(
                "INSERT INTO opens(id, score, at) VALUES (?1, ?2, ?3)
                 ON CONFLICT(id) DO UPDATE SET score = excluded.score, at = excluded.at",
                params![id, score, now],
            )?;
            self.prune_opens(now)?;
            Ok(true)
        })
    }

    /// Deletes the `opens` rows whose score decayed to `now` is 0, then the lowest
    /// beyond [`OPENS_MAX`] (of equal scores, the older open goes first, then the lower
    /// id). Returns how many went.
    pub fn prune_opens(&self, now: i64) -> Result<usize> {
        let rows: Vec<(i64, f64, i64)> = {
            let mut st = self.conn.prepare_cached("SELECT id, score, at FROM opens")?;
            let rows = st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
            rows.collect::<rusqlite::Result<_>>()?
        };
        let mut gone = Vec::new();
        let mut kept = Vec::new();
        for (id, score, at) in rows {
            match decayed(score, at, now) {
                d if d > 0.0 => kept.push((d, at, id)),
                _ => gone.push(id),
            }
        }
        if kept.len() > OPENS_MAX {
            kept.sort_by(|a, b| b.0.total_cmp(&a.0).then(b.1.cmp(&a.1)).then(b.2.cmp(&a.2)));
            gone.extend(kept.drain(OPENS_MAX..).map(|(_, _, id)| id));
        }
        for id in &gone {
            self.conn.execute("DELETE FROM opens WHERE id = ?1", [id])?;
        }
        self.note_deleted(gone.len());
        Ok(gone.len())
    }

    /// Deletes every `opens` row; returns how many there were. The caller owes a
    /// checkpoint (`take_deleted`), so the WAL keeps no copy.
    pub fn forget_opens(&self) -> Result<usize> {
        let n = self.conn.execute("DELETE FROM opens", [])?;
        self.note_deleted(n);
        Ok(n)
    }

    /// Each opened entry's score decayed to `now`; those that faded out are left out.
    pub fn open_scores(&self, now: i64) -> Result<HashMap<i64, f64>> {
        let mut st = self.conn.prepare_cached("SELECT id, score, at FROM opens")?;
        let rows = st.query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get(1)?, r.get(2)?)))?;
        let mut scores = HashMap::new();
        for row in rows {
            let (id, score, at) = row?;
            let d = decayed(score, at, now);
            if d > 0.0 {
                scores.insert(id, d);
            }
        }
        Ok(scores)
    }

    /// Opened entries whose folded name matches the folded `text` as a search finds
    /// names: it starts with the text, or contains it when `substrings` (text of 3
    /// characters or more), or their initials start with it when `initials`. Kept only
    /// if they pass `filters` (all but `in:`). Each comes with whether its initials
    /// matched. At most [`OPENS_MAX`] rows are read: `opens` drives the query.
    pub fn opened_where(
        &self,
        text: &str,
        filters: &Filters,
        substrings: bool,
        initials: bool,
    ) -> Result<Vec<(Candidate, bool)>> {
        let upper = format!("{text}\u{10FFFF}");
        let (cond, mut values) = conditions(filters, 5);
        // CROSS JOIN keeps `opens` the outer loop.
        let sql = format!(
            "SELECT {CANDIDATE}, (?4 AND e.initials >= ?1 AND e.initials < ?2)
             FROM opens o CROSS JOIN entries e ON e.id = o.id
             WHERE e.parent != 0 AND ((e.lname >= ?1 AND e.lname < ?2)
                OR (?3 AND instr(e.lname, ?1) > 0)
                OR (?4 AND e.initials >= ?1 AND e.initials < ?2)){cond}"
        );
        let mut all: Vec<Value> = vec![
            text.to_string().into(),
            upper.into(),
            substrings.into(),
            initials.into(),
        ];
        all.append(&mut values);
        let mut st = self.conn.prepare_cached(&sql)?;
        let rows = st.query_map(params_from_iter(all), |r| Ok((candidate(r)?, r.get(7)?)))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    fn candidates(&self, sql: &str, params: impl rusqlite::Params) -> Result<Vec<Candidate>> {
        let mut st = self.conn.prepare_cached(sql)?;
        let rows = st.query_map(params, candidate)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Entries whose folded name starts with `prefix`, newest first.
    pub fn prefix(&self, prefix: &str, limit: i64, offset: i64) -> Result<Vec<Candidate>> {
        self.prefix_where(prefix, &Filters::default(), limit, offset)
    }

    /// `prefix`, keeping only entries that pass `filters` (all but `in:`).
    pub fn prefix_where(
        &self,
        prefix: &str,
        filters: &Filters,
        limit: i64,
        offset: i64,
    ) -> Result<Vec<Candidate>> {
        self.range_where(Lookup::Prefix, prefix, filters, limit, offset)
    }

    /// Entries of which the folded `text` is the whole name, or the name without its
    /// extension ([`Candidate::named`]), newest first, keeping only entries that pass
    /// `filters` (all but `in:`).
    pub fn named_where(
        &self,
        text: &str,
        named: Named,
        filters: &Filters,
        limit: i64,
        offset: i64,
    ) -> Result<Vec<Candidate>> {
        let (lookup, from, to) = match named {
            Named::Whole => (Lookup::Whole, text.to_string(), text.to_string()),
            // The names from "text." up to those starting with the next character, "/".
            Named::Stem => (Lookup::Stem, format!("{text}."), format!("{text}/")),
            Named::Part => return Ok(Vec::new()),
        };
        self.between(lookup, from, to, filters, limit, offset)
    }

    /// Entries whose initials (see [`initials_of`]) start with `text`, newest first,
    /// keeping only entries that pass `filters` (all but `in:`).
    pub fn acronym_where(
        &self,
        text: &str,
        filters: &Filters,
        limit: i64,
        offset: i64,
    ) -> Result<Vec<Candidate>> {
        self.range_where(Lookup::Acronym, text, filters, limit, offset)
    }

    /// A lookup of the rows whose column starts with `prefix`, as a range of its index.
    fn range_where(
        &self,
        lookup: Lookup,
        prefix: &str,
        filters: &Filters,
        limit: i64,
        offset: i64,
    ) -> Result<Vec<Candidate>> {
        // U+10FFFF sorts after every character that can follow the prefix.
        let upper = format!("{prefix}\u{10FFFF}");
        self.between(lookup, prefix.to_string(), upper, filters, limit, offset)
    }

    fn between(
        &self,
        lookup: Lookup,
        from: String,
        to: String,
        filters: &Filters,
        limit: i64,
        offset: i64,
    ) -> Result<Vec<Candidate>> {
        let (sql, mut values) = lookup.sql(filters);
        let mut all: Vec<Value> = vec![from.into(), to.into(), limit.into(), offset.into()];
        all.append(&mut values);
        self.candidates(&sql, params_from_iter(all))
    }

    /// Entries whose folded name contains `text` (3 characters or more), newest
    /// first, so a common query keeps the most recent matches.
    pub fn substring(&self, text: &str, limit: i64, offset: i64) -> Result<Vec<Candidate>> {
        self.substring_where(text, &Filters::default(), limit, offset)
    }

    /// `substring`, keeping only entries that pass `filters` (all but `in:`).
    pub fn substring_where(
        &self,
        text: &str,
        filters: &Filters,
        limit: i64,
        offset: i64,
    ) -> Result<Vec<Candidate>> {
        let (sql, mut values) = Lookup::Substring.sql(filters);
        let mut all: Vec<Value> = vec![phrase(text).into(), limit.into(), offset.into()];
        all.append(&mut values);
        self.candidates(&sql, params_from_iter(all))
    }

    /// Entries whose name contains any of the trigrams, those sharing more first.
    pub fn any_trigram(&self, grams: &[String], limit: i64) -> Result<Vec<Candidate>> {
        self.any_trigram_where(grams, &Filters::default(), limit)
    }

    /// `any_trigram`, keeping only entries that pass `filters` (all but `in:`).
    pub fn any_trigram_where(
        &self,
        grams: &[String],
        filters: &Filters,
        limit: i64,
    ) -> Result<Vec<Candidate>> {
        if grams.is_empty() {
            return Ok(Vec::new());
        }
        let expr = grams.iter().map(|g| phrase(g)).collect::<Vec<_>>().join(" OR ");
        let (sql, mut values) = Lookup::Trigrams.sql(filters);
        let mut all: Vec<Value> = vec![expr.into(), limit.into()];
        all.append(&mut values);
        self.candidates(&sql, params_from_iter(all))
    }

    /// For a query without name text: entries that pass the indexed part of `filters`,
    /// newest first (then by id, highest first), read from the index of `ext:`, else
    /// `type:`, else `file:` or `folder:`, so the read stops as soon as `visit` returns
    /// false or before more than `max` rows would be read. Several values are read as one stream each,
    /// merged here (no sort in SQLite). The other filters are the caller's to check;
    /// a row that has several of the kinds asked for comes once per kind. Returns the
    /// rows read; none at all when no filter has an index (`in:` alone).
    pub fn newest(
        &self,
        filters: &Filters,
        max: usize,
        visit: &mut dyn FnMut(Candidate) -> Result<bool>,
    ) -> Result<usize> {
        let Some((sql, keys)) = newest_sql(filters) else {
            return Ok(0);
        };
        let mut statements = keys
            .iter()
            .map(|_| self.conn.prepare(&sql))
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let mut streams = Vec::new();
        for (st, key) in statements.iter_mut().zip(keys) {
            streams.push(st.query(params![key, max as i64])?);
        }
        // Each stream's next row, read only when the merge needs it: a stream whose
        // head was just visited is refilled before choosing again, and the merge stops
        // when that would read more than `max` rows.
        let mut heads: Vec<Option<Candidate>> = (0..streams.len()).map(|_| None).collect();
        let mut stale: Vec<usize> = (0..streams.len()).collect();
        let mut read = 0;
        loop {
            for &i in &stale {
                if read == max {
                    return Ok(read);
                }
                heads[i] = streams[i].next()?.map(candidate).transpose()?;
                read += usize::from(heads[i].is_some());
            }
            let Some(best) = (0..heads.len())
                .filter(|&i| heads[i].is_some())
                .max_by_key(|&i| heads[i].as_ref().map(|c| (c.mtime, c.id)))
            else {
                return Ok(read);
            };
            let Some(c) = heads[best].take() else {
                return Ok(read);
            };
            if !visit(c)? {
                return Ok(read);
            }
            stale = vec![best];
        }
    }

    /// Runs `f` in one read transaction, so every read it makes sees the same index;
    /// as is when a transaction is already open.
    pub fn snapshot<T>(&self, f: impl FnOnce() -> Result<T>) -> Result<T> {
        if !self.conn.is_autocommit() {
            return f();
        }
        self.conn.execute_batch("BEGIN DEFERRED")?;
        let r = f();
        let end = if r.is_ok() { "COMMIT" } else { "ROLLBACK" };
        match (r, self.conn.execute_batch(end)) {
            (Ok(v), Ok(())) => Ok(v),
            (Ok(_), Err(e)) => {
                // Still open, it would be taken for the caller's next time.
                let _ = self.conn.execute_batch("ROLLBACK");
                Err(e.into())
            }
            (Err(e), _) => Err(e),
        }
    }

    /// SQLite's plan for a lookup with `filters` (the `detail` column of `EXPLAIN QUERY
    /// PLAN`, one line per step), to check which index a query reads.
    pub fn query_plan(&self, lookup: Lookup, filters: &Filters) -> Result<Vec<String>> {
        let (sql, _) = lookup.sql(filters);
        let mut st = self.conn.prepare(&format!("EXPLAIN QUERY PLAN {sql}"))?;
        let nulls = vec![Value::Null; st.parameter_count()];
        let rows = st.query_map(params_from_iter(nulls), |r| r.get::<_, String>(3))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// The folders (roots included) whose folded name contains `text`: through the
    /// trigram index for 3 characters or more, else by reading every folder's name
    /// (folders are far fewer than files).
    pub fn folders_named(&self, text: &str) -> Result<Vec<i64>> {
        let ids = if text.chars().count() >= 3 {
            self.conn
                .prepare_cached(
                    "SELECT e.id FROM names JOIN entries e ON e.id = names.rowid
                     WHERE names MATCH ?1 AND e.is_dir",
                )?
                .query_map([phrase(text)], |r| r.get(0))?
                .collect::<rusqlite::Result<_>>()?
        } else {
            self.conn
                .prepare_cached("SELECT id FROM entries WHERE is_dir = 1 AND instr(lname, ?1) > 0")?
                .query_map([text], |r| r.get(0))?
                .collect::<rusqlite::Result<_>>()?
        };
        Ok(ids)
    }

    // ---- The live index (step 2a): rows by identity, subtrees, scoped sweeps. ----

    /// The newest generation number. Every write uses it, so a walk that started
    /// earlier never sweeps a row written after it started.
    pub fn generation(&self) -> Result<i64> {
        Ok(self.meta("gen")?.unwrap_or(0))
    }

    fn row_from(r: &rusqlite::Row<'_>) -> rusqlite::Result<Row> {
        Ok(Row {
            id: r.get(0)?,
            parent: r.get(1)?,
            is_dir: r.get(2)?,
            ino: r.get::<_, i64>(3)? as u64,
            dev: r.get::<_, i64>(4)? as u64,
        })
    }

    pub fn row(&self, id: i64) -> Result<Option<Row>> {
        Ok(self
            .conn
            .prepare_cached("SELECT id, parent, is_dir, ino, dev FROM entries WHERE id = ?1")?
            .query_row([id], Self::row_from)
            .optional()?)
    }

    pub fn lookup(&self, parent: i64, raw: &[u8]) -> Result<Option<Row>> {
        Ok(self
            .conn
            .prepare_cached(
                "SELECT id, parent, is_dir, ino, dev FROM entries WHERE parent = ?1 AND raw = ?2",
            )?
            .query_row(params![parent, raw], Self::row_from)
            .optional()?)
    }

    /// The id of the row for `path`: its root row (the longest root that is a prefix),
    /// then one name at a time.
    pub fn find(&self, path: &Path) -> Result<Option<i64>> {
        let mut st = self
            .conn
            .prepare_cached("SELECT id, raw FROM entries WHERE parent = 0")?;
        let roots = st
            .query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, Vec<u8>>(1)?)))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let best = roots
            .into_iter()
            .map(|(id, raw)| (id, PathBuf::from(OsString::from_vec(raw))))
            .filter(|(_, root)| path.starts_with(root))
            .max_by_key(|(_, root)| root.components().count());
        let Some((id, root)) = best else {
            return Ok(None);
        };
        self.find_below(id, &root, path)
    }

    /// The id of the row for `path` in the tree of the root row `id`, whose path is `root`,
    /// whatever other root is nearer.
    pub fn find_below(&self, mut id: i64, root: &Path, path: &Path) -> Result<Option<i64>> {
        for part in path.strip_prefix(root).unwrap_or(Path::new("")).components() {
            match self.lookup(id, part.as_os_str().as_bytes())? {
                Some(row) => id = row.id,
                None => return Ok(None),
            }
        }
        Ok(Some(id))
    }

    /// Adds or refreshes `raw` in folder `parent` with what `lstat` said, at generation
    /// `generation`. A file replaced by another file at the same name (a save that
    /// writes a new file) keeps its row and id, as Baloo's path-based ids do, so the
    /// launcher's memory of it carries on. A folder that is now another folder, or a
    /// change between file and folder, is deleted with its subtree and a new row made.
    pub fn put(&self, parent: i64, raw: &[u8], st: &Stat, generation: i64) -> Result<Put> {
        let mut out = Put::default();
        if let Some(old) = self.lookup(parent, raw)? {
            let other =
                old.is_dir != st.is_dir || (old.is_dir && old.ino != 0 && st.ino != 0 && old.ino != st.ino);
            if !other {
                // The kinds too: an empty file has none until it gets content.
                let kinds = self.mime.kind_bits(raw, st.is_dir, st.size);
                self.conn
                    .prepare_cached(
                        "UPDATE entries SET size = ?2, mtime = ?3, gen = ?4, ino = ?5, dev = ?6, kinds = ?7
                         WHERE id = ?1",
                    )?
                    .execute(params![
                        old.id,
                        st.size,
                        st.mtime,
                        generation,
                        st.ino as i64,
                        st.dev as i64,
                        kinds
                    ])?;
                out.id = old.id;
                return Ok(out);
            }
            out.gone_dirs = self.delete_subtree(old.id)?;
        }
        let d = self.derive(raw, st.is_dir, st.size);
        out.id = self
            .conn
            .prepare_cached(
                "INSERT INTO entries(parent, raw, lname, is_dir, size, mtime, gen, ino, dev, ext, kinds, initials)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12) RETURNING id",
            )?
            .query_row(
                params![
                    parent,
                    raw,
                    d.lname,
                    st.is_dir,
                    st.size,
                    st.mtime,
                    generation,
                    st.ino as i64,
                    st.dev as i64,
                    d.ext,
                    d.kinds,
                    d.initials
                ],
                |r| r.get(0),
            )?;
        out.fresh = true;
        Ok(out)
    }

    /// The name of row `id` as stored (a root's is its full path).
    pub fn raw_of(&self, id: i64) -> Result<Option<Vec<u8>>> {
        Ok(self
            .conn
            .prepare_cached("SELECT raw FROM entries WHERE id = ?1")?
            .query_row([id], |r| r.get(0))
            .optional()?)
    }

    /// Records the inode of a row (a root, whose row `upsert_root` makes).
    pub fn set_ino(&self, id: i64, dev: u64, ino: u64) -> Result<()> {
        self.conn
            .prepare_cached("UPDATE entries SET ino = ?2, dev = ?3 WHERE id = ?1")?
            .execute(params![id, ino as i64, dev as i64])?;
        Ok(())
    }

    /// Deletes row `id` and everything below it; returns the folders deleted.
    pub fn delete_subtree(&self, id: i64) -> Result<Vec<i64>> {
        let dirs: Vec<i64> = self
            .conn
            .prepare_cached(&format!(
                "WITH RECURSIVE {SUBTREE} SELECT e.id FROM entries e
                 WHERE e.is_dir AND (e.id = ?1 OR e.id IN (SELECT id FROM sub))"
            ))?
            .query_map([id], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        let n = self
            .conn
            .prepare_cached(&format!(
                "WITH RECURSIVE {SUBTREE} DELETE FROM entries
                 WHERE id = ?1 OR id IN (SELECT id FROM sub)"
            ))?
            .execute([id])?;
        self.note_deleted(n);
        for d in &dirs {
            self.conn
                .prepare_cached("DELETE FROM dirty WHERE id = ?1")?
                .execute([d])?;
        }
        Ok(dirs)
    }

    /// Moves row `id` to folder `parent` under the name `raw`, keeping its id and its
    /// subtree. A row already there (what the move replaced) is deleted first, except
    /// that a file moved over a file leaves the row there, which keeps its id. Returns
    /// the folders deleted.
    pub fn move_row(&self, id: i64, parent: i64, raw: &[u8], generation: i64) -> Result<Moved> {
        let mut gone = Vec::new();
        let mut replaced = false;
        if let Some(old) = self.lookup(parent, raw)? {
            if old.id != id {
                replaced = true;
                // A file renamed over a file (how editors save): the file at that name
                // keeps its id and takes on the new file, whose own row goes.
                if let Some(moving) = self.row(id)?.filter(|m| !m.is_dir && !old.is_dir) {
                    // The name stays, so only the kinds can change (an empty file
                    // replaced by one with content).
                    let size: i64 = self
                        .conn
                        .prepare_cached("SELECT size FROM entries WHERE id = ?1")?
                        .query_row([moving.id], |r| r.get(0))?;
                    let kinds = self.mime.kind_bits(raw, false, size);
                    self.conn
                        .prepare_cached(
                            "UPDATE entries SET (size, mtime, ino, dev, gen, kinds) =
                             (SELECT size, mtime, ino, dev, ?3, ?4 FROM entries WHERE id = ?2)
                             WHERE id = ?1",
                        )?
                        .execute(params![old.id, moving.id, generation, kinds])?;
                    self.delete_subtree(moving.id)?;
                    return Ok(Moved { gone, replaced });
                }
                gone = self.delete_subtree(old.id)?;
            }
        }
        let Some((is_dir, size)) = self
            .conn
            .prepare_cached("SELECT is_dir, size FROM entries WHERE id = ?1")?
            .query_row([id], |r| Ok((r.get(0)?, r.get(1)?)))
            .optional()?
        else {
            return Ok(Moved { gone, replaced });
        };
        // The old name leaves the disk as a deleted one does.
        self.note_deleted(usize::from(self.raw_of(id)?.as_deref() != Some(raw)));
        let d = self.derive(raw, is_dir, size);
        self.conn
            .prepare_cached(
                "UPDATE entries SET parent = ?2, raw = ?3, lname = ?4, gen = ?5, ext = ?6, kinds = ?7,
                 initials = ?8 WHERE id = ?1",
            )?
            .execute(params![
                id, parent, raw, d.lname, generation, d.ext, d.kinds, d.initials
            ])?;
        Ok(Moved { gone, replaced })
    }

    /// Deletes everything below folder `id` (not the folder itself); returns the
    /// folders deleted.
    pub fn delete_children(&self, id: i64) -> Result<Vec<i64>> {
        let children: Vec<i64> = self
            .conn
            .prepare_cached("SELECT id FROM entries WHERE parent = ?1")?
            .query_map([id], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        let mut gone = Vec::new();
        for c in children {
            gone.extend(self.delete_subtree(c)?);
        }
        Ok(gone)
    }

    /// Deletes the rows below folder `scope` that the walk of generation `generation`
    /// didn't see (an older generation), with everything below them. Returns the
    /// number of rows deleted and the folders among them.
    pub fn sweep_under(&self, scope: i64, generation: i64) -> Result<(usize, Vec<i64>)> {
        const DEAD: &str = "dead(id) AS (
            SELECT e.id FROM entries e WHERE e.gen < ?2 AND e.id IN (SELECT id FROM sub)
            UNION SELECT e.id FROM entries e JOIN dead ON e.parent = dead.id)";
        let dirs: Vec<i64> = self
            .conn
            .prepare_cached(&format!(
                "WITH RECURSIVE {SUBTREE}, {DEAD} SELECT e.id FROM entries e
                 WHERE e.is_dir AND e.id IN (SELECT id FROM dead)"
            ))?
            .query_map(params![scope, generation], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        let n = self
            .conn
            .prepare_cached(&format!(
                "WITH RECURSIVE {SUBTREE}, {DEAD} DELETE FROM entries WHERE id IN (SELECT id FROM dead)"
            ))?
            .execute(params![scope, generation])?;
        self.note_deleted(n);
        for d in &dirs {
            self.conn
                .prepare_cached("DELETE FROM dirty WHERE id = ?1")?
                .execute([d])?;
        }
        Ok((n, dirs))
    }

    /// Deletes every hidden entry (a name starting with ".") with its subtree; returns
    /// the folders deleted. For turning hidden files off.
    pub fn purge_hidden(&self) -> Result<Vec<i64>> {
        let ids: Vec<i64> = self
            .conn
            .prepare("SELECT id FROM entries WHERE parent != 0 AND substr(raw, 1, 1) = X'2E'")?
            .query_map([], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        let mut gone = Vec::new();
        for id in ids {
            gone.extend(self.delete_subtree(id)?);
        }
        Ok(gone)
    }

    /// Every folder in the index, roots included: (id, device, inode).
    pub fn folders(&self) -> Result<Vec<(i64, u64, u64)>> {
        Ok(self
            .conn
            .prepare("SELECT id, dev, ino FROM entries WHERE is_dir ORDER BY id")?
            .query_map([], |r| {
                Ok((r.get(0)?, r.get::<_, i64>(1)? as u64, r.get::<_, i64>(2)? as u64))
            })?
            .collect::<rusqlite::Result<_>>()?)
    }

    /// The root rows: (id, path).
    pub fn root_rows(&self) -> Result<Vec<(i64, PathBuf)>> {
        Ok(self
            .conn
            .prepare("SELECT id, raw FROM entries WHERE parent = 0 ORDER BY id")?
            .query_map([], |r| {
                Ok((
                    r.get(0)?,
                    PathBuf::from(OsString::from_vec(r.get::<_, Vec<u8>>(1)?)),
                ))
            })?
            .collect::<rusqlite::Result<_>>()?)
    }

    /// Marks folder `id` as needing a walk: what is below it may be wrong.
    pub fn mark_dirty(&self, id: i64) -> Result<()> {
        self.conn
            .prepare_cached("INSERT OR IGNORE INTO dirty(id) VALUES (?1)")?
            .execute([id])?;
        Ok(())
    }

    pub fn clear_dirty(&self, id: i64) -> Result<()> {
        self.conn
            .prepare_cached("DELETE FROM dirty WHERE id = ?1")?
            .execute([id])?;
        Ok(())
    }

    /// The dirty folders that still exist.
    pub fn dirty(&self) -> Result<Vec<i64>> {
        Ok(self
            .conn
            .prepare("SELECT d.id FROM dirty d JOIN entries e ON e.id = d.id ORDER BY d.id")?
            .query_map([], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?)
    }

    /// Whether the first full index has finished (until then, walks run on battery).
    pub fn indexed(&self) -> Result<bool> {
        Ok(self.meta("indexed")? == Some(1))
    }

    pub fn set_indexed(&self) -> Result<()> {
        self.set_meta("indexed", 1)
    }

    /// The full path of entry `id`, or None if it (or a parent) no longer exists.
    /// `cache` holds (parent, name) rows across calls in one search.
    pub fn path_of(&self, id: i64, cache: &mut HashMap<i64, (i64, Vec<u8>)>) -> Result<Option<PathBuf>> {
        let mut parts: Vec<Vec<u8>> = Vec::new();
        let mut current = id;
        // Bounded, so a damaged parent chain can't loop forever.
        for _ in 0..4096 {
            let (parent, raw) = match cache.entry(current) {
                std::collections::hash_map::Entry::Occupied(e) => e.into_mut(),
                std::collections::hash_map::Entry::Vacant(e) => {
                    let row = self
                        .conn
                        .prepare_cached("SELECT parent, raw FROM entries WHERE id = ?1")?
                        .query_row([current], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, Vec<u8>>(1)?)))
                        .optional()?;
                    match row {
                        Some(row) => e.insert(row),
                        None => return Ok(None),
                    }
                }
            };
            parts.push(raw.clone());
            if *parent == 0 {
                let mut path = PathBuf::from(OsString::from_vec(parts.pop().unwrap_or_default()));
                for part in parts.iter().rev() {
                    path.push(std::ffi::OsStr::from_bytes(part));
                }
                return Ok(Some(path));
            }
            current = *parent;
        }
        Ok(None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ids(c: &[Candidate]) -> Vec<i64> {
        let mut v: Vec<i64> = c.iter().map(|c| c.id).collect();
        v.sort();
        v
    }

    #[test]
    fn upsert_keeps_the_id_and_updates_fields() {
        let s = Store::open_in_memory().unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/home/u"), g).unwrap();
        let a = s.upsert(root, b"Report.pdf", false, 10, 100, g).unwrap();
        let b = s.upsert(root, b"Report.pdf", false, 20, 200, g).unwrap();
        assert_eq!(a, b);
        assert_eq!(s.entry_count().unwrap(), 1);
        let c = s.prefix("report", 10, 0).unwrap();
        assert_eq!(c.len(), 1);
        assert_eq!(c[0].mtime, 200);
        let size: i64 = s
            .conn
            .query_row("SELECT size FROM entries WHERE id = ?1", [a], |r| r.get(0))
            .unwrap();
        assert_eq!(size, 20);
    }

    #[test]
    fn sweep_removes_unseen_rows_from_the_table_and_the_fts_index() {
        let s = Store::open_in_memory().unwrap();
        let g1 = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/r"), g1).unwrap();
        s.upsert(root, b"keep-notes.txt", false, 1, 1, g1).unwrap();
        s.upsert(root, b"gone-notes.txt", false, 1, 1, g1).unwrap();
        let g2 = s.begin_crawl().unwrap();
        assert!(g2 > g1);
        s.upsert_root(Path::new("/r"), g2).unwrap();
        s.upsert(root, b"keep-notes.txt", false, 1, 1, g2).unwrap();
        assert_eq!(s.sweep(g2).unwrap(), 1);
        let hits = s.substring("notes", 10, 0).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].lname, "keep-notes.txt");
        assert!(s.substring("gone", 10, 0).unwrap().is_empty());
        // The FTS index itself, not only the join back to entries, lost the name.
        let postings: i64 = s
            .conn
            .query_row(
                "SELECT count(*) FROM names WHERE names MATCH '\"gone\"'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(postings, 0);
    }

    /// What the system's own `df` says, give or take what others write meanwhile.
    #[test]
    fn free_space_is_what_the_disk_has() {
        let dir = std::env::temp_dir();
        let free = free_space(&dir).unwrap();
        let out = std::process::Command::new("df")
            .arg("-Pk")
            .arg(&dir)
            .output()
            .unwrap();
        let text = String::from_utf8(out.stdout).unwrap();
        let line = text.lines().nth(1).unwrap();
        // Counted from the size used in percent, as a file system's name may hold spaces.
        let fields: Vec<&str> = line.split_whitespace().collect();
        let percent = fields.iter().position(|f| f.ends_with('%')).unwrap();
        let df = fields[percent - 1].parse::<u64>().unwrap() * 1024;
        assert!(free.abs_diff(df) < df / 5 + (1 << 30), "{free}, df says {df}");
        assert!(free_space(&dir.join("no such folder")).is_err());
    }

    /// The record read against FTS5 itself: a merge begun and not finished, and its end. Cut
    /// short anywhere it reads as nothing, or as a record without that merge.
    #[test]
    fn a_merge_under_way_is_read_from_fts5s_record() {
        let s = Store::open_in_memory().unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/r"), g).unwrap();
        for i in 0..3 {
            s.begin().unwrap();
            for j in 0..2000 {
                let name = format!("{:x}-{i}-{j}", (i * 2000 + j) * 7_919);
                s.upsert(root, name.as_bytes(), false, 1, 1, g).unwrap();
            }
            s.commit().unwrap();
        }
        let record = || s.fts_structure(&NAMES).unwrap();
        let merge = |n: i64| {
            s.conn
                .execute("INSERT INTO names(names, rank) VALUES ('merge', ?1)", [n])
                .unwrap()
        };
        let segments = || -> Vec<i64> {
            let mut st = s.conn.prepare("SELECT DISTINCT segid FROM names_idx").unwrap();
            let ids = st.query_map([], |r| r.get(0)).unwrap();
            ids.map(|r| r.unwrap()).collect()
        };
        assert_eq!(merges(&record()), Some(vec![]));
        let before = segments();
        merge(-1);
        let (begun, now) = (record(), segments());
        let found = merges(&begun).unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].inputs, before.len());
        assert!(before.contains(&found[0].first_input));
        assert!(now.contains(&found[0].output) && !before.contains(&found[0].output));
        for n in 0..begun.len() {
            assert!(merges(&begun[..n]).is_none_or(|m| m.is_empty()), "{n} bytes");
        }
        assert_eq!(merges(&[0, 0, 0, 1, 0xFF, 0, 0, 1, 1, 1, 1]), None);
        merge(1);
        assert_eq!(merges(&record()), Some(found), "the same one");
        for _ in 0..1000 {
            merge(64);
        }
        assert_eq!(merges(&record()), Some(vec![]));
    }

    #[test]
    fn substring_matches_inside_names_and_is_case_insensitive() {
        let s = Store::open_in_memory().unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/r"), g).unwrap();
        let a = s.upsert(root, b"Invoice-2026.PDF", false, 1, 1, g).unwrap();
        s.upsert(root, b"other.txt", false, 1, 1, g).unwrap();
        assert_eq!(ids(&s.substring("voice", 10, 0).unwrap()), vec![a]);
        assert_eq!(ids(&s.substring("2026.pdf", 10, 0).unwrap()), vec![a]);
        // Trigram matching is exact: a typo finds nothing here.
        assert!(s.substring("invoce", 10, 0).unwrap().is_empty());
    }

    #[test]
    fn query_text_is_never_fts5_syntax() {
        let s = Store::open_in_memory().unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/r"), g).unwrap();
        let odd = s
            .upsert(root, br#"a "quoted" AND -minus* NEAR(x).txt"#, false, 1, 1, g)
            .unwrap();
        s.upsert(root, b"plain.txt", false, 1, 1, g).unwrap();
        for q in [
            r#""quoted""#,
            "and -minus*",
            "near(x)",
            "-mi",
            r#"" and"#,
            "***",
            "\"\"\"",
        ] {
            let hits = s.substring(q, 10, 0);
            assert!(hits.is_ok(), "query {q:?} failed: {hits:?}");
            let hits = hits.unwrap();
            let expected: Vec<i64> = if fold(br#"a "quoted" AND -minus* NEAR(x).txt"#).contains(q) {
                vec![odd]
            } else {
                vec![]
            };
            assert_eq!(ids(&hits), expected, "query {q:?}");
        }
    }

    #[test]
    fn non_ascii_names_fold_case() {
        let s = Store::open_in_memory().unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/r"), g).unwrap();
        let a = s
            .upsert(root, "ÄRGER Über Σίσυφος.txt".as_bytes(), false, 1, 1, g)
            .unwrap();
        assert_eq!(ids(&s.substring("über", 10, 0).unwrap()), vec![a]);
        assert_eq!(ids(&s.substring("σίσυφος", 10, 0).unwrap()), vec![a]);
        assert_eq!(ids(&s.prefix("ärg", 10, 0).unwrap()), vec![a]);
    }

    #[test]
    fn paths_are_rebuilt_from_raw_bytes_including_non_utf8_and_newlines() {
        let s = Store::open_in_memory().unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/home/u"), g).unwrap();
        let dir = s.upsert(root, b"odd\nfolder", true, 0, 1, g).unwrap();
        let file = s.upsert(dir, b"caf\xe9-latin1.txt", false, 1, 1, g).unwrap();
        let mut cache = HashMap::new();
        let path = s.path_of(file, &mut cache).unwrap().unwrap();
        assert_eq!(
            path.as_os_str().as_bytes(),
            b"/home/u/odd\nfolder/caf\xe9-latin1.txt"
        );
        // The invalid byte becomes U+FFFD for searching; the path keeps the real byte.
        assert_eq!(ids(&s.substring("latin1", 10, 0).unwrap()), vec![file]);
        assert_eq!(ids(&s.substring("f\u{fffd}-l", 10, 0).unwrap()), vec![file]);
        assert_eq!(ids(&s.prefix("caf\u{fffd}", 10, 0).unwrap()), vec![file]);
        assert!(s.path_of(999_999, &mut cache).unwrap().is_none());
    }

    #[test]
    fn roots_are_not_results() {
        let s = Store::open_in_memory().unwrap();
        let g = s.begin_crawl().unwrap();
        s.upsert_root(Path::new("/home/reports"), g).unwrap();
        assert!(s.prefix("reports", 10, 0).unwrap().is_empty());
        assert!(s.substring("reports", 10, 0).unwrap().is_empty());
        assert_eq!(s.roots().unwrap(), vec![PathBuf::from("/home/reports")]);
    }

    #[test]
    fn settings_round_trip() {
        let s = Store::open_in_memory().unwrap();
        assert!(!s.include_hidden().unwrap());
        s.set_include_hidden(true).unwrap();
        assert!(s.include_hidden().unwrap());
        s.set_excludes(&[PathBuf::from("/a/b"), PathBuf::from("/a/b"), PathBuf::from("/c")])
            .unwrap();
        assert_eq!(
            s.excludes().unwrap(),
            vec![PathBuf::from("/a/b"), PathBuf::from("/c")]
        );
        s.set_excludes(&[]).unwrap();
        assert!(s.excludes().unwrap().is_empty());
    }

    fn table() -> Arc<MimeTable> {
        Arc::new(MimeTable::parse(
            b"50:application/pdf:*.pdf\n50:image/png:*.png\n50:text/plain:*.txt\n\
              50:application/vnd.oasis.opendocument.presentation:*.odp\n",
            b"",
        ))
    }

    fn columns(s: &Store, id: i64) -> (String, i64, String) {
        s.conn
            .query_row(
                "SELECT ext, kinds, initials FROM entries WHERE id = ?1",
                [id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap()
    }

    /// `entry_kinds` holds exactly one row per kind bit of every entry, at its mtime.
    fn assert_kinds_in_step(s: &Store) {
        let expected = format!(
            "SELECT b, e.mtime, e.id FROM entries e, (SELECT column1 AS b FROM (VALUES {KIND_BITS})) WHERE e.kinds & b"
        );
        for sql in [
            format!("SELECT count(*) FROM (SELECT kind, mtime, id FROM entry_kinds EXCEPT {expected})"),
            format!("SELECT count(*) FROM ({expected} EXCEPT SELECT kind, mtime, id FROM entry_kinds)"),
        ] {
            let n: i64 = s.conn.query_row(&sql, [], |r| r.get(0)).unwrap();
            assert_eq!(n, 0, "{sql}");
        }
    }

    use crate::mime::Kind;

    #[test]
    fn ext_is_the_text_after_an_inner_last_dot_of_a_file() {
        assert_eq!(ext_of("report.pdf", false), "pdf");
        assert_eq!(ext_of("archive.tar.gz", false), "gz");
        assert_eq!(ext_of(".profile", false), "");
        assert_eq!(ext_of("name.", false), "");
        assert_eq!(ext_of("makefile", false), "");
        assert_eq!(ext_of(".config.json", false), "json");
        assert_eq!(ext_of("photos.2024", true), "");
        assert_eq!(ext_of("café.ödt", false), "ödt");
    }

    #[test]
    fn initials_split_at_symbols_case_changes_and_digits() {
        assert_eq!(initials_of(b"invoice-report.pdf", false), "ir");
        assert_eq!(initials_of(b"MyTaxReturn2024.ods", false), "mtr2");
        assert_eq!(initials_of(b"report2024final", false), "r2f");
        assert_eq!(initials_of(b"HTMLParser.rs", false), "h");
        assert_eq!(initials_of(b"Notes", false), "n");
        assert_eq!(initials_of(b".profile", false), "p");
        assert_eq!(initials_of(b"name.", false), "n");
        // A folder's dots are part of its name.
        assert_eq!(initials_of(b"my.photos", true), "mp");
        assert_eq!(initials_of(b"my.photos", false), "m");
        assert_eq!(initials_of("Über Straße_Ελλάδα".as_bytes(), false), "üsε");
        assert_eq!(initials_of(b"---", false), "");
        assert_eq!(initials_of(b"caf\xe9 bar", false), "cb");
    }

    #[test]
    fn every_writer_fills_the_derived_columns() {
        let s = Store::open_in_memory_with(table()).unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/home/u.v"), g).unwrap();
        assert_eq!(columns(&s, root), (String::new(), 0, "uv".into()));
        let doc = Kind::Document.bit();
        let a = s.upsert(root, b"Annual-Report.PDF", false, 5, 1, g).unwrap();
        assert_eq!(columns(&s, a), ("pdf".into(), doc, "ar".into()));
        let st = Stat {
            size: 5,
            mtime: 2,
            ino: 9,
            ..Stat::default()
        };
        let b = s.put(root, b"slides.odp", &st, g).unwrap().id;
        assert_eq!(
            columns(&s, b),
            ("odp".into(), doc | Kind::Presentation.bit(), "s".into())
        );
        // A folder: no extension and no kinds, whatever its name.
        let dir = Stat { is_dir: true, ..st };
        let d = s.put(root, b"backup.pdf", &dir, g).unwrap().id;
        assert_eq!(columns(&s, d), (String::new(), 0, "bp".into()));
        // A rename changes them all; an empty file has no kinds.
        s.move_row(a, root, b"PhotoAlbum.png", g).unwrap();
        assert_eq!(columns(&s, a), ("png".into(), Kind::Image.bit(), "pa".into()));
        let empty = Stat { size: 0, ..st };
        let e = s.put(root, b"empty.pdf", &empty, g).unwrap().id;
        assert_eq!(columns(&s, e).1, 0);
        // It gets them with content.
        s.put(root, b"empty.pdf", &st, g).unwrap();
        assert_eq!(columns(&s, e).1, doc);
        assert_kinds_in_step(&s);
    }

    #[test]
    fn a_file_saved_over_another_takes_its_kinds_from_the_name_it_keeps() {
        let s = Store::open_in_memory_with(table()).unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/r"), g).unwrap();
        let st = |size, ino| Stat {
            size,
            mtime: 1,
            ino,
            ..Stat::default()
        };
        let target = s.put(root, b"doc.pdf", &st(0, 1), g).unwrap().id;
        let tmp = s.put(root, b"doc.pdf.tmp", &st(7, 2), g).unwrap().id;
        assert_eq!(columns(&s, target).1, 0);
        s.move_row(tmp, root, b"doc.pdf", g).unwrap();
        assert_eq!(
            columns(&s, target),
            ("pdf".into(), Kind::Document.bit(), "d".into())
        );
        assert!(s.row(tmp).unwrap().is_none());
        assert_kinds_in_step(&s);
    }

    #[test]
    fn entry_kinds_follow_mtime_changes_and_deletes() {
        let s = Store::open_in_memory_with(table()).unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/r"), g).unwrap();
        let dir = s.upsert(root, b"d", true, 0, 1, g).unwrap();
        for i in 0..20 {
            s.upsert(dir, format!("f{i}.odp").as_bytes(), false, 1, i, g)
                .unwrap();
        }
        s.upsert(dir, b"f3.odp", false, 1, 99, g).unwrap();
        assert_kinds_in_step(&s);
        s.delete_subtree(dir).unwrap();
        assert_kinds_in_step(&s);
        let rows: i64 = s
            .conn
            .query_row("SELECT count(*) FROM entry_kinds", [], |r| r.get(0))
            .unwrap();
        assert_eq!(rows, 0);
        let g2 = s.begin_crawl().unwrap();
        s.upsert(root, b"x.png", false, 1, 1, g).unwrap();
        s.sweep(g2).unwrap();
        assert_kinds_in_step(&s);
    }

    /// In a damaged index SQLite can refuse to undo a step, on a full disk to end one. Here it
    /// is told to refuse.
    #[test]
    fn a_change_that_fails_leaves_nothing_open_and_nothing_changed() {
        use rusqlite::hooks::{AuthAction, AuthContext, Authorization, TransactionOperation};
        let refuse = |s: &Store, what: Option<TransactionOperation>| {
            s.conn
                .authorizer(Some(move |c: AuthContext<'_>| match c.action {
                    AuthAction::Savepoint { operation, .. } if Some(operation) == what => Authorization::Deny,
                    _ => Authorization::Allow,
                }))
                .unwrap();
        };
        let s = Store::open_in_memory().unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/home/u"), g).unwrap();
        let id = s.upsert(root, b"a.txt", false, 1, 1, g).unwrap();
        let faded = s.upsert(root, b"b.txt", false, 1, 1, g).unwrap();
        let (old, new) = ([PathBuf::from("/old")], [PathBuf::from("/new")]);
        s.set_policy(&old, &old, false).unwrap();
        s.conn
            .execute("INSERT INTO opens(id, score, at) VALUES (?1, 0, 0)", [faded])
            .unwrap();
        let all = || -> String {
            let opens: String = s
                .conn
                .query_row("SELECT group_concat(id || ' ' || score) FROM opens", [], |r| {
                    r.get(0)
                })
                .unwrap();
            let hidden = s.meta("hidden").unwrap();
            format!(
                "{:?} {:?} {hidden:?} {opens}",
                s.roots().unwrap(),
                s.excludes().unwrap()
            )
        };
        let before = all();
        // What fails is each change's last write, after others that must not stay.
        type Change<'a> = (&'a str, &'a str, Box<dyn Fn(&Store) -> Result<()> + 'a>);
        let changes: [Change; 3] = [
            (
                "set_policy",
                "INSERT ON meta WHEN new.key = 'policy'",
                Box::new(|s| s.set_policy(&new, &new, true)),
            ),
            (
                "set_excludes",
                "INSERT ON excludes",
                Box::new(|s| s.set_excludes(&new)),
            ),
            (
                "record_open",
                "DELETE ON opens",
                Box::new(|s| s.record_open(id, 1).map(drop)),
            ),
        ];
        for (name, event, change) in &changes {
            s.conn
                .execute_batch(&format!(
                    "CREATE TEMP TRIGGER refuse BEFORE {event} BEGIN SELECT RAISE(ABORT, 'full'); END"
                ))
                .unwrap();
            refuse(&s, Some(TransactionOperation::Rollback));
            let e = change(&s).expect_err(name).to_string();
            assert!(e.contains("full"), "{name} says what went wrong first: {e}");
            assert!(s.conn.is_autocommit(), "{name} left a transaction open");
            refuse(&s, None);
            s.conn.execute_batch("DROP TRIGGER refuse").unwrap();
            assert_eq!(all(), before, "{name}");

            refuse(&s, Some(TransactionOperation::Release));
            change(&s).expect_err(name);
            assert!(
                s.conn.is_autocommit(),
                "{name} left a transaction open at its end"
            );
            refuse(&s, None);
            assert_eq!(all(), before, "{name}, at its end");
        }
        for (name, _, change) in &changes {
            change(&s).expect(name);
        }
        assert_ne!(all(), before);
    }

    /// A read that can't be ended would show the same old index from then on.
    #[test]
    fn a_snapshot_that_cannot_be_ended_is_not_kept() {
        use rusqlite::hooks::{AuthAction, AuthContext, Authorization, TransactionOperation};
        let s = Store::open_in_memory().unwrap();
        let mut left = 1;
        s.conn
            .authorizer(Some(move |c: AuthContext<'_>| match c.action {
                // `COMMIT` is refused, once.
                AuthAction::Transaction {
                    operation: TransactionOperation::Unknown,
                } if left > 0 => {
                    left -= 1;
                    Authorization::Deny
                }
                _ => Authorization::Allow,
            }))
            .unwrap();
        assert!(s.snapshot(|| s.entry_count()).is_err());
        assert!(s.conn.is_autocommit());
        assert_eq!(s.snapshot(|| s.entry_count()).unwrap(), 0);
    }

    #[test]
    fn deleting_an_entry_deletes_its_opens_row() {
        let s = Store::open_in_memory_with(table()).unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/r"), g).unwrap();
        let a = s.upsert(root, b"a.pdf", false, 1, 1, g).unwrap();
        s.conn
            .execute("INSERT INTO opens(id, score, at) VALUES (?1, 1.0, 0)", [a])
            .unwrap();
        s.delete_subtree(a).unwrap();
        let n: i64 = s
            .conn
            .query_row("SELECT count(*) FROM opens", [], |r| r.get(0))
            .unwrap();
        assert_eq!(n, 0);
    }

    #[test]
    fn a_changed_globs2_recomputes_kinds_once() {
        let s = Store::open_in_memory_with(table()).unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/r"), g).unwrap();
        let a = s.upsert(root, b"song.mp3", false, 1, 1, g).unwrap();
        let b = s.upsert(root, b"a.pdf", false, 1, 1, g).unwrap();
        assert!(!s.refresh_kinds().unwrap(), "same table: nothing to do");
        assert_eq!(columns(&s, a).1, 0);
        let s = Store {
            mime: Arc::new(MimeTable::parse(b"50:audio/mpeg:*.mp3\n", b"")),
            ..s
        };
        assert!(s.refresh_kinds().unwrap());
        assert_eq!(columns(&s, a).1, Kind::Audio.bit());
        assert_eq!(columns(&s, b).1, 0);
        assert_kinds_in_step(&s);
        assert!(!s.refresh_kinds().unwrap());
    }

    #[test]
    fn filter_only_lookups_read_an_index_in_order() {
        let s = Store::open_in_memory_with(table()).unwrap();
        for (q, index) in [
            ("ext:pdf", "entries_ext"),
            ("type:image", "SEARCH k USING PRIMARY KEY (kind=?)"),
            ("file:", "entries_dir"),
            ("folder:", "entries_dir"),
            ("ext:pdf type:image file:", "entries_ext"),
        ] {
            let plan = s
                .query_plan(Lookup::Newest, &crate::query::parse(q).filters)
                .unwrap()
                .join("\n");
            assert!(plan.contains(index), "{q}: {plan}");
            assert!(!plan.contains("TEMP B-TREE"), "{q}: {plan}");
        }
    }

    #[test]
    fn filters_never_take_over_the_name_lookups() {
        let s = Store::open_in_memory_with(table()).unwrap();
        let f = crate::query::parse("ext:pdf;odt type:document file:").filters;
        for lookup in [Lookup::Prefix, Lookup::Whole, Lookup::Stem] {
            let plan = s.query_plan(lookup, &f).unwrap().join("\n");
            assert!(plan.contains("SEARCH e USING INDEX entries_lname"), "{plan}");
        }
        let sub = s.query_plan(Lookup::Substring, &f).unwrap().join("\n");
        assert!(sub.contains("VIRTUAL TABLE"), "{sub}");
    }

    #[test]
    fn newest_merges_streams_newest_first_and_stops_at_max() {
        let s = Store::open_in_memory_with(table()).unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/r"), g).unwrap();
        for i in 0..10 {
            s.upsert(root, format!("{i}.pdf").as_bytes(), false, 1, i * 2, g)
                .unwrap();
            s.upsert(root, format!("{i}.txt").as_bytes(), false, 1, i * 2 + 1, g)
                .unwrap();
        }
        let f = crate::query::parse("ext:pdf;txt").filters;
        let mut got = Vec::new();
        let read = s
            .newest(&f, 5, &mut |c| {
                got.push(c.mtime);
                Ok(true)
            })
            .unwrap();
        // Five rows read in all: four shown, and the other stream's head that 16 was
        // compared with.
        assert_eq!(read, 5);
        assert_eq!(got, [19, 18, 17, 16]);
        let mut n = 0;
        s.newest(&f, 100, &mut |_| {
            n += 1;
            Ok(n < 3)
        })
        .unwrap();
        assert_eq!(n, 3);
        // in: alone has no index to read.
        let read = s
            .newest(&crate::query::parse("in:r").filters, 100, &mut |_| Ok(true))
            .unwrap();
        assert_eq!(read, 0);
    }

    #[test]
    fn folders_named_uses_trigrams_or_a_scan_of_folders() {
        let s = Store::open_in_memory_with(table()).unwrap();
        let g = s.begin_crawl().unwrap();
        let root = s.upsert_root(Path::new("/home/Projects"), g).unwrap();
        let tax = s.upsert(root, b"Tax Returns", true, 0, 1, g).unwrap();
        s.upsert(root, b"tax returns.pdf", false, 1, 1, g).unwrap();
        let x = s.upsert(tax, b"x", true, 0, 1, g).unwrap();
        let named = |t| {
            let mut v = s.folders_named(t).unwrap();
            v.sort();
            v
        };
        assert_eq!(named("tax ret"), [tax]);
        assert_eq!(named("proj"), [root]);
        assert_eq!(named("x"), [tax, x]);
        assert_eq!(named("ax"), [tax]);
        assert!(named("zzz").is_empty());
    }
}
