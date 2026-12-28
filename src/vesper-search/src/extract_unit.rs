//! extract_unit.rs
//!
//! A helper that systemd starts (`vesper-search-extract.socket`), for the daemon: connecting to
//! it, finding out which process it is, and ending it. `docs/plans/content-search.md`, decision
//! 3. `extract::Worker` does the talking.
//!
//! Which process has to be asked with care: for a socket that systemd listens on, `SO_PEERCRED`
//! names the user's service manager, and killing that ends the session. So the kernel is asked
//! to attach a handle (pidfd) of whoever wrote the helper's first message, and it is only used
//! if that process runs in a unit of the helper's.
//!
//! Author: Kayyleb
//! Created: 2026-12-26
//! License: GPL-3.0-or-later

use std::fs;
use std::io::{self, Read};
use std::mem::{size_of, zeroed};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::{Duration, Instant};

use libc::{c_int, c_void, socklen_t};

use crate::extract::{HELLO, Kind};

/// Where the units' socket is, in the user's runtime folder (`$XDG_RUNTIME_DIR`).
pub fn socket(kind: Kind) -> &'static str {
    match kind {
        Kind::Own => "vesper-search/extract.socket",
        Kind::Pdf => "vesper-search/extract-pdf.socket",
    }
}
/// The unit of one helper: this, a number of systemd's, and `.service`.
fn unit(kind: Kind) -> &'static str {
    match kind {
        Kind::Own => "vesper-search-extract@",
        Kind::Pdf => "vesper-search-extract-pdf@",
    }
}

// linux/socket.h and asm-generic/socket.h, since Linux 6.5. The libc crate has neither.
const SO_PASSPIDFD: c_int = 76;
const SCM_PIDFD: c_int = 4;

/// The process of a helper that systemd started.
pub(crate) struct Process {
    handle: OwnedFd,
    pid: u32,
}

/// Connects to the units' socket, and waits until `patience` is over for the helper's hello.
pub(crate) fn connect(
    path: &Path,
    kind: Kind,
    patience: Duration,
) -> io::Result<(UnixStream, Process, [u8; HELLO])> {
    let until = Instant::now() + patience;
    let socket = open(path, patience)?;
    let mut hello = [0; HELLO];
    let (mut len, handle) = first_message(&socket, &mut hello, until)?;
    // Before anything else: from here on it can be ended.
    let handle = handle.ok_or_else(|| other("the kernel doesn't say which process the helper is"))?;
    let process = Process::of(handle, kind)?;
    // Only the first message's sender matters.
    set(&socket, SO_PASSPIDFD, &0)?;
    while len < HELLO {
        socket.set_read_timeout(Some(left(until)?))?;
        match (&socket).read(&mut hello[len..]) {
            Ok(0) => return Err(no_hello()),
            Ok(n) => len += n,
            Err(e) if again(&e) => {}
            Err(e) => return Err(e),
        }
    }
    Ok((socket, process, hello))
}

fn other(why: &str) -> io::Error {
    io::Error::other(why)
}

fn no_hello() -> io::Error {
    other("no hello from the reading helper: it ended, or two are at work already")
}

fn again(e: &io::Error) -> bool {
    matches!(
        e.kind(),
        io::ErrorKind::Interrupted | io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
    )
}

/// The time left, which is never zero: a socket would take that for no limit.
fn left(until: Instant) -> io::Result<Duration> {
    match until.saturating_duration_since(Instant::now()) {
        Duration::ZERO => Err(io::Error::new(
            io::ErrorKind::TimedOut,
            "no hello from the reading helper in time",
        )),
        left => Ok(left),
    }
}

fn set<T>(socket: &impl AsRawFd, option: c_int, value: &T) -> io::Result<()> {
    // SAFETY: `value` outlives the call, and its size is given.
    let result = unsafe {
        libc::setsockopt(
            socket.as_raw_fd(),
            libc::SOL_SOCKET,
            option,
            std::ptr::from_ref(value).cast::<c_void>(),
            size_of::<T>() as socklen_t,
        )
    };
    if result < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// A connected socket. Not `UnixStream::connect`: the kernel only notes a message's sender if it
/// was asked to before the message is written, so before connecting.
fn open(path: &Path, patience: Duration) -> io::Result<UnixStream> {
    // SAFETY: takes numbers only; the descriptor is new and ours alone.
    let socket = unsafe {
        let fd = libc::socket(libc::AF_UNIX, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0);
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        UnixStream::from(OwnedFd::from_raw_fd(fd))
    };
    set(&socket, SO_PASSPIDFD, &(1 as c_int))?;
    // For connecting too, which waits while systemd is busy.
    socket.set_write_timeout(Some(patience))?;

    // SAFETY: all zeros is a valid address structure.
    let mut address: libc::sockaddr_un = unsafe { zeroed() };
    address.sun_family = libc::AF_UNIX as _;
    let name = path.as_os_str().as_bytes();
    // One byte stays 0, the end.
    if name.len() >= address.sun_path.len() || name.contains(&0) {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    for (to, from) in address.sun_path.iter_mut().zip(name) {
        *to = *from as _;
    }
    // SAFETY: `address` outlives the call, and its size is given.
    let result = unsafe {
        libc::connect(
            socket.as_raw_fd(),
            (&raw const address).cast(),
            size_of::<libc::sockaddr_un>() as socklen_t,
        )
    };
    if result < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(socket)
}

/// The first bytes that come, how many, and a handle of the process that wrote them.
fn first_message(
    socket: &UnixStream,
    into: &mut [u8],
    until: Instant,
) -> io::Result<(usize, Option<OwnedFd>)> {
    loop {
        socket.set_read_timeout(Some(left(until)?))?;
        // Room for one descriptor. Should the message hold one, that comes instead of the sender's
        // handle: no helper does that, and without a handle it isn't taken for one.
        let mut control = [0u64; 4];
        // SAFETY: every pointer in `msg` is to something that outlives the call. The kernel
        // filled in the header read after it, and the descriptor is new and ours alone.
        unsafe {
            let mut part = libc::iovec {
                iov_base: into.as_mut_ptr().cast(),
                iov_len: into.len(),
            };
            let mut msg: libc::msghdr = zeroed();
            msg.msg_iov = &raw mut part;
            msg.msg_iovlen = 1;
            msg.msg_control = control.as_mut_ptr().cast();
            msg.msg_controllen = libc::CMSG_LEN(size_of::<RawFd>() as u32) as _;
            let n = libc::recvmsg(socket.as_raw_fd(), &raw mut msg, libc::MSG_CMSG_CLOEXEC);
            if n < 0 {
                let e = io::Error::last_os_error();
                if again(&e) {
                    continue;
                }
                return Err(e);
            }
            let header = libc::CMSG_FIRSTHDR(&raw const msg);
            let mut handle = None;
            if !header.is_null()
                && (*header).cmsg_level == libc::SOL_SOCKET
                && [SCM_PIDFD, libc::SCM_RIGHTS].contains(&(*header).cmsg_type)
                && (*header).cmsg_len as usize >= libc::CMSG_LEN(size_of::<RawFd>() as u32) as usize
            {
                let raw: RawFd = std::ptr::read_unaligned(libc::CMSG_DATA(header).cast());
                // The kernel may also say here that it has no handle, with a negative number.
                if raw >= 0 {
                    let fd = OwnedFd::from_raw_fd(raw);
                    handle = ((*header).cmsg_type == SCM_PIDFD).then_some(fd);
                }
            }
            if n == 0 {
                return Err(no_hello());
            }
            return Ok((n as usize, handle));
        }
    }
}

impl Process {
    /// The process of `handle`, if it is a helper.
    fn of(handle: OwnedFd, kind: Kind) -> io::Result<Process> {
        let info = fs::read_to_string(format!("/proc/self/fdinfo/{}", handle.as_raw_fd()))?;
        let pid = info
            .lines()
            .find_map(|line| line.strip_prefix("Pid:")?.trim().parse::<u32>().ok())
            .filter(|&pid| pid > 0)
            .ok_or_else(|| other("the reading helper ended"))?;
        let process = Process { handle, pid };
        let groups = fs::read_to_string(format!("/proc/{pid}/cgroup"));
        // Its number was its own while the handle's process lives: only then was the right
        // process looked at.
        if process.has_ended(Duration::ZERO) {
            return Err(other("the reading helper ended"));
        }
        if !groups?.lines().any(|line| is_helper(line, kind)) {
            return Err(other(
                "what answers on the reading helper's socket isn't the helper",
            ));
        }
        Ok(process)
    }

    pub(crate) fn pid(&self) -> u32 {
        self.pid
    }

    /// Kills it, and waits until it is gone, but no longer than `time`.
    pub(crate) fn end(&self, time: Duration) {
        // SAFETY: takes numbers only, and no details of the signal. An error means that it
        // ended already.
        unsafe {
            libc::syscall(
                libc::SYS_pidfd_send_signal,
                self.handle.as_raw_fd(),
                libc::SIGKILL,
                std::ptr::null::<libc::siginfo_t>(),
                0u32,
            )
        };
        self.has_ended(time);
    }

    /// Whether it has ended, or does within `time`.
    pub(crate) fn has_ended(&self, time: Duration) -> bool {
        let until = Instant::now() + time;
        loop {
            let mut poll = libc::pollfd {
                fd: self.handle.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            };
            let left = until.saturating_duration_since(Instant::now()).as_millis();
            // SAFETY: one valid entry.
            let n = unsafe { libc::poll(&raw mut poll, 1, left.try_into().unwrap_or(c_int::MAX)) };
            if n >= 0 || io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
                return n > 0;
            }
        }
    }
}

/// Whether a line of `/proc/PID/cgroup` is that of a helper's unit: the unit's own group, the
/// last part of the path.
fn is_helper(line: &str, kind: Kind) -> bool {
    line.strip_prefix("0::")
        .and_then(|path| path.rsplit('/').next())
        .is_some_and(|name| name.starts_with(unit(kind)) && name.ends_with(".service"))
}

#[cfg(test)]
mod tests {
    use super::{Kind, is_helper};

    #[test]
    fn only_a_unit_of_the_helpers_is_one() {
        let user = "0::/user.slice/user-1000.slice/user@1000.service";
        let slice = "app.slice/app-vesper\\x2dsearch\\x2dextract.slice";
        assert!(is_helper(
            &format!("{user}/{slice}/vesper-search-extract@3-812-1000.service"),
            Kind::Own
        ));
        let pdf = format!("{user}/{slice}/vesper-search-extract-pdf@3-812-1000.service");
        assert!(is_helper(&pdf, Kind::Pdf));
        // One isn't taken for the other.
        assert!(!is_helper(&pdf, Kind::Own));
        assert!(!is_helper(&pdf.replace("-pdf", ""), Kind::Pdf));
        for other in [
            // The user's service manager, which SO_PEERCRED would name.
            format!("{user}/init.scope"),
            user.to_string(),
            format!("{user}/app.slice/vesper-search.service"),
            format!("{user}/{slice}"),
            // A group below one of that name can be made by anybody.
            format!("{user}/{slice}/vesper-search-extract@3-812-1000.service/more"),
            format!("{user}/app.slice/x-vesper-search-extract@3.service"),
            "1:name=systemd:/vesper-search-extract@3.service".to_string(),
            String::new(),
        ] {
            for kind in [Kind::Own, Kind::Pdf] {
                assert!(!is_helper(&other, kind), "{other}");
            }
        }
    }
}
