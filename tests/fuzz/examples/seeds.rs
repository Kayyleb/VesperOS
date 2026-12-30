//! seeds.rs
//!
//! What the fuzzer begins with: `seeds FOLDER` writes a folder of inputs for each target, made of
//! the documents of the tests, and `words.dict`, the names that the readers look for.
//!
//! Author: Kayyleb
//! Created: 2026-12-30
//! License: GPL-3.0-or-later

use std::collections::BTreeSet;
use std::io::{Read, Result};
use std::path::{Path, PathBuf};
use std::{env, fs};

use vesper_search::extract::MAX_OFFICE;
use vesper_search::zip::Zip;
use vesper_search_fuzz::END;

const BOOK: &str = "META-INF/container.xml\n<container><rootfiles><rootfile full-path='a/b.opf' \
media-type='application/oebps-package+xml'/></rootfiles></container>\u{0}a/b.opf\n<package><metadata>\
<dc:title xmlns:dc='x'>Title</dc:title></metadata><manifest><item id='i' href='c%20d.xhtml' \
media-type='application/xhtml+xml'/></manifest><spine><itemref idref='i'/></spine></package>\u{0}a/c d.xhtml\n\
<html xmlns='http://www.w3.org/1999/xhtml'><body><h1>One</h1><p>Text &amp; more</p></body></html>\u{0}\
META-INF/encryption.xml\n<encryption><EncryptedData><CipherData><CipherReference URI='a/x'/></CipherData>\
</EncryptedData></encryption>";

const PAGES: [&str; 4] = [
    "<!DOCTYPE html><html><head><title>T</title><meta charset=utf-8><style>a{}</style><script>b('</p>')</script>\
     </head><body><p>One &amp; two &#233; &eacute;<br>three<table><tr><td>a<td>b</table><!-- c --><textarea>d</textarea>",
    "<?xml version='1.0'?><html xmlns='http://www.w3.org/1999/xhtml'><head><title>T</title></head><body>a<![CDATA[<b>]]>",
    "<svg><text><tspan>a</tspan>b</text></svg><template shadowrootmode=open>c<template>d</template></template>",
    "<meta http-equiv=content-type content='text/html; charset=windows-1252'><a title='x>y' hidden>caf\u{e9}</a>",
];

const TEXTS: [&[u8]; 5] = [
    "Grüße, 東京都 and ไทย\r\nsecond line\ttab\n".as_bytes(),
    b"\xEF\xBB\xBFwith a mark",
    b"\xFF\xFEa\0b\0\n\0",
    b"\xFE\xFF\0a\0b",
    b"caf\xE9 in one byte each\x0Cnext page\x0C",
];

/// The parts of an archive with XML in them, as `vesper_search_fuzz::archive` puts them together.
fn parts(file: &[u8]) -> Option<Vec<u8>> {
    let zip = Zip::open(file, file.len() as u64).ok()?;
    let mut out = Vec::new();
    for (number, name) in zip.names().enumerate() {
        if name != b"mimetype" && !name.ends_with(b".xml") && !name.ends_with(b".rels") {
            continue;
        }
        let mut data = Vec::new();
        // Themes and styles are long, and all alike.
        let read = zip.member(number)?.take(20_000).read_to_end(&mut data);
        if read.is_err() || data.len() == 20_000 || data.contains(&END) {
            continue;
        }
        out.extend(name);
        out.push(b'\n');
        out.extend(data);
        out.push(END);
    }
    Some(out)
}

/// The names in the source of a reader: what is between quotes.
fn words(source: &str) -> impl Iterator<Item = &str> {
    let fits = |s: &&str| (2..40).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_graphic() && b != b'\\');
    source
        .lines()
        .filter(|l| !l.trim_start().starts_with("//"))
        .flat_map(move |l| l.split('"').skip(1).step_by(2).filter(fits))
}

fn main() -> Result<()> {
    let to = PathBuf::from(env::args_os().nth(1).expect("seeds FOLDER"));
    let search = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../src/vesper-search");
    let write = |target: &str, name: &str, bytes: &[u8]| {
        let folder = to.join(target);
        fs::create_dir_all(&folder)?;
        fs::write(folder.join(name), bytes)
    };
    for file in fs::read_dir(search.join("tests/office"))? {
        let file = file?;
        let name = file.file_name().into_string().expect("a plain name");
        if name.ends_with(".py") || name.ends_with(".md") {
            continue;
        }
        let bytes = fs::read(file.path())?;
        assert!(bytes.len() as u64 <= MAX_OFFICE);
        if let Some(parts) = parts(&bytes) {
            write("parts", &name, &parts)?;
        }
        write("archive", &name, &bytes)?;
    }
    let book: Vec<u8> = BOOK.bytes().map(|b| if b == 0 { END } else { b }).collect();
    write("parts", "book", &book)?;
    write("archive", "book", &vesper_search_fuzz::archive(&book))?;
    // The other documents are so long that their end is never at the start.
    write("archive", "empty", &vesper_search_fuzz::archive(b""))?;
    for (i, page) in PAGES.iter().enumerate() {
        write("page", &format!("page{i}"), page.as_bytes())?;
    }
    for (i, text) in TEXTS.iter().enumerate() {
        write("text", &format!("text{i}"), text)?;
    }
    let mut names = BTreeSet::new();
    for reader in ["office", "epub", "html"] {
        let source = fs::read_to_string(search.join(format!("src/{reader}.rs")))?;
        names.extend(words(&source).map(String::from));
    }
    let dict: String = names.iter().map(|n| format!("\"{n}\"\n")).collect();
    fs::write(to.join("words.dict"), dict)
}
