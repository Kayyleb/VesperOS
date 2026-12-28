//! html.rs
//!
//! The reader for web pages, also those that an EPUB book is made of (`epub.rs`): what is
//! between the tags. Runs in the locked-down helper (`extract_worker`), on bytes from anywhere.
//!
//! No page is refused for how it is written: a tag that never ends costs what is in it, not the
//! page. Scripts, styles, comments and what else a browser doesn't show as text are left out.
//! Whether a style hides something isn't asked. Nothing that a page refers to is ever opened.
//!
//! The text is in lines and cells as that of office documents ([`crate::office`]).
//!
//! Author: Kayyleb
//! Created: 2026-12-28
//! License: GPL-3.0-or-later

use crate::extract::{MAX_READ, Skip};
use crate::office::Out;
use crate::text_file;

/// Where a page says how it is encoded, it does so in this many bytes at its start.
const LOOK: usize = 4 << 10;

/// The text of the page in `bytes`, and whether that is all of it. Up to [`MAX_READ`] bytes, or
/// a letter more: what is kept is for the caller to cut.
pub fn read(bytes: &[u8]) -> Result<(String, bool), Skip> {
    let page = decode(bytes)?;
    let mut out = Out::default();
    strip(&page, false, &mut out);
    let all = out.text.len() < MAX_READ;
    Ok((out.text, all))
}

/// A page's letters. Only UTF-8 and UTF-16 are read; a page in another encoding is refused, as
/// its letters would be wrong ones. If it has only ASCII's, they are the same in nearly all.
pub fn decode(bytes: &[u8]) -> Result<String, Skip> {
    let marked = [&[0xEF, 0xBB, 0xBF][..], &[0xFF, 0xFE], &[0xFE, 0xFF]]
        .iter()
        .any(|mark| bytes.starts_with(mark));
    if !marked {
        let start = &bytes[..bytes.len().min(LOOK)];
        let readable = match charset(start).as_deref() {
            None | Some("utf-8" | "utf8" | "us-ascii" | "ascii") => true,
            Some(other) => {
                let one_byte = ["iso-8859-", "windows-125", "latin", "cp125", "macintosh"];
                one_byte.iter().any(|name| other.starts_with(name)) && bytes.is_ascii()
            }
        };
        if !readable {
            return Err(Skip::Encoding);
        }
    }
    text_file::decode(bytes, true)
}

/// The encoding that a page's first bytes name, in lower case: `<meta charset="...">`, the longer
/// `<meta http-equiv=... content="text/html; charset=...">`, or XML's `<?xml encoding="..."?>`.
fn charset(start: &[u8]) -> Option<String> {
    let start = String::from_utf8_lossy(start).to_ascii_lowercase();
    let mut rest = start.as_str();
    while let Some(at) = rest.find('<') {
        rest = &rest[at + 1..];
        let key = if rest.starts_with("meta") {
            "charset"
        } else if rest.starts_with("?xml") {
            "encoding"
        } else if let Some(comment) = rest.strip_prefix("!--") {
            rest = &comment[comment.find("-->")?..];
            continue;
        } else if rest.starts_with("body") || rest.starts_with("script") {
            // Only text from here on.
            return None;
        } else {
            continue;
        };
        let tag = &rest[..rest.find('>').unwrap_or(rest.len())];
        let named = tag.split_once(key).map(|(_, after)| after.trim_start());
        let Some(value) = named.and_then(|after| after.strip_prefix('=')) else {
            continue;
        };
        let value = value.trim_start_matches(|c: char| c.is_whitespace() || c == '"' || c == '\'');
        let end = value.find(|c: char| !(c.is_ascii_alphanumeric() || "-_.:".contains(c)));
        return Some(value[..end.unwrap_or(value.len())].to_string());
    }
    None
}

/// What a tag means for the text.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Tag {
    /// Nothing: a word may go on after it.
    Same,
    /// A line begins and ends with it.
    Line,
    Pre,
    Table,
    Row,
    Cell,
    /// Nothing in it is text, whatever it looks like.
    Raw,
    /// All in it is text, also what looks like a tag.
    Words,
    /// How a word is read, printed small above it, and what is around that.
    Reading,
    Read,
}

fn tag(name: &str) -> Tag {
    match name {
        "address" | "article" | "aside" | "blockquote" | "body" | "br" | "caption" | "center" | "dd"
        | "details" | "dialog" | "dir" | "div" | "dl" | "dt" | "fieldset" | "figcaption" | "figure"
        | "footer" | "form" | "h1" | "h2" | "h3" | "h4" | "h5" | "h6" | "head" | "header" | "hgroup"
        | "hr" | "html" | "legend" | "li" | "main" | "menu" | "nav" | "ol" | "optgroup" | "option" | "p"
        | "section" | "summary" | "text" | "ul" => Tag::Line,
        "pre" | "listing" => Tag::Pre,
        "table" => Tag::Table,
        "tr" | "thead" | "tbody" | "tfoot" => Tag::Row,
        "td" | "th" => Tag::Cell,
        // `noscript` is for browsers without scripts, mostly to say that they need them.
        "script" | "style" | "noscript" | "template" | "iframe" | "object" | "noembed" | "noframes" => {
            Tag::Raw
        }
        "title" | "textarea" | "xmp" => Tag::Words,
        "rt" | "rtc" | "rp" => Tag::Reading,
        "ruby" | "rb" => Tag::Read,
        _ => Tag::Same,
    }
}

/// Puts what is text in `page` into `out`, until that is full. A page of a `book` is XML: a tag that
/// ends with `/>` has no end tag, and there may be `<![CDATA[`. And its title is mostly the book's,
/// again and again: that is left out.
pub(crate) fn strip(page: &str, book: bool, out: &mut Out) {
    let mut strip = Strip {
        rest: page,
        out,
        cells: Vec::new(),
        pre: false,
        reading: false,
        unclosed: Vec::new(),
    };
    while !strip.rest.is_empty() && !strip.out.is_full() {
        strip.step(book);
    }
}

struct Strip<'a, 'o> {
    rest: &'a str,
    out: &'o mut Out,
    /// Whether this is in a cell, for each table around it.
    cells: Vec<bool>,
    pre: bool,
    reading: bool,
    /// The names whose end was looked for up to the page's and isn't there. Not to be looked for
    /// again: a page of a million beginnings would take hours.
    unclosed: Vec<&'static str>,
}

/// All names whose end is looked for.
const CLOSED: [&str; 11] = [
    "script", "style", "noscript", "template", "iframe", "object", "noembed", "noframes", "title",
    "textarea", "xmp",
];

impl<'a> Strip<'a, '_> {
    /// Takes text up to the next tag, or a tag.
    fn step(&mut self, book: bool) {
        let rest = self.rest;
        let Some(tag) = rest.strip_prefix('<') else {
            let end = rest.find('<').unwrap_or(rest.len());
            self.rest = &rest[end..];
            self.words(&rest[..end]);
            return;
        };
        if let Some(comment) = tag.strip_prefix("!--") {
            // `<!-->` is a whole one. One without an end hides all that follows, as in a browser.
            self.rest = if let Some(after) = comment.strip_prefix('>') {
                after
            } else {
                after(comment, "-->")
            };
        } else if let Some(data) = tag.strip_prefix("![CDATA[").filter(|_| book) {
            let end = data.find("]]>").unwrap_or(data.len());
            self.plain(&data[..end]);
            self.rest = after(data, "]]>");
        } else if tag.starts_with(['!', '?']) {
            let end = tag.find('>').unwrap_or(tag.len());
            // A document type with entities of its own, which aren't followed.
            self.rest = match tag[..end].contains('[') {
                true if book => after(after(tag, "]"), ">"),
                _ => after(tag, ">"),
            };
        } else if let Some(name) = tag.strip_prefix('/') {
            if name.starts_with(|c: char| c.is_ascii_alphabetic()) {
                let (name, _) = self.tag(name);
                self.end(&name);
            } else {
                self.rest = after(name, ">");
            }
        } else if tag.starts_with(|c: char| c.is_ascii_alphabetic()) {
            let (name, whole) = self.tag(tag);
            let whole = whole && book;
            if name == "title" && book && !whole {
                if let Some((_, rest)) = self.up_to_end(&name) {
                    self.rest = rest;
                }
                return;
            }
            self.start(&name, whole);
        } else {
            self.words("<");
            self.rest = tag;
        }
    }

    /// Takes a tag from its name on. Its name, and whether it ends with `/>`.
    fn tag(&mut self, from: &'a str) -> (String, bool) {
        let end = from.find(|c: char| c.is_ascii_whitespace() || c == '/' || c == '>');
        let (name, inside) = from.split_at(end.unwrap_or(from.len()));
        // The first `>` that isn't in a value's quotes.
        let bytes = inside.as_bytes();
        let mut at = 0;
        let mut value = false;
        while at < bytes.len() && bytes[at] != b'>' {
            let quote = bytes[at];
            let open = value && matches!(quote, b'"' | b'\'');
            value = quote == b'=' || (value && quote.is_ascii_whitespace());
            at += 1;
            if !open {
                continue;
            }
            // Without its partner a quote is a letter like others.
            if let Some(end) = inside[at..].find(char::from(quote)) {
                at += end + 1;
            }
        }
        self.rest = inside.get(at + 1..).unwrap_or("");
        let whole = at > 0 && bytes.get(at) == Some(&b'>') && bytes[at - 1] == b'/';
        // A prefix, as some books have.
        let name = name.rsplit(':').next().unwrap_or(name).to_ascii_lowercase();
        (name, whole)
    }

    fn start(&mut self, name: &str, whole: bool) {
        let tag = tag(name);
        self.reading = match tag {
            Tag::Reading => !whole,
            Tag::Same => self.reading,
            _ => false,
        };
        match tag {
            Tag::Same | Tag::Read | Tag::Reading => {}
            Tag::Line => self.line(),
            Tag::Pre => {
                self.line();
                self.pre = !whole;
            }
            Tag::Table => {
                // Also in a cell of another: old pages are tables all over.
                self.out.gap('\n');
                if !whole {
                    self.cells.push(false);
                }
            }
            Tag::Row => self.row(),
            Tag::Cell => {
                self.out.gap('\t');
                self.set_cell(!whole);
            }
            Tag::Raw if whole => {}
            Tag::Raw => {
                // Without an end it goes on to the page's: what follows isn't text.
                let (_, rest) = self.up_to_end(name).unwrap_or(("", ""));
                self.rest = rest;
            }
            Tag::Words if whole => {}
            Tag::Words => {
                self.line();
                // Without an end it is as if it weren't there.
                if let Some((words, rest)) = self.up_to_end(name) {
                    self.words(words);
                    self.rest = rest;
                }
                self.line();
            }
        }
    }

    fn end(&mut self, name: &str) {
        match tag(name) {
            Tag::Same | Tag::Raw => {}
            Tag::Read | Tag::Reading => self.reading = false,
            Tag::Line | Tag::Words => self.line(),
            Tag::Pre => {
                self.line();
                self.pre = false;
            }
            Tag::Table => {
                self.cells.pop();
                self.out.gap('\n');
            }
            Tag::Row => self.row(),
            Tag::Cell => {
                self.set_cell(false);
                self.out.gap('\t');
            }
        }
    }

    /// What is before the end tag `</name>`, and what is after it.
    fn up_to_end(&mut self, name: &str) -> Option<(&'a str, &'a str)> {
        let known = CLOSED.iter().find(|c| **c == name)?;
        if self.unclosed.contains(known) {
            return None;
        }
        let rest = self.rest;
        for (at, _) in rest.match_indices("</") {
            let end = &rest[at + 2..];
            let same = end
                .get(..name.len())
                .is_some_and(|n| n.eq_ignore_ascii_case(name));
            if same && !end[name.len()..].starts_with(|c: char| c.is_ascii_alphanumeric() || c == '-') {
                return Some((&rest[..at], after(end, ">")));
            }
        }
        self.unclosed.push(known);
        None
    }

    fn in_cell(&self) -> bool {
        self.cells.last().is_some_and(|c| *c)
    }

    fn set_cell(&mut self, cell: bool) {
        if let Some(last) = self.cells.last_mut() {
            *last = cell;
        }
    }

    /// A line ends here, or a word if this is in a cell: a row is one line.
    fn line(&mut self) {
        self.out.gap(if self.in_cell() { ' ' } else { '\n' });
    }

    fn row(&mut self) {
        self.set_cell(false);
        self.out.gap('\n');
    }

    /// Text with `&amp;` and the like.
    fn words(&mut self, text: &str) {
        let mut parts = text.split('&');
        self.plain(parts.next().unwrap_or(""));
        for part in parts {
            match reference(part) {
                Some((c, len)) => {
                    self.plain(c.encode_utf8(&mut [0; 4]));
                    self.plain(&part[len..]);
                }
                None => {
                    self.plain("&");
                    self.plain(part);
                }
            }
            if self.out.is_full() {
                return;
            }
        }
    }

    fn plain(&mut self, text: &str) {
        if self.reading {
            return;
        }
        // Where a word may be cut at a line's end: it is still one word.
        for piece in text.split('\u{AD}') {
            if self.pre {
                let mut lines = piece.split('\n');
                self.out.push(lines.next().unwrap_or(""));
                for line in lines {
                    self.line();
                    self.out.push(line);
                }
            } else {
                self.out.push(piece);
            }
        }
    }
}

/// What comes after the first `end` in `text`; nothing if there is none.
fn after<'a>(text: &'a str, end: &str) -> &'a str {
    text.split_once(end).map_or("", |(_, rest)| rest)
}

/// The letter that `text`, which comes after a `&`, begins with, and how long its name is there.
fn reference(text: &str) -> Option<(char, usize)> {
    if let Some(number) = text.strip_prefix('#') {
        let hex = number.starts_with(['x', 'X']);
        let digits = if hex { &number[1..] } else { number };
        let radix = if hex { 16 } else { 10 };
        let end = digits.find(|c: char| !c.is_digit(radix)).unwrap_or(digits.len());
        let code = u32::from_str_radix(&digits[..end], radix).ok()?;
        let len = text.len() - digits.len() + end;
        // Numbers of Windows' letters, which old pages have for Unicode's.
        let code = match code {
            0x80..0xA0 => WINDOWS[code as usize - 0x80],
            _ => code,
        };
        let c = char::from_u32(code).filter(|c| *c != '\0');
        return Some((
            c.unwrap_or(char::REPLACEMENT_CHARACTER),
            len + usize::from(text[len..].starts_with(';')),
        ));
    }
    let end = text
        .find(|c: char| !c.is_ascii_alphanumeric())
        .unwrap_or(text.len());
    let name = &text[..end];
    if text[end..].starts_with(';') {
        let known = NAMES.binary_search_by_key(&name, |(n, _)| n).ok()?;
        return Some((NAMES[known].1, end + 1));
    }
    // These also count without the sign after them, even in the middle of a word.
    let bare = [
        ("amp", '&'),
        ("lt", '<'),
        ("gt", '>'),
        ("quot", '"'),
        ("nbsp", ' '),
    ];
    let (name, c) = bare.into_iter().find(|(n, _)| name.starts_with(n))?;
    Some((c, name.len()))
}

/// What Windows' numbers 128 to 159 stand for (its code page 1252).
const WINDOWS: [u32; 32] = [
    0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152,
    0x008D, 0x017D, 0x008F, 0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122,
    0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
];

/// The letters that HTML 4 has names for, and `apos`, sorted by name.
#[rustfmt::skip]
const NAMES: [(&str, char); 253] = [
    ("AElig", '\u{C6}'), ("Aacute", '\u{C1}'), ("Acirc", '\u{C2}'), ("Agrave", '\u{C0}'),
    ("Alpha", '\u{391}'), ("Aring", '\u{C5}'), ("Atilde", '\u{C3}'), ("Auml", '\u{C4}'),
    ("Beta", '\u{392}'), ("Ccedil", '\u{C7}'), ("Chi", '\u{3A7}'), ("Dagger", '\u{2021}'),
    ("Delta", '\u{394}'), ("ETH", '\u{D0}'), ("Eacute", '\u{C9}'), ("Ecirc", '\u{CA}'),
    ("Egrave", '\u{C8}'), ("Epsilon", '\u{395}'), ("Eta", '\u{397}'), ("Euml", '\u{CB}'),
    ("Gamma", '\u{393}'), ("Iacute", '\u{CD}'), ("Icirc", '\u{CE}'), ("Igrave", '\u{CC}'),
    ("Iota", '\u{399}'), ("Iuml", '\u{CF}'), ("Kappa", '\u{39A}'), ("Lambda", '\u{39B}'),
    ("Mu", '\u{39C}'), ("Ntilde", '\u{D1}'), ("Nu", '\u{39D}'), ("OElig", '\u{152}'),
    ("Oacute", '\u{D3}'), ("Ocirc", '\u{D4}'), ("Ograve", '\u{D2}'), ("Omega", '\u{3A9}'),
    ("Omicron", '\u{39F}'), ("Oslash", '\u{D8}'), ("Otilde", '\u{D5}'), ("Ouml", '\u{D6}'),
    ("Phi", '\u{3A6}'), ("Pi", '\u{3A0}'), ("Prime", '\u{2033}'), ("Psi", '\u{3A8}'), ("Rho", '\u{3A1}'),
    ("Scaron", '\u{160}'), ("Sigma", '\u{3A3}'), ("THORN", '\u{DE}'), ("Tau", '\u{3A4}'),
    ("Theta", '\u{398}'), ("Uacute", '\u{DA}'), ("Ucirc", '\u{DB}'), ("Ugrave", '\u{D9}'),
    ("Upsilon", '\u{3A5}'), ("Uuml", '\u{DC}'), ("Xi", '\u{39E}'), ("Yacute", '\u{DD}'),
    ("Yuml", '\u{178}'), ("Zeta", '\u{396}'), ("aacute", '\u{E1}'), ("acirc", '\u{E2}'),
    ("acute", '\u{B4}'), ("aelig", '\u{E6}'), ("agrave", '\u{E0}'), ("alefsym", '\u{2135}'),
    ("alpha", '\u{3B1}'), ("amp", '\u{26}'), ("and", '\u{2227}'), ("ang", '\u{2220}'), ("apos", '\u{27}'),
    ("aring", '\u{E5}'), ("asymp", '\u{2248}'), ("atilde", '\u{E3}'), ("auml", '\u{E4}'),
    ("bdquo", '\u{201E}'), ("beta", '\u{3B2}'), ("brvbar", '\u{A6}'), ("bull", '\u{2022}'),
    ("cap", '\u{2229}'), ("ccedil", '\u{E7}'), ("cedil", '\u{B8}'), ("cent", '\u{A2}'),
    ("chi", '\u{3C7}'), ("circ", '\u{2C6}'), ("clubs", '\u{2663}'), ("cong", '\u{2245}'),
    ("copy", '\u{A9}'), ("crarr", '\u{21B5}'), ("cup", '\u{222A}'), ("curren", '\u{A4}'),
    ("dArr", '\u{21D3}'), ("dagger", '\u{2020}'), ("darr", '\u{2193}'), ("deg", '\u{B0}'),
    ("delta", '\u{3B4}'), ("diams", '\u{2666}'), ("divide", '\u{F7}'), ("eacute", '\u{E9}'),
    ("ecirc", '\u{EA}'), ("egrave", '\u{E8}'), ("empty", '\u{2205}'), ("emsp", '\u{2003}'),
    ("ensp", '\u{2002}'), ("epsilon", '\u{3B5}'), ("equiv", '\u{2261}'), ("eta", '\u{3B7}'),
    ("eth", '\u{F0}'), ("euml", '\u{EB}'), ("euro", '\u{20AC}'), ("exist", '\u{2203}'),
    ("fnof", '\u{192}'), ("forall", '\u{2200}'), ("frac12", '\u{BD}'), ("frac14", '\u{BC}'),
    ("frac34", '\u{BE}'), ("frasl", '\u{2044}'), ("gamma", '\u{3B3}'), ("ge", '\u{2265}'),
    ("gt", '\u{3E}'), ("hArr", '\u{21D4}'), ("harr", '\u{2194}'), ("hearts", '\u{2665}'),
    ("hellip", '\u{2026}'), ("iacute", '\u{ED}'), ("icirc", '\u{EE}'), ("iexcl", '\u{A1}'),
    ("igrave", '\u{EC}'), ("image", '\u{2111}'), ("infin", '\u{221E}'), ("int", '\u{222B}'),
    ("iota", '\u{3B9}'), ("iquest", '\u{BF}'), ("isin", '\u{2208}'), ("iuml", '\u{EF}'),
    ("kappa", '\u{3BA}'), ("lArr", '\u{21D0}'), ("lambda", '\u{3BB}'), ("lang", '\u{2329}'),
    ("laquo", '\u{AB}'), ("larr", '\u{2190}'), ("lceil", '\u{2308}'), ("ldquo", '\u{201C}'),
    ("le", '\u{2264}'), ("lfloor", '\u{230A}'), ("lowast", '\u{2217}'), ("loz", '\u{25CA}'),
    ("lrm", '\u{200E}'), ("lsaquo", '\u{2039}'), ("lsquo", '\u{2018}'), ("lt", '\u{3C}'),
    ("macr", '\u{AF}'), ("mdash", '\u{2014}'), ("micro", '\u{B5}'), ("middot", '\u{B7}'),
    ("minus", '\u{2212}'), ("mu", '\u{3BC}'), ("nabla", '\u{2207}'), ("nbsp", '\u{A0}'),
    ("ndash", '\u{2013}'), ("ne", '\u{2260}'), ("ni", '\u{220B}'), ("not", '\u{AC}'),
    ("notin", '\u{2209}'), ("nsub", '\u{2284}'), ("ntilde", '\u{F1}'), ("nu", '\u{3BD}'),
    ("oacute", '\u{F3}'), ("ocirc", '\u{F4}'), ("oelig", '\u{153}'), ("ograve", '\u{F2}'),
    ("oline", '\u{203E}'), ("omega", '\u{3C9}'), ("omicron", '\u{3BF}'), ("oplus", '\u{2295}'),
    ("or", '\u{2228}'), ("ordf", '\u{AA}'), ("ordm", '\u{BA}'), ("oslash", '\u{F8}'),
    ("otilde", '\u{F5}'), ("otimes", '\u{2297}'), ("ouml", '\u{F6}'), ("para", '\u{B6}'),
    ("part", '\u{2202}'), ("permil", '\u{2030}'), ("perp", '\u{22A5}'), ("phi", '\u{3C6}'),
    ("pi", '\u{3C0}'), ("piv", '\u{3D6}'), ("plusmn", '\u{B1}'), ("pound", '\u{A3}'),
    ("prime", '\u{2032}'), ("prod", '\u{220F}'), ("prop", '\u{221D}'), ("psi", '\u{3C8}'),
    ("quot", '\u{22}'), ("rArr", '\u{21D2}'), ("radic", '\u{221A}'), ("rang", '\u{232A}'),
    ("raquo", '\u{BB}'), ("rarr", '\u{2192}'), ("rceil", '\u{2309}'), ("rdquo", '\u{201D}'),
    ("real", '\u{211C}'), ("reg", '\u{AE}'), ("rfloor", '\u{230B}'), ("rho", '\u{3C1}'),
    ("rlm", '\u{200F}'), ("rsaquo", '\u{203A}'), ("rsquo", '\u{2019}'), ("sbquo", '\u{201A}'),
    ("scaron", '\u{161}'), ("sdot", '\u{22C5}'), ("sect", '\u{A7}'), ("shy", '\u{AD}'),
    ("sigma", '\u{3C3}'), ("sigmaf", '\u{3C2}'), ("sim", '\u{223C}'), ("spades", '\u{2660}'),
    ("sub", '\u{2282}'), ("sube", '\u{2286}'), ("sum", '\u{2211}'), ("sup", '\u{2283}'),
    ("sup1", '\u{B9}'), ("sup2", '\u{B2}'), ("sup3", '\u{B3}'), ("supe", '\u{2287}'), ("szlig", '\u{DF}'),
    ("tau", '\u{3C4}'), ("there4", '\u{2234}'), ("theta", '\u{3B8}'), ("thetasym", '\u{3D1}'),
    ("thinsp", '\u{2009}'), ("thorn", '\u{FE}'), ("tilde", '\u{2DC}'), ("times", '\u{D7}'),
    ("trade", '\u{2122}'), ("uArr", '\u{21D1}'), ("uacute", '\u{FA}'), ("uarr", '\u{2191}'),
    ("ucirc", '\u{FB}'), ("ugrave", '\u{F9}'), ("uml", '\u{A8}'), ("upsih", '\u{3D2}'),
    ("upsilon", '\u{3C5}'), ("uuml", '\u{FC}'), ("weierp", '\u{2118}'), ("xi", '\u{3BE}'),
    ("yacute", '\u{FD}'), ("yen", '\u{A5}'), ("yuml", '\u{FF}'), ("zeta", '\u{3B6}'), ("zwj", '\u{200D}'),
    ("zwnj", '\u{200C}'),
];
