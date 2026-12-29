//! content.rs
//!
//! The content index: the text of documents, for search inside them (step 1a of
//! `docs/plans/content-search.md`).
//!
//! A second database, `content.sqlite`, beside the names index and attached to its
//! connection as schema `content`, so one query can join a document's text to its row
//! in `main.entries` (filters, paths). Its own application id (`VSC1`), schema version
//! and side files: turning content search off deletes one file and leaves names alone.
//!
//! - `docs`: one row per file tried: the text's own id, the file's `entries.id`
//!   (`entry`) and its identity. Only `docs` knows about `entries`, so a names rebuild
//!   changes these small rows and leaves the text where it is. When a file is deleted from
//!   the names index, or is another file or has other content there, its row lets go of it
//!   right after ([`Store::settle_noted`]), so no search shows its text; the text is deleted
//!   before the next checkpoint. [`Store::settle`] does so for files that may not be read any
//!   more, or that only the disk shows to be changed.
//! - `bodies`: the text itself, one row per document (id = `docs.id`), after [`normalize`]:
//!   what snippets are cut from.
//! - `texts`: the FTS5 index of the same documents (rowid = `docs.id`), without their text.
//!   It gets [`index_text`]: letters of scripts written without spaces, and Hangul, as
//!   overlapping pairs, folded as names and queries are (`store::fold_char`). A text is
//!   taken out by giving FTS5 the same words again, so both functions may change only with
//!   [`SCHEMA_VERSION`].
//!
//!   Secure delete is on in SQLite and in FTS5, so a deleted document's text, and its
//!   words' places in the index, leave the file (and, after a checkpoint, the WAL). One
//!   trace stays: a word that began a page of the index, or its first letters, stays as the
//!   page's key in `texts_idx`. [`Store::clean_index`] removes those.
//! - `pending`: files waiting to be read, for the daemon ([`Store::queue_documents`]).
//! - `meta`: the schema version and the names index's incarnation this index's ids
//!   belong to. While they differ (the names index was rebuilt), content search finds
//!   nothing until [`Store::rekey_content`] maps the rows to the new ids.
//!
//! Queries ([`match_expr`]) treat the user's text as plain words, never FTS5 syntax.
//! [`search_content`] reads matches best first (bm25) within a time budget, then in
//! rowid order; [`snippets`] cuts a short text around the first match; [`merge`] puts
//! content results after name results.
//!
//! Author: Kayyleb
//! Created: 2026-12-21
//! License: GPL-3.0-or-later

use std::borrow::Cow;
use std::collections::{HashMap, HashSet, VecDeque};
use std::ffi::{OsStr, OsString};
use std::fs::{self, Permissions};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use rusqlite::config::DbConfig;
use rusqlite::types::{FromSqlError, Type, Value};
use rusqlite::{Connection, ErrorCode, OptionalExtension, params, params_from_iter};
use unicode_normalization::UnicodeNormalization;
use unicode_normalization::char::{decompose_canonical, is_combining_mark};

use crate::extract::Group;
use crate::never_read::NeverRead;
use crate::query::{Filters, Query};
use crate::rules::Rules;
use crate::search::Hit;
use crate::store::{
    self, CLEAN_EVERY, CUT_SHORT, Cleaning, Error, Existing, FtsIndex, Result, Store, check_folder,
    check_owner, check_side_files, conditions, create_file, existing, fold, fold_char, follow_link, phrase,
    remove_stale_staging,
};

/// SQLite's `application_id` for a content index ("VSC1").
pub const APPLICATION_ID: i32 = 0x5653_4331;

/// Bumped when the content schema changes; an index with another version is rebuilt
/// (its text is lost and read again). 2: pairs of letters, and the text in `bodies`. 3: folded
/// here before the tokenizer folds.
pub const SCHEMA_VERSION: i64 = 3;

/// The Unicode versions that decide where [`index_text`] splits (Rust's and the
/// normalization crate's), as one number kept in `meta`. A build with others could split a
/// stored text differently and leave some of its words behind when it is deleted, so such
/// an index is made again, as one of another schema.
const UNICODE: i64 = {
    let (a, b) = (char::UNICODE_VERSION, unicode_normalization::UNICODE_VERSION);
    // Major and minor of each, two decimal digits apiece.
    (a.0 as i64 * 100 + a.1 as i64) * 10_000 + b.0 as i64 * 100 + b.1 as i64
};

/// The content index's file name, beside `index.sqlite`.
pub const FILE_NAME: &str = "content.sqlite";

/// Where the content index of the names index at `db` is: [`FILE_NAME`] beside
/// `index.sqlite`, and beside any other name that name with `.content` after it, so that two
/// indexes in one folder have one each. If `db` is a link, beside what it points to.
pub fn path_beside(db: &Path) -> Result<PathBuf> {
    let mut path = follow_link(db)?;
    let name = name_beside(path.file_name().ok_or(Error::NotAnIndex)?);
    path.set_file_name(name);
    Ok(path)
}

/// The name of the content index beside a names index called `name` ([`path_beside`]).
pub fn name_beside(name: &OsStr) -> OsString {
    if name == "index.sqlite" {
        return OsString::from(FILE_NAME);
    }
    let mut name = name.to_owned();
    name.push(".content");
    name
}

/// FTS5's tokenizer for document text: case folded, Latin diacritics removed, and
/// combining marks (`M*`) kept inside words, so Devanagari and other scripts whose
/// vowels are marks stay whole words.
pub const TOKENIZE: &str = "unicode61 remove_diacritics 2 categories 'L* N* Co M*'";

/// The prefix index FTS5 keeps for `texts` (`prefix=` option), or None. Step 1a's
/// measurement (`docs/benchmarks/content-search-1a-results.md`) chose `prefix='3'`: 3-letter
/// prefixes take 8 ms instead of 90 ms on 10,000 documents, for 8% more file.
pub const PREFIX_INDEX: Option<u32> = Some(3);

/// A query's last word is searched as a prefix when it has at least this many
/// characters: from 3, which the prefix index serves.
pub const PREFIX_MIN: usize = 3;

/// At most this much text per document, in bytes, before [`normalize`]; longer text is
/// cut and the document marked `partial`.
pub const MAX_TEXT: usize = 1 << 20;

/// A run of combining marks longer than this is cut (Unicode's stream-safe limit), so
/// hostile text can't make normalization quadratic.
pub const MAX_MARKS: usize = 30;

/// At most this many words of a query are searched.
pub const MAX_WORDS: usize = 8;

/// At most this many parts of a query (letters of scripts indexed in pairs, and words) are
/// searched, over all its words; the rest is ignored, so a longer query finds what its
/// beginning finds. Each part costs a list to read, all of them before the first look at
/// the clock: with this many, about 50 ms at worst (1 MiB documents of one letter).
pub const MAX_PARTS: usize = 24;

/// The tier given to content-only results: below every name tier (0 to 4, `search`).
pub const CONTENT_TIER: u8 = 5;

/// Results shown in all, content-only results at most and (when there are any) at
/// least, after the owner's decision of 2026-12-21.
pub const RESULTS: usize = 20;
pub const CONTENT_MAX: usize = 8;
pub const CONTENT_MIN: usize = 5;

/// At most this many matches are read per content search: more than one page when
/// `in:` or `keep` rejects many, bounded like the name lookups' pages.
pub const CONTENT_ROWS: i64 = 500;

/// A snippet's length in characters, about.
pub const SNIPPET_CHARS: usize = 80;

/// Markers for the match and the cut edges in a snippet before [`clean_snippet`]:
/// control characters, which stored text never holds ([`normalize`] drops them), so a
/// document can't fake a match or an edge.
const MARK_START: char = '\u{2}';
const MARK_END: char = '\u{3}';
const MARK_CUT: char = '\u{1}';

/// `docs.id` is the text's id: new for each text stored and never used again. `entry` is
/// NULL inside a re-key, while ids change places, and for a text that is to be deleted
/// ([`Store::settle_noted`], `Store::remove_owed_texts`).
///
/// `bodies_id` lists the ids without their texts (`Store::remove_unlinked`).
const SCHEMA: &str = "
CREATE TABLE meta(key TEXT PRIMARY KEY, value INTEGER NOT NULL);
CREATE TABLE docs(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    entry INTEGER UNIQUE,
    dev INTEGER NOT NULL,
    ino INTEGER NOT NULL,
    size INTEGER NOT NULL,
    mtime_ns INTEGER NOT NULL,
    ctime_ns INTEGER NOT NULL,
    grp TEXT NOT NULL,
    ver INTEGER NOT NULL,
    state TEXT NOT NULL,
    bytes INTEGER NOT NULL);
CREATE INDEX docs_ino ON docs(ino);
CREATE TABLE bodies(id INTEGER PRIMARY KEY, text TEXT NOT NULL);
CREATE INDEX bodies_id ON bodies(id);
CREATE TABLE pending(id INTEGER PRIMARY KEY, mtime INTEGER NOT NULL);
CREATE INDEX pending_mtime ON pending(mtime);
";

/// What has changed in the names index and wasn't looked into yet for the texts
/// ([`Store::settle_noted`], [`Store::settle`]). A database in memory, attached beside the content
/// index as `notes`: what is written to it goes into the names' transactions, where an error of
/// the content index, or of a full disk, must not be met.
///
/// `noted_files` are entries with another file, size, time or name, or none; `noted_inodes` the
/// inodes of files that changed or lost a name, as other hard links have a row of their own, with
/// the size and time they have now if known; `noted_folders` those that moved, or where a file
/// that marks a private folder came or went; `looks` the entries with a text that are to be
/// looked at on the disk, 0 or `due` ([`Store::settle`]'s time, in ms) if their file wasn't there
/// the first time.
const NOTES: &str = "
CREATE TABLE notes.noted_files(id INTEGER PRIMARY KEY);
CREATE TABLE notes.noted_inodes(ino INTEGER PRIMARY KEY, size INTEGER, mtime INTEGER);
CREATE TABLE notes.noted_folders(id INTEGER PRIMARY KEY);
CREATE TABLE notes.looks(id INTEGER PRIMARY KEY, due INTEGER NOT NULL DEFAULT 0);
CREATE INDEX notes.looks_due ON looks(due);
";

/// On the writer's connection while the content index is attached and its ids are this names
/// index's: they write down what changes there. TEMP triggers, so the names index's file has
/// none; their bodies can't name a schema, but only `notes` has these tables. A folder is noted
/// for a new name or place only: its size and time change with what is in it.
/// (`INSERT OR IGNORE` would fail instead where an upsert fires the trigger: its own rule for
/// conflicts holds in here too. An upsert clause keeps its meaning.)
const NOTING_TRIGGERS: &str = "
CREATE TEMP TRIGGER IF NOT EXISTS content_note_ad AFTER DELETE ON main.entries WHEN NOT old.is_dir BEGIN
    INSERT INTO noted_files(id) VALUES (old.id) ON CONFLICT(id) DO UPDATE SET id = id;
    INSERT INTO noted_inodes(ino) SELECT old.ino WHERE old.ino != 0
        ON CONFLICT(ino) DO UPDATE SET ino = ino;
END;
CREATE TEMP TRIGGER IF NOT EXISTS content_note_au AFTER UPDATE OF ino, size, mtime ON main.entries
    WHEN NOT new.is_dir AND (old.ino != new.ino OR old.size != new.size OR old.mtime != new.mtime) BEGIN
    INSERT INTO noted_files(id) VALUES (new.id) ON CONFLICT(id) DO UPDATE SET id = id;
    INSERT INTO noted_inodes(ino) SELECT old.ino WHERE old.ino NOT IN (0, new.ino)
        ON CONFLICT(ino) DO UPDATE SET ino = ino;
    INSERT INTO noted_inodes(ino, size, mtime) SELECT new.ino, new.size, new.mtime WHERE new.ino != 0
        ON CONFLICT(ino) DO UPDATE SET size = excluded.size, mtime = excluded.mtime;
END;
CREATE TEMP TRIGGER IF NOT EXISTS content_note_file_name AFTER UPDATE OF parent, raw ON main.entries
    WHEN NOT new.is_dir AND (old.parent != new.parent OR old.raw != new.raw) BEGIN
    INSERT INTO noted_files(id) VALUES (new.id) ON CONFLICT(id) DO UPDATE SET id = id;
END;
CREATE TEMP TRIGGER IF NOT EXISTS content_note_folder_name AFTER UPDATE OF parent, raw ON main.entries
    WHEN new.is_dir AND (old.parent != new.parent OR old.raw != new.raw) BEGIN
    INSERT INTO noted_folders(id) VALUES (new.id) ON CONFLICT(id) DO UPDATE SET id = id;
END;
";

/// Whether the file a text was read from (`d`, in `docs`) isn't what `e` says is there now. An
/// inode of 0 isn't known (`Store::upsert`).
const CHANGED: &str = "e.ino != 0 AND NOT (e.ino = d.ino AND e.size = d.size
    AND e.mtime = (d.mtime_ns - ((d.mtime_ns % 1000000000) + 1000000000) % 1000000000) / 1000000000)";

/// How long after a file of a text couldn't be seen it is looked for a last time: its event may be
/// on the way ([`Store::settle`]).
pub const LAST_LOOK: Duration = Duration::from_secs(1);

fn millis(at: Duration) -> i64 {
    i64::try_from(at.as_millis()).unwrap_or(i64::MAX)
}

/// The FTS5 index of the texts, for [`Store::clean_index`].
const TEXTS: FtsIndex = FtsIndex {
    schema: "content",
    table: "texts",
};

/// The key in `meta` that says a clean-up is wanted at once: [`ASKED`], then [`BEGUN`].
const SOON: &str = "soon";
const ASKED: i64 = 1;
const BEGUN: i64 = 2;

/// Whether a clean-up of the index of texts should run ([`Store::texts_due`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Due {
    No,
    /// While nobody uses the computer, on AC power and with nothing else to do.
    Idle,
    /// Whatever the computer runs on.
    Now,
}

/// The id of a one-letter text that [`Store::clean_index`] adds while it works. No `docs`
/// row has it (they number from 1), so no search shows it, and one left by a crash is
/// deleted as any text without a row.
const FILLER: i64 = 0;

/// Texts deleted per transaction by [`Store::remove_unlinked`].
const UNLINKED_BATCH: usize = 20;

/// Bytes of text deleted per call of [`Store::checkpoint`], about 0.1 s of work.
const OWED_BYTES: i64 = 64 << 10;

/// More text than this to delete, or than a [`BULK_SHARE`]th of the file, is taken out in bulk.
///
/// With secure-delete on, each portion has FTS5 write most of the index's pages again, as common
/// words are on all of them: 8 GB in all for half of an index of 94 MB. In bulk, FTS5 only
/// notes for each word that the text is gone, and a clean-up right after writes the index once
/// without them. Until that has ended the words are in the file; the texts themselves aren't.
const BULK_LEAST: i64 = 1 << 20;
const BULK_SHARE: i64 = 64;
/// [`OWED_BYTES`] in bulk.
const BULK_BYTES: i64 = 512 << 10;

/// The key in `meta` that says how far deleting in bulk is: [`DELETING`], then [`MERGING`] until
/// a clean-up that began after it has gone through the whole index. One that hasn't
/// ([`CUT_SHORT`]) is followed by another, counted up from there to [`LAST_MERGING`]: it has to end some time.
const BULK: &str = "bulk";
const DELETING: i64 = 1;
const MERGING: i64 = 2;
const LAST_MERGING: i64 = 5;

/// The key in `meta` for [`Store::floor`].
const FLOOR: &str = "floor";
/// The key in `meta` for the size the index was last allowed ([`Store::set_limit`]).
const LIMIT: &str = "limit";

/// The SQL that makes `texts` (contentless: the text is in `bodies`), with a prefix index of `prefix` characters or none.
fn texts_sql(prefix: Option<u32>) -> String {
    let prefix = prefix.map_or(String::new(), |n| format!(", prefix='{n}'"));
    format!(
        "CREATE VIRTUAL TABLE texts USING fts5(text, content='', tokenize=\"{TOKENIZE}\", detail=full{prefix})"
    )
}

/// A file's identity when its text was read: `lstat`'s device, inode, size and times
/// in nanoseconds. Text whose file no longer has it is stale; but the same filesystem can
/// get another `dev` at the next boot (see `store::Row::dev`), so a `dev` that differs
/// alone doesn't make it stale.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Identity {
    pub dev: u64,
    pub ino: u64,
    pub size: i64,
    pub mtime_ns: i64,
    pub ctime_ns: i64,
}

impl Identity {
    /// The file's at `path` now, links not followed. None if it isn't there or can't be seen.
    pub fn of(path: &Path) -> Option<Identity> {
        fs::symlink_metadata(path).ok().as_ref().map(Identity::from)
    }

    /// [`Identity::of`], if it is a regular file.
    pub fn of_file(path: &Path) -> Option<Identity> {
        let m = fs::symlink_metadata(path).ok()?;
        m.is_file().then(|| Identity::from(&m))
    }
}

impl From<&fs::Metadata> for Identity {
    fn from(m: &fs::Metadata) -> Identity {
        let ns = |s: i64, ns: i64| s.saturating_mul(1_000_000_000).saturating_add(ns);
        Identity {
            dev: m.dev(),
            ino: m.ino(),
            size: m.size() as i64,
            mtime_ns: ns(m.mtime(), m.mtime_nsec()),
            ctime_ns: ns(m.ctime(), m.ctime_nsec()),
        }
    }
}

/// What the index says of a file that was read, or that couldn't be.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Doc {
    pub identity: Identity,
    /// Which reader read it, and its version.
    pub group: String,
    pub version: i64,
    /// `ok`, `partial`, `empty`, or why there is no text ([`Store::put_without_text`]).
    pub state: String,
}

/// What `put_text` stored.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DocState {
    /// All the text.
    Ok,
    /// The first [`MAX_TEXT`] bytes.
    Partial,
    /// No words: nothing is stored in `texts`.
    Empty,
    /// Not stored: the file is gone, or isn't what was read any more. It is queued again if it
    /// is there.
    Stale,
}

impl DocState {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            DocState::Ok => "ok",
            DocState::Partial => "partial",
            DocState::Empty => "empty",
            DocState::Stale => "stale",
        }
    }
}

/// Deletes the content index at `path`, which nothing has open, and its side files.
fn delete_at(path: &Path) -> Result<()> {
    // A link at `path` is followed once, here, and one to nothing is left alone, as
    // in `delete_index_now`.
    if fs::symlink_metadata(path).is_ok_and(|m| m.file_type().is_symlink()) && !path.exists() {
        return Ok(());
    }
    let target = follow_link(path)?;
    store::delete_index(&target, APPLICATION_ID)?;
    store::remove_orphan_side_files(&target)
}

/// The same, but a file there that isn't a content index is no error: it stays, and a line in the
/// log says so. A content index that has to stay is one.
pub(crate) fn delete_if_ours(path: &Path) -> Result<()> {
    match delete_at(path) {
        Err(Error::NotAnIndex) if !matches!(existing(path, APPLICATION_ID), Ok(Existing::Ours)) => {
            eprintln!("vesper-search: what has the text index's name isn't one, and stays");
            Ok(())
        }
        other => other,
    }
}

/// Whether anything is left where the text index of the names index `db` is.
pub fn is_left(db: &Path) -> bool {
    path_beside(db).is_ok_and(|path| {
        ["", "-wal", "-shm", "-journal"].iter().any(|suffix| {
            let mut file = path.clone().into_os_string();
            file.push(suffix);
            std::fs::symlink_metadata(file).is_ok()
        })
    })
}

/// Which files are documents, by their names: the name and version of a document's reader.
pub type Pick<'a> = dyn Fn(&[u8]) -> Option<(&'static str, i64)> + 'a;

/// The content index in numbers ([`Store::content_counts`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Counts {
    pub texts: u64,
    /// Those of [`Counts::unread`] that the helper broke on.
    pub failed: u64,
    pub waiting: u64,
    /// Files that can't be found by their text, those with a reason ([`Unread`]). The others
    /// ([`UnreadFiles::unnamed`]) aren't in it: any app may ask for this number, and could keep a
    /// file out to see whether it was one of them.
    pub unread: u64,
}

/// Why a file can't be found by its text, as far as the user is told.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unread {
    /// It has a password, or a shop's lock.
    Locked,
    /// There is nothing to read in it: only pictures, perhaps.
    NoText,
    /// Larger than the files that are read.
    TooBig,
    /// It was read, but newer texts needed the room.
    NoRoom,
    /// The program that reads it broke on it.
    Broken,
}

impl Unread {
    const ALL: [Unread; 5] = [
        Unread::Locked,
        Unread::NoText,
        Unread::TooBig,
        Unread::NoRoom,
        Unread::Broken,
    ];

    /// Its name on the bus.
    pub fn name(self) -> &'static str {
        match self {
            Unread::Locked => "locked",
            Unread::NoText => "no-text",
            Unread::TooBig => "too-big",
            Unread::NoRoom => "no-room",
            Unread::Broken => "broken",
        }
    }

    /// As one says it, before the file's path.
    pub fn words(self) -> &'static str {
        match self {
            Unread::Locked => "has a password",
            Unread::NoText => "has no text, only pictures perhaps",
            Unread::TooBig => "is too big",
            Unread::NoRoom => "no room for its text",
            Unread::Broken => "couldn't be read",
        }
    }

    pub fn from_name(name: &str) -> Option<Unread> {
        Self::ALL.into_iter().find(|u| u.name() == name)
    }

    /// SQL for a row of `docs`: this name; `''` for a file that isn't named to the user, as it may
    /// hold a secret (`documents::keep` has one state for these and others); NULL for one whose
    /// text can be found, or that is just empty. That a file is too big says nothing about what
    /// is in it: it wasn't opened.
    fn sql() -> String {
        let most = Group::ALL.map(|g| format!("WHEN '{}' THEN {}", g.name(), g.max_file()));
        format!(
            "CASE state
                 WHEN 'ok' THEN NULL
                 WHEN 'partial' THEN NULL
                 WHEN 'empty' THEN iif(grp = '{text}', NULL, '{no_text}')
                 WHEN 'evicted' THEN '{no_room}'
                 WHEN 'locked' THEN '{locked}'
                 WHEN 'skipped' THEN iif(size > CASE grp {most} END, '{too_big}', '')
                 ELSE '{broken}' END",
            most = most.join(" "),
            text = Group::Text.name(),
            no_text = Unread::NoText.name(),
            no_room = Unread::NoRoom.name(),
            locked = Unread::Locked.name(),
            too_big = Unread::TooBig.name(),
            broken = Unread::Broken.name(),
        )
    }
}

/// The files that can't be found by their text ([`Store::unread_documents`]).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct UnreadFiles {
    pub files: Vec<(PathBuf, Unread)>,
    /// How many more there are with a reason.
    pub more: u64,
    /// How many aren't named: they aren't such documents after all, have too much in them or an
    /// encoding that isn't read, or may hold passwords or keys. Which it is, the index doesn't
    /// know. Of all files, also those that `shown` keeps out: they aren't looked up.
    pub unnamed: u64,
}

/// What a re-key did.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Rekeyed {
    /// Documents now under their file's new id.
    pub kept: usize,
    /// Documents that matched no file and were deleted.
    pub dropped: usize,
}

// ---- Text ----

/// Scripts written without spaces between words, whose letters are indexed in pairs.
fn spaceless(c: char) -> bool {
    matches!(c as u32,
        0x0E00..=0x0EFF          // Thai, Lao
        | 0x1000..=0x109F        // Myanmar
        | 0x1780..=0x17FF        // Khmer
        | 0x19E0..=0x19FF        // Khmer symbols
        | 0x3005 | 0x3007        // ideographic iteration mark, number zero
        | 0x3021..=0x3029        // Hangzhou numerals
        | 0x3038..=0x303B
        | 0x3041..=0x30FF        // Hiragana, Katakana
        | 0x31F0..=0x31FF        // Katakana extension
        | 0x3400..=0x4DBF        // Han extension A
        | 0x4E00..=0x9FFF        // Han
        | 0xA9E0..=0xA9FF        // Myanmar extended-B
        | 0xAA60..=0xAA7F        // Myanmar extended-A
        | 0xF900..=0xFAFF        // Han compatibility
        | 0xFF66..=0xFF9F        // halfwidth Katakana
        | 0x20000..=0x323AF // Han extensions B and later
    )
}

/// Hangul syllables. Korean has spaces, but its words are long, with endings and compounds
/// (`학교에서`, `초등학교`), and most nouns are two syllables: indexed in pairs too.
fn hangul(c: char) -> bool {
    matches!(c as u32, 0xAC00..=0xD7A3)
}

/// Scripts whose letters carry marks typed after them.
fn marked(c: char) -> bool {
    matches!(c as u32, 0x0E00..=0x0EFF | 0x1000..=0x109F | 0x1780..=0x17FF | 0xA9E0..=0xA9FF | 0xAA60..=0xAA7F)
}

/// Full-width Latin and half-width Katakana, which are the ordinary letters in another
/// width (`ＡＢＣ`, `ｶﾅ`).
fn other_width(c: char) -> bool {
    matches!(c as u32, 0xFF01..=0xFF9F)
}

/// Combining marks, and the half-width voicing marks, which act as one (`ｶﾞ`).
fn mark(c: char) -> bool {
    is_combining_mark(c) || matches!(c as u32, 0xFF9E | 0xFF9F)
}

/// Variation selectors, which only pick a glyph (`葛󠄀` and `葛`, an emoji or its text form).
/// Dropped from the index and queries.
fn selector(c: char) -> bool {
    matches!(c as u32, 0xFE00..=0xFE0F | 0xE0100..=0xE01EF)
}

/// `text` as it is indexed: [`other_width`] letters made ordinary, [`selector`]s dropped.
fn plain(text: &str) -> Cow<'_, str> {
    if text.is_ascii() || !text.chars().any(|c| other_width(c) || selector(c)) {
        return Cow::Borrowed(text);
    }
    // Only these characters: NFKC would change others too (ligatures, superscripts).
    let mut out = String::with_capacity(text.len());
    for c in text.chars().filter(|c| !selector(*c)) {
        if other_width(c) {
            out.extend(std::iter::once(c).nfkc());
        } else {
            out.push(c);
        }
    }
    Cow::Owned(out.nfc().collect())
}

/// Whether `c` belongs to a word: letters, numbers, private use and marks, as
/// [`TOKENIZE`] says. FTS5 goes by its own, older Unicode tables and also keeps every
/// character it doesn't know (newer emoji, say) in words; [`index_text`] gives it none of
/// those. Rust's `Alphabetic` is a little wider than `L*` (circled letters), so a query word
/// of only those finds nothing; never an error.
fn token_char(c: char) -> bool {
    c.is_alphanumeric()
        || is_combining_mark(c)
        || matches!(c as u32, 0xE000..=0xF8FF | 0xF0000..=0xFFFFD | 0x100000..=0x10FFFD)
}

/// Whether FTS5 can have `c` as it is: not a letter for pairs, not a character
/// [`plain`] changes, in a word for FTS5 just when it is one for [`token_char`], and folded
/// by FTS5 as [`fold_char`] folds it, or folded already.
fn as_is(c: char) -> bool {
    // Where the two agree on every character (a test asks FTS5): Latin, Greek, Cyrillic,
    // Devanagari, and most punctuation and symbols.
    matches!(c as u32,
        0..=0x377 | 0x3A3..=0x527 | 0x900..=0x983 | 0x1E00..=0x1EFF | 0x2000..=0x2064
        | 0x20A0..=0x20B9 | 0x2100..=0x2189 | 0x2190..=0x23F3 | 0x2500..=0x26FF | 0x2701..=0x2B4C)
        || token_char(c)
            && !(spaceless(c) || hangul(c) || other_width(c) || selector(c))
            && fold_char(c).eq([c])
}

/// Text as the content index stores it, the same for documents and queries so they always
/// agree:
///
/// 1. control characters dropped, so the snippet markers can't come from a document; tab
///    and the other spacing ones become a space, line and page ends a newline;
/// 2. runs of combining marks cut at [`MAX_MARKS`], then NFC.
///
/// What is searched is [`index_text`] of it.
pub fn normalize(text: &str) -> String {
    let mut capped = String::with_capacity(text.len());
    let mut marks = 0;
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c.is_control() {
            if c == '\r' && chars.peek() == Some(&'\n') {
                continue;
            }
            if matches!(c, '\n' | '\r' | '\u{B}' | '\u{C}' | '\u{85}') {
                capped.push('\n');
                marks = 0;
            } else if c.is_whitespace() {
                capped.push(' ');
                marks = 0;
            }
            // Dropped without ending the run: marks on both sides of it are one run.
            continue;
        }
        if is_combining_mark(c) {
            marks += 1;
            if marks > MAX_MARKS {
                continue;
            }
        } else {
            marks = 0;
        }
        capped.push(c);
    }
    capped.nfc().collect()
}

/// A piece of stored text the index knows: a word, or one letter (with its marks) of a
/// script indexed in pairs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Unit {
    start: usize,
    end: usize,
    letter: bool,
    /// A letter that follows the letter before it, so the two make a pair.
    joined: bool,
}

/// What lies between a letter and the next, as far as pairs go.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Gap {
    /// Nothing, or only characters without width.
    None,
    /// Spaces only (which keep letters apart unless a line ends there too).
    Space,
    /// One line end: lines are cut inside words in these scripts.
    Line,
    Break,
}

/// The units of `text`, in order. The one place that decides what a word is, for the
/// index, queries and snippets.
fn units(text: &str) -> impl Iterator<Item = Unit> + '_ {
    let mut chars = text.char_indices().peekable();
    // The letter before (its first character), and what came since.
    let mut before: Option<char> = None;
    let mut gap = Gap::Break;
    std::iter::from_fn(move || {
        while let Some(&(start, c)) = chars.peek() {
            chars.next();
            if !token_char(c) || selector(c) {
                gap = match (gap, c) {
                    (g, c) if selector(c) => g,
                    // Between words in some Thai and Khmer text, and where a line may end.
                    (g, '\u{200B}'..='\u{200D}' | '\u{2060}' | '\u{FEFF}' | '\u{AD}') => g,
                    (Gap::None | Gap::Space, '\n') => Gap::Line,
                    (Gap::None, ' ') => Gap::Space,
                    (g @ (Gap::Space | Gap::Line), ' ') => g,
                    _ => Gap::Break,
                };
                continue;
            }
            let letter = (spaceless(c) || hangul(c)) && !mark(c);
            let mut end = start + c.len_utf8();
            while let Some(&(i, d)) = chars.peek() {
                let more = if letter {
                    mark(d)
                } else {
                    token_char(d) && (mark(d) || !(spaceless(d) || hangul(d)))
                };
                if !more {
                    break;
                }
                end = i + d.len_utf8();
                chars.next();
            }
            let joined = letter
                && before.is_some_and(|b| match gap {
                    Gap::None => true,
                    // A Korean line end stands for a space.
                    Gap::Line => !hangul(b) && !hangul(c),
                    Gap::Space | Gap::Break => false,
                });
            before = letter.then_some(c);
            gap = Gap::None;
            return Some(Unit {
                start,
                end,
                letter,
                joined,
            });
        }
        None
    })
}

/// Stored text ([`normalize`]d) as FTS5's tokenizer gets it: its words, and the letters of
/// scripts written without spaces (Han, Hiragana, Katakana, Thai, Lao, Khmer, Myanmar) and
/// Hangul as overlapping pairs, the last letter of a run alone: `東京都` is `東京 京都 都`.
/// So any piece of two letters or more is a phrase of pairs. After a word (`2026年度`) a
/// run's first letter also stands alone, `2026 年 年度 度`, so that `2026年` is a phrase
/// too, not the slow start of every pair with `年`. Full-width Latin and half-width Katakana
/// become ordinary letters. Case is folded here ([`fold_char`]), as names and queries are:
/// the tokenizer folds too, but goes by older Unicode tables, without the capitals of
/// Georgian, say. It then removes Latin diacritics.
///
/// Prepared text rather than a tokenizer of our own: FTS5's tokenizer interface is C only
/// (none in rusqlite), so it would be unsafe code reading untrusted text, and every program
/// that opens the file would need it.
///
/// Text the tokenizer splits just so by itself goes to it as it is ([`as_is`]).
fn index_text(body: &str) -> Cow<'_, str> {
    if body.chars().all(as_is) {
        return Cow::Borrowed(body);
    }
    let mut out = String::with_capacity(body.len() + body.len() / 4);
    let mut last: Option<Unit> = None;
    for u in units(body) {
        let text = plain(&body[u.start..u.end]);
        if let Some(l) = last.filter(|l| l.letter) {
            out.push_str(&plain(&body[l.start..l.end]));
            if u.joined {
                out.push_str(&text);
            }
            out.push(' ');
        }
        if !u.letter || last.is_some_and(|l| !l.letter) {
            out.push_str(&text);
            out.push(' ');
        }
        last = Some(u);
    }
    if let Some(l) = last.filter(|l| l.letter) {
        out.push_str(&plain(&body[l.start..l.end]));
    }
    Cow::Owned(out.chars().flat_map(fold_char).collect())
}

/// The longest prefix of `text` of at most `max` bytes that ends on a character.
fn cut(text: &str, max: usize) -> &str {
    if text.len() <= max {
        return text;
    }
    let mut end = max;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

/// The FTS5 expression for a query's name text, or None when it is too short for
/// content search (fewer than 3 characters, or 2 with a letter of a script indexed in
/// pairs) or has no words. Each word (at most [`MAX_WORDS`]) is a quoted phrase of its
/// parts, so `"`, `*`, `AND`, `NEAR` and the like are searched as text; the words are
/// joined with AND, anywhere in the document. The last word is a prefix when its last
/// part has [`PREFIX_MIN`] characters or more, or is a pair whose last letter may still
/// get its marks (Thai and its like).
///
/// One letter alone of a script indexed in pairs is left out: it would be the start of
/// every such pair, in nearly every document of its script, which takes longer than the
/// whole budget. The next one typed makes it a pair. So is a last letter after a word that may
/// still get its marks (`5ก` on the way to `5กิโล`).
///
/// Only the first [`MAX_PARTS`] parts are searched.
pub fn match_expr(text: &str) -> Option<String> {
    let expr: Vec<String> = query_words(text)?
        .iter()
        .map(|w| phrase(&w.typed) + if w.prefix { " *" } else { "" })
        .collect();
    Some(expr.join(" AND "))
}

/// A query word.
#[derive(Debug)]
struct Word {
    /// Its parts as [`index_text`] makes them, for FTS5.
    typed: String,
    /// Its units, folded, and whether each is joined to the one before, for the snippet
    /// scan.
    units: Vec<(String, bool)>,
    /// Whether the last part is only the start of one.
    prefix: bool,
}

/// A query's words (at most [`MAX_WORDS`]), each with a part; None when the text is too
/// short or has none.
fn query_words(text: &str) -> Option<Vec<Word>> {
    let normal = normalize(text.trim());
    if normal.chars().count() < 3 && !units(&normal).any(|u| u.letter) {
        return None;
    }
    // Whether the last word read is whole in the query, so the user may still be typing it.
    let mut typing = false;
    let mut words: Vec<Word> = Vec::new();
    let mut parts = MAX_PARTS;
    for w in normal.split_whitespace() {
        if words.len() == MAX_WORDS || parts == 0 {
            break;
        }
        let mut found: Vec<Unit> = units(w).take(parts + 1).collect();
        let whole = found.len() <= parts;
        found.truncate(parts);
        let Some(&last) = found.last() else {
            continue;
        };
        parts -= found.len();
        typing = whole;
        let w = if whole { w } else { &w[..last.end] };
        let mut typed = index_text(w).into_owned();
        if last.letter {
            // The document may go on after the query's last letter, which the pair before
            // it holds, so it isn't alone there.
            drop_last_part(&mut typed);
            if !last.joined && found.iter().rev().nth(1).is_none_or(|b| b.letter) {
                found.pop();
                typing = false;
            }
        }
        if found.is_empty() {
            continue;
        }
        typed.truncate(typed.trim_end().len());
        words.push(Word {
            typed,
            units: found
                .iter()
                .map(|u| (fold_token(&w[u.start..u.end]), u.joined))
                .collect(),
            prefix: false,
        });
    }
    let last = words.last_mut()?;
    let (text, joined) = last.units.last()?;
    let first = text.chars().next()?;
    if !(spaceless(first) || hangul(first)) {
        last.prefix = typing && text.chars().count() >= PREFIX_MIN;
    } else if typing && marked(first) {
        if *joined {
            last.prefix = true;
        } else {
            // A letter after a word, alone in the index with the marks it has there.
            last.units.pop();
            drop_last_part(&mut last.typed);
        }
    }
    Some(words)
}

/// Takes the last of the parts [`index_text`] put in `typed` off it.
fn drop_last_part(typed: &mut String) {
    let end = typed.trim_end().rfind(' ').unwrap_or(0);
    typed.truncate(end);
    typed.truncate(typed.trim_end().len());
}

// ---- The file ----

impl Store {
    /// Attaches the content index at `path` to this (writer) connection as schema
    /// `content`, creating it if there is no file there. One of another schema version,
    /// or a damaged one, is deleted and created again empty. Any other file is never
    /// touched: `NotAnIndex`. The same folder and owner checks as the names index; take
    /// the writer lock (`store::lock_writer`) first. A new index belongs to this names
    /// index's incarnation. Texts and rows left without each other are deleted
    /// (`remove_unlinked`).
    ///
    /// Damage is noticed here only in what is read here. A later error for which
    /// [`Error::needs_rebuild`] is true means the text is damaged: call
    /// [`Store::delete_content`], then attach again.
    ///
    /// Call it before any other connection in this process opens `path` (as
    /// [`Store::open`]): it reads the file's header itself.
    pub fn attach_content(&self, path: &Path) -> Result<()> {
        self.attach_content_with(path, PREFIX_INDEX)
    }

    /// [`Store::attach_content`], making a new index with a prefix index of `prefix`
    /// characters (for the benchmark that chose [`PREFIX_INDEX`]).
    #[doc(hidden)]
    pub fn attach_content_with(&self, path: &Path, prefix: Option<u32>) -> Result<()> {
        self.detach_content()?;
        self.attach_or_make(path, prefix)?;
        // Not before: until here the file may have been deleted and made again.
        if let Some(key) = self.key.get() {
            key.open();
        }
        Ok(())
    }

    fn attach_or_make(&self, path: &Path, prefix: Option<u32>) -> Result<()> {
        let path = follow_link(path)?;
        check_folder(path.parent().ok_or(Error::NotAnIndex)?)?;
        remove_stale_staging(&path);
        let incarnation = self.incarnation()?;
        match existing(&path, APPLICATION_ID)? {
            Existing::Other | Existing::Empty => return Err(Error::NotAnIndex),
            Existing::Nothing => create_content(&path, incarnation, prefix)?,
            Existing::Ours => {}
        }
        match self.attach_ours(&path) {
            Err(e) if e.needs_rebuild() => {
                self.detach_content()?;
                store::delete_index(&path, APPLICATION_ID)?;
                create_content(&path, incarnation, prefix)?;
                self.attach_ours(&path)
            }
            other => other,
        }
    }

    fn attach_ours(&self, path: &Path) -> Result<()> {
        check_owner(path)?;
        check_side_files(path)?;
        fs::set_permissions(path, Permissions::from_mode(0o600))?;
        // The path's bytes, so any path works; SQLite reads them as its text.
        self.conn.execute(
            "ATTACH DATABASE ?1 AS content",
            [path.as_os_str().as_encoded_bytes()],
        )?;
        self.content.set(true);
        let checked = (|| -> Result<()> {
            let id: i32 = self
                .conn
                .query_row("PRAGMA content.application_id", [], |r| r.get(0))?;
            if id != APPLICATION_ID {
                return Err(Error::NotAnIndex);
            }
            let _mode: String = self
                .conn
                .query_row("PRAGMA content.journal_mode=WAL", [], |r| r.get(0))?;
            if !content_ours(&self.conn)? {
                return Err(Error::OldSchema);
            }
            self.conn
                .execute_batch("PRAGMA content.synchronous=NORMAL; PRAGMA content.secure_delete=ON;")?;
            self.conn.execute_batch("ATTACH DATABASE ':memory:' AS notes")?;
            self.notes.set(true);
            self.conn.execute_batch(NOTES)?;
            self.unlink_changed()?;
            self.remove_unlinked()?;
            // After a crash the WAL may still have what was deleted before it.
            self.note_deleted(1);
            self.follow_entries()
        })();
        if checked.is_err() {
            let _ = self.detach_content();
        }
        checked
    }

    /// Attaches the content index at `path` to a connection that only reads
    /// ([`Store::open_read`]). False if there is none: nothing is created or changed. The same
    /// checks and the same first-connection rule as there.
    pub fn attach_content_read(&self, path: &Path) -> Result<bool> {
        let path = follow_link(path)?;
        check_folder(path.parent().ok_or(Error::NotAnIndex)?)?;
        match existing(&path, APPLICATION_ID)? {
            Existing::Nothing => return Ok(false),
            Existing::Other | Existing::Empty => return Err(Error::NotAnIndex),
            Existing::Ours => {}
        }
        check_owner(&path)?;
        self.attach_content_beside_writer(&path)?;
        Ok(true)
    }

    /// Attaches the content index read-only, beside a writer in this process that
    /// attached it with [`Store::attach_content`] (the search thread's connection, opened
    /// with [`Store::open_beside_writer`]). SQLite opens the file itself; no other
    /// descriptor on it is opened or closed here. Nothing is created: a missing file is
    /// an error.
    pub fn attach_content_beside_writer(&self, path: &Path) -> Result<()> {
        self.detach_content()?;
        // The path's bytes, so any path works; SQLite reads them as its text.
        self.conn.execute(
            "ATTACH DATABASE ?1 AS content",
            [path.as_os_str().as_encoded_bytes()],
        )?;
        self.content.set(true);
        let checked = (|| -> Result<()> {
            let id: i32 = self
                .conn
                .query_row("PRAGMA content.application_id", [], |r| r.get(0))?;
            if id != APPLICATION_ID {
                return Err(Error::NotAnIndex);
            }
            if !content_ours(&self.conn)? {
                return Err(Error::OldSchema);
            }
            Ok(())
        })();
        if checked.is_err() {
            let _ = self.detach_content();
        }
        checked
    }

    /// Detaches the content index, if it is attached.
    pub fn detach_content(&self) -> Result<()> {
        // First, as the file may be deleted next.
        if let Some(key) = self.key.get() {
            key.close();
        }
        if self.content.get() {
            // Fails inside a transaction, and then nothing has changed.
            if let Err(e) = self.conn.execute_batch("DETACH DATABASE content") {
                if !self.conn.is_autocommit() {
                    if let Some(key) = self.key.get() {
                        key.open();
                    }
                    return Err(e.into());
                }
                self.detach_unreadable()?;
            }
            self.content.set(false);
            // First, as without the notes they would fail every change of a name.
            self.conn.execute_batch(
                "DROP TRIGGER IF EXISTS temp.content_note_ad;
                 DROP TRIGGER IF EXISTS temp.content_note_au;
                 DROP TRIGGER IF EXISTS temp.content_note_file_name;
                 DROP TRIGGER IF EXISTS temp.content_note_folder_name;",
            )?;
            if self.notes.replace(false) {
                self.conn.execute_batch("DETACH DATABASE notes")?;
            }
        }
        Ok(())
    }

    /// SQLite reads the schemas of all databases before it does anything, a `DETACH` too: one that
    /// it can't read would stay for good, and fail every change of a name.
    fn detach_unreadable(&self) -> Result<()> {
        const DEFENSIVE: DbConfig = DbConfig::SQLITE_DBCONFIG_DEFENSIVE;
        // It would ignore the pragma, which has SQLite pass over what it can't read.
        let defensive = self.conn.db_config(DEFENSIVE)?;
        self.conn.set_db_config(DEFENSIVE, false)?;
        let detached = self
            .conn
            .execute_batch("PRAGMA writable_schema=ON; DETACH DATABASE content;");
        self.conn.execute_batch("PRAGMA writable_schema=OFF")?;
        self.conn.set_db_config(DEFENSIVE, defensive)?;
        Ok(detached?)
    }

    /// Whether the content index is attached.
    pub fn has_content(&self) -> bool {
        self.content.get()
    }

    /// Turns content search off: detaches the index and deletes it and its side files.
    /// Only a content index is deleted (a names index there is `NotAnIndex`). Hold the
    /// writer lock, and close other connections to it first.
    pub fn delete_content(&self, path: &Path) -> Result<()> {
        self.detach_content()?;
        delete_at(path)
    }

    /// Reads all of the content index to see whether it is damaged: an error for which
    /// [`Error::needs_rebuild`] is true, if so. Without it, damage may go unnoticed until a
    /// search meets it, as an index that is up to date is hardly read. A letter that became
    /// another one isn't noticed: SQLite keeps no checksums.
    pub fn check_content(&self) -> Result<()> {
        // The pages, and FTS5's own check of its index, which SQLite has made part of this one.
        let said: String = self
            .conn
            .query_row("PRAGMA content.quick_check(1)", [], |r| r.get(0))?;
        if said != "ok" {
            let damaged = rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_CORRUPT);
            return Err(rusqlite::Error::SqliteFailure(damaged, None).into());
        }
        // Whether the texts are still UTF-8, which SQLite doesn't look at.
        let mut texts = self.conn.prepare("SELECT text FROM content.bodies")?;
        let mut rows = texts.query([])?;
        while let Some(row) = rows.next()? {
            row.get_ref(0)?.as_str().map_err(|e| match e {
                FromSqlError::Utf8Error(e) => rusqlite::Error::Utf8Error(0, e),
                _ => rusqlite::Error::InvalidColumnType(0, "text".into(), Type::Blob),
            })?;
        }
        Ok(())
    }

    /// Whether the content index's ids are this names index's: false after a names
    /// rebuild until [`Store::rekey_content`] has run. Searches find nothing meanwhile.
    pub fn content_current(&self) -> Result<bool> {
        Ok(self.content.get() && content_meta(&self.conn, "incarnation")? == Some(self.incarnation()?))
    }

    // ---- Writing ----

    /// Stores the text of entry `entry` (a file read with `identity`, extractor group
    /// `group` at version `version`), replacing any it had: its first [`MAX_TEXT`]
    /// bytes, after [`normalize`]. Text without a word stores no text, only the row.
    ///
    /// Nothing is stored, and a text that is there stays, for a file that was deleted or changed
    /// since it was read ([`DocState::Stale`]).
    ///
    /// All of it is stored or, on an error, none, inside the caller's transaction or
    /// without one. But on a full disk (and on some I/O errors) SQLite may roll back
    /// **the caller's whole transaction**, with everything written before this call, names
    /// included. So after an error don't go on with the batch, whose next writes would each
    /// commit alone: call [`Store::rollback`], ignore its error (there may be no
    /// transaction left), and do the batch again.
    pub fn put_text(
        &self,
        entry: i64,
        identity: &Identity,
        group: &str,
        version: i64,
        text: &str,
    ) -> Result<DocState> {
        self.put_text_part(entry, identity, group, version, text, false)
    }

    /// [`Store::put_text`] for a text that may be only the first part of the file's (`partial`).
    pub fn put_text_part(
        &self,
        entry: i64,
        identity: &Identity,
        group: &str,
        version: i64,
        text: &str,
        partial: bool,
    ) -> Result<DocState> {
        let kept = cut(text, MAX_TEXT);
        let normal = normalize(kept);
        let state = if !normal.chars().any(token_char) {
            DocState::Empty
        } else if partial || kept.len() < text.len() {
            DocState::Partial
        } else {
            DocState::Ok
        };
        let bytes = if state == DocState::Empty {
            0
        } else {
            normal.len() as i64
        };
        self.atomic(|| {
            if !self.is_current(entry, identity)? {
                return Ok(DocState::Stale);
            }
            let id = self.replace_doc(entry, identity, group, version, state.as_str(), bytes)?;
            if bytes > 0 {
                self.conn
                    .prepare_cached("INSERT INTO content.bodies(id, text) VALUES (?1, ?2)")?
                    .execute(params![id, normal])?;
                self.conn
                    .prepare_cached("INSERT INTO content.texts(rowid, text) VALUES (?1, ?2)")?
                    .execute(params![id, index_text(&normal)])?;
            }
            Ok(state)
        })
    }

    /// Remembers why entry `entry`'s file has no text (`state`), so that it isn't read again
    /// until it changes ([`Store::doc`]); a text it had goes. False if the file is gone or
    /// changed since: then nothing happens, as in [`Store::put_text`], whose rules for errors
    /// hold here too.
    pub fn put_without_text(
        &self,
        entry: i64,
        identity: &Identity,
        group: &str,
        version: i64,
        state: &str,
    ) -> Result<bool> {
        self.atomic(|| {
            let current = self.is_current(entry, identity)?;
            if current {
                self.replace_doc(entry, identity, group, version, state, 0)?;
            }
            Ok(current)
        })
    }

    /// Gives entry `entry` a new row in `docs`, without the old one's text, and takes it off
    /// the queue. The row's id.
    fn replace_doc(
        &self,
        entry: i64,
        identity: &Identity,
        group: &str,
        version: i64,
        state: &str,
        bytes: i64,
    ) -> Result<i64> {
        self.delete_doc(entry)?;
        self.conn
            .prepare_cached("DELETE FROM content.pending WHERE id = ?1")?
            .execute([entry])?;
        self.conn
            .prepare_cached(
                "INSERT INTO content.docs(entry, dev, ino, size, mtime_ns, ctime_ns, grp, ver, state, bytes)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            )?
            .execute(params![
                entry,
                identity.dev as i64,
                identity.ino as i64,
                identity.size,
                identity.mtime_ns,
                identity.ctime_ns,
                group,
                version,
                state,
                bytes
            ])?;
        Ok(self.conn.last_insert_rowid())
    }

    /// Whether what was read with `identity` is still entry `entry`'s file, and if not, queues
    /// it. The file on disk decides: the names index may be ahead of the reader or behind it, has
    /// whole seconds only, and hears of an edit under one name of a file, not its other hard
    /// links. Only for a file that can't be seen now is its row there asked.
    fn is_current(&self, entry: i64, identity: &Identity) -> Result<bool> {
        let row: Option<(i64, i64, i64)> = self
            .conn
            .prepare_cached("SELECT ino, size, mtime FROM main.entries WHERE id = ?1 AND NOT is_dir")?
            .query_row([entry], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .optional()?;
        let Some((ino, size, mtime)) = row else {
            return Ok(false);
        };
        let read = (
            identity.ino as i64,
            identity.size,
            identity.mtime_ns.div_euclid(1_000_000_000),
        );
        let now = self
            .path_of(entry, &mut HashMap::new())?
            .and_then(|p| Identity::of(&p));
        let current = match now {
            Some(now) => {
                (now.ino, now.size, now.mtime_ns) == (identity.ino, identity.size, identity.mtime_ns)
            }
            // An inode of 0 isn't known (`Store::upsert`).
            None => ino == 0 || (ino, size, mtime) == read,
        };
        if current {
            return Ok(true);
        }
        self.conn
            .prepare_cached("INSERT OR REPLACE INTO content.pending(id, mtime) VALUES (?1, ?2)")?
            .execute([entry, mtime])?;
        Ok(false)
    }

    /// Deletes entry `entry`'s row and text. True if it had a row.
    fn delete_doc(&self, entry: i64) -> Result<bool> {
        let id: Option<i64> = self
            .conn
            .prepare_cached("SELECT id FROM content.docs WHERE entry = ?1")?
            .query_row([entry], |r| r.get(0))
            .optional()?;
        let Some(id) = id else {
            return Ok(false);
        };
        self.delete_text_row(id)?;
        self.conn
            .prepare_cached("DELETE FROM content.docs WHERE id = ?1")?
            .execute([id])?;
        self.note_deleted(1);
        Ok(true)
    }

    /// Deletes the text with id `id` (`docs.id`) and its words, not its row in `docs`.
    fn delete_text_row(&self, id: i64) -> Result<()> {
        // FTS5 finds the words to take out by reading the text again, as it was put in.
        let n = self
            .conn
            .prepare_cached(
                "SELECT b.text FROM content.bodies b
                 WHERE b.id = ?1 AND EXISTS (SELECT 1 FROM content.texts_docsize t WHERE t.id = b.id)",
            )?
            .query_row([id], |r| r.get::<_, String>(0))
            .optional()?;
        if let Some(body) = n {
            self.conn
                .prepare_cached("INSERT INTO content.texts(texts, rowid, text) VALUES ('delete', ?1, ?2)")?
                .execute(params![id, index_text(&body)])?;
        }
        let n = self
            .conn
            .prepare_cached("DELETE FROM content.bodies WHERE id = ?1")?
            .execute([id])?;
        self.note_deleted(n);
        self.set_stale(&TEXTS, true)
    }

    /// Whether deleted words may still be in the index as page keys, so that
    /// [`Store::clean_index`] has work to do.
    pub fn index_stale(&self) -> Result<bool> {
        Ok(self.fts_state(&TEXTS)?.any())
    }

    /// One step, about `pages` pages, of taking the last traces of deleted words out of the
    /// index: call it while it says [`Cleaning::More`], then [`Store::checkpoint`]. Nothing to
    /// do unless a text was deleted since it last finished. How it works: `Store::clean_fts`.
    ///
    /// For a file of 1 GiB that is under 10 s of work, and 1.4 GiB written to the WAL and up
    /// to as much again to the file (`docs/benchmarks/content-search-cjk-results.md`). So run it
    /// when idle, after many deletes rather than each. Texts stored between steps don't
    /// disturb it. [`Cleaning::Owed`] means traces are left for the next clean-up, a week
    /// later, not at once: `clean_fts` caps the work of one, which means nothing if the next
    /// follows on it.
    pub fn clean_index(&self, pages: u32) -> Result<Cleaning> {
        self.clean_fts(
            &TEXTS,
            pages,
            || {
                self.conn
                    .execute("INSERT INTO content.bodies(id, text) VALUES (?1, 'x')", [FILLER])?;
                self.conn.execute(
                    "INSERT INTO content.texts(rowid, text) VALUES (?1, 'x')",
                    [FILLER],
                )?;
                Ok(())
            },
            || self.delete_text_row(FILLER),
        )
    }

    /// Whether a clean-up of the index of texts should run at `now` (Unix time): one is under
    /// way, or texts were deleted since the last and [`CLEAN_EVERY`] has passed since that one
    /// began; or at once, after [`Store::clean_texts_soon`].
    pub fn texts_due(&self, now: i64) -> Result<Due> {
        if !self.has_content() {
            return Ok(Due::No);
        }
        if self.fts_meta(&TEXTS, SOON)?.unwrap_or(0) != 0 {
            return Ok(Due::Now);
        }
        let state = self.fts_state(&TEXTS)?;
        // A start in the future: the clock was set back, so it says nothing.
        let recent = self
            .fts_meta(&TEXTS, "cleaned")?
            .is_some_and(|at| at <= now && now - at < CLEAN_EVERY.as_secs() as i64);
        Ok(if state.cleaning || state.stale && !recent {
            Due::Idle
        } else {
            Due::No
        })
    }

    /// Whether a clean-up of the index of texts is under way.
    pub fn is_cleaning_texts(&self) -> bool {
        self.fts_state(&TEXTS).is_ok_and(|state| state.cleaning)
    }

    /// Has a clean-up run without waiting for its week or for an idle moment, once: somebody
    /// doesn't want some texts kept any more. If one is under way, another follows it.
    pub fn clean_texts_soon(&self) -> Result<()> {
        self.set_fts_meta(&TEXTS, SOON, ASKED)
    }

    /// [`Store::clean_index`] as [`Store::texts_due`] counts it: `now` is kept as the time of a
    /// clean-up that begins. So one that is stopped again and again doesn't begin anew each day.
    pub fn clean_texts(&self, pages: u32, now: i64) -> Result<Cleaning> {
        self.atomic(|| {
            let state = self.fts_state(&TEXTS)?;
            if !state.cleaning {
                if self.fts_meta(&TEXTS, SOON)? == Some(ASKED) {
                    self.set_fts_meta(&TEXTS, SOON, BEGUN)?;
                }
                if state.stale {
                    self.set_fts_meta(&TEXTS, "cleaned", now)?;
                }
            }
            let step = self.clean_index(pages)?;
            if step != Cleaning::More && self.fts_meta(&TEXTS, SOON)? == Some(BEGUN) {
                let cut_short = self.fts_meta(&TEXTS, CUT_SHORT)?.unwrap_or(0) != 0;
                let bulk = self.bulk()?;
                if cut_short && (MERGING..LAST_MERGING).contains(&bulk) {
                    // Whole words are still there, so not in a week.
                    self.set_stale(&TEXTS, true)?;
                    self.set_fts_meta(&TEXTS, SOON, ASKED)?;
                    self.set_fts_meta(&TEXTS, BULK, bulk + 1)?;
                } else {
                    // Also if traces are left: at the cap on its work it has to end.
                    self.set_fts_meta(&TEXTS, SOON, 0)?;
                    if bulk != DELETING {
                        if bulk != 0 && cut_short {
                            self.set_stale(&TEXTS, true)?;
                        }
                        self.set_fts_meta(&TEXTS, BULK, 0)?;
                    }
                    // Else `end_bulk` is still to come, and asks again.
                }
            }
            Ok(step)
        })
    }

    /// Deletes entry `entry`'s text and its row, and takes it off the queue. True if it
    /// had a row. Its text leaves the file at once (secure delete) and the WAL at the
    /// next checkpoint (`take_deleted` reports it); a few of its words may stay as page
    /// keys until [`Store::clean_index`] has run. Errors as for [`Store::put_text`].
    pub fn delete_text(&self, entry: i64) -> Result<bool> {
        self.atomic(|| {
            let had = self.delete_doc(entry)?;
            self.conn
                .prepare_cached("DELETE FROM content.pending WHERE id = ?1")?
                .execute([entry])?;
            Ok(had)
        })
    }

    /// Lets go of files the names index no longer has or has otherwise, as
    /// [`Store::settle_noted`] does: the two are written one after the other, so after a crash
    /// only the names may have changed. While the ids aren't this names index's, a re-key
    /// decides instead.
    fn unlink_changed(&self) -> Result<()> {
        if !self.content_current()? {
            return Ok(());
        }
        self.atomic(|| {
            self.conn.execute_batch(&format!(
                "INSERT OR REPLACE INTO content.pending(id, mtime)
                     SELECT e.id, e.mtime FROM content.docs d CROSS JOIN main.entries e ON e.id = d.entry
                     WHERE {CHANGED};
                 UPDATE content.docs AS d SET entry = NULL WHERE entry IS NOT NULL AND NOT EXISTS (
                     SELECT 1 FROM main.entries e WHERE e.id = d.entry AND NOT ({CHANGED}));
                 DELETE FROM content.pending
                     WHERE NOT EXISTS (SELECT 1 FROM main.entries e WHERE e.id = pending.id);"
            ))?;
            Ok(())
        })
    }

    /// Makes [`NOTING_TRIGGERS`], once the content index's ids are this names index's: before
    /// a re-key, a change of row 5 says nothing of the document of the old row 5. And has every
    /// text looked at again, as nothing told of what changed until now.
    fn follow_entries(&self) -> Result<()> {
        if self.content_current()? {
            self.conn.execute_batch(NOTING_TRIGGERS)?;
            self.note_all_texts()?;
        }
        Ok(())
    }

    // ---- Notes of what changed ----

    fn follows(&self) -> Result<bool> {
        Ok(self.notes.get() && self.content_current()?)
    }

    /// Has the file of entry `id`, whose inode is `ino`, looked at again under all its names,
    /// though its row stays as it is: the row has whole seconds only.
    pub(crate) fn note_file(&self, id: i64, ino: u64) -> Result<()> {
        if !self.notes.get() {
            return Ok(());
        }
        self.conn
            .prepare_cached("INSERT OR IGNORE INTO notes.noted_files(id) VALUES (?1)")?
            .execute([id])?;
        self.conn
            .prepare_cached("INSERT OR IGNORE INTO notes.noted_inodes(ino) VALUES (?1)")?
            .execute([ino as i64])?;
        Ok(())
    }

    /// Has the rules asked again for folder `id` and all below it.
    pub(crate) fn note_folder(&self, id: i64) -> Result<()> {
        if self.notes.get() {
            self.conn
                .prepare_cached("INSERT OR IGNORE INTO notes.noted_folders(id) VALUES (?1)")?
                .execute([id])?;
        }
        Ok(())
    }

    /// Has the file of every text looked at again.
    pub fn note_all_texts(&self) -> Result<()> {
        if self.follows()? {
            self.conn.execute(
                "INSERT OR IGNORE INTO notes.looks(id) SELECT entry FROM content.docs WHERE entry IS NOT NULL",
                [],
            )?;
        }
        Ok(())
    }

    /// Lets go of the texts whose files the names index no longer has or has otherwise, of all
    /// that was noted since the last time, and queues those that changed to be read again. What
    /// only the disk and the rules can tell is left to [`Store::settle`]. Call it after each
    /// commit of the names, not inside a transaction: an error is the content index's.
    pub fn settle_noted(&self) -> Result<()> {
        if !self.notes.get() {
            return Ok(());
        }
        let noted: bool = self
            .conn
            .prepare_cached(
                "SELECT EXISTS (SELECT 1 FROM notes.noted_files) OR EXISTS (SELECT 1 FROM notes.noted_inodes)",
            )?
            .query_row([], |r| r.get(0))?;
        if !noted {
            return Ok(());
        }
        // Most changes are of files without a text: they cost the content index no write. Before a
        // re-key the ids are of other files there, and after it every text is looked at.
        let concerned = self.content_current()?
            && self
                .conn
                .prepare_cached(
                    "SELECT EXISTS (SELECT 1 FROM notes.noted_files n CROSS JOIN content.docs d ON d.entry = n.id)
                         OR EXISTS (SELECT 1 FROM notes.noted_files n CROSS JOIN content.pending p ON p.id = n.id)
                         OR EXISTS (SELECT 1 FROM notes.noted_inodes n CROSS JOIN content.docs d ON d.ino = n.ino)",
                )?
                .query_row([], |r| r.get(0))?;
        if !concerned {
            self.conn
                .execute_batch("DELETE FROM notes.noted_files; DELETE FROM notes.noted_inodes;")?;
            return Ok(());
        }
        self.briefly(|| self.settle_all_noted())
    }

    /// Runs `f` without a long wait for a lock on the content index: the names wait for it.
    fn briefly<T>(&self, f: impl FnOnce() -> Result<T>) -> Result<T> {
        self.conn.busy_timeout(Duration::from_millis(100))?;
        let done = f();
        self.conn.busy_timeout(Duration::from_secs(5))?;
        done
    }

    /// [`Store::settle_noted`], once it is known that a text is concerned.
    fn settle_all_noted(&self) -> Result<()> {
        self.atomic(|| {
            self.conn.execute_batch(&format!(
                "INSERT OR REPLACE INTO content.pending(id, mtime)
                     SELECT e.id, e.mtime FROM notes.noted_files n CROSS JOIN content.docs d ON d.entry = n.id
                         CROSS JOIN main.entries e ON e.id = n.id
                     WHERE {CHANGED};
                 UPDATE content.docs AS d SET entry = NULL
                     WHERE entry IN (SELECT id FROM notes.noted_files) AND NOT EXISTS (
                         SELECT 1 FROM main.entries e WHERE e.id = d.entry AND NOT ({CHANGED}));
                 DELETE FROM content.pending WHERE id IN (SELECT id FROM notes.noted_files)
                     AND NOT EXISTS (SELECT 1 FROM main.entries e WHERE e.id = pending.id);
                 INSERT OR REPLACE INTO content.pending(id, mtime)
                     SELECT d.entry, e.mtime FROM notes.noted_inodes e CROSS JOIN content.docs d ON d.ino = e.ino
                     WHERE d.entry IS NOT NULL AND e.size IS NOT NULL AND {CHANGED};
                 UPDATE content.docs AS d SET entry = NULL
                     WHERE ino IN (SELECT ino FROM notes.noted_inodes WHERE size IS NOT NULL)
                         AND entry IS NOT NULL AND EXISTS (SELECT 1 FROM notes.noted_inodes e
                         WHERE e.ino = d.ino AND e.size IS NOT NULL AND {CHANGED});
                 INSERT OR IGNORE INTO notes.looks(id)
                     SELECT d.entry FROM notes.noted_files n CROSS JOIN content.docs d ON d.entry = n.id
                     UNION SELECT d.entry FROM notes.noted_inodes n CROSS JOIN content.docs d ON d.ino = n.ino
                     WHERE d.entry IS NOT NULL;
                 DELETE FROM notes.noted_files;
                 DELETE FROM notes.noted_inodes;"
            ))?;
            Ok(())
        })
    }

    /// How long after `at` [`Store::settle`] has something to do, None if nothing was noted.
    pub fn settle_in(&self, at: Duration) -> Result<Option<Duration>> {
        if !self.follows()? {
            return Ok(None);
        }
        let due: Option<i64> = self
            .conn
            .prepare_cached(
                "SELECT min(due) FROM (SELECT 0 AS due FROM notes.noted_folders
                     UNION ALL SELECT min(due) FROM notes.looks)",
            )?
            .query_row([], |r| r.get(0))?;
        Ok(due.map(|due| {
            Duration::from_millis(due as u64).saturating_sub(Duration::from_millis(millis(at) as u64))
        }))
    }

    /// Looks into what was noted for as long as `time`, at one file at least: lets go of the texts
    /// of files that `rules` or `never` don't allow where they are now, and of those that `look`
    /// says are another file or have another size or time by now, which are queued. (A new name or
    /// other permissions change the change time only: the text stays.) A file that can't be seen
    /// may have moved on, and its event not be here yet: it is looked for again [`LAST_LOOK`]
    /// later, and only then let go of. `at` is the time now, since any moment that stays the same.
    pub fn settle(
        &self,
        rules: &Rules,
        never: &NeverRead,
        look: &dyn Fn(&Path) -> Option<Identity>,
        at: Duration,
        time: Duration,
    ) -> Result<()> {
        if !self.follows()? {
            return Ok(());
        }
        let started = Instant::now();
        let mut parts = HashMap::new();
        let settle = || {
            for id in self.noted_folders()? {
                if let Some(path) = self.path_of(id, &mut parts)? {
                    if look(&path).is_none() {
                        // As with a file: it may have moved on.
                        self.look_below(id, millis(at + LAST_LOOK))?;
                    } else if !rules.allows(&path) || never.folder(&path).is_some() {
                        self.let_go_below(id)?;
                    } else {
                        // Nothing else in it can have become private by a new place for all.
                        for place in never.private_below(&path) {
                            if let Some(place) = self.find(place)? {
                                self.let_go_below(place)?;
                            }
                        }
                    }
                }
                self.conn
                    .prepare_cached("DELETE FROM notes.noted_folders WHERE id = ?1")?
                    .execute([id])?;
                if started.elapsed() >= time {
                    return Ok(());
                }
            }
            let mut may_folder: HashMap<PathBuf, bool> = HashMap::new();
            // The names' own rules first: they keep a look away from network drives.
            let mut may = |path: &Path| {
                rules.allows(path)
                    && never.by_path(path).is_none()
                    && path.parent().is_some_and(|folder| {
                        *may_folder
                            .entry(folder.to_path_buf())
                            .or_insert_with(|| never.folder(folder).is_none())
                    })
            };
            loop {
                let looks: Vec<(i64, i64)> = self
                    .conn
                    .prepare_cached("SELECT id, due FROM notes.looks WHERE due <= ?1 ORDER BY due LIMIT 200")?
                    .query_map([millis(at)], |r| Ok((r.get(0)?, r.get(1)?)))?
                    .collect::<rusqlite::Result<_>>()?;
                if looks.is_empty() {
                    return Ok(());
                }
                for (id, due) in looks {
                    if !self.settle_one(id, &mut parts, never, &mut may, look)? {
                        self.conn
                            .prepare_cached("DELETE FROM notes.looks WHERE id = ?1")?
                            .execute([id])?;
                    } else if due == 0 {
                        self.conn
                            .prepare_cached("UPDATE notes.looks SET due = ?2 WHERE id = ?1")?
                            .execute([id, millis(at + LAST_LOOK)])?;
                    } else {
                        // Read again if it comes back (a drive that wasn't there, say); its row
                        // goes with the next walk if it doesn't.
                        self.let_go(id)?;
                        self.conn
                            .prepare_cached(
                                "INSERT INTO content.pending(id, mtime)
                                     SELECT id, mtime FROM main.entries WHERE id = ?1",
                            )?
                            .execute([id])?;
                        self.conn
                            .prepare_cached("DELETE FROM notes.looks WHERE id = ?1")?
                            .execute([id])?;
                    }
                    if started.elapsed() >= time {
                        return Ok(());
                    }
                }
            }
        };
        self.briefly(|| self.atomic(settle))
    }

    fn noted_folders(&self) -> Result<Vec<i64>> {
        Ok(self
            .conn
            .prepare_cached("SELECT id FROM notes.noted_folders")?
            .query_map([], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?)
    }

    /// [`Store::settle`] for the text of entry `id`. True if its file can't be seen.
    fn settle_one(
        &self,
        id: i64,
        parts: &mut HashMap<i64, (i64, Vec<u8>)>,
        never: &NeverRead,
        may: &mut dyn FnMut(&Path) -> bool,
        look: &dyn Fn(&Path) -> Option<Identity>,
    ) -> Result<bool> {
        let Some(doc) = self.doc(id)? else {
            return Ok(false);
        };
        let Some(path) = self.path_of(id, parts)? else {
            self.let_go(id)?;
            return Ok(false);
        };
        // A folder on the way that isn't there any more isn't allowed either, for want of knowing.
        if !may(&path) {
            if path.parent().is_some_and(|folder| look(folder).is_none()) {
                return Ok(true);
            }
            self.let_go(id)?;
            return Ok(false);
        }
        let (then, Some(now)) = (doc.identity, look(&path)) else {
            return Ok(true);
        };
        // By its name it may be of another type now than its text was read as.
        let changed = (now.ino, now.size, now.mtime_ns) != (then.ino, then.size, then.mtime_ns);
        if changed || !never.reads(&doc.group) {
            self.let_go(id)?;
            self.conn
                .prepare_cached("INSERT OR REPLACE INTO content.pending(id, mtime) VALUES (?1, ?2)")?
                .execute([id, now.mtime_ns.div_euclid(1_000_000_000)])?;
        }
        Ok(false)
    }

    /// Leaves the text of entry `id` for [`Store::checkpoint`] to delete.
    fn let_go(&self, id: i64) -> Result<()> {
        self.conn
            .prepare_cached("UPDATE content.docs SET entry = NULL WHERE entry = ?1")?
            .execute([id])?;
        self.conn
            .prepare_cached("DELETE FROM content.pending WHERE id = ?1")?
            .execute([id])?;
        Ok(())
    }

    /// Leaves the texts of all files below folder `id` for a last look.
    fn look_below(&self, id: i64, due: i64) -> Result<()> {
        self.conn
            .prepare_cached(
                "WITH RECURSIVE below(id) AS (SELECT ?1
                     UNION SELECT e.id FROM below CROSS JOIN main.entries e ON e.parent = below.id)
                 INSERT OR IGNORE INTO notes.looks(id, due)
                     SELECT d.entry, ?2 FROM below CROSS JOIN content.docs d ON d.entry = below.id",
            )?
            .execute([id, due])?;
        Ok(())
    }

    /// [`Store::let_go`] of entry `id` and all below it.
    fn let_go_below(&self, id: i64) -> Result<()> {
        const BELOW: &str = "WITH RECURSIVE below(id) AS (SELECT ?1
            UNION SELECT e.id FROM below CROSS JOIN main.entries e ON e.parent = below.id)";
        for sql in [
            "UPDATE content.docs SET entry = NULL WHERE entry IN (SELECT id FROM below)",
            "DELETE FROM content.pending WHERE id IN (SELECT id FROM below)",
        ] {
            self.conn
                .prepare_cached(&format!("{BELOW} {sql}"))?
                .execute([id])?;
        }
        Ok(())
    }

    /// Whether texts wait for [`Store::checkpoint`] to delete them: their files were deleted
    /// or changed. Call it again soon, then. True if that can't be read, so that the checkpoint is tried and says why.
    pub fn owes_texts(&self) -> bool {
        self.texts_owed().unwrap_or(true)
    }

    pub(crate) fn texts_owed(&self) -> Result<bool> {
        Ok(self.content.get()
            && self
                .conn
                .prepare_cached("SELECT EXISTS (SELECT 1 FROM content.docs WHERE entry IS NULL)")?
                .query_row([], |r| r.get(0))?)
    }

    fn bulk(&self) -> Result<i64> {
        Ok(self.fts_meta(&TEXTS, BULK)?.unwrap_or(0))
    }

    /// Whether so much text waits to be deleted that it is less work in bulk.
    fn owes_much(&self) -> Result<bool> {
        let owed: i64 = self
            .conn
            .prepare_cached("SELECT coalesce(sum(bytes), 0) FROM content.docs WHERE entry IS NULL")?
            .query_row([], |r| r.get(0))?;
        Ok(owed > BULK_LEAST && owed > self.content_size()? as i64 / BULK_SHARE)
    }

    /// Once all texts that were owed are deleted in bulk: from now on FTS5 takes the words of a
    /// deleted text out of their pages again. Called with none owed, also after a crash.
    pub(crate) fn end_bulk(&self) -> Result<()> {
        if !self.content.get() || self.bulk()? != DELETING {
            return Ok(());
        }
        self.atomic(|| {
            self.secure_delete(true)?;
            // Asked again: one that is under way may have passed some of them.
            self.clean_texts_soon()?;
            self.set_fts_meta(&TEXTS, BULK, MERGING)
        })
    }

    fn secure_delete(&self, on: bool) -> Result<()> {
        self.conn
            .prepare_cached("INSERT INTO content.texts(texts, rank) VALUES ('secure-delete', ?1)")?
            .execute([i64::from(on)])?;
        Ok(())
    }

    /// Deletes some of the texts that have let go of their files, [`OWED_BYTES`] of text or
    /// one text.
    ///
    /// If it is much ([`BULK_LEAST`]), in bulk.
    pub(crate) fn remove_owed_texts(&self) -> Result<()> {
        if self.bulk()? != DELETING && self.owes_much()? {
            self.atomic(|| {
                self.set_fts_meta(&TEXTS, BULK, DELETING)?;
                self.clean_texts_soon()?;
                self.secure_delete(false)
            })?;
        }
        let (most, batch) = if self.bulk()? == DELETING {
            (BULK_BYTES, 8 * UNLINKED_BATCH)
        } else {
            (OWED_BYTES, UNLINKED_BATCH)
        };
        let owed: Vec<(i64, i64)> = self
            .conn
            .prepare_cached("SELECT id, bytes FROM content.docs WHERE entry IS NULL LIMIT ?1")?
            .query_map([batch as i64], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?;
        self.atomic(|| {
            let mut sum = 0;
            for (i, (id, bytes)) in owed.into_iter().enumerate() {
                sum += bytes;
                if i > 0 && sum > most {
                    break;
                }
                self.delete_text_row(id)?;
                self.conn
                    .prepare_cached("DELETE FROM content.docs WHERE id = ?1")?
                    .execute([id])?;
            }
            Ok(())
        })
    }

    /// Deletes texts no `docs` row points to (no search finds them, but their words are in
    /// the file) and `docs` rows whose text is missing (so the file is read again).
    /// Returns how many of both. A few texts per transaction, so the WAL stays small;
    /// stopped halfway, the next call goes on. Finding none reads only small rows.
    ///
    /// A text without its row in FTS5's own table of texts, or that row without the text, is
    /// damage (they are written together). Its words can't be taken out then: without the
    /// text they aren't known, and without the row FTS5 may hold them or not, and taking out
    /// words that aren't there spoils its index. An error that needs a rebuild.
    fn remove_unlinked(&self) -> Result<usize> {
        // FTS5's `texts_docsize` has a small row per text, and `bodies_id` the bodies' ids;
        // `bodies` itself would be read with its text.
        let lost: bool = self.conn.query_row(
            "SELECT EXISTS (SELECT id FROM content.texts_docsize
                            EXCEPT SELECT id FROM content.bodies INDEXED BY bodies_id)
             OR EXISTS (SELECT id FROM content.bodies INDEXED BY bodies_id
                        EXCEPT SELECT id FROM content.texts_docsize)",
            [],
            |r| r.get(0),
        )?;
        if lost {
            return Err(Error::OldSchema);
        }
        let texts: Vec<i64> = self
            .conn
            .prepare(
                "SELECT b.id FROM content.bodies b INDEXED BY bodies_id
                 WHERE NOT EXISTS (SELECT 1 FROM content.docs d WHERE d.id = b.id)",
            )?
            .query_map([], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?;
        for batch in texts.chunks(UNLINKED_BATCH) {
            self.atomic(|| batch.iter().try_for_each(|&id| self.delete_text_row(id)))?;
        }
        let rows = self.conn.execute(
            "DELETE FROM content.docs WHERE bytes > 0
             AND NOT EXISTS (SELECT 1 FROM content.texts_docsize t WHERE t.id = docs.id)",
            [],
        )?;
        self.note_deleted(rows);
        Ok(texts.len() + rows)
    }

    /// Drops the texts of the files that changed longest ago until about `to` bytes are in use,
    /// and returns how many. Their rows stay as `evicted`, so they aren't read again until they
    /// change; nor is any other file as old ([`Store::floor`]). The texts go at the next
    /// [`Store::checkpoint`]s and their words in the clean-up this asks for, so only then is
    /// the space there. One at least goes, if there is any.
    pub fn evict(&self, to: u64) -> Result<usize> {
        let size = self.content_size()?;
        if size <= to {
            return Ok(0);
        }
        let texts: Vec<(i64, i64, i64)> = self
            .conn
            .prepare_cached(
                "SELECT id, bytes, mtime_ns FROM content.docs
                 WHERE entry IS NOT NULL AND bytes > 0 ORDER BY mtime_ns, id",
            )?
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
            .collect::<rusqlite::Result<_>>()?;
        // A text's part of the file is taken to be its part of all text.
        let all: i128 = texts.iter().map(|t| i128::from(t.1)).sum();
        let mut wanted = all * i128::from(size - to) / i128::from(size);
        self.atomic(|| {
            let (mut n, mut newest) = (0, None);
            for &(id, bytes, mtime_ns) in &texts {
                if n > 0 && wanted <= 0 {
                    break;
                }
                wanted -= i128::from(bytes);
                let entry: i64 = self
                    .conn
                    .prepare_cached("SELECT entry FROM content.docs WHERE id = ?1")?
                    .query_row([id], |r| r.get(0))?;
                self.conn
                    .prepare_cached("UPDATE content.docs SET entry = NULL WHERE id = ?1")?
                    .execute([id])?;
                self.conn
                    .prepare_cached(
                        "INSERT INTO content.docs(entry, dev, ino, size, mtime_ns, ctime_ns, grp, ver, state, bytes)
                         SELECT ?2, dev, ino, size, mtime_ns, ctime_ns, grp, ver, 'evicted', 0
                         FROM content.docs WHERE id = ?1",
                    )?
                    .execute([id, entry])?;
                newest = Some(mtime_ns.div_euclid(1_000_000_000));
                n += 1;
            }
            if let Some(newest) = newest {
                self.raise_floor(newest)?;
                self.clean_texts_soon()?;
            }
            Ok(n)
        })
    }

    /// When the files changed (seconds) that are too old for the index, or before then: as it
    /// was full, their texts were dropped or never read. None if it has room for all.
    pub fn floor(&self) -> Result<Option<i64>> {
        self.fts_meta(&TEXTS, FLOOR)
    }

    fn raise_floor(&self, to: i64) -> Result<()> {
        if self.floor()?.is_none_or(|floor| floor < to) {
            self.set_fts_meta(&TEXTS, FLOOR, to)?;
        }
        Ok(())
    }

    /// The index is full: nothing as old as its oldest text is read from now on.
    pub fn close_floor(&self) -> Result<()> {
        let oldest: Option<i64> = self.conn.query_row(
            "SELECT min(mtime_ns) FROM content.docs WHERE entry IS NOT NULL AND bytes > 0",
            [],
            |r| r.get(0),
        )?;
        oldest.map_or(Ok(()), |ns| self.raise_floor(ns.div_euclid(1_000_000_000)))
    }

    /// Notes that the index may be `limit` bytes large. If that is more than before, it has room
    /// again ([`Store::open_floor`]).
    pub fn set_limit(&self, limit: u64) -> Result<()> {
        let limit = i64::try_from(limit).unwrap_or(i64::MAX);
        let before = self.fts_meta(&TEXTS, LIMIT)?;
        if before != Some(limit) {
            if before.is_some_and(|before| before < limit) {
                self.open_floor()?;
            }
            self.set_fts_meta(&TEXTS, LIMIT, limit)?;
        }
        Ok(())
    }

    /// There is room again: older files are read too, and those whose texts were dropped are
    /// queued.
    pub fn open_floor(&self) -> Result<()> {
        self.atomic(|| {
            self.conn.execute_batch(
                "INSERT OR REPLACE INTO content.pending(id, mtime)
                     SELECT e.id, e.mtime FROM content.docs d CROSS JOIN main.entries e ON e.id = d.entry
                     WHERE d.state = 'evicted';
                 DELETE FROM content.docs WHERE state = 'evicted';",
            )?;
            self.conn
                .prepare_cached("DELETE FROM content.meta WHERE key = ?1")?
                .execute([FLOOR])?;
            Ok(())
        })
    }

    /// The bytes of the content index's file, free pages and all.
    pub fn content_file_size(&self) -> Result<u64> {
        let number = |what: &str| -> Result<i64> {
            let sql = format!("PRAGMA content.{what}");
            Ok(self.conn.query_row(&sql, [], |r| r.get(0))?)
        };
        Ok((number("page_count")? * number("page_size")?).max(0) as u64)
    }

    /// Gives up to `max_pages` free pages (4 KiB each) back to the filesystem, and returns
    /// how many are left: call it until 0, between other work, after deleting much text
    /// (a lower size budget). SQLite otherwise keeps them for later text. The file gets
    /// shorter at the next [`Store::checkpoint`]. Pages of FTS5's index that deletes left
    /// half empty aren't free; only merging its segments empties them.
    pub fn release_free_pages(&self, max_pages: u32) -> Result<i64> {
        // 0 would mean all of them to SQLite.
        if max_pages > 0 {
            // It frees one page per step, so every row is read.
            let mut st = self
                .conn
                .prepare(&format!("PRAGMA content.incremental_vacuum({max_pages})"))?;
            let mut rows = st.query([])?;
            while rows.next()?.is_some() {}
            // The file is as long as before until the WAL is emptied.
            self.note_deleted(1);
        }
        Ok(self
            .conn
            .query_row("PRAGMA content.freelist_count", [], |r| r.get(0))?)
    }

    /// The identity entry `entry`'s text was read with, if it has a row.
    pub fn text_identity(&self, entry: i64) -> Result<Option<Identity>> {
        Ok(self.doc(entry)?.map(|doc| doc.identity))
    }

    /// What is known of entry `entry`'s file, if it was read or tried.
    pub fn doc(&self, entry: i64) -> Result<Option<Doc>> {
        Ok(self
            .conn
            .prepare_cached(
                "SELECT dev, ino, size, mtime_ns, ctime_ns, grp, ver, state FROM content.docs WHERE entry = ?1",
            )?
            .query_row([entry], |r| {
                Ok(Doc {
                    identity: Identity {
                        dev: r.get::<_, i64>(0)? as u64,
                        ino: r.get::<_, i64>(1)? as u64,
                        size: r.get(2)?,
                        mtime_ns: r.get(3)?,
                        ctime_ns: r.get(4)?,
                    },
                    group: r.get(5)?,
                    version: r.get(6)?,
                    state: r.get(7)?,
                })
            })
            .optional()?)
    }

    /// The entries with a row in `docs`: read or tried.
    pub fn files_with_docs(&self) -> Result<Vec<i64>> {
        Ok(self
            .conn
            .prepare("SELECT entry FROM content.docs WHERE entry IS NOT NULL")?
            .query_map([], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?)
    }

    /// The indexed files to whose names `pick` gives something, with that, last changed first.
    pub fn files<T>(&self, pick: &dyn Fn(&[u8]) -> Option<T>) -> Result<Vec<(i64, T)>> {
        let mut st = self
            .conn
            .prepare("SELECT id, mtime, raw FROM main.entries WHERE parent != 0 AND NOT is_dir")?;
        let mut rows = st.query([])?;
        let mut files = Vec::new();
        while let Some(row) = rows.next()? {
            if let Some(picked) = pick(&row.get::<_, Vec<u8>>(2)?) {
                files.push((row.get::<_, i64>(1)?, row.get::<_, i64>(0)?, picked));
            }
        }
        files.sort_by_key(|&(mtime, id, _)| std::cmp::Reverse((mtime, id)));
        Ok(files.into_iter().map(|(_, id, picked)| (id, picked)).collect())
    }

    // ---- The queue ----

    /// Queues every indexed file that `pick` takes for a document (giving its reader's name and
    /// version) and that such a reader hasn't read yet, and lets go of the texts of files that
    /// aren't documents any more (renamed, say): [`Store::checkpoint`] deletes them. How many
    /// texts were let go of. Reads every name in the index.
    pub fn queue_documents(&self, pick: &Pick<'_>) -> Result<usize> {
        let mut queued = Vec::new();
        let mut dropped = Vec::new();
        {
            let mut st = self.conn.prepare(
                "SELECT e.id, e.mtime, e.raw, d.grp, d.ver
                 FROM main.entries e LEFT JOIN content.docs d ON d.entry = e.id
                 WHERE e.parent != 0 AND NOT e.is_dir",
            )?;
            let mut rows = st.query([])?;
            while let Some(row) = rows.next()? {
                let id: i64 = row.get(0)?;
                let read = match row.get::<_, Option<i64>>(4)? {
                    Some(version) => Some((row.get::<_, String>(3)?, version)),
                    None => None,
                };
                match pick(row.get_ref(2)?.as_blob().map_err(rusqlite::Error::from)?) {
                    Some((group, version)) => {
                        if !read.is_some_and(|(g, v)| g == group && v == version) {
                            queued.push([id, row.get(1)?]);
                        }
                    }
                    None if read.is_some() => dropped.push(id),
                    None => {}
                }
            }
        }
        self.atomic(|| {
            for file in &queued {
                self.conn
                    // Those that wait already aren't written again: there may be many, for long.
                    .prepare_cached(
                        "INSERT INTO content.pending(id, mtime) VALUES (?1, ?2)
                         ON CONFLICT(id) DO UPDATE SET mtime = excluded.mtime WHERE mtime != excluded.mtime",
                    )?
                    .execute(*file)?;
            }
            for id in &dropped {
                self.conn
                    .prepare_cached("UPDATE content.docs SET entry = NULL WHERE entry = ?1")?
                    .execute([id])?;
            }
            Ok(())
        })?;
        Ok(dropped.len())
    }

    /// The queued file that changed last, of those `ready` says yes to (its entry, and when it
    /// changed). None that is too old for the index ([`Store::floor`]).
    pub fn next_document(&self, ready: &dyn Fn(i64, i64) -> bool) -> Result<Option<i64>> {
        let mut st = self.conn.prepare_cached(
            "SELECT id, mtime FROM content.pending WHERE mtime > ?1 ORDER BY mtime DESC, id DESC",
        )?;
        let mut rows = st.query([self.floor()?.unwrap_or(i64::MIN)])?;
        while let Some(row) = rows.next()? {
            let id = row.get(0)?;
            if ready(id, row.get(1)?) {
                return Ok(Some(id));
            }
        }
        Ok(None)
    }

    /// Puts entry `entry` in the queue, if there still is one.
    pub fn queue_document(&self, entry: i64) -> Result<()> {
        self.conn
            .prepare_cached(
                "INSERT OR REPLACE INTO content.pending(id, mtime)
                 SELECT id, mtime FROM main.entries WHERE id = ?1 AND NOT is_dir",
            )?
            .execute([entry])?;
        Ok(())
    }

    /// Takes entry `entry` off the queue.
    pub fn unqueue_document(&self, entry: i64) -> Result<()> {
        self.conn
            .prepare_cached("DELETE FROM content.pending WHERE id = ?1")?
            .execute([entry])?;
        Ok(())
    }

    /// The bytes of the content index's file that are in use. Not those of its free pages, which
    /// later texts fill before the file grows, nor those of its WAL.
    pub fn content_size(&self) -> Result<u64> {
        let number = |what: &str| -> Result<u64> {
            let sql = format!("PRAGMA content.{what}");
            let n: i64 = self.conn.query_row(&sql, [], |r| r.get(0))?;
            Ok(n.max(0) as u64)
        };
        let pages = number("page_count")?.saturating_sub(number("freelist_count")?);
        Ok(pages * number("page_size")?)
    }

    /// How many files have a text, how many the helper broke on, and how many wait to be read.
    pub fn content_counts(&self) -> Result<Counts> {
        Ok(self.conn.query_row(
            &format!(
                "SELECT count(*) FILTER (WHERE bytes > 0),
                        count(*) FILTER (WHERE why = '{}'),
                        (SELECT count(*) FROM content.pending),
                        count(*) FILTER (WHERE why != '')
                 FROM (SELECT bytes, {} AS why FROM content.docs WHERE entry IS NOT NULL)",
                Unread::Broken.name(),
                Unread::sql()
            ),
            [],
            |r| {
                Ok(Counts {
                    texts: r.get::<_, i64>(0)? as u64,
                    failed: r.get::<_, i64>(1)? as u64,
                    waiting: r.get::<_, i64>(2)? as u64,
                    unread: r.get::<_, i64>(3)? as u64,
                })
            },
        )?)
    }

    /// The files that can't be found by their text, by path: `most` at most, those that were
    /// looked at last. Only those that `shown` lets through; the others aren't in `more` either,
    /// but for those that there is no place for: they aren't looked up. Nothing after a names
    /// rebuild until the re-key: the ids are other files' then.
    pub fn unread_documents(&self, most: usize, shown: &mut dyn FnMut(&Path) -> bool) -> Result<UnreadFiles> {
        self.snapshot(|| {
            if self.content_current()? {
                self.unread_now(most, shown)
            } else {
                Ok(UnreadFiles::default())
            }
        })
    }

    fn unread_now(&self, most: usize, shown: &mut dyn FnMut(&Path) -> bool) -> Result<UnreadFiles> {
        let docs = format!(
            "(SELECT id, entry, {} AS why FROM content.docs WHERE entry IS NOT NULL)",
            Unread::sql()
        );
        let unnamed: i64 =
            self.conn
                .query_row(&format!("SELECT count(*) FROM {docs} WHERE why = ''"), [], |r| {
                    r.get(0)
                })?;
        let mut found = UnreadFiles {
            unnamed: unnamed as u64,
            ..Default::default()
        };
        let mut cache = HashMap::new();
        let mut rows = self.conn.prepare(&format!(
            "SELECT entry, why FROM {docs} WHERE why != '' ORDER BY id DESC"
        ))?;
        let mut rows = rows.query([])?;
        while let Some(row) = rows.next()? {
            if found.files.len() >= most {
                found.more += 1;
                continue;
            }
            let why = Unread::from_name(row.get_ref(1)?.as_str().unwrap_or_default());
            let path = self.path_of(row.get(0)?, &mut cache)?;
            if let (Some(why), Some(path)) = (why, path.filter(|p| shown(p))) {
                found.files.push((path, why));
            }
        }
        found.files.sort_by(|a, b| a.0.cmp(&b.0));
        Ok(found)
    }

    /// Documents with text, and the bytes of their text, without those still to be deleted
    /// ([`Store::owes_texts`]).
    pub fn content_totals(&self) -> Result<(i64, i64)> {
        Ok(self.conn.query_row(
            "SELECT count(*), coalesce(sum(bytes), 0) FROM content.docs
             WHERE bytes > 0 AND entry IS NOT NULL",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?)
    }

    /// After a names rebuild (a new incarnation), points each document's row at the id its
    /// file has now, matched by inode, size and modification time. `entries` keeps that in
    /// whole seconds, so a file that matches is looked at on disk: its text is kept only if
    /// its nanoseconds are the same, and either its device or its change time too. (The
    /// device number can change at a boot, a rename changes the change time.) Between
    /// several matches the device decides; a document it can't decide for is dropped, never
    /// guessed. Documents that match no file are deleted, and the queue is emptied (its ids
    /// are the old ones), then holds the files that matched and got no text. Run it once the
    /// new names index has been crawled. Nothing to do when the link holds.
    ///
    /// The rows change in one transaction, ending with the incarnation link set; an error
    /// in it leaves the index as it was. The dropped documents' texts, which nothing finds
    /// from then on, are left to [`Store::checkpoint`]. Not inside a transaction of the
    /// caller's.
    pub fn rekey_content(&self) -> Result<Rekeyed> {
        self.rekey_content_by(&Identity::of)
    }

    /// [`Store::rekey_content`] with `identify` to look at the files (for tests and the
    /// benchmark, whose files aren't there).
    #[doc(hidden)]
    pub fn rekey_content_by(&self, identify: &dyn Fn(&Path) -> Option<Identity>) -> Result<Rekeyed> {
        let mut done = Rekeyed::default();
        if !self.content_current()? {
            let incarnation = self.incarnation()?;
            self.begin()?;
            let r = self.rekey(incarnation, identify).and_then(|n| {
                self.commit()?;
                Ok(n)
            });
            if r.is_err() {
                let _ = self.rollback();
            }
            done = r?;
        }
        self.follow_entries()?;
        Ok(done)
    }

    fn rekey(&self, incarnation: i64, identify: &dyn Fn(&Path) -> Option<Identity>) -> Result<Rekeyed> {
        // Documents with the same inode, size and time, by the time in seconds too, which is
        // what `entries` tells. One that had let go of its file isn't taken back: that is read again.
        let mut same: HashMap<(i64, i64, i64), Same> = HashMap::new();
        let mut seconds: HashSet<(i64, i64, i64)> = HashSet::new();
        {
            let mut st = self.conn.prepare(
                "SELECT id, dev, ino, size, mtime_ns, ctime_ns, entry IS NULL FROM content.docs ORDER BY id",
            )?;
            let rows = st.query_map([], |r| {
                let one = One {
                    id: r.get(0)?,
                    dev: r.get(1)?,
                    ctime_ns: r.get(5)?,
                };
                Ok(((r.get(2)?, r.get(3)?, r.get::<_, i64>(4)?), one, r.get(6)?))
            })?;
            for row in rows {
                let ((ino, size, mtime_ns), doc, owed): (_, _, bool) = row?;
                seconds.insert((ino, size, mtime_ns.div_euclid(1_000_000_000)));
                if !owed {
                    same.entry((ino, size, mtime_ns)).or_default().docs.push(doc);
                }
            }
        }
        // The files one of them may be of: the id, and what the names index says of it (inode,
        // size, time in seconds).
        let mut files: Vec<(i64, (i64, i64, i64))> = Vec::new();
        {
            let mut st = self.conn.prepare(
                "SELECT id, ino, size, mtime FROM main.entries
                 WHERE parent != 0 AND NOT is_dir AND ino != 0 ORDER BY id",
            )?;
            let rows = st.query_map([], |r| Ok((r.get(0)?, (r.get(1)?, r.get(2)?, r.get(3)?))))?;
            for row in rows {
                let (id, key): (i64, (i64, i64, i64)) = row?;
                if seconds.contains(&key) {
                    files.push((id, key));
                }
            }
        }
        let mut parts = HashMap::new();
        for &(id, key) in &files {
            let Some(now) = self.path_of(id, &mut parts)?.and_then(|p| identify(&p)) else {
                continue;
            };
            // Another file is there since: when its event comes, a rename moves this row, and a
            // text given to it now, to that file's name.
            if (now.ino as i64, now.size, now.mtime_ns.div_euclid(1_000_000_000)) != key {
                continue;
            }
            if let Some(s) = same.get_mut(&(now.ino as i64, now.size, now.mtime_ns)) {
                s.files.push(One {
                    id,
                    dev: now.dev as i64,
                    ctime_ns: now.ctime_ns,
                });
            }
        }
        // Old and new ids overlap (both indexes number from 1), so every row lets go of
        // its old one first.
        let documents = self
            .conn
            .execute("UPDATE content.docs SET entry = NULL WHERE entry IS NOT NULL", [])?;
        let mut kept = HashSet::new();
        for s in same.into_values() {
            for (doc, file) in s.pairs() {
                self.conn
                    .prepare_cached(
                        "UPDATE content.docs SET entry = ?2, dev = ?3, ctime_ns = ?4 WHERE id = ?1",
                    )?
                    .execute([doc, file.id, file.dev, file.ctime_ns])?;
                kept.insert(file.id);
            }
        }
        let dropped = documents - kept.len();
        self.conn.execute("DELETE FROM content.pending", [])?;
        for (id, (_, _, mtime)) in files.iter().filter(|(id, _)| !kept.contains(id)) {
            self.conn
                .prepare_cached("INSERT INTO content.pending(id, mtime) VALUES (?1, ?2)")?
                .execute([id, mtime])?;
        }
        self.conn.execute(
            "INSERT INTO content.meta(key, value) VALUES ('incarnation', ?1)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [incarnation],
        )?;
        Ok(Rekeyed {
            kept: kept.len(),
            dropped,
        })
    }
}

/// A document (its id in `docs`) or a file (in `entries`), and what else tells it apart.
#[derive(Debug, Clone, Copy)]
struct One {
    id: i64,
    dev: i64,
    ctime_ns: i64,
}

/// The documents and files that share an inode number, size and modification time.
#[derive(Default)]
struct Same {
    docs: Vec<One>,
    files: Vec<One>,
}

impl Same {
    /// Which document is which file's: (document id, the file). Those of one device are one
    /// file (hard links), so any of them will do. When all the documents are of one device
    /// and all the files of one, they are the same file even if the numbers differ, provided
    /// the change time is the same; with more devices on either side only equal numbers
    /// pair, and the rest stay without one.
    fn pairs(self) -> Vec<(i64, One)> {
        let one = |v: &[One]| v.iter().all(|o| o.dev == v[0].dev);
        let any = one(&self.docs) && one(&self.files);
        // The files not taken yet, by device.
        let mut free: HashMap<i64, VecDeque<One>> = HashMap::new();
        for file in self.files {
            let dev = if any { 0 } else { file.dev };
            free.entry(dev).or_default().push_back(file);
        }
        let mut out = Vec::new();
        for doc in self.docs {
            let Some(files) = free.get_mut(&if any { 0 } else { doc.dev }) else {
                continue;
            };
            // All of one device here, so all with one change time: the first will do.
            let same = |f: &One| f.dev == doc.dev || f.ctime_ns == doc.ctime_ns;
            if files.front().is_some_and(same) {
                out.extend(files.pop_front().map(|f| (doc.id, f)));
            }
        }
        out
    }
}

/// Makes a new content index at `path` (no file there), for names incarnation
/// `incarnation`.
fn create_content(path: &Path, incarnation: i64, prefix: Option<u32>) -> Result<()> {
    create_file(path, APPLICATION_ID, |conn: Connection| {
        conn.busy_timeout(Duration::from_secs(5))?;
        // Only an empty file can be given auto-vacuum, so before anything is written
        // (`Store::release_free_pages`). Then the id, so it goes straight into the header
        // (see `Store::init`).
        conn.execute_batch("PRAGMA auto_vacuum=INCREMENTAL")?;
        conn.execute_batch(&format!("PRAGMA application_id = {APPLICATION_ID}"))?;
        let _mode: String = conn.query_row("PRAGMA journal_mode=WAL", [], |r| r.get(0))?;
        conn.execute_batch("PRAGMA secure_delete=ON; BEGIN")?;
        let made = (|| -> Result<()> {
            conn.execute_batch(SCHEMA)?;
            if let Err(e) = conn.execute_batch(&texts_sql(prefix)) {
                let text = e.to_string();
                if text.contains("no such module") || text.contains("tokenize") {
                    return Err(Error::Unsupported);
                }
                return Err(e.into());
            }
            // FTS5 keeps a deleted document's terms in its segments until they are
            // merged, unless secure-delete is on (SQLite 3.42 and later); page keys stay
            // even so (`Store::clean_index`).
            conn.execute("INSERT INTO texts(texts, rank) VALUES ('secure-delete', 1)", [])
                .map_err(|_| Error::Unsupported)?;
            conn.execute(
                "INSERT INTO meta(key, value) VALUES ('schema', ?1), ('incarnation', ?2), ('unicode', ?3)",
                [SCHEMA_VERSION, incarnation, UNICODE],
            )?;
            Ok(())
        })();
        match made {
            Ok(()) => conn.execute_batch("COMMIT")?,
            Err(e) => {
                let _ = conn.execute_batch("ROLLBACK");
                return Err(e);
            }
        }
        Ok(())
    })
}

fn content_meta(conn: &Connection, key: &str) -> Result<Option<i64>> {
    Ok(conn
        .query_row("SELECT value FROM content.meta WHERE key = ?1", [key], |r| {
            r.get(0)
        })
        .optional()?)
}

/// Whether the attached content index is of this build's schema and Unicode versions.
fn content_ours(conn: &Connection) -> Result<bool> {
    let has_meta: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM content.sqlite_master WHERE type = 'table' AND name = 'meta')",
        [],
        |r| r.get(0),
    )?;
    Ok(has_meta
        && content_meta(conn, "schema")? == Some(SCHEMA_VERSION)
        && content_meta(conn, "unicode")? == Some(UNICODE))
}

// ---- Searching ----

/// When a content search must stop: the ranked read (bm25, best first) until `ranked`,
/// then matches in rowid order (texts stored last first) until `until`. The plan's budgets are
/// 15 ms and 30 ms after the query arrived.
#[derive(Debug, Clone, Copy)]
pub struct Budget {
    pub ranked: Instant,
    pub until: Instant,
}

impl Budget {
    /// Budgets measured from now.
    pub fn from_now(ranked: Duration, until: Duration) -> Budget {
        let now = Instant::now();
        Budget {
            ranked: now + ranked,
            until: now + until,
        }
    }

    /// No time limit (tests, the command line).
    pub fn unlimited() -> Budget {
        Budget::from_now(Duration::from_secs(3600), Duration::from_secs(3600))
    }
}

/// What a content search found.
#[derive(Debug, Clone, Default)]
pub struct Found {
    /// Files, best first (or texts stored last first when the ranked read ran out of time),
    /// with tier [`CONTENT_TIER`].
    pub hits: Vec<Hit>,
    /// The FTS5 expression; None when the query isn't searched.
    pub expr: Option<String>,
    /// Whether the hits are ranked (bm25) rather than in rowid order.
    pub ranked: bool,
}

/// Up to `limit` files whose text matches the query's name text, with its filters:
/// `ext:` and `type:` in the SQL (so the matches read are only ones that pass),
/// `in:` and `keep` checked here, reading on while results are short, at most
/// [`CONTENT_ROWS`] matches. `folder:` gives no content results. Nothing is found while
/// the content index isn't attached or belongs to another names incarnation.
pub fn search_content(
    store: &Store,
    query: &Query,
    limit: usize,
    keep: &dyn Fn(&Path) -> bool,
    budget: Budget,
) -> Result<Found> {
    let f = &query.filters;
    let Some(expr) = match_expr(&query.text) else {
        return Ok(Found::default());
    };
    if limit == 0 || f.impossible() || f.folder || !store.content_current()? {
        return Ok(Found::default());
    }
    store.snapshot(|| {
        let mut read = Reader {
            store,
            expr: &expr,
            filters: f,
            named: HashMap::new(),
            keep,
            limit,
            parts: HashMap::new(),
            seen: HashSet::new(),
            hits: Vec::new(),
        };
        let ranked = read.run(Order::Ranked, budget.ranked)?;
        if !ranked {
            read.run(Order::Rowid, budget.until)?;
        }
        Ok(Found {
            hits: read.hits,
            expr: Some(expr.clone()),
            ranked,
        })
    })
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Order {
    Ranked,
    Rowid,
}

struct Reader<'a> {
    store: &'a Store,
    expr: &'a str,
    filters: &'a Filters,
    /// Whether a folder's name has one of the `in:` texts, for the folders met.
    named: HashMap<i64, bool>,
    keep: &'a dyn Fn(&Path) -> bool,
    limit: usize,
    parts: HashMap<i64, (i64, Vec<u8>)>,
    seen: HashSet<i64>,
    hits: Vec<Hit>,
}

impl Reader<'_> {
    /// Reads matches in `order` until `deadline`. True if it finished (results full or
    /// matches read), false if time ran out.
    fn run(&mut self, order: Order, deadline: Instant) -> Result<bool> {
        let (sql, values) = content_sql(order, self.filters);
        let conn = &self.store.conn;
        conn.progress_handler(1000, Some(move || Instant::now() >= deadline))?;
        let r = self.read(&sql, values);
        conn.progress_handler(1000, None::<fn() -> bool>)?;
        match r {
            Ok(()) => Ok(true),
            Err(Error::Sql(rusqlite::Error::SqliteFailure(e, _)))
                if e.code == ErrorCode::OperationInterrupted =>
            {
                Ok(false)
            }
            Err(e) => Err(e),
        }
    }

    /// Whether a folder above entry `id`, whose path was just read, has a name with one of the
    /// `in:` texts in it (its root included, itself not). Looked up match by match: the list of
    /// every such folder (as `search` makes it) can take longer than the whole budget.
    fn within(&mut self, id: i64) -> bool {
        let texts = &self.filters.within;
        if texts.is_empty() {
            return true;
        }
        let mut current = self.parts.get(&id).map_or(0, |(parent, _)| *parent);
        // Bounded as `path_of` is.
        for _ in 0..4096 {
            let Some((parent, raw)) = self.parts.get(&current) else {
                return false;
            };
            let named = *self.named.entry(current).or_insert_with(|| {
                // A root's is its whole path; its name is the last part, as in the index.
                let name = match parent {
                    0 => Path::new(OsStr::from_bytes(raw))
                        .file_name()
                        .map_or(raw.as_slice(), OsStr::as_bytes),
                    _ => raw,
                };
                let name = fold(name);
                texts.iter().any(|t| name.contains(t.as_str()))
            });
            if named {
                return true;
            }
            current = *parent;
        }
        false
    }

    fn read(&mut self, sql: &str, values: Vec<Value>) -> Result<()> {
        if self.hits.len() >= self.limit {
            return Ok(());
        }
        let mut st = self.store.conn.prepare_cached(sql)?;
        let mut all = vec![Value::from(self.expr.to_string()), Value::from(CONTENT_ROWS)];
        all.extend(values);
        let mut rows = st.query(params_from_iter(all))?;
        while let Some(row) = rows.next()? {
            let (id, mtime, size): (i64, i64, i64) = (row.get(0)?, row.get(1)?, row.get(2)?);
            if self.seen.contains(&id) {
                continue;
            }
            let path = self.store.path_of(id, &mut self.parts)?;
            // Only now: time may run out in `path_of`, and then the next pass reads it.
            self.seen.insert(id);
            let Some(path) = path else {
                continue;
            };
            if self.within(id) && (self.keep)(&path) {
                self.hits.push(Hit {
                    id,
                    path,
                    is_dir: false,
                    mtime,
                    size,
                    tier: CONTENT_TIER,
                });
                if self.hits.len() >= self.limit {
                    break;
                }
            }
        }
        Ok(())
    }
}

/// The content query: `?1` the FTS5 expression, `?2` the limit, then the filters'
/// values. `texts` drives it (CROSS JOIN), so `LIMIT` stops FTS5 early in rowid order,
/// and rows the filters reject are never counted. Each match costs two lookups by row id:
/// its `docs` row, then its entry.
fn content_sql(order: Order, filters: &Filters) -> (String, Vec<Value>) {
    let (cond, values) = conditions(filters, 3);
    let order = match order {
        Order::Ranked => "t.rank",
        Order::Rowid => "t.rowid DESC",
    };
    (
        format!(
            "SELECT e.id, e.mtime, e.size FROM content.texts t
             CROSS JOIN content.docs d ON d.id = t.rowid CROSS JOIN main.entries e ON e.id = d.entry
             WHERE t.texts MATCH ?1 AND e.parent != 0 AND NOT e.is_dir{cond}
             ORDER BY {order} LIMIT ?2"
        ),
        values,
    )
}

/// SQLite's plan for the content query (the `detail` column of `EXPLAIN QUERY PLAN`),
/// ranked or in rowid order, to check which index it reads (as `Store::query_plan`).
pub fn content_plan(store: &Store, ranked: bool, filters: &Filters) -> Result<Vec<String>> {
    let (sql, _) = content_sql(if ranked { Order::Ranked } else { Order::Rowid }, filters);
    let mut st = store.conn.prepare(&format!("EXPLAIN QUERY PLAN {sql}"))?;
    let nulls = vec![Value::Null; st.parameter_count()];
    let rows = st.query_map(params_from_iter(nulls), |r| r.get::<_, String>(3))?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

// ---- Results ----

/// A result to show: a name result (its tier 0 to 4), or a content-only one
/// ([`CONTENT_TIER`]). `text` is true when its text matched too, so it can get a
/// snippet.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Shown {
    pub hit: Hit,
    pub text: bool,
    pub snippet: Option<String>,
}

/// Name results first, in their order, then content-only results, in theirs, `total`
/// in all (the owner's decision of 2026-12-21): content gets up to [`CONTENT_MAX`]
/// places, and at least [`CONTENT_MIN`] whenever it found that many, even when names
/// could fill every place. (Those are of [`RESULTS`]; a `total` other than that gets the same
/// share, and content at least one place that names leave.) A file found both ways is shown once, at its name's place,
/// marked as a text match.
pub fn merge(names: Vec<Hit>, content: &[Hit], total: usize) -> Vec<Shown> {
    let by_text: HashSet<i64> = content.iter().map(|h| h.id).collect();
    let named: HashSet<i64> = names.iter().map(|h| h.id).collect();
    let only: Vec<&Hit> = content.iter().filter(|h| !named.contains(&h.id)).collect();
    let share = |of: usize| of.saturating_mul(total) / RESULTS;
    let room = total.saturating_sub(names.len()).max(share(CONTENT_MIN));
    let k = only.len().min(share(CONTENT_MAX).max(1)).min(room);
    let mut out: Vec<Shown> = names
        .into_iter()
        .take(total - k)
        .map(|hit| Shown {
            text: by_text.contains(&hit.id),
            hit,
            snippet: None,
        })
        .collect();
    out.extend(only.into_iter().take(k).map(|h| Shown {
        hit: h.clone(),
        text: true,
        snippet: None,
    }));
    out
}

/// Fills in the snippets of text matches, in order, until `until`; results past it
/// keep none (the launcher shows their folder). `text` is the query's name text.
///
/// The snippet is cut here, not by FTS5's `snippet()`: that scores every match against
/// every other, which takes hundreds of milliseconds on a 1 MiB document full of a common
/// word and can't be interrupted (step 1a's measurement). This reads the stored text and
/// stops at the first match of any query word, found with FTS5's folding (case, Latin
/// diacritics); a document whose match it can't place, or not before `until`, keeps no
/// snippet.
pub fn snippets(store: &Store, text: &str, shown: &mut [Shown], until: Instant) -> Result<()> {
    for s in shown.iter_mut().filter(|s| s.text) {
        if Instant::now() >= until {
            break;
        }
        s.snippet = snippet(store, text, s.hit.id, until)?;
    }
    Ok(())
}

/// The snippet of one file, the names' entry `id`, as [`snippets`] cuts it.
pub fn snippet(store: &Store, text: &str, id: i64, until: Instant) -> Result<Option<String>> {
    let Some(words) = query_words(text) else {
        return Ok(None);
    };
    let doc: Option<String> = store
        .conn
        .prepare_cached(
            "SELECT text FROM content.bodies
             WHERE id = (SELECT id FROM content.docs WHERE entry = ?1)",
        )?
        .query_row([id], |r| r.get(0))
        .optional()?;
    Ok(doc.and_then(|doc| first_match(&doc, &words, until).map(|at| snippet_at(&doc, at))))
}

/// A token folded as FTS5's tokenizer folds it ([`TOKENIZE`]): case as SQLite folds it
/// (`store::fold_char`), Latin letters without their diacritics, combining diacritics
/// (U+0300 to U+036F) dropped; [`plain`] first, as [`index_text`] makes it.
fn fold_token(token: &str) -> String {
    plain(token)
        .chars()
        .flat_map(fold_char)
        .filter(|c| !matches!(*c as u32, 0x300..=0x36F))
        .map(|c| {
            if c.is_ascii() {
                return c;
            }
            let mut base = None;
            decompose_canonical(c, |d| {
                base.get_or_insert(d);
            });
            match base {
                Some(b) if b.is_ascii_alphabetic() => b,
                _ => c,
            }
        })
        .collect()
}

/// Units the snippet scan reads between looks at the clock (well under a millisecond).
const SCAN_STEP: usize = 1000;

/// Where the first match of any of `words` starts in `doc` (stored text), in bytes. None
/// if there is none, or none was reached before `until`.
fn first_match(doc: &str, words: &[Word], until: Instant) -> Option<usize> {
    let longest = words.iter().map(|w| w.units.len()).max()?;
    let mut recent: VecDeque<(usize, String, bool)> = VecDeque::with_capacity(longest);
    for (n, u) in units(doc).enumerate() {
        if n % SCAN_STEP == 0 && Instant::now() >= until {
            return None;
        }
        if recent.len() == longest {
            recent.pop_front();
        }
        let text = fold_token(&doc[u.start..u.end]);
        recent.push_back((u.start, text, u.joined));
        for w in words {
            let k = w.units.len();
            let Some(base) = recent.len().checked_sub(k) else {
                continue;
            };
            let found = w.units.iter().enumerate().all(|(j, (q, q_joined))| {
                let (_, text, joined) = &recent[base + j];
                // The first letter may follow another in the document.
                (j == 0 || q_joined == joined)
                    && if w.prefix && j + 1 == k {
                        text.starts_with(q.as_str())
                    } else {
                        text == q
                    }
            });
            if found {
                return Some(recent[base].0);
            }
        }
    }
    None
}

/// The snippet around byte `at` of `doc`: enough text on both sides, with the markers
/// [`clean_snippet`] reads (the stored text holds no control characters).
fn snippet_at(doc: &str, at: usize) -> String {
    let from = doc[..at]
        .char_indices()
        .rev()
        .nth(2 * SNIPPET_CHARS)
        .map_or(0, |(i, _)| i);
    let to = doc[at..]
        .char_indices()
        .nth(4 * SNIPPET_CHARS)
        .map_or(doc.len(), |(i, _)| at + i);
    let mut raw = String::with_capacity(to - from + 8);
    if from > 0 {
        raw.push(MARK_CUT);
    }
    raw.push_str(&doc[from..at]);
    raw.push(MARK_START);
    raw.push_str(&doc[at..to]);
    if to < doc.len() {
        raw.push(MARK_CUT);
    }
    clean_snippet(&raw)
}

/// Bidirectional formatting controls, removed from snippets so a document can't
/// reorder the text around it on screen.
fn bidi_control(c: char) -> bool {
    matches!(c, '\u{200E}' | '\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}' | '\u{061C}')
}

/// A snippet as shown: about [`SNIPPET_CHARS`] characters centred on the first match,
/// whitespace collapsed, and the markers, zero-width spaces, control characters and
/// bidi controls removed. `…` marks text cut at either end.
pub fn clean_snippet(raw: &str) -> String {
    let mut chars: Vec<char> = Vec::with_capacity(raw.len());
    let mut first: Option<usize> = None;
    let mut cut_start = false;
    let mut cut_end = false;
    let mut space = false;
    for c in raw.chars() {
        match c {
            MARK_START => {
                first.get_or_insert(chars.len());
                continue;
            }
            MARK_END => continue,
            MARK_CUT => {
                if chars.is_empty() {
                    cut_start = true;
                } else {
                    cut_end = true;
                }
                continue;
            }
            _ => {}
        }
        if (c.is_control() && !c.is_whitespace()) || c == '\u{200B}' || c == '\u{FEFF}' || bidi_control(c) {
            continue;
        }
        if c.is_whitespace() {
            space = !chars.is_empty();
            continue;
        }
        if space {
            chars.push(' ');
            space = false;
        }
        chars.push(c);
    }
    // A match given before a collapsed space points at that space: move past it.
    let first = first.unwrap_or(0).min(chars.len());
    let first = if chars.get(first) == Some(&' ') {
        first + 1
    } else {
        first
    };
    let (start, end) = if chars.len() <= SNIPPET_CHARS {
        (0, chars.len())
    } else {
        let start = first
            .saturating_sub(SNIPPET_CHARS / 3)
            .min(chars.len() - SNIPPET_CHARS);
        (start, start + SNIPPET_CHARS)
    };
    let mut out = String::new();
    if start > 0 || cut_start {
        out.push('…');
    }
    out.extend(chars[start..end].iter().copied().skip_while(|c| *c == ' '));
    let trimmed = out.trim_end().len();
    out.truncate(trimmed);
    if end < chars.len() || cut_end {
        out.push('…');
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn far() -> Instant {
        Instant::now() + Duration::from_secs(600)
    }

    #[test]
    fn control_characters_never_survive_normalize() {
        let n = normalize("a\u{2}b\u{3}c\u{1}d\te\nf\u{7f}g\u{85}h");
        assert_eq!(n, "abcd e\nfg\nh");
        assert_eq!(normalize("a\r\nb\rc"), "a\nb\nc");
    }

    #[test]
    fn long_mark_runs_are_cut() {
        let text = format!("a{}", "\u{301}".repeat(100));
        let n = normalize(&text);
        assert_eq!(n.chars().count(), 1 + MAX_MARKS - 1, "á plus 29 marks after NFC");
        // A dropped control character doesn't restart the count.
        let split = format!("a{}\u{7}{}", "\u{301}".repeat(20), "\u{301}".repeat(20));
        assert_eq!(normalize(&split).chars().count(), 1 + MAX_MARKS - 1);
    }

    /// The words FTS5 gets, separated by single spaces.
    fn indexed(text: &str) -> String {
        index_text(&normalize(text))
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
    }

    #[test]
    fn letters_without_spaces_are_indexed_in_pairs() {
        assert_eq!(indexed("東京都"), "東京 京都 都");
        assert_eq!(indexed("東"), "東");
        // Punctuation and spaces end a run; words of other scripts stay whole.
        assert_eq!(indexed("東京。都 市"), "東京 京 都 市");
        assert_eq!(indexed("在Excel中用2026年"), "在 excel 中 中用 用 2026 年 年");
        assert_eq!(indexed("中 state-of-the-art 2nd"), "中 state of the art 2nd");
        // Marks stay on their letter.
        assert_eq!(indexed("ที่นี่"), "ที่นี่ นี่");
        assert_eq!(indexed("か\u{3099}き"), "がき き");
        // Hangul, decomposed too.
        assert_eq!(indexed("학교에서 2년"), "학교 교에 에서 서 2 년 년");
        assert_eq!(indexed("\u{1112}\u{1161}\u{11A8}\u{1100}\u{116D}"), "학교 교");
    }

    #[test]
    fn variation_selectors_are_dropped() {
        assert_eq!(indexed("葛\u{E0100}飾\u{FE00}区"), "葛飾 飾区 区");
        assert_eq!(indexed("か\u{FE00}\u{3099}き"), "がき き");
        assert_eq!(
            indexed("ab\u{FE0F}c 2\u{FE0F}\u{20E3} \u{2764}\u{FE0F}x"),
            "abc 2\u{20E3} x"
        );
        assert_eq!(fold_token("葛\u{E0100}"), "葛");
        assert_eq!(fold_token("A\u{FE0F}é"), "ae");
    }

    /// Each script indexed in pairs, by the ends of its ranges.
    #[test]
    fn every_script_without_spaces_is_indexed_in_pairs() {
        for pair in [
            "ກຂ",
            "ໜໝ", // Lao
            "កខ",
            "ឣឳ",
            "០៩", // Khmer
            "ကခ",
            "ဿ၀",
            "႐႙", // Myanmar
            "ꧠꧧ",
            "ꩠꩯ", // Myanmar extended
            "\u{3400}\u{4DBF}",
            "\u{4E00}\u{9FFF}",
            "\u{20000}\u{2A6DF}", // Han, extensions A, B
            "\u{2A700}\u{2EBE0}",
            "\u{30000}\u{323AF}", // extensions C to H
            "々〇",
            "〡〩",
            "〸〻",
            "ㇰㇿ",
            "ぁヿ",
            "각힣",
        ] {
            assert_eq!(pair.chars().count(), 2, "{pair}");
            let last = pair.chars().next_back().unwrap();
            assert_eq!(indexed(pair), format!("{pair} {last}"), "{pair}");
        }
        // Marks stay on their letter: Khmer, Lao, Myanmar.
        assert_eq!(indexed("ភាសា"), "ភាសា សា");
        assert_eq!(indexed("ມື້ນີ້"), "ມື້ນີ້ ນີ້");
        assert_eq!(indexed("မြန်မာ"), "မြန် န်မာ မာ");
    }

    /// Text goes to FTS5 as it is only where both split it the same way: every character of
    /// the ranges `as_is` names, as FTS5 itself says.
    #[test]
    fn fts5_agrees_on_the_characters_it_gets_as_they_are() {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(&format!(
            "CREATE VIRTUAL TABLE t USING fts5(x, tokenize=\"{TOKENIZE}\"); BEGIN"
        ))
        .unwrap();
        let mut st = c.prepare("INSERT INTO t(rowid, x) VALUES (?1, ?2)").unwrap();
        // Characters both know, past the ranges, are letters, numbers and marks.
        let named = |c: char| (c as u32) < 0x3000 && as_is(c) && !c.is_control();
        for ch in (0..0x3000).filter_map(char::from_u32).filter(|c| named(*c)) {
            st.execute(params![ch as u32, format!("a{ch}zebra")]).unwrap();
        }
        let split: HashSet<u32> = c
            .prepare("SELECT rowid FROM t('zebra')")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .map(|r| r.unwrap())
            .collect();
        // Circled letters: words here and not there, wherever they are.
        let circled = |c: char| matches!(c as u32, 0x24B6..=0x24E9);
        for ch in (0..0x3000).filter_map(char::from_u32) {
            if named(ch) && !circled(ch) {
                assert_eq!(
                    split.contains(&(ch as u32)),
                    !token_char(ch),
                    "U+{:04X}",
                    ch as u32
                );
            }
        }
        assert!(split.len() > 1000);
    }

    /// Every letter with another case: its text gives FTS5 the same words as the folded text
    /// does, which is what a query is ([`crate::query::parse`]).
    #[test]
    fn a_text_and_its_folded_form_give_fts5_the_same_words() {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(&format!(
            "CREATE VIRTUAL TABLE t USING fts5(x, tokenize=\"{TOKENIZE}\");
             CREATE VIRTUAL TABLE words USING fts5vocab(t, instance); BEGIN"
        ))
        .unwrap();
        let cased: Vec<char> = (0..=0x10FFFF)
            .filter_map(char::from_u32)
            .filter(|&c| token_char(c) && !fold_char(c).eq([c]))
            .collect();
        assert!(cased.len() > 1300, "{}", cased.len());
        let mut st = c.prepare("INSERT INTO t(rowid, x) VALUES (?1, ?2)").unwrap();
        for (i, ch) in cased.iter().enumerate() {
            let text = normalize(&format!("a{ch}b {ch}"));
            let folded = normalize(&crate::store::fold_str(&format!("a{ch}b {ch}")));
            st.execute(params![2 * i as i64, index_text(&text)]).unwrap();
            st.execute(params![2 * i as i64 + 1, index_text(&folded)])
                .unwrap();
        }
        let mut words = vec![Vec::new(); 2 * cased.len()];
        let mut st = c
            .prepare("SELECT doc, term FROM words ORDER BY doc, offset")
            .unwrap();
        let mut rows = st.query([]).unwrap();
        while let Some(r) = rows.next().unwrap() {
            words[r.get::<_, i64>(0).unwrap() as usize].push(r.get::<_, String>(1).unwrap());
        }
        let apart: Vec<_> = cased
            .iter()
            .enumerate()
            .filter(|(i, _)| words[2 * i] != words[2 * i + 1])
            .map(|(i, c)| (format!("U+{:04X}", *c as u32), &words[2 * i], &words[2 * i + 1]))
            .collect();
        assert!(apart.is_empty(), "{} of {}: {apart:?}", apart.len(), cased.len());
    }

    /// Exactly what the tokenizer got before there were pairs.
    #[test]
    fn text_without_such_letters_goes_to_the_tokenizer_as_it_is() {
        let text = "State-of-the-art, «résumé» в Москве.\nहिन्दी भाषा";
        assert!(matches!(index_text(text), Cow::Borrowed(t) if t == text));
    }

    #[test]
    fn pairs_go_on_over_a_line_end_and_characters_without_width() {
        assert_eq!(indexed("洗衣\n机"), "洗衣 衣机 机");
        assert_eq!(indexed("洗衣 \r\n  机"), "洗衣 衣机 机");
        assert_eq!(indexed("洗衣\n\n机"), "洗衣 衣 机", "a paragraph's end");
        assert_eq!(indexed("洗衣\n\u{3000}机"), "洗衣 衣 机", "an indented paragraph");
        for c in [
            '\u{200B}', '\u{200C}', '\u{200D}', '\u{2060}', '\u{FEFF}', '\u{AD}',
        ] {
            assert_eq!(indexed(&format!("กา{c}รบ")), "กา าร รบ บ", "{c:?}");
            assert_eq!(indexed(&format!("洗{c}\n{c}衣")), "洗衣 衣", "{c:?}");
        }
        // A Korean line ends between words.
        assert_eq!(indexed("학교\n에서"), "학교 교 에서 서");
        // Words of other scripts end there, as before.
        assert_eq!(indexed("中 in\nside in\u{200B}side"), "中 in side in side");
    }

    #[test]
    fn other_widths_are_indexed_as_ordinary_letters() {
        assert_eq!(
            indexed("ＡＢＣ１２ ﾌﾟﾘﾝﾀｰ ｶﾞ"),
            "abc12 プ プリ リン ンタ ター ー ガ"
        );
        // Only widths: what NFKC would also change stays.
        assert_eq!(indexed("ﬁle x² Ⅳ"), "ﬁle x² Ⅳ");
    }

    #[test]
    fn match_expr_quotes_words_and_ands_them() {
        assert_eq!(match_expr("ab"), None);
        assert_eq!(match_expr("abc").as_deref(), Some("\"abc\" *"));
        assert_eq!(match_expr("abc de").as_deref(), Some("\"abc\" AND \"de\""));
        assert_eq!(
            match_expr("tax return").as_deref(),
            Some("\"tax\" AND \"return\" *")
        );
        assert_eq!(
            match_expr("a \"b\" c*").as_deref(),
            Some("\"a\" AND \"\"\"b\"\"\" AND \"c*\"")
        );
        assert_eq!(match_expr("*** \"\"").as_deref(), None);
        assert_eq!(match_expr("東京").as_deref(), Some("\"東京\""));
        assert_eq!(match_expr("東京都").as_deref(), Some("\"東京 京都\""));
        // A run that ends inside the word ends in the document too.
        assert_eq!(match_expr("東京・大阪").as_deref(), Some("\"東京 京 大阪\""));
        // One letter after a word is a part of its own; alone it is left out until the next
        // makes it a pair, and the word before it isn't a prefix.
        assert_eq!(match_expr("Excel表").as_deref(), Some("\"excel 表\""));
        assert_eq!(match_expr("5月").as_deref(), Some("\"5 月\""));
        assert_eq!(
            match_expr("2026年5月1日").as_deref(),
            Some("\"2026 年 年 5 月 月 1 日\"")
        );
        assert_eq!(match_expr("茶 東京").as_deref(), Some("\"東京\""));
        assert_eq!(match_expr("tax の").as_deref(), Some("\"tax\""));
        assert_eq!(match_expr("東京・大").as_deref(), Some("\"東京 京\""));
        assert_eq!(match_expr("茶 水"), None);
        // After a word, a letter that may still get marks waits for the next one.
        assert_eq!(match_expr("mp35ก").as_deref(), Some("\"mp35\""));
        assert_eq!(match_expr("mp35กิโ").as_deref(), Some("\"mp35 กิ กิโ\" *"));
        assert_eq!(match_expr("5ก บาท").as_deref(), Some("\"5 ก\" AND \"บา าท\" *"));
        // A pair may get more marks as it is typed.
        assert_eq!(match_expr("รถไฟ").as_deref(), Some("\"รถ ถไ ไฟ\" *"));
        assert_eq!(match_expr("茶"), None);
        assert_eq!(match_expr("김치").as_deref(), Some("\"김치\""));
        let many = "w1 w2 w3 w4 w5 w6 w7 w8 w9 w10";
        assert_eq!(match_expr(many).unwrap().matches(" AND ").count(), MAX_WORDS - 1);
    }

    /// All parts are read before the first look at the clock, so their number is bounded.
    #[test]
    fn a_long_query_is_cut_to_its_first_parts() {
        let parts = |q: &str| {
            match_expr(q)
                .unwrap()
                .split_whitespace()
                .filter(|p| *p != "AND")
                .count()
        };
        let han = |n: usize| -> String { (0..n as u32).filter_map(|i| char::from_u32(0x4E00 + i)).collect() };
        // `MAX_PARTS` letters make one pair fewer.
        assert_eq!(parts(&han(MAX_PARTS)), MAX_PARTS - 1);
        assert_eq!(match_expr(&han(1000)), match_expr(&han(MAX_PARTS)));
        assert_eq!(
            match_expr(&format!("{} more", han(MAX_PARTS))),
            match_expr(&han(MAX_PARTS))
        );
        assert_eq!(parts(&["中文"; MAX_WORDS].join(" ")), MAX_WORDS);
        // Words of other scripts joined by punctuation too; the cut one isn't a prefix.
        let long = ["word"; 100].join("-");
        assert_eq!(match_expr(&long).unwrap(), phrase(&["word"; MAX_PARTS].join("-")));
    }

    #[test]
    fn snippets_centre_on_the_first_match() {
        let raw = format!(
            "{MARK_CUT}{} {MARK_START}needle{MARK_END} tail",
            "word ".repeat(40)
        );
        let s = clean_snippet(&raw);
        assert!(s.starts_with('…'), "{s}");
        assert!(s.contains("needle tail"), "{s}");
        assert!(s.chars().count() <= SNIPPET_CHARS + 2, "{s}");
    }

    #[test]
    fn the_snippet_scan_folds_as_fts5_does() {
        assert_eq!(fold_token("RÉSUMÉ"), "resume");
        assert_eq!(fold_token("Straße"), "straße");
        assert_eq!(fold_token("Łódź"), "łodz", "no decomposition, kept (as SQLite)");
        assert_eq!(
            fold_token("Αθήνα"),
            "αθήνα",
            "Greek keeps its accents (as SQLite)"
        );
        assert_eq!(fold_token("e\u{301}te"), "ete");
        let first_match = |doc: &str, words: &[Word]| super::first_match(doc, words, far());
        let words = query_words("Resume docum").unwrap();
        let doc = normalize("Nothing here. Mon résumé et la documentation.");
        let at = first_match(&doc, &words).unwrap();
        assert!(doc[at..].starts_with("résumé"));
        let words = query_words("documentation").unwrap();
        let at = first_match(&doc, &words).unwrap();
        assert!(doc[at..].starts_with("documentation"));
        // A phrase of letters written without spaces.
        let doc = normalize("北京是中华人民共和国的首都");
        let at = first_match(&doc, &query_words("共和国").unwrap()).unwrap();
        assert!(doc[at..].starts_with("共和国"));
        assert_eq!(first_match(&doc, &query_words("上海市").unwrap()), None);
        // Letters kept apart by punctuation aren't the pair the index found.
        let doc = normalize("東、京。それから東京都");
        let at = first_match(&doc, &query_words("東京").unwrap()).unwrap();
        assert!(doc[at..].starts_with("東京都"));
        let doc = normalize("東京都、それから東、京都");
        let at = first_match(&doc, &query_words("東、京都").unwrap()).unwrap();
        assert!(doc[at..].starts_with("東、京都"));
    }

    /// The scan looks at the clock on the way through a long document, not only before it.
    #[test]
    fn the_snippet_scan_stops_at_its_deadline() {
        let doc = format!("{}needle", "a b c d ".repeat(MAX_TEXT / 8));
        let words = query_words("needle").unwrap();
        let start = Instant::now();
        assert!(first_match(&doc, &words, far()).is_some());
        let whole = start.elapsed();
        let start = Instant::now();
        assert_eq!(first_match(&doc, &words, start + whole / 20), None);
        let cut = start.elapsed();
        assert!(cut < whole / 2, "{cut:?} of {whole:?}");
    }

    /// A names index with a content index attached, in its own temporary folder (removed
    /// with it): for what only this connection can see or set.
    struct Attached {
        s: Store,
        dir: std::path::PathBuf,
    }

    impl Attached {
        fn new(test: &str) -> Attached {
            let dir = std::env::temp_dir().join(format!("vesper-content-{test}-{}", std::process::id()));
            fs::create_dir(&dir).unwrap();
            fs::set_permissions(&dir, Permissions::from_mode(0o700)).unwrap();
            let s = Store::open(&dir.join("index.sqlite")).unwrap();
            s.attach_content(&dir.join(FILE_NAME)).unwrap();
            Attached { s, dir }
        }

        fn put(&self, entry: i64, text: &str) -> Result<DocState> {
            self.s.put_text(entry, &Identity::default(), "text", 1, text)
        }

        fn number(&self, sql: &str) -> i64 {
            self.s.conn.query_row(sql, [], |r| r.get(0)).unwrap()
        }

        /// Texts that hold `word`.
        fn with_word(&self, word: &str) -> i64 {
            self.number(&format!(
                "SELECT count(*) FROM content.texts WHERE texts MATCH '{word}'"
            ))
        }
    }

    impl Drop for Attached {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    /// An attached database takes the setting from `main`, so it is off there here.
    #[test]
    fn attaching_turns_secure_delete_on_for_the_content_index() {
        let a = Attached::new("secure");
        let path = a.dir.join(FILE_NAME);
        a.s.detach_content().unwrap();
        a.s.conn.execute_batch("PRAGMA main.secure_delete=OFF").unwrap();
        a.s.attach_content(&path).unwrap();
        assert_eq!(a.number("PRAGMA main.secure_delete"), 0);
        assert_eq!(a.number("PRAGMA content.secure_delete"), 1);
        assert_eq!(
            a.number("SELECT v FROM content.texts_config WHERE k = 'secure-delete'"),
            1
        );
    }

    /// Made again if they are missing, whatever kept them from being made the first time.
    #[test]
    fn a_rekey_with_nothing_to_do_still_follows_the_names() {
        let a = Attached::new("follow");
        let triggers = "SELECT count(*) FROM temp.sqlite_master WHERE name LIKE 'content_note_%'";
        assert_eq!(a.number(triggers), 4);
        a.s.conn
            .execute_batch("DROP TRIGGER temp.content_note_ad; DROP TRIGGER temp.content_note_au")
            .unwrap();
        assert_eq!(a.s.rekey_content().unwrap(), Rekeyed::default());
        assert_eq!(a.number(triggers), 4);
    }

    /// What lets SQLite pass over a schema it can't read is off again afterwards.
    #[test]
    fn an_index_with_an_unreadable_schema_is_detached() {
        let a = Attached::new("unreadable");
        let db = Connection::open(a.dir.join(FILE_NAME)).unwrap();
        db.set_db_config(DbConfig::SQLITE_DBCONFIG_DEFENSIVE, false)
            .unwrap();
        db.execute_batch(
            "PRAGMA writable_schema=ON;
             UPDATE sqlite_master SET sql = 'CREATE TABLE garbage((' WHERE name = 'docs';
             PRAGMA schema_version=999",
        )
        .unwrap();
        drop(db);
        // Until SQLite has met it, it goes by the schema that it knows.
        assert!(a.s.texts_owed().is_err());
        assert!(a.s.conn.execute_batch("DETACH DATABASE content").is_err());
        let defensive = a.s.conn.db_config(DbConfig::SQLITE_DBCONFIG_DEFENSIVE).unwrap();
        a.s.detach_content().unwrap();
        assert!(!a.s.has_content());
        assert_eq!(a.number("PRAGMA writable_schema"), 0);
        let now = a.s.conn.db_config(DbConfig::SQLITE_DBCONFIG_DEFENSIVE).unwrap();
        assert_eq!(now, defensive);
        assert_eq!(
            a.number("SELECT count(*) FROM temp.sqlite_master WHERE name LIKE 'content_note_%'"),
            0
        );
    }

    /// `attach_ours` itself, since `attach_content`'s folder check comes before it.
    #[test]
    fn a_content_index_of_someone_else_is_refused() {
        let a = Attached::new("owner");
        a.s.detach_content().unwrap();
        // SAFETY: geteuid has no preconditions and cannot fail.
        let theirs = if unsafe { libc::geteuid() } == 0 {
            let path = a.dir.join(FILE_NAME);
            std::os::unix::fs::chown(&path, Some(65534), None).unwrap();
            path
        } else {
            // Without root, any file of root's does: it is refused before it is opened.
            "/etc/hosts".into()
        };
        assert!(matches!(a.s.attach_ours(&theirs), Err(Error::UnsafeFolder)));
        assert!(!a.s.has_content());
    }

    /// A disk that fills up while a document is replaced leaves its old text, and leaves
    /// the caller able to start the batch again.
    #[test]
    fn a_full_disk_keeps_the_old_text() {
        let a = Attached::new("full");
        for id in 1..=2 {
            let row =
                "INSERT INTO entries(id, parent, raw, lname, is_dir, size, mtime, gen, ext, kinds, initials)
                VALUES (?1, 99, CAST(?1 AS BLOB), 'f', 0, 0, 0, 0, '', 0, '')";
            a.s.conn.execute(row, [id]).unwrap();
        }
        a.put(1, "the first version").unwrap();
        let pages = a.number("PRAGMA content.page_count");
        a.number(&format!("PRAGMA content.max_page_count={}", pages + 4));
        let long = "second version of it ".repeat(20_000);
        let full = |r: Result<DocState>| {
            matches!(r, Err(Error::Sql(rusqlite::Error::SqliteFailure(e, _)))
                if e.code == ErrorCode::DiskFull)
        };
        assert!(full(a.put(1, &long)));
        assert!(a.s.conn.is_autocommit(), "no transaction left open");
        assert_eq!((a.with_word("first"), a.with_word("second")), (1, 0));
        // In a batch: the error, `rollback` whether or not SQLite already did, and again.
        a.s.begin().unwrap();
        a.put(2, "another document").unwrap();
        assert!(full(a.put(1, &long)));
        let _ = a.s.rollback();
        assert!(a.s.conn.is_autocommit());
        assert_eq!((a.with_word("first"), a.with_word("another")), (1, 0));
        a.number("PRAGMA content.max_page_count=1000000");
        a.s.begin().unwrap();
        a.put(2, "another document").unwrap();
        a.put(1, &long).unwrap();
        a.s.commit().unwrap();
        assert_eq!((a.with_word("first"), a.with_word("second")), (0, 1));
        assert_eq!(a.with_word("another"), 1);
    }

    fn hit(id: i64, tier: u8) -> Hit {
        Hit {
            id,
            path: format!("/r/{id}").into(),
            is_dir: false,
            mtime: 0,
            size: 0,
            tier,
        }
    }

    fn ids(shown: &[Shown]) -> Vec<i64> {
        shown.iter().map(|s| s.hit.id).collect()
    }

    fn names_to(n: usize) -> Vec<Hit> {
        (1..=n as i64).map(|i| hit(i, 0)).collect()
    }

    #[test]
    fn merge_gives_content_five_to_eight_of_twenty_after_names() {
        let names: Vec<Hit> = (1..=20).map(|i| hit(i, 0)).collect();
        let content: Vec<Hit> = (101..=120).map(|i| hit(i, CONTENT_TIER)).collect();
        // Names fill every place: content still gets 5, at the end.
        let m = merge(names.clone(), &content, RESULTS);
        assert_eq!(ids(&m), (1..=15).chain(101..=105).collect::<Vec<_>>());
        // 10 names: content gets 8 (not 10).
        let m = merge(names[..10].to_vec(), &content, RESULTS);
        assert_eq!(ids(&m), (1..=10).chain(101..=108).collect::<Vec<_>>());
        // 3 content results and 20 names: 17 names, 3 content.
        let m = merge(names.clone(), &content[..3], RESULTS);
        assert_eq!(ids(&m), (1..=17).chain(101..=103).collect::<Vec<_>>());
        // No content: all names.
        assert_eq!(
            ids(&merge(names.clone(), &[], RESULTS)),
            (1..=20).collect::<Vec<_>>()
        );
        // Of fewer or more results, the same share.
        let of = |names: usize, total| {
            let shown = merge(names_to(names), &content, total);
            let text = shown.iter().filter(|s| s.text).count();
            (shown.len() - text, text)
        };
        assert_eq!(of(20, 1), (1, 0));
        assert_eq!(of(0, 1), (0, 1));
        assert_eq!(of(20, 4), (3, 1));
        assert_eq!(of(1, 4), (1, 1));
        assert_eq!(of(20, 40), (20, 16));
        assert_eq!(of(40, 40), (30, 10));
        assert_eq!(of(5, 0), (0, 0));
        // Found both ways: once, at its name's place, marked; not a content place.
        let mut both = content[..6].to_vec();
        both.insert(0, hit(2, CONTENT_TIER));
        let m = merge(names[..3].to_vec(), &both, RESULTS);
        assert_eq!(ids(&m), vec![1, 2, 3, 101, 102, 103, 104, 105, 106]);
        assert_eq!(
            m.iter().map(|s| s.text).collect::<Vec<_>>(),
            [false, true, false, true, true, true, true, true, true]
        );
    }
}
