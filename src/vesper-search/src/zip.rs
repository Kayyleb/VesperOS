//! zip.rs
//!
//! Reads single files out of a ZIP archive, for office documents (`office.rs`) and books
//! (`epub.rs`). Runs in the locked-down helper (`extract_worker`), on bytes from anywhere: every
//! number in the archive is taken for a lie until it is checked, and there is a limit to all that
//! is unpacked.
//!
//! Only what documents need: stored and deflated members, found by the list at the archive's end
//! (the one that office programs go by too). No encryption, no archives in parts. ZIP64 is read,
//! as some programs always write it. Checksums aren't compared: a wrong letter does no harm here.
//!
//! Author: Kayyleb
//! Created: 2026-12-27
//! License: GPL-3.0-or-later

use std::cell::Cell;
use std::collections::BTreeMap;
use std::fs::File;
use std::io::{self, Read};
use std::os::unix::fs::FileExt;

use miniz_oxide::inflate::stream::{InflateState, inflate};
use miniz_oxide::{DataFormat, MZError, MZFlush, MZStatus};

use crate::extract::Skip;

/// Members in one archive. A document with ten thousand pictures isn't one that is read.
const MAX_MEMBERS: u64 = 10_000;
/// Bytes of the list of members.
const MAX_LIST: u64 = 8 << 20;
/// Bytes unpacked of one member, and of all members together.
pub const MAX_MEMBER: u64 = 64 << 20;
pub const MAX_UNPACKED: u64 = 256 << 20;

/// The end record without its comment, the comment at most, and where ZIP64 says where its own
/// end record is, just before.
const END: usize = 22;
const COMMENT: usize = 0xFFFF;
const LOCATOR: usize = 20;
const LISTED: usize = 46;
const LOCAL: usize = 30;

/// Something to read from any place in it. Files are read without moving their position.
pub trait Source {
    /// Up to `into.len()` bytes from `at`; none at the end.
    fn read_at(&self, into: &mut [u8], at: u64) -> io::Result<usize>;
}

impl Source for File {
    fn read_at(&self, into: &mut [u8], at: u64) -> io::Result<usize> {
        loop {
            match FileExt::read_at(self, into, at) {
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                other => return other,
            }
        }
    }
}

impl Source for [u8] {
    fn read_at(&self, into: &mut [u8], at: u64) -> io::Result<usize> {
        let from = usize::try_from(at).unwrap_or(usize::MAX).min(self.len());
        let n = into.len().min(self.len() - from);
        into[..n].copy_from_slice(&self[from..from + n]);
        Ok(n)
    }
}

/// The size of `source`, or None if it is over `most`. Found by trying: the helper may not ask
/// the system for it.
pub fn size_of(source: &(impl Source + ?Sized), most: u64) -> io::Result<Option<u64>> {
    let (mut low, mut high) = (0, most + 1);
    while low < high {
        let middle = low + (high - low) / 2;
        if source.read_at(&mut [0], middle)? == 1 {
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    Ok((low <= most).then_some(low))
}

/// Whether `bytes` (at least one, and far fewer than 64 KiB) are anywhere in `source`.
pub fn holds(source: &(impl Source + ?Sized), bytes: &[u8]) -> io::Result<bool> {
    let mut part = vec![0; 1 << 16];
    // What is kept of the part before: the start of `bytes` may be there.
    let mut kept = 0;
    let mut at = 0;
    loop {
        let n = source.read_at(&mut part[kept..], at)?;
        if n == 0 {
            return Ok(false);
        }
        at += n as u64;
        let filled = kept + n;
        if part[..filled].windows(bytes.len()).any(|w| w == bytes) {
            return Ok(true);
        }
        kept = filled.min(bytes.len() - 1);
        part.copy_within(filled - kept..filled, 0);
    }
}

struct Listed {
    name: Vec<u8>,
    encrypted: bool,
    method: u16,
    packed: u64,
    size: u64,
    at: u64,
}

/// An archive and the list of its members.
pub struct Zip<'a, S: ?Sized> {
    source: &'a S,
    size: u64,
    members: Vec<Listed>,
    /// What may still be unpacked.
    left: Cell<u64>,
    /// The disk gave an error, so that nothing is said about the file.
    unreadable: Cell<bool>,
}

fn u16_at(bytes: &[u8], at: usize) -> u64 {
    u64::from(u16::from_le_bytes([bytes[at], bytes[at + 1]]))
}

fn u32_at(bytes: &[u8], at: usize) -> u64 {
    u16_at(bytes, at) | (u16_at(bytes, at + 2) << 16)
}

fn u64_at(bytes: &[u8], at: usize) -> u64 {
    u32_at(bytes, at) | (u32_at(bytes, at + 4) << 32)
}

impl<'a, S: Source + ?Sized> Zip<'a, S> {
    /// The archive in `source`, which has `size` bytes. An error if it isn't one that is read.
    pub fn open(source: &'a S, size: u64) -> Result<Zip<'a, S>, Skip> {
        let mut zip = Zip {
            source,
            size,
            members: Vec::new(),
            left: Cell::new(MAX_UNPACKED),
            unreadable: Cell::new(false),
        };
        let (count, list_size, list_at) = zip.end()?;
        if count > MAX_MEMBERS || list_size > MAX_LIST {
            return Err(Skip::TooBig);
        }
        let list = zip.bytes(list_at, list_size)?;
        let mut rest = list.as_slice();
        for _ in 0..count {
            let member = listed(&mut rest).ok_or(Skip::Binary)?;
            zip.members.push(member);
        }
        Ok(zip)
    }

    /// How many members the list has, its size and where it is.
    fn end(&self) -> Result<(u64, u64, u64), Skip> {
        let tail_size = self.size.min((END + COMMENT + LOCATOR) as u64);
        let tail_at = self.size - tail_size;
        let tail = self.bytes(tail_at, tail_size)?;
        // The last one whose comment ends with the file, or before it: some append zeros.
        let end = (0..=tail.len().checked_sub(END).ok_or(Skip::Binary)?)
            .rev()
            .find(|&i| {
                tail[i..].starts_with(b"PK\x05\x06") && u16_at(&tail, i + 20) <= (tail.len() - i - END) as u64
            })
            .ok_or(Skip::Binary)?;
        let e = &tail[end..];
        let short = (u16_at(e, 10), u32_at(e, 12), u32_at(e, 16));
        if short.0 != 0xFFFF && short.1 != 0xFFFF_FFFF && short.2 != 0xFFFF_FFFF {
            return Ok(short);
        }
        let Some(locator) = end.checked_sub(LOCATOR).map(|i| &tail[i..end]) else {
            return Ok(short);
        };
        if !locator.starts_with(b"PK\x06\x07") {
            return Ok(short);
        }
        let e = self.bytes(u64_at(locator, 8), 56)?;
        if !e.starts_with(b"PK\x06\x06") {
            return Err(Skip::Binary);
        }
        Ok((u64_at(&e, 32), u64_at(&e, 40), u64_at(&e, 48)))
    }

    /// `len` bytes from `at`, all of them.
    fn bytes(&self, at: u64, len: u64) -> Result<Vec<u8>, Skip> {
        if at.checked_add(len).is_none_or(|end| end > self.size) {
            return Err(Skip::Binary);
        }
        let mut bytes = vec![0; len as usize];
        let mut done = 0;
        while done < bytes.len() {
            match self.source.read_at(&mut bytes[done..], at + done as u64) {
                // Cut short meanwhile.
                Ok(0) => return Err(Skip::Unreadable),
                Ok(n) => done += n,
                Err(_) => return Err(Skip::Unreadable),
            }
        }
        Ok(bytes)
    }

    /// The members' names, as they are in the archive. A name's place is its member's number.
    pub fn names(&self) -> impl Iterator<Item = &[u8]> {
        self.members.iter().map(|m| m.name.as_slice())
    }

    /// The number of the member `name` (upper or lower case, as Windows has it).
    pub fn find(&self, name: &[u8]) -> Option<usize> {
        self.names().position(|n| n.eq_ignore_ascii_case(name))
    }

    /// All names, in lower case, and their members' numbers: to look for many.
    pub fn numbers(&self) -> BTreeMap<Vec<u8>, usize> {
        let names = self.names().enumerate();
        names.map(|(n, name)| (name.to_ascii_lowercase(), n)).collect()
    }

    /// Whether the disk gave an error while a member was read.
    pub fn is_unreadable(&self) -> bool {
        self.unreadable.get()
    }

    /// Unpacks a member. None if there is none, or if it can't be read.
    pub fn member(&self, number: usize) -> Option<Member<'_, S>> {
        let listed = self.members.get(number)?;
        if listed.encrypted || !matches!(listed.method, 0 | 8) {
            return None;
        }
        let local = match self.bytes(listed.at, LOCAL as u64) {
            Ok(local) => local,
            Err(why) => {
                self.unreadable
                    .set(self.unreadable.get() || why == Skip::Unreadable);
                return None;
            }
        };
        if !local.starts_with(b"PK\x03\x04") {
            return None;
        }
        // Its own name and sizes there may differ from the list's, which counts.
        let at = listed.at + LOCAL as u64 + u16_at(&local, 26) + u16_at(&local, 28);
        if at.checked_add(listed.packed).is_none_or(|end| end > self.size) {
            return None;
        }
        Some(Member {
            zip: self,
            at,
            packed: listed.packed,
            left: listed.size.min(MAX_MEMBER),
            state: (listed.method == 8).then(|| InflateState::new_boxed(DataFormat::Raw)),
            input: Vec::new(),
            used: 0,
        })
    }
}

/// Takes the next member off the list.
fn listed(list: &mut &[u8]) -> Option<Listed> {
    let (head, rest) = list.split_at_checked(LISTED)?;
    if !head.starts_with(b"PK\x01\x02") {
        return None;
    }
    let (name, rest) = rest.split_at_checked(u16_at(head, 28) as usize)?;
    let (extra, rest) = rest.split_at_checked(u16_at(head, 30) as usize)?;
    (_, *list) = rest.split_at_checked(u16_at(head, 32) as usize)?;
    let mut numbers = [u32_at(head, 24), u32_at(head, 20), u32_at(head, 42)];
    // ZIP64 has those that don't fit in a field of their own, in this order.
    let mut long = zip64(extra);
    for number in numbers.iter_mut().filter(|n| **n == 0xFFFF_FFFF) {
        let (first, rest) = long.split_at_checked(8)?;
        *number = u64_at(first, 0);
        long = rest;
    }
    let [size, packed, at] = numbers;
    Some(Listed {
        name: name.to_vec(),
        encrypted: head[8] & 1 != 0,
        method: u16_at(head, 10) as u16,
        packed,
        size,
        at,
    })
}

/// ZIP64's part of a member's extra fields.
fn zip64(mut extra: &[u8]) -> &[u8] {
    while extra.len() >= 4 {
        let len = u16_at(extra, 2) as usize;
        let Some(field) = extra.get(4..4 + len) else {
            break;
        };
        if u16_at(extra, 0) == 1 {
            return field;
        }
        extra = &extra[4 + len..];
    }
    &[]
}

/// A member being unpacked. It ends at the size the list gives, or at a limit before that.
pub struct Member<'a, S: ?Sized> {
    zip: &'a Zip<'a, S>,
    /// Where its next packed bytes are, and how many there are.
    at: u64,
    packed: u64,
    /// What may still come out.
    left: u64,
    /// None if it is stored as it is.
    state: Option<Box<InflateState>>,
    input: Vec<u8>,
    used: usize,
}

impl<S: Source + ?Sized> Member<'_, S> {
    /// Reads packed bytes once all before are used.
    fn fill(&mut self) -> io::Result<()> {
        if self.used < self.input.len() || self.packed == 0 {
            return Ok(());
        }
        self.input.resize(self.packed.min(64 << 10) as usize, 0);
        self.used = 0;
        let n = self
            .zip
            .source
            .read_at(&mut self.input, self.at)
            .inspect_err(|_| self.zip.unreadable.set(true))?;
        self.input.truncate(n);
        self.at += n as u64;
        self.packed = if n == 0 { 0 } else { self.packed - n as u64 };
        Ok(())
    }
}

impl<S: Source + ?Sized> Read for Member<'_, S> {
    fn read(&mut self, into: &mut [u8]) -> io::Result<usize> {
        let most = self.left.min(self.zip.left.get()).min(into.len() as u64) as usize;
        let into = &mut into[..most];
        if into.is_empty() {
            return Ok(0);
        }
        let written = loop {
            self.fill()?;
            let input = &self.input[self.used..];
            let Some(state) = &mut self.state else {
                let n = input.len().min(into.len());
                into[..n].copy_from_slice(&input[..n]);
                self.used += n;
                break n;
            };
            let out = inflate(state, input, into, MZFlush::None);
            self.used += out.bytes_consumed;
            if out.bytes_written > 0 {
                break out.bytes_written;
            }
            match out.status {
                Ok(MZStatus::StreamEnd) => break 0,
                // It wants more, if there is any.
                Ok(_) | Err(MZError::Buf) if self.used == self.input.len() => {
                    if self.packed == 0 {
                        break 0;
                    }
                }
                Ok(_) if out.bytes_consumed > 0 => {}
                _ => return Err(io::ErrorKind::InvalidData.into()),
            }
        };
        self.left -= written as u64;
        self.zip.left.set(self.zip.left.get() - written as u64);
        Ok(written)
    }
}
