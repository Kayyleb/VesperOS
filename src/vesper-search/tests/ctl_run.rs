//! ctl_run.rs
//!
//! In-process offline ctl and the command on a private bus. Keep them in a
//! single test: the offline case changes this process's session bus address.
//!
//! Author: Kayyleb
//! Created: 2026-12-15
//! License: GPL-3.0-or-later

#[cfg(target_os = "linux")]
mod busenv;
mod common;

use common::TempDir;
use std::ffi::OsString;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use vesper_search::ctl::{self, Error, Places};
use vesper_search::policy::Policy;

fn run(p: &Places, words: &[&str]) -> Result<String, Error> {
    let args: Vec<OsString> = words.iter().map(OsString::from).collect();
    let mut out = Vec::new();
    ctl::run(ctl::parse(&args)?, p, &mut out)?;
    Ok(String::from_utf8(out).unwrap())
}

#[test]
fn ctl_run_offline_and_on_the_private_bus() {
    run_edits_the_files_when_no_daemon_is_on_the_bus();
    #[cfg(target_os = "linux")]
    online_opens_and_forget_use_the_running_daemon();
}

fn run_edits_the_files_when_no_daemon_is_on_the_bus() {
    let t = TempDir::new();
    // SAFETY: the only test of this binary, so no other thread reads the environment.
    unsafe {
        std::env::set_var(
            "DBUS_SESSION_BUS_ADDRESS",
            format!("unix:path={}", t.path("no-such-bus").display()),
        )
    };
    let p = Places {
        db: t.path("state/vesper/search/index.sqlite"),
        policy: t.path("config/vesper/search.conf"),
        home: t.dir("home"),
    };
    assert_eq!(
        run(&p, &["policy"]).unwrap(),
        format!(
            "enabled: true\nhidden: false\nremember_opens: false\ncontent: false\ncontent_max_mb: 1024\ncontent_types: text,office,ebook,html,pdf\ncontent_snippets: true\nroot: {}\n",
            p.home.display()
        )
    );
    let note = run(&p, &["hidden", "on"]).unwrap();
    assert!(note.contains("applies when it starts"), "{note}");
    assert!(Policy::load(&p.policy).unwrap().unwrap().hidden);
    assert_eq!(run(&p, &["hidden", "on"]).unwrap(), "");
    for word in ["pause", "resume", "reindex"] {
        match run(&p, &[word]) {
            Err(Error::Failed(m)) => assert!(m.contains("not running"), "{m}"),
            other => panic!("{word}: {other:?}"),
        }
    }
    assert!(matches!(run(&p, &["bogus"]), Err(Error::Usage(_))));
    let status = run(&p, &["status"]).unwrap();
    assert!(status.starts_with("state: not running\n"), "{status}");
    let folder = p.db.parent().unwrap();
    fs::create_dir_all(folder).unwrap();
    fs::set_permissions(folder, fs::Permissions::from_mode(0o700)).unwrap();
    run(&p, &["off"]).unwrap();
    assert!(!Policy::load(&p.policy).unwrap().unwrap().enabled);
}

#[cfg(target_os = "linux")]
fn online_opens_and_forget_use_the_running_daemon() {
    let Some(env) = busenv::Env::new() else { return };
    let _manager = busenv::Stub::start(
        &env.bus.address,
        "org.freedesktop.systemd1",
        busenv::Answer::Path("/org/freedesktop/systemd1/job/1"),
    );
    let (_d, c) = env.running(&["alpha.txt"]);
    c.wait_state("current");
    let ctl = |args: &[&str]| {
        let o = common::output_with_timeout(env.command().arg("ctl").args(args));
        assert!(
            o.status.success(),
            "ctl {args:?}: {}",
            String::from_utf8_lossy(&o.stderr)
        );
        String::from_utf8(o.stdout).unwrap()
    };
    assert_eq!(ctl(&["opens", "on"]), "");
    assert!(ctl(&["policy"]).contains("hidden: false\nremember_opens: true\n"));
    let db =
        rusqlite::Connection::open_with_flags(env.db(), rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let id = c.id_of("alpha.txt");
    let record = || {
        c.run(&id, "");
        busenv::wait("the accepted open", 20, || !common::stored_opens(&db).is_empty());
    };
    record();
    assert_eq!(ctl(&["forget-opens"]), "");
    assert!(common::stored_opens(&db).is_empty());
    record();
    assert_eq!(ctl(&["opens", "off"]), "");
    busenv::wait("ctl opens off to clear the open rows", 20, || {
        common::stored_opens(&db).is_empty()
    });
    assert_eq!(c.policy()["remember_opens"].0.as_i64(), Some(0));
    assert!(ctl(&["policy"]).contains("hidden: false\nremember_opens: false\n"));
}
