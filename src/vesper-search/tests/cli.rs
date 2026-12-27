//! cli.rs
//!
//! The command-line tool, run as a process.
//!
//! Author: Kayyleb
//! Created: 2026-12-10
//! License: GPL-3.0-or-later

mod common;

use std::collections::BTreeSet;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use common::TempDir;
use vesper_search::store::Store;

fn run(home: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_vesper-search"))
        .args(args)
        .current_dir(home)
        .env("RUST_LOG", "debug")
        .env("HOME", home)
        .env_remove("XDG_STATE_HOME")
        .output()
        .unwrap()
}

fn text(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

fn success(home: &Path, args: &[&str]) -> Output {
    let out = run(home, args);
    assert!(out.status.success(), "{args:?}: {}", text(&out.stderr));
    out
}

#[test]
fn index_then_query_prints_matching_paths() {
    let t = TempDir::new();
    let home = t.dir("home");
    let report = t.file("home/Docs/Annual Report 2026.pdf");
    t.file("home/Docs/Annual Summary.txt");
    t.file("home/Docs/Weekly Report.txt");
    let db = t.path("idx.sqlite");
    let db = db.to_str().unwrap();
    success(&home, &["index", "--db", db, home.to_str().unwrap()]);
    let out = success(&home, &["query", "--db", db, "annual", "report"]);
    assert_eq!(text(&out.stdout), format!("{}\n", report.display()));
    // A typo still finds it.
    let out = success(&home, &["query", "--db", db, "anual report"]);
    assert_eq!(text(&out.stdout), format!("{}\n", report.display()));
}

#[test]
fn query_takes_the_launcher_filters() {
    let t = TempDir::new();
    let home = t.dir("home");
    let pdf = t.file("home/Tax Returns/return.pdf");
    t.file("home/Tax Returns/return.txt");
    t.file("home/return.pdf");
    let db = t.path("idx.sqlite");
    let db = db.to_str().unwrap();
    success(&home, &["index", "--db", db, home.to_str().unwrap()]);
    let out = success(
        &home,
        &["query", "--db", db, "return", "ext:pdf", "in:\"tax returns\""],
    );
    assert_eq!(text(&out.stdout), format!("{}\n", pdf.display()));
    let out = success(&home, &["query", "--db", db, "ext:txt"]);
    assert_eq!(text(&out.stdout).lines().count(), 1);
}

#[test]
fn query_joins_its_words_with_one_space_before_reading_filters() {
    let t = TempDir::new();
    let home = t.dir("home");
    let pdf = t.file("home/Tax Returns/return.pdf");
    t.file("home/Tax Returns/return.txt");
    t.file("home/return.pdf");
    let notes = t.file("home/notes.txt");
    let db = t.path("idx.sqlite");
    let db = db.to_str().unwrap();
    common::set_mtime(&notes, 100);
    common::set_mtime(&t.path("home/Tax Returns/return.txt"), 200);
    success(&home, &["index", "--db", db, home.to_str().unwrap()]);
    // The quoted folder name spans two arguments: joined, it is "tax returns".
    let out = success(
        &home,
        &["query", "--db", db, "return", "in:\"Tax", "Returns\"", "EXT:pdf"],
    );
    assert_eq!(text(&out.stdout), format!("{}\n", pdf.display()));
    // Filters alone: every text file, newest first.
    let out = success(&home, &["query", "--db", db, "ext:txt"]);
    assert_eq!(
        text(&out.stdout),
        format!(
            "{}\n{}\n",
            t.path("home/Tax Returns/return.txt").display(),
            notes.display()
        )
    );
    // in: alone, or naming no folder, prints nothing.
    for q in [&["in:tax"][..], &["return", "in:nowhere"]] {
        let mut args = vec!["query", "--db", db];
        args.extend_from_slice(q);
        assert_eq!(text(&success(&home, &args).stdout), "", "{q:?}");
    }
}

#[test]
fn output_never_logs_the_query_or_paths() {
    let t = TempDir::new();
    let home = t.dir("home");
    let diary = t.file("home/secret-diary-entry.txt");
    let db = t.path("idx.sqlite");
    let db = db.to_str().unwrap();
    let out = success(&home, &["index", "--db", db, home.to_str().unwrap()]);
    assert!(out.stdout.is_empty());
    let err = text(&out.stderr);
    assert!(err.contains("indexed 1 entries"), "{err}");
    assert!(
        !err.contains("secret") && !err.contains(home.to_str().unwrap()),
        "{err}"
    );
    let out = success(&home, &["query", "--db", db, "secret-diary"]);
    assert_eq!(text(&out.stdout), format!("{}\n", diary.display()));
    assert!(
        out.stderr.is_empty(),
        "query wrote to stderr: {}",
        text(&out.stderr)
    );
    let out = success(&home, &["query", "--db", db, "nothing-matches-this"]);
    assert!(out.stdout.is_empty() && out.stderr.is_empty());
}

#[test]
fn the_default_index_is_in_home_state_and_private() {
    let t = TempDir::new();
    let home = t.dir("home");
    let f = t.file("home/default-place.txt");
    success(&home, &["index", home.to_str().unwrap()]);
    let dir = home.join(".local/state/vesper/search");
    assert_eq!(fs::metadata(&dir).unwrap().permissions().mode() & 0o777, 0o700);
    assert_eq!(
        fs::metadata(dir.join("index.sqlite"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
    let out = success(&home, &["query", "default-place"]);
    assert_eq!(text(&out.stdout), format!("{}\n", f.display()));
    // The index lives under a hidden folder, so it is never a result itself.
    assert!(success(&home, &["query", "index.sqlite"]).stdout.is_empty());
}

#[test]
fn xdg_state_home_is_honoured() {
    let t = TempDir::new();
    let home = t.dir("home");
    let state = t.dir("state");
    let out = Command::new(env!("CARGO_BIN_EXE_vesper-search"))
        .args(["index", home.to_str().unwrap()])
        .env("HOME", &home)
        .env("XDG_STATE_HOME", &state)
        .output()
        .unwrap();
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert!(state.join("vesper/search/index.sqlite").exists());
    assert!(!home.join(".local").exists());
}

#[test]
fn exclusions_given_to_index_apply_to_queries() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/Private/budget-real.ods");
    let shown = t.file("home/budget-shared.ods");
    let db = t.path("idx.sqlite");
    let db = db.to_str().unwrap();
    let private = t.path("home/Private");
    success(
        &home,
        &[
            "index",
            "--db",
            db,
            "--exclude",
            private.to_str().unwrap(),
            home.to_str().unwrap(),
        ],
    );
    // Simulate a stale row under the excluded folder. The matching file
    // exists, so only the persisted exclusion can hide it from the CLI.
    let store = Store::open(Path::new(db)).unwrap();
    assert_eq!(store.excludes().unwrap(), [private]);
    let g = store.begin_crawl().unwrap();
    let root = store.upsert_root(&home, g).unwrap();
    let folder = store.upsert(root, b"Private", true, 0, 1, g).unwrap();
    store.upsert(folder, b"budget-real.ods", false, 1, 1, g).unwrap();
    assert_eq!(store.substring("budget", 10, 0).unwrap().len(), 2);
    drop(store);
    assert_eq!(
        text(&success(&home, &["query", "--db", db, "budget"]).stdout),
        format!("{}\n", shown.display())
    );
}

#[test]
fn limit_caps_the_results() {
    let t = TempDir::new();
    let home = t.dir("home");
    let photos: BTreeSet<_> = (0..5).map(|i| t.file(&format!("home/photo-{i}.jpg"))).collect();
    let db = t.path("idx.sqlite");
    let db = db.to_str().unwrap();
    success(&home, &["index", "--db", db, home.to_str().unwrap()]);
    let out = success(&home, &["query", "--db", db, "--limit", "3", "photo"]);
    let paths: Vec<_> = text(&out.stdout).lines().map(PathBuf::from).collect();
    assert_eq!(paths.len(), 3);
    let distinct: BTreeSet<_> = paths.into_iter().collect();
    assert_eq!(distinct.len(), 3);
    assert!(distinct.is_subset(&photos));
}

#[test]
fn limit_one_prefers_an_older_name_start_on_the_second_page() {
    let t = TempDir::new();
    let home = t.dir("home");
    let older = t.file("home/memo");
    t.file("home/amemo");
    let db = t.path("index.sqlite");
    let store = Store::open(&db).unwrap();
    store.begin().unwrap();
    let g = store.begin_crawl().unwrap();
    let root = store.upsert_root(&home, g).unwrap();
    store.upsert(root, b"memo", false, 1, 0, g).unwrap();
    store.upsert(root, b"amemo", false, 1, 2_001, g).unwrap();
    // These absent paths fill the first prefix page ahead of the live exact match.
    // The newer substring-only match is visible on the first substring page.
    for mtime in 1..=2_000 {
        let name = format!("memo-deleted-{mtime}");
        store.upsert(root, name.as_bytes(), false, 1, mtime, g).unwrap();
    }
    store.commit().unwrap();

    let out = success(
        &home,
        &["query", "--db", db.to_str().unwrap(), "--limit", "1", "memo"],
    );
    assert_eq!(text(&out.stdout), format!("{}\n", older.display()));
}

#[test]
fn usage_errors_exit_2() {
    let t = TempDir::new();
    let home = t.dir("home");
    for args in [
        &[][..],
        &["frobnicate"],
        &["index"],
        &["query"],
        &["query", "   "],
        &["query", "--limit", "0", "x"],
        &["query", "--limit", "many", "x"],
        &["query", "--limit"],
        &["index", "--bogus", "."],
        &["query", "--hidden", "x"],
        &["query", "--exclude", "/tmp", "x"],
    ] {
        let out = run(&home, args);
        assert_eq!(out.status.code(), Some(2), "{args:?}: {}", text(&out.stderr));
        assert!(text(&out.stderr).contains("usage:"), "{args:?}");
    }
}

#[test]
fn runtime_errors_exit_1() {
    let t = TempDir::new();
    let home = t.dir("home");
    let db = t.path("idx.sqlite");
    let db = db.to_str().unwrap();
    let out = run(&home, &["query", "--db", db, "anything"]);
    assert_eq!(out.status.code(), Some(1));
    assert!(text(&out.stderr).contains("no index yet"));
    let file = t.file("not-a-folder.txt");
    let out = run(&home, &["index", "--db", db, file.to_str().unwrap()]);
    assert_eq!(out.status.code(), Some(1));
    assert!(text(&out.stderr).contains("not a folder"));
    let out = run(&home, &["index", "--db", db, t.path("missing").to_str().unwrap()]);
    assert_eq!(out.status.code(), Some(1));
}

#[test]
fn a_query_starting_with_dashes_after_a_separator() {
    let t = TempDir::new();
    let home = t.dir("home");
    let f = t.file("home/--weird-name.txt");
    let db = t.path("idx.sqlite");
    let db = db.to_str().unwrap();
    success(&home, &["index", "--db", db, home.to_str().unwrap()]);
    let out = success(&home, &["query", "--db", db, "--", "--weird"]);
    assert_eq!(text(&out.stdout), format!("{}\n", f.display()));
}

#[test]
fn a_db_that_is_not_an_index_is_left_alone() {
    let t = TempDir::new();
    let home = t.dir("home");
    let doc = t.path("thesis.docx");
    fs::write(&doc, b"years of work").unwrap();
    for args in [
        vec!["query", "--db", doc.to_str().unwrap(), "anything"],
        vec!["index", "--db", doc.to_str().unwrap(), home.to_str().unwrap()],
    ] {
        let out = run(&home, &args);
        assert_eq!(out.status.code(), Some(1), "{args:?}");
        assert!(text(&out.stderr).contains("not a vesper-search index"));
        assert_eq!(fs::read(&doc).unwrap(), b"years of work");
    }
}

#[test]
fn query_hides_files_deleted_since_the_crawl() {
    let t = TempDir::new();
    let home = t.dir("home");
    let f = t.file("home/deleted-later.txt");
    let db = t.path("idx.sqlite");
    let db = db.to_str().unwrap();
    success(&home, &["index", "--db", db, home.to_str().unwrap()]);
    assert_eq!(
        success(&home, &["query", "--db", db, "deleted-later"]).stdout,
        format!("{}\n", f.display()).as_bytes()
    );
    fs::remove_file(&f).unwrap();
    let out = success(&home, &["query", "--db", db, "deleted-later"]);
    assert!(out.stdout.is_empty());
}

#[test]
fn an_unknown_option_to_query_is_not_echoed() {
    let t = TempDir::new();
    let home = t.dir("home");
    let out = run(&home, &["query", "--my-secret-search"]);
    assert_eq!(out.status.code(), Some(2));
    assert!(!text(&out.stderr).contains("secret"), "{}", text(&out.stderr));
}

#[test]
fn an_empty_file_at_the_index_path_is_never_taken_over() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/recovery-report");
    let dir = t.dir("home/.local/state/vesper/search");
    let db = dir.join("index.sqlite");
    fs::File::create(&db).unwrap();
    fs::set_permissions(&db, fs::Permissions::from_mode(0o640)).unwrap();
    // The same file, given explicitly and found at the default path: refused both ways.
    let explicit = [
        vec!["index", "--db", db.to_str().unwrap(), home.to_str().unwrap()],
        vec!["query", "--db", db.to_str().unwrap(), "report"],
    ];
    let implicit = [vec!["index", home.to_str().unwrap()], vec!["query", "report"]];
    for args in explicit.iter().chain(&implicit) {
        let out = run(&home, args);
        assert_eq!(out.status.code(), Some(1), "{args:?}: {}", text(&out.stderr));
        assert!(
            text(&out.stderr).contains("not a vesper-search index"),
            "{args:?}"
        );
        let m = fs::metadata(&db).unwrap();
        assert_eq!(m.len(), 0, "{args:?}");
        assert_eq!(m.permissions().mode() & 0o777, 0o640, "{args:?}");
    }
}

#[test]
fn hidden_index_and_side_files_are_neither_crawled_nor_shown() {
    let t = TempDir::new();
    let home = t.dir("home");
    let db = home.join(".index.sqlite");
    let ordinary = t.file("home/.index.sqlite-backup");
    let names = [
        ".index.sqlite",
        ".index.sqlite-wal",
        ".index.sqlite-shm",
        ".index.sqlite-journal",
    ];
    // An idle connection keeps SQLite's actual WAL and SHM files present
    // across CLI invocations. The empty journal has no rollback work to do.
    let store = Store::open(&db).unwrap();
    fs::File::create(home.join(names[3])).unwrap();
    for name in names {
        assert!(home.join(name).is_file(), "{name} fixture missing");
    }
    success(&home, &["index", "--hidden", "--db", ".index.sqlite", "."]);
    let indexed = store.substring("index.sqlite", 10, 0).unwrap();
    assert_eq!(indexed.len(), 1);
    assert_eq!(indexed[0].lname, ".index.sqlite-backup");

    // Introduce stale entries so the query-time check is exercised independently
    // of the crawler's check. All four names still exist and match the query.
    let g = store.begin_crawl().unwrap();
    let root = store.upsert_root(&home, g).unwrap();
    for name in names {
        store.upsert(root, name.as_bytes(), false, 1, 1, g).unwrap();
    }
    assert_eq!(store.substring("index.sqlite", 10, 0).unwrap().len(), 5);
    let out = success(&home, &["query", "--db", ".index.sqlite", "index.sqlite"]);
    assert_eq!(text(&out.stdout), format!("{}\n", ordinary.display()));
    for name in names {
        assert!(home.join(name).is_file(), "{name} disappeared during the test");
    }
}

#[test]
fn a_symlink_in_the_db_path_keeps_the_real_index_and_side_files_private() {
    for db_arg in ["../home-link/.index.sqlite", "./.linked.sqlite", ".linked.sqlite"] {
        let t = TempDir::new();
        let home = t.dir("home");
        let db = home.join(".index.sqlite");
        let ordinary = t.file("home/.index.sqlite-backup");
        let linked_db = !db_arg.starts_with("../");
        if linked_db {
            symlink(&db, home.join(".linked.sqlite")).unwrap();
        } else {
            symlink(&home, t.path("home-link")).unwrap();
        }
        // An open connection keeps the real SQLite side files on disk during both commands.
        let store = Store::open(&db).unwrap();
        let names = [".index.sqlite", ".index.sqlite-wal", ".index.sqlite-shm"];
        for name in names {
            assert!(home.join(name).is_file(), "{db_arg}: missing {name}");
        }
        success(&home, &["index", "--hidden", "--db", db_arg, "."]);
        let out = success(&home, &["query", "--db", db_arg, "index.sqlite"]);
        assert_eq!(text(&out.stdout), format!("{}\n", ordinary.display()), "{db_arg}");
        let indexed = store.substring("index.sqlite", 10, 0).unwrap();
        assert_eq!(indexed.len(), 1, "{db_arg}: crawled private files");
        assert_eq!(indexed[0].lname, ".index.sqlite-backup", "{db_arg}");

        // Stale rows for files that still exist exercise the query filter on its own.
        let g = store.begin_crawl().unwrap();
        let root = store.upsert_root(&home, g).unwrap();
        for name in names {
            assert!(home.join(name).is_file(), "{db_arg}: missing {name}");
            store.upsert(root, name.as_bytes(), false, 1, 1, g).unwrap();
        }
        assert_eq!(store.substring("index.sqlite", 10, 0).unwrap().len(), 4);
        let out = success(&home, &["query", "--db", db_arg, "index.sqlite"]);
        assert_eq!(text(&out.stdout), format!("{}\n", ordinary.display()), "{db_arg}");

        if linked_db {
            assert!(home.join(".linked.sqlite").is_file());
            store.upsert(root, b".linked.sqlite", false, 1, 1, g).unwrap();
            let out = success(&home, &["query", "--db", db_arg, "linked"]);
            assert_eq!(text(&out.stdout), "", "{db_arg}: printed the database symlink");
        }
    }
}

#[test]
fn two_letter_cli_query_lists_acronym_matches() {
    let t = TempDir::new();
    let home = t.dir("home");
    let report = t.file("home/invoice-report.pdf");
    t.file("home/extra-invoice-report.pdf");
    let db = t.path("idx.sqlite");
    let db = db.to_str().unwrap();
    success(&home, &["index", "--db", db, "."]);
    let out = success(&home, &["query", "--db", db, "ir"]);
    assert_eq!(text(&out.stdout), format!("{}\n", report.display()));
}
