//! bus_content.rs
//!
//! Search inside documents in the daemon: off unless the policy says so, and then nothing is
//! kept; on, documents are read while the computer is plugged in and nobody uses it, or when
//! asked for. With a private bus, stand-ins for UPower and the compositor, and the real helper
//! (started by the daemon itself, as there is no systemd here: `--own-helpers`).
//!
//! Author: Kayyleb
//! Created: 2026-12-26
//! License: GPL-3.0-or-later
#![cfg(target_os = "linux")]

mod busenv;
mod common;

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use busenv::{Answer, Client, Compositor, Daemon, ERR, Env, Stub, exited_cleanly, wait, wait_name_free};
use common::set_mtime;
use dbus::Message;
use dbus::arg::{PropMap, RefArg, Variant};
use rusqlite::{Connection, OpenFlags};
use vesper_search::policy::Policy;

const UPOWER: &str = "org.freedesktop.UPower";
const SYSTEMD: &str = "org.freedesktop.systemd1";

fn write_policy(env: &Env, content: bool) {
    let policy = Policy {
        content,
        ..Policy::default_for(&env.home(), b"")
    };
    policy.save(&env.policy_file()).unwrap();
}

fn texts_file(env: &Env) -> PathBuf {
    env.db().with_file_name("content.sqlite")
}

/// A document that changed long ago.
fn document(env: &Env, name: &str, text: &str) {
    let path = env.t.file(&format!("home/{name}"));
    fs::write(&path, text).unwrap();
    set_mtime(&path, 1_600_000_000);
}

fn start(env: &Env, compositor: &Compositor, own_helpers: bool) -> (Daemon, Client) {
    let mut cmd = env.command();
    cmd.arg("daemon")
        .env("WAYLAND_DISPLAY", &compositor.path)
        .env("XDG_RUNTIME_DIR", env.t.dir("run"));
    if own_helpers {
        cmd.arg("--own-helpers");
    }
    let mut d = env.spawn_logged("content.log", &mut cmd);
    let c = env.client();
    wait("the daemon's bus name", 20, || {
        d.alive();
        c.has_owner(busenv::SERVICE)
    });
    c.wait_state("current");
    (d, c)
}

fn number(c: &Client, key: &str) -> u64 {
    c.status()[key].0.as_u64().unwrap()
}

fn content(c: &Client) -> String {
    c.status()["content"].0.as_str().unwrap().to_string()
}

fn wait_content(c: &Client, state: &str) {
    wait(&format!("content to be {state}"), 20, || content(c) == state);
}

/// Checks for a second and a half that no more than `texts` are read.
fn stays(c: &Client, texts: u64) {
    let until = Instant::now() + Duration::from_millis(1500);
    while Instant::now() < until {
        assert_eq!(number(c, "content_docs"), texts);
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn power_changed(on_battery: bool) -> Message {
    let mut changed = PropMap::new();
    changed.insert(
        "OnBattery".into(),
        Variant(Box::new(on_battery) as Box<dyn RefArg>),
    );
    Message::new_signal(
        "/org/freedesktop/UPower",
        "org.freedesktop.DBus.Properties",
        "PropertiesChanged",
    )
    .unwrap()
    .append3(UPOWER, changed, Vec::<String>::new())
}

/// The files with a text that has `word`, as the index itself has it: nothing shows them yet.
fn with_word(env: &Env, word: &str) -> i64 {
    let db = Connection::open_with_flags(texts_file(env), OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let sql = "SELECT count(*) FROM texts WHERE texts MATCH ?1";
    db.query_row(sql, [word], |r| r.get(0)).unwrap()
}

#[test]
fn it_is_off_and_keeps_nothing() {
    let Some(env) = Env::new() else { return };
    let (mut d, c) = env.running(&["a.txt"]);
    c.wait_state("current");
    assert_eq!(content(&c), "off");
    assert!(!c.status().contains_key("content_docs"));
    assert_eq!(c.policy()["content"].0.as_i64(), Some(0));
    assert_eq!(c.refused0("ReadContentNow"), format!("{ERR}.NotRunning"));
    assert!(!texts_file(&env).exists());
    assert!(
        fs::read_to_string(env.policy_file())
            .unwrap()
            .contains("\ncontent=false\n")
    );
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

/// On battery, with nobody asking for anything after the first walk: the texts are given to the new
/// names index's files, and then nothing but the daemon itself comes back to look at them.
#[test]
fn texts_are_checked_on_battery_after_the_names_were_made_again() {
    let Some(env) = Env::new() else { return };
    write_policy(&env, true);
    document(&env, "okapi.txt", "a wolverine");
    document(&env, "tapir.txt", "a narwhal");
    // Made beside another names index, whose ids aren't those of the daemon's.
    let other = env.t.dir("other").join("index.sqlite");
    let mut index = env.command();
    index.args(["index", "--content", "--db"]).arg(&other);
    let indexed = index.arg(env.home()).output().unwrap();
    assert!(indexed.status.success(), "{indexed:?}");
    let folder = env.db().parent().unwrap().to_path_buf();
    fs::create_dir_all(&folder).unwrap();
    fs::set_permissions(&folder, fs::Permissions::from_mode(0o700)).unwrap();
    fs::rename(other.with_file_name("content.sqlite"), texts_file(&env)).unwrap();
    assert_eq!((with_word(&env, "wolverine"), with_word(&env, "narwhal")), (1, 1));
    let home = env.t.path("home");
    fs::rename(home.join("okapi.txt"), home.join("passwords.txt")).unwrap();
    let compositor = Compositor::start(&env.t);
    let (mut d, _c) = start(&env, &compositor, true);
    wait("the text to go", 10, || with_word(&env, "wolverine") == 0);
    assert_eq!(with_word(&env, "narwhal"), 1);
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

#[test]
fn documents_are_read_only_on_ac_and_away_or_when_asked() {
    let Some(env) = Env::new() else { return };
    document(&env, "a.txt", "an armadillo");
    document(&env, "picture.png", "a capybara");
    write_policy(&env, true);
    let power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(true));
    let compositor = Compositor::start(&env.t);
    let (mut d, c) = start(&env, &compositor, true);
    compositor.wait_asks(1);
    wait_content(&c, "waiting");
    stays(&c, 0);
    // On battery, away: no. And asking doesn't help there.
    compositor.idled();
    c.control("ReadContentNow").unwrap();
    stays(&c, 0);
    // What was asked for runs once there is power, though the user is back.
    compositor.resumed();
    wait("the user to be back", 20, || number(&c, "idle") == 0);
    power.emit(power_changed(false));
    wait("a.txt's text", 20, || number(&c, "content_docs") == 1);
    wait_content(&c, "current");
    assert_eq!(
        (with_word(&env, "armadillo"), with_word(&env, "capybara")),
        (1, 0)
    );

    // Plugged in and in use: a new one waits until the user is away.
    document(&env, "b.txt", "a pangolin");
    c.wait_match("b.txt", "b.txt");
    stays(&c, 1);
    assert_eq!(content(&c), "waiting");
    // Names are looked through once a minute at most, but at once after a start.
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
    wait_name_free(&env.bus);
    power.set_answer(Answer::VariantBool(false));
    let (mut d, c) = start(&env, &compositor, true);
    compositor.wait_asks(2);
    wait("power", 20, || number(&c, "on_ac") == 1);
    stays(&c, 1);
    compositor.idled();
    wait("b.txt's text", 20, || number(&c, "content_docs") == 2);
    wait_content(&c, "current");
    compositor.resumed();

    // Made just now, and asked for at once.
    fs::write(env.home().join("c.txt"), "a narwhal").unwrap();
    let ctl = |args: &[&str]| {
        let o = common::output_with_timeout(env.command().arg("ctl").args(args));
        assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
        String::from_utf8(o.stdout).unwrap()
    };
    assert_eq!(ctl(&["content", "now"]), "");
    wait("c.txt's text", 20, || number(&c, "content_docs") == 3);
    wait_content(&c, "current");
    assert_eq!((with_word(&env, "pangolin"), with_word(&env, "narwhal")), (1, 1));
    assert_eq!(
        (number(&c, "content_pending"), number(&c, "content_failed")),
        (0, 0)
    );
    assert!(number(&c, "content_bytes") > 0);
    assert_eq!(number(&c, "content_max_bytes"), 1 << 30);
    let status = ctl(&["status"]);
    assert!(
        status.contains("\ncontent: current\ncontent_docs: 3\n"),
        "{status}"
    );
    assert!(ctl(&["policy"]).contains("\ncontent: true\n"));

    // One that changes loses its text, and the status says that it waits.
    fs::write(env.home().join("a.txt"), "an axolotl").unwrap();
    wait("a.txt to wait", 5, || {
        (number(&c, "content_docs"), number(&c, "content_pending")) == (2, 1)
    });
    assert_eq!(
        (content(&c).as_str(), with_word(&env, "armadillo")),
        ("waiting", 0)
    );
    c.control("ReadContentNow").unwrap();
    wait("a.txt's new text", 20, || number(&c, "content_docs") == 3);
    assert_eq!(with_word(&env, "axolotl"), 1);

    d.assert_private(
        &env,
        &["axolotl", "armadillo", "pangolin", "narwhal", "a.txt", "b.txt"],
    );
    assert!(
        d.logs().contains("read 1 documents, 0 skipped, 0 failed"),
        "{}",
        d.logs()
    );
    // Turned off, both indexes go.
    c.ok("SetEnabled", false);
    assert!(!env.db().exists() && !texts_file(&env).exists());
    assert_eq!(content(&c), "off");
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

#[test]
fn texts_left_from_before_go_when_it_is_off() {
    let Some(env) = Env::new() else { return };
    document(&env, "a.txt", "an armadillo");
    write_policy(&env, true);
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    let (mut d, c) = start(&env, &compositor, true);
    c.control("ReadContentNow").unwrap();
    wait("the text", 20, || number(&c, "content_docs") == 1);
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
    wait_name_free(&env.bus);
    assert!(texts_file(&env).exists());

    // It is still there after a restart, and nothing is read again.
    let (mut d, c) = start(&env, &compositor, true);
    wait("the text", 20, || number(&c, "content_docs") == 1);
    c.control("ReadContentNow").unwrap();
    wait_content(&c, "current");
    assert!(!d.logs().contains("documents"), "{}", d.logs());
    // A reset turns it off while the daemon runs.
    c.control("ResetPolicy").unwrap();
    wait("the texts to go", 20, || !texts_file(&env).exists());
    c.wait_match("a.txt", "a.txt");
    assert_eq!(content(&c), "off");
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
    wait_name_free(&env.bus);

    // One that somehow stayed is deleted at the start; somebody else's file isn't.
    let other = rusqlite::Connection::open(texts_file(&env)).unwrap();
    other.pragma_update(None, "application_id", 0x5653_4331).unwrap();
    other.execute_batch("CREATE TABLE t(x)").unwrap();
    drop(other);
    let (mut d, _) = start(&env, &compositor, true);
    wait("the leftover to go", 20, || !texts_file(&env).exists());
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
    wait_name_free(&env.bus);
    fs::write(texts_file(&env), "a letter").unwrap();
    let (mut d, c) = start(&env, &compositor, true);
    c.wait_match("a.txt", "a.txt");
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
    assert_eq!(fs::read(texts_file(&env)).unwrap(), b"a letter");
}

#[test]
fn search_by_name_goes_on_when_the_text_index_can_t_be_opened() {
    let Some(env) = Env::new() else { return };
    document(&env, "a.txt", "an armadillo");
    write_policy(&env, true);
    let folder = env.db().parent().unwrap().to_path_buf();
    fs::create_dir_all(&folder).unwrap();
    fs::set_permissions(&folder, std::os::unix::fs::PermissionsExt::from_mode(0o700)).unwrap();
    fs::write(texts_file(&env), "a letter").unwrap();
    let compositor = Compositor::start(&env.t);
    let (mut d, c) = start(&env, &compositor, true);
    wait_content(&c, "error");
    let why = c.status()["content_reason"].0.as_str().unwrap().to_string();
    assert!(why.contains("can't be opened"), "{why}");
    c.wait_match("a.txt", "a.txt");
    assert_eq!(fs::read(texts_file(&env)).unwrap(), b"a letter");
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

/// Without helpers of its own the daemon asks systemd for them, and goes on without.
#[test]
fn systemd_is_asked_to_listen_when_no_helper_answers() {
    let Some(env) = Env::new() else { return };
    document(&env, "a.txt", "an armadillo");
    write_policy(&env, true);
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let systemd = Stub::start(&env.bus.address, SYSTEMD, Answer::VariantBool(true));
    let compositor = Compositor::start(&env.t);
    let (mut d, c) = start(&env, &compositor, false);
    assert!(systemd.calls().is_empty(), "nothing is to be read yet");
    c.control("ReadContentNow").unwrap();
    let calls = systemd.wait_calls(1);
    calls[0].assert_method(
        "/org/freedesktop/systemd1",
        "org.freedesktop.systemd1.Manager",
        "StartUnit",
        "ss",
    );
    // After four tries, seven seconds.
    wait_content(&c, "error");
    let why = c.status()["content_reason"].0.as_str().unwrap().to_string();
    assert!(why.contains("helper"), "{why}");
    assert_eq!(
        (number(&c, "content_pending"), number(&c, "content_failed")),
        (1, 0)
    );
    c.wait_match("a.txt", "a.txt");
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

/// A text that can't be deleted any more, as its file changes: the daemon must live, find names
/// and read again. It ended each time before, and systemd started it for the same.
#[test]
fn damage_in_the_text_index_does_not_end_the_daemon() {
    let Some(env) = Env::new() else { return };
    document(&env, "a.txt", "an armadillo");
    document(&env, "b.txt", "a pangolin");
    write_policy(&env, true);
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    let (mut d, c) = start(&env, &compositor, true);
    c.control("ReadContentNow").unwrap();
    wait("the texts", 20, || number(&c, "content_docs") == 2);
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
    wait_name_free(&env.bus);
    let db = Connection::open(texts_file(&env)).unwrap();
    db.execute("UPDATE bodies SET text = CAST(x'ff' AS TEXT)", [])
        .unwrap();
    drop(db);

    let (mut d, c) = start(&env, &compositor, true);
    wait("the texts", 20, || number(&c, "content_docs") == 2);
    fs::write(env.home().join("a.txt"), "a capybara").unwrap();
    wait("the damage to be met", 20, || {
        d.logs().contains("vesper-search: the text index: ")
    });
    fs::write(env.home().join("new.txt"), "").unwrap();
    c.wait_match("new.txt", "new.txt");
    c.control("ReadContentNow").unwrap();
    wait("the texts again", 20, || number(&c, "content_docs") == 2);
    assert_eq!((with_word(&env, "capybara"), with_word(&env, "pangolin")), (1, 1));
    d.alive();
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}
