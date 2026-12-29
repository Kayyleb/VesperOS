//! pdf.rs
//!
//! The reader for PDFs: Poppler's `pdftotext`, a program of Debian's, reads them, and this tidies
//! up what it writes. Runs in a helper of its own (`extract_worker`), which is locked in so that
//! this one program can be started and hardly anything else be done (`confine`): PDFs are the
//! most complicated files read here, and Poppler is far larger than our own readers.
//!
//! The program gets the open file as its input and never its name.
//!
//! Author: Kayyleb
//! Created: 2026-12-28
//! License: GPL-3.0-or-later

use std::fs::File;
use std::io::{self, Read};
use std::path::Path;
use std::process::{Command, Stdio};

use crate::extract::{MAX_READ, Skip};
use crate::office::Out;
use crate::zip::holds;

/// Where Debian's package `poppler-utils` puts it.
pub const PROGRAM: &str = "/usr/bin/pdftotext";

/// Pages read of one file.
pub const MAX_PAGES: usize = 1_000;

/// Whether PDFs can be read on this computer: with a kernel that has Landlock, which is what keeps
/// the program from the user's files. Without it they aren't read at all.
pub fn is_possible() -> bool {
    crate::confine::has_landlock() && Path::new(PROGRAM).exists()
}

/// The text that `program` (always [`PROGRAM`], but for tests) finds in `file`, and whether that is
/// all of it. An error of the outer kind: the program couldn't be started, or was ended.
pub fn read(file: &File, program: &Path) -> io::Result<Result<(String, bool), Skip>> {
    let mut command = Command::new(program);
    command
        .args(["-enc", "UTF-8", "-q", "-l", &MAX_PAGES.to_string(), "-", "-"])
        .env_clear()
        .stdin(file.try_clone()?)
        .stdout(Stdio::piped())
        // As this helper's own, which goes nowhere. (Another would have to be opened, and it can't.)
        .stderr(Stdio::inherit());
    hold(&mut command);
    let mut child = command.spawn()?;
    // One more than is used, to see whether there is more.
    let mut bytes = Vec::new();
    if let Some(out) = child.stdout.take() {
        out.take(MAX_READ as u64 + 1).read_to_end(&mut bytes)?;
        // The pipe is closed here: a program that still writes to it ends.
    }
    if bytes.len() > MAX_READ {
        // Not waited for: this helper reads no other file, and takes the program along.
        return Ok(Ok(tidy(&bytes[..MAX_READ], true)));
    }
    match child.wait()?.code() {
        Some(0) => Ok(Ok(tidy(&bytes, false))),
        // Locked with a password, damaged, or no PDF: the program says the same for all. The word
        // is in the part of a PDF that is never packed.
        Some(_) if bytes.is_empty() => Ok(Err(match holds(file, b"/Encrypt") {
            Ok(true) => Skip::Locked,
            Ok(false) => Skip::Binary,
            Err(_) => Skip::Unreadable,
        })),
        Some(_) => Ok(Ok(tidy(&bytes, true))),
        None => Err(io::Error::other("pdftotext was ended")),
    }
}

/// Has the kernel end the program when this process ends, however that happens, and hold it to less
/// than this process.
#[cfg(target_os = "linux")]
fn hold(command: &mut Command) {
    use std::os::unix::process::CommandExt;
    let us = std::process::id();
    let held = crate::confine::Held::new();
    // SAFETY: a few system calls and no memory taken, which is allowed between `fork` and `exec`.
    unsafe {
        command.pre_exec(move || {
            if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL as libc::c_ulong) < 0 {
                return Err(io::Error::last_os_error());
            }
            // It may have ended just before.
            if std::os::unix::process::parent_id() != us {
                libc::_exit(1);
            }
            held.now()
        });
    }
}

#[cfg(not(target_os = "linux"))]
fn hold(_: &mut Command) {}

/// What the program wrote as lines with one space between words, and whether that is all of the
/// document's text. There is a form feed after each page. `cut`: it goes on after `bytes`.
#[doc(hidden)]
pub fn tidy(bytes: &[u8], cut: bool) -> (String, bool) {
    let mut out = Out::default();
    let text = String::from_utf8_lossy(bytes);
    // The last letter may be half a one.
    let text = if cut {
        text.trim_end_matches(char::REPLACEMENT_CHARACTER)
    } else {
        &text
    };
    let mut pages = 0;
    for line in text.split_inclusive(['\n', '\x0C']) {
        pages += usize::from(line.ends_with('\x0C'));
        out.push(line);
        out.gap('\n');
    }
    (out.text, !cut && pages < MAX_PAGES)
}
