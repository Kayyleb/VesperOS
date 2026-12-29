//! bus_caller.rs
//!
//! Sandboxed apps (Flatpak, Snap) may search file names and narrow the search, but not widen it or
//! read the lists of folders. The control groups are files of the test's own (`--proc`): this
//! program is the caller, and its file says what it is.
//!
//! Author: Kayyleb
//! Created: 2026-12-27
//! License: GPL-3.0-or-later
#![cfg(target_os = "linux")]

mod busenv;
mod common;

use std::fs;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use busenv::{CONTROL_PATH, Client, Daemon, Env, SERVICE, error_name, wait};
use dbus::Message;
use vesper_search::policy::Policy;

const BUS: &str = "org.freedesktop.DBus";
const DENIED: &str = "org.freedesktop.DBus.Error.AccessDenied";
const APPS: &str = "0::/user.slice/user-1000.slice/user@1000.service/app.slice";

fn cgroup(env: &Env) -> PathBuf {
    env.t.path(&format!("proc/{}/cgroup", std::process::id()))
}

fn become_app(env: &Env) {
    let text = format!("{APPS}/app-flatpak-org.example.App-12.scope\n");
    fs::write(cgroup(env), text).unwrap();
}

fn become_program(env: &Env) {
    fs::write(cgroup(env), format!("{APPS}/app-org.kde.konsole-12.scope\n")).unwrap();
}

fn start(env: &Env) -> (Daemon, Client) {
    env.t.file("home/alpha.txt");
    env.t.dir("home/docs");
    fs::create_dir_all(cgroup(env).parent().unwrap()).unwrap();
    become_program(env);
    let mut cmd = env.command();
    cmd.arg("daemon").arg("--proc").arg(env.t.path("proc"));
    let mut d = env.spawn_logged("caller.log", &mut cmd);
    let c = env.client();
    wait("the daemon's bus name", 20, || {
        d.alive();
        c.has_owner(SERVICE)
    });
    c.wait_match("alpha", "alpha.txt");
    (d, c)
}

fn saved(env: &Env) -> Policy {
    Policy::load(&env.policy_file()).unwrap().unwrap()
}

fn text(env: &Env, name: &str) -> String {
    env.t.path(name).to_str().unwrap().to_string()
}

/// A control call that names no interface, in the bus's own form: the library always names one.
fn without_interface(member: &str, on: Option<bool>) -> Message {
    let mut fields = Vec::new();
    for (code, kind, text) in [(1, b'o', CONTROL_PATH), (3, b's', member), (6, b's', SERVICE)] {
        fields.resize(fields.len().next_multiple_of(8), 0);
        fields.extend([code, 1, kind, 0]);
        fields.extend((text.len() as u32).to_le_bytes());
        fields.extend(text.as_bytes());
        fields.push(0);
    }
    let mut body = Vec::new();
    if let Some(on) = on {
        fields.resize(fields.len().next_multiple_of(8), 0);
        fields.extend([8, 1, b'g', 0, 1, b'b', 0]);
        body.extend(u32::from(on).to_le_bytes());
    }
    // Little-endian, a call, no flags, version 1; the serial is any number not in use.
    let mut m = vec![b'l', 1, 0, 1];
    for n in [body.len() as u32, 1_000_000, fields.len() as u32] {
        m.extend(n.to_le_bytes());
    }
    m.extend(fields);
    m.resize(m.len().next_multiple_of(8), 0);
    m.extend(body);
    let m = Message::demarshal(&m).unwrap();
    assert!(m.interface().is_none() && m.read1::<bool>().ok() == on);
    m
}

#[test]
fn a_sandboxed_app_can_search_and_narrow_but_not_widen() {
    let Some(env) = Env::new() else { return };
    let (d, c) = start(&env);
    let (docs, other) = (text(&env, "home/docs"), text(&env, "other"));
    env.t.dir("other");
    c.ok("AddExclude", docs.as_str());
    let before = saved(&env);
    become_app(&env);

    for (member, arg) in [
        ("AddRoot", &other),
        ("RemoveExclude", &docs),
        ("RemoveContentExclude", &docs),
    ] {
        assert_eq!(c.refused(member, arg.as_str()), DENIED, "{member}");
    }
    for member in [
        "SetEnabled",
        "SetHidden",
        "SetRememberOpens",
        "SetContent",
        "SetContentSnippets",
    ] {
        assert_eq!(c.refused(member, true), DENIED, "{member}");
    }
    // Lower, texts would be lost; higher, more of them kept.
    for mb in [64u32, 4096] {
        assert_eq!(c.refused("SetContentMaxMb", mb), DENIED);
    }
    // Also fewer of them: the list is a whole one, and an app can't see what it replaces.
    for types in [vec!["text"], vec!["text", "office"]] {
        assert_eq!(c.refused("SetContentTypes", types), DENIED);
    }
    for member in ["ResetPolicy", "Policy", "UnwatchedFolders", "UnreadDocuments"] {
        assert_eq!(c.refused0(member), DENIED, "{member}");
    }
    // A call may leave out the interface.
    for (member, on) in [("Policy", None), ("ResetPolicy", None), ("SetHidden", Some(true))] {
        let call = without_interface(member, on);
        let answer = c
            .conn
            .channel()
            .send_with_reply_and_block(call, Duration::from_secs(20));
        assert_eq!(error_name(&answer.unwrap_err()), DENIED, "{member}");
    }
    // One that wants no reply gets none: the next message is the answer to the next call.
    c.send_control("SetHidden", |mut m| {
        m.set_no_reply(true);
        m.append1(true)
    });
    let next = c.send_control("Status", |m| m);
    assert_eq!(c.next_message().get_reply_serial(), Some(next));
    assert_eq!(saved(&env), before);

    assert_eq!(c.find("alpha").len(), 1);
    c.wait_state("current");
    c.ok("AddExclude", other.as_str());
    c.ok("AddContentExclude", other.as_str());
    c.ok("SetHidden", false);
    c.ok("SetContent", false);
    c.ok("SetContentSnippets", false);
    // It would only have what the user turned on read sooner.
    assert_eq!(
        c.refused0("ReadContentNow"),
        "org.vesper.Search1.Error.NotRunning"
    );
    c.ok("RemoveRoot", other.as_str());
    c.ok("SetEnabled", false);
    assert!(!saved(&env).enabled && saved(&env).excludes.len() == 2);
    assert!(!saved(&env).content_snippets);
    d.assert_private(&env, &["docs", "alpha"]);
}

#[test]
fn any_other_program_can_do_all_of_it() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = start(&env);
    let docs = text(&env, "home/docs");
    c.ok("AddExclude", docs.as_str());
    c.ok("RemoveExclude", docs.as_str());
    c.ok("SetHidden", true);
    c.ok("SetRememberOpens", true);
    assert_eq!(c.policy()["hidden"].0.as_i64(), Some(1));
    c.control("UnwatchedFolders").unwrap();
    c.control("ResetPolicy").unwrap();
    assert!(!saved(&env).hidden);
}

/// Nothing is known of a program that can't be looked at.
#[test]
fn a_program_that_cant_be_looked_at_counts_as_an_app() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = start(&env);
    fs::remove_file(cgroup(&env)).unwrap();
    assert_eq!(c.refused("SetHidden", true), DENIED);
    assert_eq!(c.find("alpha").len(), 1);
}

/// "On" waits until it is known who asks, "off" need not: it must not be done first.
#[test]
fn calls_are_done_in_the_order_they_were_made() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = start(&env);
    for (first, last) in [(true, false), (false, true), (true, false)] {
        let calls = [first, last].map(|on| c.send_control("SetHidden", |m| m.append1(on)));
        for serial in calls {
            assert_eq!(c.next_message().get_reply_serial(), Some(serial));
        }
        assert_eq!(saved(&env).hidden, last);
    }
}

/// A program can leave before anybody could ask who it was. What narrows is done all the same.
#[test]
fn a_caller_that_has_left_widens_nothing() {
    let Some(env) = Env::new() else { return };
    let (d, c) = start(&env);
    d.signal_only(libc::SIGSTOP);
    let gone = env.client();
    let docs = text(&env, "home/docs");
    gone.send_control("SetHidden", |m| m.append1(true));
    gone.send_control("AddExclude", |m| m.append1(docs.as_str()));
    gone.conn.channel().flush();
    let name = gone.conn.unique_name().to_string();
    drop(gone);
    wait("the caller to leave", 20, || !c.has_owner(&name));
    d.signal_only(libc::SIGCONT);
    wait("the exclusion", 20, || saved(&env).excludes.len() == 1);
    // After both, as calls are done in order.
    c.control("Policy").unwrap();
    assert!(!saved(&env).hidden);
}

/// The bus itself, stopped and going on.
fn bus(env: &Env, signal: i32) {
    // SAFETY: the pid belongs to the test's own child, not waited for yet.
    assert_eq!(
        unsafe { libc::kill(env.bus.child.id() as libc::pid_t, signal) },
        0
    );
}

/// Calls that have reached the daemon, which is stopped, as is the bus from then on.
fn call_and_stop(env: &Env, d: &Daemon, c: &Client, calls: &[bool]) -> Vec<u32> {
    d.signal_only(libc::SIGSTOP);
    let calls = calls
        .iter()
        .map(|&on| c.send_control("SetHidden", |m| m.append1(on)))
        .collect();
    // The bus answers this after it has passed them on.
    let ask = Message::call_with_args(BUS, "/", BUS, "GetId", ());
    let ask = c.conn.channel().send(ask).unwrap();
    assert_eq!(c.next_message().get_reply_serial(), Some(ask));
    bus(env, libc::SIGSTOP);
    calls
}

#[test]
fn a_call_is_refused_if_the_bus_does_not_say_who_calls() {
    let Some(env) = Env::new() else { return };
    let (d, c) = start(&env);
    let calls = call_and_stop(&env, &d, &c, &[true]);
    d.signal_only(libc::SIGCONT);
    std::thread::sleep(Duration::from_secs(4));
    bus(&env, libc::SIGCONT);
    let mut answer = c.next_message();
    assert_eq!(answer.get_reply_serial(), Some(calls[0]));
    let e = answer.as_result().unwrap_err();
    assert_eq!(error_name(&e), "org.vesper.Search1.Error.Failed");
    assert!(!saved(&env).hidden);
    c.ok("SetHidden", true);
}

/// The bus has answered long ago, but the daemon was held up (by a slow disk, say).
#[test]
fn a_call_is_not_refused_because_the_daemon_is_slow() {
    let Some(env) = Env::new() else { return };
    let (d, c) = start(&env);
    let mut monitor = env.monitor();
    let calls = call_and_stop(&env, &d, &c, &[true, false, true]);
    // It asks about the two that show more. That can only be seen when the bus goes on: if the
    // daemon hadn't got there yet, the bus is stopped once more and the daemon gets longer. Never
    // near the 2 s after which it gives up when nothing comes, as nothing does meanwhile.
    let asked = [100, 500, 1_000, 1_000, 1_000].into_iter().any(|time| {
        d.signal_only(libc::SIGCONT);
        std::thread::sleep(Duration::from_millis(time));
        d.signal_only(libc::SIGSTOP);
        bus(&env, libc::SIGCONT);
        let until = Instant::now() + Duration::from_secs(5);
        while Instant::now() < until {
            if monitor.calls("GetConnectionUnixProcessID") == 2 {
                return true;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        bus(&env, libc::SIGSTOP);
        false
    });
    assert!(asked, "the daemon didn't ask who calls");
    std::thread::sleep(Duration::from_millis(2500));
    d.signal_only(libc::SIGCONT);
    for serial in calls {
        let mut answer = c.next_message();
        assert_eq!(answer.get_reply_serial(), Some(serial));
        assert!(answer.as_result().is_ok());
    }
    assert!(saved(&env).hidden);
}

/// An app that guesses the number of the daemon's question can't answer it for the bus.
#[test]
fn only_the_bus_can_say_who_calls() {
    let Some(env) = Env::new() else { return };
    let (d, c) = start(&env);
    env.t.file("proc/1/cgroup");
    let program = fs::read(cgroup(&env)).unwrap();
    fs::write(env.t.path("proc/1/cgroup"), program).unwrap();
    become_app(&env);
    // The daemon numbers its messages one after the other.
    let last = c.control("Status").unwrap().get_serial().unwrap();
    d.signal_only(libc::SIGSTOP);
    let call = c.send_control("SetHidden", |m| m.append1(true));
    for serial in last + 1..last + 200 {
        let mut question = Message::call_with_args(SERVICE, "/", BUS, "Any", ());
        question.set_serial(serial);
        let mut answer = Message::new_method_return(&question).unwrap().append1(1u32);
        answer.set_destination(Some(SERVICE.into()));
        c.conn.channel().send(answer).unwrap();
    }
    c.conn.channel().flush();
    let ask = Message::call_with_args(BUS, "/", BUS, "GetId", ());
    let ask = c.conn.channel().send(ask).unwrap();
    while c.next_message().get_reply_serial() != Some(ask) {}
    d.signal_only(libc::SIGCONT);
    loop {
        let mut m = c.next_message();
        if m.get_reply_serial() == Some(call) {
            assert_eq!(error_name(&m.as_result().unwrap_err()), DENIED);
            break;
        }
    }
    assert!(!saved(&env).hidden);
}

/// While calls of this size wait, the daemon's end of the bus takes in nothing, so no answer either.
#[test]
fn a_huge_call_does_not_stop_the_daemon() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = start(&env);
    let huge = "/x".repeat(33 << 20);
    let call = c.send_control("AddRoot", |m| m.append1(huge.as_str()));
    c.conn.channel().flush();
    let other = env.client();
    other.wait_state("current");
    let mut answer = c.next_message();
    assert_eq!(answer.get_reply_serial(), Some(call));
    let e = answer.as_result().unwrap_err();
    assert_eq!(error_name(&e), "org.vesper.Search1.Error.Failed");
    assert_eq!(saved(&env).roots.len(), 1);
}
