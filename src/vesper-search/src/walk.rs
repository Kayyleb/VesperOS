//! walk.rs
//!
//! Walking folders into the index, a batch at a time.
//!
//! A walk keeps a stack of folder ids, not paths or handles. Each folder's path is read
//! from the index when its turn comes, so a folder renamed meanwhile is read at its new
//! place, and one deleted meanwhile is skipped. It is opened from `/` down, one `openat`
//! per name with `O_NOFOLLOW`, so a folder swapped for a link can't lead the walk into
//! another tree, and its inode is checked against the row. The watch is added through
//! the same handle before the folder is read, so nothing created in between is missed.
//! No handle is held from one folder to the next, so a deep tree can't run out of them.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

use std::ffi::{CStr, CString, OsStr};
use std::io;
use std::os::fd::{AsFd, AsRawFd, BorrowedFd, FromRawFd, IntoRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::path::{Component, Path, PathBuf};

use crate::rules::Rules;
use crate::store::{Result, Stat, Store};

/// What adding a watch did.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Watched {
    Yes,
    /// No watch (the kernel's limit, say): the folder is listed as not watched.
    No,
    /// The folder is already watched for another row: the same folder reached by
    /// another path (a bind mount). It is indexed once, under the first path.
    Alias,
}

/// Where the walk adds and drops watches: inotify in the daemon, nothing for a one-off
/// crawl.
pub trait Watcher {
    fn watch(&mut self, dir: BorrowedFd<'_>, id: i64) -> Watched;
    fn unwatch(&mut self, id: i64);
}

/// For walks that don't watch (the `index` command, and macOS).
pub struct NoWatch;

impl Watcher for NoWatch {
    fn watch(&mut self, _: BorrowedFd<'_>, _: i64) -> Watched {
        Watched::Yes
    }
    fn unwatch(&mut self, _: i64) {}
}

/// Opens the folder at the absolute `path` from `/` down, never following a link.
pub fn open_dir(path: &Path) -> io::Result<OwnedFd> {
    // Only plain names: "." and ".." (which `components` would partly hide) are refused.
    if path
        .as_os_str()
        .as_bytes()
        .split(|&b| b == b'/')
        .any(|part| part == b"." || part == b"..")
    {
        return Err(io::Error::from(io::ErrorKind::InvalidInput));
    }
    let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC;
    let mut fd = open_at(libc::AT_FDCWD, Path::new("/").as_os_str().as_bytes(), flags)?;
    for part in path.components() {
        match part {
            Component::RootDir => {}
            Component::Normal(name) => {
                fd = open_at(fd.as_raw_fd(), name.as_bytes(), flags | libc::O_NOFOLLOW)?;
            }
            _ => return Err(io::Error::from(io::ErrorKind::InvalidInput)),
        }
    }
    Ok(fd)
}

/// `openat`, with `flags` as they are.
pub(crate) fn open_at(dir: libc::c_int, name: &[u8], flags: libc::c_int) -> io::Result<OwnedFd> {
    let name = CString::new(name).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
    // SAFETY: `name` is a valid C string; openat returns a new descriptor or -1.
    let fd = unsafe { libc::openat(dir, name.as_ptr(), flags) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: fd is a descriptor we just opened and own.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

/// `fstatat` without following a link: `name` in the folder `dir`, or `dir` itself
/// when `name` is empty.
// The field types differ between platforms; on 64-bit Linux and macOS they already match.
#[allow(clippy::unnecessary_cast, clippy::useless_conversion)]
pub fn stat_at(dir: BorrowedFd<'_>, name: &[u8]) -> io::Result<Stat> {
    let mut st = std::mem::MaybeUninit::<libc::stat>::uninit();
    let rc = if name.is_empty() {
        // SAFETY: st is valid for writes; fstat fills it on success.
        unsafe { libc::fstat(dir.as_raw_fd(), st.as_mut_ptr()) }
    } else {
        let name = CString::new(name).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
        // SAFETY: as above, with a valid C string.
        unsafe {
            libc::fstatat(
                dir.as_raw_fd(),
                name.as_ptr(),
                st.as_mut_ptr(),
                libc::AT_SYMLINK_NOFOLLOW,
            )
        }
    };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: the call succeeded, so st is initialized.
    let st = unsafe { st.assume_init() };
    Ok(Stat {
        dev: st.st_dev as u64,
        is_dir: st.st_mode & libc::S_IFMT == libc::S_IFDIR,
        size: i64::try_from(st.st_size).unwrap_or(i64::MAX),
        mtime: st.st_mtime as i64,
        ino: st.st_ino as u64,
    })
}

/// The entries of an open folder, read from its handle (`fdopendir`), without "." and
/// "..".
pub struct DirReader {
    dir: std::ptr::NonNull<libc::DIR>,
}

impl DirReader {
    pub fn new(fd: OwnedFd) -> io::Result<DirReader> {
        let raw = fd.into_raw_fd();
        // SAFETY: fdopendir takes ownership of raw on success.
        let dir = unsafe { libc::fdopendir(raw) };
        match std::ptr::NonNull::new(dir) {
            Some(dir) => Ok(DirReader { dir }),
            None => {
                let e = io::Error::last_os_error();
                // SAFETY: on failure the descriptor is still ours to close.
                unsafe { libc::close(raw) };
                Err(e)
            }
        }
    }

    /// The folder's own handle, for `stat_at`.
    pub fn fd(&self) -> BorrowedFd<'_> {
        // SAFETY: dirfd returns the descriptor the DIR owns; it lives as long as self.
        unsafe { BorrowedFd::borrow_raw(libc::dirfd(self.dir.as_ptr())) }
    }
}

impl Iterator for DirReader {
    type Item = io::Result<Vec<u8>>;

    fn next(&mut self) -> Option<Self::Item> {
        loop {
            // readdir reports an error only through errno, so clear it first.
            #[cfg(target_os = "linux")]
            // SAFETY: __errno_location returns this thread's errno.
            unsafe {
                *libc::__errno_location() = 0
            };
            #[cfg(target_os = "macos")]
            // SAFETY: __error returns this thread's errno.
            unsafe {
                *libc::__error() = 0
            };
            // SAFETY: self.dir is an open DIR; the entry is valid until the next call.
            let entry = unsafe { libc::readdir(self.dir.as_ptr()) };
            if entry.is_null() {
                let e = io::Error::last_os_error();
                return (e.raw_os_error() != Some(0)).then_some(Err(e));
            }
            // SAFETY: d_name is a NUL-terminated name inside the entry.
            let name = unsafe { CStr::from_ptr((*entry).d_name.as_ptr()) }.to_bytes();
            if name != b"." && name != b".." {
                return Some(Ok(name.to_vec()));
            }
        }
    }
}

impl Drop for DirReader {
    fn drop(&mut self) {
        // SAFETY: the DIR is open and closed only here.
        unsafe { libc::closedir(self.dir.as_ptr()) };
    }
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct WalkStats {
    /// Entries added or refreshed.
    pub entries: u64,
    /// Folders or entries that couldn't be read (skipped; their old rows are swept).
    pub errors: u64,
    /// Folders that got no watch.
    pub unwatched: Vec<i64>,
    /// Folders that vanished or changed between being listed and being opened: the
    /// caller checks them again (a hint), since what is there now is unknown.
    pub lost: Vec<i64>,
    /// A folder's listing or an entry's `lstat` failed partway: what the walk saw is
    /// incomplete, so it must not sweep (that would delete rows it merely missed) and
    /// its scope stays dirty.
    pub incomplete: bool,
}

struct Reading {
    id: i64,
    path: PathBuf,
    items: DirReader,
}

/// A walk of the folder `scope` and everything below it.
pub struct Walk {
    pub scope: i64,
    /// The generation when the walk started: its sweep deletes rows older than this.
    /// 0 until it starts (the engine takes a new one at its first step, so a row
    /// written while the walk waited in its queue is not mistaken for one it saw).
    pub generation: i64,
    stack: Vec<i64>,
    current: Option<Reading>,
    pub stats: WalkStats,
}

impl Walk {
    pub fn new(scope: i64, generation: i64) -> Walk {
        Walk {
            scope,
            generation,
            stack: vec![scope],
            current: None,
            stats: WalkStats::default(),
        }
    }

    /// Adds a folder to read (one moved into the scope while the walk runs).
    pub fn push(&mut self, id: i64) {
        self.stack.push(id);
    }

    /// The folder being read, if one is open.
    pub fn current(&self) -> Option<i64> {
        self.current.as_ref().map(|r| r.id)
    }

    /// The current folder's path changed (it, or a folder above it, was renamed).
    pub fn set_current_path(&mut self, path: PathBuf) {
        if let Some(r) = self.current.as_mut() {
            r.path = path;
        }
    }

    /// Stops reading the current folder (its row was deleted meanwhile).
    pub fn drop_current(&mut self) {
        self.current = None;
    }

    pub fn is_done(&self) -> bool {
        self.current.is_none() && self.stack.is_empty()
    }

    /// Reads up to `budget` entries (and the folders they need opened), writing them
    /// at generation `generation`. Run it inside a transaction.
    pub fn step(
        &mut self,
        store: &Store,
        rules: &Rules,
        watcher: &mut dyn Watcher,
        generation: i64,
        mut budget: usize,
    ) -> Result<()> {
        while budget > 0 {
            let Some(reading) = self.current.as_mut() else {
                let Some(id) = self.stack.pop() else {
                    return Ok(());
                };
                self.current = self.open(store, rules, watcher, generation, id)?;
                continue;
            };
            let Some(item) = reading.items.next() else {
                self.current = None;
                continue;
            };
            budget -= 1;
            let Ok(item) = item else {
                // A failing listing would fail again: stop reading this folder.
                self.stats.errors += 1;
                self.stats.incomplete = true;
                self.current = None;
                continue;
            };
            let name = item;
            if rules.skips_name(&name) {
                continue;
            }
            let path = reading.path.join(OsStr::from_bytes(&name));
            // A root inside another root is walked once, as its own root.
            if rules.excludes(&path) || rules.is_root(&path) {
                continue;
            }
            // lstat, relative to the folder's own handle: a link is an entry, not a
            // folder to walk into.
            let st = match stat_at(reading.items.fd(), &name) {
                Ok(st) => st,
                // Deleted since it was listed: nothing to add.
                Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
                Err(_) => {
                    self.stats.errors += 1;
                    self.stats.incomplete = true;
                    continue;
                }
            };
            let put = store.put(reading.id, &name, &st, generation)?;
            for d in &put.gone_dirs {
                watcher.unwatch(*d);
            }
            self.stats.entries += 1;
            if st.is_dir {
                self.stack.push(put.id);
            }
        }
        Ok(())
    }

    /// Opens folder `id` for reading, after the checks above. None when it is skipped.
    fn open(
        &mut self,
        store: &Store,
        rules: &Rules,
        watcher: &mut dyn Watcher,
        generation: i64,
        id: i64,
    ) -> Result<Option<Reading>> {
        let Some(row) = store.row(id)? else {
            return Ok(None); // deleted meanwhile
        };
        let Some(path) = store.path_of(id, &mut Default::default())? else {
            return Ok(None);
        };
        let allowed = if row.parent == 0 {
            !rules.excludes(&path)
        } else {
            rules.allows(&path) && !rules.is_root(&path)
        };
        if !allowed {
            // Moved somewhere excluded or hidden while waiting its turn.
            for d in store.delete_subtree(id)? {
                watcher.unwatch(d);
            }
            return Ok(None);
        }
        let fd = match open_dir(&path) {
            Ok(fd) => fd,
            // Unreadable: skipped. A root, though, counts as lost (below) and is tried
            // again later: access may come back with no event to say so.
            Err(e) if matches!(e.raw_os_error(), Some(libc::EACCES | libc::EPERM)) && row.parent != 0 => {
                self.stats.errors += 1;
                return Ok(None);
            }
            Err(_) => {
                self.stats.lost.push(id);
                return Ok(None);
            }
        };
        let st = stat_at(fd.as_fd(), b"")?;
        // The inode alone: the device number of the same filesystem can change at boot.
        if row.ino != st.ino {
            if row.ino != 0 && row.parent != 0 {
                // Another folder now has this name: what is there is checked again.
                self.stats.lost.push(id);
                return Ok(None);
            }
            if row.parent == 0 {
                // Another folder at a root's path (replaced while no one watched), or one
                // never recorded: what is below may not be this folder's, so its rows and
                // ids go (none, for a root not walked before).
                for d in store.delete_children(id)? {
                    watcher.unwatch(d);
                }
            }
        }
        if (row.ino, row.dev) != (st.ino, st.dev) {
            store.set_ino(id, st.dev, st.ino)?;
        }
        match watcher.watch(fd.as_fd(), id) {
            Watched::Yes => {}
            Watched::No => self.stats.unwatched.push(id),
            Watched::Alias => return Ok(None),
        }
        if row.parent != 0 {
            // Refresh the folder's own row (its mtime) at this generation.
            store.put(
                row.parent,
                path.file_name().map_or(&[][..], |n| n.as_bytes()),
                &st,
                generation,
            )?;
        }
        let items = match DirReader::new(fd) {
            Ok(items) => items,
            Err(_) => {
                self.stats.errors += 1;
                return Ok(None);
            }
        };
        Ok(Some(Reading { id, path, items }))
    }
}
