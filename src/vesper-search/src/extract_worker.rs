//! extract_worker.rs
//!
//! The helper that reads documents: `vesper-search extract-worker`, and for PDFs
//! `vesper-search extract-pdf-worker`, which starts `pdftotext`. It locks itself in
//! ([`crate::confine`]), says hello, and then gets one open file at a time over the socket
//! that is its standard input, and answers each with its text or why there is none.
//! `extract.rs` has the other end and describes the messages.
//!
//! Whatever goes wrong, it ends: the other end sees the socket close and starts another.
//!
//! Author: Kayyleb
//! Created: 2026-12-25
//! License: GPL-3.0-or-later

use std::fs::File;
use std::io::{self, Read};
use std::mem::{size_of, zeroed};
use std::os::fd::{AsRawFd, BorrowedFd, FromRawFd, IntoRawFd, OwnedFd, RawFd};
use std::path::Path;

use crate::confine::{Confined, confine, confine_but};
use crate::extract::{
    CHUNK, End, FILES, Group, HELLO, Hello, Kind, MAX_FILE, MAX_OFFICE, MAX_READ, MAX_TEXT, REQUEST, Skip,
    TEXT_FRAME, frame, parse_request,
};
use crate::text_file;
use crate::{epub, html, office, pdf};

/// Reads a document: fills the text and says how it ended.
pub type Reader = dyn FnMut(Group, &File, &mut String) -> End;

/// The helper's whole life. Never returns.
pub fn main(kind: Kind) -> ! {
    match kind {
        Kind::Own => run(&mut read_document),
        Kind::Pdf => run_pdf(Path::new(pdf::PROGRAM)),
    }
}

/// [`main`] for PDFs with another program: the tests' own, which does what one that was taken over
/// would.
#[doc(hidden)]
pub fn run_pdf(program: &Path) -> ! {
    let mut read = |group, file: &File, text: &mut String| match group {
        Group::Pdf => match pdf::read(file, program) {
            Ok(read) => keep(group, read, text),
            // Without a word: what the file did to the program is for the caller to note.
            // SAFETY: ends the process.
            Err(_) => unsafe { libc::_exit(1) },
        },
        _ => End::Skipped(Skip::Unknown),
    };
    live(&|| confine_but(program), &mut read)
}

/// [`main`] with another reader: the tests' own, which do what a crafted file would.
#[doc(hidden)]
pub fn run(reader: &mut Reader) -> ! {
    live(&confine, reader)
}

fn live(
    lock: &dyn Fn() -> io::Result<Confined>,
    reader: &mut (dyn FnMut(Group, &File, &mut String) -> End + '_),
) -> ! {
    let ended = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| serve(lock, reader)));
    // Straight out: the usual way makes system calls that aren't on the list.
    let code = if matches!(ended, Ok(Ok(()))) { 0 } else { 1 };
    // SAFETY: ends the process.
    unsafe { libc::_exit(code) }
}

fn serve(
    lock: &dyn Fn() -> io::Result<Confined>,
    reader: &mut (dyn FnMut(Group, &File, &mut String) -> End + '_),
) -> io::Result<()> {
    if !is_stream_socket(libc::STDIN_FILENO) {
        eprintln!("vesper-search: extract-worker is started by the index, not by hand");
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let confined = lock()?;
    // SAFETY: standard input stays open until the process ends.
    let socket = unsafe { BorrowedFd::borrow_raw(libc::STDIN_FILENO) };
    send(socket, &Hello::of(confined).bytes())?;
    for _ in 0..FILES {
        let Some((request, file)) = receive(socket)? else {
            return Ok(());
        };
        let mut text = String::new();
        let last = request.is_some_and(Group::is_last);
        let end = match request {
            Some(group) => reader(group, &file, &mut text),
            None => End::Skipped(Skip::Unknown),
        };
        // Not dropped: that asks for the descriptor's flags first in a debug build, and
        // `fcntl` isn't on the list.
        // SAFETY: it was this one's alone, and isn't used again.
        unsafe { libc::close(file.into_raw_fd()) };
        if matches!(end, End::All | End::Partial) {
            for chunk in text.as_bytes().chunks(CHUNK) {
                send(socket, &frame(TEXT_FRAME, chunk))?;
            }
        }
        send(socket, &end.frame())?;
        if last {
            break;
        }
    }
    Ok(())
}

fn read_document(group: Group, file: &File, text: &mut String) -> End {
    match group {
        Group::Text => read_text(file, text),
        Group::Office => keep(group, office::read(file, MAX_OFFICE), text),
        Group::Ebook => keep(group, epub::read(file, MAX_OFFICE), text),
        Group::Html => keep(group, read_page(file), text),
        // Another helper's.
        Group::Pdf => End::Skipped(Skip::Unknown),
    }
}

fn read_page(file: &File) -> Result<(String, bool), Skip> {
    // Its text may be anywhere in it: a saved page can begin with megabytes of style.
    let (bytes, whole) = read_start(file, MAX_FILE as usize).map_err(|_| Skip::Unreadable)?;
    if !whole {
        return Err(Skip::TooBig);
    }
    html::read(&bytes)
}

/// What was read of a file that isn't plain text: a part of it may be kept, or nothing.
fn keep(group: Group, read: Result<(String, bool), Skip>, text: &mut String) -> End {
    let whole = match read {
        Ok((t, whole)) => {
            *text = t;
            whole
        }
        Err(why) => return End::Skipped(why),
    };
    // Before the cut: a key may be in the part that isn't kept.
    if group.holds_secret(text) {
        return End::Skipped(Skip::Secret);
    }
    if text_file::shorten(text, MAX_TEXT) || !whole {
        End::Partial
    } else {
        End::All
    }
}

/// Up to `most` bytes of a file from its start, and whether that is all of it.
fn read_start(mut file: &File, most: usize) -> io::Result<(Vec<u8>, bool)> {
    // One more than is used, to see whether the file goes on.
    let mut bytes = vec![0; most + 1];
    let mut len = 0;
    while len < bytes.len() {
        match file.read(&mut bytes[len..]) {
            Ok(0) => break,
            Ok(n) => len += n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    bytes.truncate(len.min(most));
    Ok((bytes, len <= most))
}

fn read_text(file: &File, text: &mut String) -> End {
    let Ok((bytes, whole)) = read_start(file, MAX_READ) else {
        return End::Skipped(Skip::Unreadable);
    };
    match text_file::decode(&bytes, whole) {
        Ok(t) => *text = t,
        Err(why) => return End::Skipped(why),
    }
    // Before the cut: a key may be in the part that isn't kept.
    if Group::Text.holds_secret(text) {
        return End::Skipped(Skip::Secret);
    }
    if !text_file::shorten(text, MAX_TEXT) {
        if whole {
            return End::All;
        }
        text_file::end_between_words(text);
    }
    End::Partial
}

fn is_stream_socket(fd: RawFd) -> bool {
    let mut kind: libc::c_int = 0;
    let mut len = size_of::<libc::c_int>() as libc::socklen_t;
    // SAFETY: `kind` and `len` outlive the call.
    let r = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_TYPE,
            (&raw mut kind).cast(),
            &raw mut len,
        )
    };
    r == 0 && kind == libc::SOCK_STREAM
}

/// Plain `write`: the standard library's own calls may be others in another version.
fn send(socket: BorrowedFd, mut bytes: &[u8]) -> io::Result<()> {
    while !bytes.is_empty() {
        // SAFETY: `bytes` is valid for its length.
        let n = unsafe { libc::write(socket.as_raw_fd(), bytes.as_ptr().cast(), bytes.len()) };
        if n < 0 {
            let e = io::Error::last_os_error();
            if e.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(e);
        }
        bytes = &bytes[n as usize..];
    }
    Ok(())
}

/// The next request and its file, or None when the other end is done. A request for a group
/// this version doesn't know has no group.
fn receive(socket: BorrowedFd) -> io::Result<Option<(Option<Group>, File)>> {
    let mut request = [0u8; REQUEST];
    let mut len = 0;
    let mut file = None;
    while len < REQUEST {
        let (n, fd) = receive_some(socket, &mut request[len..])?;
        file = file.or(fd);
        if n == 0 {
            return if len == 0 {
                Ok(None)
            } else {
                Err(io::ErrorKind::UnexpectedEof.into())
            };
        }
        len += n;
    }
    let file = file.ok_or(io::ErrorKind::InvalidData)?;
    let group = parse_request(&request).ok_or(io::ErrorKind::InvalidData)?;
    Ok(Some((group, File::from(file))))
}

#[cfg(target_os = "linux")]
const CLOSE_ON_EXEC: libc::c_int = libc::MSG_CMSG_CLOEXEC;
/// There is no such flag elsewhere.
#[cfg(not(target_os = "linux"))]
const CLOSE_ON_EXEC: libc::c_int = 0;

fn receive_some(socket: BorrowedFd, into: &mut [u8]) -> io::Result<(usize, Option<OwnedFd>)> {
    // Room for one descriptor, aligned as the kernel wants it. Any more are dropped by it: the
    // length given is without the padding (`CMSG_SPACE`), which would hold a second one.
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
        let n = loop {
            // A program that this helper starts gets its input and nothing else.
            let n = libc::recvmsg(socket.as_raw_fd(), &raw mut msg, CLOSE_ON_EXEC);
            if n >= 0 {
                break n as usize;
            }
            let e = io::Error::last_os_error();
            if e.kind() != io::ErrorKind::Interrupted {
                return Err(e);
            }
        };
        let header = libc::CMSG_FIRSTHDR(&raw const msg);
        let mut fd = None;
        if !header.is_null()
            && (*header).cmsg_level == libc::SOL_SOCKET
            && (*header).cmsg_type == libc::SCM_RIGHTS
            && (*header).cmsg_len as usize >= libc::CMSG_LEN(size_of::<RawFd>() as u32) as usize
        {
            let raw: RawFd = std::ptr::read_unaligned(libc::CMSG_DATA(header).cast());
            fd = Some(OwnedFd::from_raw_fd(raw));
        }
        Ok((n, fd))
    }
}

// The hello's size is part of the protocol.
const _: () = assert!(HELLO == 8);
