//! bus_startup.rs
//!
//! The daemon's start, stop and recovery on a private session bus, and `ctl` talking to it.
//!
//! Author: Kayyleb
//! Created: 2026-12-15
//! License: GPL-3.0-or-later
#![cfg(target_os = "linux")]

mod busenv;
mod common;

use busenv::{Client, Daemon, ERR, Env, exited_cleanly, wait};
use common::output_with_timeout;
use rusqlite::{Connection, OpenFlags};
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::Output;
use vesper_search::policy::Policy;
use vesper_search::runner::parse_id;
use vesper_search::store::{self, Store};

fn saved(env: &Env) -> Policy {
    Policy::load(&env.policy_file()).unwrap().expect("a policy file")
}

/// Indexes the home folder with the tool itself, before any policy file exists.
fn index_home(env: &Env) {
    let o = env.command().arg("index").arg(env.home()).output().unwrap();
    assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
    assert!(env.db().exists());
}

fn write_policy(env: &Env, edit: impl FnOnce(&mut Policy)) {
    let mut p = Policy::default_for(&env.home(), b"");
    edit(&mut p);
    p.save(&env.policy_file()).unwrap();
}

fn ctl(env: &Env, words: &[&str]) -> Output {
    env.command().arg("ctl").args(words).output().unwrap()
}

fn out(o: &Output) -> String {
    assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
    String::from_utf8(o.stdout.clone()).unwrap()
}

#[test]
fn a_policy_file_that_does_not_parse_leaves_the_index_alone_until_reset() {
    let Some(env) = Env::new() else { return };
    env.t.file("home/doc-one.txt");
    index_home(&env);
    let index_before = fs::read(env.db()).unwrap();
    let mtime_before = fs::metadata(env.db()).unwrap().modified().unwrap();
    fs::create_dir_all(env.policy_file().parent().unwrap()).unwrap();
    fs::write(env.policy_file(), b"enabled=maybe\n").unwrap();

    let d = env.daemon("daemon.log");
    let c = env.client();
    let status = c.status();
    assert_eq!(status["state"].0.as_str(), Some("error"));
    let reason = status["reason"].0.as_str().unwrap().to_string();
    assert!(reason.contains("line 1"), "{reason}");
    assert!(c.find("doc-one").is_empty());
    assert_eq!(c.refused("AddExclude", "/x"), format!("{ERR}.PolicyError"));
    assert_eq!(c.refused("SetHidden", true), format!("{ERR}.PolicyError"));
    assert_eq!(c.refused("SetEnabled", false), format!("{ERR}.PolicyError"));
    assert_eq!(c.refused0("Policy"), format!("{ERR}.PolicyError"));
    assert_eq!(c.refused0("Pause"), format!("{ERR}.NotRunning"));
    assert_eq!(fs::read(env.policy_file()).unwrap(), b"enabled=maybe\n");
    assert_eq!(
        fs::read(env.db()).unwrap(),
        index_before,
        "the index is untouched"
    );
    assert_eq!(fs::metadata(env.db()).unwrap().modified().unwrap(), mtime_before);
    assert!(d.logs().contains("the index is left as it is"), "{}", d.logs());

    c.control("ResetPolicy").unwrap();
    assert_eq!(saved(&env), Policy::default_for(&env.home(), b""));
    c.wait_match("doc-one", "doc-one.txt");
    assert_ne!(c.state(), "error");
    // Indexing works again: a new file is found.
    env.t.file("home/doc-two.txt");
    c.wait_match("doc-two", "doc-two.txt");
    c.ok("SetHidden", true);
}

#[test]
fn started_with_search_off_the_daemon_deletes_the_index() {
    let Some(env) = Env::new() else { return };
    env.t.file("home/doc-one.txt");
    index_home(&env);
    for suffix in ["-wal", "-shm"] {
        let left = common::sqlite_side_contents(suffix);
        fs::write(format!("{}{suffix}", env.db().display()), left).unwrap();
    }
    write_policy(&env, |p| p.enabled = false);
    let _d = env.daemon("daemon.log");
    let c = env.client();
    // The first answer comes after start-up is done.
    let status = c.status();
    assert_eq!(status["state"].0.as_str(), Some("off"));
    // Off by choice: no reason (only a network home gives one).
    assert!(!status.contains_key("reason"));
    assert!(!env.db().exists(), "deleted at start");
    for suffix in ["-wal", "-shm", "-journal"] {
        assert!(
            !PathBuf::from(format!("{}{suffix}", env.db().display())).exists(),
            "{suffix}"
        );
    }
    assert!(c.find("doc-one").is_empty());
    assert_eq!(c.refused0("Reindex"), format!("{ERR}.NotRunning"));
    // And it can be turned on from the bus.
    c.ok("SetEnabled", true);
    c.wait_match("doc-one", "doc-one.txt");
}

#[test]
fn the_state_is_busy_while_another_process_holds_the_writer_lock() {
    let Some(env) = Env::new() else { return };
    env.t.file("home/alpha.txt");
    let folder = env.db().parent().unwrap().to_path_buf();
    fs::create_dir_all(&folder).unwrap();
    fs::set_permissions(&folder, fs::Permissions::from_mode(0o700)).unwrap();
    let lock = store::lock_writer(&env.db()).unwrap();
    let _d = env.daemon("daemon.log");
    let c = env.client();
    c.wait_state("busy");
    let status = c.status();
    assert!(!status.contains_key("reason"));
    assert!(
        !env.db().exists(),
        "the daemon leaves the index to the lock's holder"
    );
    assert!(c.find("alpha").is_empty());
    // Released: the daemon's next try (every five seconds) takes it and indexes.
    drop(lock);
    wait("the daemon to leave busy", 20, || c.state() != "busy");
    c.wait_match("alpha", "alpha.txt");
    c.wait_state("current");
}

/// Start with a policy that remembers opens and rows from an earlier session.
fn seed_remembered(env: &Env, opens: &[(&str, i64)]) {
    for (name, _) in opens {
        env.t.file(&format!("home/{name}"));
    }
    index_home(env);
    write_policy(env, |p| p.remember_opens = true);
    let db = Connection::open(env.db()).unwrap();
    for &(name, at) in opens {
        assert_eq!(
            db.execute(
                "INSERT INTO opens (id, score, at) SELECT id, 1, ?2 FROM entries WHERE lname = ?1",
                (name, at),
            )
            .unwrap(),
            1
        );
    }
}

fn forget_while_busy(turn_off: impl FnOnce(&busenv::Client)) {
    let Some(env) = Env::new() else { return };
    seed_remembered(&env, &[("alpha.txt", store::unix_now())]);
    let lock = store::lock_writer(&env.db()).unwrap();
    let _d = env.daemon("daemon.log");
    let c = env.client();
    c.wait_state("busy");
    assert_eq!(c.policy()["remember_opens"].0.as_i64(), Some(1));
    turn_off(&c);
    assert_eq!(c.policy()["remember_opens"].0.as_i64(), Some(0));
    c.ok("SetRememberOpens", true);
    let db = Connection::open_with_flags(env.db(), OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    assert_eq!(common::stored_opens(&db).len(), 1);
    drop(lock);
    c.wait_state("current");
    assert_eq!(c.names("alpha"), ["alpha.txt"]);
    assert_eq!(c.policy()["remember_opens"].0.as_i64(), Some(1));
    wait("the queued forget to clear opens", 20, || {
        common::stored_opens(&db).is_empty()
    });
}

#[test]
fn turning_remembering_off_then_on_while_the_writer_is_busy_still_forgets() {
    forget_while_busy(|c| c.ok("SetRememberOpens", false));
}

#[test]
fn resetting_then_remembering_again_while_the_writer_is_busy_still_forgets() {
    forget_while_busy(|c| {
        c.control("ResetPolicy").unwrap();
    });
}

#[test]
fn writer_start_prunes_only_faded_opens_without_a_new_open() {
    let Some(env) = Env::new() else { return };
    let now = store::unix_now();
    seed_remembered(&env, &[("old.txt", now - 70 * 86_400), ("recent.txt", now)]);
    let _d = env.daemon("daemon.log");
    let c = env.client();
    c.wait_state("current");
    assert_eq!(c.names("old"), ["old.txt"]);
    let (_, recent) = parse_id(&c.id_of("recent.txt")).unwrap();
    let db = Connection::open_with_flags(env.db(), OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    assert_eq!(common::stored_opens(&db), [(recent, 1.0, now)]);
}

#[test]
fn a_reader_that_blocked_offline_forget_still_blocks_forget_after_daemon_start() {
    let Some(env) = Env::new() else { return };
    seed_remembered(&env, &[("alpha.txt", store::unix_now())]);
    let mut reader = Connection::open(env.db()).unwrap();
    let snapshot = reader.transaction().unwrap();
    assert_eq!(common::stored_opens(&snapshot).len(), 1);
    let o = ctl(&env, &["forget-opens"]);
    assert_eq!(o.status.code(), Some(1), "{}", String::from_utf8_lossy(&o.stderr));
    let db = Connection::open_with_flags(env.db(), OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    assert!(common::stored_opens(&db).is_empty());

    let _d = env.daemon("daemon.log");
    let c = env.client();
    c.wait_state("current");
    assert_eq!(c.refused0("ForgetOpens"), format!("{ERR}.Failed"));
    snapshot.commit().unwrap();
    c.control("ForgetOpens").unwrap();
}

#[test]
fn a_second_daemon_exits_cleanly_and_the_first_keeps_working() {
    let Some(env) = Env::new() else { return };
    let (mut first, c) = env.running(&["alpha.txt"]);
    let mut second = env.spawn_daemon("second.log");
    let status = second.exit();
    assert!(exited_cleanly(status), "{status:?}: {}", second.logs());
    assert!(second.logs().contains("already running"), "{}", second.logs());
    first.alive();
    assert_eq!(c.names("alpha"), ["alpha.txt"]);
    c.control("Pause").unwrap();
    c.wait_state("paused");
    // The index is still the first one's: its policy and files are intact.
    assert_eq!(saved(&env), Policy::default_for(&env.home(), b""));
}

#[test]
fn sigterm_ends_the_daemon_with_status_zero() {
    let Some(env) = Env::new() else { return };
    let (mut d, c) = env.running(&["alpha.txt"]);
    c.wait_state("current");
    let status = d.signal(libc::SIGTERM);
    assert!(exited_cleanly(status), "{status:?}: {}", d.logs());
    wait("the name to be released", 10, || !c.has_owner(busenv::SERVICE));
    // The index it leaves is whole.
    let store = Store::open_read(&env.db()).unwrap();
    assert!(store.indexed().unwrap());
    assert_eq!(store.entry_count().unwrap(), 1);
}

#[test]
fn an_index_deleted_while_running_is_rebuilt_and_searches_again() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["keepme.txt", "docs/deep.txt"]);
    c.wait_state("current");
    let before = parse_id(&c.id_of("keepme.txt")).unwrap();
    let wal = PathBuf::from(format!("{}-wal", env.db().display()));
    assert!(wal.exists(), "the WAL is there when the index is deleted");
    fs::remove_file(env.db()).unwrap();
    // A new index (and so a new incarnation) with the same files.
    wait("the index to be rebuilt", 30, || {
        c.find("keepme")
            .iter()
            .any(|i| i.text == "keepme.txt" && parse_id(&i.id).is_some_and(|(inc, _)| inc != before.0))
    });
    c.wait_match("deep", "deep.txt");
    assert!(env.db().exists());
    // A file made after the rebuild is picked up by the new index.
    env.t.file("home/afterwards.txt");
    c.wait_match("afterwards", "afterwards.txt");
    c.wait_state("current");
    // Nothing of the old WAL is mixed in.
    let conn = Connection::open_with_flags(env.db(), OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let check: String = conn
        .query_row("PRAGMA integrity_check", [], |r| r.get(0))
        .unwrap();
    assert_eq!(check, "ok");
    let entries: i64 = conn
        .query_row("SELECT count(*) FROM entries WHERE parent != 0", [], |r| r.get(0))
        .unwrap();
    assert_eq!(entries, 4, "keepme.txt, docs, docs/deep.txt, afterwards.txt");
}

#[test]
fn index_fails_while_the_daemon_runs() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    for o in [
        output_with_timeout(env.command().arg("index").arg(env.home())),
        output_with_timeout(
            env.command()
                .args(["index", "--db"])
                .arg(env.db())
                .arg(env.home()),
        ),
    ] {
        assert_eq!(o.status.code(), Some(1));
        let err = String::from_utf8_lossy(&o.stderr).into_owned();
        assert!(err.contains("the daemon keeps this index"), "{err}");
        assert!(err.contains("ctl reindex"), "{err}");
    }
    assert_eq!(c.names("alpha"), ["alpha.txt"]);
}

#[test]
fn ctl_talks_to_the_daemon() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt", "dir/beta.txt"]);
    c.wait_state("current");

    let status = out(&ctl(&env, &["status"]));
    for line in [
        "state: current",
        "entries: 3",
        "folders: 1",
        "unwatched: 0",
        "overflows: 0",
    ] {
        assert!(status.lines().any(|l| l == line), "{line:?} in {status}");
    }
    let policy = out(&ctl(&env, &["policy"]));
    assert_eq!(
        policy,
        format!(
            "enabled: true\nhidden: false\nremember_opens: false\ncontent: false\ncontent_max_mb: 1024\ncontent_types: text,office,ebook,html,pdf\ncontent_snippets: true\nroot: {}\n",
            env.home().display()
        )
    );

    // Edits go through the daemon: in force at once, and no "applies when it starts".
    let private = env.home().join("dir");
    assert_eq!(out(&ctl(&env, &["exclude", private.to_str().unwrap()])), "");
    assert_eq!(saved(&env).excludes, std::slice::from_ref(&private));
    assert_eq!(c.names("beta"), Vec::<String>::new());
    assert!(out(&ctl(&env, &["policy"])).contains(&format!("exclude: {}", private.display())));
    assert_eq!(out(&ctl(&env, &["include", private.to_str().unwrap()])), "");
    assert!(saved(&env).excludes.is_empty());
    c.wait_match("beta", "beta.txt");

    let extra = env.t.dir("extra");
    env.t.file("extra/gamma.txt");
    assert_eq!(out(&ctl(&env, &["add", extra.to_str().unwrap()])), "");
    assert_eq!(saved(&env).roots, [env.home(), extra.clone()]);
    c.wait_match("gamma", "gamma.txt");
    assert_eq!(out(&ctl(&env, &["remove", extra.to_str().unwrap()])), "");
    assert!(c.names("gamma").is_empty());
    assert_eq!(out(&ctl(&env, &["hidden", "on"])), "");
    assert!(saved(&env).hidden);
    let refused = ctl(&env, &["add", "/proc"]);
    assert_eq!(refused.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&refused.stderr).contains("system folder"));

    // Pause and resume are the daemon's.
    assert_eq!(out(&ctl(&env, &["pause"])), "");
    c.wait_state("paused");
    assert!(out(&ctl(&env, &["status"])).contains("state: paused"));
    assert_eq!(out(&ctl(&env, &["resume"])), "");
    c.wait_state("current");

    assert_eq!(out(&ctl(&env, &["reset"])), "");
    assert_eq!(saved(&env), Policy::default_for(&env.home(), b""));
}

#[test]
fn ctl_reindex_walks_a_clean_index_and_recovers_a_missed_file() {
    let Some(env) = Env::new() else { return };
    let (mut first, c) = env.running(&["alpha.txt"]);
    c.wait_state("current");
    assert!(exited_cleanly(first.signal(libc::SIGTERM)));
    busenv::wait_name_free(&env.bus);

    // No watch could have reported this creation. The restart restores the
    // clean index and its watches without a walk.
    env.t.file("home/missed.txt");
    let d = env.daemon("restart.log");
    c.wait_state("current");
    assert!(c.names("missed").is_empty());
    let walks = d.current_lines();
    assert_eq!(out(&ctl(&env, &["reindex"])), "");
    wait("ctl reindex to finish a walk", 20, || d.current_lines() > walks);
    c.wait_state("current");
    assert_eq!(c.names("missed"), ["missed.txt"]);
}

#[test]
fn ctl_off_returns_after_the_index_is_deleted_and_ctl_on_brings_it_back() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    c.wait_state("current");
    assert!(env.db().exists());
    assert_eq!(out(&ctl(&env, &["off"])), "");
    assert!(!env.db().exists(), "gone when ctl returns");
    assert!(!saved(&env).enabled);
    let status = out(&ctl(&env, &["status"]));
    assert!(status.lines().any(|l| l == "state: off"), "{status}");
    assert!(out(&ctl(&env, &["policy"])).starts_with("enabled: false\n"));
    let paused = ctl(&env, &["pause"]);
    assert_eq!(paused.status.code(), Some(1));
    assert!(!String::from_utf8_lossy(&paused.stderr).is_empty());

    assert_eq!(out(&ctl(&env, &["on"])), "");
    assert!(saved(&env).enabled);
    c.wait_match("alpha", "alpha.txt");
    assert!(
        out(&ctl(&env, &["policy"])).starts_with("enabled: true\n"),
        "policy is back on"
    );
    c.wait_state("current");
    assert!(env.db().exists());
}

#[test]
fn a_rebuild_preserves_pause_and_uses_exclusions_added_before_reopening() {
    let Some(env) = Env::new() else { return };
    let db = env.db();
    let db_dir = db.parent().unwrap();
    let first = env.t.dir("first-index");
    let next = env.t.dir("next-index");
    fs::create_dir_all(db_dir.parent().unwrap()).unwrap();
    symlink(&first, db_dir).unwrap();
    let (_d, c) = env.running(&["keep.txt", "private/secret-one.txt", "private/secret-two.txt"]);
    c.wait_state("current");
    assert_eq!(c.names("secret"), ["secret-one.txt", "secret-two.txt"]);
    c.control("Pause").unwrap();
    c.wait_state("paused");

    // The writer locks the index directory. Its current watch and connections stay
    // on the original directory, but opening the next index must wait for our lock.
    let original = fs::canonicalize(&db).unwrap();
    let lock = store::lock_writer(&next.join(db.file_name().unwrap())).unwrap();
    let new_link = env.t.path("new-index-link");
    symlink(&next, &new_link).unwrap();
    fs::rename(new_link, db_dir).unwrap();
    fs::remove_file(original).unwrap();
    c.wait_state("busy");
    let private = env.home().join("private");
    c.ok("AddExclude", private.to_str().unwrap());
    assert!(!db.exists());
    drop(lock);

    c.wait_state("paused");
    assert!(db.is_file());
    assert!(c.find("secret").is_empty());
    // A paused walk has no matches yet. Once it finishes, check the writer's
    // persisted policy as well as the bus's independently filtered results.
    c.control("Resume").unwrap();
    c.wait_state("current");
    assert_eq!(c.names("keep"), ["keep.txt"]);
    assert!(c.find("secret").is_empty());
    let reader = Store::open_read(&db).unwrap();
    assert!(reader.excludes().unwrap().contains(&private));
    assert!(reader.find(&private.join("secret-one.txt")).unwrap().is_none());
    assert!(reader.find(&private.join("secret-two.txt")).unwrap().is_none());
}

#[test]
fn startup_preserves_a_user_wal_next_to_a_missing_custom_index() {
    let Some(env) = Env::new() else { return };
    env.t.dir("home");
    let db = env.t.path("custom.sqlite");
    let wal = env.t.path("custom.sqlite-wal");
    fs::write(&wal, b"my own file").unwrap();
    let mut d = env.spawn_logged("custom.log", env.command().args(["daemon", "--db"]).arg(&db));
    // The occupied side-file name prevents creation of this index.
    assert_eq!(d.exit().code(), Some(1), "{}", d.logs());
    assert!(d.logs().contains("not a vesper-search index"), "{}", d.logs());
    assert_eq!(fs::read(wal).unwrap(), b"my own file");
    assert!(!db.exists());
}

#[test]
fn an_index_replaced_by_rename_is_noticed_and_serves_matches_again() {
    let Some(env) = Env::new() else { return };
    let (d, c) = env.running(&["keepme.txt"]);
    c.wait_state("current");
    let old = parse_id(&c.id_of("keepme.txt")).unwrap().0;
    // Both files are valid. Neither incarnation may be served after the rebuild.
    let replacement = env.t.path("replacement.sqlite");
    let supplied = Store::open(&replacement).unwrap().incarnation().unwrap();
    assert_ne!(old, supplied);
    fs::rename(replacement, env.db()).unwrap();
    wait("the daemon to notice the replacement", 20, || {
        d.logs().contains("the index was removed; building it again")
    });
    wait("a match from a freshly rebuilt index", 30, || {
        c.find("keepme")
            .iter()
            .any(|i| i.text == "keepme.txt" && ![old, supplied].contains(&parse_id(&i.id).unwrap().0))
    });
    c.wait_state("current");
}

/// The daemon with one indexed file, its writer thread held while the returned file exists
/// (`hold_writer.c`).
fn with_held_writer(env: &Env) -> (Daemon, Client, PathBuf) {
    env.t.dir("home");
    env.t.file("home/keepme.txt");
    let hold = env.t.path("hold-writer");
    let mut cmd = env.command();
    busenv::preload(&env.t, "hold_writer.c", &mut cmd);
    let d = env.spawn_logged(
        "held.log",
        cmd.arg("daemon")
            .env("VESPER_TEST_HOLD_WRITER", &hold)
            .env("VESPER_TEST_HOLD_LOCKED", hold.with_extension("locked")),
    );
    let c = env.client();
    wait("the daemon's bus name", 20, || c.has_owner(busenv::SERVICE));
    c.wait_match("keepme", "keepme.txt");
    c.wait_state("current");
    (d, c, hold)
}

/// Waits until the writer is held; then the state must not be the last writer's, and once let
/// go, "current" means that searches find files.
fn not_current_until_it_is(c: &Client, hold: &Path) {
    wait("the writer to be held", 20, || {
        hold.with_extension("held").exists()
    });
    assert!(c.find("keepme").is_empty(), "no index is open");
    assert_eq!(c.state(), "starting");
    fs::remove_file(hold).unwrap();
    c.wait_state("current");
    assert_eq!(c.names("keepme"), ["keepme.txt"]);
}

#[test]
fn turned_on_again_the_state_is_starting_until_the_new_index_is_ready() {
    let Some(env) = Env::new() else { return };
    let (_d, c, hold) = with_held_writer(&env);
    c.ok("SetEnabled", false);
    fs::write(&hold, "").unwrap();
    c.ok("SetEnabled", true);
    not_current_until_it_is(&c, &hold);
}

#[test]
fn while_a_replaced_index_is_built_again_the_state_is_starting() {
    let Some(env) = Env::new() else { return };
    let (_d, c, hold) = with_held_writer(&env);
    let replacement = env.t.path("replacement.sqlite");
    drop(Store::open(&replacement).unwrap());
    fs::write(&hold, "").unwrap();
    fs::rename(replacement, env.db()).unwrap();
    not_current_until_it_is(&c, &hold);
}

#[test]
fn an_index_searches_cant_open_is_an_error_logged_once_until_it_opens() {
    let Some(env) = Env::new() else { return };
    env.t.dir("home");
    env.t.file("home/keepme.txt");
    // Not `running`: no search or `Status` may open the reader yet.
    let d = env.daemon("reader.log");
    wait("the index to be current", 20, || d.current_lines() > 0);
    let said = || {
        d.logs()
            .lines()
            .filter(|l| l.contains("searches can't open the index"))
            .count()
    };
    let db = Connection::open(env.db()).unwrap();
    db.execute_batch("PRAGMA application_id = 1").unwrap();
    let c = env.client();
    let s = c.status();
    assert_eq!(s["state"].0.as_str(), Some("error"));
    let reason = s["reason"].0.as_str().unwrap().to_string();
    assert!(reason.starts_with("searches can't open the index: "), "{reason}");
    // As Settings shows it: a sentence without a path.
    assert!(
        reason.len() <= 200 && !reason.contains(['/', '~', '\\']),
        "{reason}"
    );
    for q in ["k", "ke", "kee", "keepme"] {
        assert!(c.find(q).is_empty());
    }
    assert_eq!(c.state(), "error");
    assert_eq!(said(), 1, "{}", d.logs());

    // Another cause is said too, once.
    db.execute_batch(&format!("PRAGMA application_id = {}", store::APPLICATION_ID))
        .unwrap();
    let schema: i64 = db
        .query_row("SELECT value FROM meta WHERE key = 'schema'", [], |r| r.get(0))
        .unwrap();
    let set_schema = |v: i64| {
        db.execute("UPDATE meta SET value = ?1 WHERE key = 'schema'", [v])
            .unwrap()
    };
    set_schema(schema - 1);
    assert!(c.find("keepme").is_empty() && c.find("keepme").is_empty());
    assert_eq!(said(), 2, "{}", d.logs());

    // It opens again: found, and no error.
    set_schema(schema);
    assert_eq!(c.names("keepme"), ["keepme.txt"]);
    c.wait_state("current");
    assert!(!c.status().contains_key("reason"));
    assert_eq!(said(), 2);
    d.assert_private(&env, &["keepme"]);
}

/// The link to the index's folder is changed to a folder with an index of its own, which
/// another process is writing: nothing there may be touched until that lock is free, and then
/// that index is used, not made anew.
#[test]
fn recovery_leaves_the_index_of_a_folder_it_hasnt_locked_alone() {
    let Some(env) = Env::new() else { return };
    let (db, name) = (env.db(), "index.sqlite");
    let db_dir = db.parent().unwrap();
    let (first, next) = (env.t.dir("first-index"), env.t.dir("next-index"));
    fs::create_dir_all(db_dir.parent().unwrap()).unwrap();
    symlink(&first, db_dir).unwrap();
    let (d, c) = env.running(&["keep.txt"]);
    c.wait_state("current");
    c.ok("SetRememberOpens", true);

    let other = next.join(name);
    let made = env
        .command()
        .args(["index", "--db"])
        .arg(&other)
        .arg(env.home())
        .output()
        .unwrap();
    assert!(made.status.success(), "{made:?}");
    let incarnation = {
        let s = Store::open(&other).unwrap();
        let keep = s.find(&env.home().join("keep.txt")).unwrap().unwrap();
        assert!(s.record_open(keep, store::unix_now()).unwrap());
        assert!(s.checkpoint().unwrap());
        s.incarnation().unwrap()
    };
    let lock = store::lock_writer(&other).unwrap();
    let before = fs::read(&other).unwrap();

    let new_link = env.t.path("new-index-link");
    symlink(&next, &new_link).unwrap();
    fs::rename(new_link, db_dir).unwrap();
    // The old index goes; its WAL, with names in it, is the daemon's to clear up.
    assert!(first.join(format!("{name}-wal")).exists());
    fs::remove_file(first.join(name)).unwrap();
    wait("the writer to wait for the lock", 20, || c.state() == "busy");
    assert!(other.exists(), "the other process's index is gone: {}", d.logs());
    assert_eq!(fs::read(&other).unwrap(), before);
    assert_eq!(fs::read_dir(&first).unwrap().count(), 0, "{}", d.logs());
    drop(lock);

    c.wait_match("keep", "keep.txt");
    c.wait_state("current");
    let s = Store::open_read(&other).unwrap();
    assert_eq!(s.incarnation().unwrap(), incarnation);
    assert_eq!(s.open_scores(store::unix_now()).unwrap().len(), 1);
}

/// The link to the index's folder changes just after the writer locked the folder: the one it
/// leads to now isn't locked, so the index there isn't opened before it is.
#[test]
fn an_index_is_opened_only_in_the_folder_that_is_locked() {
    let Some(env) = Env::new() else { return };
    let (db, name) = (env.db(), "index.sqlite");
    let db_dir = db.parent().unwrap();
    let (first, next) = (env.t.dir("first-index"), env.t.dir("next-index"));
    fs::create_dir_all(db_dir.parent().unwrap()).unwrap();
    symlink(&first, db_dir).unwrap();
    let (d, c, hold) = with_held_writer(&env);
    let other = next.join(name);
    let incarnation = Store::open(&other).unwrap().incarnation().unwrap();
    let lock = store::lock_writer(&other).unwrap();
    let before = fs::read(&other).unwrap();

    let hold = hold.with_extension("locked");
    fs::write(&hold, "").unwrap();
    fs::remove_file(first.join(name)).unwrap();
    let held = env.t.path("hold-writer.locked.held");
    wait("the writer to lock the old folder again", 20, || held.exists());
    let new_link = env.t.path("new-index-link");
    symlink(&next, &new_link).unwrap();
    fs::rename(new_link, db_dir).unwrap();
    fs::remove_file(&hold).unwrap();

    wait("the writer to wait for the other lock", 20, || {
        c.state() == "busy"
    });
    assert_eq!(fs::read(&other).unwrap(), before, "{}", d.logs());
    assert_eq!(
        fs::read_dir(&next).unwrap().count(),
        1,
        "SQLite had it open: {}",
        d.logs()
    );
    drop(lock);
    c.wait_match("keepme", "keepme.txt");
    let s = Store::open_read(&other).unwrap();
    assert_eq!(s.incarnation().unwrap(), incarnation);
}

#[test]
fn off_deletes_an_index_whose_file_became_a_link_to_another_name() {
    let Some(env) = Env::new() else { return };
    let (d, c) = env.running(&["keepme.txt"]);
    c.wait_state("current");
    let moved = env.db().with_file_name("catalog");
    fs::rename(env.db(), &moved).unwrap();
    symlink("catalog", env.db()).unwrap();
    wait("the daemon to notice", 20, || {
        d.logs().contains("the index was removed; building it again")
    });
    c.wait_match("keepme", "keepme.txt");
    c.wait_state("current");
    c.ok("SetEnabled", false);
    assert!(!moved.exists(), "{}", d.logs());
    assert!(env.db().is_symlink(), "the link is the user's");
}
