//! idle.rs
//!
//! Whether the user is away, from the compositor (Linux): a Wayland client of the
//! `ext-idle-notify-v1` protocol, which KWin offers (and KIdleTime uses). Only the few
//! messages needed are spoken, by hand: the registry, one seat, the idle notifier and
//! one notification. No crates, no other Wayland objects, no window.
//!
//! The wire format: each message is the object id (u32), then the size in bytes in the
//! high 16 bits and the opcode in the low 16 (u32), then the arguments, all in the
//! machine's byte order; strings are a length (with the NUL) and the bytes padded to 4.
//!
//! Author: Kayyleb
//! Created: 2026-12-15
//! License: GPL-3.0-or-later

use std::collections::HashMap;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::time::Duration;

/// How long without input before the session counts as idle.
pub const TIMEOUT: Duration = Duration::from_secs(5 * 60);

const DISPLAY: u32 = 1;
const REGISTRY: u32 = 2;
const SYNC: u32 = 3;
const NOTIFIER: u32 = 4;
const SEAT: u32 = 5;
const NOTIFICATION: u32 = 6;

/// The socket the compositor listens on: `$WAYLAND_DISPLAY` (a name in
/// `$XDG_RUNTIME_DIR`, or a full path). None without one: no Wayland session.
pub fn socket_path() -> Option<PathBuf> {
    let display = std::env::var_os("WAYLAND_DISPLAY").filter(|d| !d.is_empty())?;
    let display = PathBuf::from(display);
    if display.is_absolute() {
        return Some(display);
    }
    let runtime = std::env::var_os("XDG_RUNTIME_DIR").filter(|d| !d.is_empty())?;
    Some(PathBuf::from(runtime).join(display))
}

/// A connection to the compositor that reports idle and resumed.
pub struct IdleWatch {
    stream: UnixStream,
    buf: Vec<u8>,
    /// Requests not yet written (the socket was full).
    out: Vec<u8>,
    /// The registry names of the notifier and seat in use.
    bound: Vec<u32>,
    /// Globals offered so far: name by interface.
    globals: HashMap<String, (u32, u32)>,
    asked: bool,
    idle: bool,
}

impl IdleWatch {
    /// Connects to the compositor's socket and starts asking. The answer comes later,
    /// through `read`, when the socket is readable. Never waits: a compositor whose
    /// queue of new connections is full is an error (`WouldBlock`), not a stall.
    pub fn connect(path: &std::path::Path) -> io::Result<IdleWatch> {
        IdleWatch::start(connect_now(path)?)
    }

    /// Starts on a stream already connected (tests use a socket pair).
    pub fn start(stream: UnixStream) -> io::Result<IdleWatch> {
        stream.set_nonblocking(true)?;
        let mut w = IdleWatch {
            stream,
            buf: Vec::new(),
            out: Vec::new(),
            bound: Vec::new(),
            globals: HashMap::new(),
            asked: false,
            idle: false,
        };
        // wl_display.get_registry(new_id), then wl_display.sync(new_id): the callback's
        // `done` comes after every global has been announced.
        w.send(DISPLAY, 1, &[Arg::Uint(REGISTRY)])?;
        w.send(DISPLAY, 0, &[Arg::Uint(SYNC)])?;
        Ok(w)
    }

    pub fn raw_fd(&self) -> RawFd {
        self.stream.as_raw_fd()
    }

    pub fn idle(&self) -> bool {
        self.idle
    }

    /// Whether the notification has been asked for (the idle notice is set up).
    pub fn watching(&self) -> bool {
        !self.bound.is_empty()
    }

    /// Whether requests wait to be written (poll for writable).
    pub fn wants_write(&self) -> bool {
        !self.out.is_empty()
    }

    /// Writes what the socket takes now; the rest waits for it to be writable.
    pub fn flush(&mut self) -> io::Result<()> {
        while !self.out.is_empty() {
            match self.stream.write(&self.out) {
                Ok(0) => return Err(io::ErrorKind::WriteZero.into()),
                Ok(n) => {
                    self.out.drain(..n);
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }

    /// Reads what the compositor sent. Ok(Some(idle)) when the state changed; an
    /// error when the connection is gone or the compositor lacks the protocol (the
    /// caller then counts the session as active).
    pub fn read(&mut self) -> io::Result<Option<bool>> {
        let mut chunk = [0u8; 4096];
        loop {
            match self.stream.read(&mut chunk) {
                Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
                Ok(n) => self.buf.extend_from_slice(&chunk[..n]),
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(e) => return Err(e),
            }
        }
        let before = self.idle;
        while self.buf.len() >= 8 {
            let object = u32::from_ne_bytes(self.buf[0..4].try_into().unwrap_or_default());
            let word = u32::from_ne_bytes(self.buf[4..8].try_into().unwrap_or_default());
            let (size, opcode) = ((word >> 16) as usize, word & 0xffff);
            if size < 8 || size % 4 != 0 {
                return Err(io::ErrorKind::InvalidData.into());
            }
            if self.buf.len() < size {
                break;
            }
            let body: Vec<u8> = self.buf[8..size].to_vec();
            self.buf.drain(..size);
            self.event(object, opcode, &body)?;
        }
        Ok((self.idle != before).then_some(self.idle))
    }

    fn event(&mut self, object: u32, opcode: u32, body: &[u8]) -> io::Result<()> {
        match (object, opcode) {
            // wl_display.error: the compositor ends the connection.
            (DISPLAY, 0) => Err(io::Error::other("the compositor reported an error")),
            // wl_display.delete_id
            (DISPLAY, _) => Ok(()),
            // wl_registry.global(name, interface, version)
            (REGISTRY, 0) => {
                let mut at = 0;
                let name = uint(body, &mut at)?;
                let interface = string(body, &mut at)?;
                let version = uint(body, &mut at)?;
                self.globals.entry(interface).or_insert((name, version));
                Ok(())
            }
            // wl_registry.global_remove(name): the seat or notifier in use going away
            // ends this connection (the caller connects again).
            (REGISTRY, 1) => {
                let mut at = 0;
                let name = uint(body, &mut at)?;
                self.globals.retain(|_, g| g.0 != name);
                if self.bound.contains(&name) {
                    return Err(io::Error::new(
                        io::ErrorKind::ConnectionReset,
                        "the seat or idle notifier went away",
                    ));
                }
                Ok(())
            }
            (REGISTRY, _) => Ok(()),
            // wl_callback.done: every global is known.
            (SYNC, 0) if !self.asked => {
                self.asked = true;
                self.ask()
            }
            // ext_idle_notification_v1.idled / .resumed
            (NOTIFICATION, 0) => {
                self.idle = true;
                Ok(())
            }
            (NOTIFICATION, 1) => {
                self.idle = false;
                Ok(())
            }
            // The seat's capabilities and name, and anything else: not needed.
            _ => Ok(()),
        }
    }

    /// Binds the notifier and the first seat, and asks to be told after `TIMEOUT`.
    /// Without the notifier the compositor lacks the protocol (`Unsupported`); without
    /// a seat it may not have one yet (`NotFound`).
    fn ask(&mut self) -> io::Result<()> {
        let Some(&(notifier, _)) = self.globals.get("ext_idle_notifier_v1") else {
            return Err(io::Error::new(
                io::ErrorKind::Unsupported,
                "the compositor has no idle notifier",
            ));
        };
        let Some(&(seat, _)) = self.globals.get("wl_seat") else {
            return Err(io::Error::new(
                io::ErrorKind::NotFound,
                "the compositor has no seat",
            ));
        };
        self.bound = vec![notifier, seat];
        // wl_registry.bind(name, new_id with interface and version): version 1 of both,
        // whose events are all known here.
        self.send(
            REGISTRY,
            0,
            &[
                Arg::Uint(notifier),
                Arg::Str("ext_idle_notifier_v1"),
                Arg::Uint(1),
                Arg::Uint(NOTIFIER),
            ],
        )?;
        self.send(
            REGISTRY,
            0,
            &[
                Arg::Uint(seat),
                Arg::Str("wl_seat"),
                Arg::Uint(1),
                Arg::Uint(SEAT),
            ],
        )?;
        // ext_idle_notifier_v1.get_idle_notification(new_id, timeout ms, seat)
        self.send(
            NOTIFIER,
            1,
            &[
                Arg::Uint(NOTIFICATION),
                Arg::Uint(TIMEOUT.as_millis() as u32),
                Arg::Uint(SEAT),
            ],
        )
    }

    fn send(&mut self, object: u32, opcode: u32, args: &[Arg]) -> io::Result<()> {
        self.out.extend_from_slice(&encode(object, opcode, args));
        self.flush()
    }
}

/// A stream connected to the Unix socket at `path`, made without blocking. Connecting
/// to a Unix socket finishes at once or fails; a full queue is `WouldBlock`.
fn connect_now(path: &std::path::Path) -> io::Result<UnixStream> {
    use std::os::fd::{FromRawFd, OwnedFd};
    use std::os::unix::ffi::OsStrExt;
    // SAFETY: sockaddr_un is plain data; all zeros is a valid value.
    let mut addr: libc::sockaddr_un = unsafe { std::mem::zeroed() };
    addr.sun_family = libc::AF_UNIX as libc::sa_family_t;
    let bytes = path.as_os_str().as_bytes();
    // Room for the NUL that ends it.
    if bytes.len() >= addr.sun_path.len() || bytes.contains(&0) {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    for (to, from) in addr.sun_path.iter_mut().zip(bytes) {
        *to = *from as libc::c_char;
    }
    #[cfg(target_os = "linux")]
    let kind = libc::SOCK_STREAM | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC;
    #[cfg(not(target_os = "linux"))]
    let kind = libc::SOCK_STREAM;
    // SAFETY: socket returns a new descriptor or -1.
    let fd = unsafe { libc::socket(libc::AF_UNIX, kind, 0) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: fd is a descriptor we just opened and own.
    let fd = unsafe { OwnedFd::from_raw_fd(fd) };
    #[cfg(not(target_os = "linux"))]
    // SAFETY: fcntl on a descriptor we own.
    unsafe {
        libc::fcntl(fd.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC);
        libc::fcntl(fd.as_raw_fd(), libc::F_SETFL, libc::O_NONBLOCK);
    }
    // SAFETY: addr is a valid sockaddr_un and the length is its size.
    let rc = unsafe {
        libc::connect(
            fd.as_raw_fd(),
            (&raw const addr).cast::<libc::sockaddr>(),
            std::mem::size_of::<libc::sockaddr_un>() as libc::socklen_t,
        )
    };
    if rc != 0 {
        let e = io::Error::last_os_error();
        // Still connecting (some systems answer a full queue so): tried again later.
        if e.raw_os_error() == Some(libc::EINPROGRESS) {
            return Err(io::ErrorKind::WouldBlock.into());
        }
        return Err(e);
    }
    Ok(UnixStream::from(fd))
}

/// A request's arguments.
pub enum Arg<'a> {
    Uint(u32),
    Str(&'a str),
}

/// One message in the wire format.
pub fn encode(object: u32, opcode: u32, args: &[Arg]) -> Vec<u8> {
    let mut body = Vec::new();
    for a in args {
        match a {
            Arg::Uint(n) => body.extend_from_slice(&n.to_ne_bytes()),
            Arg::Str(s) => {
                body.extend_from_slice(&(s.len() as u32 + 1).to_ne_bytes());
                body.extend_from_slice(s.as_bytes());
                body.push(0);
                while body.len() % 4 != 0 {
                    body.push(0);
                }
            }
        }
    }
    let mut msg = Vec::with_capacity(8 + body.len());
    msg.extend_from_slice(&object.to_ne_bytes());
    msg.extend_from_slice(&((((8 + body.len()) as u32) << 16) | opcode).to_ne_bytes());
    msg.extend_from_slice(&body);
    msg
}

fn uint(body: &[u8], at: &mut usize) -> io::Result<u32> {
    let bytes = body
        .get(*at..*at + 4)
        .ok_or_else(|| io::Error::from(io::ErrorKind::InvalidData))?;
    *at += 4;
    Ok(u32::from_ne_bytes(bytes.try_into().unwrap_or_default()))
}

fn string(body: &[u8], at: &mut usize) -> io::Result<String> {
    let len = uint(body, at)? as usize;
    let padded = len.div_ceil(4) * 4;
    let bytes = body
        .get(*at..*at + padded)
        .ok_or_else(|| io::Error::from(io::ErrorKind::InvalidData))?;
    *at += padded;
    let text = bytes.get(..len.saturating_sub(1)).unwrap_or_default();
    Ok(String::from_utf8_lossy(text).into_owned())
}
