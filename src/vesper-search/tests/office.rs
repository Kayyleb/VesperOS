//! office.rs
//!
//! The reader for office documents (`office.rs`, `zip.rs`): real files from LibreOffice and from
//! Microsoft's programs (`tests/office/`), what of a document is its text, and archives and XML
//! that are broken or made to do harm.
//!
//! Author: Kayyleb
//! Created: 2026-12-27
//! License: GPL-3.0-or-later

mod common;

use std::fs::{self, File};
use std::io::{self, Read};
use std::os::fd::{AsRawFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use common::TempDir;
use miniz_oxide::deflate::compress_to_vec;
use vesper_search::extract::{FILE_TIME, Group, Kind, MAX_OFFICE, MAX_READ, MAX_TEXT, Outcome, Skip, Worker};
use vesper_search::office;
use vesper_search::zip::{MAX_MEMBER, MAX_UNPACKED, Source, Zip, holds};

const TEXT: &str = "application/vnd.oasis.opendocument.text";

fn read(file: &[u8]) -> Result<(String, bool), Skip> {
    office::read(file, MAX_OFFICE)
}

/// The whole text of a document that is read to its end.
fn text(file: &[u8]) -> String {
    match read(file) {
        Ok((text, true)) => text,
        other => panic!("not all of it: {other:?}"),
    }
}

fn fixture(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/office")
        .join(name)
}

// ---- Making archives ----

/// A ZIP archive in the making. What it says about itself can be made wrong.
#[derive(Default)]
struct Archive {
    bytes: Vec<u8>,
    list: Vec<u8>,
    count: u32,
}

/// What the archive's list says about a member.
struct Said<'a> {
    name: &'a str,
    /// The name in front of the member itself.
    local: &'a str,
    encrypted: bool,
    method: u16,
    packed: u32,
    size: u32,
    at: u32,
    extra: &'a [u8],
}

impl Archive {
    fn of(parts: &[(&str, &str)]) -> Vec<u8> {
        let mut archive = Archive::default();
        for (name, text) in parts {
            archive.add(name, text.as_bytes());
        }
        archive.finish()
    }

    fn add(&mut self, name: &str, data: &[u8]) {
        self.add_packed(name, &compress_to_vec(data, 6), data.len());
    }

    fn add_packed(&mut self, name: &str, packed: &[u8], size: usize) {
        let said = self.said(name, packed, size);
        self.add_said(said, packed);
    }

    /// What is right to say.
    fn said<'a>(&self, name: &'a str, packed: &[u8], size: usize) -> Said<'a> {
        Said {
            name,
            local: name,
            encrypted: false,
            method: 8,
            packed: packed.len() as u32,
            size: size as u32,
            at: self.bytes.len() as u32,
            extra: &[],
        }
    }

    fn add_said(&mut self, said: Said, packed: &[u8]) {
        let flags = u16::from(said.encrypted);
        self.bytes.extend(b"PK\x03\x04\x14\0");
        self.bytes.extend(flags.to_le_bytes());
        self.bytes.extend(said.method.to_le_bytes());
        self.bytes.extend([0; 8]);
        self.bytes.extend((packed.len() as u32).to_le_bytes());
        self.bytes.extend(said.size.to_le_bytes());
        self.bytes.extend((said.local.len() as u16).to_le_bytes());
        self.bytes.extend([0; 2]);
        self.bytes.extend(said.local.as_bytes());
        self.bytes.extend(packed);
        self.say(&said);
    }

    /// Adds a member to the list only.
    fn say(&mut self, said: &Said) {
        self.list.extend(b"PK\x01\x02\x14\0\x14\0");
        self.list.extend(u16::from(said.encrypted).to_le_bytes());
        self.list.extend(said.method.to_le_bytes());
        self.list.extend([0; 8]);
        self.list.extend(said.packed.to_le_bytes());
        self.list.extend(said.size.to_le_bytes());
        self.list.extend((said.name.len() as u16).to_le_bytes());
        self.list.extend((said.extra.len() as u16).to_le_bytes());
        self.list.extend([0; 10]);
        self.list.extend(said.at.to_le_bytes());
        self.list.extend(said.name.as_bytes());
        self.list.extend(said.extra);
        self.count += 1;
    }

    fn finish(self) -> Vec<u8> {
        let (count, at) = (self.count.min(0xFFFF), self.bytes.len() as u32);
        self.finish_saying(count as u16, at)
    }

    fn finish_saying(mut self, count: u16, at: u32) -> Vec<u8> {
        self.bytes.extend(&self.list);
        self.bytes.extend(b"PK\x05\x06\0\0\0\0");
        self.bytes.extend(count.to_le_bytes());
        self.bytes.extend(count.to_le_bytes());
        self.bytes.extend((self.list.len() as u32).to_le_bytes());
        self.bytes.extend(at.to_le_bytes());
        self.bytes.extend([0; 2]);
        self.bytes
    }

    /// The same with ZIP64's end, and only that has the numbers.
    fn finish_long(mut self) -> Vec<u8> {
        let list_at = self.bytes.len() as u64;
        self.bytes.extend(&self.list);
        let end_at = self.bytes.len() as u64;
        self.bytes.extend(b"PK\x06\x06");
        self.bytes.extend(44u64.to_le_bytes());
        self.bytes.extend([0; 12]);
        for number in [
            u64::from(self.count),
            u64::from(self.count),
            self.list.len() as u64,
            list_at,
        ] {
            self.bytes.extend(number.to_le_bytes());
        }
        self.bytes.extend(b"PK\x06\x07\0\0\0\0");
        self.bytes.extend(end_at.to_le_bytes());
        self.bytes.extend(1u32.to_le_bytes());
        self.bytes.extend(b"PK\x05\x06\0\0\0\0");
        self.bytes.extend([0xFF; 12]);
        self.bytes.extend([0; 2]);
        self.bytes
    }
}

fn relation(target: &str) -> String {
    format!(
        "<Relationships><Relationship Id='a' Type='http://x/metadata/core-properties' Target='docProps/core.xml'/>\
         <Relationship Id='b' Type='http://x/relationships/officeDocument' Target='{target}'/></Relationships>"
    )
}

/// A Word document with this in its body.
fn word(body: &str) -> Vec<u8> {
    let main = format!("<w:document xmlns:w='w'><w:body>{body}</w:body></w:document>");
    Archive::of(&[
        ("_rels/.rels", &relation("word/document.xml")),
        ("word/document.xml", &main),
    ])
}

/// An OpenDocument text with this in its body.
fn letter(body: &str) -> Vec<u8> {
    let content = format!(
        "<o:document-content xmlns:o='o'><o:body><o:text>{body}</o:text></o:body></o:document-content>"
    );
    Archive::of(&[("mimetype", TEXT), ("content.xml", &content)])
}

/// A workbook with these shared texts and sheets.
fn workbook(strings: &str, sheets: &[(&str, &str)]) -> Vec<u8> {
    let names: String = sheets
        .iter()
        .map(|(n, _)| ["<sheet name='", n, "'/>"].concat())
        .collect();
    let mut archive = Archive::default();
    archive.add("_rels/.rels", relation("/xl/workbook.xml").as_bytes());
    archive.add(
        "xl/workbook.xml",
        format!("<workbook><sheets>{names}</sheets></workbook>").as_bytes(),
    );
    archive.add("xl/sharedStrings.xml", format!("<sst>{strings}</sst>").as_bytes());
    for (i, (_, rows)) in sheets.iter().enumerate() {
        let sheet = format!("<worksheet><sheetData>{rows}</sheetData></worksheet>");
        archive.add(&format!("xl/worksheets/sheet{}.xml", i + 1), sheet.as_bytes());
    }
    archive.finish()
}

// ---- Real files ----

#[test]
fn a_letter_by_libreoffice_is_read_in_every_format() {
    for name in ["letter.odt", "letter.fodt", "letter.docx"] {
        let text = text(&fs::read(fixture(name)).unwrap());
        let lines: Vec<&str> = text.lines().collect();
        for line in [
            "Grüße aus dem Zoo",
            "The armadillo\tsleeps",
            "Animal\tLegs",
            "Okapi\tfour",
            "動物園へようこそ",
            "Header with a heron",
            "Footer with a flamingo",
        ] {
            assert!(lines.contains(&line), "{name}: {line:?} in {text:?}");
        }
        for part in [
            "until noon & later.",
            "A comment about a capybara",
            "A note about a numbat",
            "walks by.",
        ] {
            assert!(text.contains(part), "{name}: {part:?} in {text:?}");
        }
        assert!(
            !text.contains("pangolinA") && !text.contains("Somebody"),
            "{name}: {text:?}"
        );
    }
}

#[test]
fn a_table_and_slides_by_libreoffice_are_read_in_every_format() {
    for name in ["table.ods", "table.fods", "table.xlsx"] {
        let text = text(&fs::read(fixture(name)).unwrap());
        for line in [
            "Feeding",
            "Animal\tKilograms",
            "Wombat\t12.5",
            "Keepers",
            "Quokka house",
        ] {
            assert!(text.lines().any(|l| l == line), "{name}: {line:?} in {text:?}");
        }
    }
    for name in ["slides.odp", "slides.fodp", "slides.pptx"] {
        assert_eq!(
            text(&fs::read(fixture(name)).unwrap()),
            "Plans for the aviary\nMore room for the kakapo\nSay something about the budget",
            "{name}"
        );
    }
}

#[test]
fn files_by_microsoft_s_programs_are_read() {
    let word = text(&fs::read(fixture("word.docx")).unwrap());
    assert!(word.starts_with("Video provides a powerful way to help you prove your point. When you"));
    assert_eq!(word.len(), 533);
    let excel = text(&fs::read(fixture("excel.xlsx")).unwrap());
    let rows: Vec<&str> = excel.lines().collect();
    assert_eq!(rows[..3], ["Sheet1", "Sheet2", "Sheet3"]);
    assert_eq!(rows[3], "Column1\tColumn2\tColumn3\tColumn4\tColumn5\tColumn6");
    assert_eq!((rows[4], rows.len()), ("1\t2\t3\t4\t5\t6", 17));
    // In the strict form, whose names are others.
    assert_eq!(
        text(&fs::read(fixture("powerpoint.pptx")).unwrap()),
        "This is test text to see if The Margin keywords show up in the xml"
    );
}

/// The program itself, locked in: what it needs from the system it may do.
#[test]
fn the_helper_reads_one_office_file_and_ends() {
    let helper = || Worker::spawn(Path::new(env!("CARGO_BIN_EXE_vesper-search")), Kind::Own).unwrap();
    for name in ["letter.odt", "letter.fodt", "table.xlsx", "powerpoint.pptx"] {
        let file = File::open(fixture(name)).unwrap();
        let mut worker = helper();
        let want = Outcome::Text {
            text: text(&fs::read(fixture(name)).unwrap()),
            partial: false,
        };
        assert_eq!(worker.read(&file, Group::Office, FILE_TIME), want, "{name}");
        // It could have been taken over by now.
        assert!(worker.is_done());
        assert_eq!(worker.read(&file, Group::Office, FILE_TIME), Outcome::NotTried);
    }
    // Text files share one, and an office file may be its last.
    let dir = TempDir::new();
    fs::write(dir.path("a.txt"), "plain").unwrap();
    let plain = File::open(dir.path("a.txt")).unwrap();
    let mut worker = helper();
    assert!(matches!(
        worker.read(&plain, Group::Text, FILE_TIME),
        Outcome::Text { .. }
    ));
    assert!(!worker.is_done());
    assert_eq!(
        worker.read(&plain, Group::Office, FILE_TIME),
        Outcome::Skipped(Skip::Binary)
    );
    assert!(worker.is_done());
    // Sparse, so nothing is written.
    let big = File::create_new(dir.path("big")).unwrap();
    big.set_len(MAX_OFFICE + 1).unwrap();
    let big = File::open(dir.path("big")).unwrap();
    assert_eq!(
        helper().read(&big, Group::Office, FILE_TIME),
        Outcome::Skipped(Skip::TooBig)
    );
}

/// The helper itself sees to it, whatever the service asks: it is gone while the socket is open.
#[test]
fn the_helper_ends_by_itself_after_an_office_file() {
    let (mut ours, theirs) = UnixStream::pair().unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_vesper-search"))
        .arg("extract-worker")
        .stdin(OwnedFd::from(theirs))
        .spawn()
        .unwrap();
    ours.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
    ours.read_exact(&mut [0; 8]).unwrap();
    let file = File::open(fixture("powerpoint.pptx")).unwrap();
    let request = *b"VSQ\x01\x02\0\0\0";
    let mut control = [0u64; 4];
    // SAFETY: what `msg` points at outlives the call, and a descriptor fits in `control`.
    let sent = unsafe {
        let mut part = libc::iovec {
            iov_base: request.as_ptr().cast_mut().cast(),
            iov_len: request.len(),
        };
        let mut msg: libc::msghdr = std::mem::zeroed();
        msg.msg_iov = &mut part;
        msg.msg_iovlen = 1;
        msg.msg_control = control.as_mut_ptr().cast();
        msg.msg_controllen = libc::CMSG_SPACE(4) as _;
        let header = libc::CMSG_FIRSTHDR(&msg);
        (*header).cmsg_level = libc::SOL_SOCKET;
        (*header).cmsg_type = libc::SCM_RIGHTS;
        (*header).cmsg_len = libc::CMSG_LEN(4) as _;
        libc::CMSG_DATA(header)
            .cast::<i32>()
            .write_unaligned(file.as_raw_fd());
        libc::sendmsg(ours.as_raw_fd(), &msg, 0)
    };
    assert_eq!(sent, 8);
    // Up to its end, which comes after the answer.
    let mut answer = Vec::new();
    let end = ours.read_to_end(&mut answer);
    if end.is_err() {
        child.kill().unwrap();
    }
    let status = child.wait().unwrap();
    assert!(end.is_ok(), "it waits for another file");
    assert!(
        answer.starts_with(b"T") && status.success(),
        "{status}: {answer:?}"
    );
}

// ---- What counts as text ----

#[test]
fn a_word_in_pieces_is_one_and_what_only_looks_is_left_out() {
    let body = "<w:p><w:pPr><w:tabs><w:tab w:val='left'/></w:tabs></w:pPr>\
                <w:r><w:t>arma</w:t></w:r><w:r><w:rPr><w:b/></w:rPr><w:t>dillo</w:t></w:r>\
                <w:r><w:tab/><w:t xml:space='preserve'> tab </w:t><w:br/><w:t>line</w:t></w:r></w:p>\
                <w:del><w:r><w:delText>gone</w:delText><w:t>gone too</w:t></w:r></w:del>\
                <w:moveFrom><w:r><w:t>moved</w:t></w:r></w:moveFrom>\
                <w:p><w:r><w:instrText>PAGE</w:instrText><w:t>non</w:t><w:noBreakHyphen/><w:t>stop</w:t></w:r></w:p>\
                <mc:AlternateContent><mc:Choice><w:t>once</w:t></mc:Choice>\
                <mc:Fallback><w:t>twice</w:t></mc:Fallback></mc:AlternateContent>";
    assert_eq!(text(&word(body)), "armadillo\ttab\nline\nnon-stop\nonce");
}

#[test]
fn text_boxes_and_readings_do_not_stick_to_words() {
    let run = |t: &str| format!("<w:r><w:t>{t}</w:t></w:r>");
    let boxed = format!(
        "<w:p>{}<w:r><wps:txbx><w:txbxContent><w:p>{}</w:p></w:txbxContent></wps:txbx></w:r>{}</w:p>",
        run("before"),
        run("box"),
        run("after")
    );
    assert_eq!(text(&word(&boxed)), "before box\nafter");
    let ruby = |base: &str, reading: &str| {
        format!(
            "<w:r><w:ruby><w:rt>{}</w:rt><w:rubyBase>{}</w:rubyBase></w:ruby></w:r>",
            run(reading),
            run(base)
        )
    };
    let body = format!("<w:p>{}{}</w:p>", ruby("東", "とう"), ruby("京", "きょう"));
    assert_eq!(text(&word(&body)), "東京");
    // The settings of a field to fill in: `text` there is no text.
    let field = format!(
        "<w:p>{}<w:sdt><w:sdtPr><w:text/></w:sdtPr>{}</w:sdt></w:p>",
        run("arma"),
        run("dillo")
    );
    assert_eq!(text(&word(&field)), "armadillo");
    for shape in ["rect", "ellipse", "polygon", "connector", "custom-shape", "frame"] {
        let body = format!("<t:p>before<d:{shape}><t:p>box</t:p></d:{shape}>after</t:p>");
        assert_eq!(text(&letter(&body)), "before box\nafter", "{shape}");
    }
}

#[test]
fn a_row_is_a_line_whatever_is_in_its_cells() {
    let row = |cells: &[&str]| {
        let cells: Vec<String> = cells.iter().map(|c| format!("<w:tc>{c}</w:tc>")).collect();
        format!("<w:tr>{}</w:tr>", cells.concat())
    };
    let p = |t: &str| format!("<w:p><w:r>{t}</w:r></w:p>");
    let first = p("<w:t>one</w:t><w:br/><w:t>two</w:t><w:tab/><w:t>three</w:t>") + &p("<w:t>four</w:t>");
    let last = p("<w:t>five</w:t>");
    let table = format!("<w:tbl>{}</w:tbl>", row(&[&first, &last]));
    assert_eq!(text(&word(&table)), "one two three four\tfive");
    // A table in a cell of another.
    let outer = format!("<w:tbl>{}</w:tbl>", row(&[&table, &last]));
    assert_eq!(text(&word(&outer)), "one two three four\tfive\tfive");
    let cells = "<t:table-row><t:table-cell><t:p>one<t:line-break/>two</t:p></t:table-cell>\
                 <t:table-cell><t:p>three</t:p></t:table-cell></t:table-row>";
    assert_eq!(text(&letter(cells)), "one two\tthree");
}

#[test]
fn letters_with_a_name_or_number_are_letters() {
    let body = "<w:p><w:t>&lt;b&gt; &amp;amp; &quot;&apos; &#65;&#x1F98A; &#0;&#xFFFFFFFF;&unknown;end</w:t></w:p>\
                <w:p><w:t><![CDATA[a < b]]></w:t></w:p>";
    assert_eq!(text(&word(body)), "<b> &amp; \"' A🦊 end\na < b");
}

#[test]
fn the_document_is_where_the_package_says_with_all_its_parts() {
    let part = |root: &str, t: &str| format!("<w:{root}><w:p><w:r><w:t>{t}</w:t></w:r></w:p></w:{root}>");
    let mut archive = Archive::default();
    for (name, text) in [
        ("word/footer1.xml", part("ftr", "footer")),
        ("word/header10.xml", part("hdr", "header ten")),
        ("word/header2.xml", part("hdr", "header two")),
        ("word/footnotes.xml", part("footnotes", "note")),
        ("word/endnotes.xml", part("endnotes", "end note")),
        ("word/comments.xml", part("comments", "comment")),
        ("word/document.xml", part("document", "an old one")),
        ("word/styles.xml", part("styles", "style")),
        ("word/glossary/document.xml", part("document", "placeholder")),
        ("Word/Document2.xml", part("document", "main")),
        (
            "word/diagrams/data1.xml",
            "<d><a:p><a:t>diagram</a:t></a:p></d>".into(),
        ),
        (
            "word/charts/chart1.xml",
            "<c:chart><c:title><a:p><a:t>chart</a:t></a:p></c:title><c:ser>\
             <c:tx><c:strCache><c:pt><c:v>Okapis</c:v></c:pt></c:strCache></c:tx>\
             <c:cat><c:strCache><c:pt><c:v>Spring</c:v></c:pt><c:pt><c:v>Autumn</c:v></c:pt></c:strCache></c:cat>\
             <c:val><c:numCache><c:formatCode>General</c:formatCode><c:pt><c:v>17</c:v></c:pt></c:numCache></c:val>\
             </c:ser></c:chart>"
                .into(),
        ),
        ("_rels/.rels", relation("/word/document2.xml")),
    ] {
        archive.add(name, text.as_bytes());
    }
    assert_eq!(
        text(&archive.finish()),
        "main\nheader two\nheader ten\nfooter\nnote\nend note\ncomment\ndiagram\nchart\nOkapis\nSpring\nAutumn"
    );
}

#[test]
fn cells_have_their_texts_and_numbers_as_people_write_them() {
    let strings =
        "<si><t>Okapi</t></si><si/><si><r><t>two </t></r><r><t>runs</t></r><rPh><t>reading</t></rPh></si>";
    let rows = "<row><c t='s'><v>0</v></c><c t='s'><v>1</v></c><c t='s'><v>2</v></c><c t='s'><v>99</v></c></row>\
                <row><c><f>A1*2</f><v>0.10000000149011612</v></c><c><v>1200</v></c><c><v>-3.50</v></c><c><v>x</v></c></row>\
                <row><c t='str'><f>B</f><v>of a formula</v></c><c t='inlineStr'><is><t>inside</t></is></c>\
                <c t='b'><v>1</v></c><c t='e'><v>#REF!</v></c></row>";
    let more = "<row><c t='s'><v>0</v></c></row>";
    assert_eq!(
        text(&workbook(
            strings,
            &[("First &amp; last", rows), ("Second", more)]
        )),
        "First & last\nSecond\nOkapi\ttwo runs\n0.1\t1200\t-3.5\nof a formula\tinside\nOkapi"
    );
}

#[test]
fn a_workbook_has_comments_and_drawings() {
    for comments in ["xl/comments1.xml", "xl/comments/comment1.xml"] {
        let mut archive = Archive::default();
        for (name, part) in [
            ("_rels/.rels", relation("xl/workbook.xml")),
            ("xl/workbook.xml", "<workbook/>".into()),
            (
                comments,
                "<comments><authors><author>Somebody</author></authors><commentList>\
                 <comment><text><r><t>two </t></r><r><t>runs</t></r></text></comment>\
                 <comment><text><t>second</t></text></comment></commentList></comments>"
                    .into(),
            ),
            (
                "xl/drawings/drawing1.xml",
                "<xdr:wsDr><xdr:txBody><a:p><a:r><a:t>drawn</a:t></a:r></a:p></xdr:txBody></xdr:wsDr>".into(),
            ),
        ] {
            archive.add(name, part.as_bytes());
        }
        assert_eq!(text(&archive.finish()), "two runs\nsecond\ndrawn", "{comments}");
    }
}

#[test]
fn slides_are_in_order_with_their_notes_and_without_numbers() {
    let slide = |t: &str| {
        format!(
            "<p:sld><a:p><a:r><a:t>{t}</a:t></a:r><a:fld type='slidenum'><a:t>7</a:t></a:fld></a:p></p:sld>"
        )
    };
    let mut archive = Archive::default();
    archive.add("_rels/.rels", relation("ppt/presentation.xml").as_bytes());
    archive.add("ppt/presentation.xml", b"<p:presentation/>");
    for (name, t) in [
        ("notesSlides/notesSlide1", "said"),
        ("slides/slide10", "ten"),
        ("slides/slide2", "two"),
        ("slideLayouts/slideLayout1", "Click to add text"),
    ] {
        archive.add(&format!("ppt/{name}.xml"), slide(t).as_bytes());
    }
    // Comments as PowerPoint wrote them until 2021, and since.
    archive.add(
        "ppt/comments/comment1.xml",
        b"<p:cmLst><p:cm><p:text>old</p:text></p:cm></p:cmLst>",
    );
    archive.add(
        "ppt/comments/modernComment_100_0.xml",
        b"<p188:cmLst><p188:cm><p188:txBody><a:p><a:r><a:t>new</a:t></a:r></a:p></p188:txBody></p188:cm></p188:cmLst>",
    );
    assert_eq!(text(&archive.finish()), "two\nten\nsaid\nold\nnew");
}

#[test]
fn deleted_text_and_pictures_in_opendocument_are_left_out() {
    let body = "<t:tracked-changes><t:deletion><t:p>gone</t:p></t:deletion></t:tracked-changes>\
                <t:p>  one\n   two<t:s t:c='5'/>three</t:p>\
                <t:p>a<d:frame><s:title>named</s:title><s:desc>described</s:desc>\
                <d:image><o:binary-data>aGVsbG8=</o:binary-data></d:image>\
                <d:text-box><t:p>boxed</t:p></d:text-box></d:frame>b</t:p>\
                <t:p><t:ruby><t:ruby-base>base</t:ruby-base><t:ruby-text>read so</t:ruby-text></t:ruby></t:p>";
    assert_eq!(text(&letter(body)), "one two three\na boxed\nb\nbase");
}

#[test]
fn a_text_that_is_long_is_cut_and_says_so() {
    let line = "<w:p><w:r><w:t>armadillo okapi</w:t></w:r></w:p>";
    let long = word(&line.repeat(MAX_READ / 16 + 10));
    let (text, whole) = read(&long).unwrap();
    assert!(!whole && text.len() >= MAX_READ && text.len() < MAX_READ + 100);
    // And what the helper answers is what is kept.
    let dir = TempDir::new();
    fs::write(dir.path("a.docx"), &long).unwrap();
    let mut worker = Worker::spawn(Path::new(env!("CARGO_BIN_EXE_vesper-search")), Kind::Own).unwrap();
    let file = File::open(dir.path("a.docx")).unwrap();
    let Outcome::Text { text, partial } = worker.read(&file, Group::Office, FILE_TIME) else {
        panic!("no text")
    };
    assert!(partial && text.len() <= MAX_TEXT && text.len() > MAX_TEXT - 20);
    assert!(text.ends_with("armadillo") || text.ends_with("okapi"));
}

#[test]
fn passwords_and_keys_are_noticed() {
    let secret = |file: &[u8]| {
        let dir = TempDir::new();
        fs::write(dir.path("a"), file).unwrap();
        let mut worker = Worker::spawn(Path::new(env!("CARGO_BIN_EXE_vesper-search")), Kind::Own).unwrap();
        worker.read(&File::open(dir.path("a")).unwrap(), Group::Office, FILE_TIME)
            == Outcome::Skipped(Skip::Secret)
    };
    let row = |cells: &[&str]| {
        let cells: String = cells
            .iter()
            .map(|c| ["<c t='str'><v>", c, "</v></c>"].concat())
            .collect();
        format!("<row>{cells}</row>")
    };
    // With a title above, and in the second sheet.
    let table = row(&["My things"]) + &row(&["Site", "User name", "Password"]) + &row(&["a", "b", "c"]);
    assert!(secret(&workbook("", &[("One", &row(&["x"])), ("Two", &table)])));
    let cell = |t: &str| format!("<w:tc><w:p><w:r><w:t>{t}</w:t></w:r></w:p></w:tc>");
    let table = format!(
        "<w:tbl><w:tr>{}{}</w:tr></w:tbl>",
        cell("E-mail"),
        cell("Password")
    );
    assert!(secret(&word(&table)));
    // Headings as people write them, over two lines, and a table in a cell of another.
    let headed =
        |user: &str, password: &str| format!("<w:tbl><w:tr>{}{}</w:tr></w:tbl>", cell(user), cell(password));
    for (user, password) in [
        ("User name:", "Password:"),
        ("Login *", "Password (old)"),
        ("User?", "Password – new"),
        ("*E-mail", "Password #1"),
        ("Site", "User name, password"),
        ("Login; password", "Site"),
        ("User</w:t><w:br/><w:t>name", "Password"),
    ] {
        assert!(secret(&word(&headed(user, password))), "{user}, {password}");
    }
    let outer = format!(
        "<w:tbl><w:tr><w:tc>{}</w:tc>{}</w:tr></w:tbl>",
        headed("User", "Password"),
        cell("beside")
    );
    assert!(secret(&word(&outer)));
    // With text before it in the same cell, which isn't part of the first heading.
    for before in ["All that you need to get started at our company", "Passwords"] {
        let outer = format!(
            "<w:tbl><w:tr><w:tc><w:p><w:t>{before}</w:t></w:p>{}</w:tc>{}</w:tr></w:tbl>",
            headed("User", "Password"),
            cell("beside")
        );
        assert!(secret(&word(&outer)), "{before}");
        let boxed = format!(
            "<w:p><w:t>{before}</w:t><w:txbxContent>{}</w:txbxContent></w:p>",
            headed("User", "Password")
        );
        assert!(secret(&word(&boxed)), "{before}");
    }
    // In parts, as word processors keep it.
    let key = format!(
        "<w:p><w:t>-----BEGIN </w:t><w:t>{}-----</w:t></w:p>",
        "PRIVATE KEY"
    );
    assert!(secret(&word(&key)));
    // Neither is a table of them.
    assert!(!secret(&word(
        "<w:p><w:t>The user forgot the password.</w:t></w:p>"
    )));
    assert!(!secret(&workbook("", &[("One", &row(&["User", "Animal"]))])));
}

// ---- Broken and hostile archives ----

const PLAIN: &str = "<w:document><w:p><w:t>armadillo</w:t></w:p></w:document>";

/// A document whose main part is `packed` and is said to be as `said` changes it.
fn odd(packed: &[u8], size: usize, change: impl FnOnce(&mut Said)) -> Vec<u8> {
    let mut archive = Archive::default();
    archive.add("_rels/.rels", relation("word/document.xml").as_bytes());
    let mut said = archive.said("word/document.xml", packed, size);
    change(&mut said);
    archive.add_said(said, packed);
    archive.finish()
}

#[test]
fn what_isn_t_an_office_document_is_skipped() {
    for file in [
        &b""[..],
        b"PK",
        b"PK\x03\x04",
        b"plain text",
        b"<html><body>armadillo</body></html>",
        b"<office:document><text:p>no type</text:p></office:document>",
        &[0; 100],
        &Archive::default().finish(),
        &Archive::of(&[("a.txt", "armadillo")]),
        &Archive::of(&[("mimetype", "application/epub+zip"), ("content.xml", "<a/>")]),
        &Archive::of(&[("mimetype", TEXT)]),
        &Archive::of(&[("_rels/.rels", &relation("word/document.xml"))]),
        &Archive::of(&[("_rels/.rels", "<Relationships/>"), ("word/document.xml", PLAIN)]),
        &Archive::of(&[("mimetype", TEXT), ("content.xml", "\u{1}\u{2}secret")]),
        &Archive::of(&[
            ("mimetype", TEXT),
            ("content.xml", "\u{1}\u{2}secret"),
            ("META-INF/manifest.xml", "<manifest><file-entry/></manifest>"),
        ]),
        // Word's old format, whatever the name says.
        &compound(&["WordDocument", "1Table"]),
    ] {
        assert_eq!(
            read(file),
            Err(Skip::Binary),
            "{:?}",
            String::from_utf8_lossy(file)
        );
    }
    // An unfinished download has no list.
    let whole = fs::read(fixture("letter.docx")).unwrap();
    assert_eq!(read(&whole[..whole.len() / 2]), Err(Skip::Binary));
}

/// How Microsoft's programs wrap a document with a password: a file with names like these in it.
fn compound(names: &[&str]) -> Vec<u8> {
    let mut file = vec![0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];
    file.resize(3 * 512, 0xFF);
    for name in names {
        file.extend(name.encode_utf16().flat_map(u16::to_le_bytes));
        file.resize(file.len().next_multiple_of(128), 0);
    }
    file.extend([0; 900]);
    file
}

#[test]
fn a_document_with_a_password_is_known() {
    let key = "<m:manifest xmlns:m='urn:x'><m:file-entry m:full-path='content.xml'>\
        <m:encryption-data><m:algorithm/></m:encryption-data></m:file-entry></m:manifest>";
    for (what, file) in [
        ("Microsoft's", compound(&["EncryptionInfo", "EncryptedPackage"])),
        (
            "LibreOffice's",
            Archive::of(&[
                ("mimetype", TEXT),
                ("content.xml", "\u{1}\u{2}secret"),
                ("META-INF/manifest.xml", key),
            ]),
        ),
        (
            "LibreOffice's since 24.8",
            Archive::of(&[
                ("mimetype", TEXT),
                ("encrypted-package", "\u{1}\u{2}secret"),
                ("META-INF/manifest.xml", key),
            ]),
        ),
    ] {
        assert_eq!(read(&file), Err(Skip::Locked), "{what}");
    }
    // Only pictures are locked, if that: the text counts.
    let open = Archive::of(&[
        ("mimetype", TEXT),
        (
            "content.xml",
            "<document-content><p>armadillo</p></document-content>",
        ),
        ("META-INF/manifest.xml", key),
    ]);
    assert_eq!(text(&open), "armadillo");
}

/// It is looked for part by part.
#[test]
fn a_word_is_found_wherever_it_is_in_a_file() {
    let found = |at: usize, size: usize| {
        let mut file = vec![b'E'; size];
        file[at..at + 4].copy_from_slice(b"/Enc");
        holds(file.as_slice(), b"/Enc").unwrap()
    };
    let part = 1 << 16;
    for at in [
        0,
        1,
        part - 5,
        part - 4,
        part - 3,
        part - 1,
        part,
        2 * part - 6,
        2 * part,
    ] {
        assert!(found(at, 3 * part), "{at}");
        assert!(found(at, at + 4), "{at}, at the end");
    }
    for size in [0, 1, 3, 4, part, part + 1, 3 * part] {
        assert!(!holds(vec![b'/'; size].as_slice(), b"/Enc").unwrap(), "{size}");
    }
}

#[test]
fn the_list_at_the_end_counts() {
    let packed = compress_to_vec(PLAIN.as_bytes(), 6);
    let fine = |file: Vec<u8>| assert_eq!(text(&file), "armadillo");
    fine(odd(&packed, PLAIN.len(), |_| {}));
    // Another name in front of the member.
    fine(odd(&packed, PLAIN.len(), |s| s.local = "something/else.xml"));
    // Not packed.
    fine(odd(PLAIN.as_bytes(), PLAIN.len(), |s| s.method = 0));
    // Something after the archive's end, and a comment.
    let mut file = odd(&packed, PLAIN.len(), |_| {});
    file.extend([0; 40]);
    fine(file);

    let none = |file: Vec<u8>| assert_eq!(read(&file), Err(Skip::Binary));
    none(odd(&packed, PLAIN.len(), |s| s.encrypted = true));
    none(odd(&packed, PLAIN.len(), |s| s.method = 12));
    none(odd(&packed, PLAIN.len(), |s| s.at += 1));
    none(odd(&packed, PLAIN.len(), |s| s.at = 0xFFFF_FFF0));
    none(odd(&packed, PLAIN.len(), |s| s.packed = 0xFFFF_FFF0));
    none(odd(b"\xFF\xFF\xFF\xFF", PLAIN.len(), |_| {}));
    none(odd(&packed, 0, |_| {}));
    // Said to be smaller than it is: it ends there.
    let (text, whole) = read(&odd(&packed, PLAIN.len() - 16, |_| {})).unwrap();
    assert_eq!((text.as_str(), whole), ("armadillo", false));

    // A list that is somewhere else, or longer than it is.
    let archive = || {
        let mut archive = Archive::default();
        archive.add("mimetype", TEXT.as_bytes());
        archive
    };
    for (count, at) in [(1, u32::MAX - 1), (1, 3), (2, 0), (9999, 0)] {
        assert_eq!(read(&archive().finish_saying(count, at)), Err(Skip::Binary));
    }
}

/// A disk that gives an error from `good` on: nothing is said about the file then.
struct BadDisk<'a> {
    file: &'a [u8],
    bad: std::ops::Range<u64>,
}

impl Source for BadDisk<'_> {
    fn read_at(&self, into: &mut [u8], at: u64) -> io::Result<usize> {
        // Asking for one byte is how the size is found.
        if into.len() > 1 && at < self.bad.end && at + into.len() as u64 > self.bad.start {
            return Err(io::ErrorKind::Other.into());
        }
        self.file.read_at(into, at)
    }
}

#[test]
fn a_disk_error_is_not_the_document_s_fault() {
    // Longer than what is read at the end to find the list, so that the errors are in a member.
    let mut seed = 1u32;
    let noise: String = (0..200_000)
        .map(|_| {
            seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            char::from(b'a' + ((seed >> 24) % 26) as u8)
        })
        .collect();
    let file = word(&format!("<w:p><w:t>armadillo {noise}</w:t></w:p>"));
    let bad = |bad| office::read(&BadDisk { file: &file, bad }, MAX_OFFICE);
    assert!(bad(0..0).is_ok());
    assert!(file.len() > 80_000, "{}", file.len());
    assert_eq!(bad(5000..5001), Err(Skip::Unreadable));
}

#[test]
fn zip64_is_read() {
    let packed = compress_to_vec(PLAIN.as_bytes(), 6);
    let numbers = |at: u64| -> Vec<u8> {
        // Another field first.
        let mut extra = vec![0x55, 0x54, 1, 0, 9, 1, 0, 24, 0];
        for n in [PLAIN.len() as u64, packed.len() as u64, at] {
            extra.extend(n.to_le_bytes());
        }
        extra
    };
    let build = |extra: &dyn Fn(u64) -> Vec<u8>| {
        let mut archive = Archive::default();
        archive.add("_rels/.rels", relation("word/document.xml").as_bytes());
        let mut said = archive.said("word/document.xml", &packed, PLAIN.len());
        let extra = extra(u64::from(said.at));
        (said.packed, said.size, said.at) = (u32::MAX, u32::MAX, u32::MAX);
        said.extra = &extra;
        archive.add_said(said, &packed);
        archive.finish_long()
    };
    assert_eq!(text(&build(&numbers)), "armadillo");
    // Places beyond all numbers, and fields that are too short.
    assert_eq!(read(&build(&|_| numbers(u64::MAX - 3))), Err(Skip::Binary));
    assert_eq!(read(&build(&|at| numbers(at)[..20].to_vec())), Err(Skip::Binary));
    assert_eq!(read(&build(&|_| vec![1, 0, 0xFF, 0xFF])), Err(Skip::Binary));
}

#[test]
fn too_many_members_and_too_much_in_them_end_early() {
    let start = Instant::now();
    let mut archive = Archive::default();
    archive.add("mimetype", TEXT.as_bytes());
    let at = archive.said("a", &[], 0);
    for _ in 0..100_000 {
        archive.say(&at);
    }
    assert_eq!(read(&archive.finish_long()), Err(Skip::TooBig));
    // Few, but with long names.
    let mut archive = Archive::default();
    archive.add("mimetype", TEXT.as_bytes());
    let name = "x".repeat(60_000);
    let long = archive.said(&name, &[], 0);
    for _ in 0..150 {
        archive.say(&long);
    }
    assert_eq!(read(&archive.finish()), Err(Skip::TooBig));

    // Eight times the same member, each said to have 1 GiB, of zeros: what is unpacked of one,
    // and of all, has an end.
    let zeros = compress_to_vec(&vec![0; 80 << 20], 1);
    let mut archive = Archive::default();
    let mut said = archive.said("0", &zeros, 1 << 30);
    said.local = "0";
    let first = said.at;
    archive.add_said(said, &zeros);
    for name in ["1", "2", "3", "4", "5", "6", "7"] {
        let mut said = archive.said(name, &zeros, 1 << 30);
        said.at = first;
        archive.say(&said);
    }
    let file = archive.finish();
    let zip = Zip::open(&file[..], file.len() as u64).unwrap();
    let mut all = 0;
    let mut buf = vec![0; 1 << 20];
    for name in ["0", "1", "2", "3", "4", "5", "6", "7"] {
        let mut member = zip.member(zip.find(name.as_bytes()).unwrap()).unwrap();
        let mut one = 0;
        loop {
            match member.read(&mut buf).unwrap() {
                0 => break,
                n => one += n as u64,
            }
        }
        assert!(one <= MAX_MEMBER, "{name}: {one}");
        all += one;
    }
    assert_eq!(all, MAX_UNPACKED);
    assert!(start.elapsed() < Duration::from_secs(60), "{:?}", start.elapsed());
}

// ---- Broken and hostile XML ----

#[test]
fn a_document_that_breaks_off_keeps_what_was_read() {
    for rest in [
        "<w:p><w:t>okapi",
        "<w:p <<<",
        "</w:document></w:document></x>",
        "<!-- never closed",
    ] {
        let main = format!("<w:document><w:p><w:t>armadillo</w:t></w:p>{rest}");
        let file = Archive::of(&[
            ("_rels/.rels", &relation("word/document.xml")),
            ("word/document.xml", &main),
        ]);
        let (text, whole) = read(&file).unwrap();
        assert!(text.starts_with("armadillo") && !whole, "{rest}: {text:?}");
    }
}

#[test]
fn entities_of_its_own_are_not_followed() {
    let mut laughs = "<!DOCTYPE d [<!ENTITY a0 'ha'><!ENTITY file SYSTEM 'file:///etc/passwd'>".to_string();
    for i in 1..30 {
        laughs += &format!("<!ENTITY a{i} '{}'>", format!("&a{};", i - 1).repeat(10));
    }
    let main = format!("{laughs}]><w:document><w:p><w:t>so &a29;&file; what</w:t></w:p></w:document>");
    let file = Archive::of(&[
        ("_rels/.rels", &relation("word/document.xml")),
        ("word/document.xml", &main),
    ]);
    assert_eq!(text(&file), "so what");
}

#[test]
fn depth_and_size_have_an_end() {
    let start = Instant::now();
    let deep = "<w:p>".repeat(10_000) + "<w:t>deep</w:t>" + &"</w:p>".repeat(10_000);
    let (text, whole) = read(&word(&format!("<w:p><w:t>armadillo</w:t></w:p>{deep}"))).unwrap();
    assert_eq!((text.as_str(), whole), ("armadillo", false));

    let wide = format!("<w:p a='{}'><w:t>okapi</w:t></w:p>", "x".repeat(50 << 20));
    assert_eq!(read(&word(&wide)), Ok(("okapi".to_string(), true)));
    // Very many attributes, which some readers compare with each other.
    let many: String = (0..500_000)
        .map(|i: u32| [" a", &i.to_string(), "=''"].concat())
        .collect();
    let sheet = format!("<row><c{many} t='str'><v>wombat</v></c></row>");
    assert_eq!(
        read(&workbook("", &[("a", &sheet)])),
        Ok(("a\nwombat".to_string(), true))
    );
    // One long text in very many cells.
    let long = format!("<si><t>{}</t></si>", "okapi ".repeat(5000));
    let cells = "<row><c t='s'><v>0</v></c></row>".repeat(200_000);
    let (text, whole) = read(&workbook(&long, &[("a", &cells)])).unwrap();
    assert!(!whole && text.len() < MAX_READ + 40_000);
    assert!(start.elapsed() < Duration::from_secs(60), "{:?}", start.elapsed());
}

/// What costs the most memory and time, in the helper with its limits: it answers.
#[test]
fn the_helper_stands_the_worst() {
    let dir = TempDir::new();
    let mut worst = vec![
        word(&format!(
            "<w:p a='{}'><w:t>okapi</w:t></w:p>",
            "x".repeat(60 << 20)
        )),
        word(&format!("<w:p><w:t>{}</w:t></w:p>", "okapi ".repeat(10 << 20))),
        workbook(&"<si/>".repeat(12 << 20), &[("okapi", "")]),
        workbook(
            &format!("<si><t>{}</t></si>", "okapi ".repeat(10 << 20)),
            &[("okapi", "")],
        ),
        workbook("", &[("okapi", &"<row><c/></row>".repeat(4 << 20))]),
    ];
    // A million cells with the same spaces.
    worst.push(workbook(
        &format!("<si><t>{}okapi</t></si>", " ".repeat(32_000)),
        &[("okapi", &"<row><c t='s'><v>0</v></c></row>".repeat(1_000_000))],
    ));
    // Very many parts, whose names differ only at their ends.
    let mut archive = Archive::default();
    archive.add("_rels/.rels", relation("document.xml").as_bytes());
    archive.add("document.xml", PLAIN.replace("armadillo", "okapi").as_bytes());
    for i in 0..9900 {
        archive.add(&format!("header{i:0>780}.xml"), b"<w:hdr/>");
    }
    worst.push(archive.finish());
    // Four full parts: more isn't unpacked.
    let part = format!("<w:hdr>{}<w:t>okapi</w:t></w:hdr>", "<w:p/>".repeat(10 << 20));
    let mut archive = Archive::default();
    archive.add("_rels/.rels", relation("document.xml").as_bytes());
    archive.add("document.xml", PLAIN.replace("armadillo", "okapi").as_bytes());
    for i in 0..6 {
        archive.add(&format!("header{i}.xml"), part.as_bytes());
    }
    worst.push(archive.finish());
    for (i, file) in worst.iter().enumerate() {
        let path = dir.path(&format!("{i}"));
        fs::write(&path, file).unwrap();
        let mut worker = Worker::spawn(Path::new(env!("CARGO_BIN_EXE_vesper-search")), Kind::Own).unwrap();
        let start = Instant::now();
        let got = worker.read(&File::open(path).unwrap(), Group::Office, FILE_TIME);
        println!("{i}: {:?}", start.elapsed());
        let Outcome::Text { text, .. } = got else {
            panic!("{i}: {got:?}")
        };
        assert!(
            text.starts_with("okapi"),
            "{i}: {:?}",
            &text[..text.len().min(40)]
        );
    }
}

/// Random changes to real files, and to the XML in them: any answer will do, but there has to be
/// one, soon. Always the same changes, unless `VESPER_FUZZ_SEED` is another number;
/// `VESPER_FUZZ_SECONDS` has it go on for longer.
#[test]
fn random_changes_never_break_the_reader() {
    let number = |name: &str, usual: u64| std::env::var(name).map_or(usual, |v| v.parse().unwrap());
    let mut state = 0x9E37_79B9_7F4A_7C15_u64 ^ number("VESPER_FUZZ_SEED", 0);
    let mut random = move |below: usize| {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        (state % below.max(1) as u64) as usize
    };
    let mut files = Vec::new();
    for name in [
        "letter.odt",
        "letter.fodt",
        "letter.docx",
        "table.xlsx",
        "slides.pptx",
        "excel.xlsx",
    ] {
        files.push(fs::read(fixture(name)).unwrap());
    }
    let until = Instant::now() + Duration::from_secs(number("VESPER_FUZZ_SECONDS", 3));
    let mut rounds = 0;
    while Instant::now() < until {
        rounds += 1;
        let mut file = files[random(files.len())].clone();
        let zipped = file.starts_with(b"PK");
        if zipped && random(2) == 0 {
            file = repacked(&file, &mut random);
        } else {
            damage(&mut file, &mut random);
            if zipped && !file.is_empty() {
                // Most of what is wrong with an archive is wrong with its list.
                let from = file.len().saturating_sub(1500);
                for _ in 0..random(4) {
                    let at = from + random(file.len() - from);
                    file[at] = random(256) as u8;
                }
            }
        }
        let start = Instant::now();
        if let Ok((text, _)) = read(&file) {
            assert!(text.len() < 64 << 20);
        }
        assert!(start.elapsed() < Duration::from_secs(10), "round {rounds}");
    }
    assert!(rounds > 20, "{rounds}");
}

fn damage(bytes: &mut Vec<u8>, random: &mut impl FnMut(usize) -> usize) {
    for _ in 0..=random(6) {
        if bytes.is_empty() {
            return;
        }
        let at = random(bytes.len());
        let len = random(40).min(bytes.len() - at);
        match random(5) {
            0 => bytes[at] = random(256) as u8,
            1 => bytes[at..at + len].fill([0, 0xFF, b'<', b'&'][random(4)]),
            2 => drop(bytes.drain(at..at + len)),
            3 => {
                let part = bytes[at..at + len].to_vec();
                let to = random(bytes.len());
                bytes.splice(to..to, part);
            }
            _ if random(20) == 0 => bytes.truncate(at),
            _ => bytes[at] ^= 1 << random(8),
        }
    }
}

/// The archive again, with its XML damaged but well packed.
fn repacked(file: &[u8], random: &mut impl FnMut(usize) -> usize) -> Vec<u8> {
    let zip = Zip::open(file, file.len() as u64).unwrap();
    let mut archive = Archive::default();
    for (i, name) in zip.names().enumerate() {
        let mut data = Vec::new();
        let member = zip.member(i);
        member.unwrap().read_to_end(&mut data).unwrap();
        if random(2) == 0 {
            damage(&mut data, random);
        }
        archive.add(std::str::from_utf8(name).unwrap(), &data);
    }
    archive.finish()
}
