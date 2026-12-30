//! lib.rs
//!
//! What the fuzz targets share: what must hold for every text a reader hands out, and archives
//! made of an input, so that the fuzzer gets at the XML in them.
//!
//! Author: Kayyleb
//! Created: 2026-12-30
//! License: GPL-3.0-or-later

use vesper_search::content;
use vesper_search::extract::{Group, MAX_READ, MAX_TEXT, Skip};
use vesper_search::text_file;

/// Ends one part of an input for [`archive`]. Not in any UTF-8 text.
pub const END: u8 = 0xFF;

/// What the helper and the daemon do with a text that was read from a file of `group`, and what they
/// rely on.
pub fn check(group: Group, read: Result<(String, bool), Skip>) {
    let Ok((mut text, _)) = read else { return };
    assert!(text.len() <= MAX_READ + 4, "{} bytes of text", text.len());
    // The whole text, before it is cut.
    group.holds_secret(&text);
    // No input here is long enough for the real limit, so it is cut at others too.
    for most in [
        text.len() / 2,
        usize::from(*text.as_bytes().first().unwrap_or(&0)),
    ] {
        let mut cut = text.clone();
        assert_eq!(text_file::shorten(&mut cut, most), text.len() > most);
        assert!(cut.len() <= most.min(text.len()) && text.starts_with(&cut));
    }
    text_file::shorten(&mut text, MAX_TEXT);
    assert!(text.len() <= MAX_TEXT);
    let normal = content::normalize(&text);
    content::match_expr(&normal);
    content::clean_snippet(&normal);
}

/// An archive of the parts in `input`: each a name, a line end, what is in it, and [`END`]. Not packed,
/// or a change of one byte would spoil the rest.
pub fn archive(input: &[u8]) -> Vec<u8> {
    let (mut bytes, mut list, mut count) = (Vec::new(), Vec::new(), 0u16);
    for part in input.split(|&b| b == END).take(200) {
        let Some(line) = part.iter().position(|&b| b == b'\n') else {
            continue;
        };
        let (name, data) = (&part[..line.min(200)], &part[line + 1..]);
        let (at, size) = (
            (bytes.len() as u32).to_le_bytes(),
            (data.len() as u32).to_le_bytes(),
        );
        let length = (name.len() as u16).to_le_bytes();
        bytes.extend(b"PK\x03\x04\x14\0\0\0\0\0\0\0\0\0\0\0\0\0");
        for field in [&size[..], &size, &length, &[0; 2], name, data] {
            bytes.extend(field);
        }
        list.extend(b"PK\x01\x02\x14\0\x14\0\0\0\0\0\0\0\0\0\0\0\0\0");
        for field in [&size[..], &size, &length, &[0; 12], &at, name] {
            list.extend(field);
        }
        count += 1;
    }
    let at = bytes.len() as u32;
    bytes.extend(&list);
    bytes.extend(b"PK\x05\x06\0\0\0\0");
    bytes.extend(count.to_le_bytes());
    bytes.extend(count.to_le_bytes());
    bytes.extend((list.len() as u32).to_le_bytes());
    bytes.extend(at.to_le_bytes());
    bytes.extend([0; 2]);
    bytes
}
