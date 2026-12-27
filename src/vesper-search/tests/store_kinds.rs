//! store_kinds.rs
//!
//! The 2d schema's derived columns (`ext`, `kinds`, `initials`), the `entry_kinds` and
//! `opens` tables kept beside `entries`, and the `globs2` identity, read straight from
//! an on-disk index.
//!
//! Author: Kayyleb
//! Created: 2026-12-16
//! License: GPL-3.0-or-later

mod common;

use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::sync::Arc;

use common::{TempDir, changed, crawl_root, drain, set_mtime};
use rusqlite::Connection;
use vesper_search::crawl::crawl;
use vesper_search::live::{Engine, Event, Never};
use vesper_search::mime::{Kind, MimeTable};
use vesper_search::policy::Policy;
use vesper_search::rules::Rules;
use vesper_search::store::{SCHEMA_VERSION, Stat, Store};

const GLOBS: &[u8] = b"50:application/pdf:*.pdf\n50:image/png:*.png\n50:text/plain:*.txt\n\
    50:application/vnd.oasis.opendocument.presentation:*.odp\n50:application/gzip:*.gz\n\
    50:application/json:*.json\n50:application/vnd.oasis.opendocument.spreadsheet:*.ods\n";

fn table() -> Arc<MimeTable> {
    Arc::new(MimeTable::parse(GLOBS, b""))
}

const DOC: i64 = 1 << Kind::Document as i64;
const IMAGE: i64 = 1 << Kind::Image as i64;
const TEXT: i64 = 1 << Kind::Text as i64;
const PRESENTATION: i64 = 1 << Kind::Presentation as i64;

fn cols(db: &Path, id: i64) -> (String, i64, String) {
    Connection::open(db)
        .unwrap()
        .query_row(
            "SELECT ext, kinds, initials FROM entries WHERE id = ?1",
            [id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap()
}

fn rows(conn: &Connection, sql: &str) -> Vec<(i64, i64, i64)> {
    let mut st = conn.prepare(sql).unwrap();
    st.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap()
}

/// Checks that `entry_kinds` holds exactly one `(bit, mtime, id)` per kind bit of every
/// entry, and that no `opens` row outlives its entry. Returns the `entry_kinds` rows.
fn check(db: &Path) -> usize {
    let conn = Connection::open(db).unwrap();
    let expected = rows(
        &conn,
        "SELECT b, mtime, id FROM entries,
             (SELECT column1 AS b FROM (VALUES (1),(2),(4),(8),(16),(32),(64),(128)))
         WHERE kinds & b ORDER BY 1, 2, 3",
    );
    let stored = rows(&conn, "SELECT kind, mtime, id FROM entry_kinds ORDER BY 1, 2, 3");
    assert_eq!(stored, expected);
    let orphans: i64 = conn
        .query_row(
            "SELECT count(*) FROM opens WHERE id NOT IN (SELECT id FROM entries)",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(orphans, 0, "opens rows outlived their entries");
    stored.len()
}

fn id(s: &Store, p: &Path) -> i64 {
    s.find(p)
        .unwrap()
        .unwrap_or_else(|| panic!("{} not indexed", p.display()))
}

fn stat_of(p: &Path) -> Stat {
    let m = fs::symlink_metadata(p).unwrap();
    Stat {
        dev: m.dev(),
        is_dir: m.is_dir(),
        size: m.len() as i64,
        mtime: m.mtime(),
        ino: m.ino(),
    }
}

fn empty_file(t: &TempDir, rel: &str) -> std::path::PathBuf {
    let p = t.file(rel);
    fs::write(&p, b"").unwrap();
    p
}

#[test]
fn a_crawl_fills_the_extension_kinds_and_initials_of_every_name() {
    let t = TempDir::new();
    let home = t.dir("home");
    let cases: &[(&str, &str, i64, &str)] = &[
        ("Invoice-Report.PDF", "pdf", DOC, "ir"),
        (
            "MyTaxReturn2024.ods",
            "ods",
            DOC | (1 << Kind::Spreadsheet as i64),
            "mtr2",
        ),
        ("HTMLParser.rs", "rs", 0, "h"),
        ("Notes", "", 0, "n"),
        (".profile", "", 0, "p"),
        ("name.", "", 0, "n"),
        ("Makefile", "", 0, "m"),
        ("archive.TAR.GZ", "gz", 1 << Kind::Archive as i64, "at"),
        (".config.json", "json", 0, "c"),
        ("notes.txt", "txt", DOC | TEXT, "n"),
        ("slides.odp", "odp", DOC | PRESENTATION, "s"),
        ("Über Straße_Ελλάδα.png", "png", IMAGE, "üsε"),
        ("---", "", 0, ""),
        ("café.ödt", "ödt", 0, "c"),
    ];
    for (name, ..) in cases {
        t.file(&format!("home/{name}"));
    }
    let empty = empty_file(&t, "home/empty.pdf");
    let dotted = t.dir("home/photos.2024");
    let my_photos = t.dir("home/my.photos");
    let pdf_dir = t.dir("home/backup.pdf");
    let db = t.path("index.sqlite");
    let s = Store::open_with(&db, table()).unwrap();
    // Hidden names too (".profile").
    crawl(&s, &Rules::new(vec![home.clone()], vec![], true)).unwrap();
    for (name, ext, kinds, initials) in cases {
        let got = cols(&db, id(&s, &home.join(name)));
        assert_eq!(got, (ext.to_string(), *kinds, initials.to_string()), "{name}");
    }
    assert_eq!(cols(&db, id(&s, &empty)), ("pdf".into(), 0, "e".into()));
    // Folders have no extension or kinds, and keep their dots in the initials.
    assert_eq!(cols(&db, id(&s, &dotted)), (String::new(), 0, "p2".into()));
    assert_eq!(cols(&db, id(&s, &my_photos)), (String::new(), 0, "mp".into()));
    assert_eq!(cols(&db, id(&s, &pdf_dir)), (String::new(), 0, "bp".into()));
    // The root: its own name, not its full path.
    assert_eq!(cols(&db, id(&s, &home)), (String::new(), 0, "h".into()));
    // Every bit of every file has its entry_kinds row: pdf, ods (2), gz, txt (2), odp (2), png.
    assert_eq!(check(&db), 9);
}

#[test]
fn bytes_that_are_not_utf8_break_words_in_the_initials() {
    let t = TempDir::new();
    let db = t.path("index.sqlite");
    let s = Store::open_with(&db, table()).unwrap();
    let g = s.begin_crawl().unwrap();
    let root = s.upsert_root(&t.path("r"), g).unwrap();
    // U+FFFD stands for the bad byte: not a letter, so "Bar" starts a word.
    let a = s.upsert(root, b"caf\xe9Bar.txt", false, 1, 1, g).unwrap();
    assert_eq!(cols(&db, a), ("txt".into(), DOC | TEXT, "cb".into()));
    let b = s.upsert(root, b"\xff\xfe.pdf", false, 1, 1, g).unwrap();
    assert_eq!(cols(&db, b), ("pdf".into(), DOC, String::new()));
    let c = s.upsert(root, b"x.\xff", false, 1, 1, g).unwrap();
    assert_eq!(cols(&db, c), ("\u{fffd}".into(), 0, "x".into()));
    assert_eq!(check(&db), 3);
}

/// A real file whose name isn't UTF-8 (Linux filesystems allow it; macOS ones don't).
#[cfg(target_os = "linux")]
#[test]
fn a_crawled_name_that_is_not_utf8_gets_its_columns() {
    use std::ffi::OsStr;
    use std::os::unix::ffi::OsStrExt;
    let t = TempDir::new();
    let home = t.dir("home");
    let p = home.join(OsStr::from_bytes(b"R\xe9sum\xe9Final.PDF"));
    fs::write(&p, b"x").unwrap();
    let db = t.path("index.sqlite");
    let s = Store::open_with(&db, table()).unwrap();
    crawl_root(&s, &home);
    assert_eq!(cols(&db, id(&s, &p)), ("pdf".into(), DOC, "rsf".into()));
}

#[test]
fn entry_kinds_and_opens_follow_every_writer_and_every_delete() {
    let t = TempDir::new();
    let home = t.dir("home");
    let a = t.file("home/docs/a.pdf");
    t.file("home/docs/b.txt");
    t.file("home/docs/sub/c.png");
    t.file("home/.hidden/d.pdf");
    t.file("home/e.odp");
    t.file("home/keep/f.png");
    t.file("home/keep/g.pdf");
    let empty = empty_file(&t, "home/empty.pdf");
    let db = t.path("index.sqlite");
    let s = Store::open_with(&db, table()).unwrap();
    crawl(&s, &Rules::new(vec![home.clone()], vec![], true)).unwrap();
    // pdf, txt (2), png, pdf, odp (2), png, pdf; the empty file none.
    assert_eq!(check(&db), 9);
    // A row in opens for every entry; ids only grow, so these are the ids up to `last`.
    let last: i64 = {
        let c = Connection::open(&db).unwrap();
        c.execute(
            "INSERT INTO opens(id, score, at) SELECT id, 1.0, 0 FROM entries",
            [],
        )
        .unwrap();
        c.query_row("SELECT max(id) FROM entries", [], |r| r.get(0))
            .unwrap()
    };
    let opens_match = || {
        let c = Connection::open(&db).unwrap();
        let (opens, entries): (i64, i64) = c
            .query_row(
                "SELECT (SELECT count(*) FROM opens), (SELECT count(*) FROM entries WHERE id <= ?1)",
                [last],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(opens, entries, "a surviving entry lost its opens row");
    };
    let root = id(&s, &home);
    let docs = id(&s, &home.join("docs"));
    let g = || s.generation().unwrap();

    // A crawl that sees a new mtime (upsert).
    set_mtime(&a, 1000);
    crawl(&s, &Rules::new(vec![home.clone()], vec![], true)).unwrap();
    assert_eq!(check(&db), 9);
    // The empty file gets content (put): it takes its kinds.
    fs::write(&empty, b"x").unwrap();
    s.put(root, b"empty.pdf", &stat_of(&empty), g()).unwrap();
    assert_eq!(cols(&db, id(&s, &empty)).1, DOC);
    assert_eq!(check(&db), 10);
    // And loses them when emptied again.
    fs::write(&empty, b"").unwrap();
    s.put(root, b"empty.pdf", &stat_of(&empty), g()).unwrap();
    assert_eq!(check(&db), 9);
    // Only the mtime changes (put).
    let a_id = id(&s, &a);
    s.put(
        docs,
        b"a.pdf",
        &Stat {
            mtime: 2000,
            ..stat_of(&a)
        },
        g(),
    )
    .unwrap();
    assert_eq!(check(&db), 9);
    // An update of the mtime alone (no writer does one today: the trigger must still).
    Connection::open(&db)
        .unwrap()
        .execute("UPDATE entries SET mtime = mtime + 7 WHERE kinds != 0", [])
        .unwrap();
    assert_eq!(check(&db), 9);
    // Renames recompute every column (move_row).
    s.move_row(a_id, docs, b"PhotoAlbum.png", g()).unwrap();
    assert_eq!(cols(&db, a_id), ("png".into(), IMAGE, "pa".into()));
    assert_eq!(check(&db), 9);
    let c_id = id(&s, &home.join("docs/sub/c.png"));
    s.move_row(c_id, root, b"c.unknown", g()).unwrap();
    assert_eq!(cols(&db, c_id), ("unknown".into(), 0, "c".into()));
    assert_eq!(check(&db), 8);
    // A file renamed over a file: the row at the name stays, the moving one goes.
    let b_id = id(&s, &home.join("docs/b.txt"));
    let e_id = id(&s, &home.join("e.odp"));
    let moved = s.move_row(b_id, root, b"e.odp", g()).unwrap();
    assert!(moved.replaced);
    assert!(s.row(b_id).unwrap().is_none());
    assert_eq!(cols(&db, e_id), ("odp".into(), DOC | PRESENTATION, "e".into()));
    assert_eq!(check(&db), 6);
    opens_match();
    // A file replaced by a folder (put): the file's row goes.
    let fresh = s
        .put(
            root,
            b"e.odp",
            &Stat {
                is_dir: true,
                ino: 77,
                ..Stat::default()
            },
            g(),
        )
        .unwrap();
    assert!(fresh.fresh && fresh.id != e_id);
    assert_eq!(check(&db), 4);
    opens_match();
    // Hidden entries purged.
    s.purge_hidden().unwrap();
    assert!(s.find(&home.join(".hidden/d.pdf")).unwrap().is_none());
    assert_eq!(check(&db), 3);
    opens_match();
    // A folder's children.
    s.delete_children(docs).unwrap();
    assert!(s.row(a_id).unwrap().is_none());
    assert_eq!(check(&db), 2);
    opens_match();
    // A scoped sweep: what a walk of `keep` at a newer generation didn't see.
    let keep = id(&s, &home.join("keep"));
    let g2 = s.begin_crawl().unwrap();
    s.upsert(keep, b"f.png", false, 1, 5, g2).unwrap();
    s.sweep_under(keep, g2).unwrap();
    assert!(s.find(&home.join("keep/g.pdf")).unwrap().is_none());
    assert_eq!(check(&db), 1);
    opens_match();
    // A subtree.
    s.delete_subtree(keep).unwrap();
    assert_eq!(check(&db), 0);
    opens_match();
    // A whole-index sweep.
    s.upsert(root, b"late.pdf", false, 1, 9, g2).unwrap();
    assert_eq!(check(&db), 1);
    let g3 = s.begin_crawl().unwrap();
    s.upsert_root(&home, g3).unwrap();
    s.sweep(g3).unwrap();
    assert_eq!(check(&db), 0);
    opens_match();
    let opens: i64 = Connection::open(&db)
        .unwrap()
        .query_row("SELECT count(*) FROM opens", [], |r| r.get(0))
        .unwrap();
    assert_eq!(opens, 1, "only the root is left");
}

#[test]
fn live_deletes_and_renames_keep_the_tables_in_step() {
    let t = TempDir::new();
    let home = t.dir("home");
    let gone = t.file("home/work/gone.pdf");
    t.file("home/work/report.txt");
    t.file("home/work/deep/x.png");
    let db = t.path("index.sqlite");
    let store = Store::open_with(&db, table()).unwrap();
    let mut e = Engine::start(
        store,
        &Policy::default_for(&home, b""),
        common::FakeNotify::default(),
        b"",
        &[],
    )
    .unwrap();
    drain(&mut e, &Never);
    assert_eq!(check(&db), 4);
    let work = id(&e.store, &home.join("work"));
    let gone_id = id(&e.store, &gone);
    let report = id(&e.store, &home.join("work/report.txt"));
    Connection::open(&db)
        .unwrap()
        .execute(
            "INSERT INTO opens(id, score, at) VALUES (?1, 1.0, 0), (?2, 1.0, 0)",
            [gone_id, report],
        )
        .unwrap();
    let apply = |e: &mut Engine<common::FakeNotify>, events: Vec<Event>| {
        e.queue(events);
        e.apply().unwrap();
        assert_eq!(e.pending(), 0);
    };
    fs::remove_file(&gone).unwrap();
    apply(&mut e, vec![changed(work, b"gone.pdf")]);
    assert!(e.store.row(gone_id).unwrap().is_none());
    assert_eq!(check(&db), 3);
    // A live rename gives the row the new name's columns.
    fs::rename(home.join("work/report.txt"), home.join("work/Slide-Deck.odp")).unwrap();
    apply(
        &mut e,
        vec![
            Event::MovedFrom {
                dir: work,
                name: b"report.txt".to_vec(),
                cookie: 7,
            },
            Event::MovedTo {
                dir: work,
                name: b"Slide-Deck.odp".to_vec(),
                cookie: 7,
            },
        ],
    );
    assert_eq!(id(&e.store, &home.join("work/Slide-Deck.odp")), report);
    assert_eq!(cols(&db, report), ("odp".into(), DOC | PRESENTATION, "sd".into()));
    assert_eq!(check(&db), 3);
    // A folder deleted live takes its subtree's rows.
    fs::remove_dir_all(home.join("work/deep")).unwrap();
    apply(&mut e, vec![changed(work, b"deep")]);
    assert_eq!(check(&db), 2);
    let opens: Vec<i64> = Connection::open(&db)
        .unwrap()
        .prepare("SELECT id FROM opens")
        .unwrap()
        .query_map([], |r| r.get(0))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap();
    assert_eq!(opens, [report]);
}

fn globs2(db: &Path) -> i64 {
    Connection::open(db)
        .unwrap()
        .query_row("SELECT value FROM meta WHERE key = 'globs2'", [], |r| r.get(0))
        .unwrap()
}

/// Every entry's id, kinds and size, in id order.
fn kinds_by_id(db: &Path) -> Vec<(i64, i64, i64)> {
    rows(
        &Connection::open(db).unwrap(),
        "SELECT id, kinds, size FROM entries ORDER BY id",
    )
}

#[test]
fn reopening_with_the_same_globs2_changes_nothing_and_icons_do_not_count() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/a.pdf");
    t.file("home/b.png");
    let db = t.path("index.sqlite");
    let first = table();
    let s = Store::open_with(&db, Arc::clone(&first)).unwrap();
    assert_eq!(globs2(&db), first.identity(), "a new index records its table");
    crawl_root(&s, &home);
    assert!(!s.refresh_kinds().unwrap());
    drop(s);
    let before = kinds_by_id(&db);
    // Change what the index holds, so a recompute (wrongly) run would show.
    Connection::open(&db)
        .unwrap()
        .execute("UPDATE entries SET kinds = 0 WHERE NOT is_dir", [])
        .unwrap();
    let with_icons = Arc::new(MimeTable::parse(GLOBS, b"application/pdf:x-pdf\n"));
    assert_eq!(with_icons.identity(), first.identity());
    let s = Store::open_with(&db, with_icons).unwrap();
    assert!(!s.refresh_kinds().unwrap());
    let after = kinds_by_id(&db);
    assert_eq!(after.len(), before.len());
    assert!(after.iter().all(|&(_, kinds, _)| kinds == 0), "{after:?}");
    assert_eq!(globs2(&db), first.identity());
}

#[test]
fn a_changed_globs2_recomputes_the_kinds_of_files_gone_from_disk() {
    let t = TempDir::new();
    let home = t.dir("home");
    let names = ["a.pdf", "b.png", "c.txt", "d.mp3", "e.odp"];
    for n in names {
        t.file(&format!("home/{n}"));
    }
    empty_file(&t, "home/empty.mp3");
    t.dir("home/folder.mp3");
    let db = t.path("index.sqlite");
    let s = Store::open_with(&db, table()).unwrap();
    crawl_root(&s, &home);
    // pdf, png, txt (2), odp (2); mp3 isn't in this table.
    assert_eq!(check(&db), 6);
    let incarnation = s.incarnation().unwrap();
    drop(s);
    // Nothing on disk any more: only a recompute can change the kinds.
    fs::remove_dir_all(&home).unwrap();
    // pdf is now an image type, png unknown, mp3 audio; txt and odp as before.
    let changed_globs: &[u8] = b"50:image/x-pdf:*.pdf\n50:audio/mpeg:*.mp3\n50:text/plain:*.txt\n\
        50:application/vnd.oasis.opendocument.presentation:*.odp\n";
    let new = Arc::new(MimeTable::parse(changed_globs, b""));
    assert_ne!(new.identity(), table().identity());
    let s = Store::open_with(&db, Arc::clone(&new)).unwrap();
    assert_eq!(s.incarnation().unwrap(), incarnation, "not rebuilt");
    assert_eq!(globs2(&db), new.identity());
    let conn = Connection::open(&db).unwrap();
    let mut st = conn
        .prepare("SELECT raw, is_dir, size, kinds FROM entries WHERE parent != 0")
        .unwrap();
    let all: Vec<(Vec<u8>, bool, i64, i64)> = st
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap();
    assert_eq!(all.len(), 7);
    for (raw, is_dir, size, kinds) in &all {
        let name = String::from_utf8_lossy(raw);
        assert_eq!(*kinds, new.kind_bits(raw, *is_dir, *size), "{name}");
        let want = match name.as_ref() {
            "a.pdf" => IMAGE,
            "d.mp3" => 1 << Kind::Audio as i64,
            "c.txt" => DOC | TEXT,
            "e.odp" => DOC | PRESENTATION,
            _ => 0,
        };
        assert_eq!(*kinds, want, "{name}");
    }
    // a, d, c (2), e (2).
    assert_eq!(check(&db), 6);
    assert!(!s.refresh_kinds().unwrap(), "done once");
}

#[test]
fn an_index_of_schema_five_is_rebuilt_on_open() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/a.pdf");
    let db = t.path("index.sqlite");
    let s = Store::open_with(&db, table()).unwrap();
    crawl_root(&s, &home);
    let old = s.incarnation().unwrap();
    drop(s);
    Connection::open(&db)
        .unwrap()
        .execute("UPDATE meta SET value = 5 WHERE key = 'schema'", [])
        .unwrap();
    let s = Store::open_with(&db, table()).unwrap();
    assert_eq!(s.entry_count().unwrap(), 0);
    assert_ne!(s.incarnation().unwrap(), old);
    let schema: i64 = Connection::open(&db)
        .unwrap()
        .query_row("SELECT value FROM meta WHERE key = 'schema'", [], |r| r.get(0))
        .unwrap();
    assert_eq!((schema, SCHEMA_VERSION), (7, 7));
    assert_eq!(globs2(&db), table().identity());
}
