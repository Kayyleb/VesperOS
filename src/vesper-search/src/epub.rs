//! epub.rs
//!
//! The reader for EPUB books: their title and authors, then their chapters in the order they are
//! read in. Runs in the locked-down helper (`extract_worker`), on bytes from anywhere.
//!
//! A book is a ZIP archive (`zip.rs`) of web pages (`html.rs`), with a list of what is in it. What
//! that list names outside the archive is never opened, and chapters that a shop has locked are
//! left out.
//!
//! No `HashMap` here: it asks for random numbers, for which Debian's C library blocks signals, and
//! the helper is ended for that call (`confine`).
//!
//! Author: Kayyleb
//! Created: 2026-12-28
//! License: GPL-3.0-or-later

use std::collections::{BTreeMap, BTreeSet};
use std::io::{BufRead, BufReader, Read};

use quick_xml::events::Event;

use crate::extract::{MAX_FILE, Skip};
use crate::html;
use crate::office::{Out, Xml, attribute, letters};
use crate::zip::{Source, Zip, size_of};

/// Parts that a book's list may name. As many as an archive may have.
const MAX_PARTS: usize = 10_000;

/// The text of the book in `source`, at most `most` bytes long, and whether that is all of it, as
/// [`crate::office::read`].
pub fn read(source: &(impl Source + ?Sized), most: u64) -> Result<(String, bool), Skip> {
    let size = size_of(source, most)
        .map_err(|_| Skip::Unreadable)?
        .ok_or(Skip::TooBig)?;
    let zip = Zip::open(source, size)?;
    let read = book(&zip);
    if zip.is_unreadable() {
        return Err(Skip::Unreadable);
    }
    read
}

fn book<S: Source + ?Sized>(zip: &Zip<'_, S>) -> Result<(String, bool), Skip> {
    // Once for all: a list may name thousands that aren't there.
    let numbers = zip.numbers();
    let part = |number: usize| zip.member(number).map(BufReader::new);
    // The part that a link names, and its name. Some tools write a link as the name is, `%20` and
    // all.
    let named = |folder: &str, link: &str| {
        let names = [inside(folder, link), format!("{folder}{link}")];
        names.into_iter().find_map(|name| {
            let number = *numbers.get(&name.as_bytes().to_ascii_lowercase())?;
            Some((number, name))
        })
    };
    // What an archive is, this says; its `mimetype` is missing in some.
    let (container, _) = named("", "META-INF/container.xml").ok_or(Skip::Binary)?;
    let list = part(container).and_then(first_book);
    let (list, name) = list.and_then(|link| named("", &link)).ok_or(Skip::Binary)?;
    let mut out = Out::default();
    let chapters = chapters(part(list).ok_or(Skip::Binary)?, &mut out);
    let folder = name.rfind('/').map_or("", |i| &name[..=i]);
    let mut all = true;
    let mut open = BTreeSet::new();
    let mut pages = Vec::new();
    for chapter in chapters {
        match named(folder, &chapter) {
            // Each once: a list may name a page twice, for two of its parts.
            Some((page, _)) if open.insert(page) => pages.push(page),
            Some(_) => {}
            None => all = false,
        }
    }
    let mut shut = false;
    if let Some(list) = named("", "META-INF/encryption.xml").and_then(|(number, _)| part(number)) {
        for link in locked(list) {
            if let Some((number, _)) = named("", &link) {
                shut |= open.remove(&number);
            }
        }
    }
    let (mut read, mut seen) = (false, false);
    for page in pages {
        let text = open.contains(&page).then(|| part(page)).flatten();
        match text.and_then(chapter_text) {
            Some(text) => {
                seen = true;
                let before = out.text.len();
                html::strip(
                    &text,
                    html::Kind {
                        xml: true,
                        titled: false,
                    },
                    &mut out,
                );
                read |= out.text.len() > before;
            }
            None => all = false,
        }
        if out.is_full() {
            return Ok((out.text, false));
        }
        out.gap('\n');
    }
    // A title alone would make the book look read.
    if !read {
        return Err(match (shut, seen) {
            (true, _) => Skip::Locked,
            (_, true) => Skip::NoText,
            _ => Skip::Binary,
        });
    }
    Ok((out.text, all))
}

/// A chapter's letters, if it is a page that can be read. A larger one than a text file may be is
/// none that a person wrote.
fn chapter_text(part: impl BufRead) -> Option<String> {
    let mut bytes = Vec::new();
    part.take(MAX_FILE + 1).read_to_end(&mut bytes).ok()?;
    if bytes.len() as u64 > MAX_FILE {
        return None;
    }
    html::decode(&bytes).ok()
}

/// Where the archive says that its book's list is. It may have the same book in other forms, too:
/// the first counts.
fn first_book(container: impl BufRead) -> Option<String> {
    let mut xml = Xml::new(container);
    while let Ok(Some(event)) = xml.next() {
        let (Event::Start(e) | Event::Empty(e)) = event else {
            continue;
        };
        if e.local_name().as_ref() == b"rootfile"
            && attribute(&e, b"media-type").is_none_or(|t| t == "application/oebps-package+xml")
        {
            return attribute(&e, b"full-path");
        }
    }
    None
}

/// The chapters that a book's list names, in order and each once, as they are written there. Its
/// title and authors go to `out`, a line each.
fn chapters(list: impl BufRead, out: &mut Out) -> Vec<String> {
    let mut xml = Xml::new(list);
    let mut pages: BTreeMap<String, String> = BTreeMap::new();
    let mut chapters = Vec::new();
    let mut said = false;
    // A list that breaks off counts until there.
    while let Ok(Some(event)) = xml.next() {
        match &event {
            Event::Start(e) | Event::Empty(e) => match e.local_name().as_ref() {
                b"title" | b"creator" => {
                    out.gap('\n');
                    said = matches!(event, Event::Start(_));
                }
                b"item" if pages.len() < MAX_PARTS => {
                    let kind = attribute(e, b"media-type").unwrap_or_default();
                    let is_page = ["application/xhtml+xml", "text/html", "text/x-oeb1-document"]
                        .iter()
                        .any(|page| kind.eq_ignore_ascii_case(page));
                    if let (true, Some(id), Some(at)) = (is_page, attribute(e, b"id"), attribute(e, b"href"))
                    {
                        pages.insert(id, at);
                    }
                }
                // Taken out: a list may name a chapter a million times.
                b"itemref" => chapters.extend(attribute(e, b"idref").and_then(|id| pages.remove(&id))),
                _ => {}
            },
            Event::End(e) if matches!(e.local_name().as_ref(), b"title" | b"creator") => {
                out.gap('\n');
                said = false;
            }
            other if said => letters(other, |t| out.push(t)),
            _ => {}
        }
    }
    chapters
}

/// The parts that can't be read without a key, as links.
fn locked(list: impl BufRead) -> impl Iterator<Item = String> {
    let mut xml = Xml::new(list);
    std::iter::from_fn(move || {
        while let Ok(Some(event)) = xml.next() {
            if let Event::Start(e) | Event::Empty(e) = event {
                if e.local_name().as_ref() == b"CipherReference" {
                    return Some(attribute(&e, b"URI").unwrap_or_default());
                }
            }
        }
        None
    })
}

/// The name in the archive that `link` stands for in a page in `folder`: `../text/one%20two.html#top`
/// in `OEBPS/lists/` is `OEBPS/text/one two.html`.
fn inside(folder: &str, link: &str) -> String {
    let link = link.split(['#', '?']).next().unwrap_or("");
    let folder = if link.starts_with('/') { "" } else { folder };
    let mut parts: Vec<String> = Vec::new();
    for part in folder
        .split('/')
        .map(str::to_string)
        .chain(link.split('/').map(plain))
    {
        match part.as_str() {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            _ => parts.push(part),
        }
    }
    parts.join("/")
}

/// `%20` and the like as the letters that they are.
fn plain(link: &str) -> String {
    let mut bytes = Vec::with_capacity(link.len());
    let mut rest = link.as_bytes();
    while let Some((&first, after)) = rest.split_first() {
        let hex = |at: usize| after.get(at).and_then(|b| char::from(*b).to_digit(16));
        if let (b'%', Some(high), Some(low)) = (first, hex(0), hex(1)) {
            bytes.push((high * 16 + low) as u8);
            rest = &after[2..];
        } else {
            bytes.push(first);
            rest = after;
        }
    }
    String::from_utf8(bytes).unwrap_or_else(|_| link.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_link_is_a_name_in_the_archive() {
        for (folder, link, want) in [
            ("", "a.html", "a.html"),
            ("OEBPS/", "a.html#top", "OEBPS/a.html"),
            (
                "OEBPS/lists/",
                "../text/one%20two.html",
                "OEBPS/text/one two.html",
            ),
            ("OEBPS/", "./a//b.html?x=1", "OEBPS/a/b.html"),
            ("OEBPS/", "/a.html", "a.html"),
            ("OEBPS/", "../../../../etc/passwd", "etc/passwd"),
            ("", "caf%C3%A9%2.html%", "café%2.html%"),
            ("", "%FF.html", "%FF.html"),
        ] {
            assert_eq!(inside(folder, link), want, "{link}");
        }
    }
}
