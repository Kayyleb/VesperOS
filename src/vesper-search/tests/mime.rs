//! File types from names, icons, and Baloo's categories.

mod common;

use common::TempDir;
use vesper_search::mime::{CATEGORIES, FOLDER, Kind, MimeTable, UNKNOWN, category, kinds};

fn table(globs: &str) -> MimeTable {
    MimeTable::parse(globs.as_bytes(), b"")
}

fn category_name(mime: &str, is_dir: bool, size: i64) -> &'static str {
    CATEGORIES[category(mime, is_dir, size)].2
}

#[test]
fn the_highest_weight_wins_then_the_longest_pattern() {
    let t = table(
        "# a comment\n\
         50:application/gzip:*.gz\n\
         50:application/x-compressed-tar:*.tar.gz\n\
         80:text/x-high:*.hi\n\
         10:text/x-low-long:*.long.hi\n\
         50:text/x-makefile:makefile\n\
         50:text/plain:*.txt\n",
    );
    // Equal weight: the longer pattern.
    assert_eq!(t.type_of(b"a.tar.gz"), "application/x-compressed-tar");
    assert_eq!(t.type_of(b"a.gz"), "application/gzip");
    // The same whichever is listed first.
    let reversed = table(
        "50:application/x-compressed-tar:*.tar.gz\n\
         50:application/gzip:*.gz\n",
    );
    assert_eq!(reversed.type_of(b"a.tar.gz"), "application/x-compressed-tar");
    assert_eq!(reversed.type_of(b"a.gz"), "application/gzip");
    let gz_first = table(
        "50:application/gzip:*.gz\n\
         50:application/x-compressed-tar:*.tar.gz\n",
    );
    assert_eq!(gz_first.type_of(b"a.tar.gz"), "application/x-compressed-tar");
    // A higher weight beats a longer pattern.
    assert_eq!(t.type_of(b"a.long.hi"), "text/x-high");
    // A literal name, in any case.
    assert_eq!(t.type_of(b"Makefile"), "text/x-makefile");
    assert_eq!(t.type_of(b"makefile"), "text/x-makefile");
    assert_eq!(t.type_of(b"makefile.bak"), UNKNOWN);
    assert_eq!(t.type_of(b"notes.TXT"), "text/plain");
    assert_eq!(t.type_of(b"no-such-extension.zzz"), "application/octet-stream");
    assert_eq!(t.type_of(b""), UNKNOWN);
}

#[test]
fn case_is_ignored_unless_the_cs_flag_is_set() {
    let t = table(
        "50:text/x-insensitive:*.ABC\n\
         50:text/x-upper:*.C:cs\n\
         50:text/x-lower:*.c:cs\n\
         50:text/x-flagged:*.d:weird,cs\n",
    );
    // Without the flag, the pattern and the name are both folded.
    assert_eq!(t.type_of(b"a.abc"), "text/x-insensitive");
    assert_eq!(t.type_of(b"A.ABC"), "text/x-insensitive");
    assert_eq!(t.type_of(b"a.AbC"), "text/x-insensitive");
    // With it, both directions are exact.
    assert_eq!(t.type_of(b"a.C"), "text/x-upper");
    assert_eq!(t.type_of(b"a.c"), "text/x-lower");
    assert_eq!(t.type_of(b"a.d"), "text/x-flagged");
    assert_eq!(t.type_of(b"a.D"), UNKNOWN);
}

#[test]
fn question_marks_and_classes_match_one_character() {
    let t = table(
        "50:text/x-q:img?.png\n\
         50:text/x-class:*.[ch]\n\
         50:text/x-range:part[0-9][0-9].bin\n\
         50:text/x-not:*.[!a-c]z\n\
         50:text/x-caret:*.[^x]q\n",
    );
    assert_eq!(t.type_of(b"img1.png"), "text/x-q");
    assert_eq!(t.type_of(b"img.png"), UNKNOWN);
    assert_eq!(t.type_of(b"img12.png"), UNKNOWN);
    assert_eq!(t.type_of(b"main.c"), "text/x-class");
    assert_eq!(t.type_of(b"main.h"), "text/x-class");
    assert_eq!(t.type_of(b"main.o"), UNKNOWN);
    assert_eq!(t.type_of(b"part07.bin"), "text/x-range");
    assert_eq!(t.type_of(b"part7a.bin"), UNKNOWN);
    assert_eq!(t.type_of(b"part7.bin"), UNKNOWN);
    // Negation, with a range.
    assert_eq!(t.type_of(b"a.dz"), "text/x-not");
    assert_eq!(t.type_of(b"a.bz"), UNKNOWN);
    assert_eq!(t.type_of(b"a.az"), UNKNOWN);
    assert_eq!(t.type_of(b"a.cz"), UNKNOWN);
    assert_eq!(t.type_of(b"a.yq"), "text/x-caret");
    assert_eq!(t.type_of(b"a.xq"), UNKNOWN);
}

#[test]
fn lines_that_do_not_parse_are_skipped() {
    let t = table(
        "garbage\n\
         50:text/x-short\n\
         abc:text/x-weight:*.w\n\
         50::*.nomime\n\
         50:text/x-nopattern:\n\
         \n\
         # 50:text/x-commented:*.cm\n\
         -3:text/x-negative:*.neg\n\
         50:text/x-good:*.good\n",
    );
    assert_eq!(t.type_of(b"a.good"), "text/x-good");
    for name in [&b"a.w"[..], b"a.nomime", b"a.cm", b"a.neg", b"garbage", b"a.q"] {
        assert_eq!(t.type_of(name), UNKNOWN, "{}", String::from_utf8_lossy(name));
    }
    // An empty table knows nothing.
    assert_eq!(MimeTable::default().type_of(b"a.txt"), UNKNOWN);
}

#[test]
fn names_that_are_not_utf8_still_match_by_their_ending() {
    let t = table("50:text/plain:*.txt\n");
    assert_eq!(t.type_of(b"\xff\xfe name.txt"), "text/plain");
    assert_eq!(t.type_of(b"\xff\xfe name"), UNKNOWN);
}

#[test]
fn icons_come_from_the_table_else_the_type_with_a_dash() {
    let t = MimeTable::parse(
        b"",
        b"application/pdf:x-office-document\n\
          text/plain:text-x-generic\n\
          broken line\n\
          :no-type\n\
          no-icon:\n",
    );
    assert_eq!(t.icon_of("application/pdf"), "x-office-document");
    assert_eq!(t.icon_of("text/plain"), "text-x-generic");
    assert_eq!(t.icon_of("image/png"), "image-png");
    assert_eq!(t.icon_of(FOLDER), "inode-directory");
    assert_eq!(t.icon_of("no-icon"), "no-icon");
    assert_eq!(MimeTable::default().icon_of("audio/mpeg"), "audio-mpeg");
}

#[test]
fn load_reads_both_tables_and_a_missing_folder_gives_an_empty_table() {
    let tmp = TempDir::new();
    let dir = tmp.dir("mime");
    std::fs::write(dir.join("globs2"), "50:text/x-foo:*.foo\n").unwrap();
    std::fs::write(dir.join("icons"), "text/x-foo:foo-icon\n").unwrap();
    let t = MimeTable::load(&dir);
    assert_eq!(t.type_of(b"a.foo"), "text/x-foo");
    assert_eq!(t.icon_of("text/x-foo"), "foo-icon");
    let none = MimeTable::load(&dir.join("missing"));
    assert_eq!(none.type_of(b"a.foo"), UNKNOWN);
}

#[test]
fn kinds_follow_baloo() {
    assert_eq!(kinds("audio/mpeg"), [Kind::Audio]);
    assert_eq!(kinds("video/mp4"), [Kind::Video]);
    assert_eq!(kinds("image/png"), [Kind::Image]);
    assert_eq!(kinds("text/x-python"), [Kind::Text]);
    assert_eq!(kinds("text/plain"), [Kind::Text, Kind::Document]);
    assert_eq!(
        kinds("application/vnd.ms-excel"),
        [Kind::Spreadsheet, Kind::Document]
    );
    assert_eq!(
        kinds("application/vnd.ms-powerpoint"),
        [Kind::Presentation, Kind::Document]
    );
    assert_eq!(kinds("application/vnd.oasis.opendocument.text"), [Kind::Document]);
    assert_eq!(kinds("application/x-compressed-tar"), [Kind::Archive]);
    assert_eq!(kinds("application/x-bzip-compressed-tar"), [Kind::Archive]);
    assert!(kinds("application/octet-stream").is_empty());
    assert!(kinds("inode/directory").is_empty());
}

#[test]
fn the_categories_are_in_baloos_order_ending_with_files() {
    let order: Vec<&str> = CATEGORIES.iter().map(|c| c.2).collect();
    assert_eq!(
        order,
        [
            "Audio",
            "Images",
            "Videos",
            "Spreadsheets",
            "Presentations",
            "Folders",
            "Documents",
            "Archives",
            "Texts",
            "Files"
        ]
    );
    assert_eq!(CATEGORIES.last().unwrap().0, None);
}

#[test]
fn files_land_in_baloos_categories() {
    let cases = [
        ("application/pdf", "Documents"),
        ("application/msword", "Documents"),
        ("application/vnd.oasis.opendocument.text", "Documents"),
        ("text/plain", "Documents"),
        ("text/markdown", "Documents"),
        (
            "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            "Spreadsheets",
        ),
        ("application/vnd.oasis.opendocument.spreadsheet", "Spreadsheets"),
        ("application/vnd.ms-excel", "Spreadsheets"),
        (
            "application/vnd.openxmlformats-officedocument.presentationml.presentation",
            "Presentations",
        ),
        ("application/vnd.oasis.opendocument.presentation", "Presentations"),
        ("application/vnd.ms-powerpoint", "Presentations"),
        ("audio/mpeg", "Audio"),
        ("audio/flac", "Audio"),
        ("image/png", "Images"),
        // Image comes before Document in the order.
        ("image/vnd.djvu+multipage", "Images"),
        ("video/mp4", "Videos"),
        ("text/x-python", "Texts"),
        ("application/zip", "Archives"),
        ("application/x-compressed-tar", "Archives"),
        ("application/x-7z-compressed", "Archives"),
        ("application/octet-stream", "Files"),
        ("application/x-something-new", "Files"),
    ];
    for (mime, want) in cases {
        assert_eq!(category_name(mime, false, 10), want, "{mime}");
    }
}

#[test]
fn folders_and_empty_files_have_their_own_rules() {
    assert_eq!(category_name(FOLDER, true, 4096), "Folders");
    assert_eq!(category_name(FOLDER, true, 0), "Folders");
    // A folder is a folder whatever its name's type says.
    assert_eq!(category_name("image/png", true, 10), "Folders");
    // An empty file has no type.
    assert_eq!(category_name("application/pdf", false, 0), "Files");
    assert_eq!(category_name("audio/mpeg", false, 0), "Files");
    // The audio category carries its translation context.
    assert!(CATEGORIES[category("audio/mpeg", false, 1)].1.is_some());
    assert!(CATEGORIES[category("image/png", false, 1)].1.is_none());
}
