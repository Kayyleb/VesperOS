//! The index: one SQLite database in WAL mode.
//!
//! Every file and folder is a row in `entries`, stored as a parent id plus its name, so a
//! rename changes one row. An indexed root has parent 0 and its full path as its name.
//! `names` is an FTS5 trigram index over the lowercased names, kept in step by triggers.
//! Each crawl has a generation number: rows it doesn't see keep an older one and are
//! swept when it finishes, so a crawl that is killed midway is simply redone.

use std::collections::HashMap;
use std::ffi::OsString;
use std::fmt;
use std::fs::{self, File, OpenOptions, Permissions};
use std::io::{self, Read};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::Duration;

use rusqlite::{Connection, ErrorCode, OptionalExtension, params};

/// Bumped when the schema changes; an index with another version is rebuilt.
pub const SCHEMA_VERSION: i64 = 2;

/// SQLite's `application_id` for a vesper-search index ("VSR1"), so a file that isn't
/// one is never replaced.
pub const APPLICATION_ID: i32 = 0x5653_5231;

const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS excludes(path BLOB PRIMARY KEY);
CREATE TABLE IF NOT EXISTS entries(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    parent INTEGER NOT NULL,
    raw BLOB NOT NULL,
    lname TEXT NOT NULL,
    is_dir INTEGER NOT NULL,
    size INTEGER NOT NULL,
    mtime INTEGER NOT NULL,
    gen INTEGER NOT NULL,
    UNIQUE(parent, raw));
CREATE INDEX IF NOT EXISTS entries_lname ON entries(lname);
CREATE INDEX IF NOT EXISTS entries_gen ON entries(gen);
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
";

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
}

impl Error {
    /// True when the database can't be used and should be deleted and rebuilt.
    pub fn needs_rebuild(&self) -> bool {
        match self {
            Error::OldSchema => true,
            Error::Sql(rusqlite::Error::SqliteFailure(e, _)) => {
                matches!(e.code, ErrorCode::DatabaseCorrupt | ErrorCode::NotADatabase)
            }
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
                    "the index file exists and is not a vesper-search index; left it alone"
                )
            }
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
}

pub struct Store {
    conn: Connection,
}

/// Lowercased, lossy UTF-8 form of a name, as it is searched.
pub fn fold(raw: &[u8]) -> String {
    String::from_utf8_lossy(raw).to_lowercase()
}

/// User text as one FTS5 phrase: its characters are matched literally, never as syntax.
pub fn phrase(text: &str) -> String {
    format!("\"{}\"", text.replace('"', "\"\""))
}

/// A random number that is never 0 (0 means "no incarnation").
fn random_nonzero() -> i64 {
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
/// it first.
pub fn delete_index(path: &Path) -> io::Result<()> {
    for suffix in ["", "-wal", "-shm", "-journal"] {
        let mut name = path.as_os_str().to_owned();
        name.push(suffix);
        match fs::remove_file(PathBuf::from(name)) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
            _ => {}
        }
    }
    Ok(())
}

/// What a path holds, from the first bytes of its SQLite header.
enum Existing {
    /// No file.
    Nothing,
    /// An empty file: not ours to take over (it may be someone's empty document).
    Empty,
    /// A vesper-search index (our application id).
    Ours,
    /// Anything else: another program's database, a document.
    Other,
}

fn existing(path: &Path) -> io::Result<Existing> {
    let mut file = match File::open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Existing::Nothing),
        Err(e) => return Err(e),
    };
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
    } else if n == header.len()
        && &header[..16] == b"SQLite format 3\0"
        && header[68..72] == APPLICATION_ID.to_be_bytes()
    {
        Existing::Ours
    } else {
        Existing::Other
    })
}

impl Store {
    /// Opens the index at `path`, or creates it if there is no file there. A corrupt
    /// index, or one from another schema version, is deleted and created again empty.
    /// Any other existing file, even an empty one, is never touched: that is an error.
    /// Cleanup a previous run left unfinished (see `checkpoint`) is retried here.
    pub fn open(path: &Path) -> Result<Store> {
        let store = match existing(path)? {
            Existing::Other | Existing::Empty => return Err(Error::NotAnIndex),
            Existing::Nothing => Self::create_file(path)?,
            Existing::Ours => match Self::open_ours(path) {
                Err(e) if e.needs_rebuild() => {
                    delete_index(path)?;
                    Self::create_file(path)?
                }
                other => other?,
            },
        };
        store.checkpoint()?;
        Ok(store)
    }

    pub fn open_in_memory() -> Result<Store> {
        Self::init(Connection::open_in_memory()?)
    }

    /// Creates a new index file. Created 0600 before SQLite opens it (its WAL and
    /// shared-memory files copy the mode), and only if nothing is there (O_EXCL).
    fn create_file(path: &Path) -> Result<Store> {
        OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)?;
        Self::init(Connection::open(path)?)
    }

    fn open_ours(path: &Path) -> Result<Store> {
        fs::set_permissions(path, Permissions::from_mode(0o600))?;
        Self::init(Connection::open(path)?)
    }

    fn init(conn: Connection) -> Result<Store> {
        conn.busy_timeout(Duration::from_secs(5))?;
        // Mark a new index as ours before WAL mode, so the id goes straight into the file's
        // header (in WAL mode it would sit in the -wal file until a checkpoint).
        let id: i32 = conn.query_row("PRAGMA application_id", [], |r| r.get(0))?;
        if id == 0 {
            conn.execute_batch(&format!("PRAGMA application_id = {APPLICATION_ID}"))?;
        }
        // A file that isn't a database fails here, with SQLITE_NOTADB.
        let _mode: String = conn.query_row("PRAGMA journal_mode=WAL", [], |r| r.get(0))?;
        conn.execute_batch("PRAGMA synchronous=NORMAL; PRAGMA secure_delete=ON;")?;
        if let Err(e) = conn.execute_batch(SCHEMA) {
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
        let store = Store { conn };
        match store.meta("schema")? {
            None => {
                // Both in one transaction: an index never exists without its incarnation.
                store.begin()?;
                store.set_meta("schema", SCHEMA_VERSION)?;
                store.set_meta("incarnation", random_nonzero())?;
                store.commit()?;
            }
            Some(SCHEMA_VERSION) => {
                // An index left half-made by an older build gets its incarnation now.
                if store.meta("incarnation")?.unwrap_or(0) == 0 {
                    store.set_meta("incarnation", random_nonzero())?;
                }
            }
            Some(_) => return Err(Error::OldSchema),
        }
        Ok(store)
    }

    fn meta(&self, key: &str) -> Result<Option<i64>> {
        Ok(self
            .conn
            .query_row("SELECT value FROM meta WHERE key = ?1", [key], |r| r.get(0))
            .optional()?)
    }

    fn set_meta(&self, key: &str, value: i64) -> Result<()> {
        self.conn.execute(
            "INSERT INTO meta(key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![key, value],
        )?;
        Ok(())
    }

    /// Starts a write transaction; writes in one are much faster than one at a time.
    pub fn begin(&self) -> Result<()> {
        self.conn.execute_batch("BEGIN IMMEDIATE")?;
        Ok(())
    }

    pub fn commit(&self) -> Result<()> {
        self.conn.execute_batch("COMMIT")?;
        Ok(())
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
        self.upsert_row(0, raw, &fold(name), true, 0, 0, generation)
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
        self.upsert_row(parent, raw, &fold(raw), is_dir, size, mtime, generation)
    }

    #[allow(clippy::too_many_arguments)]
    fn upsert_row(
        &self,
        parent: i64,
        raw: &[u8],
        lname: &str,
        is_dir: bool,
        size: i64,
        mtime: i64,
        generation: i64,
    ) -> Result<i64> {
        let mut st = self.conn.prepare_cached(
            "INSERT INTO entries(parent, raw, lname, is_dir, size, mtime, gen)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
             ON CONFLICT(parent, raw) DO UPDATE SET
                 is_dir = excluded.is_dir, size = excluded.size,
                 mtime = excluded.mtime, gen = excluded.gen
             RETURNING id",
        )?;
        Ok(st.query_row(
            params![parent, raw, lname, is_dir, size, mtime, generation],
            |r| r.get(0),
        )?)
    }

    /// Deletes every entry an earlier crawl saw and the crawl `generation` did not.
    /// Returns how many were deleted. Their bytes leave the WAL at the next checkpoint.
    pub fn sweep(&self, generation: i64) -> Result<usize> {
        Ok(self
            .conn
            .execute("DELETE FROM entries WHERE gen < ?1", [generation])?)
    }

    /// Moves everything from the WAL into the database and empties the WAL, so deleted
    /// rows leave no copy there (secure_delete has zeroed them in the database, and
    /// FTS5's secure-delete removed their terms). Returns false if a reader kept it
    /// from finishing after a few tries; `open` tries again next time.
    pub fn checkpoint(&self) -> Result<bool> {
        // No busy waiting inside each try (it would wait the whole 5-second timeout for
        // a reader); a few short tries instead, about 0.6 s in all.
        self.conn.busy_timeout(Duration::ZERO)?;
        let mut done = false;
        for attempt in 0..5 {
            let busy: i64 = self
                .conn
                .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| r.get(0))?;
            if busy == 0 {
                done = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(20 << attempt));
        }
        self.conn.busy_timeout(Duration::from_secs(5))?;
        Ok(done)
    }

    /// A random number chosen when this index was created. Ids handed out by one index
    /// are never valid in another (step 2 puts it in the runner's match ids).
    pub fn incarnation(&self) -> Result<i64> {
        Ok(self.meta("incarnation")?.unwrap_or(0))
    }

    pub fn entry_count(&self) -> Result<i64> {
        Ok(self
            .conn
            .query_row("SELECT count(*) FROM entries WHERE parent != 0", [], |r| r.get(0))?)
    }

    /// The indexed root folders.
    pub fn roots(&self) -> Result<Vec<PathBuf>> {
        let mut st = self
            .conn
            .prepare("SELECT raw FROM entries WHERE parent = 0 ORDER BY id")?;
        let rows = st.query_map([], |r| r.get::<_, Vec<u8>>(0))?;
        Ok(rows
            .map(|r| r.map(|b| PathBuf::from(OsString::from_vec(b))))
            .collect::<rusqlite::Result<_>>()?)
    }

    /// Replaces the exclusion list in one step: all of the new list or none of it.
    pub fn set_excludes(&self, paths: &[PathBuf]) -> Result<()> {
        self.conn.execute_batch("SAVEPOINT set_excludes")?;
        let result = (|| -> Result<()> {
            self.conn.execute("DELETE FROM excludes", [])?;
            for p in paths {
                self.conn.execute(
                    "INSERT OR IGNORE INTO excludes(path) VALUES (?1)",
                    [p.as_os_str().as_bytes()],
                )?;
            }
            Ok(())
        })();
        match result {
            Ok(()) => self.conn.execute_batch("RELEASE set_excludes")?,
            Err(_) => self
                .conn
                .execute_batch("ROLLBACK TO set_excludes; RELEASE set_excludes")?,
        }
        result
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

    fn candidates(&self, sql: &str, params: impl rusqlite::Params) -> Result<Vec<Candidate>> {
        let mut st = self.conn.prepare_cached(sql)?;
        let rows = st.query_map(params, |r| {
            Ok(Candidate {
                id: r.get(0)?,
                lname: r.get(1)?,
                is_dir: r.get(2)?,
                mtime: r.get(3)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Entries whose lowercased name starts with `prefix`, newest first.
    pub fn prefix(&self, prefix: &str, limit: i64, offset: i64) -> Result<Vec<Candidate>> {
        // U+10FFFF sorts after every character that can follow the prefix.
        let upper = format!("{prefix}\u{10FFFF}");
        self.candidates(
            "SELECT id, lname, is_dir, mtime FROM entries
             WHERE lname >= ?1 AND lname < ?2 AND parent != 0
             ORDER BY mtime DESC LIMIT ?3 OFFSET ?4",
            params![prefix, upper, limit, offset],
        )
    }

    /// Entries whose lowercased name contains `text` (3 characters or more), newest
    /// first, so a common query keeps the most recent matches.
    pub fn substring(&self, text: &str, limit: i64, offset: i64) -> Result<Vec<Candidate>> {
        self.candidates(
            "SELECT e.id, e.lname, e.is_dir, e.mtime FROM names JOIN entries e ON e.id = names.rowid
             WHERE names MATCH ?1 AND e.parent != 0 ORDER BY e.mtime DESC LIMIT ?2 OFFSET ?3",
            params![phrase(text), limit, offset],
        )
    }

    /// Entries whose name contains any of the trigrams, those sharing more first.
    pub fn any_trigram(&self, grams: &[String], limit: i64) -> Result<Vec<Candidate>> {
        if grams.is_empty() {
            return Ok(Vec::new());
        }
        let expr = grams.iter().map(|g| phrase(g)).collect::<Vec<_>>().join(" OR ");
        self.candidates(
            "SELECT e.id, e.lname, e.is_dir, e.mtime FROM names JOIN entries e ON e.id = names.rowid
             WHERE names MATCH ?1 AND e.parent != 0 ORDER BY names.rank LIMIT ?2",
            params![expr, limit],
        )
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
}
