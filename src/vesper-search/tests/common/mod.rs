//! mod.rs
//!
//! A temporary folder for one test, removed when the test ends (even on failure).
//!
//! Author: Kayyleb
//! Created: 2026-12-10
//! License: GPL-3.0-or-later

#![allow(dead_code)]

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::os::fd::BorrowedFd;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::{Duration, Instant};
use vesper_search::live::{Engine, Event, Gate, Notify};
use vesper_search::walk::{Watched, Watcher};

static NEXT: AtomicU32 = AtomicU32::new(0);

pub struct TempDir(pub PathBuf);

impl TempDir {
    pub fn new() -> TempDir {
        let n = NEXT.fetch_add(1, Ordering::SeqCst);
        let p = std::env::temp_dir().join(format!("vesper-search-test-{}-{n}", std::process::id()));
        fs::create_dir(&p).unwrap();
        // Fixed modes, whatever the umask (002 would make folders group-writable, and an
        // index refuses a folder others can write to).
        fs::set_permissions(&p, fs::Permissions::from_mode(0o700)).unwrap();
        // Resolved, so paths match what the crawler sees (macOS: /var is /private/var).
        TempDir(fs::canonicalize(p).unwrap())
    }

    pub fn path(&self, rel: &str) -> PathBuf {
        self.0.join(rel)
    }

    pub fn command(&self) -> Command {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_vesper-search"));
        cmd.current_dir(&self.0)
            .env("HOME", self.path("home"))
            .env("XDG_CONFIG_HOME", self.path("config"))
            .env("XDG_STATE_HOME", self.path("state"))
            .env("XDG_DATA_HOME", self.path("data"))
            .env("XDG_CACHE_HOME", self.path("cache"))
            .env("RUST_LOG", "debug");
        cmd
    }

    /// Bound the competing writer's lifetime even if its lock accidentally blocks.
    pub fn index(&self, db: &Path, root: &Path) -> Output {
        output_with_timeout(self.command().args(["index", "--db"]).arg(db).arg(root))
    }

    /// Sorted paths of the entries directly inside the temp folder.
    pub fn listing(&self) -> Vec<PathBuf> {
        let mut paths: Vec<_> = fs::read_dir(&self.0)
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .collect();
        paths.sort();
        paths
    }

    /// Creates a file (and its folders) with some content.
    pub fn file(&self, rel: &str) -> PathBuf {
        let p = self.path(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(&p, b"x").unwrap();
        p
    }

    pub fn dir(&self, rel: &str) -> PathBuf {
        let p = self.path(rel);
        fs::create_dir_all(&p).unwrap();
        fs::set_permissions(&p, fs::Permissions::from_mode(0o755)).unwrap();
        p
    }
}

/// A short-lived command that should return even while the parent holds a lock. Its
/// output is read only once it exits: a child printing more than a pipe holds (about
/// 64 KiB) would block and be killed as timed out.
pub fn output_with_timeout(cmd: &mut Command) -> Output {
    let mut child = cmd.stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
    let deadline = Instant::now() + Duration::from_secs(10);
    while child.try_wait().unwrap().is_none() {
        if Instant::now() >= deadline {
            let _ = child.kill();
            child.wait().unwrap();
            panic!("timed out waiting for {cmd:?}");
        }
        std::thread::sleep(Duration::from_millis(25));
    }
    child.wait_with_output().unwrap()
}

fn make_writable(p: &Path) {
    if let Ok(m) = fs::symlink_metadata(p) {
        if m.is_dir() {
            let _ = fs::set_permissions(p, fs::Permissions::from_mode(0o700));
            if let Ok(items) = fs::read_dir(p) {
                for i in items.flatten() {
                    make_writable(&i.path());
                }
            }
        }
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        make_writable(&self.0);
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// True when running as root, where permission tests can't work.
pub fn is_root() -> bool {
    // SAFETY: geteuid has no preconditions and cannot fail.
    unsafe { libc::geteuid() == 0 }
}

/// A fresh event source on each engine start. Tests control the events available
/// at the walk's final read independently of the events already queued.
#[derive(Default)]
pub struct FakeNotify {
    pub watched: BTreeSet<i64>,
    pub outcomes: BTreeMap<i64, Watched>,
    pub incoming: Vec<Event>,
}

impl Watcher for FakeNotify {
    fn watch(&mut self, _: BorrowedFd<'_>, id: i64) -> Watched {
        let outcome = self.outcomes.get(&id).copied().unwrap_or(Watched::Yes);
        if outcome == Watched::Yes {
            self.watched.insert(id);
        }
        outcome
    }

    fn unwatch(&mut self, id: i64) {
        self.watched.remove(&id);
    }
}

impl Notify for FakeNotify {
    fn read(&mut self) -> Vec<Event> {
        std::mem::take(&mut self.incoming)
    }
}

pub struct Allow;
impl Gate for Allow {
    fn may_recover(&self) -> bool {
        true
    }
}

pub fn drain<N: Notify>(e: &mut Engine<N>, gate: &dyn Gate) {
    for _ in 0..128 {
        if !e.has_work(gate) {
            return;
        }
        e.step(gate, 16).unwrap();
    }
    panic!("walks failed to finish: {} still queued", e.walks_queued());
}

pub fn changed(dir: i64, name: &[u8]) -> Event {
    Event::Changed {
        dir,
        name: name.to_vec(),
    }
}

pub fn wait_for(description: &str, mut ready: impl FnMut() -> bool) {
    // Far longer than it takes: a reading helper alone may need 10 s to start on a busy computer.
    let deadline = Instant::now() + Duration::from_secs(20);
    while !ready() {
        assert!(Instant::now() < deadline, "timed out waiting for {description}");
        std::thread::sleep(Duration::from_millis(25));
    }
}

/// Waits until a reading helper has read from the file at `path`. It gets the same open file as
/// this program, so its reading moves the position here too.
pub fn wait_until_read(path: &Path) {
    use std::os::unix::fs::MetadataExt;
    let file = fs::metadata(path).unwrap();
    // Linux and macOS have different types for these two.
    #[allow(clippy::unnecessary_cast)]
    let is_it = |fd: i32| {
        // SAFETY: any number may be asked for, and `s` outlives the call.
        unsafe {
            let mut s: libc::stat = std::mem::zeroed();
            libc::fstat(fd, &mut s) == 0 && (s.st_dev as u64, s.st_ino as u64) == (file.dev(), file.ino())
        }
    };
    wait_for("a helper to read the file", || {
        // Another thread has it open: which number it has isn't known here.
        // SAFETY: only asks for the position.
        (0..1024).any(|fd| is_it(fd) && unsafe { libc::lseek(fd, 0, libc::SEEK_CUR) } > 0 && is_it(fd))
    });
}

/// A fixed table for filter tests, independent of the host's shared MIME database.
pub fn filter_table() -> std::sync::Arc<vesper_search::mime::MimeTable> {
    std::sync::Arc::new(vesper_search::mime::MimeTable::parse(
        b"50:application/pdf:*.pdf\n50:image/png:*.png\n50:text/plain:*.txt\n\
          50:application/vnd.oasis.opendocument.presentation:*.odp\n",
        b"",
    ))
}

pub fn crawl_root(store: &vesper_search::store::Store, home: &Path) {
    let rules = vesper_search::rules::Rules::new(vec![home.to_owned()], vec![], false);
    assert_eq!(vesper_search::crawl::crawl(store, &rules).unwrap().errors, 0);
}

pub fn set_mtime(path: &Path, seconds: u64) {
    fs::File::open(path)
        .unwrap()
        .set_modified(std::time::UNIX_EPOCH + Duration::from_secs(seconds))
        .unwrap();
}

#[cfg(test)]
pub fn stored_opens(db: &rusqlite::Connection) -> Vec<(i64, f64, i64)> {
    db.prepare("SELECT id, score, at FROM opens ORDER BY id")
        .unwrap()
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap()
}

/// A side file as SQLite writes it: its header, with something after it.
#[allow(dead_code)]
pub fn sqlite_side_contents(suffix: &str) -> Vec<u8> {
    let big = |numbers: &[u32]| -> Vec<u8> { numbers.iter().flat_map(|n| n.to_be_bytes()).collect() };
    let mut bytes = match suffix {
        // Magic, version, page size, checkpoints, salts, checksum.
        "-wal" => big(&[0x377f0682, 3_007_000, 4096, 0, 1, 2, 3, 4]),
        "-shm" => 3_007_000u32.to_ne_bytes().to_vec(),
        // Magic, records, checksum, pages, sector size, page size.
        "-journal" => {
            let mut b = vec![0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7];
            b.extend(big(&[0, 7, 1, 512, 4096]));
            b
        }
        _ => panic!("unknown side file {suffix}"),
    };
    bytes.extend_from_slice(b"payload");
    if suffix == "-shm" {
        bytes.resize(32768, 0);
    }
    bytes
}
