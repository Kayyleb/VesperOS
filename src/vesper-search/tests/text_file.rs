//! text_file.rs
//!
//! Bytes to text: the encodings that are read, the ones that aren't, and where a long text
//! is cut.
//!
//! Author: Kayyleb
//! Created: 2026-12-25
//! License: GPL-3.0-or-later

use vesper_search::extract::Skip;
use vesper_search::text_file::{decode, end_between_words, shorten};

fn utf16(text: &str, unit: fn(u16) -> [u8; 2]) -> Vec<u8> {
    "\u{feff}"
        .encode_utf16()
        .chain(text.encode_utf16())
        .flat_map(unit)
        .collect()
}

const TEXT: &str = "Grüße, 日本語, नमस्ते 🦊\r\nsecond line\n";

#[test]
fn utf8_and_marked_utf16_are_read() {
    let marked = [b"\xEF\xBB\xBF", TEXT.as_bytes()].concat();
    for bytes in [
        TEXT.as_bytes().to_vec(),
        marked,
        utf16(TEXT, u16::to_le_bytes),
        utf16(TEXT, u16::to_be_bytes),
    ] {
        assert_eq!(decode(&bytes, true).as_deref(), Ok(TEXT), "{bytes:x?}");
        assert_eq!(decode(&bytes, false).as_deref(), Ok(TEXT), "{bytes:x?}");
    }
    for empty in [&b""[..], b"\xEF\xBB\xBF", b"\xFF\xFE", b"\xFE\xFF"] {
        assert_eq!(decode(empty, true).as_deref(), Ok(""), "{empty:x?}");
    }
}

#[test]
fn a_zero_near_the_start_means_binary() {
    let look = 8 << 10;
    let with_zero = |at: usize| {
        let mut b = vec![b'a'; look + 10];
        b[at] = 0;
        b
    };
    assert_eq!(decode(&with_zero(0), true), Err(Skip::Binary));
    assert_eq!(decode(&with_zero(look - 1), true), Err(Skip::Binary));
    assert!(decode(&with_zero(look), true).is_ok());
    // UTF-16 without a mark, and UTF-32 with one.
    let plain: Vec<u8> = "text".encode_utf16().flat_map(u16::to_le_bytes).collect();
    assert_eq!(decode(&plain, true), Err(Skip::Binary));
    let utf32: Vec<u8> = "\u{feff}text"
        .chars()
        .flat_map(|c| (c as u32).to_le_bytes())
        .collect();
    assert_eq!(decode(&utf32, true), Err(Skip::Binary));
}

#[test]
fn one_bad_byte_in_a_hundred_is_let_through_and_no_more() {
    let with_bad = |bad: usize, of: usize| {
        let mut b = vec![b'a'; of];
        for i in 0..bad {
            b[i * 10] = 0xE9;
        }
        b
    };
    let text = decode(&with_bad(1, 100), true).unwrap();
    assert_eq!(text, format!("\u{fffd}{}", "a".repeat(99)));
    assert_eq!(decode(&with_bad(1, 99), true), Err(Skip::Encoding));
    assert_eq!(decode(&with_bad(3, 299), true), Err(Skip::Encoding));
    assert_eq!(
        decode(
            "café olé".chars().map(|c| c as u8).collect::<Vec<_>>().as_slice(),
            true
        ),
        Err(Skip::Encoding)
    );

    let mut units = "a".repeat(99);
    units.push('b');
    let mut bytes = utf16(&units, u16::to_le_bytes);
    // A half of a pair alone.
    bytes[2..4].copy_from_slice(&0xDC00u16.to_le_bytes());
    assert_eq!(decode(&bytes, true).unwrap().chars().next(), Some('\u{fffd}'));
    bytes[4..6].copy_from_slice(&0xDC00u16.to_le_bytes());
    assert_eq!(decode(&bytes, true), Err(Skip::Encoding));
}

#[test]
fn a_character_cut_by_the_end_of_what_was_read_is_no_mistake() {
    let fox = "🦊".as_bytes();
    for n in 1..4 {
        let bytes = [b"ab", &fox[..n]].concat();
        assert_eq!(decode(&bytes, false).as_deref(), Ok("ab"), "{n} of 4 bytes");
        assert_eq!(decode(&bytes, true), Err(Skip::Encoding), "the file ends there");
    }
    // Not cut, only wrong.
    assert_eq!(decode(b"ab\xFF", false), Err(Skip::Encoding));
    let whole = utf16("ab🦊", u16::to_le_bytes);
    for less in 1..4 {
        let bytes = &whole[..whole.len() - less];
        assert_eq!(decode(bytes, false).as_deref(), Ok("ab"), "{less} bytes short");
        assert_eq!(
            decode(bytes, true),
            Err(Skip::Encoding),
            "{less} bytes short, the end"
        );
    }
}

#[test]
fn a_long_text_is_cut_between_words() {
    let cut = |text: &str, most: usize| {
        let mut t = text.to_string();
        let did = shorten(&mut t, most);
        (t, did)
    };
    assert_eq!(cut("one two", 7), ("one two".into(), false));
    assert_eq!(cut("one two", 6), ("one".into(), true));
    assert_eq!(cut("one\u{3000}two", 8), ("one".into(), true), "a wide space");
    assert_eq!(cut("onetwo", 5), ("onetw".into(), true), "no space");
    assert_eq!(
        cut("日本語", 8),
        ("日本".into(), true),
        "never inside a character"
    );
    assert_eq!(cut("a", 0), (String::new(), true));
    // No space close by: a long word isn't given up.
    let long = format!("a {}", "x".repeat(5000));
    assert_eq!(cut(&long, 4000).0.len(), 4000);
    let wide = format!("a {}", "日".repeat(5000));
    assert_eq!(cut(&wide, 4001).0.len(), 4001);

    let mut text = "one two".to_string();
    end_between_words(&mut text);
    assert_eq!(text, "one");
}
