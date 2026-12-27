//! inotify.rs
//!
//! inotify (Linux): watches folders and turns the kernel's events into the engine's
//! `Event`s, folders named by row id.
//!
//! A watch is added through the folder's open handle (`/proc/self/fd/N`), the same
//! handle the walk then reads, so the watch is on exactly the folder that is read.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

use std::collections::HashMap;
use std::ffi::CString;
use std::io;
use std::os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd, RawFd};

use crate::live::{Event, Notify};
use crate::walk::{Watched, Watcher};

const MASK: u32 = libc::IN_CREATE
    | libc::IN_DELETE
    | libc::IN_MOVED_FROM
    | libc::IN_MOVED_TO
    | libc::IN_CLOSE_WRITE
    | libc::IN_ATTRIB
    | libc::IN_DELETE_SELF
    | libc::IN_ONLYDIR
    // No events for names already unlinked but still open.
    | libc::IN_EXCL_UNLINK;

/// Buffers (64 KiB each) read per `read` call.
const READS_PER_CALL: usize = 16;

pub struct Inotify {
    fd: OwnedFd,
    by_wd: HashMap<i32, i64>,
    by_id: HashMap<i64, i32>,
    buf: Vec<u8>,
}

impl Inotify {
    pub fn new() -> io::Result<Inotify> {
        // SAFETY: inotify_init1 returns a new descriptor or -1.
        let fd = unsafe { libc::inotify_init1(libc::IN_NONBLOCK | libc::IN_CLOEXEC) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Inotify {
            // SAFETY: fd is new and ours.
            fd: unsafe { OwnedFd::from_raw_fd(fd) },
            by_wd: HashMap::new(),
            by_id: HashMap::new(),
            buf: vec![0; 64 * 1024],
        })
    }

    /// The descriptor to wait on (`poll` for input).
    pub fn raw_fd(&self) -> RawFd {
        self.fd.as_raw_fd()
    }

    /// How many folders are watched.
    pub fn watches(&self) -> usize {
        self.by_id.len()
    }
}

impl Watcher for Inotify {
    fn watch(&mut self, dir: BorrowedFd<'_>, id: i64) -> Watched {
        let Ok(path) = CString::new(format!("/proc/self/fd/{}", dir.as_raw_fd())) else {
            return Watched::No;
        };
        // SAFETY: valid descriptor and C string; returns a watch descriptor or -1.
        let wd = unsafe { libc::inotify_add_watch(self.fd.as_raw_fd(), path.as_ptr(), MASK) };
        if wd < 0 {
            return Watched::No;
        }
        match self.by_wd.get(&wd) {
            // The kernel gave back a watch it already had: the same folder by another
            // path. It stays with its first row.
            Some(&owner) if owner != id => Watched::Alias,
            _ => {
                if let Some(old) = self.by_id.insert(id, wd) {
                    if old != wd {
                        // The row's folder was replaced: its old watch goes, so it
                        // doesn't use up the kernel's limit.
                        self.by_wd.remove(&old);
                        // SAFETY: valid descriptors; a watch already gone fails harmlessly.
                        unsafe { libc::inotify_rm_watch(self.fd.as_raw_fd(), old) };
                    }
                }
                self.by_wd.insert(wd, id);
                Watched::Yes
            }
        }
    }

    fn unwatch(&mut self, id: i64) {
        if let Some(wd) = self.by_id.remove(&id) {
            self.by_wd.remove(&wd);
            // SAFETY: valid descriptors; a watch the kernel already dropped fails harmlessly.
            unsafe { libc::inotify_rm_watch(self.fd.as_raw_fd(), wd) };
        }
    }
}

impl Notify for Inotify {
    fn read(&mut self) -> Vec<Event> {
        let mut out = Vec::new();
        // A bounded amount per call, so a flood of events can't keep the writer from
        // committing, stopping or seeing mount changes; the rest is read next time.
        for _ in 0..READS_PER_CALL {
            // SAFETY: buf is valid for writes of its length.
            let n = unsafe { libc::read(self.fd.as_raw_fd(), self.buf.as_mut_ptr().cast(), self.buf.len()) };
            if n <= 0 {
                // EAGAIN: nothing more now. Any other error is reported as lost events,
                // so the roots are walked again rather than silently going stale.
                if n < 0 && io::Error::last_os_error().kind() != io::ErrorKind::WouldBlock {
                    out.push(Event::Overflow);
                }
                return out;
            }
            let mut at = 0;
            let header = std::mem::size_of::<libc::inotify_event>();
            while at + header <= n as usize {
                // SAFETY: the kernel wrote whole events; read_unaligned copes with any
                // alignment of the buffer.
                let ev: libc::inotify_event =
                    unsafe { std::ptr::read_unaligned(self.buf[at..].as_ptr().cast()) };
                let name_end = at + header + ev.len as usize;
                let raw = &self.buf[at + header..name_end.min(n as usize)];
                let name = raw.split(|&b| b == 0).next().unwrap_or_default().to_vec();
                at = name_end;
                if ev.mask & libc::IN_Q_OVERFLOW != 0 {
                    out.push(Event::Overflow);
                    continue;
                }
                let Some(&dir) = self.by_wd.get(&ev.wd) else {
                    continue; // a watch already dropped
                };
                if ev.mask & libc::IN_IGNORED != 0 {
                    // The kernel removed the watch (folder deleted or unmounted).
                    self.by_wd.remove(&ev.wd);
                    self.by_id.remove(&dir);
                    out.push(Event::Gone(dir));
                } else if ev.mask & (libc::IN_DELETE_SELF | libc::IN_UNMOUNT) != 0 {
                    out.push(Event::Gone(dir));
                } else if name.is_empty() {
                    // About the folder itself (its attributes): its parent's watch
                    // reports what matters.
                } else if ev.mask & libc::IN_MOVED_FROM != 0 {
                    out.push(Event::MovedFrom {
                        dir,
                        name,
                        cookie: ev.cookie,
                    });
                } else if ev.mask & libc::IN_MOVED_TO != 0 {
                    out.push(Event::MovedTo {
                        dir,
                        name,
                        cookie: ev.cookie,
                    });
                } else {
                    out.push(Event::Changed { dir, name });
                }
            }
        }
        out
    }
}
