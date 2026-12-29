//! documents.rs
//!
//! Reading documents into the content index: which files, when again, and what happens to one
//! that changes, moves or is replaced while it is read. The helper is played by the test here
//! (the real one is in `extract.rs` and, from end to end, in `cli_content.rs`).
//!
//! Author: Kayyleb
//! Created: 2026-12-26
//! License: GPL-3.0-or-later

mod common;

use std::cell::RefCell;
use std::fs::{self, File};
use std::io::{self, Read};
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use common::{TempDir, is_root, set_mtime};
use vesper_search::content::{Budget, Identity, Unread, UnreadFiles, search_content};
use vesper_search::crawl::crawl;
use vesper_search::documents::{Stats, group_of, read_documents};
use vesper_search::extract::{Fail, Group, Outcome, Skip};
use vesper_search::mime::{MIME_DIR, MimeTable};
use vesper_search::never_read::NeverRead;
use vesper_search::query::parse;
use vesper_search::rules::Rules;
use vesper_search::store::{Error, Store};

fn table() -> Arc<MimeTable> {
    let globs = b"50:text/plain:*.txt\n50:text/markdown:*.md\n50:image/png:*.png\n\
        50:image/svg+xml:*.svg\n50:text/html:*.html\n50:message/rfc822:*.eml\n\
        50:text/vnd.trolltech.linguist:*.ts\n50:application/json:*.json\n";
    let subclasses = b"text/markdown text/plain\nimage/svg+xml application/xml\n\
        application/xml text/plain\ntext/html text/plain\nmessage/rfc822 text/plain\n\
        text/vnd.trolltech.linguist application/xml\napplication/json text/javascript\n\
        text/javascript text/plain\n";
    Arc::new(MimeTable::parse(globs, b"").with_subclasses(subclasses))
}

/// A home folder with an index of its names and of its texts.
struct Home {
    dir: TempDir,
    store: Store,
    rules: Rules,
    asked: RefCell<Vec<String>>,
}

impl Home {
    fn new() -> Home {
        let dir = TempDir::new();
        let home = dir.dir("home");
        let store = Store::open_with(&dir.path("index.sqlite"), table()).unwrap();
        store.attach_content(&dir.path("content.sqlite")).unwrap();
        Home {
            dir,
            store,
            rules: Rules::new(vec![home], vec![], true),
            asked: RefCell::default(),
        }
    }

    fn path(&self, name: &str) -> PathBuf {
        self.dir.path("home").join(name)
    }

    fn write(&self, name: &str, text: &str) -> PathBuf {
        let path = self.path(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, text).unwrap();
        path
    }

    /// Crawls the names and reads with `ask`, which gets the file's text and the file.
    fn read_with(&self, ask: &mut dyn FnMut(&str) -> io::Result<Outcome>) -> Result<Stats, Error> {
        crawl(&self.store, &self.rules).unwrap();
        self.only_read(ask)
    }

    fn only_read(&self, ask: &mut dyn FnMut(&str) -> io::Result<Outcome>) -> Result<Stats, Error> {
        self.asked.borrow_mut().clear();
        let never = NeverRead::new(&self.path(""), &|_| None).unwrap();
        read_documents(
            &self.store,
            &self.rules,
            &never,
            &table(),
            &mut |file: &File, group| {
                assert!(matches!(group, Group::Text | Group::Html));
                let mut text = String::new();
                { file }.read_to_string(&mut text).unwrap();
                self.asked.borrow_mut().push(text.clone());
                ask(&text)
            },
        )
    }

    fn read(&self) -> Stats {
        self.read_with(&mut |text| Ok(whole(text))).unwrap()
    }

    fn asked(&self) -> Vec<String> {
        self.asked.borrow().clone()
    }

    fn id(&self, name: &str) -> i64 {
        self.store.find(&self.path(name)).unwrap().unwrap()
    }

    fn state(&self, name: &str) -> Option<String> {
        self.store.doc(self.id(name)).unwrap().map(|doc| doc.state)
    }

    /// The names of the files whose text has `word`.
    fn found(&self, word: &str) -> Vec<String> {
        let found = search_content(&self.store, &parse(word), 20, &|_| true, Budget::unlimited());
        let mut names: Vec<_> = found
            .unwrap()
            .hits
            .iter()
            .map(|h| h.path.file_name().unwrap().to_str().unwrap().to_string())
            .collect();
        names.sort();
        names
    }
}

fn whole(text: &str) -> Outcome {
    Outcome::Text {
        text: text.to_string(),
        partial: false,
    }
}

const NONE: Stats = Stats {
    read: 0,
    partial: 0,
    kept: 0,
    skipped: 0,
    failed: 0,
    later: 0,
    removed: 0,
};

// Which files

#[test]
fn text_is_read_and_what_only_counts_as_text_is_not() {
    let t = table();
    for name in [
        "a.txt",
        "A.TXT",
        "a.md",
        "a.json",
        "a.ts",
        "a.tsx",
        "a.Rmd",
        "LICENSE",
        "Dockerfile",
        "notes",
    ] {
        assert_eq!(group_of(&t, name.as_bytes()), Some(Group::Text), "{name}");
    }
    for name in [
        "a.png",
        "a.svg",
        "a.xml",
        "a.eml",
        "a.conf",
        "a.ini",
        "a",
        "a.txt.png",
        "license.png",
        "ts",
    ] {
        assert_eq!(group_of(&t, name.as_bytes()), None, "{name}");
    }
    // Text to the system, and web pages with a reader of their own.
    assert_eq!(group_of(&t, b"a.html"), Some(Group::Html));
}

/// What Debian's own table makes of office files' names.
#[test]
fn with_the_system_s_types_office_files_are_read() {
    if !Path::new(MIME_DIR).join("subclasses").exists() {
        return;
    }
    let t = MimeTable::system();
    for name in "a.odt a.ods a.odp a.fodt a.fods a.fodp a.docx a.xlsx a.pptx a.ppsx a.docm a.xlsm a.pptm \
                 a.ppsm A.DOCX"
        .split_whitespace()
    {
        assert_eq!(group_of(&t, name.as_bytes()), Some(Group::Office), "{name}");
    }
}

/// The same for books, web pages and PDFs.
#[test]
fn with_the_system_s_types_books_web_pages_and_pdfs_are_read() {
    if !Path::new(MIME_DIR).join("subclasses").exists() {
        return;
    }
    let t = MimeTable::system();
    for (name, group) in [
        ("a.epub", Group::Ebook),
        ("A.EPUB", Group::Ebook),
        ("a.html", Group::Html),
        ("a.htm", Group::Html),
        ("a.xhtml", Group::Html),
        ("a.xht", Group::Html),
        ("a.pdf", Group::Pdf),
        ("A.PDF", Group::Pdf),
    ] {
        assert_eq!(group_of(&t, name.as_bytes()), Some(group), "{name}");
    }
    // Not one file with all that belongs to a page, nor books of other kinds.
    for name in "a.mhtml a.mht a.mobi a.fb2 a.azw3 a.djvu a.cbz a.ps a.pdf.gz a.xps".split_whitespace() {
        assert_eq!(group_of(&t, name.as_bytes()), None, "{name}");
    }
}

/// What Debian's own table makes of common names.
#[test]
fn with_the_system_s_types_common_documents_are_read() {
    if !Path::new(MIME_DIR).join("subclasses").exists() {
        assert!(
            std::env::var_os("VESPER_REQUIRE_MIME").is_none(),
            "no shared-mime-info here"
        );
        return;
    }
    let t = MimeTable::system();
    for name in "a.txt a.md a.org a.rst a.tex a.bib a.csv a.tsv a.json a.yaml a.toml a.sql a.log a.diff \
                 a.c a.h a.cpp a.rs a.go a.py a.rb a.pl a.php a.js a.ts a.tsx a.jsx a.vue a.css a.java a.kt \
                 a.swift a.sh a.zsh a.lua a.hs a.qml a.srt a.po a.ipynb a.desktop a.service README Makefile \
                 CMakeLists.txt COPYING LICENSE CHANGELOG AUTHORS Dockerfile"
        .split_whitespace()
    {
        assert_eq!(group_of(&t, name.as_bytes()), Some(Group::Text), "{name}");
    }
    for name in "a.xml a.svg a.rtf a.eml a.mbox a.ics a.vcs a.vcf a.ps a.eps a.pfb a.hqx \
                 a.uue a.ldif a.pcf a.ica a.p7s a.obj a.m3u a.gltf a.doc a.ott a.odg a.dotx a.xlsb a.png \
                 a.mp4 a.zip a.deb a.sqlite3 a.conf a.ini a.cfg a.env a.unknown a"
        .split_whitespace()
    {
        assert_eq!(group_of(&t, name.as_bytes()), None, "{name}");
    }
}

#[test]
fn a_type_is_a_kind_of_all_those_above_it() {
    let t = table();
    assert!(t.is_a("application/json", "text/plain"));
    assert!(t.is_a("text/plain", "text/plain"));
    assert!(!t.is_a("text/plain", "application/json"));
    assert!(!t.is_a("image/png", "text/plain"));
    let circle = MimeTable::parse(b"", b"").with_subclasses(b"a/a b/b\nb/b c/c\nc/c a/a\nno-parent\n");
    assert!(circle.is_a("a/a", "c/c"));
    assert!(!circle.is_a("a/a", "d/d"));
}

// A pass

#[test]
fn only_new_and_changed_documents_are_read() {
    let home = Home::new();
    home.write("a.txt", "a heron");
    home.write("Notes/b.md", "a kingfisher");
    home.write("c.png", "a picture of a heron");
    home.write("empty.txt", "");
    assert_eq!(home.read(), Stats { read: 3, ..NONE });
    assert_eq!(home.found("heron"), ["a.txt"]);
    assert_eq!(home.state("empty.txt").as_deref(), Some("empty"));
    assert_eq!(home.state("c.png"), None);

    assert_eq!(home.read(), Stats { kept: 3, ..NONE });
    assert!(home.asked().is_empty());

    home.write("a.txt", "a grebe");
    home.write("new.txt", "an egret");
    fs::remove_file(home.path("Notes/b.md")).unwrap();
    assert_eq!(
        home.read(),
        Stats {
            read: 2,
            kept: 1,
            ..NONE
        }
    );
    assert_eq!(home.asked().len(), 2);
    assert!(home.found("heron").is_empty() && home.found("kingfisher").is_empty());
    assert_eq!(home.found("grebe"), ["a.txt"]);
}

#[test]
fn a_change_that_only_the_file_shows_is_noticed() {
    let home = Home::new();
    let path = home.write("a.txt", "a heron");
    home.read();
    // The same size and the same second: the names index has nothing new.
    let second = fs::metadata(&path).unwrap().modified().unwrap();
    fs::write(&path, "a grebe").unwrap();
    File::open(&path)
        .unwrap()
        .set_modified(second + std::time::Duration::from_nanos(1_000))
        .unwrap();
    let stats = home.only_read(&mut |text| Ok(whole(text))).unwrap();
    assert_eq!(stats, Stats { read: 1, ..NONE });
    assert_eq!(home.found("grebe"), ["a.txt"]);
    // Even the same time: the time of the change itself can't be set.
    let time = fs::metadata(&path).unwrap().modified().unwrap();
    std::thread::sleep(std::time::Duration::from_millis(20));
    fs::write(&path, "a finch").unwrap();
    File::open(&path).unwrap().set_modified(time).unwrap();
    assert_eq!(home.read(), Stats { read: 1, ..NONE });
    assert_eq!(home.found("finch"), ["a.txt"]);
}

#[test]
fn the_last_changed_are_read_first() {
    let home = Home::new();
    for (name, time) in [("old.txt", 1_000), ("newest.txt", 3_000), ("newer.txt", 2_000)] {
        set_mtime(&home.write(name, name), time);
    }
    home.read();
    assert_eq!(home.asked(), ["newest.txt", "newer.txt", "old.txt"]);
}

#[test]
fn another_version_of_the_reader_reads_again() {
    let home = Home::new();
    let path = home.write("a.txt", "a heron");
    home.read();
    let (id, identity) = (home.id("a.txt"), Identity::of(&path).unwrap());
    for (group, version) in [
        ("text", Group::Text.version() - 1),
        ("office", Group::Text.version()),
    ] {
        home.store.put_text(id, &identity, group, version, "old").unwrap();
        assert_eq!(home.read(), Stats { read: 1, ..NONE });
        assert_eq!(home.found("heron"), ["a.txt"]);
    }
}

#[test]
fn a_part_of_a_text_is_marked_as_one() {
    let home = Home::new();
    home.write("a.txt", "a heron and more");
    let stats = home
        .read_with(&mut |_| {
            Ok(Outcome::Text {
                text: "a heron".into(),
                partial: true,
            })
        })
        .unwrap();
    assert_eq!(
        stats,
        Stats {
            read: 1,
            partial: 1,
            ..NONE
        }
    );
    assert_eq!(home.state("a.txt").as_deref(), Some("partial"));
}

// What is never read

#[test]
fn nothing_that_must_not_be_read_is_opened() {
    let home = Home::new();
    home.write("ok.txt", "fine");
    home.write(".hidden.txt", "hidden");
    home.write(".config/a.txt", "hidden");
    home.write("Passwords/bank.txt", "secret");
    home.write("backup codes.txt", "secret");
    home.write("store/.gpg-id", "me");
    home.write("store/deep/a.txt", "secret");
    home.write("node_modules/x/readme.md", "installed");
    symlink(home.path("ok.txt"), home.path("link.txt")).unwrap();
    let pipe = home.path("pipe.txt");
    assert!(
        std::process::Command::new("mkfifo")
            .arg(&pipe)
            .status()
            .unwrap()
            .success()
    );
    let stats = home.read();
    assert_eq!(home.asked(), ["fine"]);
    assert_eq!(
        stats,
        Stats {
            read: 1,
            skipped: 8,
            ..NONE
        }
    );
    for name in ["Passwords/bank.txt", "link.txt", "store/deep/a.txt"] {
        assert_eq!(
            home.state(name),
            None,
            "{name}: the index doesn't say it is there"
        );
    }
}

#[test]
fn a_text_goes_when_its_file_may_not_be_read_any_more() {
    let mut home = Home::new();
    home.write("Taxes/a.txt", "a heron");
    home.write("Work/b.txt", "a heron");
    home.write("c.txt", "a heron");
    assert_eq!(home.read().read, 3);
    home.write("Taxes/.gpg-id", "me");
    assert_eq!(
        home.read(),
        Stats {
            kept: 2,
            skipped: 1,
            ..NONE
        }
    );
    assert_eq!(home.found("heron"), ["b.txt", "c.txt"]);
    // The rules changed and the names haven't been crawled since.
    home.rules = Rules::new(vec![home.path("")], vec![home.path("Work")], true);
    home.only_read(&mut |text| Ok(whole(text))).unwrap();
    assert_eq!(home.found("heron"), ["c.txt"]);
}

#[test]
fn a_text_of_a_file_that_is_no_document_is_taken_out() {
    let home = Home::new();
    let path = home.write("a.png", "x");
    crawl(&home.store, &home.rules).unwrap();
    let identity = Identity::of(&path).unwrap();
    home.store
        .put_text(home.id("a.png"), &identity, "text", 1, "a heron")
        .unwrap();
    assert_eq!(home.read(), Stats { removed: 1, ..NONE });
    assert!(home.found("heron").is_empty());
}

#[test]
fn a_secret_that_the_helper_lets_through_is_not_stored() {
    let home = Home::new();
    home.write("a.txt", "a heron");
    home.read();
    home.write("a.txt", &format!("a heron, and glpat{}", "-MADEUPMADEUP1234MADE"));
    assert_eq!(home.read(), Stats { skipped: 1, ..NONE });
    assert!(home.found("heron").is_empty(), "the old text is gone too");
    // The same as for a file that isn't text.
    home.write("b.txt", "b");
    home.read_with(&mut |_| Ok(Outcome::Skipped(Skip::Binary)))
        .unwrap();
    assert_eq!(home.state("a.txt"), home.state("b.txt"));
    assert_eq!(home.state("a.txt").as_deref(), Some("skipped"));
}

// Files that can't be read

#[test]
fn a_file_that_fails_is_not_tried_again_until_it_changes() {
    for (outcome, state) in [
        (Outcome::Failed(Fail::Crashed), "crashed"),
        (Outcome::Failed(Fail::Timeout), "timeout"),
        (Outcome::Failed(Fail::BadReply), "bad reply"),
        (Outcome::Failed(Fail::Killed), "killed"),
        (Outcome::Skipped(Skip::Secret), "skipped"),
        (Outcome::Skipped(Skip::Binary), "skipped"),
        (Outcome::Skipped(Skip::Encoding), "skipped"),
        (Outcome::Skipped(Skip::TooBig), "skipped"),
        (Outcome::Skipped(Skip::Locked), "locked"),
        (Outcome::Skipped(Skip::NoText), "empty"),
    ] {
        let home = Home::new();
        home.write("a.txt", "a heron");
        let failed = u64::from(matches!(outcome, Outcome::Failed(_)));
        let stats = home.read_with(&mut |_| Ok(outcome.clone())).unwrap();
        assert_eq!(
            stats,
            Stats {
                failed,
                skipped: 1 - failed,
                ..NONE
            }
        );
        assert_eq!(home.state("a.txt").as_deref(), Some(state));
        assert_eq!(home.read(), Stats { kept: 1, ..NONE }, "{state}");
        assert!(home.asked().is_empty());
        home.write("a.txt", "a longer heron");
        assert_eq!(home.read(), Stats { read: 1, ..NONE });
        assert_eq!(home.found("heron"), ["a.txt"]);
    }
}

/// Each file in the list of those that can't be found by their text, by name.
fn unread(home: &Home, most: usize, shown: &dyn Fn(&Path) -> bool) -> (Vec<(String, Unread)>, u64, u64) {
    let UnreadFiles { files, more, unnamed } = home.store.unread_documents(most, &mut |p| shown(p)).unwrap();
    let name = |p: &Path| {
        p.strip_prefix(home.path(""))
            .unwrap()
            .to_str()
            .unwrap()
            .to_string()
    };
    let files = files.iter().map(|(path, why)| (name(path), *why)).collect();
    (files, more, unnamed)
}

#[test]
fn the_files_without_a_text_are_listed_with_the_reason() {
    let home = Home::new();
    for (name, text) in [
        ("a.txt", "a heron"),
        ("blank.txt", " \n"),
        ("picture.html", "no text"),
        ("locked.md", "locked"),
        ("broken.md", "crashed"),
        ("slow.md", "timeout"),
        ("sub/secret.txt", "secret"),
        ("binary.txt", "binary"),
        ("latin.txt", "encoding"),
    ] {
        home.write(name, text);
    }
    let big = File::create(home.path("big.txt")).unwrap();
    big.set_len(Group::Text.max_file() + 1).unwrap();
    let mut say = |text: &str| {
        Ok(match text.trim_matches('\0') {
            "no text" => Outcome::Skipped(Skip::NoText),
            "locked" => Outcome::Skipped(Skip::Locked),
            "crashed" => Outcome::Failed(Fail::Crashed),
            "timeout" => Outcome::Failed(Fail::Timeout),
            "secret" => Outcome::Skipped(Skip::Secret),
            "binary" => Outcome::Skipped(Skip::Binary),
            "encoding" => Outcome::Skipped(Skip::Encoding),
            "" => Outcome::Skipped(Skip::TooBig),
            text => whole(text),
        })
    };
    home.read_with(&mut say).unwrap();
    let all = |_: &Path| true;
    let (files, more, unnamed) = unread(&home, 100, &all);
    let expected = [
        ("big.txt", Unread::TooBig),
        ("broken.md", Unread::Broken),
        ("locked.md", Unread::Locked),
        ("picture.html", Unread::NoText),
        ("slow.md", Unread::Broken),
    ];
    let files_with_a_reason = expected.map(|(name, _)| name);
    assert_eq!(files, expected.map(|(name, why)| (name.to_string(), why)));
    // Which of these three may hold a secret isn't said, nor what they are called.
    assert_eq!((more, unnamed), (0, 3));
    let counts = home.store.content_counts().unwrap();
    assert_eq!((counts.unread, counts.failed, counts.texts), (5, 2, 1));

    // Only so many, and the others in numbers.
    let (few, more, unnamed) = unread(&home, 2, &all);
    assert_eq!((few.len(), more, unnamed), (2, 3, 3));
    // Those that may not be shown aren't counted among the others.
    let (files, more, unnamed) = unread(&home, 100, &|p| p.extension().is_some_and(|e| e == "txt"));
    assert_eq!((files.len(), more, unnamed), (1, 0, 3));
    // Only files with a reason are looked up at all.
    home.store
        .unread_documents(100, &mut |p| {
            assert!(files_with_a_reason.iter().any(|name| p.ends_with(name)), "{p:?}");
            true
        })
        .unwrap();

    // One that changes and can be read then leaves the list.
    home.write("locked.md", "a heron without a password");
    home.read_with(&mut say).unwrap();
    let (files, ..) = unread(&home, 100, &all);
    assert!(files.iter().all(|(name, _)| name != "locked.md"), "{files:?}");
}

/// When the names index was made again, the texts' ids are other files' until the re-key.
#[test]
fn no_wrong_file_is_listed_after_a_names_rebuild() {
    let mut home = Home::new();
    home.write("b/locked.md", "locked");
    home.read_with(&mut |_| Ok(Outcome::Skipped(Skip::Locked)))
        .unwrap();
    let all = |_: &Path| true;
    let locked = || vec![("b/locked.md".to_string(), Unread::Locked)];
    assert_eq!(unread(&home, 100, &all).0, locked());

    for n in 0..5 {
        home.write(&format!("holiday{n}.md"), "a heron");
    }
    home.store = Store::open_with(&home.dir.path("again.sqlite"), table()).unwrap();
    crawl(&home.store, &home.rules).unwrap();
    home.store
        .attach_content(&home.dir.path("content.sqlite"))
        .unwrap();
    assert_eq!(unread(&home, 100, &all), (vec![], 0, 0));
    home.store.rekey_content().unwrap();
    assert_eq!(unread(&home, 100, &all).0, locked());
}

#[test]
fn a_reason_has_the_same_name_both_ways() {
    for why in [
        Unread::Locked,
        Unread::NoText,
        Unread::TooBig,
        Unread::NoRoom,
        Unread::Broken,
    ] {
        assert_eq!(Unread::from_name(why.name()), Some(why));
    }
    assert_eq!(Unread::from_name(""), None);
}

#[test]
fn what_is_not_the_file_s_doing_is_tried_again_and_its_old_text_goes() {
    let home = Home::new();
    for outcome in [
        Outcome::Skipped(Skip::Unreadable),
        Outcome::Skipped(Skip::Unknown),
        Outcome::NotTried,
    ] {
        home.write("a.txt", "a heron");
        assert_eq!(home.read().read, 1);
        std::thread::sleep(std::time::Duration::from_millis(20));
        home.write("a.txt", "a grebe");
        let stats = home.read_with(&mut |_| Ok(outcome.clone())).unwrap();
        assert_eq!(stats, Stats { later: 1, ..NONE });
        assert_eq!(home.state("a.txt"), None);
        assert!(home.found("heron").is_empty());
    }
    if !is_root() {
        fs::set_permissions(home.path("a.txt"), fs::Permissions::from_mode(0o000)).unwrap();
        assert_eq!(home.read(), Stats { later: 1, ..NONE });
        assert!(home.asked().is_empty());
    }
}

#[test]
fn without_a_helper_reading_stops_and_keeps_what_it_has() {
    let home = Home::new();
    for (name, time) in [("1.txt", 3_000), ("2.txt", 2_000), ("3.txt", 1_000)] {
        set_mtime(&home.write(name, &format!("heron {name}")), time);
    }
    let got = home.read_with(&mut |text| {
        if text == "heron 2.txt" {
            return Err(io::Error::other("no helper"));
        }
        Ok(whole(text))
    });
    assert!(matches!(got, Err(Error::Io(_))));
    assert_eq!(home.found("heron"), ["1.txt"]);
    assert_eq!(
        home.read(),
        Stats {
            read: 2,
            kept: 1,
            ..NONE
        }
    );
}

// While a file is read

#[test]
fn a_file_that_changes_while_it_is_read_is_not_stored() {
    // Again and again: a change right after the file was made may get the same time.
    for i in 0..20 {
        let home = Home::new();
        let path = home.write("a.txt", "a heron");
        let stats = home
            .read_with(&mut |text| {
                match i % 4 {
                    0 => fs::write(&path, "a grebe").unwrap(),
                    1 => fs::write(&path, "a grebe that grew").unwrap(),
                    2 => File::options()
                        .write(true)
                        .open(&path)
                        .unwrap()
                        .set_len(1)
                        .unwrap(),
                    _ => fs::remove_file(&path).unwrap(),
                }
                Ok(whole(text))
            })
            .unwrap();
        assert_eq!(stats, Stats { later: 1, ..NONE }, "{i}");
        assert!(home.found("heron").is_empty(), "{i}");
    }
}

#[test]
fn a_file_replaced_while_it_is_read_is_not_stored() {
    let home = Home::new();
    let path = home.write("a.txt", "a heron");
    let other = home.write("other", "a grebe");
    let mut replace = |text: &str| {
        // The open file stays as it is, but for the time its last name went.
        fs::rename(&other, &path).unwrap();
        Ok(whole(text))
    };
    assert_eq!(home.read_with(&mut replace).unwrap(), Stats { later: 1, ..NONE });
    assert!(home.found("heron").is_empty());
}

#[test]
fn a_folder_hidden_or_closed_while_its_file_is_read_keeps_the_text_out() {
    let hide = |home: &Home| fs::rename(home.path("Taxes"), home.path(".Taxes")).unwrap();
    let mark = |home: &Home| drop(home.write("Taxes/.gpg-id", "me"));
    let link = |home: &Home| {
        fs::rename(home.path("Taxes"), home.path(".Taxes")).unwrap();
        symlink(home.path(".Taxes"), home.path("Taxes")).unwrap();
    };
    for (what, change) in [
        ("hide", &hide as &dyn Fn(&Home)),
        ("mark", &mark),
        ("link", &link),
    ] {
        let home = Home::new();
        home.write("Taxes/a.txt", "a heron");
        let stats = home
            .read_with(&mut |text| {
                change(&home);
                Ok(whole(text))
            })
            .unwrap();
        assert_eq!(stats, Stats { later: 1, ..NONE }, "{what}");
        assert!(home.found("heron").is_empty(), "{what}");
        assert_eq!(home.state("Taxes/a.txt"), None, "{what}");
    }
}

#[test]
fn a_folder_replaced_by_a_link_since_the_crawl_is_not_followed() {
    let home = Home::new();
    home.write("Docs/a.txt", "a heron");
    crawl(&home.store, &home.rules).unwrap();
    fs::rename(home.path("Docs"), home.path("Elsewhere")).unwrap();
    symlink(home.path("Elsewhere"), home.path("Docs")).unwrap();
    home.only_read(&mut |text| Ok(whole(text))).unwrap();
    assert!(home.asked().is_empty());
}

/// Backup and clean-up tools go by when a file was last used.
#[cfg(target_os = "linux")]
#[test]
fn reading_is_not_a_use_of_the_file() {
    use std::time::{Duration, UNIX_EPOCH};
    let home = Home::new();
    let path = home.write("a.txt", "a heron");
    // Used before it was changed: any other reading would set the time.
    let used = UNIX_EPOCH + Duration::from_secs(1_000);
    File::open(&path)
        .unwrap()
        .set_times(fs::FileTimes::new().set_accessed(used))
        .unwrap();
    assert_eq!(home.read().read, 1);
    assert_eq!(fs::metadata(&path).unwrap().accessed().unwrap(), used);
}
