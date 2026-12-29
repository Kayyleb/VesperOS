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
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use busenv::{Answer, Client, Compositor, Daemon, ERR, Env, Stub, exited_cleanly, wait, wait_name_free};
use common::set_mtime;
use dbus::Message;
use dbus::arg::{PropMap, RefArg, Variant};
use rusqlite::{Connection, OpenFlags};
use vesper_search::extract::Group;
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

/// The files with a text that has `word`, as the index itself has it.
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
    assert_eq!(c.refused0("UnreadDocuments"), format!("{ERR}.NotRunning"));
    assert!(!texts_file(&env).exists());
    assert!(
        fs::read_to_string(env.policy_file())
            .unwrap()
            .contains("\ncontent=false\n")
    );
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

/// Those that have no text are listed by `ctl`, but not the one with a key in it.
#[test]
fn files_that_can_t_be_found_by_their_text_are_listed() {
    let Some(env) = Env::new() else { return };
    write_policy(&env, true);
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    document(&env, "a.txt", "an armadillo");
    document(&env, "key.txt", &format!("glpat{}", "-MADEUPMADEUP1234MADE"));
    let locked: Vec<u8> = "EncryptedPackage"
        .encode_utf16()
        .flat_map(u16::to_le_bytes)
        .collect();
    document(&env, "locked.docx", "");
    fs::write(
        env.t.path("home/locked.docx"),
        [&[0xD0, 0xCF, 0x11, 0xE0][..], &locked].concat(),
    )
    .unwrap();
    set_mtime(&env.t.path("home/locked.docx"), 1_600_000_000);
    for name in ["big.txt", "album/large.txt"] {
        document(&env, name, "");
        let path = env.t.path("home").join(name);
        let file = fs::File::create(&path).unwrap();
        file.set_len(Group::Text.max_file() + 1).unwrap();
        set_mtime(&path, 1_600_000_000);
    }
    let (mut d, c) = start(&env, &compositor, true);
    c.control("ReadContentNow").unwrap();
    wait_content(&c, "current");
    assert_eq!(
        (
            number(&c, "content_docs"),
            number(&c, "content_unread"),
            number(&c, "content_failed")
        ),
        (1, 3, 0),
        "any app may ask for these: the file that isn't named is in none of them"
    );
    let ctl = |args: &[&str]| {
        let o = common::output_with_timeout(env.command().arg("ctl").args(args));
        assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
        String::from_utf8(o.stdout).unwrap()
    };
    let said = ctl(&["content", "unread"]);
    let mut lines: Vec<&str> = said.lines().collect();
    lines.sort();
    let path = |name: &str| env.home().join(name).display().to_string();
    assert_eq!(lines.len(), 4, "{said}");
    assert_eq!(lines[0], format!("has a password: {}", path("locked.docx")));
    assert_eq!(lines[1], format!("is too big: {}", path("album/large.txt")));
    assert_eq!(lines[2], format!("is too big: {}", path("big.txt")));
    assert!(lines[3].starts_with("not named: 1 ("), "{said}");
    assert!(!said.contains("key.txt"));
    assert!(ctl(&["status"]).contains("\ncontent_unread: 3\n"));

    // A folder that says from now on that nothing in it is to be read, before the index is without it.
    fs::write(env.t.path("home/album/.gpg-id"), "").unwrap();
    assert!(!ctl(&["content", "unread"]).contains("album"));

    // Kept out by the user from now on: also while the index has them still, as here, where each
    // question is there before the change is done.
    for (change, file, left) in [
        ("AddContentExclude", "big.txt", vec!["locked.docx"]),
        ("AddExclude", "locked.docx", vec![]),
    ] {
        let changed = c.send_control(change, |m| m.append1(path(file)));
        let asked = c.send_control("UnreadDocuments", |m| m);
        c.replies([changed, asked], |serial, msg| {
            if serial == asked {
                let map: PropMap = msg.read1().unwrap();
                let paths = map["paths"].0.as_iter().unwrap();
                let paths: Vec<_> = paths.map(|p| p.as_str().unwrap().to_string()).collect();
                assert_eq!(
                    paths,
                    left.iter().map(|f| path(f)).collect::<Vec<_>>(),
                    "{change}"
                );
            }
        });
    }
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
    d.assert_private(&env, &["locked", "big", "key", "album", "large"]);
}

/// Office files, each read by a helper of its own, beside a text file; and what isn't one.
#[test]
fn office_files_are_found_by_their_text() {
    let Some(env) = Env::new() else { return };
    write_policy(&env, true);
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    let office = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/office");
    for name in ["letter.odt", "letter.docx", "table.xlsx", "slides.pptx"] {
        document(&env, name, "");
        fs::copy(office.join(name), env.t.path("home").join(name)).unwrap();
        set_mtime(&env.t.path("home").join(name), 1_600_000_000);
    }
    document(&env, "a.txt", "an armadillo");
    document(&env, "broken.docx", "an armadillo that isn't in a document");
    let (mut d, c) = start(&env, &compositor, true);
    c.control("ReadContentNow").unwrap();
    wait("the texts", 30, || number(&c, "content_docs") == 5);
    for (word, files) in [("armadillo", 3), ("okapi", 2), ("wombat", 1), ("kakapo", 1)] {
        assert_eq!(with_word(&env, word), files, "{word}");
    }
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
    assert!(ctl(&["policy"]).contains("\ncontent: true\ncontent_max_mb: 1024\n"));

    // Another limit holds at once, and is in the file.
    assert_eq!(ctl(&["content", "limit", "200"]), "");
    assert_eq!(number(&c, "content_max_bytes"), 200 << 20);
    assert!(ctl(&["policy"]).contains("\ncontent_max_mb: 200\n"));
    c.ok("SetContentMaxMb", 300u32);
    let saved = fs::read_to_string(env.policy_file()).unwrap();
    assert!(saved.contains("\ncontent_max_mb=300\n"), "{saved}");
    for bad in [0u32, 63, 65_537] {
        assert_eq!(
            c.refused("SetContentMaxMb", bad),
            "org.vesper.Search1.Error.OutOfRange"
        );
    }
    assert_eq!(
        (number(&c, "content_max_bytes"), number(&c, "content_docs")),
        (300 << 20, 3)
    );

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

/// The files of the text index that are there.
fn left(env: &Env) -> Vec<String> {
    fs::read_dir(env.db().parent().unwrap())
        .unwrap()
        .map(|e| e.unwrap().file_name().into_string().unwrap())
        .filter(|name| name.starts_with("content.sqlite"))
        .collect()
}

fn run(env: &Env, args: &[&str]) -> String {
    let o = common::output_with_timeout(env.command().args(args));
    assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
    String::from_utf8(o.stdout).unwrap()
}

fn is_on(env: &Env) -> bool {
    Policy::load(&env.policy_file()).unwrap().unwrap().content
}

#[test]
fn a_folder_can_be_left_out_and_taken_in_again() {
    let Some(env) = Env::new() else { return };
    document(&env, "a.txt", "an armadillo");
    document(&env, "diary/b.txt", "a pangolin");
    write_policy(&env, true);
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    let (_d, c) = start(&env, &compositor, true);
    wait("power", 20, || number(&c, "on_ac") == 1);
    c.control("ReadContentNow").unwrap();
    wait("both texts", 20, || number(&c, "content_docs") == 2);
    assert!(run(&env, &["query", "pangolin"]).contains("diary/b.txt"));

    let diary = env.home().join("diary");
    let diary = diary.to_str().unwrap();
    run(&env, &["ctl", "content", "exclude", diary]);
    wait("the text to go", 20, || with_word(&env, "pangolin") == 0);
    // Counted once a second at most.
    wait("the status to say so", 5, || number(&c, "content_docs") == 1);
    assert!(!run(&env, &["query", "pangolin"]).contains("b.txt"));
    // By name as before, in the launcher too.
    assert!(run(&env, &["query", "b.txt"]).contains("diary/b.txt"));
    c.wait_match("b.txt", "b.txt");
    let policy = run(&env, &["ctl", "policy"]);
    assert!(
        policy.ends_with(&format!("\ncontent_exclude: {diary}\n")),
        "{policy}"
    );
    // Asked for, it still isn't read.
    c.control("ReadContentNow").unwrap();
    stays(&c, 1);

    run(&env, &["ctl", "content", "include", diary]);
    c.control("ReadContentNow").unwrap();
    wait("the text to come back", 20, || with_word(&env, "pangolin") == 1);
    assert!(!run(&env, &["ctl", "policy"]).contains("content_exclude"));
}

/// Neither in the launcher nor by command, and the file is found all the same.
#[test]
fn the_text_around_a_match_can_be_hidden() {
    let Some(env) = Env::new() else { return };
    document(&env, "a.txt", "There is an armadillo here.");
    write_policy(&env, true);
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    let (mut d, c) = start(&env, &compositor, true);
    wait("power", 20, || number(&c, "on_ac") == 1);
    c.control("ReadContentNow").unwrap();
    wait("the text", 20, || number(&c, "content_docs") == 1);
    let subtext = || c.find("armadillo").first().map(|i| i.subtext.clone());
    let with_text = || subtext().is_some_and(|s| s.contains("There is an armadillo here."));
    wait("the text around the match", 20, with_text);
    assert_eq!(c.policy()["content_snippets"].0.as_i64(), Some(1));

    run(&env, &["ctl", "content", "snippets", "off"]);
    // Each time, not only until the text would have been there.
    c.wait_match("armadillo", "a.txt");
    for _ in 0..20 {
        assert!(subtext().is_none_or(|s| s == "~"));
    }
    assert_eq!(c.policy()["content_snippets"].0.as_i64(), Some(0));
    assert!(run(&env, &["ctl", "policy"]).contains("\ncontent_snippets: false\n"));
    let found = run(&env, &["query", "armadillo"]);
    assert!(
        found.ends_with("/a.txt\n") && !found.contains("There is"),
        "{found}"
    );
    // Nothing is read again for it.
    assert_eq!(number(&c, "content_docs"), 1);

    c.ok("SetContentSnippets", true);
    wait("the text around the match", 20, with_text);
    assert!(run(&env, &["query", "armadillo"]).contains("There is an armadillo here."));
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

/// By command and over the bus, and an unknown type changes nothing.
#[test]
fn the_types_of_documents_are_chosen_while_the_daemon_runs() {
    let Some(env) = Env::new() else { return };
    let office = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/office/letter.odt");
    document(&env, "letter.odt", "");
    fs::copy(office, env.t.path("home/letter.odt")).unwrap();
    set_mtime(&env.t.path("home/letter.odt"), 1_600_000_000);
    document(&env, "a.txt", "a pangolin");
    write_policy(&env, true);
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    let (mut d, c) = start(&env, &compositor, true);
    wait("power", 20, || number(&c, "on_ac") == 1);
    c.control("ReadContentNow").unwrap();
    wait("both texts", 30, || number(&c, "content_docs") == 2);
    let types = |c: &Client| -> Vec<String> {
        let policy = c.policy();
        let names = policy["content_types"].0.as_iter().unwrap();
        names.map(|name| name.as_str().unwrap().to_string()).collect()
    };
    assert_eq!(types(&c), ["text", "office", "ebook", "html", "pdf"]);

    // At once in the launcher: while somebody else writes to the index, the daemon can't have deleted
    // the text yet.
    let db = Connection::open(texts_file(&env)).unwrap();
    db.execute_batch("BEGIN IMMEDIATE").unwrap();
    run(&env, &["ctl", "content", "types", "text"]);
    let found = c.names("okapi");
    let still_there = with_word(&env, "okapi");
    db.execute_batch("ROLLBACK").unwrap();
    assert_eq!((found, still_there), (Vec::new(), 1));
    // And then in the index too.
    wait("the text to go", 20, || with_word(&env, "okapi") == 0);
    assert_eq!(with_word(&env, "pangolin"), 1);
    assert_eq!(types(&c), ["text"]);
    assert!(run(&env, &["ctl", "policy"]).contains("\ncontent_types: text\n"));
    c.wait_match("letter.odt", "letter.odt");
    // Counted once a second at most.
    wait("the status to say so", 5, || number(&c, "content_docs") == 1);
    c.control("ReadContentNow").unwrap();
    stays(&c, 1);
    for bad in [vec!["mail"], vec!["office", "mail"], vec![]] {
        assert_eq!(
            c.refused("SetContentTypes", bad),
            "org.vesper.Search1.Error.UnknownType"
        );
    }
    assert_eq!(types(&c), ["text"]);

    c.ok("SetContentTypes", vec!["pdf", "html", "office", "ebook", "text"]);
    c.control("ReadContentNow").unwrap();
    wait("the text to come back", 30, || with_word(&env, "okapi") == 1);
    let saved = fs::read_to_string(env.policy_file()).unwrap();
    assert!(!saved.contains("content_types"), "{saved}");

    // The query looks at the policy itself: no daemon has come to deleting the text yet.
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
    assert!(run(&env, &["query", "okapi"]).contains("letter.odt"));
    run(&env, &["ctl", "content", "types", "text"]);
    assert_eq!(with_word(&env, "okapi"), 1);
    assert!(!run(&env, &["query", "okapi"]).contains("letter.odt"));
    assert!(run(&env, &["query", "pangolin"]).contains("a.txt"));
}

/// The query looks at the policy itself: the daemon may not have come to deleting the text yet.
#[test]
fn a_query_shows_no_text_from_a_folder_that_was_just_left_out() {
    let Some(env) = Env::new() else { return };
    document(&env, "diary/b.txt", "a pangolin");
    write_policy(&env, true);
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    let (mut d, c) = start(&env, &compositor, true);
    wait("power", 20, || number(&c, "on_ac") == 1);
    c.control("ReadContentNow").unwrap();
    wait("the text", 20, || number(&c, "content_docs") == 1);
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
    assert!(run(&env, &["query", "pangolin"]).contains("b.txt"));
    let diary = env.home().join("diary");
    run(&env, &["ctl", "content", "exclude", diary.to_str().unwrap()]);
    assert_eq!(with_word(&env, "pangolin"), 1);
    assert!(!run(&env, &["query", "pangolin"]).contains("b.txt"));
}

#[test]
fn it_is_turned_on_and_off_while_the_daemon_runs() {
    let Some(env) = Env::new() else { return };
    document(&env, "a.txt", "an armadillo");
    write_policy(&env, false);
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    let (mut d, c) = start(&env, &compositor, true);
    for _ in 0..2 {
        assert_eq!(run(&env, &["ctl", "content", "on"]), "");
        assert!(is_on(&env));
        assert_eq!(c.policy()["content"].0.as_i64(), Some(1));
        wait_content(&c, "waiting");
        assert_eq!(run(&env, &["query", "armadillo"]), "");
        assert_eq!(run(&env, &["ctl", "content", "now"]), "");
        wait_content(&c, "current");
        let found = run(&env, &["query", "armadillo"]);
        let path = env.home().join("a.txt");
        assert_eq!(found, format!("{}\n    an armadillo\n", path.display()));

        // Gone when the reply is there, and it stays away.
        assert_eq!(run(&env, &["ctl", "content", "off"]), "");
        assert_eq!(left(&env), Vec::<String>::new());
        assert!(!is_on(&env));
        assert_eq!(content(&c), "off");
        assert!(!c.status().contains_key("content_docs"));
        assert_eq!(run(&env, &["query", "armadillo"]), "");
        assert_eq!(c.refused0("ReadContentNow"), format!("{ERR}.NotRunning"));
    }
    c.wait_match("a.txt", "a.txt");
    c.ok("SetContent", false);
    d.assert_private(&env, &["armadillo", "a.txt"]);
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

#[test]
fn turning_it_off_ends_reading() {
    let Some(env) = Env::new() else { return };
    // Enough that they aren't all read before the test looks.
    for n in 0..400 {
        document(&env, &format!("{n}.txt"), &"an armadillo ".repeat(20_000));
    }
    write_policy(&env, true);
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    let (mut d, c) = start(&env, &compositor, true);
    c.control("ReadContentNow").unwrap();
    wait("some texts", 20, || number(&c, "content_docs") > 2);
    assert_eq!(content(&c), "reading");
    c.ok("SetContent", false);
    assert_eq!(left(&env), Vec::<String>::new());
    // Nor does the answer about the file that was being read bring it back.
    std::thread::sleep(Duration::from_millis(700));
    assert_eq!(left(&env), Vec::<String>::new());
    assert_eq!(content(&c), "off");

    // Changed one's mind, all at once: done in that order. (On is answered at once, off when the
    // text is gone, so not in that order.)
    for last in [true, false] {
        let mut calls = [!last, last, !last, last]
            .map(|on| c.send_control("SetContent", |m| m.append1(on)))
            .to_vec();
        while !calls.is_empty() {
            let mut answer = c.next_message();
            assert!(answer.as_result().is_ok());
            let serial = answer.get_reply_serial();
            calls.retain(|call| Some(*call) != serial);
        }
        assert_eq!(is_on(&env), last);
        if last {
            c.control("ReadContentNow").unwrap();
            wait("some texts", 20, || number(&c, "content_docs") > 2);
        } else {
            assert_eq!(left(&env), Vec::<String>::new());
            std::thread::sleep(Duration::from_millis(700));
            assert_eq!(left(&env), Vec::<String>::new());
        }
    }
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

#[test]
fn text_that_can_t_be_deleted_is_said_and_can_be_tried_again() {
    let Some(env) = Env::new() else { return };
    document(&env, "a.txt", "an armadillo");
    write_policy(&env, true);
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    let (mut d, c) = start(&env, &compositor, true);
    c.control("ReadContentNow").unwrap();
    wait("the text", 20, || number(&c, "content_docs") == 1);
    // Not SQLite's, so nothing is deleted.
    let journal = texts_file(&env).with_file_name("content.sqlite-journal");
    fs::write(&journal, "a letter").unwrap();
    for _ in 0..2 {
        assert_eq!(c.refused("SetContent", false), format!("{ERR}.Failed"));
        assert!(!is_on(&env) && texts_file(&env).exists());
        assert_eq!(content(&c), "error");
        let why = c.status()["content_reason"].0.as_str().unwrap().to_string();
        assert!(why.contains("can't be deleted"), "{why}");
        // It isn't shown any more.
        assert_eq!(run(&env, &["query", "armadillo"]), "");
    }
    // Another change of the policy isn't held up by it.
    c.ok("SetHidden", true);
    wait_content(&c, "error");
    c.wait_match("a.txt", "a.txt");
    // Nor is turning everything off, which says it as well, and so does the status after it.
    assert_eq!(c.refused("SetEnabled", false), format!("{ERR}.Failed"));
    assert_eq!(content(&c), "error");
    assert_eq!(c.refused("SetContent", false), format!("{ERR}.Failed"));
    assert_eq!(content(&c), "error");
    c.ok("SetEnabled", true);
    c.wait_state("current");
    wait_content(&c, "error");
    fs::remove_file(&journal).unwrap();
    // Any change tries it again.
    c.ok("SetHidden", false);
    wait("the text to go", 20, || left(&env).is_empty());
    wait_content(&c, "off");
    c.ok("SetContent", false);
    assert_eq!((left(&env), content(&c).as_str()), (Vec::new(), "off"));
    assert!(!c.status().contains_key("content_reason"));
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

/// Another program (`vesper-search index`) has the index: the call doesn't wait until it is done.
#[test]
fn text_goes_later_if_the_index_is_in_use() {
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

    let lock = vesper_search::store::lock_writer(&env.db()).unwrap();
    let mut d = env.daemon("busy.log");
    c.wait_state("busy");
    let asked = Instant::now();
    assert_eq!(c.refused("SetContent", false), format!("{ERR}.Failed"));
    assert!(asked.elapsed() < Duration::from_secs(15));
    assert_eq!((is_on(&env), content(&c).as_str()), (false, "error"));
    assert!(texts_file(&env).exists());
    drop(lock);
    wait("the text to go", 20, || left(&env).is_empty());
    wait_content(&c, "off");
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

/// Off and on again while another program has the index: the delete comes when it is on already.
#[test]
fn on_again_before_the_text_was_deleted_reads_it_anew() {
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
    let lock = vesper_search::store::lock_writer(&env.db()).unwrap();
    let mut cmd = env.command();
    let mut d = env.spawn_logged("again.log", cmd.args(["daemon", "--own-helpers"]));
    let c = env.client();
    wait("the daemon's bus name", 20, || c.has_owner(busenv::SERVICE));
    c.wait_state("busy");
    let off = c.send_control("SetContent", |m| m.append1(false));
    let on = c.send_control("SetContent", |m| m.append1(true));
    assert_eq!(c.next_message().get_reply_serial(), Some(on));
    drop(lock);
    let gone = c.next_message();
    assert_eq!(
        (gone.get_reply_serial(), gone.msg_type()),
        (Some(off), dbus::message::MessageType::MethodReturn)
    );
    c.wait_state("current");
    // The old text isn't there any more: nothing is, until it is read.
    assert_eq!(number(&c, "content_docs"), 0);
    c.control("ReadContentNow").unwrap();
    wait("the text", 20, || number(&c, "content_docs") == 1);
    assert!(is_on(&env));
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

/// What keeps the names from being deleted doesn't keep the text.
#[test]
fn turning_everything_off_deletes_the_text_even_if_the_names_have_to_stay() {
    let Some(env) = Env::new() else { return };
    document(&env, "a.txt", "an armadillo");
    write_policy(&env, true);
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    let (mut d, c) = start(&env, &compositor, true);
    c.control("ReadContentNow").unwrap();
    wait("the text", 20, || number(&c, "content_docs") == 1);
    fs::write(env.db().with_file_name("index.sqlite-journal"), "a letter").unwrap();
    assert_eq!(c.refused("SetEnabled", false), format!("{ERR}.Failed"));
    assert!(env.db().exists());
    assert_eq!((left(&env), content(&c).as_str()), (Vec::new(), "off"));
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

#[test]
fn it_can_be_turned_on_and_off_while_file_search_is_off() {
    let Some(env) = Env::new() else { return };
    let (mut d, c) = env.running(&["a.txt"]);
    c.ok("SetEnabled", false);
    c.ok("SetContent", true);
    assert!(is_on(&env));
    assert_eq!(content(&c), "off");
    fs::write(
        texts_file(&env).with_file_name("content.sqlite-wal"),
        common::sqlite_side_contents("-wal"),
    )
    .unwrap();
    c.ok("SetContent", false);
    assert_eq!((is_on(&env), left(&env)), (false, Vec::new()));
    // Something in the way: said at the first try already.
    c.ok("SetContent", true);
    let db = rusqlite::Connection::open(texts_file(&env)).unwrap();
    db.pragma_update(None, "application_id", vesper_search::content::APPLICATION_ID)
        .unwrap();
    db.execute_batch("CREATE TABLE t(x)").unwrap();
    drop(db);
    let journal = texts_file(&env).with_file_name("content.sqlite-journal");
    fs::write(&journal, "a letter").unwrap();
    assert_eq!(c.refused("SetContent", false), format!("{ERR}.Failed"));
    assert_eq!((is_on(&env), content(&c).as_str()), (false, "error"));
    // It ends when it has nothing to do. The next one says so too.
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
    wait_name_free(&env.bus);
    let mut d = env.daemon("again.log");
    wait("the daemon's bus name", 20, || c.has_owner(busenv::SERVICE));
    assert_eq!(content(&c), "error");
    fs::remove_file(&journal).unwrap();
    c.ok("SetContent", false);
    assert_eq!(content(&c), "off");
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

/// `ctl` finds the policy locked by a daemon that takes its bus name only a moment later.
#[test]
fn ctl_asks_again_when_the_daemon_has_just_started() {
    let Some(env) = Env::new() else { return };
    env.t.dir("home");
    let _lock = vesper_search::policy::lock(&env.policy_file(), Duration::ZERO)
        .unwrap()
        .unwrap();
    std::thread::scope(|s| {
        let mut monitor = env.monitor();
        let done = s.spawn(|| run(&env, &["ctl", "content", "off"]));
        // It asks a daemon that isn't there, which the bus says at once.
        wait("ctl to ask", 20, || monitor.calls("SetContent") > 0);
        let daemon = Stub::start(&env.bus.address, busenv::SERVICE, Answer::Nothing);
        assert_eq!(done.join().unwrap(), "");
        assert_eq!(daemon.wait_calls(1).len(), 1);
    });
}

/// The words of deleted texts that are left as page keys: weekly, plugged in and away with
/// nothing to read, or at once if a folder isn't to be searched any more.
#[test]
fn the_text_index_is_cleaned_when_away_or_at_once_for_a_skipped_folder() {
    let Some(env) = Env::new() else { return };
    env.t.dir("home/private");
    // Enough words for a clean-up of many steps.
    let mut n = 1u64;
    let mut words = String::new();
    while words.len() < 900_000 {
        n = n
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        words.push_str(&format!("{:x} ", n >> 24));
    }
    document(&env, "long.txt", &words);
    document(&env, "a.txt", "an armadillo");
    document(&env, "b.txt", "a pangolin");
    document(&env, "private/c.txt", "a narwhal");
    write_policy(&env, true);
    let power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    let (mut d, c) = start(&env, &compositor, true);
    c.control("ReadContentNow").unwrap();
    wait("the texts", 20, || number(&c, "content_docs") == 4);
    let cleaned = || d.logs().matches("cleaned the text index").count();
    fs::remove_file(env.home().join("a.txt")).unwrap();
    wait("its text to go", 20, || number(&c, "content_docs") == 3);
    stays(&c, 3);
    assert_eq!(cleaned(), 0, "in use");
    compositor.idled();
    wait("the clean-up", 20, || cleaned() == 1);
    // Another delete has to wait for its week.
    fs::remove_file(env.home().join("b.txt")).unwrap();
    wait("its text to go", 20, || number(&c, "content_docs") == 2);
    stays(&c, 2);
    assert_eq!(cleaned(), 1);

    power.emit(power_changed(true));
    wait("battery", 20, || number(&c, "on_ac") == 0);
    c.ok("AddExclude", env.home().join("private").to_str().unwrap());
    wait("the clean-up at once", 20, || cleaned() == 2);
    assert_eq!(number(&c, "content_docs"), 1);
    d.assert_private(&env, &["a.txt", "armadillo", "private"]);
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}

/// In the launcher: by what the documents say, as long as that is on and the folder isn't left out.
#[test]
fn the_launcher_finds_documents_by_their_text() {
    let Some(env) = Env::new() else { return };
    document(&env, "a.txt", "There is an armadillo here.");
    document(&env, "diary/b.txt", "a pangolin");
    write_policy(&env, true);
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    let (mut d, c) = start(&env, &compositor, true);
    wait("power", 20, || number(&c, "on_ac") == 1);
    c.control("ReadContentNow").unwrap();
    wait("both texts", 20, || number(&c, "content_docs") == 2);
    wait("the text around the match", 20, || {
        let found = c.find("armadillo");
        assert!(found.len() <= 1);
        found.first().is_some_and(|i| i.subtext != "~")
    });
    let item = c.find("armadillo").remove(0);
    assert_eq!(item.text, "a.txt");
    assert_eq!(item.category_relevance, 30);
    assert!(item.relevance < 0.56);
    c.wait_match("pangolin", "b.txt");

    // Left out: not even while its text is still there.
    c.ok("AddContentExclude", env.home().join("diary").to_str().unwrap());
    assert_eq!(c.names("pangolin"), [""; 0]);

    let holds = |what: &str| {
        let fds = fs::read_dir(format!("/proc/{}/fd", d.child.id())).unwrap();
        fds.flatten()
            .filter_map(|fd| fs::read_link(fd.path()).ok())
            .any(|file| file.to_string_lossy().contains(what))
    };
    assert!(holds("content.sqlite"));
    // Off: deleted, and nobody holds the deleted file.
    c.ok("SetContent", false);
    assert!(!holds("content.sqlite"));
    assert!(!texts_file(&env).exists());
    assert_eq!(c.names("armadillo"), [""; 0]);
    c.wait_match("a.txt", "a.txt");
    assert!(!holds("content.sqlite"));
    d.assert_private(&env, &["armadillo", "pangolin"]);
    assert!(exited_cleanly(d.signal(libc::SIGTERM)));
}
