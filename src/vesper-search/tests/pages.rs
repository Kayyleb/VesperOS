//! pages.rs
//!
//! The readers for web pages and EPUB books (`html.rs`, `epub.rs`): what of a page is its text,
//! in which order a book is read, and pages and books that are broken or made to do harm.
//!
//! Author: Kayyleb
//! Created: 2026-12-28
//! License: GPL-3.0-or-later

mod common;

use std::fs::{self, File};
use std::path::Path;
use std::process::Command;
use std::time::{Duration, Instant};

use common::TempDir;
use vesper_search::extract::{
    FILE_TIME, Group, HELLO_TIME, MAX_FILE, MAX_OFFICE, MAX_READ, MAX_TEXT, Outcome, Skip, Worker,
};
use vesper_search::{epub, html};

/// The text of a page, all of it.
fn page(source: &str) -> String {
    match html::read(source.as_bytes()) {
        Ok((text, true)) => text,
        other => panic!("not all of it: {other:?}"),
    }
}

// ---- Web pages ----

#[test]
fn a_page_is_its_text_in_lines() {
    let source = "<!DOCTYPE html>\r\n<html lang=en><head><meta charset=utf-8><title>Okapis &amp; co</title>\n\
        <style>p { color: red }</style><script>if (a </p> b) document.write('<p>written</p>');</script></head>\n\
        <body class='a > b' data-x=\"</body>\"><!-- a <b>note</b> --><h1>The okapi</h1><p>An <b>ok</b>api is a\n   \
        <a href='x?a=1&amp;b=2'>shy</a> animal.<br>It lives<wbr> in the\u{A0}forest.</p><ul><li>One<li>Two</ul>\
        <noscript>Turn on scripts</noscript><img src=a.png alt=picture><div>in&shy;for\u{AD}mation</div></body></html>";
    assert_eq!(
        page(source),
        "Okapis & co\nThe okapi\nAn okapi is a shy animal.\nIt lives in the forest.\nOne\nTwo\ninformation"
    );
}

#[test]
fn a_table_has_a_line_for_each_row() {
    // End tags may be left out, and a cell may hold lines.
    let rows = "<table><tr><th>Name<th>Colour<tr><td><p>Okapi</p><p>calf</p><td>brown<br>white</table>after";
    assert_eq!(page(rows), "Name\tColour\nOkapi calf\tbrown white\nafter");
    // Old pages are tables all over: those inside have lines of their own.
    let nested = "<table><tr><td><table><tr><td>a<td>b<tr><td>c</table>d<p>e</table>f</table>g<p>h";
    assert_eq!(page(nested), "a\tb\nc\nd e\nf\ng\nh");
    // A browser makes the row that isn't written.
    assert_eq!(page("<table><td>a<table><td>b</table>c</table>"), "a\nb\nc");
}

#[test]
fn what_is_written_in_lines_stays_in_lines() {
    assert_eq!(
        page("<pre>one\n  two\n\nthree</pre>four\nfive"),
        "one\ntwo\nthree\nfour five"
    );
    assert_eq!(page("<textarea>a <b>\nc &lt;</textarea>"), "a <b> c <");
}

#[test]
fn how_a_word_is_read_does_not_split_it() {
    let ruby = "<ruby>東<rp>(</rp><rt>とう</rt><rp>)</rp>京<rt>きょう</ruby>へ";
    assert_eq!(page(ruby), "東京へ");
    // Never closed: up to the line's end at most.
    assert_eq!(page("<rt>lost<p>kept"), "kept");
    assert_eq!(page("<p><rt>lost</p>kept"), "kept");
}

#[test]
fn letters_with_names_and_numbers() {
    for (source, want) in [
        ("&lt;b&gt; &quot;&apos;&nbsp;x", "<b> \"' x"),
        ("caf&eacute; &Eacute;&euro;&hellip;&zwj;", "café É€…\u{200D}"),
        ("&#65;&#x1F98A;&#x1f98a &#8217;", "A🦊🦊 ’"),
        // Windows' numbers, and the sign left out.
        ("don&#146;t &#150; AT&ampT &lt3 a&nbspb", "don’t – AT&T <3 a b"),
        (
            "&unknown; &; & &# &#x; &#xZ; a&b=c &Lt; &apos",
            "&unknown; &; & &# &#x; &#xZ; a&b=c &Lt; &apos",
        ),
        (
            "&copy 2020 caf&eacute au &frac12cup &para &alpha",
            "© 2020 café au ½cup ¶ &alpha",
        ),
        ("&#0;&#xD800;&#x110000;", "\u{FFFD}\u{FFFD}\u{FFFD}"),
        ("&#99999999999;", "&#99999999999;"),
        ("&amp;lt;", "&lt;"),
        ("a&é;", "a&é;"),
    ] {
        assert_eq!(page(source), want, "{source}");
    }
}

#[test]
fn a_page_in_disorder_is_read_all_the_same() {
    for (source, want) in [
        ("", ""),
        ("no tags at all", "no tags at all"),
        ("1 < 2 and 3 > 2 <3", "1 < 2 and 3 > 2 <3"),
        ("a<", "a<"),
        ("a</", "a"),
        ("a</ b>c", "ac"),
        ("a<b", "a"),
        // It ends at the next `>`, or with the page.
        ("a<b title=\"x>c", "ac"),
        ("a<b title='x>c", "ac"),
        ("a<b c>d", "ad"),
        ("a<b title = 'x>y' >d", "ad"),
        ("a<b it's>c<i it's>d", "acd"),
        ("a<!-->b<!-- c -->d<!-- e", "abd"),
        ("a<!b>c<?d>e", "ace"),
        ("a<![CDATA[b]]>c", "ac"),
        ("a<script>b", "a"),
        ("a<script>b</scripts></SCRIPT >c", "ac"),
        ("a<script/>b</script>c", "ac"),
        ("<title>a<p>b", "a\nb"),
        ("</td></table></table><td>a</td>b", "a\tb"),
        ("<SCRIPT/x>a</script\n>b<style>c</style/>d", "bd"),
        // Names that only begin like these, or have a prefix, mean nothing in HTML.
        ("<script>a</script_b>c</script:d>e</script>f", "f"),
        (
            "<svg:style>a</svg:style>b <st1:address>c</st1:address> d",
            "ab c d",
        ),
        ("a<svg></svg><title/>b</title>c", "a\nb\nc"),
        ("a<svg/><title/>b</title>c", "a\nb\nc"),
        ("a<svg><svg></svg><style/></svg>b<style>c</style>d", "abd"),
        // From a page in XML that doesn't say so. With an end further on it is as in a browser.
        ("a<script src=x/><style/>b", "ab"),
        ("a<script src=x/>b</script>c", "ac"),
        // A script in a comment in a script.
        (
            "a<script><!-- w(\"<script src=x></script>\"); b //--></script>c",
            "ac",
        ),
        ("a<script><!-- b --> '<script>' </script>c", "ac"),
        ("a<script><!-- '<scripts>' </script>c", "ac"),
        ("a<style><!-- <style> </style>b", "ab"),
        ("a<!-- b --!>c<!-- d -->e<!--->f<!-- > -- > g --->h", "acefh"),
        (
            "a<iframe>b</iframe>c<object>d</object>e<noembed>f</noembed>g<noframes>h</noframes>i",
            "acegi",
        ),
        (
            "a<template>b<template>c</template>d</template>e</template>f",
            "aef",
        ),
        ("a<template>b", "a"),
        ("a<template><title>b</title></template>c", "ac"),
        (
            "a<template>b<template shadowrootmode=open>c</template>d</template>e",
            "ae",
        ),
        (
            "a<template data-shadowrootmode=x title='shadowrootmode'>b</template>c",
            "ac",
        ),
        (
            "a<table><tr><td>b<template><tr><td>c<p>d<title>e</title></table></template><td>f",
            "a\nb\tf",
        ),
        (
            "<p>a<template shadowrootmode=open>b<template>c</template>d</template>e",
            "abde",
        ),
        (
            "a<svg><style/><path/><title/></svg>b<svg/><title/>c</title>d",
            "ab\nc\nd",
        ),
        ("<é>a", "<é>a"),
        ("<svg><text><tspan>a</tspan>b</text><text>c</text></svg>", "ab\nc"),
    ] {
        assert_eq!(page(source), want, "{source}");
    }
}

/// By how it begins, whatever it is called.
#[test]
fn a_page_in_xml_is_read_by_xml_s_rules() {
    let start = "<?xml version='1.0'?><html xmlns='http://www.w3.org/1999/xhtml'>";
    let source = format!(
        "\n{start}<head><title>T</title><script src='a.js'/><style/></head><body>a<![CDATA[<b>]]></body>"
    );
    assert_eq!(page(&source), "T\na<b>");
    let source = format!(
        "{start}<h:head><h:title>T</h:title><h:script>a</h:script></h:head><h:p>b</h:p><s:style>c</style>d\
         <x:script><!-- '<script>' --></x:script>e"
    );
    assert_eq!(page(&source), "T\nb\nde");
    // Only that: many pages say so of themselves and aren't.
    let source =
        "<!DOCTYPE html PUBLIC '-//W3C//DTD XHTML 1.0 Strict//EN'><html xmlns='x'><script/>a</script>b";
    assert_eq!(page(source), "b");
}

#[test]
fn only_letters_that_are_known_are_read() {
    let refused = |bytes: &[u8]| html::read(bytes).unwrap_err();
    let latin = b"<meta charset=windows-1252><p>caf\xE9";
    assert_eq!(refused(latin), Skip::Encoding);
    for start in [
        "<meta charset=\"ISO-8859-1\">",
        "<META http-equiv=Content-Type content='text/html; charset=iso-8859-15'>",
        "<?xml version='1.0' encoding='windows-1251'?>",
        "<meta charset=iso8859-1>",
        "<meta charset=iso_8859-1>",
        "<!-- <meta charset=utf-8> --><meta name=charset-x content=a><meta charset = 'latin1'>",
    ] {
        assert_eq!(refused(format!("{start}é").as_bytes()), Skip::Encoding, "{start}");
        // Without any of its own letters it makes no difference.
        assert_eq!(page(&format!("{start}okapi")), "okapi", "{start}");
    }
    // Here it does: these write others with ASCII's.
    for name in ["shift_jis", "iso-2022-jp", "utf-7", "hz-gb-2312", "gb18030", "x"] {
        assert_eq!(
            refused(format!("<meta charset={name}>a").as_bytes()),
            Skip::Encoding,
            "{name}"
        );
    }
    for start in [
        "",
        "<meta charset=UTF-8>",
        "<meta charset='utf8'>",
        "<meta charset=unicode-1-1-utf-8>",
        "<meta charset=utf-16>",
        "<body><meta charset=x>",
        "<!-- <meta charset=x>",
    ] {
        assert!(html::read(format!("{start}é").as_bytes()).is_ok(), "{start}");
    }
    let mut marked = vec![0xFF, 0xFE];
    marked.extend("<meta charset=x><p>é".encode_utf16().flat_map(u16::to_le_bytes));
    assert_eq!(html::read(&marked), Ok(("é".into(), true)));
    assert_eq!(refused(b"\x89PNG\r\n\0\0"), Skip::Binary);
}

/// Each of these would take hours if every beginning had all that follows searched for its end,
/// whether there is one at the very end or not.
#[test]
fn a_page_made_to_be_slow_is_not() {
    const ENDS: &str = "\"'>--></title></iframe></script></template></table>x";
    let started = Instant::now();
    for piece in [
        "<a b=\"",
        "<a b='",
        "<a b=\"' c='\" ",
        "<!--",
        "<!--->",
        "<!-- --!",
        "<!-- -",
        "<svg><style/>",
        "<template>",
        "<script><!--<script>",
        "<x:title>",
        "<title/>",
        "<script/>",
        "<iframe/>",
        "</x:",
        "<!",
        "<",
        "</",
        "<a",
        "<title>",
        "<xmp><textarea><title>",
        "<script",
        "</script",
        "<title></titl",
        "&",
        "&#",
        "&#x",
        "&amp",
        "<table><td>",
        "<rt>",
        "<pre>",
        "<![CDATA[",
        "\u{AD}",
        "<a =\"\"",
        "<p>",
        "é<é",
    ] {
        let before = Instant::now();
        for (start, end) in [("", ""), ("", ENDS), ("<script><!--", ENDS), ("<?xml?>", ENDS)] {
            let source = format!("{start}{}{end}", piece.repeat((2 << 20) / piece.len()));
            let _ = html::read(source.as_bytes());
            let book = book(&[("a.xhtml", &source)]);
            let _ = epub::read(book.as_slice(), MAX_OFFICE);
        }
        assert!(
            before.elapsed() < Duration::from_secs(8),
            "{piece}: {:?}",
            before.elapsed()
        );
    }
    assert!(
        started.elapsed() < Duration::from_secs(60),
        "{:?}",
        started.elapsed()
    );
}

// ---- Books ----

/// A ZIP archive of these parts, as they are.
fn zip(parts: &[(&str, &[u8])]) -> Vec<u8> {
    let (mut bytes, mut list) = (Vec::new(), Vec::new());
    for (name, data) in parts {
        let at = bytes.len() as u32;
        let size = (data.len() as u32).to_le_bytes();
        let mut head = Vec::new();
        // Version, flags, method, time, checksum, both sizes, and the lengths of the names.
        head.extend([20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        head.extend([size, size].concat());
        head.extend((name.len() as u16).to_le_bytes());
        head.extend([0, 0]);
        bytes.extend(b"PK\x03\x04");
        bytes.extend(&head);
        bytes.extend(name.as_bytes());
        bytes.extend(*data);
        list.extend(b"PK\x01\x02\x14\0");
        list.extend(&head);
        list.extend([0; 10]);
        list.extend(at.to_le_bytes());
        list.extend(name.as_bytes());
    }
    let count = (parts.len() as u16).to_le_bytes();
    let at = (bytes.len() as u32).to_le_bytes();
    let size = (list.len() as u32).to_le_bytes();
    bytes.extend(list);
    bytes.extend(b"PK\x05\x06\0\0\0\0");
    bytes.extend([count, count].concat());
    bytes.extend([size, at].concat());
    bytes.extend([0, 0]);
    bytes
}

const CONTAINER: &str = "<?xml version='1.0'?><container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'>\
    <rootfiles><rootfile full-path='OEBPS/content.opf' media-type='application/oebps-package+xml'/>\
    <rootfile full-path='other.opf' media-type='application/oebps-package+xml'/></rootfiles></container>";

/// A book's list with `items` (id, link, type) and the ids in `order`.
fn list(items: &[(&str, &str, &str)], order: &[&str]) -> String {
    let items = items
        .iter()
        .map(|(id, link, kind)| format!("<opf:item id='{id}' href='{link}' media-type='{kind}'/>"));
    let order = order.iter().map(|id| format!("<opf:itemref idref='{id}'/>"));
    format!(
        "<opf:package xmlns:opf='http://www.idpf.org/2007/opf'><opf:metadata><dc:title>The Heron &amp; I</dc:title>\
         <dc:creator>Ada Moss</dc:creator><dc:language>en</dc:language></opf:metadata><opf:manifest>{}</opf:manifest>\
         <opf:spine>{}</opf:spine></opf:package>",
        items.collect::<String>(),
        order.collect::<String>()
    )
}

const XHTML: &str = "application/xhtml+xml";

/// A book of these pages, in this order.
fn book(pages: &[(&str, &str)]) -> Vec<u8> {
    let items: Vec<_> = pages.iter().map(|(name, _)| (*name, *name, XHTML)).collect();
    let order: Vec<_> = pages.iter().map(|(name, _)| *name).collect();
    let list = list(&items, &order);
    let names: Vec<_> = pages.iter().map(|(name, _)| format!("OEBPS/{name}")).collect();
    let mut parts = vec![
        ("mimetype", &b"application/epub+zip"[..]),
        ("META-INF/container.xml", CONTAINER.as_bytes()),
        ("OEBPS/content.opf", list.as_bytes()),
    ];
    parts.extend(
        names
            .iter()
            .zip(pages)
            .map(|(name, (_, text))| (name.as_str(), text.as_bytes())),
    );
    zip(&parts)
}

fn read_book(bytes: &[u8]) -> Result<(String, bool), Skip> {
    epub::read(bytes, MAX_OFFICE)
}

#[test]
fn a_book_is_its_title_its_author_and_its_chapters_in_order() {
    let list = list(
        &[
            ("two", "text/two.html", XHTML),
            ("css", "a.css", "text/css"),
            ("one", "text/part%20one.xhtml#start", XHTML),
            ("cover", "cover.svg", "image/svg+xml"),
            ("notes", "../notes.htm", "text/html"),
            ("unused", "unused.html", XHTML),
        ],
        &["cover", "one", "two", "one", "missing", "notes"],
    );
    let one = "<?xml version='1.0' encoding='UTF-8'?><!DOCTYPE html [<!ENTITY okapi 'an okapi'>]>\
        <html xmlns='http://www.w3.org/1999/xhtml'><head><title/><script src='a.js'/><style/></head>\
        <body><p>One&nbsp;&okapi;<![CDATA[ <b> &amp;]]></p></body></html>";
    let bytes = zip(&[
        ("META-INF/container.xml", CONTAINER.as_bytes()),
        ("other.opf", b"<package/>"),
        ("OEBPS/content.opf", list.as_bytes()),
        ("OEBPS/a.css", b"p { color: red }"),
        (
            "OEBPS/text/two.html",
            b"<title>The Heron</title><h1>Two</h1><p>herons",
        ),
        ("OEBPS/text/part one.xhtml", one.as_bytes()),
        ("OEBPS/unused.html", b"unused"),
        ("notes.htm", b"notes"),
    ]);
    assert_eq!(
        read_book(&bytes),
        Ok((
            "The Heron & I\nAda Moss\nOne &okapi; <b> &amp;\nTwo\nherons\nnotes".into(),
            true
        ))
    );
}

#[test]
fn a_book_without_a_chapter_keeps_the_others() {
    let bytes = book(&[
        ("a", "one"),
        ("b", "<meta charset='windows-1252'>\u{E9}"),
        ("c", "three"),
    ]);
    assert_eq!(
        read_book(&bytes),
        Ok(("The Heron & I\nAda Moss\none\nthree".into(), false))
    );
    // A shop's lock: nothing of it is text. Fonts are locked in books that can be read.
    let lock = |parts: &[&str]| {
        let parts = parts
            .iter()
            .map(|p| format!("<enc:EncryptedData><enc:CipherReference URI='{p}'/></enc:EncryptedData>"));
        format!("<encryption>{}</encryption>", parts.collect::<String>())
    };
    let list = list(&[("a", "a%20b", XHTML), ("b", "b", XHTML)], &["a", "b"]);
    let locked = |lock: String| {
        read_book(&zip(&[
            ("META-INF/container.xml", CONTAINER.as_bytes()),
            ("META-INF/encryption.xml", lock.as_bytes()),
            ("OEBPS/content.opf", list.as_bytes()),
            ("OEBPS/a b", b"one"),
            ("OEBPS/b", b"two"),
        ]))
    };
    let title = "The Heron & I\nAda Moss\n";
    assert_eq!(
        locked(lock(&["OEBPS/font.otf"])),
        Ok((format!("{title}one\ntwo"), true))
    );
    assert_eq!(locked(lock(&["OEBPS/a%20b"])), Ok((format!("{title}two"), false)));
    assert_eq!(locked(lock(&["OEBPS/a%20b", "OEBPS/b"])), Err(Skip::Locked));
}

#[test]
fn what_isn_t_a_book_is_skipped() {
    let part = |name: &'static str, text: &'static str| (name, text.as_bytes());
    let container = part("META-INF/container.xml", CONTAINER);
    for (what, bytes) in [
        ("nothing", vec![]),
        ("text", b"PK\x03\x04 and more".to_vec()),
        ("another archive", zip(&[part("a.txt", "a")])),
        ("no list", zip(&[container])),
        (
            "a list of nothing",
            zip(&[container, part("OEBPS/content.opf", "<package/>")]),
        ),
        ("no chapters", book(&[])),
        (
            "no book in it",
            zip(&[part("META-INF/container.xml", "<container/>")]),
        ),
    ] {
        assert_eq!(read_book(&bytes), Err(Skip::Binary), "{what}");
    }
    assert_eq!(epub::read(book(&[("a", "b")]).as_slice(), 100), Err(Skip::TooBig));
}

/// Comics are made like this. A title alone would make them look read.
#[test]
fn a_book_of_pictures_is_skipped_and_one_with_some_is_whole() {
    let picture = "<html><head><title>1</title></head><body><img src='1.jpg' alt='x'/></body></html>";
    assert_eq!(
        read_book(&book(&[("a", picture), ("b", picture)])),
        Err(Skip::NoText)
    );
    let text = "The Heron & I\nAda Moss\none";
    assert_eq!(
        read_book(&book(&[("a", picture), ("b", "one")])),
        Ok((text.into(), true))
    );
}

/// Links as tools write them: one that is the part's name as it is, and one page under two names.
#[test]
fn links_are_found_as_they_are_written_too() {
    let items = [
        ("a", "a%20b.html", XHTML),
        ("b", "c.html", XHTML),
        ("c", "c.html#two", XHTML),
    ];
    let list = list(&items, &["a", "b", "c"]);
    let container = CONTAINER.replace("OEBPS/content.opf", "OE%20#1/content.opf");
    let read = |lock: &str| {
        read_book(&zip(&[
            ("META-INF/container.xml", container.as_bytes()),
            (
                "META-INF/encryption.xml",
                format!("<x><CipherReference URI='{lock}'/></x>").as_bytes(),
            ),
            ("OE%20#1/content.opf", list.as_bytes()),
            ("OE%20#1/a%20b.html", b"one"),
            ("OE%20#1/c.html", b"two"),
        ]))
    };
    let title = "The Heron & I\nAda Moss\n";
    assert_eq!(read("x"), Ok((format!("{title}one\ntwo"), true)));
    assert_eq!(read("OE%20#1/a%20b.html"), Ok((format!("{title}two"), false)));
}

/// Larger than any that a person wrote: the others are still read.
#[test]
fn a_chapter_that_is_too_large_is_left_out() {
    let large = " ".repeat(MAX_FILE as usize) + "a";
    let got = read_book(&book(&[("a", &large), ("b", "one")]));
    assert_eq!(got, Ok(("The Heron & I\nAda Moss\none".into(), false)));
}

/// A list that names a chapter over and over, or a million of them.
#[test]
fn a_book_that_is_too_much_ends_early() {
    let started = Instant::now();
    let many: Vec<String> = (0..100_000).map(|i| format!("p{i}")).collect();
    let items: Vec<_> = many.iter().map(|id| (id.as_str(), "a", XHTML)).collect();
    let order: Vec<_> = many.iter().map(String::as_str).collect();
    for list in [list(&items, &order), list(&[("a", "a", XHTML)], &["a"; 200_000])] {
        let bytes = zip(&[
            ("META-INF/container.xml", CONTAINER.as_bytes()),
            ("OEBPS/content.opf", list.as_bytes()),
            ("OEBPS/a", b"once"),
        ]);
        let (text, _) = read_book(&bytes).unwrap();
        assert!(text.matches("once").count() <= 10_000);
    }
    // As many names as an archive may have, and as many links that are none of them.
    let long = "x".repeat(700);
    let names: Vec<String> = (0..9_990).map(|i| format!("{long}{i}")).collect();
    let links: Vec<String> = (0..9_990).map(|i| format!("{long}{i}y")).collect();
    let items: Vec<_> = links.iter().map(|l| (l.as_str(), l.as_str(), XHTML)).collect();
    let order: Vec<_> = links.iter().map(String::as_str).collect();
    let list = list(&items, &order);
    let mut parts = vec![
        ("META-INF/container.xml", CONTAINER.as_bytes()),
        ("OEBPS/content.opf", list.as_bytes()),
    ];
    parts.extend(names.iter().map(|name| (name.as_str(), &b""[..])));
    assert_eq!(read_book(&zip(&parts)), Err(Skip::Binary));

    let long = "word ".repeat(MAX_READ / 5 + 10);
    let (text, whole) = read_book(&book(&[("a", &long), ("b", "last")])).unwrap();
    assert!(!whole && text.len() <= MAX_READ + 4, "{}", text.len());
    assert!(
        started.elapsed() < Duration::from_secs(20),
        "{:?}",
        started.elapsed()
    );
}

/// Changes at random places: no panic, and an answer in time.
#[test]
fn random_changes_never_break_the_readers() {
    let mut seed = 0x5EED_u64;
    let mut random = |below: usize| {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        (seed % below as u64) as usize
    };
    let source = "<!DOCTYPE html [<!ENTITY a 'b'>]><title>a</title><table><tr><td title=\"b'\">c&eacute;&#146;<ruby>d<rt>e</rt>\
        </ruby></table><pre>f\n</pre><script>g</script><!-- h --><![CDATA[i]]><textarea>j</textarea>";
    let signs = b"<>/!-&;#\"'= ]x\0\xC3";
    let started = Instant::now();
    let mut n = 0;
    while n < 3_000 || (started.elapsed() < Duration::from_secs(3) && n < 100_000) {
        n += 1;
        let mut bytes = if n % 2 == 0 {
            source.as_bytes().to_vec()
        } else {
            book(&[("a", source)])
        };
        for _ in 0..=random(6) {
            let at = random(bytes.len());
            match random(3) {
                0 => bytes[at] = signs[random(signs.len())],
                1 => bytes.insert(at, signs[random(signs.len())]),
                _ => drop(bytes.remove(at)),
            }
        }
        let _ = html::read(&bytes);
        let _ = read_book(&bytes);
    }
}

// ---- In the helper ----

fn helper() -> Worker {
    let mut command = Command::new(env!("CARGO_BIN_EXE_vesper-search"));
    command.arg("extract-worker");
    Worker::start(command, HELLO_TIME).unwrap()
}

fn all(text: &str) -> Outcome {
    Outcome::Text {
        text: text.into(),
        partial: false,
    }
}

#[test]
fn the_helper_reads_many_pages_and_one_book() {
    let dir = TempDir::new();
    let write = |name: &str, bytes: &[u8]| {
        fs::write(dir.path(name), bytes).unwrap();
        File::open(dir.path(name)).unwrap()
    };
    let mut worker = helper();
    let first = write("a.html", b"<title>Heron</title><p>by the river");
    assert_eq!(
        worker.read(&first, Group::Html, FILE_TIME),
        all("Heron\nby the river")
    );
    // All the text is at the end of a page that begins with much else.
    let late = format!("<style>{}</style><p>late", "x".repeat(2 * MAX_READ));
    assert_eq!(
        worker.read(&write("b.html", late.as_bytes()), Group::Html, FILE_TIME),
        all("late")
    );
    let big = File::create(dir.path("c.html")).unwrap();
    big.set_len(MAX_FILE + 1).unwrap();
    let big = File::open(dir.path("c.html")).unwrap();
    assert_eq!(
        worker.read(&big, Group::Html, FILE_TIME),
        Outcome::Skipped(Skip::TooBig)
    );
    let long = write("d.html", "word ".repeat(MAX_TEXT / 5 + 10).as_bytes());
    let Outcome::Text { text, partial } = worker.read(&long, Group::Html, FILE_TIME) else {
        panic!("no text");
    };
    assert!(partial && text.len() <= MAX_TEXT && text.ends_with("word"));

    let file = write("a.epub", &book(&[("a", "<p>one")]));
    assert_eq!(
        worker.read(&file, Group::Ebook, FILE_TIME),
        all("The Heron & I\nAda Moss\none")
    );
    // It may have been taken over.
    assert_eq!(worker.read(&first, Group::Html, FILE_TIME), Outcome::NotTried);
}

/// A table of passwords, whatever is above it; and a key.
#[test]
fn passwords_in_pages_are_noticed() {
    let dir = TempDir::new();
    let table = "<h1>Ours</h1><table><tr><th>Site<th>User name<th>Password<tr><td>x<td>bob<td>secret</table>";
    let key = format!("<pre>-----BEGIN {} KEY-----\nMII</pre>", "PRIVATE");
    let words = "<p>How to change a user's password";
    let mut worker = helper();
    for (text, secret) in [(table, true), (&key, true), (words, false)] {
        fs::write(dir.path("a"), text).unwrap();
        let got = worker.read(&File::open(dir.path("a")).unwrap(), Group::Html, FILE_TIME);
        assert_eq!(got == Outcome::Skipped(Skip::Secret), secret, "{text}: {got:?}");
        fs::write(dir.path("a"), book(&[("a", text)])).unwrap();
        let got = helper().read(&File::open(dir.path("a")).unwrap(), Group::Ebook, FILE_TIME);
        assert_eq!(got == Outcome::Skipped(Skip::Secret), secret, "{text}: {got:?}");
    }
}

/// Real files: `VESPER_PAGES=folder` has the pages and books in it read, and writes the text of
/// each beside it.
#[test]
fn files_of_your_own() {
    let Some(folder) = std::env::var_os("VESPER_PAGES") else {
        return;
    };
    let (mut read, mut slowest) = (0, Duration::ZERO);
    for entry in fs::read_dir(Path::new(&folder)).unwrap() {
        let path = entry.unwrap().path();
        let started = Instant::now();
        let got = match path.extension().and_then(|e| e.to_str()) {
            Some("epub") => epub::read(&File::open(&path).unwrap(), MAX_OFFICE),
            Some("html") => html::read(&fs::read(&path).unwrap()),
            _ => continue,
        };
        slowest = slowest.max(started.elapsed());
        read += 1;
        match got {
            Ok((text, _)) => fs::write(path.with_extension("text"), text).unwrap(),
            Err(why) => println!("{}: {why:?}", path.display()),
        }
    }
    println!("{read} read, the slowest in {slowest:?}");
}
