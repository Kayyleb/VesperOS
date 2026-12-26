//! cli_policy.rs
//!
//! The command-line tool under the search policy: which index `query` and `index` use, and what
//! they do with search switched off.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

mod common;

use common::TempDir;
use std::collections::BTreeSet;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::Output;
use vesper_search::policy::Policy;
use vesper_search::store::{Store, unix_now};

fn paths(out: Output) -> BTreeSet<PathBuf> {
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8(out.stdout)
        .unwrap()
        .lines()
        .map(PathBuf::from)
        .collect()
}

fn assert_off(out: Output) {
    assert_eq!(out.status.code(), Some(1));
    assert!(out.stdout.is_empty());
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("file search is off"),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
}

#[test]
fn default_queries_apply_current_policy_even_when_named_by_db_or_a_link() {
    let t = TempDir::new();
    let visible = t.file("home/match-visible");
    let hidden = t.file("home/.match-hidden");
    let excluded = t.file("home/privacy/match-excluded");
    let dropped = t.file("other/match-dropped");
    let out = t
        .command()
        .args(["index", "--hidden", "home", "other"])
        .output()
        .unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    let db = t.path("state/vesper/search/index.sqlite");
    let all = BTreeSet::from([visible.clone(), hidden, excluded, dropped]);
    let query = || t.command().args(["query", "match"]).output().unwrap();
    assert_eq!(paths(query()), all);
    let mut p = Policy::default_for(&t.path("home"), b"");
    p.excludes.push(t.path("home/privacy"));
    let config = t.path("config/vesper/search.conf");
    p.save(&config).unwrap();
    let alias = t.path("alias.sqlite");
    symlink(&db, &alias).unwrap();
    let query_db = |path: &std::path::Path| {
        t.command()
            .args(["query", "--db"])
            .arg(path)
            .arg("match")
            .output()
            .unwrap()
    };
    let allowed = BTreeSet::from([visible]);
    assert_eq!(paths(query()), allowed);
    assert_eq!(paths(query_db(&db)), allowed);
    assert_eq!(paths(query_db(&alias)), allowed);
    p.enabled = false;
    p.save(&config).unwrap();
    assert_off(query());
    assert_off(query_db(&db));
    assert_off(query_db(&alias));
}

#[test]
fn query_uses_opens_only_for_the_default_index_with_remembering_on() {
    let t = TempDir::new();
    let old = t.file("home/report-old");
    let new = t.file("home/report-new");
    common::set_mtime(&old, 100);
    common::set_mtime(&new, 200);
    let home = t.path("home");
    let db = t.path("state/vesper/search/index.sqlite");
    let other = t.path("other.sqlite");
    for path in [&db, &other] {
        let out = t.index(path, &home);
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        let store = Store::open(path).unwrap();
        let id = store.find(&old).unwrap().unwrap();
        assert!(store.record_open(id, unix_now()).unwrap());
    }
    let check = |index: Option<&Path>, first: &Path| {
        let mut cmd = t.command();
        cmd.args(["query", "--limit", "1"]);
        if let Some(index) = index {
            cmd.arg("--db").arg(index);
        }
        assert_eq!(
            paths(cmd.arg("report").output().unwrap()),
            BTreeSet::from([first.to_owned()])
        );
    };
    check(None, &new);
    let mut policy = Policy::default_for(&home, b"");
    for remember in [true, false] {
        policy.remember_opens = remember;
        policy.save(&t.path("config/vesper/search.conf")).unwrap();
        let first = if remember { &old } else { &new };
        check(None, first);
        check(Some(&db), first);
        check(Some(&other), &new);
    }
}

#[test]
fn search_off_without_an_index_reports_policy_first() {
    let t = TempDir::new();
    let mut p = Policy::default_for(&t.dir("home"), b"");
    p.enabled = false;
    p.save(&t.path("config/vesper/search.conf")).unwrap();
    assert_off(t.command().args(["query", "anything"]).output().unwrap());
    assert!(!t.path("state").exists());
}

#[test]
fn relative_xdg_config_home_falls_back_to_home_config() {
    let t = TempDir::new();
    let home = t.dir("home");
    t.file("home/report");
    assert!(
        t.command()
            .arg("index")
            .arg(&home)
            .output()
            .unwrap()
            .status
            .success()
    );
    let mut p = Policy::default_for(&home, b"");
    p.enabled = false;
    p.save(&home.join(".config/vesper/search.conf")).unwrap();
    assert_off(
        t.command()
            .env("XDG_CONFIG_HOME", "relative")
            .args(["query", "report"])
            .output()
            .unwrap(),
    );
}

#[test]
fn indexing_a_missing_default_db_while_off_creates_nothing() {
    let t = TempDir::new();
    let home = t.dir("home");
    let mut p = Policy::default_for(&home, b"");
    p.enabled = false;
    p.save(&t.path("config/vesper/search.conf")).unwrap();
    let before = t.listing();
    let db = t.path("state/vesper/search/index.sqlite");
    for explicit in [false, true] {
        let mut cmd = t.command();
        cmd.arg("index");
        if explicit {
            cmd.arg("--db").arg(&db);
        }
        assert_off(cmd.arg(&home).output().unwrap());
        assert_eq!(t.listing(), before);
    }
}
