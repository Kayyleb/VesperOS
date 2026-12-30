//! office.rs
//!
//! The reader for office documents: the text of Word, Excel, PowerPoint and LibreOffice files.
//! Runs in the locked-down helper (`extract_worker`), on bytes from anywhere.
//!
//! What a file is, its content says, not its name: a ZIP archive with OpenDocument's or
//! Microsoft's parts in it, or OpenDocument in one XML file. Of the parts only those with text are
//! read, each by a small table that says which elements hold text and which end a line. Nothing
//! that a document refers to is ever opened, and entities of its own (`<!ENTITY`) are ignored.
//!
//! The text is in lines and, for tables, in cells with tabs between: that is what a result
//! shows around a match, and how a table of passwords is noticed
//! ([`crate::never_read::secret_table`]).
//!
//! Author: Kayyleb
//! Created: 2026-12-27
//! License: GPL-3.0-or-later

use std::io::{BufRead, BufReader, Read};

use quick_xml::Reader;
use quick_xml::events::{BytesStart, Event};

use crate::extract::{MAX_READ, Skip};
use crate::zip::{MAX_MEMBER, Source, Zip, holds, size_of};

/// How the files start in which Microsoft's programs put a document with a password, and its old
/// formats too.
const COMPOUND: [u8; 4] = [0xD0, 0xCF, 0x11, 0xE0];
/// What such a file calls the document in it, as it is written there.
const LOCKED_PART: &str = "EncryptedPackage";

/// Elements inside each other. Real documents have a few dozen.
const MAX_DEPTH: usize = 256;

/// The text of the office document in `source`, at most `most` bytes long, and whether that is
/// all of it. Up to [`MAX_READ`] bytes, or a letter more: what is kept is for the caller to cut.
pub fn read(source: &(impl Source + ?Sized), most: u64) -> Result<(String, bool), Skip> {
    let size = size_of(source, most)
        .map_err(|_| Skip::Unreadable)?
        .ok_or(Skip::TooBig)?;
    let mut start = [0; 4];
    source.read_at(&mut start, 0).map_err(|_| Skip::Unreadable)?;
    let mut out = Out::default();
    let how = if start == *b"PK\x03\x04" {
        let zip = Zip::open(source, size)?;
        let how = archive(&zip, &mut out);
        if zip.is_unreadable() {
            return Err(Skip::Unreadable);
        }
        how?
    } else if start == COMPOUND {
        let name: Vec<u8> = LOCKED_PART.encode_utf16().flat_map(u16::to_le_bytes).collect();
        return Err(match holds(source, &name) {
            Ok(true) => Skip::Locked,
            Ok(false) => Skip::Binary,
            Err(_) => Skip::Unreadable,
        });
    } else {
        let all = || BufReader::new(All { source, at: 0 }.take(MAX_MEMBER));
        // One XML file, as LibreOffice writes `.fodt`.
        let (name, mime) = root(all()).ok_or(Skip::Binary)?;
        if name != b"document" || !mime.starts_with(OPEN_DOCUMENT) {
            return Err(Skip::Binary);
        }
        let rule = if mime.contains(".text") {
            open_document_styles
        } else {
            open_document_rule(&mime)
        };
        walk(all(), &mut out, rule)
    };
    if out.text.is_empty() && how == Walked::Broken {
        return Err(Skip::Binary);
    }
    Ok((out.text, how == Walked::All))
}

/// What the types of all OpenDocument files start with.
const OPEN_DOCUMENT: &str = "application/vnd.oasis.opendocument.";

/// A source from start to end.
struct All<'a, S: ?Sized> {
    source: &'a S,
    at: u64,
}

impl<S: Source + ?Sized> Read for All<'_, S> {
    fn read(&mut self, into: &mut [u8]) -> std::io::Result<usize> {
        let n = self.source.read_at(into, self.at)?;
        self.at += n as u64;
        Ok(n)
    }
}

/// How far a part was read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Walked {
    All,
    /// There is enough text.
    Full,
    /// It ends too early, isn't XML, or goes too deep. What was read until there counts.
    Broken,
}

impl Walked {
    /// Of two parts, the one that says more about the whole.
    fn and(self, other: Walked) -> Walked {
        if self == Walked::All { other } else { self }
    }
}

// ---- Which parts ----

fn archive<S: Source + ?Sized>(zip: &Zip<'_, S>, out: &mut Out) -> Result<Walked, Skip> {
    let part = |name: &[u8]| zip.member(zip.find(name)?).map(BufReader::new);
    if let Some(mime) = part(b"mimetype") {
        let mut kind = String::new();
        // An error leaves it empty or cut.
        let _ = mime.take(100).read_to_string(&mut kind);
        if !kind.starts_with(OPEN_DOCUMENT) {
            return Err(Skip::Binary);
        }
        // Not there, or encrypted: then it isn't XML. The archive's own list says which.
        let content = || part(b"content.xml").ok_or(Skip::Binary);
        if !content().is_ok_and(|c| root(c).is_some_and(|(name, _)| name == b"document-content")) {
            let locked = part(b"META-INF/manifest.xml").is_some_and(names_a_key);
            return Err(if locked { Skip::Locked } else { Skip::Binary });
        }
        let mut how = walk(content()?, out, open_document_rule(&kind));
        // Headers and footers. A presentation has only "Click to add text" there.
        if kind.contains(".text") && how == Walked::All {
            how = part(b"styles.xml").map_or(how, |p| walk(p, out, open_document_styles));
        }
        return Ok(how);
    }
    // Microsoft's: the package says which part is the document, and that one what it is.
    let main = document_part(part(b"_rels/.rels").ok_or(Skip::Binary)?).ok_or(Skip::Binary)?;
    let folder = main.rfind('/').map_or("", |i| &main[..=i]);
    let number = zip.find(main.as_bytes()).ok_or(Skip::Binary)?;
    let first = zip.member(number).ok_or(Skip::Binary)?;
    let kind = root(BufReader::new(first)).map(|(name, _)| name);
    match kind.as_deref() {
        Some(b"document") => {
            let mut parts = vec![number];
            for name in ["header", "footer", "footnotes", "endnotes"] {
                parts.extend(numbered(zip, &format!("{folder}{name}")));
            }
            parts.extend(comments(zip, folder));
            parts.extend(drawn(zip, folder));
            Ok(walk_all(zip, &parts, out))
        }
        Some(b"presentation") => {
            let mut parts = numbered(zip, &format!("{folder}slides/slide"));
            parts.extend(numbered(zip, &format!("{folder}notesSlides/notesSlide")));
            parts.extend(comments(zip, folder));
            parts.extend(drawn(zip, folder));
            Ok(walk_all(zip, &parts, out))
        }
        Some(b"workbook") => Ok(workbook(zip, &main, folder, out)),
        _ => Err(Skip::Binary),
    }
}

/// The parts with the words in diagrams (SmartArt) and charts.
fn drawn<S: Source + ?Sized>(zip: &Zip<'_, S>, folder: &str) -> Vec<usize> {
    let mut parts = numbered(zip, &format!("{folder}diagrams/data"));
    parts.extend(numbered(zip, &format!("{folder}charts/chart")));
    parts
}

/// The parts with comments, which every program calls something else: `comments.xml`,
/// `comments1.xml`, `comments/comment1.xml` and `comments/modernComment_100_0.xml`.
fn comments<S: Source + ?Sized>(zip: &Zip<'_, S>, folder: &str) -> Vec<usize> {
    parts(zip, &format!("{folder}comments")).map(|(i, _)| i).collect()
}

/// The numbers of the parts whose names start with `start` and end with `.xml`, and what is in
/// between.
fn parts<'a, S: Source + ?Sized>(
    zip: &'a Zip<'_, S>,
    start: &'a str,
) -> impl Iterator<Item = (usize, &'a [u8])> {
    zip.names().enumerate().filter_map(|(i, name)| {
        let (first, rest) = name.split_at_checked(start.len())?;
        let (between, end) = rest.split_at_checked(rest.len().checked_sub(4)?)?;
        let fits = first.eq_ignore_ascii_case(start.as_bytes()) && end.eq_ignore_ascii_case(b".xml");
        fits.then_some((i, between))
    })
}

/// The parts called `start`, a number or none, and `.xml`, in the order of their numbers.
fn numbered<S: Source + ?Sized>(zip: &Zip<'_, S>, start: &str) -> Vec<usize> {
    let mut parts: Vec<(u32, usize)> = parts(zip, start)
        .filter_map(|(i, number)| {
            let number = std::str::from_utf8(number).ok()?;
            let number = if number.is_empty() {
                0
            } else {
                number.parse().ok()?
            };
            Some((number, i))
        })
        .collect();
    parts.sort_unstable();
    parts.into_iter().map(|(_, i)| i).collect()
}

/// Reads Microsoft's `parts` one after the other.
fn walk_all<S: Source + ?Sized>(zip: &Zip<'_, S>, parts: &[usize], out: &mut Out) -> Walked {
    let mut how = Walked::All;
    for &number in parts {
        let part = zip.member(number).map(BufReader::new);
        how = how.and(part.map_or(Walked::Broken, |p| walk(p, out, office_open)));
        if out.is_full() {
            return Walked::Full;
        }
        out.gap('\n');
    }
    how
}

/// The part that is the document, by the package's relations.
fn document_part(relations: impl BufRead) -> Option<String> {
    let mut xml = Xml::new(relations);
    while let Ok(Some(event)) = xml.next() {
        let (Event::Start(e) | Event::Empty(e)) = event else {
            continue;
        };
        if e.local_name().as_ref() == b"Relationship"
            && attribute(&e, b"Type").is_some_and(|t| t.ends_with("/officeDocument"))
        {
            return attribute(&e, b"Target").map(|t| t.trim_start_matches('/').to_string());
        }
    }
    None
}

/// The name of a part's outermost element, and its attribute `mimetype`.
fn root(part: impl BufRead) -> Option<(Vec<u8>, String)> {
    let mut xml = Xml::new(part);
    loop {
        if let Event::Start(e) | Event::Empty(e) = xml.next().ok()?? {
            let mime = attribute(&e, b"mimetype").unwrap_or_default();
            return Some((e.local_name().as_ref().to_vec(), mime));
        }
    }
}

/// Whether an OpenDocument's list says of a part how it is encrypted.
fn names_a_key(list: impl BufRead) -> bool {
    let mut xml = Xml::new(list);
    while let Ok(Some(event)) = xml.next() {
        if let Event::Start(e) | Event::Empty(e) = event {
            if e.local_name().as_ref() == b"encryption-data" {
                return true;
            }
        }
    }
    false
}

// ---- XML ----

/// The events of an XML file, for as long as it is sound and not too deep.
pub(crate) struct Xml<R> {
    reader: Reader<R>,
    buf: Vec<u8>,
    depth: usize,
}

impl<R: BufRead> Xml<R> {
    pub(crate) fn new(from: R) -> Xml<R> {
        let mut reader = Reader::from_reader(from);
        let config = reader.config_mut();
        // Text goes by the elements' starts; a wrong end does no harm.
        config.check_end_names = false;
        config.allow_dangling_amp = true;
        Xml {
            reader,
            buf: Vec::new(),
            depth: 0,
        }
    }

    /// The next event; None at the end, an error if that comes too early.
    pub(crate) fn next(&mut self) -> Result<Option<Event<'_>>, ()> {
        self.buf.clear();
        let event = self.reader.read_event_into(&mut self.buf).map_err(|_| ())?;
        match &event {
            Event::Start(_) if self.depth == MAX_DEPTH => return Err(()),
            Event::Start(_) => self.depth += 1,
            Event::End(_) => self.depth = self.depth.checked_sub(1).ok_or(())?,
            Event::Eof => return if self.depth == 0 { Ok(None) } else { Err(()) },
            _ => {}
        }
        Ok(Some(event))
    }
}

/// The value of the attribute `name`, whatever its prefix.
pub(crate) fn attribute(element: &BytesStart<'_>, name: &[u8]) -> Option<String> {
    let mut all = element.attributes();
    // Whether one is there twice isn't asked: that takes long if there are many.
    let found = all
        .with_checks(false)
        .flatten()
        .find(|a| a.key.local_name().as_ref() == name)?;
    let value = String::from_utf8_lossy(&found.value);
    let mut parts = value.split('&');
    let mut plain = parts.next().unwrap_or_default().to_string();
    for part in parts {
        match part.split_once(';') {
            Some((name, rest)) => {
                plain.extend(reference(name));
                plain.push_str(rest);
            }
            None => plain.push_str(part),
        }
    }
    Some(plain)
}

/// What `&name;` stands for. XML has five names; those that a document makes up aren't followed.
fn reference(name: &str) -> Option<char> {
    match name {
        "amp" => Some('&'),
        "lt" => Some('<'),
        "gt" => Some('>'),
        "quot" => Some('"'),
        "apos" => Some('\''),
        _ => {
            let number = name.strip_prefix('#')?;
            let number = match number.strip_prefix(['x', 'X']) {
                Some(hex) => u32::from_str_radix(hex, 16),
                None => number.parse(),
            };
            char::from_u32(number.ok()?)
        }
    }
}

/// The letters of an event, if it is text.
pub(crate) fn letters(event: &Event<'_>, mut to: impl FnMut(&str)) {
    match event {
        Event::Text(t) => to(&String::from_utf8_lossy(t)),
        Event::CData(t) => to(&String::from_utf8_lossy(t)),
        Event::GeneralRef(r) => {
            let c = std::str::from_utf8(r).ok().and_then(reference);
            to(c.unwrap_or(' ').encode_utf8(&mut [0; 4]));
        }
        _ => {}
    }
}

// ---- Text ----

/// The text so far. Between words there is one space, or one tab, or one new line.
#[derive(Default)]
pub(crate) struct Out {
    pub(crate) text: String,
    gap: Option<char>,
}

impl Out {
    pub(crate) fn push(&mut self, letters: &str) {
        for c in letters.chars() {
            if self.is_full() {
                return;
            }
            if c.is_whitespace() || c.is_control() {
                self.gap(' ');
                continue;
            }
            self.text.extend(self.gap.take());
            self.text.push(c);
        }
    }

    /// Something ends here: a word, a cell or a line. The largest counts.
    pub(crate) fn gap(&mut self, c: char) {
        let rank = |c| " \t\n".find(c);
        if !self.text.is_empty() && self.gap.and_then(rank) < rank(c) {
            self.gap = Some(c);
        }
    }

    pub(crate) fn is_full(&self) -> bool {
        self.text.len() >= MAX_READ
    }
}

/// What an element means for the text.
enum Rule {
    /// Nothing: it is as what is around it.
    Same,
    /// Its text counts.
    Text,
    /// Nothing in it counts.
    Skip,
    /// It stands for this, or for a space if this is no letter and in a cell.
    Put(char),
    /// A line ends with it, or a word if that is in a cell.
    Line,
    /// Both.
    TextLine,
    /// Between tabs, also in a table in another one's cell, which may have text before it.
    Cell,
    Row,
    /// Its name is a line of its own.
    Named,
    /// Its own text doesn't count, but that of lines in it does.
    Aside,
}

struct Level {
    text: bool,
    cell: bool,
    end: Option<char>,
}

/// Reads one part by `rule`, which is given the elements' names without their prefixes.
fn walk(part: impl BufRead, out: &mut Out, rule: fn(&[u8]) -> Rule) -> Walked {
    let mut xml = Xml::new(part);
    let mut levels = Vec::new();
    // How many levels up what is skipped began.
    let mut skipped = 0;
    let (mut text, mut cell) = (false, false);
    loop {
        if out.is_full() {
            return Walked::Full;
        }
        let event = match xml.next() {
            Ok(Some(event)) => event,
            Ok(None) => return Walked::All,
            Err(()) => return Walked::Broken,
        };
        match &event {
            Event::Start(_) if skipped > 0 => skipped += 1,
            Event::End(_) if skipped > 0 => skipped -= 1,
            _ if skipped > 0 => {}
            Event::Start(e) => {
                let line = if cell { ' ' } else { '\n' };
                let before = Level {
                    text,
                    cell,
                    end: None,
                };
                let end = match rule(e.local_name().as_ref()) {
                    Rule::Skip => {
                        skipped = 1;
                        continue;
                    }
                    Rule::Same => None,
                    Rule::Text => {
                        text = true;
                        None
                    }
                    Rule::Put(c) => {
                        out.put(c, cell);
                        None
                    }
                    Rule::Line => Some(line),
                    Rule::TextLine => {
                        text = true;
                        Some(line)
                    }
                    Rule::Cell => {
                        out.gap('\t');
                        cell = true;
                        Some('\t')
                    }
                    Rule::Row => Some(line),
                    Rule::Named => {
                        out.push(&attribute(e, b"name").unwrap_or_default());
                        out.gap(line);
                        Some(line)
                    }
                    Rule::Aside => {
                        text = false;
                        out.gap(' ');
                        Some(' ')
                    }
                };
                levels.push(Level { end, ..before });
            }
            Event::Empty(e) => match rule(e.local_name().as_ref()) {
                Rule::Put(c) => out.put(c, cell),
                Rule::Line | Rule::TextLine | Rule::Row => out.gap(if cell { ' ' } else { '\n' }),
                Rule::Cell => out.gap('\t'),
                _ => {}
            },
            Event::End(_) => {
                // As many ends as starts: `Xml` sees to that, and skipped ones aren't counted.
                let Some(level) = levels.pop() else {
                    return Walked::Broken;
                };
                (text, cell) = (level.text, level.cell);
                if let Some(c) = level.end {
                    out.gap(c);
                }
            }
            other if text => letters(other, |t| out.push(t)),
            _ => {}
        }
    }
}

impl Out {
    /// In a cell a new line or a tab would look like the end of it.
    fn put(&mut self, c: char, cell: bool) {
        if c.is_whitespace() {
            self.gap(if cell { ' ' } else { c });
        } else {
            self.push(c.encode_utf8(&mut [0; 4]));
        }
    }
}

/// OpenDocument, from LibreOffice and others: `content.xml`, or the whole in one file.
fn open_document(name: &[u8]) -> Rule {
    match name {
        b"p" | b"h" => Rule::TextLine,
        b"s" => Rule::Put(' '),
        b"tab" => Rule::Put('\t'),
        b"line-break" => Rule::Put('\n'),
        b"table-cell" => Rule::Cell,
        b"table-row" => Rule::Row,
        // Not in the middle of a word. A comment has its author and date beside its lines, too.
        b"annotation" | b"note" | b"frame" | b"custom-shape" | b"rect" | b"circle" | b"ellipse" | b"line"
        | b"polyline" | b"polygon" | b"regular-polygon" | b"path" | b"connector" | b"caption"
        | b"measure" => Rule::Aside,
        // Text that was deleted, pictures in letters and what they are called, how things look,
        // and what is printed small over a word to say how it is read.
        b"tracked-changes" | b"binary-data" | b"desc" | b"scripts" | b"font-face-decls"
        | b"automatic-styles" | b"styles" | b"master-styles" | b"ruby-text" | b"note-citation" => Rule::Skip,
        _ => Rule::Same,
    }
}

/// The same for a spreadsheet, whose tables are the sheets.
fn open_document_sheets(name: &[u8]) -> Rule {
    match name {
        b"table" => Rule::Named,
        other => open_document(other),
    }
}

fn open_document_rule(mime: &str) -> fn(&[u8]) -> Rule {
    if mime.contains(".spreadsheet") {
        open_document_sheets
    } else {
        open_document
    }
}

/// With the headers and footers: they are in `styles.xml`, or in the one file.
fn open_document_styles(name: &[u8]) -> Rule {
    match name {
        b"master-styles" => Rule::Same,
        other => open_document(other),
    }
}

/// Word's and PowerPoint's, and all but the cells of Excel's.
fn office_open(name: &[u8]) -> Rule {
    match name {
        b"t" => Rule::Text,
        b"p" => Rule::Line,
        // A chart's names, and a comment in PowerPoint and Excel.
        b"v" | b"text" => Rule::TextLine,
        // A text box: not in the middle of the word where it is.
        b"txbxContent" => Rule::Aside,
        b"tab" | b"ptab" => Rule::Put('\t'),
        b"br" | b"cr" => Rule::Put('\n'),
        b"noBreakHyphen" => Rule::Put('-'),
        b"tc" => Rule::Cell,
        b"tr" => Rule::Row,
        // How things look (where `tab` is a place, not a letter), what was deleted or moved from
        // here, the same again for older programs, a slide's number, how a word is read (`rt`),
        // and a chart's numbers.
        b"pPr" | b"rPr" | b"endParaRPr" | b"sectPr" | b"tblPr" | b"sdtPr" | b"del" | b"moveFrom"
        | b"Fallback" | b"fld" | b"rt" | b"numCache" | b"numLit" => Rule::Skip,
        _ => Rule::Same,
    }
}

// ---- Excel ----

/// The sheets' names, then each sheet's cells in rows. Texts are kept once, in a part of their
/// own; the cells have their numbers.
fn workbook<S: Source + ?Sized>(zip: &Zip<'_, S>, main: &str, folder: &str, out: &mut Out) -> Walked {
    let part = |name: &[u8]| zip.member(zip.find(name)?).map(BufReader::new);
    if let Some(part) = part(main.as_bytes()) {
        let mut xml = Xml::new(part);
        while let Ok(Some(event)) = xml.next() {
            if let Event::Start(e) | Event::Empty(e) = event {
                if e.local_name().as_ref() == b"sheet" {
                    out.push(&attribute(&e, b"name").unwrap_or_default());
                    out.gap('\n');
                }
            }
        }
    }
    let mut strings = Strings::default();
    let mut how =
        part(format!("{folder}sharedStrings.xml").as_bytes()).map_or(Walked::All, |p| strings.read(p));
    for number in numbered(zip, &format!("{folder}worksheets/sheet")) {
        let part = zip.member(number).map(BufReader::new);
        how = how.and(part.map_or(Walked::Broken, |p| sheet(p, &strings, out)));
        if out.is_full() {
            return Walked::Full;
        }
        out.gap('\n');
    }
    // Comments and text boxes.
    let mut parts = comments(zip, folder);
    parts.extend(numbered(zip, &format!("{folder}drawings/drawing")));
    parts.extend(drawn(zip, folder));
    how.and(walk_all(zip, &parts, out))
}

/// The texts of a workbook's cells.
#[derive(Default)]
struct Strings {
    text: String,
    ends: Vec<usize>,
}

impl Strings {
    fn read(&mut self, part: impl BufRead) -> Walked {
        let mut xml = Xml::new(part);
        // How a word is read, in Japanese (`rPh`), isn't its text.
        let (mut text, mut reading) = (false, false);
        loop {
            let event = match xml.next() {
                Ok(Some(event)) => event,
                Ok(None) => return Walked::All,
                Err(()) => return Walked::Broken,
            };
            match &event {
                Event::Start(e) => match e.local_name().as_ref() {
                    b"t" => text = !reading,
                    b"rPh" => reading = true,
                    _ => {}
                },
                Event::Empty(e) if e.local_name().as_ref() == b"si" => self.ends.push(self.text.len()),
                Event::End(e) => match e.local_name().as_ref() {
                    b"t" => text = false,
                    b"rPh" => reading = false,
                    b"si" => self.ends.push(self.text.len()),
                    _ => {}
                },
                other if text => letters(other, |t| self.push(t)),
                _ => {}
            }
        }
    }

    /// Spaces one at a time: a million cells may have the same text, and only letters fill `Out`.
    fn push(&mut self, letters: &str) {
        for c in letters.chars() {
            let space = c.is_whitespace() || c.is_control();
            if !space {
                self.text.push(c);
            } else if !self.text.ends_with(' ') {
                self.text.push(' ');
            }
        }
    }

    fn get(&self, number: usize) -> Option<&str> {
        let from = match number.checked_sub(1) {
            Some(before) => *self.ends.get(before)?,
            None => 0,
        };
        self.text.get(from..*self.ends.get(number)?)
    }
}

/// A cell's number as people would write it: how it is shown is said elsewhere, and what is kept
/// is `0.10000000149011612`. So a date is the days since 1900.
fn number(value: &str) -> String {
    match value.trim().parse::<f64>() {
        Ok(n) if n.abs() < 1e15 => {
            let short = format!("{n:.4}");
            short.trim_end_matches('0').trim_end_matches('.').to_string()
        }
        Ok(n) => n.to_string(),
        Err(_) => String::new(),
    }
}

fn sheet(part: impl BufRead, strings: &Strings, out: &mut Out) -> Walked {
    let mut xml = Xml::new(part);
    let (mut kind, mut value) = (String::new(), String::new());
    let (mut inside, mut reading) = (false, false);
    loop {
        if out.is_full() {
            return Walked::Full;
        }
        let event = match xml.next() {
            Ok(Some(event)) => event,
            Ok(None) => return Walked::All,
            Err(()) => return Walked::Broken,
        };
        match &event {
            Event::Start(e) => match e.local_name().as_ref() {
                b"c" => {
                    kind = attribute(e, b"t").unwrap_or_default();
                    value.clear();
                }
                // A value, or a text that is in the cell itself.
                b"v" | b"t" => inside = !reading,
                b"rPh" => reading = true,
                _ => {}
            },
            Event::End(e) => match e.local_name().as_ref() {
                b"v" | b"t" => inside = false,
                b"rPh" => reading = false,
                b"c" => {
                    match kind.as_str() {
                        "s" => out.push(
                            value
                                .trim()
                                .parse()
                                .ok()
                                .and_then(|n| strings.get(n))
                                .unwrap_or(""),
                        ),
                        // Yes or no, and errors.
                        "b" | "e" => {}
                        "str" | "inlineStr" | "d" => out.push(&value),
                        _ => out.push(&number(&value)),
                    }
                    out.gap('\t');
                    value.clear();
                }
                b"row" => out.gap('\n'),
                _ => {}
            },
            other if inside => letters(other, |t| value.push_str(t)),
            _ => {}
        }
    }
}
