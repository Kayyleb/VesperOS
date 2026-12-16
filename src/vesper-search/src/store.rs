//! The index: one SQLite database in WAL mode.
//!
//! Every file and folder is a row in `entries`, stored as a parent id plus its name, so a
//! rename changes one row. An indexed root has parent 0 and its full path as its name.
//! `names` is an FTS5 trigram index over the lowercased names, kept in step by triggers.
//! Each crawl has a generation number: rows it doesn't see keep an older one and are
//! swept when it finishes, so a crawl that is killed midway is simply redone.

use std::cell::Cell;
use std::collections::HashMap;
use std::ffi::OsString;
use std::fmt;
use std::fs::{self, File, OpenOptions, Permissions};
use std::io::{self, Read};
use std::os::fd::AsRawFd;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::Duration;

use rusqlite::{Connection, ErrorCode, OpenFlags, OptionalExtension, params};

/// Bumped when the schema changes; an index with another version is rebuilt.
pub const SCHEMA_VERSION: i64 = 5;

/// The files SQLite keeps beside a database, by suffix.
pub const SIDE_FILES: [&str; 3] = ["-wal", "-shm", "-journal"];

/// SQLite's `application_id` for a vesper-search index ("VSR1"), so a file that isn't
/// one is never replaced.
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
    UNIQUE(parent, raw));
CREATE TABLE IF NOT EXISTS dirty(id INTEGER PRIMARY KEY);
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
}

pub struct Store {
    conn: Connection,
    /// Rows were deleted since `take_deleted` was last called.
    deleted: Cell<bool>,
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

/// Lowercased, lossy UTF-8 form of a name, as it is searched.
pub fn fold(raw: &[u8]) -> String {
    String::from_utf8_lossy(raw).to_lowercase()
}

/// User text as one FTS5 phrase: its characters are matched literally, never as syntax.
pub fn phrase(text: &str) -> String {
    format!("\"{}\"", text.replace('"', "\"\""))
}

/// The schema version stored in an index, if it has one yet.
fn stored_schema(conn: &Connection) -> Result<Option<i64>> {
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
/// it first. Only a vesper-search index is deleted (anything else: `NotAnIndex`), and
/// its side files go first, so an interrupted delete can be finished by calling this
/// again. With no index there, nothing is touched.
pub fn delete_index(path: &Path) -> Result<()> {
    let path = follow_link(path)?;
    match existing(&path)? {
        Existing::Nothing => return Ok(()),
        Existing::Empty | Existing::Other => return Err(Error::NotAnIndex),
        Existing::Ours => {}
    }
    check_folder(path.parent().ok_or(Error::NotAnIndex)?)?;
    check_owner(&path)?;
    for suffix in SIDE_FILES.iter().chain(&[""]) {
        match fs::remove_file(with_suffix(&path, suffix)) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e.into()),
            _ => {}
        }
    }
    Ok(())
}

/// With no index at `path`, removes side files left beside it (from an index deleted
/// by hand while in use): a stale WAL must never join a new index. Call with the
/// writer lock held. Nothing is touched if the index is there.
pub fn remove_orphan_side_files(path: &Path) -> Result<()> {
    let path = follow_link(path)?;
    let Some(dir) = path.parent() else {
        return Err(Error::NotAnIndex);
    };
    check_folder(dir)?;
    if !matches!(existing(&path)?, Existing::Nothing) {
        return Ok(());
    }
    for suffix in SIDE_FILES {
        let side = with_suffix(&path, suffix);
        match fs::symlink_metadata(&side) {
            Ok(m) if m.is_file() && looks_like_sqlite(&side, suffix) => {
                check_owner(&side)?;
                match fs::remove_file(&side) {
                    Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e.into()),
                    _ => {}
                }
            }
            // Anything else under that name isn't SQLite's: leave it, and creating the
            // index will refuse.
            _ => {}
        }
    }
    Ok(())
}

/// Whether a side file holds what SQLite writes there (or nothing), so a file of the
/// user's that happens to share the name is never removed.
fn looks_like_sqlite(side: &Path, suffix: &str) -> bool {
    use std::io::Read;
    let mut head = [0u8; 8];
    let Ok(mut f) = File::open(side) else {
        return false;
    };
    let mut n = 0;
    while n < head.len() {
        match f.read(&mut head[n..]) {
            Ok(0) => break,
            Ok(k) => n += k,
            Err(_) => return false,
        }
    }
    if n == 0 {
        return true;
    }
    match suffix {
        "-wal" => {
            n >= 4
                && matches!(
                    u32::from_be_bytes([head[0], head[1], head[2], head[3]]),
                    0x377f_0682 | 0x377f_0683
                )
        }
        // The WAL index header starts with its version, in the machine's byte order.
        "-shm" => n >= 4 && u32::from_ne_bytes([head[0], head[1], head[2], head[3]]) == 3_007_000,
        "-journal" => n == 8 && head == [0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7],
        _ => false,
    }
}

/// Takes the writer lock for the index at `path`: an exclusive `flock` on its folder,
/// held until the returned handle is dropped. The daemon and the `index` command take
/// it, so only one process writes an index. `InUse` if another holds it.
pub fn lock_writer(path: &Path) -> Result<File> {
    // The folder of the file SQLite will open (a link at `path` followed once, as in
    // `open`), so two paths to one index take one lock.
    let path = follow_link(path)?;
    let dir = path.parent().ok_or(Error::NotAnIndex)?;
    let folder = File::open(dir)?;
    // SAFETY: a plain flock on a descriptor we own.
    if unsafe { libc::flock(folder.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        let e = io::Error::last_os_error();
        return Err(if e.kind() == io::ErrorKind::WouldBlock {
            Error::InUse
        } else {
            e.into()
        });
    }
    Ok(folder)
}

fn with_suffix(path: &Path, suffix: &str) -> PathBuf {
    let mut name = path.as_os_str().to_owned();
    name.push(suffix);
    PathBuf::from(name)
}

/// SQLite opens exactly this file: no URI parsing (a name starting with "file:" is a
/// name), and never creating one.
fn open_flags(read_only: bool) -> OpenFlags {
    let mode = if read_only {
        OpenFlags::SQLITE_OPEN_READ_ONLY
    } else {
        OpenFlags::SQLITE_OPEN_READ_WRITE
    };
    mode | OpenFlags::SQLITE_OPEN_NO_MUTEX
}

/// Removes `.NAME.new-<16 hex digits>` files (and their side files) that a create
/// killed midway left beside the index. The name has a random part only this code
/// makes; such a file is a database nothing else can know the name of.
fn remove_stale_staging(path: &Path) {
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
fn check_folder(dir: &Path) -> Result<()> {
    let m = fs::metadata(dir)?;
    let owner_ok = m.uid() == euid() || m.uid() == 0;
    let mode = m.mode();
    let shared = mode & 0o022 != 0 && mode & 0o1000 == 0;
    if !owner_ok || shared {
        return Err(Error::UnsafeFolder);
    }
    Ok(())
}

/// The index file must be the user's own.
fn check_owner(path: &Path) -> Result<()> {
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

/// What `move_row` did.
pub struct Moved {
    /// Folders deleted (the name's old occupant's), to unwatch.
    pub gone: Vec<i64>,
    /// Whether a row was deleted: the name's old occupant, or the moving file's own.
    pub replaced: bool,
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
        let path = follow_link(path)?;
        let dir = path.parent().ok_or(Error::NotAnIndex)?;
        check_folder(dir)?;
        remove_stale_staging(&path);
        let store = match existing(&path)? {
            Existing::Other | Existing::Empty => return Err(Error::NotAnIndex),
            Existing::Nothing => Self::create(&path)?,
            Existing::Ours => match Self::open_ours(&path) {
                Err(e) if e.needs_rebuild() => {
                    delete_index(&path)?;
                    Self::create(&path)?
                }
                other => other?,
            },
        };
        store.checkpoint()?;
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
        match existing(&path)? {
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
            conn,
            deleted: Cell::new(false),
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
            conn,
            deleted: Cell::new(false),
        })
    }

    pub fn open_in_memory() -> Result<Store> {
        Self::init(Connection::open_in_memory()?)
    }

    /// Creates a new index at `path` without ever replacing a file: it is built under a
    /// random name in the same folder, then given its real name with a hard link, which
    /// fails if anything appeared there meanwhile. A crash leaves at most a stray
    /// `.NAME.new-*` file, never an empty or half-made index at `path`. Leftover side
    /// files at `path` (someone else's, or ours from an interrupted delete) are refused.
    fn create(path: &Path) -> Result<Store> {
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
            .and_then(Self::init)
            // Closing the only connection empties the WAL into the file.
            .map(drop)
            .and_then(|()| fs::hard_link(&tmp, path).map_err(Error::from));
        for suffix in [""].iter().chain(&SIDE_FILES) {
            let _ = fs::remove_file(with_suffix(&tmp, suffix));
        }
        match built {
            Ok(()) => Self::open_ours(path),
            // Another process created it first: use it only if it is an index.
            Err(Error::Io(e)) if e.kind() == io::ErrorKind::AlreadyExists => match existing(path)? {
                Existing::Ours => Self::open_ours(path),
                _ => Err(Error::NotAnIndex),
            },
            Err(e) => Err(e),
        }
    }

    fn open_ours(path: &Path) -> Result<Store> {
        check_owner(path)?;
        fs::set_permissions(path, Permissions::from_mode(0o600))?;
        Self::init(Connection::open_with_flags(path, open_flags(false))?)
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
        // Check the version before running this version's SQL on an older index.
        let schema = stored_schema(&conn)?;
        if schema.is_some_and(|v| v != SCHEMA_VERSION) {
            return Err(Error::OldSchema);
        }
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
        let store = Store {
            conn,
            deleted: Cell::new(false),
        };
        match schema {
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

    /// Replaces what is indexed in one step: roots, exclusions and hidden files, all of
    /// the new policy or none of it. Searches use these at once, before a crawl catches
    /// up (a dropped root's files stop showing immediately).
    pub fn set_policy(&self, roots: &[PathBuf], excludes: &[PathBuf], hidden: bool) -> Result<()> {
        self.conn.execute_batch("SAVEPOINT set_policy")?;
        let result = (|| -> Result<()> {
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
        })();
        match result {
            Ok(()) => self.conn.execute_batch("RELEASE set_policy")?,
            Err(_) => self
                .conn
                .execute_batch("ROLLBACK TO set_policy; RELEASE set_policy")?,
        }
        result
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

    pub fn rollback(&self) -> Result<()> {
        self.conn.execute_batch("ROLLBACK")?;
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
        let n = self
            .conn
            .execute("DELETE FROM entries WHERE gen < ?1", [generation])?;
        self.note_deleted(n);
        Ok(n)
    }

    fn note_deleted(&self, rows: usize) {
        if rows > 0 {
            self.deleted.set(true);
        }
    }

    /// Whether rows were deleted since the last call: their names stay in the WAL until
    /// a checkpoint, so the caller owes one once the deletion is committed.
    pub fn take_deleted(&self) -> bool {
        self.deleted.replace(false)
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
                size: r.get(4)?,
            })
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Entries whose lowercased name starts with `prefix`, newest first.
    pub fn prefix(&self, prefix: &str, limit: i64, offset: i64) -> Result<Vec<Candidate>> {
        // U+10FFFF sorts after every character that can follow the prefix.
        let upper = format!("{prefix}\u{10FFFF}");
        self.candidates(
            "SELECT id, lname, is_dir, mtime, size FROM entries
             WHERE lname >= ?1 AND lname < ?2 AND parent != 0
             ORDER BY mtime DESC LIMIT ?3 OFFSET ?4",
            params![prefix, upper, limit, offset],
        )
    }

    /// Entries whose lowercased name contains `text` (3 characters or more), newest
    /// first, so a common query keeps the most recent matches.
    pub fn substring(&self, text: &str, limit: i64, offset: i64) -> Result<Vec<Candidate>> {
        self.candidates(
            "SELECT e.id, e.lname, e.is_dir, e.mtime, e.size FROM names JOIN entries e ON e.id = names.rowid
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
            "SELECT e.id, e.lname, e.is_dir, e.mtime, e.size FROM names JOIN entries e ON e.id = names.rowid
             WHERE names MATCH ?1 AND e.parent != 0 ORDER BY names.rank LIMIT ?2",
            params![expr, limit],
        )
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
        let Some((mut id, root)) = best else {
            return Ok(None);
        };
        for part in path.strip_prefix(&root).unwrap_or(Path::new("")).components() {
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
                self.conn
                    .prepare_cached(
                        "UPDATE entries SET size = ?2, mtime = ?3, gen = ?4, ino = ?5, dev = ?6 WHERE id = ?1",
                    )?
                    .execute(params![old.id, st.size, st.mtime, generation, st.ino as i64, st.dev as i64])?;
                out.id = old.id;
                return Ok(out);
            }
            out.gone_dirs = self.delete_subtree(old.id)?;
        }
        out.id = self
            .conn
            .prepare_cached(
                "INSERT INTO entries(parent, raw, lname, is_dir, size, mtime, gen, ino, dev)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9) RETURNING id",
            )?
            .query_row(
                params![
                    parent,
                    raw,
                    fold(raw),
                    st.is_dir,
                    st.size,
                    st.mtime,
                    generation,
                    st.ino as i64,
                    st.dev as i64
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
                    self.conn
                        .prepare_cached(
                            "UPDATE entries SET (size, mtime, ino, dev, gen) =
                             (SELECT size, mtime, ino, dev, ?3 FROM entries WHERE id = ?2)
                             WHERE id = ?1",
                        )?
                        .execute(params![old.id, moving.id, generation])?;
                    self.delete_subtree(moving.id)?;
                    return Ok(Moved { gone, replaced });
                }
                gone = self.delete_subtree(old.id)?;
            }
        }
        self.conn
            .prepare_cached("UPDATE entries SET parent = ?2, raw = ?3, lname = ?4, gen = ?5 WHERE id = ?1")?
            .execute(params![id, parent, raw, fold(raw), generation])?;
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
