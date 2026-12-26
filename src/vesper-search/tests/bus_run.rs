//! bus_run.rs
//!
//! `Run`: what the daemon asks systemd and the file manager to do, against stand-ins for
//! both on a private session bus.
//!
//! Author: Kayyleb
//! Created: 2026-12-15
//! License: GPL-3.0-or-later
#![cfg(target_os = "linux")]

mod busenv;
mod common;

use busenv::{Answer, Call, Client, Env, Stub, V};
use std::fs;
use std::time::Duration;
use vesper_search::runner::{file_url, match_id, parse_id};

const SYSTEMD: &str = "org.freedesktop.systemd1";
const FILE_MANAGER: &str = "org.freedesktop.FileManager1";
/// Calls the file manager stand-in itself and waits for its call to be recorded. The
/// daemon's earlier messages to it went through the bus first (the bus keeps the order of
/// what one sender sends, and the daemon's reply to `Run` followed them), so when this
/// call is recorded any call the daemon made is already there.
fn flush(c: &Client, files: &Stub) -> Vec<Call> {
    let marker = "file:///flush-marker";
    c.call_to(
        FILE_MANAGER,
        "/org/freedesktop/FileManager1",
        FILE_MANAGER,
        "ShowItems",
        Duration::from_secs(10),
        |m| m.append2(vec![marker], ""),
    )
    .unwrap();
    let calls = files.wait_calls(1);
    assert_eq!(calls.len(), 1, "the daemon called the file manager: {calls:?}");
    assert_eq!(calls[0].args[0], V::strs(&[marker]));
    calls
}

const JOB: Answer = Answer::Path("/org/freedesktop/systemd1/job/1");

fn systemd(env: &Env) -> Stub {
    Stub::start(&env.bus.address, SYSTEMD, JOB)
}

/// The unit name is `app-org.vesper.Search@` and 16 lowercase hex digits.
fn unit_name(call: &Call) -> String {
    let V::S(name) = &call.args[0] else {
        panic!("no unit name in {call:?}");
    };
    let hex = name
        .strip_prefix("app-org.vesper.Search@")
        .and_then(|rest| rest.strip_suffix(".service"))
        .unwrap_or_else(|| panic!("unexpected unit name {name}"));
    assert!(
        hex.len() == 16
            && hex
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)),
        "{name}"
    );
    name.clone()
}

fn assert_show_items(call: &Call) {
    call.assert_method("/org/freedesktop/FileManager1", FILE_MANAGER, "ShowItems", "ass");
}

/// Checks a `StartTransientUnit` call that opens `path` with kde-open.
fn assert_opens(call: &Call, path: &str) {
    call.assert_method(
        "/org/freedesktop/systemd1",
        "org.freedesktop.systemd1.Manager",
        "StartTransientUnit",
        "ssa(sv)a(sa(sv))",
    );
    assert_eq!(call.args.len(), 4, "{call:?}");
    unit_name(call);
    assert_eq!(call.args[1], V::s("fail"));
    assert_eq!(
        call.property("ExecStartEx"),
        Some(V::A(vec![V::T(vec![
            V::s("/usr/bin/kde-open"),
            V::strs(&["kde-open", "--", path]),
            V::strs(&["no-env-expand"]),
        ])]))
    );
    assert_eq!(call.property("ExecStart"), None);
    assert_eq!(call.property("StandardOutput"), Some(V::s("null")));
    assert_eq!(call.property("StandardError"), Some(V::s("null")));
    assert_eq!(call.property("Type"), Some(V::s("exec")));
    assert_eq!(call.property("KillMode"), Some(V::s("process")));
    assert_eq!(call.property("CollectMode"), Some(V::s("inactive-or-failed")));
    // No auxiliary units.
    assert_eq!(call.args[3], V::A(Vec::new()));
}

#[test]
fn run_opens_the_file_with_kde_open_in_a_transient_unit() {
    let Some(env) = Env::new() else { return };
    let manager = systemd(&env);
    let (d, c) = env.running(&["alpha.txt", "my file#1.txt"]);
    c.run(&c.id_of("alpha.txt"), "");
    let calls = manager.wait_calls(1);
    assert_opens(&calls[0], env.home().join("alpha.txt").to_str().unwrap());
    // Every launch is a unit of its own.
    c.run(&c.id_of("my file#1.txt"), "");
    let calls = manager.wait_calls(2);
    assert_opens(&calls[1], env.home().join("my file#1.txt").to_str().unwrap());
    assert_ne!(unit_name(&calls[0]), unit_name(&calls[1]));
    assert_eq!(calls.len(), 2);
    d.assert_private(&env, &["alpha", "my file", "kde-open"]);
}

#[test]
fn open_containing_folder_shows_the_item_in_the_file_manager() {
    let Some(env) = Env::new() else { return };
    let manager = systemd(&env);
    let files = Stub::start(&env.bus.address, FILE_MANAGER, Answer::Nothing);
    let (_d, c) = env.running(&["alpha.txt", "docs/beta.txt"]);
    c.run(&c.id_of("beta.txt"), "openParentDir");
    let shown = files.wait_calls(1);
    assert_show_items(&shown[0]);
    let url = file_url(&env.home().join("docs/beta.txt"));
    assert_eq!(shown[0].args, [V::A(vec![V::S(url)]), V::s("")]);
    // A later open goes through, and the first started nothing.
    c.run(&c.id_of("alpha.txt"), "");
    let calls = manager.wait_calls(1);
    assert_opens(&calls[0], env.home().join("alpha.txt").to_str().unwrap());
    assert_eq!(manager.calls().len(), 1);
    assert_eq!(files.calls().len(), 1);
}

#[test]
fn a_file_manager_that_fails_leaves_the_folder_to_be_opened() {
    let Some(env) = Env::new() else { return };
    let manager = systemd(&env);
    let files = Stub::start(
        &env.bus.address,
        FILE_MANAGER,
        Answer::Error("org.freedesktop.DBus.Error.Failed"),
    );
    let (_d, c) = env.running(&["docs/beta.txt", "count.txt"]);
    c.wait_state("current");
    c.ok("SetRememberOpens", true);
    c.run(&c.id_of("beta.txt"), "openParentDir");
    assert_show_items(&files.wait_calls(1)[0]);
    let calls = manager.wait_calls(1);
    assert_opens(&calls[0], env.home().join("docs").to_str().unwrap());
    assert_eq!(manager.calls().len(), 1);
    let id = c.id_of("count.txt");
    c.run(&id, "");
    assert_opens(
        &manager.wait_calls(2)[1],
        env.home().join("count.txt").to_str().unwrap(),
    );
    wait_for_only_open(&open_reader(&env), &id);
}

#[test]
fn with_no_file_manager_on_the_bus_the_folder_is_opened() {
    let Some(env) = Env::new() else { return };
    let manager = systemd(&env);
    let (_d, c) = env.running(&["docs/beta.txt"]);
    assert!(!c.has_owner("org.freedesktop.FileManager1"));
    c.run(&c.id_of("beta.txt"), "openParentDir");
    let calls = manager.wait_calls(1);
    assert_opens(&calls[0], env.home().join("docs").to_str().unwrap());
}

#[test]
fn a_file_in_the_home_folder_opens_the_home_folder() {
    let Some(env) = Env::new() else { return };
    let manager = systemd(&env);
    let (_d, c) = env.running(&["alpha.txt"]);
    c.run(&c.id_of("alpha.txt"), "openParentDir");
    assert_opens(&manager.wait_calls(1)[0], env.home().to_str().unwrap());
}

#[test]
fn an_unknown_action_does_nothing() {
    let Some(env) = Env::new() else { return };
    let manager = systemd(&env);
    let files = Stub::start(&env.bus.address, FILE_MANAGER, Answer::Nothing);
    let (_d, c) = env.running(&["alpha.txt", "beta.txt"]);
    c.run(&c.id_of("alpha.txt"), "format-disk");
    c.run(&c.id_of("beta.txt"), "");
    let calls = manager.wait_calls(1);
    assert_opens(&calls[0], env.home().join("beta.txt").to_str().unwrap());
    assert_eq!(manager.calls().len(), 1);
    flush(&c, &files);
}

#[test]
fn nothing_is_opened_for_forged_stale_excluded_or_deleted_ids() {
    let Some(env) = Env::new() else { return };
    let manager = systemd(&env);
    let files = Stub::start(&env.bus.address, FILE_MANAGER, Answer::Nothing);
    let (d, c) = env.running(&["good.txt", "gone.txt", "secret/hidden.txt"]);
    c.wait_match("hidden", "hidden.txt");
    let good = c.id_of("good.txt");
    let (incarnation, row) = parse_id(&good).unwrap();
    let gone = c.id_of("gone.txt");
    let hidden = c.id_of("hidden.txt");

    // Not ours at all, another index, and a row that doesn't exist.
    for id in [
        "".to_string(),
        "nonsense".to_string(),
        env.home().join("good.txt").display().to_string(),
        "baloo:1:2".to_string(),
        match_id(incarnation.wrapping_add(1), row),
        match_id(0, row),
        match_id(incarnation, 9_999_999),
    ] {
        c.run(&id, "");
        c.run(&id, "openParentDir");
    }
    // The policy now excludes it.
    let secret = env.home().join("secret");
    c.ok("AddExclude", secret.to_str().unwrap());
    c.run(&hidden, "");
    c.run(&hidden, "openParentDir");
    // No file at the name any more.
    fs::remove_file(env.home().join("gone.txt")).unwrap();
    c.run(&gone, "");
    c.run(&gone, "openParentDir");

    // The one good id still opens, and it is the only call there has been.
    c.run(&good, "");
    let calls = manager.wait_calls(1);
    assert_opens(&calls[0], env.home().join("good.txt").to_str().unwrap());
    assert_eq!(manager.calls().len(), 1, "{:?}", manager.calls());
    flush(&c, &files);
    d.assert_private(&env, &["good", "gone", "hidden.txt", "nonsense"]);
}

#[test]
fn a_file_saved_over_opens_with_its_id_once_the_index_has_seen_it() {
    use std::os::unix::fs::MetadataExt;
    let Some(env) = Env::new() else { return };
    let manager = systemd(&env);
    let (_d, c) = env.running(&["swap.txt"]);
    let swap = c.id_of("swap.txt");
    let (_, row) = parse_id(&swap).unwrap();
    // Saved the way editors do: a new file renamed over the old.
    fs::write(env.home().join("swap.new"), b"replacement").unwrap();
    fs::rename(env.home().join("swap.new"), env.home().join("swap.txt")).unwrap();
    let ino = fs::metadata(env.home().join("swap.txt")).unwrap().ino() as i64;
    let db =
        rusqlite::Connection::open_with_flags(env.db(), rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    busenv::wait("the index to see the new file", 20, || {
        db.query_row("SELECT ino FROM entries WHERE id = ?1", [row], |r| {
            r.get::<_, i64>(0)
        })
        .is_ok_and(|i| i == ino)
    });
    drop(db);
    // The same id, the new file.
    assert_eq!(c.id_of("swap.txt"), swap);
    c.run(&swap, "");
    let calls = manager.wait_calls(1);
    assert_opens(&calls[0], env.home().join("swap.txt").to_str().unwrap());
}

#[test]
fn nothing_is_opened_for_an_id_from_before_a_rebuild() {
    let Some(env) = Env::new() else { return };
    let manager = systemd(&env);
    let (_d, c) = env.running(&["alpha.txt", "beta.txt"]);
    let old = c.id_of("alpha.txt");
    let (before, _) = parse_id(&old).unwrap();
    c.ok("SetEnabled", false);
    // Off: nothing is opened.
    c.run(&old, "");
    c.ok("SetEnabled", true);
    c.wait_match("beta", "beta.txt");
    c.wait_match("alpha", "alpha.txt");
    let new = c.id_of("alpha.txt");
    assert_ne!(
        parse_id(&new).unwrap().0,
        before,
        "a new index has a new incarnation"
    );
    // The same file, found again, but the old id is from the old index.
    c.run(&old, "");
    c.run(&old, "openParentDir");
    c.run(&c.id_of("beta.txt"), "");
    let calls = manager.wait_calls(1);
    assert_opens(&calls[0], env.home().join("beta.txt").to_str().unwrap());
    assert_eq!(manager.calls().len(), 1, "{:?}", manager.calls());
}

#[test]
fn exec_start_ex_passes_dollar_and_percent_in_a_filename_verbatim() {
    let Some(env) = Env::new() else { return };
    let manager = systemd(&env);
    let name = "a ${HOME} $USER %h.txt";
    let (_d, c) = env.running(&[name]);
    c.run(&c.id_of(name), "");
    assert_opens(&manager.wait_calls(1)[0], env.home().join(name).to_str().unwrap());
}

#[test]
fn excluding_the_folder_while_show_items_is_pending_prevents_the_fallback() {
    let Some(env) = Env::new() else { return };
    let manager = systemd(&env);
    let files = env.client();
    files.conn.request_name(FILE_MANAGER, false, false, true).unwrap();
    let (_d, c) = env.running(&["docs/beta.txt"]);
    c.run(&c.id_of("beta.txt"), "openParentDir");
    let show = files.next_message();
    assert_show_items(&Call::from_message(&show));
    let (urls, token) = show.read2::<Vec<String>, String>().unwrap();
    assert_eq!(urls, [file_url(&env.home().join("docs/beta.txt"))]);
    assert_eq!(token, "");
    c.ok("AddExclude", env.home().join("docs").to_str().unwrap());
    let error = dbus::strings::ErrorName::new("org.freedesktop.DBus.Error.Failed").unwrap();
    files.conn.channel().send(show.error(&error, c"refused")).unwrap();

    // Status comes from the same sender as the error. Once Status returns,
    // any fallback the daemon sent precedes our marker at the systemd stub.
    files.control("Status").unwrap();
    files
        .call_to(SYSTEMD, "/", SYSTEMD, "Marker", Duration::from_secs(10), |m| m)
        .unwrap();
    let calls = manager.calls();
    assert_eq!(calls.len(), 1, "{calls:?}");
    assert_eq!(calls[0].member, "Marker");
}

#[test]
fn default_run_on_a_desktop_file_shows_it_in_the_file_manager() {
    let Some(env) = Env::new() else { return };
    let manager = systemd(&env);
    let files = Stub::start(&env.bus.address, FILE_MANAGER, Answer::Nothing);
    let (_d, c) = env.running(&["shortcut.desktop", "ordinary.txt"]);
    c.wait_match("ordinary", "ordinary.txt");
    c.run(&c.id_of("shortcut.desktop"), "");
    let calls = files.wait_calls(1);
    assert_eq!(calls.len(), 1);
    assert_show_items(&calls[0]);
    assert_eq!(
        calls[0].args,
        [
            V::A(vec![V::S(file_url(&env.home().join("shortcut.desktop")))]),
            V::s("")
        ]
    );
    c.run(&c.id_of("ordinary.txt"), "");
    let opens = manager.wait_calls(1);
    assert_eq!(opens.len(), 1, "{opens:?}");
    assert_opens(&opens[0], env.home().join("ordinary.txt").to_str().unwrap());
}

fn open_reader(env: &Env) -> rusqlite::Connection {
    rusqlite::Connection::open_with_flags(env.db(), rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap()
}

/// A later accepted Run acts as a marker for earlier bus replies and writer
/// commands. Check the whole table only once that open has reached the index.
fn wait_for_only_open(db: &rusqlite::Connection, id: &str) {
    let (_, row) = parse_id(id).unwrap();
    busenv::wait("the accepted open to reach the writer", 20, || {
        common::stored_opens(db).iter().any(|r| r.0 == row)
    });
    let rows = common::stored_opens(db);
    assert_eq!(rows.len(), 1, "{rows:?}");
    assert_eq!((rows[0].0, rows[0].1), (row, 1.0));
}

fn pending_unit(manager: &Client, env: &Env, path: &str) -> dbus::Message {
    let msg = manager.next_message();
    assert_opens(&Call::from_message(&msg), env.home().join(path).to_str().unwrap());
    msg
}

fn accept_unit(manager: &Client, msg: &dbus::Message) {
    let job = dbus::Path::new("/org/freedesktop/systemd1/job/1").unwrap();
    manager
        .conn
        .channel()
        .send(msg.method_return().append1(job))
        .unwrap();
    manager.conn.channel().flush();
}

#[test]
fn only_an_opted_in_accepted_file_open_is_recorded() {
    let Some(env) = Env::new() else { return };
    let manager = env.client();
    manager.conn.request_name(SYSTEMD, false, false, true).unwrap();
    let files = env.client();
    files.conn.request_name(FILE_MANAGER, false, false, true).unwrap();
    let (_d, c) = env.running(&[
        "default.txt",
        "refused.txt",
        "docs/show.txt",
        "shortcut.desktop",
        "count.txt",
    ]);
    c.wait_state("current");
    let db = open_reader(&env);
    assert_eq!(c.policy()["remember_opens"].0.as_i64(), Some(0));
    c.run(&c.id_of("default.txt"), "");
    accept_unit(&manager, &pending_unit(&manager, &env, "default.txt"));
    // Same sender: process the acceptance before changing the setting.
    manager.ok("SetRememberOpens", true);
    assert_eq!(c.policy()["remember_opens"].0.as_i64(), Some(1));

    c.run(&c.id_of("refused.txt"), "");
    let unit = pending_unit(&manager, &env, "refused.txt");
    let error = dbus::strings::ErrorName::new("org.freedesktop.DBus.Error.Failed").unwrap();
    manager
        .conn
        .channel()
        .send(unit.error(&error, c"refused"))
        .unwrap();
    for (name, action) in [("show.txt", "openParentDir"), ("shortcut.desktop", "")] {
        c.run(&c.id_of(name), action);
        let show = files.next_message();
        assert_show_items(&Call::from_message(&show));
        files.conn.channel().send(show.method_return()).unwrap();
    }
    // A reply from this sender to either reveal has reached the daemon before
    // Status returns. Any resulting writer command precedes the marker below.
    files.control("Status").unwrap();
    let id = c.id_of("count.txt");
    c.run(&id, "");
    accept_unit(&manager, &pending_unit(&manager, &env, "count.txt"));
    wait_for_only_open(&db, &id);
}

#[test]
fn forget_opens_discards_a_still_pending_systemd_acceptance() {
    let Some(env) = Env::new() else { return };
    let manager = env.client();
    manager.conn.request_name(SYSTEMD, false, false, true).unwrap();
    let (_d, c) = env.running(&["before.txt", "after.txt"]);
    c.wait_state("current");
    c.ok("SetRememberOpens", true);
    let db = open_reader(&env);
    c.run(&c.id_of("before.txt"), "");
    let pending = pending_unit(&manager, &env, "before.txt");
    c.control("ForgetOpens").unwrap();
    accept_unit(&manager, &pending);
    let id = c.id_of("after.txt");
    c.run(&id, "");
    accept_unit(&manager, &pending_unit(&manager, &env, "after.txt"));
    wait_for_only_open(&db, &id);
}

#[test]
fn excluding_the_target_folder_before_systemd_accepts_prevents_counting_the_open() {
    let Some(env) = Env::new() else { return };
    let manager = env.client();
    manager.conn.request_name(SYSTEMD, false, false, true).unwrap();
    let target = env.t.file("home/docs/before.txt");
    // The link's row survives the purge of docs, so a missing policy recheck
    // would still leave a counted open in the table.
    std::os::unix::fs::symlink(target, env.home().join("link.txt")).unwrap();
    let (_d, c) = env.running(&["after.txt"]);
    c.wait_state("current");
    c.ok("SetRememberOpens", true);
    let db = open_reader(&env);
    c.run(&c.id_of("before.txt"), "");
    let file = pending_unit(&manager, &env, "docs/before.txt");
    c.run(&c.id_of("link.txt"), "");
    let link = pending_unit(&manager, &env, "link.txt");
    c.ok("AddExclude", env.home().join("docs").to_str().unwrap());
    accept_unit(&manager, &file);
    accept_unit(&manager, &link);
    let id = c.id_of("after.txt");
    c.run(&id, "");
    accept_unit(&manager, &pending_unit(&manager, &env, "after.txt"));
    wait_for_only_open(&db, &id);
}

#[test]
fn forget_opens_reports_a_blocked_checkpoint_after_deleting_the_rows() {
    let Some(env) = Env::new() else { return };
    let _manager = systemd(&env);
    let (_d, c) = env.running(&["alpha.txt"]);
    c.wait_state("current");
    c.ok("SetRememberOpens", true);
    let db = open_reader(&env);
    let id = c.id_of("alpha.txt");
    c.run(&id, "");
    wait_for_only_open(&db, &id);

    let mut reader = open_reader(&env);
    let snapshot = reader.transaction().unwrap();
    assert_eq!(common::stored_opens(&snapshot).len(), 1);
    assert_eq!(c.refused0("ForgetOpens"), format!("{}.Failed", busenv::ERR));
    assert!(common::stored_opens(&db).is_empty());
    snapshot.commit().unwrap();
    c.control("ForgetOpens").unwrap();
}

#[test]
fn forget_disable_and_reset_clear_remembered_opens() {
    let Some(env) = Env::new() else { return };
    let _manager = systemd(&env);
    let (_d, c) = env.running(&["alpha.txt"]);
    c.wait_state("current");
    let db = open_reader(&env);
    let id = c.id_of("alpha.txt");
    let record = || {
        c.run(&id, "");
        wait_for_only_open(&db, &id);
    };
    c.ok("SetRememberOpens", true);
    record();
    c.control("ForgetOpens").unwrap();
    assert!(
        common::stored_opens(&db).is_empty(),
        "empty when the reply arrives"
    );
    record();
    c.ok("SetRememberOpens", false);
    busenv::wait("turning remembering off to clear opens", 20, || {
        common::stored_opens(&db).is_empty()
    });
    assert_eq!(c.policy()["remember_opens"].0.as_i64(), Some(0));
    c.ok("SetRememberOpens", true);
    record();
    c.control("ResetPolicy").unwrap();
    busenv::wait("reset to clear opens", 20, || {
        common::stored_opens(&db).is_empty()
    });
    assert_eq!(c.policy()["remember_opens"].0.as_i64(), Some(0));

    drop(db);
    c.ok("SetEnabled", false);
    c.control("ForgetOpens").unwrap();
    assert!(!env.db().exists());
}
