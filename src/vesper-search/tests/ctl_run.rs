//! `ctl::run` in this process, with no daemon on the bus. One test only: it points the
//! process's session bus at nothing, and nothing else in this binary may run beside it.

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
            "enabled: true\nhidden: false\nremember_opens: false\nroot: {}\n",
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
