//! text_file.rs
//!
//! The reader for plain text: bytes to text, or why not. Runs in the locked-down helper
//! (`extract_worker`), on bytes from anywhere.
//!
//! Author: Kayyleb
//! Created: 2026-12-25
//! License: GPL-3.0-or-later

use crate::extract::Skip;

/// A NUL byte in this many bytes at the start means a binary file.
const LOOK: usize = 8 << 10;

/// How much of a cut text's end is given up to end it between two words.
const LAST_WORD: usize = 1 << 10;

/// The text of a file that starts with `bytes`; `whole` when that is all of it. UTF-8,
/// with or without a mark, or UTF-16 with one. Other encodings aren't guessed.
///
/// A few bad bytes become U+FFFD, up to one in a hundred.
pub fn decode(bytes: &[u8], whole: bool) -> Result<String, Skip> {
    match bytes {
        [0xEF, 0xBB, 0xBF, rest @ ..] => utf8(rest, whole),
        [0xFF, 0xFE, rest @ ..] => utf16(rest, whole, u16::from_le_bytes),
        [0xFE, 0xFF, rest @ ..] => utf16(rest, whole, u16::from_be_bytes),
        _ => utf8(bytes, whole),
    }
}

fn utf8(bytes: &[u8], whole: bool) -> Result<String, Skip> {
    if bytes[..bytes.len().min(LOOK)].contains(&0) {
        return Err(Skip::Binary);
    }
    let mut text = String::with_capacity(bytes.len());
    let mut bad = 0;
    let mut chunks = bytes.utf8_chunks().peekable();
    while let Some(chunk) = chunks.next() {
        text.push_str(chunk.valid());
        let invalid = chunk.invalid();
        if invalid.is_empty() {
            continue;
        }
        // The file was cut here, maybe inside a character.
        if !whole
            && chunks.peek().is_none()
            && std::str::from_utf8(invalid).is_err_and(|e| e.error_len().is_none())
        {
            break;
        }
        bad += invalid.len();
        text.push(char::REPLACEMENT_CHARACTER);
    }
    good_enough(text, bad, bytes.len())
}

fn utf16(bytes: &[u8], whole: bool, unit: fn([u8; 2]) -> u16) -> Result<String, Skip> {
    let mut pairs = bytes.chunks_exact(2);
    let mut units: Vec<u16> = pairs.by_ref().map(|p| unit([p[0], p[1]])).collect();
    let mut bad = if whole { pairs.remainder().len() } else { 0 };
    // UTF-32 starts like UTF-16, and has zeros all over.
    if units[..units.len().min(LOOK / 2)].contains(&0) {
        return Err(Skip::Binary);
    }
    // The first half of a pair, cut.
    if !whole && units.last().is_some_and(|u| (0xD800..0xDC00).contains(u)) {
        units.pop();
    }
    let mut text = String::with_capacity(bytes.len());
    for c in char::decode_utf16(units) {
        text.push(c.unwrap_or_else(|_| {
            bad += 2;
            char::REPLACEMENT_CHARACTER
        }));
    }
    good_enough(text, bad, bytes.len())
}

fn good_enough(text: String, bad: usize, of: usize) -> Result<String, Skip> {
    if bad * 100 > of {
        return Err(Skip::Encoding);
    }
    Ok(text)
}

/// Cuts `text` to at most `most` bytes, between two words when there is a space close by:
/// half a word would be found as a word, and half a password not recognised as one. True if
/// something was cut.
pub fn shorten(text: &mut String, most: usize) -> bool {
    if text.len() <= most {
        return false;
    }
    let end = (0..=most).rev().find(|&i| text.is_char_boundary(i)).unwrap_or(0);
    text.truncate(end);
    end_between_words(text);
    true
}

/// Gives up the last word of a text that goes on after its end.
pub fn end_between_words(text: &mut String) {
    let from = (text.len().saturating_sub(LAST_WORD)..=text.len())
        .find(|&i| text.is_char_boundary(i))
        .unwrap_or(0);
    if let Some(space) = text[from..].rfind(char::is_whitespace) {
        text.truncate(from + space);
    }
}
