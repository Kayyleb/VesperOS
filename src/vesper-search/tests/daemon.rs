//! daemon.rs
//!
//! The daemon on real files: it follows changes, stops cleanly, and picks up after being killed.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

#![cfg(target_os = "linux")]

mod busenv;
mod common;

use common::{TempDir, wait_for};
use std::fs::{self, File};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ExitStatus, Stdio};
use vesper_search::policy::Policy;
use vesper_search::store::Store;

const DB: &str = "state/vesper/search/index.sqlite";
const CONFIG: &str = "config/vesper/search.conf";

struct Daemon {
    child: Child,
    log: PathBuf,
}

impl Daemon {
    fn spawn(t: &TempDir, bus: &busenv::Bus, log: &str, explicit_db: bool) -> Self {
        let mut cmd = t.command();
        // Its own bus: the daemon owns a name on the session bus, and tests run side by side.
        cmd.env("DBUS_SESSION_BUS_ADDRESS", &bus.address)
            .env("LC_ALL", "C.UTF-8");
        cmd.arg("daemon");
        if explicit_db {
            cmd.arg("--db").arg(t.path(DB));
        }
        let log = t.path(log);
        let child = cmd
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(File::create(&log).unwrap())
            .spawn()
            .unwrap();
        Self { child, log }
    }

    fn logs(&self) -> String {
        fs::read_to_string(&self.log).unwrap()
    }

    fn alive(&mut self) {
        assert!(
            self.child.try_wait().unwrap().is_none(),
            "daemon exited: {}",
            self.logs()
        );
    }

    fn exit(&mut self) -> ExitStatus {
        let mut status = None;
        wait_for("daemon exit", || {
            status = self.child.try_wait().unwrap();
            status.is_some()
        });
        status.unwrap()
    }

    fn signal(&mut self, signal: i32) -> ExitStatus {
        self.alive();
        // SAFETY: the pid belongs to our unreaped child.
        assert_eq!(unsafe { libc::kill(self.child.id() as libc::pid_t, signal) }, 0);
        self.exit()
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        if self.child.try_wait().ok().flatten().is_none() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

fn query_finds(t: &TempDir, path: &Path) -> bool {
    let out = t
        .command()
        .args(["query", "-0"])
        .arg(path.file_name().unwrap())
        .output()
        .unwrap();
    out.status.success()
        && out
            .stdout
            .split(|&b| b == 0)
            .any(|p| p == path.as_os_str().as_bytes())
}

fn wait_indexed(t: &TempDir, d: &mut Daemon, file: &Path) {
    wait_for("first committed index and working query", || {
        d.alive();
        Store::open_read(&t.path(DB)).is_ok_and(|s| s.indexed().unwrap()) && query_finds(t, file)
    });
}

#[test]
fn daemon_writes_default_policy_indexes_and_tracks_create_rename_delete() {
    let t = TempDir::new();
    let Some(bus) = busenv::start_bus(&t) else { return };
    let first = t.file("home/private-initial-zebra");
    let mut d = Daemon::spawn(&t, &bus, "daemon.log", true);
    wait_indexed(&t, &mut d, &first);
    let p = Policy::load(&t.path(CONFIG)).unwrap().unwrap();
    assert!(p.enabled && !p.hidden);
    assert_eq!(p.roots, [t.path("home")]);

    let refused = t.index(&t.path(DB), &t.path("home"));
    assert_eq!(refused.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&refused.stderr).contains("the daemon keeps this index"));

    let late = t.file("home/private-late-otter");
    wait_for("daemon to index new file", || {
        d.alive();
        query_finds(&t, &late)
    });
    let store = || Store::open_read(&t.path(DB)).unwrap();
    let original = store().find(&late).unwrap().unwrap();
    let renamed = t.path("home/private-renamed-lynx");
    fs::rename(&late, &renamed).unwrap();
    wait_for("rename committed", || {
        d.alive();
        let s = store();
        query_finds(&t, &renamed)
            && s.find(&renamed).unwrap() == Some(original)
            && s.find(&late).unwrap().is_none()
    });
    fs::remove_file(&renamed).unwrap();
    // Query alone hides missing files even if the daemon has not deleted the row.
    wait_for("delete committed", || {
        d.alive();
        store().row(original).unwrap().is_none()
    });
    let deleted = t
        .command()
        .args(["query", "private-renamed-lynx"])
        .output()
        .unwrap();
    assert!(deleted.status.success() && deleted.stdout.is_empty());
    assert_eq!(d.signal(libc::SIGTERM).code(), Some(0));
    let log = d.logs();
    for secret in [
        "private-initial-zebra",
        "private-late-otter",
        "private-renamed-lynx",
        t.0.to_str().unwrap(),
    ] {
        assert!(
            !log.contains(secret),
            "daemon leaked a fixture name or path: {log}"
        );
    }
}

#[test]
fn sigkill_after_commit_preserves_ids_and_restart_resumes_watching_without_a_walk() {
    let t = TempDir::new();
    let Some(bus) = busenv::start_bus(&t) else { return };
    let first = t.file("home/sub/first");
    let mut d = Daemon::spawn(&t, &bus, "first.log", false);
    wait_indexed(&t, &mut d, &first);
    let committed = t.file("home/sub/committed-before-crash");
    wait_for("event batch to commit before SIGKILL", || {
        d.alive();
        query_finds(&t, &committed)
    });
    let before = Store::open_read(&t.path(DB)).unwrap();
    let committed_id = before.find(&committed).unwrap().unwrap();
    let saved_id = before.find(&first).unwrap().unwrap();
    let generation = before.generation().unwrap();
    drop(before);
    assert_eq!(d.signal(libc::SIGKILL).signal(), Some(libc::SIGKILL));
    let offline = t.file("home/sub/created-while-stopped");
    // The bus notices the closed connection a moment later; a new daemon must not meet
    // the old one's name.
    busenv::wait_name_free(&bus);
    let mut d = Daemon::spawn(&t, &bus, "restart.log", false);
    // The previous committed index is already queryable before the child starts.
    // Wait for the new process to attach its watches before creating the probe.
    wait_for("restarted daemon readiness", || {
        d.alive();
        d.logs().contains("folders watched")
    });
    let probe = t.file("home/sub/online-probe");
    wait_for("restored nested watch", || {
        d.alive();
        query_finds(&t, &probe)
    });
    assert!(query_finds(&t, &first));
    let after = Store::open_read(&t.path(DB)).unwrap();
    assert_eq!(after.find(&first).unwrap(), Some(saved_id));
    assert_eq!(after.find(&committed).unwrap(), Some(committed_id));
    assert_eq!(after.find(&offline).unwrap(), None);
    assert_eq!(after.generation().unwrap(), generation);
    assert_eq!(d.signal(libc::SIGHUP).code(), Some(0));
}

#[test]
fn sigint_applies_events_already_read_by_the_daemon() {
    let Some(env) = busenv::Env::new() else { return };
    env.t.file("home/first");
    let marker = env.t.path("batch-pending");
    let mut cmd = env.command();
    busenv::preload(&env.t, "pending_batch.c", &mut cmd);
    let mut d = env.spawn_logged(
        "sigint.log",
        cmd.arg("daemon").env("VESPER_TEST_BATCH_PENDING", &marker),
    );
    wait_for("the initial walk", || {
        d.alive();
        d.logs().contains("index current")
    });

    // One IN_CREATE, with no later write/close event that could index it independently.
    let queued = env.home().join("queued-before-signal");
    fs::hard_link(env.t.file("source"), &queued).unwrap();
    wait_for("the writer to park with the named event queued", || {
        d.alive();
        marker.exists()
    });
    let row = || Store::open_read(&env.db()).unwrap().find(&queued).unwrap();
    assert_eq!(row(), None, "normal batching already applied the event");
    assert_eq!(d.signal(libc::SIGINT).code(), Some(0), "{}", d.logs());
    assert!(row().is_some(), "shutdown did not commit the pending event");
}

#[test]
fn off_leaves_a_missing_state_folder_absent_and_finishes_partial_deletion() {
    let t = TempDir::new();
    let Some(bus) = busenv::start_bus(&t) else { return };
    t.file("home/private-off-marker");
    let mut p = Policy::default_for(&t.path("home"), b"");
    p.enabled = false;
    p.save(&t.path(CONFIG)).unwrap();
    let off = || {
        busenv::wait_name_free(&bus);
        let mut d = Daemon::spawn(&t, &bus, "off.log", false);
        // Off, the daemon stays on the bus (KRunner may activate it) and ends after a
        // minute without calls; here it is stopped once it has finished deleting.
        wait_for("the daemon to finish turning search off", || {
            d.alive();
            d.logs().contains("file search is off")
        });
        assert_eq!(d.signal(libc::SIGTERM).code(), Some(0), "{}", d.logs());
        assert!(!d.logs().contains("private-off-marker"));
    };
    off();
    assert!(!t.path("state").exists());
    let db = t.path(DB);
    let folder = t.dir("state/vesper/search");
    for partial in [false, true] {
        drop(Store::open(&db).unwrap());
        for suffix in ["-wal", "-shm", "-journal"] {
            if !partial || suffix == "-journal" {
                let side = folder.join(format!("index.sqlite{suffix}"));
                fs::write(side, common::sqlite_side_contents(suffix)).unwrap();
            }
        }
        let keep = t.file("state/vesper/search/unrelated");
        off();
        assert_eq!(
            fs::read_dir(&folder)
                .unwrap()
                .map(|e| e.unwrap().path())
                .collect::<Vec<_>>(),
            [keep]
        );
    }
}
