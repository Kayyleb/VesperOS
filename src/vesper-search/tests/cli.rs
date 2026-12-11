//! The command-line tool, run as a process.

mod common;

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Output};

use common::TempDir;

fn run(home: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_vesper-search"))
        .args(args)
        .env("HOME", home)
        .env_remove("XDG_STATE_HOME")
        .output()
        .unwrap()
}

fn text(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

#[test]
fn index_then_query_prints_matching_paths() {
    let t = TempDir::new();
    let home = t.dir("home");
    let report = t.file("home/Docs/Annual Report 2026.pdf");
    t.file("home/Docs/unrelated.txt");
    let db = t.path("idx.sqlite");
    let db = db.to_str().unwrap();
    let out = run(&home, &["index", "--db", db, home.to_str().unwrap()]);
    assert!(out.status.success(), "{}", text(&out.stderr));
    let out = run(&home, &["query", "--db", db, "annual", "report"]);
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert_eq!(text(&out.stdout), format!("{}\n", report.display()));
    // A typo still finds it.
    let out = run(&home, &["query", "--db", db, "anual"]);
    assert_eq!(text(&out.stdout), format!("{}\n", report.display()));
}

#[test]
fn output_never_logs_the_query_or_paths() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/secret-diary-entry.txt");
    let db = t.path("idx.sqlite");
    let db = db.to_str().unwrap();
    let out = run(&home, &["index", "--db", db, home.to_str().unwrap()]);
    let err = text(&out.stderr);
    assert!(err.contains("indexed 1 entries"), "{err}");
    assert!(
        !err.contains("secret") && !err.contains(home.to_str().unwrap()),
        "{err}"
    );
    let out = run(&home, &["query", "--db", db, "secret-diary"]);
    assert!(
        out.stderr.is_empty(),
        "query wrote to stderr: {}",
        text(&out.stderr)
    );
    let out = run(&home, &["query", "--db", db, "nothing-matches-this"]);
    assert!(out.status.success());
    assert!(out.stdout.is_empty() && out.stderr.is_empty());
}

#[test]
fn the_default_index_is_in_home_state_and_private() {
    let t = TempDir::new();
    let home = t.dir("home");
    let f = t.file("home/default-place.txt");
    let out = run(&home, &["index", home.to_str().unwrap()]);
    assert!(out.status.success(), "{}", text(&out.stderr));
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
    let out = run(&home, &["query", "default-place"]);
    assert_eq!(text(&out.stdout), format!("{}\n", f.display()));
    // The index lives under a hidden folder, so it is never a result itself.
    assert!(!text(&run(&home, &["query", "index.sqlite"]).stdout).contains("index.sqlite"));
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
    let out = run(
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
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert_eq!(
        text(&run(&home, &["query", "--db", db, "budget"]).stdout),
        format!("{}\n", shown.display())
    );
}

#[test]
fn limit_caps_the_results() {
    let t = TempDir::new();
    let home = t.dir("home");
    for i in 0..5 {
        t.file(&format!("home/photo-{i}.jpg"));
    }
    let db = t.path("idx.sqlite");
    let db = db.to_str().unwrap();
    run(&home, &["index", "--db", db, home.to_str().unwrap()]);
    let out = run(&home, &["query", "--db", db, "--limit", "3", "photo"]);
    assert_eq!(text(&out.stdout).lines().count(), 3);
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
    run(&home, &["index", "--db", db, home.to_str().unwrap()]);
    let out = run(&home, &["query", "--db", db, "--", "--weird"]);
    assert!(out.status.success(), "{}", text(&out.stderr));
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
    run(&home, &["index", "--db", db, home.to_str().unwrap()]);
    fs::remove_file(&f).unwrap();
    let out = run(&home, &["query", "--db", db, "deleted-later"]);
    assert!(out.status.success());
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
