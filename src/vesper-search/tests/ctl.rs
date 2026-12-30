//! ctl.rs
//!
//! `vesper-search ctl` with no daemon: it edits the policy file, and turning search off
//! deletes the index.
//!
//! Author: Kayyleb
//! Created: 2026-12-15
//! License: GPL-3.0-or-later

#[cfg(target_os = "linux")]
mod busenv;
mod common;

use common::{TempDir, output_with_timeout, sqlite_side_contents, stored_opens};
use std::ffi::OsString;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::Output;
use std::time::Duration;
use vesper_search::ctl::{self, Error, Places, Request};
use vesper_search::extract::Group;
use vesper_search::policy::{self, Edit, Policy};
use vesper_search::store::{self, Store};

const NOTE: &str = "applies when it starts";

/// Where no daemon can be reached: the bus address names a socket that does not exist.
fn no_bus(t: &TempDir) -> String {
    format!("unix:path={}", t.path("no-such-bus").display())
}

/// The paths a test's tool uses, and the test's folder to run it in.
struct Ctl<'a> {
    t: &'a TempDir,
    places: Places,
}

impl std::ops::Deref for Ctl<'_> {
    type Target = Places;
    fn deref(&self) -> &Places {
        &self.places
    }
}

fn places(t: &TempDir) -> Ctl<'_> {
    Ctl {
        t,
        places: Places {
            db: t.path("state/vesper/search/index.sqlite"),
            policy: t.path("config/vesper/search.conf"),
            home: t.dir("home"),
        },
    }
}

fn args(words: &[&str]) -> Vec<OsString> {
    words.iter().map(OsString::from).collect()
}

/// Runs the tool (the environment is per command, so no bus is reachable and nothing
/// here touches this process's own). The in-process `ctl::run` is in `ctl_run.rs`.
fn run(p: &Ctl, words: &[&str]) -> Result<String, Error> {
    ctl::parse(&args(words))?;
    let o = binary(p.t, words);
    match o.status.code() {
        Some(0) => Ok(String::from_utf8(o.stdout).unwrap()),
        Some(2) => Err(Error::Usage(stderr(&o))),
        _ => {
            let text = stderr(&o);
            let text = text.trim_end();
            Err(Error::Failed(
                text.strip_prefix("vesper-search: ").unwrap_or(text).to_string(),
            ))
        }
    }
}

fn ok(p: &Ctl, words: &[&str]) -> String {
    run(p, words).unwrap_or_else(|e| panic!("ctl {words:?}: {e}"))
}

fn failed(p: &Ctl, words: &[&str]) -> String {
    match run(p, words) {
        Err(Error::Failed(m)) => m,
        other => panic!("ctl {words:?}: expected a failure, got {other:?}"),
    }
}

fn saved(p: &Places) -> Policy {
    Policy::load(&p.policy).unwrap().expect("a policy file")
}

fn binary(t: &TempDir, words: &[&str]) -> Output {
    output_with_timeout(
        t.command()
            .env("DBUS_SESSION_BUS_ADDRESS", no_bus(t))
            .arg("ctl")
            .args(words),
    )
}

fn stderr(o: &Output) -> String {
    String::from_utf8_lossy(&o.stderr).into_owned()
}

#[test]
fn parse_accepts_every_command() {
    let p = |w: &[&str]| ctl::parse(&args(w)).unwrap();
    assert_eq!(p(&["status"]), Request::Status);
    assert_eq!(p(&["policy"]), Request::Policy);
    assert_eq!(p(&["pause"]), Request::Pause);
    assert_eq!(p(&["resume"]), Request::Resume);
    assert_eq!(p(&["reindex"]), Request::Reindex);
    assert_eq!(p(&["reset"]), Request::Reset);
    assert_eq!(p(&["opens", "on"]), Request::Edit(Edit::RememberOpens(true)));
    assert_eq!(p(&["opens", "off"]), Request::Edit(Edit::RememberOpens(false)));
    assert_eq!(p(&["forget-opens"]), Request::ForgetOpens);
    assert_eq!(p(&["content", "now"]), Request::ReadContent);
    assert_eq!(p(&["content", "unread"]), Request::UnreadContent);
    assert_eq!(p(&["content", "on"]), Request::Edit(Edit::Content(true)));
    assert_eq!(p(&["content", "off"]), Request::Edit(Edit::Content(false)));
    assert_eq!(
        p(&["content", "limit", "512"]),
        Request::Edit(Edit::ContentMaxMb(512))
    );
    let types = |names: &[&str]| {
        let names = names.iter().map(|name| name.to_string()).collect();
        Request::Edit(Edit::ContentTypes(names))
    };
    assert_eq!(p(&["content", "types", "office"]), types(&["office"]));
    for (word, on) in [("on", true), ("off", false)] {
        let edit = Request::Edit(Edit::ContentSnippets(on));
        assert_eq!(p(&["content", "snippets", word]), edit);
    }
    assert_eq!(
        p(&["content", "types", "office,text"]),
        types(&["office", "text"])
    );
    assert_eq!(
        p(&["content", "types", "all"]),
        types(&["text", "office", "ebook", "html", "pdf"])
    );
    assert_eq!(
        p(&["content", "exclude", "/h/Diary"]),
        Request::Edit(Edit::AddContentExclude("/h/Diary".into()))
    );
    assert_eq!(
        p(&["content", "include", "/h/Diary"]),
        Request::Edit(Edit::RemoveContentExclude("/h/Diary".into()))
    );
    assert_eq!(p(&["on"]), Request::Edit(Edit::Enabled(true)));
    assert_eq!(p(&["off"]), Request::Edit(Edit::Enabled(false)));
    assert_eq!(p(&["hidden", "on"]), Request::Edit(Edit::Hidden(true)));
    assert_eq!(p(&["hidden", "off"]), Request::Edit(Edit::Hidden(false)));
    assert_eq!(
        p(&["exclude", "/x/y"]),
        Request::Edit(Edit::AddExclude("/x/y".into()))
    );
    assert_eq!(
        p(&["include", "/x/y"]),
        Request::Edit(Edit::RemoveExclude("/x/y".into()))
    );
    assert_eq!(
        p(&["remove", "/x/y"]),
        Request::Edit(Edit::RemoveRoot("/x/y".into()))
    );
}

#[test]
fn parse_makes_paths_absolute_and_add_resolves_links() {
    let t = TempDir::new();
    let real = t.dir("real");
    symlink(&real, t.path("link")).unwrap();
    let link = t.path("link");
    let p = |w: &[&OsString]| ctl::parse(&w.iter().map(|s| (*s).clone()).collect::<Vec<_>>()).unwrap();
    let (add, rm, ex) = (
        OsString::from("add"),
        OsString::from("remove"),
        OsString::from("exclude"),
    );
    let arg = link.clone().into_os_string();
    // A root is resolved; the others keep the link, to match what the policy holds.
    assert_eq!(p(&[&add, &arg]), Request::Edit(Edit::AddRoot(real.clone())));
    assert_eq!(p(&[&rm, &arg]), Request::Edit(Edit::RemoveRoot(link.clone())));
    assert_eq!(p(&[&ex, &arg]), Request::Edit(Edit::AddExclude(link)));
    // A relative path becomes absolute.
    let rel = OsString::from("some/relative");
    let want = std::env::current_dir().unwrap().join("some/relative");
    assert_eq!(p(&[&ex, &rel]), Request::Edit(Edit::AddExclude(want)));
}

#[test]
fn parse_errors_are_usage_errors() {
    for words in [
        &[][..],
        &["bogus"],
        &["status", "extra"],
        &["policy", "extra"],
        &["pause", "now"],
        &["reset", "all"],
        &["on", "now"],
        &["off", "please"],
        &["add"],
        &["remove"],
        &["exclude"],
        &["include"],
        &["add", "/a", "/b"],
        &["exclude", "/a", "/b"],
        &["hidden"],
        &["hidden", "maybe"],
        &["hidden", "ON"],
        &["hidden", "on", "extra"],
        &["content"],
        &["content", "maybe"],
        &["content", "on", "extra"],
        &["content", "now", "extra"],
        &["content", "unread", "extra"],
        &["content", "limit"],
        &["content", "limit", "big"],
        &["content", "limit", "-64"],
        &["content", "limit", "64", "extra"],
        &["content", "snippets"],
        &["content", "snippets", "maybe"],
        &["content", "snippets", "on", "extra"],
        &["content", "types"],
        &["content", "types", "text", "office"],
        &["content", "exclude"],
        &["content", "include"],
        &["content", "exclude", "/a", "/b"],
    ] {
        match ctl::parse(&args(words)) {
            Err(Error::Usage(_)) => {}
            other => panic!("{words:?}: expected a usage error, got {other:?}"),
        }
    }
}

#[test]
fn the_binary_exits_2_for_usage_errors() {
    let t = TempDir::new();
    for words in [
        &[][..],
        &["bogus"],
        &["add"],
        &["hidden", "maybe"],
        &["status", "x"],
        &["opens"],
        &["opens", "yes"],
        &["forget-opens", "extra"],
    ] {
        let o = binary(&t, words);
        assert_eq!(o.status.code(), Some(2), "{words:?}: {}", stderr(&o));
        assert!(o.stdout.is_empty());
        assert!(stderr(&o).contains("ctl"), "{}", stderr(&o));
    }
    // And nothing was created.
    assert!(t.listing().is_empty());
}

#[test]
fn without_a_policy_file_policy_shows_the_default_and_writes_nothing() {
    let t = TempDir::new();
    let p = places(&t);
    let out = ok(&p, &["policy"]);
    assert_eq!(
        out,
        format!(
            "enabled: true\nhidden: false\nremember_opens: false\ncontent: false\ncontent_max_mb: 1024\ncontent_types: text,office,ebook,html,pdf\ncontent_snippets: true\nroot: {}\n",
            p.home.display()
        )
    );
    let status = ok(&p, &["status"]);
    assert!(status.starts_with("state: not running\n"), "{status}");
    assert!(
        status.contains(&format!("root: {}", p.home.display())),
        "{status}"
    );
    assert!(!p.policy.exists());

    let o = binary(&t, &["policy"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert_eq!(String::from_utf8_lossy(&o.stdout), out);
    assert!(!p.policy.exists());
}

#[test]
fn exclude_and_include_edit_the_file_and_say_so_only_when_something_changed() {
    let t = TempDir::new();
    let p = places(&t);
    let x = t.path("home/Private");
    let xs = x.to_str().unwrap();
    let out = ok(&p, &["exclude", xs]);
    assert!(out.contains(NOTE), "{out}");
    assert_eq!(saved(&p).excludes, std::slice::from_ref(&x));
    // The same again changes nothing: no note, same file.
    let before = fs::read(&p.policy).unwrap();
    assert_eq!(ok(&p, &["exclude", xs]), "");
    assert_eq!(fs::read(&p.policy).unwrap(), before);
    assert!(ok(&p, &["policy"]).contains(&format!("exclude: {xs}")));
    assert!(ok(&p, &["include", xs]).contains(NOTE));
    assert!(saved(&p).excludes.is_empty());
    assert_eq!(ok(&p, &["include", xs]), "");
    // The default policy was written along with the first edit.
    assert!(saved(&p).enabled);
    assert_eq!(saved(&p).roots, std::slice::from_ref(&p.home));
}

#[test]
fn the_types_of_documents_are_chosen_by_name() {
    let t = TempDir::new();
    let p = places(&t);
    assert!(ok(&p, &["content", "types", "office"]).contains(NOTE));
    assert_eq!(saved(&p).content_types, Some(vec![Group::Office]));
    assert!(ok(&p, &["policy"]).contains("\ncontent_types: office\n"));
    assert_eq!(ok(&p, &["content", "types", "office"]), "");
    // One that isn't there changes nothing.
    let o = binary(&t, &["content", "types", "text,ofice"]);
    assert_eq!(o.status.code(), Some(1));
    assert!(
        stderr(&o).contains("text, office, ebook, html and pdf"),
        "{}",
        stderr(&o)
    );
    assert_eq!(saved(&p).content_types, Some(vec![Group::Office]));
    assert!(ok(&p, &["content", "types", "all"]).contains(NOTE));
    assert_eq!(saved(&p).content_types, None);
}

#[test]
fn add_resolves_links_and_remove_drops_a_root() {
    let t = TempDir::new();
    let p = places(&t);
    let real = t.dir("projects");
    symlink(&real, t.path("alias")).unwrap();
    let alias = t.path("alias");
    assert!(ok(&p, &["add", alias.to_str().unwrap()]).contains(NOTE));
    assert_eq!(saved(&p).roots, [p.home.clone(), real.clone()]);
    assert_eq!(ok(&p, &["add", real.to_str().unwrap()]), "");
    assert!(ok(&p, &["policy"]).contains(&format!("root: {}", real.display())));
    assert!(ok(&p, &["remove", real.to_str().unwrap()]).contains(NOTE));
    assert_eq!(saved(&p).roots, std::slice::from_ref(&p.home));
    assert_eq!(ok(&p, &["remove", real.to_str().unwrap()]), "");
}

#[test]
fn refused_edits_fail_and_leave_the_file_alone() {
    let t = TempDir::new();
    let p = places(&t);
    ok(&p, &["hidden", "on"]);
    let before = fs::read(&p.policy).unwrap();
    let file = t.file("a-file");
    for bad in [
        "/",
        "/proc/x",
        "/sys",
        "/dev",
        "/run/user/1",
        "/no/such/folder",
        file.to_str().unwrap(),
    ] {
        let m = failed(&p, &["add", bad]);
        assert!(!m.is_empty());
        assert!(!m.contains(bad) || bad == "/", "no path in the message: {m}");
    }
    assert_eq!(fs::read(&p.policy).unwrap(), before);
    let o = binary(&t, &["add", "/proc/x"]);
    assert_eq!(o.status.code(), Some(1), "{}", stderr(&o));
    assert!(stderr(&o).contains("system folder"), "{}", stderr(&o));
}

#[test]
fn hidden_and_on_edit_the_file() {
    let t = TempDir::new();
    let p = places(&t);
    assert!(ok(&p, &["hidden", "on"]).contains(NOTE));
    assert!(saved(&p).hidden);
    assert_eq!(ok(&p, &["hidden", "on"]), "");
    assert!(ok(&p, &["hidden", "off"]).contains(NOTE));
    assert!(!saved(&p).hidden);
    assert_eq!(ok(&p, &["hidden", "off"]), "");
    // Off, then on again (the index stays gone; the daemon makes a new one).
    ok(&p, &["off"]);
    assert!(!saved(&p).enabled);
    assert!(ok(&p, &["on"]).contains(NOTE));
    assert!(saved(&p).enabled);
    assert_eq!(ok(&p, &["on"]), "");
}

#[test]
fn reset_restores_the_default_policy_and_says_so_only_when_it_changed_something() {
    let t = TempDir::new();
    let p = places(&t);
    ok(&p, &["hidden", "on"]);
    ok(&p, &["exclude", t.path("home/x").to_str().unwrap()]);
    ok(&p, &["add", t.dir("more").to_str().unwrap()]);
    assert_ne!(saved(&p), Policy::default_for(&p.home, b""));
    let out = ok(&p, &["reset"]);
    assert!(out.contains(NOTE), "{out}");
    assert_eq!(saved(&p), Policy::default_for(&p.home, b""));
    // Nothing differs now: no note.
    assert_eq!(ok(&p, &["reset"]), "");
    assert_eq!(saved(&p), Policy::default_for(&p.home, b""));
    // From off, the policy changes and search stays on, so the note is printed.
    ok(&p, &["off"]);
    let out = ok(&p, &["reset"]);
    assert!(out.contains(NOTE), "{out}");
    assert!(saved(&p).enabled);
    assert_eq!(ok(&p, &["reset"]), "");
}

fn make_default_index(t: &TempDir) -> PathBuf {
    t.file("home/doc.txt");
    let o = t.command().args(["index"]).arg(t.path("home")).output().unwrap();
    assert!(o.status.success(), "{}", stderr(&o));
    let db = t.path("state/vesper/search/index.sqlite");
    assert!(db.exists());
    db
}

#[test]
fn off_writes_the_policy_and_deletes_the_index_and_its_side_files() {
    let t = TempDir::new();
    let db = make_default_index(&t);
    let side = |s: &str| PathBuf::from(format!("{}{s}", db.display()));
    for s in ["-wal", "-shm", "-journal"] {
        fs::write(side(s), sqlite_side_contents(s)).unwrap();
    }
    let o = binary(&t, &["off"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert!(!db.exists());
    for s in ["-wal", "-shm", "-journal"] {
        assert!(!side(s).exists(), "{s}");
    }
    assert!(
        !Policy::load(&t.path("config/vesper/search.conf"))
            .unwrap()
            .unwrap()
            .enabled
    );
    // The folder stays, and the index is not made again while search is off.
    assert!(t.path("state/vesper/search").is_dir());
    let again = t.command().args(["index"]).arg(t.path("home")).output().unwrap();
    assert_eq!(again.status.code(), Some(1));
    assert!(
        stderr(&again).contains("file search is off"),
        "{}",
        stderr(&again)
    );
    assert!(!db.exists());
}

#[test]
fn off_deletes_the_text_index_too_but_not_a_file_that_only_has_its_name() {
    let t = TempDir::new();
    let texts = make_default_index(&t).with_file_name("content.sqlite");
    let db = rusqlite::Connection::open(&texts).unwrap();
    db.pragma_update(None, "application_id", vesper_search::content::APPLICATION_ID)
        .unwrap();
    db.execute_batch("CREATE TABLE t(x)").unwrap();
    drop(db);
    let o = binary(&t, &["off"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert!(!texts.exists());

    fs::write(&texts, "a letter").unwrap();
    let o = binary(&t, &["off"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert_eq!(fs::read(&texts).unwrap(), b"a letter");
    assert!(stderr(&o).contains("stays"), "{}", stderr(&o));
}

/// A text index at `path`, as far as `off` looks.
fn text_index(path: &Path) {
    let db = rusqlite::Connection::open(path).unwrap();
    db.pragma_update(None, "application_id", vesper_search::content::APPLICATION_ID)
        .unwrap();
    db.execute_batch("CREATE TABLE t(x)").unwrap();
}

#[test]
fn off_deletes_a_text_index_that_was_moved_and_linked() {
    let t = TempDir::new();
    let texts = make_default_index(&t).with_file_name("content.sqlite");
    let there = t.dir("big").join("texts.sqlite");
    fs::set_permissions(t.path("big"), fs::Permissions::from_mode(0o700)).unwrap();
    text_index(&there);
    symlink(&there, &texts).unwrap();
    let o = binary(&t, &["off"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert!(!there.exists());
}

#[test]
fn off_says_so_when_the_text_index_has_to_stay() {
    let t = TempDir::new();
    let texts = make_default_index(&t).with_file_name("content.sqlite");
    text_index(&texts);
    // Not SQLite's, so nothing is deleted.
    fs::write(texts.with_file_name("content.sqlite-wal"), "a letter").unwrap();
    let o = binary(&t, &["off"]);
    assert_eq!(o.status.code(), Some(1));
    assert!(stderr(&o).contains("can't delete the index"), "{}", stderr(&o));
    assert!(texts.exists());
}

#[test]
fn reset_deletes_the_text_index_and_keeps_the_names() {
    let t = TempDir::new();
    let names = make_default_index(&t);
    let texts = names.with_file_name("content.sqlite");
    text_index(&texts);
    let o = binary(&t, &["reset"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert!(names.exists() && !texts.exists());

    // Left alone, it holds text.
    let wal = texts.with_file_name("content.sqlite-wal");
    fs::write(&wal, sqlite_side_contents("-wal")).unwrap();
    let o = binary(&t, &["reset"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert!(!wal.exists());
}

#[test]
fn content_is_turned_on_and_off_without_the_daemon() {
    let t = TempDir::new();
    let names = make_default_index(&t);
    let texts = names.with_file_name("content.sqlite");
    let policy = t.path("config/vesper/search.conf");
    let o = binary(&t, &["content", "on"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert!(String::from_utf8_lossy(&o.stdout).contains("when it starts"));
    assert!(Policy::load(&policy).unwrap().unwrap().content);
    assert!(!texts.exists());

    text_index(&texts);
    let o = binary(&t, &["content", "off"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert!(!Policy::load(&policy).unwrap().unwrap().content);
    assert!(names.exists() && !texts.exists());
    // Again: one that was left all the same goes.
    text_index(&texts);
    let o = binary(&t, &["content", "off"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert!(!texts.exists());

    // One that has to stay is said, and the setting is off.
    assert!(binary(&t, &["content", "on"]).status.success());
    text_index(&texts);
    let journal = texts.with_file_name("content.sqlite-journal");
    fs::write(&journal, "a letter").unwrap();
    let o = binary(&t, &["content", "off"]);
    assert_eq!(o.status.code(), Some(1));
    assert!(stderr(&o).contains("can't delete the text"), "{}", stderr(&o));
    assert!(!Policy::load(&policy).unwrap().unwrap().content);
    fs::remove_file(&journal).unwrap();

    // The text goes though the policy can't be read, but nobody could say that it is off now.
    fs::write(&policy, "enabled=maybe\n").unwrap();
    let o = binary(&t, &["content", "off"]);
    assert_eq!(o.status.code(), Some(3));
    assert!(stderr(&o).contains("ctl reset"), "{}", stderr(&o));
    assert!(names.exists() && !texts.exists());
    assert_eq!(fs::read(&policy).unwrap(), b"enabled=maybe\n");

    // Nor does it need the policy's lock file, which can't be made here.
    text_index(&texts);
    let lock = t.path("config/vesper/search.conf.lock");
    fs::remove_file(&lock).unwrap();
    fs::create_dir(&lock).unwrap();
    let o = binary(&t, &["content", "off"]);
    assert_eq!(o.status.code(), Some(3));
    assert!(stderr(&o).contains("can't lock"), "{}", stderr(&o));
    assert!(names.exists() && !texts.exists());
    // Text that has to stay is what counts.
    text_index(&texts);
    fs::write(&journal, "a letter").unwrap();
    assert_eq!(binary(&t, &["content", "off"]).status.code(), Some(1));
    assert!(texts.exists());
}

/// Once the names are gone the link leads nowhere, and text beside its target would never be found.
#[test]
fn off_with_a_linked_index_keeps_the_names_as_long_as_text_is_left() {
    let t = TempDir::new();
    let db = make_default_index(&t);
    let target = t.dir("big").join("index.sqlite");
    fs::rename(&db, &target).unwrap();
    symlink(&target, &db).unwrap();
    let texts = target.with_file_name("content.sqlite");
    text_index(&texts);
    let journal = target.with_file_name("content.sqlite-journal");
    fs::write(&journal, "a letter").unwrap();
    for words in [&["off"][..], &["off"], &["content", "off"]] {
        assert_eq!(binary(&t, words).status.code(), Some(1), "{words:?}");
        assert!(target.exists() && texts.exists(), "{words:?}");
    }
    fs::remove_file(&journal).unwrap();
    let o = binary(&t, &["off"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert!(!target.exists() && !texts.exists());
}

/// What is in the way of the names isn't in the way of the text.
#[test]
fn off_deletes_the_text_even_if_the_names_have_to_stay() {
    let t = TempDir::new();
    let names = make_default_index(&t);
    let texts = names.with_file_name("content.sqlite");
    text_index(&texts);
    fs::write(names.with_file_name("index.sqlite-journal"), "a letter").unwrap();
    assert_eq!(binary(&t, &["off"]).status.code(), Some(1));
    assert!(names.exists() && !texts.exists());
}

#[test]
fn off_deletes_a_linked_index_and_its_side_files_but_preserves_the_link() {
    let t = TempDir::new();
    let db = make_default_index(&t);
    let target = t.path("target.sqlite");
    fs::rename(&db, &target).unwrap();
    symlink(&target, &db).unwrap();
    let sides = ["-wal", "-shm", "-journal"].map(|s| {
        let side = t.path(&format!("target.sqlite{s}"));
        fs::write(&side, sqlite_side_contents(s)).unwrap();
        side
    });

    let o = binary(&t, &["off"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert!(!target.exists());
    for side in &sides {
        assert!(!side.exists(), "{}", side.display());
    }
    assert_eq!(fs::read_link(&db).unwrap(), target);

    // Off again, with the link now pointing at nothing: nothing to delete, and fine.
    let o = binary(&t, &["off"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert_eq!(fs::read_link(&db).unwrap(), target);
}

#[test]
fn off_keeps_a_users_file_beside_the_index_and_the_index() {
    let t = TempDir::new();
    let db = make_default_index(&t);
    let target = t.path("catalog");
    fs::rename(&db, &target).unwrap();
    symlink(&target, &db).unwrap();
    let index = fs::read(&target).unwrap();
    let mine = t.path("catalog-journal");
    fs::write(&mine, b"my own notes").unwrap();
    let o = binary(&t, &["off"]);
    assert_eq!(o.status.code(), Some(1), "{}", stderr(&o));
    assert!(
        stderr(&o).contains("not a vesper-search index; left it alone"),
        "{}",
        stderr(&o)
    );
    assert_eq!(fs::read(&mine).unwrap(), b"my own notes");
    assert_eq!(fs::read(&target).unwrap(), index);
    // With that file moved away, off again deletes the index.
    fs::rename(&mine, t.path("notes")).unwrap();
    assert_eq!(binary(&t, &["off"]).status.code(), Some(0));
    assert!(!target.exists());
}

#[test]
fn off_deletes_an_index_even_when_the_policy_was_off_already() {
    let t = TempDir::new();
    let p = places(&t);
    ok(&p, &["off"]);
    fs::create_dir_all(p.db.parent().unwrap()).unwrap();
    fs::set_permissions(p.db.parent().unwrap(), fs::Permissions::from_mode(0o700)).unwrap();
    drop(Store::open(&p.db).unwrap());
    assert!(p.db.exists());
    let out = ok(&p, &["off"]);
    assert_eq!(out, "", "nothing changed in the policy, so no note");
    assert!(!p.db.exists());
}

#[test]
fn off_without_an_index_folder_just_writes_the_policy() {
    let t = TempDir::new();
    let p = places(&t);
    ok(&p, &["off"]);
    assert!(!saved(&p).enabled);
    assert!(!t.path("state").exists());
}

#[test]
fn off_with_the_writer_held_elsewhere_saves_the_policy_but_keeps_the_index() {
    let t = TempDir::new();
    let db = make_default_index(&t);
    let _lock = store::lock_writer(&db).unwrap();
    let o = binary(&t, &["off"]);
    assert_eq!(o.status.code(), Some(1), "{}", stderr(&o));
    assert!(stderr(&o).contains("can't delete the index"), "{}", stderr(&o));
    // The intended outcome: the policy says off (the next daemon start deletes the
    // index), and the index is not pulled from under its writer.
    let p = Policy::load(&t.path("config/vesper/search.conf"))
        .unwrap()
        .unwrap();
    assert!(!p.enabled);
    assert!(db.exists());
    assert!(Store::open_read(&db).is_ok());
}

#[test]
fn pause_resume_and_reindex_need_the_daemon() {
    let t = TempDir::new();
    let p = places(&t);
    for words in [
        &["pause"][..],
        &["resume"],
        &["reindex"],
        &["content", "now"],
        &["content", "unread"],
    ] {
        let m = failed(&p, words);
        assert!(m.contains("not running"), "{m}");
        let o = binary(&t, words);
        assert_eq!(o.status.code(), Some(1), "{words:?}: {}", stderr(&o));
        assert!(o.stdout.is_empty());
        assert!(stderr(&o).contains("not running"), "{}", stderr(&o));
    }
    assert!(!p.policy.exists());
}

#[test]
fn a_policy_file_that_does_not_parse_blocks_edits_until_reset() {
    let t = TempDir::new();
    let p = places(&t);
    fs::create_dir_all(p.policy.parent().unwrap()).unwrap();
    fs::write(&p.policy, b"enabled=maybe\nroot=/x\n").unwrap();
    for words in [
        &["exclude", "/x/y"][..],
        &["include", "/x/y"],
        &["add", "/tmp"],
        &["remove", "/x"],
        &["hidden", "on"],
        &["on"],
        &["off"],
    ] {
        let m = failed(&p, words);
        assert!(m.contains("reset"), "{words:?}: {m}");
        assert!(m.contains("line 1"), "{words:?}: {m}");
    }
    assert_eq!(fs::read(&p.policy).unwrap(), b"enabled=maybe\nroot=/x\n");
    // Policy can't be shown; status says why.
    assert!(failed(&p, &["policy"]).contains("line 1"));
    let status = ok(&p, &["status"]);
    assert!(
        status.contains("state: not running") && status.contains("reason:"),
        "{status}"
    );
    let o = binary(&t, &["exclude", "/x/y"]);
    assert_eq!(o.status.code(), Some(1));
    assert!(stderr(&o).contains("reset"), "{}", stderr(&o));

    // A policy that can't be read counts as changed.
    assert!(ok(&p, &["reset"]).contains(NOTE));
    assert_eq!(saved(&p), Policy::default_for(&p.home, b""));
    assert!(ok(&p, &["exclude", "/x/y"]).contains(NOTE));
}

#[test]
fn index_on_the_default_index_fails_while_another_process_holds_the_writer_lock() {
    let t = TempDir::new();
    t.file("home/a.txt");
    let dir = t.path("state/vesper/search");
    fs::create_dir_all(&dir).unwrap();
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    let db = dir.join("index.sqlite");
    let lock = store::lock_writer(&db).unwrap();
    let o = output_with_timeout(t.command().arg("index").arg(t.path("home")));
    assert_eq!(o.status.code(), Some(1), "{}", stderr(&o));
    assert!(
        stderr(&o).contains("the daemon keeps this index"),
        "{}",
        stderr(&o)
    );
    assert!(!db.exists(), "nothing was written");
    // Named by --db, it is still the default index.
    let o = t.index(&db, &t.path("home"));
    assert_eq!(o.status.code(), Some(1), "{}", stderr(&o));
    assert!(
        stderr(&o).contains("the daemon keeps this index"),
        "{}",
        stderr(&o)
    );
    // Released, it works.
    drop(lock);
    let o = t.command().arg("index").arg(t.path("home")).output().unwrap();
    assert!(o.status.success(), "{}", stderr(&o));
    assert!(db.exists());
}

#[test]
fn another_index_held_by_a_writer_is_reported_without_naming_the_daemon() {
    let t = TempDir::new();
    t.file("home/a.txt");
    let dir = t.dir("other");
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
    let db = dir.join("x.sqlite");
    let _lock = store::lock_writer(&db).unwrap();
    let o = t.index(&db, &t.path("home"));
    assert_eq!(o.status.code(), Some(1));
    let msg = String::from_utf8_lossy(&o.stderr).into_owned();
    assert!(msg.contains("being written by another process"), "{msg}");
    assert!(!msg.contains("the daemon keeps"), "{msg}");
}

fn assert_wrong_bus(o: &Output) {
    assert_eq!(o.status.code(), Some(1), "{}", stderr(o));
    assert_eq!(
        stderr(o).trim_end(),
        "vesper-search: the search daemon is running but not on this session bus"
    );
}

fn assert_cant_lock(o: &Output) {
    let msg = stderr(o);
    assert!(o.status.code().is_some_and(|code| code != 0), "{msg}");
    assert!(
        msg.trim_end()
            .strip_prefix("vesper-search: can't lock the search policy: ")
            .is_some_and(|reason| !reason.is_empty()),
        "{msg}"
    );
}

#[test]
fn offline_ctl_cannot_edit_until_the_policy_lock_is_released() {
    let t = TempDir::new();
    let p = places(&t);
    Policy::default_for(&p.home, b"").save(&p.policy).unwrap();
    let before = fs::read(&p.policy).unwrap();
    let held = policy::lock(&p.policy, Duration::ZERO).unwrap().unwrap();
    let mode = fs::metadata(t.path("config/vesper/search.conf.lock"))
        .unwrap()
        .permissions()
        .mode();
    assert_eq!(mode & 0o777, 0o600);
    assert!(
        policy::lock(&p.policy, Duration::from_millis(20))
            .unwrap()
            .is_none()
    );
    assert_wrong_bus(&binary(&t, &["hidden", "on"]));
    assert_eq!(fs::read(&p.policy).unwrap(), before);
    drop(held);
    assert!(ok(&p, &["hidden", "on"]).contains(NOTE));
    assert!(saved(&p).hidden);
}

#[test]
fn a_symlink_at_the_policy_lock_blocks_every_offline_edit_but_allows_reads() {
    let t = TempDir::new();
    let db = make_default_index(&t);
    let p = places(&t);
    let extra = t.dir("extra");
    let excluded = t.dir("home/excluded");
    let mut policy = Policy::default_for(&p.home, b"");
    policy.excludes.push(excluded.clone());
    policy.save(&p.policy).unwrap();
    let before = fs::read(&p.policy).unwrap();
    let link = t.path("config/vesper/search.conf.lock");
    let target = t.file("other-file");
    symlink(&target, &link).unwrap();

    for words in [
        &["add", extra.to_str().unwrap()][..],
        &["remove", p.home.to_str().unwrap()],
        &["exclude", p.home.join("new").to_str().unwrap()],
        &["include", excluded.to_str().unwrap()],
        &["hidden", "on"],
        &["hidden", "off"],
        &["on"],
        &["off"],
        &["reset"],
    ] {
        let o = binary(&t, words);
        assert_cant_lock(&o);
        assert_eq!(fs::read(&p.policy).unwrap(), before, "{words:?}");
        assert!(db.is_file(), "{words:?} removed the index");
    }
    assert!(ok(&p, &["policy"]).contains(&format!("exclude: {}", excluded.display())));
    assert!(ok(&p, &["status"]).starts_with("state: not running\n"));
    assert_eq!(fs::read_link(link).unwrap(), target);
    assert_eq!(fs::read(&p.policy).unwrap(), before);
}

#[cfg(target_os = "linux")]
#[test]
fn ctl_on_another_bus_refuses_both_a_held_policy_lock_and_a_symlink_in_its_place() {
    let Some(env) = busenv::Env::new() else { return };
    let other = TempDir::new();
    let Some(bus) = busenv::start_bus(&other) else {
        return;
    };
    let (_d, c) = env.running(&["alpha.txt"]);
    let policy = env.policy_file();
    let before = fs::read(&policy).unwrap();
    let edit = || {
        output_with_timeout(
            env.command()
                .env("DBUS_SESSION_BUS_ADDRESS", &bus.address)
                .args(["ctl", "hidden", "on"]),
        )
    };

    assert!(
        policy::lock(&policy, Duration::from_millis(20))
            .unwrap()
            .is_none()
    );
    assert_wrong_bus(&edit());
    assert_eq!(fs::read(&policy).unwrap(), before);

    // The daemon still holds its original inode. Following the link would
    // give the offline client a lock on an entirely different file.
    let lock = env.t.path("config/vesper/search.conf.lock");
    fs::rename(&lock, env.t.path("held.lock")).unwrap();
    symlink(env.t.file("unlocked-target"), &lock).unwrap();
    assert_cant_lock(&edit());
    assert_eq!(fs::read(&policy).unwrap(), before);
    assert_eq!(c.policy()["hidden"].0.as_i64(), Some(0));
}

#[cfg(target_os = "linux")]
#[test]
fn exclude_saves_a_non_utf8_path_offline_on_a_bus_without_a_daemon() {
    use std::ffi::OsStr;
    use std::os::unix::ffi::OsStrExt;
    let Some(env) = busenv::Env::new() else { return };
    let p = places(&env.t);
    let path = p.home.join(OsStr::from_bytes(b"folder-\xff"));
    let o = env
        .command()
        .args(["ctl", "exclude"])
        .arg(&path)
        .output()
        .unwrap();
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert!(String::from_utf8(o.stdout).unwrap().contains(NOTE));
    assert_eq!(saved(&p).excludes, [path]);
}

fn seed_open(db: &rusqlite::Connection) {
    assert_eq!(
        db.execute(
            "INSERT INTO opens SELECT id, 2.0, 123 FROM entries WHERE parent != 0",
            []
        )
        .unwrap(),
        1
    );
}

#[test]
fn forget_opens_without_an_index_creates_nothing() {
    let t = TempDir::new();
    let o = binary(&t, &["forget-opens"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert_eq!(t.listing(), Vec::<PathBuf>::new());
}

#[test]
fn offline_forget_opens_clears_the_table_and_truncates_the_wal() {
    let t = TempDir::new();
    let p = places(&t);
    let db = rusqlite::Connection::open(make_default_index(&t)).unwrap();
    // Keep this connection open: closing the last connection could truncate the
    // WAL on its own and make a missing checkpoint go unnoticed.
    seed_open(&db);
    let wal = p.db.with_extension("sqlite-wal");
    assert!(fs::metadata(&wal).unwrap().len() > 0);
    ok(&p, &["forget-opens"]);
    assert!(stored_opens(&db).is_empty());
    assert_wal_empty(&wal);
}

fn assert_wal_empty(wal: &std::path::Path) {
    match fs::metadata(wal) {
        Ok(m) => assert_eq!(m.len(), 0),
        Err(e) => assert_eq!(e.kind(), std::io::ErrorKind::NotFound),
    }
}

#[test]
fn offline_forget_cannot_succeed_on_an_empty_delete_while_a_reader_pins_the_wal() {
    let t = TempDir::new();
    let p = places(&t);
    let db = rusqlite::Connection::open(make_default_index(&t)).unwrap();
    seed_open(&db);
    let mut reader = rusqlite::Connection::open(&p.db).unwrap();
    let snapshot = reader.transaction().unwrap();
    assert_eq!(stored_opens(&snapshot).len(), 1);
    let wal = p.db.with_extension("sqlite-wal");
    for attempt in 1..=2 {
        let o = binary(&t, &["forget-opens"]);
        assert_eq!(o.status.code(), Some(1), "attempt {attempt}: {}", stderr(&o));
        assert!(stored_opens(&db).is_empty());
        assert!(fs::metadata(&wal).unwrap().len() > 0);
    }
    snapshot.commit().unwrap();
    ok(&p, &["forget-opens"]);
    assert_wal_empty(&wal);
}

#[test]
fn offline_forget_removes_wal_and_shm_beside_a_missing_index() {
    let t = TempDir::new();
    let p = places(&t);
    let source = t.path("source.sqlite");
    fs::rename(make_default_index(&t), &source).unwrap();
    let db = rusqlite::Connection::open(&source).unwrap();
    seed_open(&db);
    let sides = ["sqlite-wal", "sqlite-shm"].map(|ext| {
        let side = p.db.with_extension(ext);
        assert!(fs::copy(source.with_extension(ext), &side).unwrap() > 0);
        side
    });
    assert!(!p.db.exists());
    ok(&p, &["forget-opens"]);
    for side in sides {
        assert!(!side.exists(), "{}", side.display());
    }
    assert!(!p.db.exists());
}

#[test]
fn offline_reset_retries_the_clear_after_the_policy_already_stopped_remembering() {
    let t = TempDir::new();
    let p = places(&t);
    let db = rusqlite::Connection::open(make_default_index(&t)).unwrap();
    ok(&p, &["opens", "on"]);
    seed_open(&db);
    let lock = store::lock_writer(&p.db).unwrap();
    failed(&p, &["reset"]);
    let policy = saved(&p);
    assert!(policy.enabled);
    assert!(!policy.remember_opens);
    assert_eq!(stored_opens(&db).len(), 1);
    drop(lock);
    ok(&p, &["reset"]);
    assert!(stored_opens(&db).is_empty());
    assert!(p.db.is_file());
    assert!(saved(&p).enabled);
}

#[test]
fn offline_opens_on_keeps_rows_while_off_and_reset_delete_them() {
    let t = TempDir::new();
    let p = places(&t);
    let db = rusqlite::Connection::open(make_default_index(&t)).unwrap();
    for clear in [&["opens", "off"][..], &["reset"]] {
        seed_open(&db);
        let before = stored_opens(&db);
        ok(&p, &["opens", "on"]);
        assert!(saved(&p).remember_opens);
        assert!(ok(&p, &["policy"]).contains("hidden: false\nremember_opens: true\n"));
        assert_eq!(stored_opens(&db), before);
        ok(&p, clear);
        assert!(!saved(&p).remember_opens);
        assert!(stored_opens(&db).is_empty(), "{clear:?}");
    }
}

#[test]
fn offline_forget_opens_respects_the_writer_lock() {
    let t = TempDir::new();
    let path = make_default_index(&t);
    let db = rusqlite::Connection::open(&path).unwrap();
    seed_open(&db);
    let before = stored_opens(&db);
    let lock = store::lock_writer(&path).unwrap();
    let o = binary(&t, &["forget-opens"]);
    assert_eq!(o.status.code(), Some(1), "{}", stderr(&o));
    assert_eq!(stored_opens(&db), before);
    drop(lock);
    let o = binary(&t, &["forget-opens"]);
    assert_eq!(o.status.code(), Some(0), "{}", stderr(&o));
    assert!(stored_opens(&db).is_empty());
}
