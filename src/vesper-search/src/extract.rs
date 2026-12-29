//! extract.rs
//!
//! Reading a document's text without parsing it here: the file goes, open, to a helper that
//! is locked in (`extract_worker`, `confine`), and its text comes back.
//! `docs/plans/content-search.md`, decision 3. `documents.rs` uses it.
//!
//! Every file is taken for hostile, and so is the helper once it has seen one. So it gets a
//! descriptor and nothing more (not even the name), it has a time limit, and what it answers
//! is checked: sizes, order, UTF-8. What it can still do is give a wrong text for the file it
//! has, or for those after it, which is why one helper reads only [`FILES`].
//!
//! The messages, on a Unix stream socket, numbers little-endian:
//!
//! - hello, once, from the helper after it is locked in: `VSX`, the protocol's version, 1 if
//!   seccomp holds, Landlock's version, 2 zeros;
//! - request: `VSQ`, the protocol's version, the group, 3 zeros; with the file's descriptor;
//! - reply: frames of a kind (1 byte), a length (4 bytes) and that much data. Any number of
//!   `T`, text, then one `E`, the end, with how it ended (1 byte).
//!
//! Author: Kayyleb
//! Created: 2026-12-25
//! License: GPL-3.0-or-later

use std::fs::File;
use std::io::{self, Read, Seek};
use std::mem::{size_of, zeroed};
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::os::unix::net::UnixStream;
use std::os::unix::process::ExitStatusExt;
use std::path::Path;
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use crate::confine::Confined;
use crate::never_read::{secret_headings, secret_table, secret_text};

/// Text files and web pages over this many bytes aren't read: logs and data dumps.
pub const MAX_FILE: u64 = 16 << 20;
/// Nor office files and books over this many. Most of a large one is pictures, which aren't unpacked.
pub const MAX_OFFICE: u64 = 256 << 20;
/// Bytes read from a text file's start, and of text from any other.
pub const MAX_READ: usize = 2 << 20;
/// Bytes of text taken from one file.
pub const MAX_TEXT: usize = 1 << 20;
/// Files one helper reads.
pub const FILES: usize = 64;
/// How long a helper may take to say hello, and to read one file.
pub const HELLO_TIME: Duration = Duration::from_secs(5);
pub const FILE_TIME: Duration = Duration::from_secs(30);
/// How old a helper gets before the next file goes to a new one: with a file of [`FILE_TIME`] it
/// still ends before systemd ends it (`RuntimeMaxSec` in its unit).
const AGE: Duration = Duration::from_secs(60);
/// How often a helper's reader looks whether it is to stop.
const LOOK: Duration = Duration::from_millis(200);
/// How long to wait for a killed helper to be gone.
const END_TIME: Duration = Duration::from_secs(2);
/// How long one that did its work may take to end by itself.
#[cfg(target_os = "linux")]
const LEAVE_TIME: Duration = Duration::from_millis(500);

pub(crate) const CHUNK: usize = 64 << 10;
pub(crate) const HELLO: usize = 8;
pub(crate) const REQUEST: usize = 8;
pub(crate) const TEXT_FRAME: u8 = b'T';
const END_FRAME: u8 = b'E';
const FRAME_HEAD: usize = 5;
const PROTOCOL: u8 = 1;

/// A group of file types, read by one reader.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Group {
    Text,
    /// Word, Excel, PowerPoint and LibreOffice files ([`crate::office`]).
    Office,
    /// EPUB books ([`crate::epub`]).
    Ebook,
    /// Web pages ([`crate::html`]).
    Html,
    /// PDFs ([`crate::pdf`]).
    Pdf,
}

/// The two kinds of helper. What one may do is settled before it reads any request, so it can't
/// depend on the file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    /// For our own readers: it can do nothing but read what it is given.
    Own,
    /// For PDFs: it may start one program, and that may read the system's libraries.
    Pdf,
}

impl Kind {
    /// The command of this program that is such a helper.
    pub fn command(self) -> &'static str {
        match self {
            Kind::Own => "extract-worker",
            Kind::Pdf => "extract-pdf-worker",
        }
    }
}

impl Group {
    pub const ALL: [Group; 5] = [Group::Text, Group::Office, Group::Ebook, Group::Html, Group::Pdf];

    fn number(self) -> u8 {
        match self {
            Group::Text => 1,
            Group::Office => 2,
            Group::Ebook => 3,
            Group::Html => 4,
            Group::Pdf => 5,
        }
    }

    /// Its name in the index and in the settings.
    pub fn name(self) -> &'static str {
        match self {
            Group::Text => "text",
            Group::Office => "office",
            Group::Ebook => "ebook",
            Group::Html => "html",
            Group::Pdf => "pdf",
        }
    }

    /// The largest file that is read.
    pub fn max_file(self) -> u64 {
        match self {
            Group::Text | Group::Html => MAX_FILE,
            Group::Office | Group::Ebook | Group::Pdf => MAX_OFFICE,
        }
    }

    /// Which kind of helper reads such files.
    pub fn kind(self) -> Kind {
        if self == Group::Pdf { Kind::Pdf } else { Kind::Own }
    }

    /// Whether a helper that has read such a file reads no other: these are the files that could
    /// take it over, and then it could say what it likes about the next. They need others' code
    /// to be unpacked; a web page is only letters, as text is.
    pub fn is_last(self) -> bool {
        matches!(self, Group::Office | Group::Ebook | Group::Pdf)
    }

    /// Whether `text`, all that was read of a file, holds a key, a password export or a token.
    pub fn holds_secret(self, text: &str) -> bool {
        secret_text(text)
            || match self {
                Group::Text => false,
                Group::Pdf => secret_headings(text),
                Group::Office | Group::Ebook | Group::Html => secret_table(text),
            }
    }

    /// Its reader's version. One that would read a file otherwise, or take another text for a
    /// secret ([`Group::holds_secret`]), gets a new number, and the group's files are read
    /// again. So does one with a new answer in the protocol: during an update the older daemon,
    /// which doesn't know it, takes it for a broken helper and notes that.
    pub fn version(self) -> i64 {
        match self {
            Group::Text | Group::Html => 1,
            // 2: they tell a password, and a file without any text, from no such document.
            Group::Office | Group::Ebook | Group::Pdf => 2,
        }
    }
}

/// Why a file has no text, though nothing went wrong.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Skip {
    /// Not a regular file.
    NotAFile,
    /// Over [`Group::max_file`], or with more in it than any document has.
    TooBig,
    /// Not text, or not such a document, whatever its name says.
    Binary,
    /// It can't be read without a password or a shop's key.
    Locked,
    /// Such a document, but with nothing to read in it: only pictures, perhaps.
    NoText,
    /// In an encoding that isn't read.
    Encoding,
    /// Its text holds a key, a password export or a token.
    Secret,
    /// The disk gave an error.
    Unreadable,
    /// A group the helper doesn't know.
    Unknown,
}

/// What was wrong with a helper while it had a file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fail {
    /// It ended.
    Crashed,
    /// It took too long.
    Timeout,
    /// It answered something else than a reply.
    BadReply,
    /// It was killed (SIGKILL): the kernel, out of memory, or somebody else. Or systemd started
    /// it, and how it ended isn't known here. The file may have caused it or not, so it may be
    /// tried once more, by a new helper.
    Killed,
}

/// What came of one file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    /// Its text, and whether that is only the first part of it.
    Text {
        text: String,
        partial: bool,
    },
    Skipped(Skip),
    /// The file is to blame, or may be: not to be tried again until it changes. The helper is
    /// gone.
    Failed(Fail),
    /// The helper was gone or used up before it got the file, or was told to stop (at logout,
    /// or by Ctrl+C) while it had it: ask another one. Or this side was told to stop
    /// ([`Helpers::stop_by`]).
    NotTried,
}

/// How a reply ends.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum End {
    All,
    Partial,
    Skipped(Skip),
}

impl End {
    const NUMBERS: [(End, u8); 10] = [
        (End::All, 0),
        (End::Partial, 1),
        (End::Skipped(Skip::Binary), 2),
        (End::Skipped(Skip::Encoding), 3),
        (End::Skipped(Skip::Unreadable), 4),
        (End::Skipped(Skip::Unknown), 5),
        (End::Skipped(Skip::Secret), 6),
        (End::Skipped(Skip::TooBig), 7),
        (End::Skipped(Skip::Locked), 8),
        (End::Skipped(Skip::NoText), 9),
    ];

    pub(crate) fn frame(self) -> Vec<u8> {
        let number = Self::NUMBERS.iter().find(|(e, _)| *e == self).map(|(_, n)| *n);
        // The other is this side's to say.
        frame(END_FRAME, &[number.unwrap_or(4)])
    }

    fn from_number(number: u8) -> Option<End> {
        Self::NUMBERS.iter().find(|(_, n)| *n == number).map(|(e, _)| *e)
    }
}

pub(crate) fn frame(kind: u8, data: &[u8]) -> Vec<u8> {
    let mut f = Vec::with_capacity(FRAME_HEAD + data.len());
    f.push(kind);
    f.extend((data.len() as u32).to_le_bytes());
    f.extend(data);
    f
}

/// The helper's first message.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Hello(Confined);

impl Hello {
    pub(crate) fn of(confined: Confined) -> Hello {
        Hello(confined)
    }

    pub(crate) fn bytes(self) -> [u8; HELLO] {
        let [a, b, c] = *b"VSX";
        [a, b, c, PROTOCOL, self.0.seccomp.into(), self.0.landlock, 0, 0]
    }

    fn parse(bytes: [u8; HELLO]) -> Option<Hello> {
        let seccomp = match bytes[4] {
            0 => false,
            1 => true,
            _ => return None,
        };
        let hello = Hello(Confined {
            seccomp,
            landlock: bytes[5],
        });
        (hello.bytes() == bytes).then_some(hello)
    }
}

fn request(group: Group) -> [u8; REQUEST] {
    let [a, b, c] = *b"VSQ";
    [a, b, c, PROTOCOL, group.number(), 0, 0, 0]
}

/// None if it isn't a request; the group is None if it is one this version doesn't know.
pub(crate) fn parse_request(bytes: &[u8; REQUEST]) -> Option<Option<Group>> {
    let group = Group::ALL.into_iter().find(|g| g.number() == bytes[4]);
    let [a, b, c, version, _, rest @ ..] = *bytes;
    ([a, b, c] == *b"VSQ" && version == PROTOCOL && rest == [0; 3]).then_some(group)
}

/// The helper's process, and so how it is ended.
enum Process {
    /// Started from here, by the command line and the tests.
    Child(Child),
    /// Started by systemd, for the daemon ([`crate::extract_unit`]).
    #[cfg(target_os = "linux")]
    Unit(crate::extract_unit::Process),
}

/// A running helper. Dropping it ends it.
pub struct Worker {
    socket: UnixStream,
    process: Process,
    confined: Confined,
    files: usize,
    since: Instant,
    /// When true, a reply isn't waited for any more.
    stop: Option<Arc<AtomicBool>>,
    /// Gone, or not to be trusted any more.
    done: bool,
    /// It took too long, but hardly got to work: the computer was busy, or the disk slow.
    starved: bool,
}

impl Worker {
    /// Starts `program` as such a helper, with nothing from this process's environment.
    pub fn spawn(program: &Path, kind: Kind) -> io::Result<Worker> {
        let mut command = Command::new(program);
        command.arg(kind.command()).env_clear().current_dir("/");
        Worker::start(command, HELLO_TIME)
    }

    /// Starts `command` as a helper and waits for its hello.
    #[doc(hidden)]
    pub fn start(mut command: Command, patience: Duration) -> io::Result<Worker> {
        let (ours, theirs) = UnixStream::pair()?;
        let child = command
            .stdin(OwnedFd::from(theirs))
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?;
        // It holds the other end of the socket, and the end couldn't be seen from here.
        drop(command);
        let mut worker = Worker::new(ours, Process::Child(child));
        // An early return drops, and so ends, the helper.
        let mut hello = [0; HELLO];
        worker
            .receive(&mut hello, Instant::now() + patience)
            .map_err(|why| io::Error::other(format!("no hello from the reading helper: {why:?}")))?;
        worker.greeted(hello)
    }

    /// Has systemd start a helper, by connecting to the socket of its units, and waits for its
    /// hello. Two run at a time at most; a third is refused.
    #[cfg(target_os = "linux")]
    pub fn connect(socket: &Path, kind: Kind, patience: Duration) -> io::Result<Worker> {
        let (socket, process, hello) = crate::extract_unit::connect(socket, kind, patience)?;
        Worker::new(socket, Process::Unit(process)).greeted(hello)
    }

    fn new(socket: UnixStream, process: Process) -> Worker {
        Worker {
            socket,
            process,
            confined: Confined::default(),
            files: 0,
            since: Instant::now(),
            stop: None,
            done: false,
            starved: false,
        }
    }

    /// The helper, if its hello is one to go on with.
    fn greeted(mut self, hello: [u8; HELLO]) -> io::Result<Worker> {
        let Some(Hello(confined)) = Hello::parse(hello) else {
            return Err(io::Error::other("the reading helper is of another version"));
        };
        if cfg!(target_os = "linux") && !confined.seccomp {
            return Err(io::Error::other("the reading helper isn't locked in"));
        }
        self.confined = confined;
        Ok(self)
    }

    /// Which locks hold for it.
    pub fn confined(&self) -> Confined {
        self.confined
    }

    #[doc(hidden)]
    pub fn pid(&self) -> u32 {
        match &self.process {
            Process::Child(child) => child.id(),
            #[cfg(target_os = "linux")]
            Process::Unit(process) => process.pid(),
        }
    }

    /// Whether it takes no more files.
    pub fn is_done(&self) -> bool {
        self.done || self.files == FILES
    }

    fn is_stopped(&self) -> bool {
        self.stop
            .as_ref()
            .is_some_and(|stop| stop.load(Ordering::Acquire))
    }

    /// The text of `file`, just opened for reading only. `time` is for this file alone
    /// ([`FILE_TIME`]).
    ///
    /// Whether the file may be read at all ([`crate::rules`], [`crate::never_read`]), whether
    /// its text is a secret after all, and whether it is still the same file afterwards, is for
    /// the caller to check.
    pub fn read(&mut self, file: &File, group: Group, time: Duration) -> Outcome {
        match file.metadata() {
            Ok(m) if !m.is_file() => return Outcome::Skipped(Skip::NotAFile),
            Ok(m) if m.len() > group.max_file() => return Outcome::Skipped(Skip::TooBig),
            Ok(_) => {}
            Err(_) => return Outcome::Skipped(Skip::Unreadable),
        }
        // Something said before it was asked was meant for this file: not to be believed.
        if self.is_done() || self.has_said_something() {
            self.end();
            return Outcome::NotTried;
        }
        let until = Instant::now() + time;
        let before = processor_time(self.pid());
        if self.send(&request(group), file.as_raw_fd()).is_err() {
            self.end();
            return Outcome::NotTried;
        }
        self.files += 1;
        match self.reply(until) {
            Ok(outcome) => {
                if group.is_last() {
                    self.files = FILES;
                }
                outcome
            }
            // Whatever else went wrong meanwhile, the file isn't to blame.
            Err(_) if self.is_stopped() => {
                self.end();
                Outcome::NotTried
            }
            Err(why) => {
                if let (Fail::Timeout, Some(before), Some(now)) = (why, before, processor_time(self.pid())) {
                    self.starved = now.saturating_sub(before) < time / 4;
                }
                let signal = self.end().and_then(|status| status.signal());
                match (why, &self.process) {
                    // systemd knows how it ended, and nobody here: maybe it crashed, maybe it was
                    // stopped or ran out of time that earlier files used. A second helper, which
                    // gets this file first, will tell.
                    #[cfg(target_os = "linux")]
                    (Fail::Crashed, Process::Unit(_)) => Outcome::Failed(Fail::Killed),
                    _ => self.blame(why, signal),
                }
            }
        }
    }

    /// What a failure says about the file, when the helper ended by `signal`. A file that took
    /// the helper over can send none of these signals: only wait to be killed, from here.
    fn blame(&self, why: Fail, signal: Option<i32>) -> Outcome {
        match (why, signal) {
            (Fail::Crashed, Some(libc::SIGTERM | libc::SIGINT | libc::SIGHUP)) => Outcome::NotTried,
            // Out of processor time, which the files before used too. A first file has had all
            // of it.
            (Fail::Crashed, Some(libc::SIGXCPU)) if self.files > 1 => Outcome::NotTried,
            (Fail::Crashed, Some(libc::SIGKILL)) => Outcome::Failed(Fail::Killed),
            _ => Outcome::Failed(why),
        }
    }

    /// Ends it now, whatever it does, and says how it ended. None if it doesn't end in time: a
    /// process that waits for a hung disk can't be killed. It ends when that wait does, and then
    /// its entry in the process list stays until this process ends: nobody asks for it again.
    /// None too for a helper that systemd started: only systemd is told how that one ended.
    pub fn end(&mut self) -> Option<ExitStatus> {
        self.done = true;
        // Elsewhere than on Linux there is only one kind.
        #[cfg_attr(not(target_os = "linux"), allow(clippy::infallible_destructuring_match))]
        let child = match &mut self.process {
            Process::Child(child) => child,
            #[cfg(target_os = "linux")]
            Process::Unit(process) => {
                process.end(END_TIME);
                return None;
            }
        };
        // An error means that it ended already.
        let _ = child.kill();
        let until = Instant::now() + END_TIME;
        loop {
            match child.try_wait() {
                Ok(None) if Instant::now() < until => std::thread::sleep(Duration::from_millis(1)),
                Ok(status) => return status,
                Err(_) => return None,
            }
        }
    }

    fn reply(&mut self, until: Instant) -> Result<Outcome, Fail> {
        let mut text = Vec::new();
        loop {
            let mut head = [0; FRAME_HEAD];
            self.receive(&mut head, until)?;
            let [kind, len @ ..] = head;
            let len = u32::from_le_bytes(len) as usize;
            match kind {
                TEXT_FRAME if (1..=CHUNK).contains(&len) && text.len() + len <= MAX_TEXT => {
                    let from = text.len();
                    text.resize(from + len, 0);
                    self.receive(&mut text[from..], until)?;
                }
                END_FRAME if len == 1 => {
                    let mut number = [0];
                    self.receive(&mut number, until)?;
                    let end = End::from_number(number[0]).ok_or(Fail::BadReply)?;
                    let text = String::from_utf8(text).map_err(|_| Fail::BadReply)?;
                    return match end {
                        End::Skipped(why) if text.is_empty() => Ok(Outcome::Skipped(why)),
                        End::Skipped(_) => Err(Fail::BadReply),
                        end => Ok(Outcome::Text {
                            text,
                            partial: end == End::Partial,
                        }),
                    };
                }
                _ => return Err(Fail::BadReply),
            }
        }
    }

    /// Fills `into`, all of it before `until`: a helper that sends a byte now and then gets no
    /// more time than one that sends none.
    fn receive(&mut self, mut into: &mut [u8], until: Instant) -> Result<(), Fail> {
        while !into.is_empty() {
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() || self.is_stopped() {
                return Err(Fail::Timeout);
            }
            let wait = if self.stop.is_some() { left.min(LOOK) } else { left };
            match self.socket.set_read_timeout(Some(wait)) {
                // macOS says so once the other end is closed. What it said before can still be
                // read, and nothing is waited for then.
                Err(e) if e.raw_os_error() != Some(libc::EINVAL) => return Err(Fail::Crashed),
                _ => {}
            }
            match self.socket.read(into) {
                Ok(0) => return Err(Fail::Crashed),
                Ok(n) => into = &mut into[n..],
                Err(e) => match e.kind() {
                    io::ErrorKind::Interrupted | io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut => {}
                    _ => return Err(Fail::Crashed),
                },
            }
        }
        Ok(())
    }

    /// Whether there is anything to read now, or the other end is closed.
    fn has_said_something(&self) -> bool {
        let mut poll = libc::pollfd {
            fd: self.socket.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: one valid entry, and no waiting.
        unsafe { libc::poll(&raw mut poll, 1, 0) != 0 }
    }

    /// Sends `bytes` with a copy of the descriptor `fd`.
    fn send(&self, bytes: &[u8; REQUEST], fd: RawFd) -> io::Result<()> {
        let mut control = [0u64; 4];
        // A helper that is gone is an error, not a signal that ends this process.
        #[cfg(target_os = "linux")]
        let flags = libc::MSG_NOSIGNAL;
        #[cfg(not(target_os = "linux"))]
        let flags = 0;
        // SAFETY: every pointer in `msg` is to something that outlives the call, and `control`
        // has room for one descriptor, which CMSG_FIRSTHDR and CMSG_DATA stay within.
        let sent = unsafe {
            let mut part = libc::iovec {
                iov_base: bytes.as_ptr().cast_mut().cast(),
                iov_len: bytes.len(),
            };
            let mut msg: libc::msghdr = zeroed();
            msg.msg_iov = &raw mut part;
            msg.msg_iovlen = 1;
            msg.msg_control = control.as_mut_ptr().cast();
            msg.msg_controllen = libc::CMSG_SPACE(size_of::<RawFd>() as u32) as _;
            let header = libc::CMSG_FIRSTHDR(&raw const msg);
            (*header).cmsg_level = libc::SOL_SOCKET;
            (*header).cmsg_type = libc::SCM_RIGHTS;
            (*header).cmsg_len = libc::CMSG_LEN(size_of::<RawFd>() as u32) as _;
            std::ptr::write_unaligned(libc::CMSG_DATA(header).cast(), fd);
            libc::sendmsg(self.socket.as_raw_fd(), &raw const msg, flags)
        };
        if sent == bytes.len() as isize {
            Ok(())
        } else {
            Err(io::Error::last_os_error())
        }
    }
}

/// The processor time a helper has used so far, with the program it started, if any: for a PDF
/// that one does the work. None if that can't be told.
#[cfg(target_os = "linux")]
fn processor_time(pid: u32) -> Option<Duration> {
    let own = time_of(pid)?;
    let started = std::fs::read_to_string(format!("/proc/{pid}/task/{pid}/children")).unwrap_or_default();
    let started = started
        .split_whitespace()
        .filter_map(|pid| time_of(pid.parse().ok()?));
    Some(own + started.sum::<Duration>())
}

#[cfg(target_os = "linux")]
fn time_of(pid: u32) -> Option<Duration> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    // After the name, which may hold anything: the state is field 3, and 14 and 15 are the times
    // for itself and in the kernel.
    let mut fields = stat.rsplit(") ").next()?.split(' ').skip(11);
    let ticks = fields.next()?.parse::<u64>().ok()? + fields.next()?.parse::<u64>().ok()?;
    // SAFETY: takes a number only.
    let per_second = u64::try_from(unsafe { libc::sysconf(libc::_SC_CLK_TCK) }).ok()?;
    Some(Duration::from_millis(ticks * 1000 / per_second.max(1)))
}

#[cfg(not(target_os = "linux"))]
fn processor_time(_: u32) -> Option<Duration> {
    None
}

impl Drop for Worker {
    fn drop(&mut self) {
        // One that did its work ends by itself when nobody asks any more. For systemd, killing it
        // would be a failure, with two lines in the journal.
        #[cfg(target_os = "linux")]
        if let (false, Process::Unit(process)) = (self.done, &self.process) {
            let _ = self.socket.shutdown(std::net::Shutdown::Both);
            if process.has_ended(LEAVE_TIME) {
                return;
            }
        }
        self.end();
    }
}

/// Reads any number of files, with one helper after the other: a new one when the last is used
/// up or broken.
pub struct Helpers<'a> {
    start: Box<dyn FnMut(Kind) -> io::Result<Worker> + 'a>,
    /// Of [`Kind::Own`]. One for a PDF reads no other file.
    worker: Option<Worker>,
    time: Duration,
    age: Duration,
    stop: Option<Arc<AtomicBool>>,
}

impl<'a> Helpers<'a> {
    /// Helpers that `start` starts, the first when it is needed.
    pub fn new(start: impl FnMut(Kind) -> io::Result<Worker> + 'a) -> Helpers<'a> {
        Helpers {
            start: Box::new(start),
            worker: None,
            time: FILE_TIME,
            age: AGE,
            stop: None,
        }
    }

    /// From now on, once `stop` is true the file being read is given up, within a moment, and
    /// comes back as [`Outcome::NotTried`], as do all others until this is called again.
    pub fn stop_by(&mut self, stop: Arc<AtomicBool>) {
        self.stop = Some(stop);
    }

    /// Lets the helper go. The next file gets a new one.
    pub fn rest(&mut self) {
        self.worker = None;
    }

    /// The same with another age at which a helper is let go, for the tests.
    #[doc(hidden)]
    pub fn with_age(mut self, age: Duration) -> Helpers<'a> {
        self.age = age;
        self
    }

    /// The same with less time for a file, for the tests.
    #[doc(hidden)]
    pub fn with_time(mut self, time: Duration) -> Helpers<'a> {
        self.time = time;
        self
    }

    /// The text of `file`, just opened for reading only ([`Worker::read`]), or what is wrong
    /// with it. A file whose helper was killed, or took too long because it hardly got to work, is
    /// tried once more. An error means that there is
    /// no helper: it can't be started, or whatever is started is told to stop.
    pub fn read(&mut self, mut file: &File, group: Group) -> io::Result<Outcome> {
        let mut again = false;
        let mut stopped = 0;
        loop {
            if self
                .stop
                .as_ref()
                .is_some_and(|stop| stop.load(Ordering::Acquire))
            {
                return Ok(Outcome::NotTried);
            }
            let kind = group.kind();
            let kept = if kind == Kind::Own {
                self.worker.take()
            } else {
                None
            };
            let mut worker = match kept {
                Some(worker) if !worker.is_done() && worker.since.elapsed() < self.age => worker,
                _ => (self.start)(kind)?,
            };
            worker.stop.clone_from(&self.stop);
            // Where the file is read from is shared with the helper that had it before.
            file.rewind()?;
            let outcome = worker.read(file, group, self.time);
            let starved = worker.starved;
            if kind == Kind::Own {
                self.worker = Some(worker);
            }
            match outcome {
                Outcome::Failed(Fail::Killed) if !again => again = true,
                Outcome::Failed(Fail::Timeout) if starved && !again => again = true,
                Outcome::NotTried if stopped < 3 => stopped += 1,
                Outcome::NotTried => return Err(io::Error::other("the reading helper keeps ending")),
                outcome => return Ok(outcome),
            }
        }
    }
}
