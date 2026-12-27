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

use busenv::{Client, Daemon, Env, SERVICE, wait};
use vesper_search::policy::Policy;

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

#[test]
fn a_sandboxed_app_can_search_and_narrow_but_not_widen() {
    let Some(env) = Env::new() else { return };
    let (d, c) = start(&env);
    let (docs, other) = (text(&env, "home/docs"), text(&env, "other"));
    env.t.dir("other");
    c.ok("AddExclude", docs.as_str());
    let before = saved(&env);
    become_app(&env);

    for (member, arg) in [("AddRoot", &other), ("RemoveExclude", &docs)] {
        assert_eq!(c.refused(member, arg.as_str()), DENIED, "{member}");
    }
    for member in ["SetEnabled", "SetHidden", "SetRememberOpens"] {
        assert_eq!(c.refused(member, true), DENIED, "{member}");
    }
    for member in ["ResetPolicy", "Policy", "UnwatchedFolders"] {
        assert_eq!(c.refused0(member), DENIED, "{member}");
    }
    assert_eq!(saved(&env), before);

    assert_eq!(c.find("alpha").len(), 1);
    assert_eq!(c.state(), "current");
    c.ok("AddExclude", other.as_str());
    c.ok("SetHidden", false);
    c.ok("RemoveRoot", other.as_str());
    c.ok("SetEnabled", false);
    assert!(!saved(&env).enabled && saved(&env).excludes.len() == 2);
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
    drop(gone);
    d.signal_only(libc::SIGCONT);
    wait("the exclusion", 20, || saved(&env).excludes.len() == 1);
    // After both, as calls are done in order.
    c.control("Policy").unwrap();
    assert!(!saved(&env).hidden);
}
