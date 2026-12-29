//! bus.rs
//!
//! The daemon on a private session bus: the KRunner runner and `org.vesper.Search1`.
//!
//! Author: Kayyleb
//! Created: 2026-12-15
//! License: GPL-3.0-or-later
#![cfg(target_os = "linux")]

mod busenv;
mod common;

use busenv::{CONTROL, CONTROL_PATH, Client, ERR, Env, RUNNER, RUNNER_PATH, error_name, is_type, wait};
use dbus::arg::{ArgType, PropMap};
use std::fs;
use std::path::Path;
use vesper_search::mime::CATEGORIES;
use vesper_search::policy::{Policy, escape_path};
use vesper_search::runner::{HIGH, HIGHEST, file_url};

fn saved(env: &Env) -> Policy {
    Policy::load(&env.policy_file()).unwrap().expect("a policy file")
}

fn close(a: f64, b: f64) -> bool {
    (a - b).abs() < 1e-9
}

#[test]
fn match_returns_krunner_items_with_the_documented_fields() {
    let Some(env) = Env::new() else { return };
    let (d, c) = env.running(&["alpha.txt", "docs/alphabet.txt", "my file#1.txt"]);
    c.wait_match("alphabet", "alphabet.txt");
    let items = c.find("alpha");
    assert_eq!(items.len(), 2, "{items:?}");
    assert!(
        close(items[0].relevance, 0.75) && close(items[1].relevance, 0.74),
        "{items:?}"
    );
    let alpha = items.iter().find(|i| i.text == "alpha.txt").unwrap();
    let longer = items.iter().find(|i| i.text == "alphabet.txt").unwrap();
    assert_eq!(alpha.category_relevance, HIGHEST);
    assert_eq!(longer.category_relevance, HIGH);
    assert_eq!(alpha.subtext, "~");
    assert_eq!(longer.subtext, "~/docs");
    assert_eq!(alpha.urls, [file_url(&env.home().join("alpha.txt"))]);
    assert_eq!(longer.urls, [file_url(&env.home().join("docs/alphabet.txt"))]);
    assert!(alpha.id.starts_with("vesper:") && alpha.id != longer.id);
    assert!(!alpha.icon.is_empty());
    for item in [alpha, longer] {
        assert!(
            CATEGORIES.iter().any(|(_, _, name)| *name == item.category),
            "{}",
            item.category
        );
    }
    let odd = c.find("my file");
    assert_eq!(odd.len(), 1);
    assert!(
        odd[0].urls[0].ends_with("/home/my%20file%231.txt"),
        "{:?}",
        odd[0].urls
    );
    assert!(c.find("zzz-nothing-called-this").is_empty());
    // Nothing searched for, and no path, is logged.
    d.assert_private(&env, &["alpha", "my file", "zzz-nothing", "alphabet.txt"]);
}

#[test]
fn a_query_starting_with_an_equals_sign_gives_nothing() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["=calc"]);
    assert!(c.find("=calc").is_empty());
    assert!(c.find(" =calc").is_empty());
    assert!(c.find("=2+2").is_empty());
    assert_eq!(c.names("calc"), ["=calc"]);
}

#[test]
fn invalid_runner_and_control_signatures_leave_the_policy_and_index_intact() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    c.ok("SetHidden", true); // A wrongly accepted reset would change the file.
    let before = fs::read(env.policy_file()).unwrap();
    let invalid = "org.freedesktop.DBus.Error.InvalidArgs";
    let wrong_type = c.call(RUNNER_PATH, RUNNER, "Match", |m| m.append1(5i32));
    assert_eq!(error_name(&wrong_type.unwrap_err()), invalid);
    let none = c.call(RUNNER_PATH, RUNNER, "Match", |m| m);
    assert_eq!(error_name(&none.unwrap_err()), invalid);
    let run = c.call(RUNNER_PATH, RUNNER, "Run", |m| m.append1("only-one"));
    assert_eq!(error_name(&run.unwrap_err()), invalid);
    let control = c.call(CONTROL_PATH, CONTROL, "SetEnabled", |m| m.append1("yes"));
    assert_eq!(error_name(&control.unwrap_err()), invalid);
    let control = c.call(CONTROL_PATH, CONTROL, "AddExclude", |m| m.append1(7u32));
    assert_eq!(error_name(&control.unwrap_err()), invalid);
    let extra = c.call(CONTROL_PATH, CONTROL, "SetEnabled", |m| m.append2(false, "x"));
    assert_eq!(error_name(&extra.unwrap_err()), invalid);
    assert_eq!(c.refused("ResetPolicy", "x"), invalid);
    assert_eq!(c.refused("ForgetOpens", "x"), invalid);
    assert_eq!(c.refused("SetRememberOpens", "true"), invalid);
    assert_eq!(fs::read(env.policy_file()).unwrap(), before);
    assert!(env.db().is_file());
    assert_eq!(c.names("alpha"), ["alpha.txt"]);
}

#[test]
fn actions_offer_the_containing_folder() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    let reply = c.call(RUNNER_PATH, RUNNER, "Actions", |m| m).unwrap();
    let actions: Vec<(String, String, String)> = reply.read1().unwrap();
    assert_eq!(
        actions,
        [(
            "openParentDir".to_string(),
            "Open Containing Folder".to_string(),
            "document-open-folder".to_string()
        )]
    );
}

#[test]
fn teardown_activation_token_and_config_answer() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    c.call(RUNNER_PATH, RUNNER, "Teardown", |m| m).unwrap();
    c.call(RUNNER_PATH, RUNNER, "SetActivationToken", |m| {
        m.append1("token-1")
    })
    .unwrap();
    let config: PropMap = c
        .call(RUNNER_PATH, RUNNER, "Config", |m| m)
        .unwrap()
        .read1()
        .unwrap();
    assert!(config.is_empty());
    // Nothing is kept between queries.
    assert_eq!(c.names("alpha"), ["alpha.txt"]);
}

#[test]
fn introspection_describes_the_three_objects() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    let xml = |path: &str| -> Result<String, dbus::Error> {
        c.call(path, "org.freedesktop.DBus.Introspectable", "Introspect", |m| m)
            .map(|r| r.read1().unwrap())
    };
    let runner = xml("/runner").unwrap();
    assert!(runner.contains("org.kde.krunner1"));
    for method in [
        "Match",
        "Run",
        "Actions",
        "Teardown",
        "SetActivationToken",
        "Config",
    ] {
        assert!(runner.contains(&format!("<method name=\"{method}\"")), "{method}");
    }
    assert!(runner.contains("a(sssida{sv})"));
    let control = xml("/org/vesper/Search").unwrap();
    assert!(control.contains("org.vesper.Search1"));
    for method in [
        "Status",
        "Policy",
        "SetEnabled",
        "SetHidden",
        "SetRememberOpens",
        "ForgetOpens",
        "AddRoot",
        "RemoveRoot",
        "AddExclude",
        "RemoveExclude",
        "ResetPolicy",
        "UnwatchedFolders",
        "UnreadDocuments",
        "Pause",
        "Resume",
        "Reindex",
    ] {
        assert!(
            control.contains(&format!("<method name=\"{method}\"")),
            "{method}"
        );
    }
    assert!(xml("/org").unwrap().contains("<node name=\"vesper\"/>"));
    assert!(xml("/org/vesper").unwrap().contains("<node name=\"Search\"/>"));
    let root = xml("/").unwrap();
    assert!(root.contains("<node name=\"runner\"/>") && root.contains("<node name=\"org\"/>"));
    assert_eq!(
        error_name(&xml("/no/such/object").unwrap_err()),
        "org.freedesktop.DBus.Error.UnknownObject"
    );
}

#[test]
fn unknown_methods_are_refused() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    let unknown = "org.freedesktop.DBus.Error.UnknownMethod";
    let e = c.call(RUNNER_PATH, RUNNER, "Bogus", |m| m).unwrap_err();
    assert_eq!(error_name(&e), unknown);
    let e = c.call(CONTROL_PATH, CONTROL, "Bogus", |m| m).unwrap_err();
    assert_eq!(error_name(&e), unknown);
    let e = c
        .call("/nowhere", "org.kde.krunner1", "Match", |m| m.append1("x"))
        .unwrap_err();
    assert_eq!(error_name(&e), unknown);
    // The daemon answers Ping, and still searches.
    c.call("/", "org.freedesktop.DBus.Peer", "Ping", |m| m).unwrap();
    assert_eq!(c.names("alpha"), ["alpha.txt"]);
}

#[test]
fn files_created_and_deleted_after_start_appear_and_go() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    let late = env.t.file("home/docs/latecomer-otter.txt");
    // The daemon batches events for about two seconds.
    wait("the new file to be found", 12, || {
        c.names("latecomer").iter().any(|n| n == "latecomer-otter.txt")
    });
    fs::remove_file(&late).unwrap();
    wait("the deleted file to go", 12, || c.names("latecomer").is_empty());
    env.wait_unindexed("latecomer-otter.txt");
    // A rename shows under the new name only.
    let kept = env.t.file("home/before-name.txt");
    c.wait_match("before-name", "before-name.txt");
    fs::rename(&kept, env.t.path("home/after-name.txt")).unwrap();
    wait("the rename", 12, || {
        c.names("after-name") == ["after-name.txt"] && c.names("before-name").is_empty()
    });
    env.wait_unindexed("before-name.txt");
}

#[test]
fn status_has_the_documented_keys_and_types() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["a.txt", "dir/b.txt"]);
    c.wait_state("current");
    let s = c.status();
    assert!(is_type(&s, "state", ArgType::String));
    for key in ["entries", "folders"] {
        assert!(is_type(&s, key, ArgType::Int64), "{key}");
    }
    for key in ["unwatched", "unreadable", "walks", "overflows"] {
        assert!(is_type(&s, key, ArgType::UInt64), "{key}");
    }
    assert!(!s.contains_key("reason"));
    assert_eq!(s["state"].0.as_str(), Some("current"));
    // a.txt, dir and dir/b.txt; one folder besides the root.
    assert_eq!(s["entries"].0.as_i64(), Some(3));
    assert_eq!(s["folders"].0.as_i64(), Some(1));
    // Walks still queued: none once current.
    assert_eq!(s["walks"].0.as_u64(), Some(0));
    assert_eq!(s["unwatched"].0.as_u64(), Some(0));
    assert_eq!(s["overflows"].0.as_u64(), Some(0));
}

#[test]
fn pause_and_resume_change_the_state_and_reindex_walks_again() {
    let Some(env) = Env::new() else { return };
    let (d, c) = env.running(&["alpha.txt"]);
    c.wait_state("current");
    c.control("Pause").unwrap();
    c.wait_state("paused");
    // Searching goes on while paused.
    assert_eq!(c.names("alpha"), ["alpha.txt"]);
    c.control("Resume").unwrap();
    c.wait_state("current");
    // Reindex walks every root again: the log shows one more finished walk.
    wait("the first walk to be logged", 20, || d.current_lines() >= 1);
    c.wait_state("current");
    let walks = d.current_lines();
    c.control("Reindex").unwrap();
    wait("the reindex walk to finish", 20, || d.current_lines() > walks);
    c.wait_state("current");
    assert_eq!(c.names("alpha"), ["alpha.txt"]);
}

#[test]
fn policy_reports_the_current_policy() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    let p = c.policy();
    assert!(is_type(&p, "enabled", ArgType::Boolean) && is_type(&p, "hidden", ArgType::Boolean));
    assert_eq!(p["enabled"].0.as_i64(), Some(1));
    assert_eq!(p["hidden"].0.as_i64(), Some(0));
    assert_eq!(Client::strings(&p, "roots"), [escape_path(&env.home())]);
    assert!(Client::strings(&p, "excludes").is_empty());
    // The file was written on the first start, as Settings shows what is in effect.
    assert_eq!(saved(&env), Policy::default_for(&env.home(), b""));
}

#[test]
fn exclusions_apply_on_the_reply_and_are_saved() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["pub/secret-open.txt", "priv/secret-closed.txt"]);
    c.wait_match("secret", "secret-closed.txt");
    assert_eq!(c.names("secret"), ["secret-closed.txt", "secret-open.txt"]);
    let private = env.home().join("priv");
    c.ok("AddExclude", private.to_str().unwrap());
    // No sleep: the reply means it is in force.
    assert_eq!(c.names("secret"), ["secret-open.txt"]);
    assert_eq!(saved(&env).excludes, std::slice::from_ref(&private));
    assert_eq!(Client::strings(&c.policy(), "excludes"), [escape_path(&private)]);
    // The same again changes nothing.
    let before = fs::read(env.policy_file()).unwrap();
    c.ok("AddExclude", private.to_str().unwrap());
    assert_eq!(fs::read(env.policy_file()).unwrap(), before);
    // Lifting it brings the files back once walked.
    c.ok("RemoveExclude", escape_path(&private));
    assert!(saved(&env).excludes.is_empty());
    wait("the folder to be indexed again", 20, || {
        c.names("secret") == ["secret-closed.txt", "secret-open.txt"]
    });
}

#[test]
fn roots_can_be_added_and_removed() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    let extra = env.t.dir("extra");
    env.t.file("extra/zzextra-file.txt");
    assert!(c.names("zzextra").is_empty());
    c.ok("AddRoot", extra.to_str().unwrap());
    assert_eq!(saved(&env).roots, [env.home(), extra.clone()]);
    c.wait_match("zzextra", "zzextra-file.txt");
    assert_eq!(
        Client::strings(&c.policy(), "roots"),
        [escape_path(&env.home()), escape_path(&extra)]
    );
    c.ok("RemoveRoot", escape_path(&extra));
    assert!(c.names("zzextra").is_empty(), "gone on the reply");
    assert_eq!(saved(&env).roots, [env.home()]);
    // Removing what isn't a root is fine, and changes nothing.
    c.ok("RemoveRoot", escape_path(&extra));
    assert_eq!(c.names("alpha"), ["alpha.txt"]);
}

#[test]
fn an_indexed_folder_made_a_root_is_indexed_once_and_can_be_excluded() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt", "work/beta.txt", "work/private/secret-plan.txt"]);
    c.wait_state("current");
    let (work, private) = (env.home().join("work"), env.home().join("work/private"));
    c.ok("AddRoot", work.to_str().unwrap());
    let db =
        rusqlite::Connection::open_with_flags(env.db(), rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY).unwrap();
    let rows = |raw: &[u8]| -> i64 {
        db.query_row("SELECT count(*) FROM entries WHERE raw = ?1", [raw], |r| r.get(0))
            .unwrap()
    };
    wait("the new root to be walked", 20, || {
        rows(work.as_os_str().as_encoded_bytes()) == 1 && c.names("secret-plan") == ["secret-plan.txt"]
    });
    c.wait_state("current");
    assert_eq!(
        (rows(b"work"), rows(b"secret-plan.txt")),
        (0, 1),
        "once, as a root"
    );
    c.ok("AddExclude", private.to_str().unwrap());
    assert!(c.names("secret-plan").is_empty());
    env.wait_unindexed("secret-plan.txt");
    env.wait_unindexed("private");
    // The new root has the watch.
    env.t.file("home/work/later-gamma.txt");
    c.wait_match("later-gamma", "later-gamma.txt");
    fs::remove_file(work.join("beta.txt")).unwrap();
    env.wait_unindexed("beta.txt");
}

#[test]
fn hidden_files_can_be_turned_on_and_off() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt", ".hidden-thing.txt"]);
    assert!(c.names("hidden-thing").is_empty());
    c.ok("SetHidden", true);
    assert!(saved(&env).hidden);
    assert_eq!(c.policy()["hidden"].0.as_i64(), Some(1));
    c.wait_match("hidden-thing", ".hidden-thing.txt");
    c.ok("SetHidden", false);
    assert!(!saved(&env).hidden);
    assert!(c.names("hidden-thing").is_empty(), "gone on the reply");
    c.ok("SetHidden", false);
}

#[test]
fn reset_policy_restores_the_default_and_what_is_searched() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["pub/reset-open.txt", "priv/reset-closed.txt", ".reset-hidden.txt"]);
    c.ok("SetHidden", true);
    c.wait_match("reset-hidden", ".reset-hidden.txt");
    let private = env.home().join("priv");
    c.ok("AddExclude", private.to_str().unwrap());
    assert_eq!(c.names("reset-"), [".reset-hidden.txt", "reset-open.txt"]);
    assert_ne!(saved(&env), Policy::default_for(&env.home(), b""));
    c.control("ResetPolicy").unwrap();
    assert_eq!(saved(&env), Policy::default_for(&env.home(), b""));
    assert_eq!(c.policy()["hidden"].0.as_i64(), Some(0));
    // The hidden file goes at once; the excluded folder comes back once walked.
    assert!(c.names("reset-hidden").is_empty());
    wait("the excluded folder to be searched again", 20, || {
        c.names("reset-") == ["reset-closed.txt", "reset-open.txt"]
    });
}

#[test]
fn refused_edits_have_their_own_error_names() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    let file = env.t.path("home/alpha.txt");
    let before = fs::read(env.policy_file()).unwrap();
    let system = format!("{ERR}.SystemFolder");
    assert_eq!(c.refused("AddRoot", "/"), system);
    assert_eq!(c.refused("AddRoot", "/proc"), system);
    assert_eq!(c.refused("AddRoot", "/sys"), system);
    assert_eq!(c.refused("AddRoot", "/dev"), system);
    assert_eq!(c.refused("AddRoot", "/run/user"), system);
    assert_eq!(
        c.refused("AddRoot", file.to_str().unwrap()),
        format!("{ERR}.NotAFolder")
    );
    assert_eq!(
        c.refused("AddRoot", "/no/such/folder"),
        format!("{ERR}.NotAFolder")
    );
    let not_absolute = format!("{ERR}.NotAbsolute");
    assert_eq!(c.refused("AddRoot", "relative/dir"), not_absolute);
    assert_eq!(c.refused("AddRoot", "/home/../etc"), not_absolute);
    assert_eq!(c.refused("AddExclude", "relative"), not_absolute);
    assert_eq!(c.refused("AddExclude", "/a/../b"), not_absolute);
    // The removals take an escaped path: a bad escape or a relative one is bad arguments.
    let invalid = "org.freedesktop.DBus.Error.InvalidArgs";
    assert_eq!(c.refused("RemoveRoot", "/a\\q"), invalid);
    assert_eq!(c.refused("RemoveRoot", "/a\\x0"), invalid);
    assert_eq!(c.refused("RemoveRoot", "relative"), invalid);
    assert_eq!(c.refused("RemoveExclude", "/a\\x00b"), invalid);
    assert_eq!(fs::read(env.policy_file()).unwrap(), before);
    assert_eq!(c.names("alpha"), ["alpha.txt"]);
}

#[test]
fn refusals_do_not_repeat_the_path() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    let file = env.t.path("home/alpha.txt");
    let secret = env.t.path("zzsecret-folder");
    for (member, path, name) in [
        ("AddRoot", secret.to_str().unwrap(), "NotAFolder"),
        ("AddRoot", file.to_str().unwrap(), "NotAFolder"),
        ("AddRoot", "zzsecret-relative/dir", "NotAbsolute"),
        ("AddRoot", "/run/zzsecret", "SystemFolder"),
        ("AddExclude", "zzsecret-relative", "NotAbsolute"),
        ("AddExclude", "/zzsecret/../b", "NotAbsolute"),
    ] {
        let (got, text) = c.refused_text(member, path);
        assert_eq!(got, format!("{ERR}.{name}"), "{member} {path}");
        assert!(!text.is_empty());
        assert!(!text.contains("zzsecret") && !text.contains("alpha"), "{text}");
        assert!(!text.contains(env.t.0.to_str().unwrap()), "{text}");
    }
}

fn assert_index_gone(env: &Env) {
    assert!(!env.db().exists(), "the index is gone when the reply arrives");
    for suffix in ["-wal", "-shm", "-journal"] {
        let side = format!("{}{suffix}", env.db().display());
        assert!(!Path::new(&side).exists(), "{suffix}");
    }
}

#[test]
fn turning_search_off_deletes_the_index_before_the_reply_and_on_brings_it_back() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    c.wait_state("current");
    assert!(env.db().exists());
    c.ok("SetEnabled", false);
    // Checked right after the reply: no waiting.
    assert_index_gone(&env);
    assert!(!saved(&env).enabled);
    assert_eq!(c.state(), "off");
    assert_eq!(c.policy()["enabled"].0.as_i64(), Some(0));
    assert!(c.find("alpha").is_empty());
    assert_eq!(c.refused0("Pause"), format!("{ERR}.NotRunning"));
    assert_eq!(c.refused0("Resume"), format!("{ERR}.NotRunning"));
    assert_eq!(c.refused0("Reindex"), format!("{ERR}.NotRunning"));
    assert_eq!(c.status()["entries"].0.as_i64(), Some(0));
    // Off again is a no-op, and the index doesn't come back.
    c.ok("SetEnabled", false);
    assert!(!env.db().exists());

    c.ok("SetEnabled", true);
    assert!(saved(&env).enabled);
    c.wait_match("alpha", "alpha.txt");
    c.wait_state("current");
    assert!(env.db().exists());
    c.control("Pause").unwrap();
    c.wait_state("paused");
}

#[test]
fn unwatched_folders_reports_the_escaped_path_until_the_exclusion_reply() {
    let Some(env) = Env::new() else { return };
    let folder = env.t.dir(r"home/watch\probe");
    env.t.file(r"home/watch\probe/readable.txt");
    let mut cmd = env.command();
    busenv::preload(&env.t, "fail_watch.c", &mut cmd);
    let mut d = env.spawn_logged(
        "watch.log",
        cmd.arg("daemon").env("VESPER_TEST_UNWATCHED", &folder),
    );
    let c = env.client();
    wait("the daemon's bus name", 20, || {
        d.alive();
        c.has_owner(busenv::SERVICE)
    });
    c.wait_match("readable", "readable.txt");
    c.wait_state("current");
    let folders = || {
        c.control("UnwatchedFolders")
            .unwrap()
            .read1::<Vec<String>>()
            .unwrap()
    };
    let expected = format!(r"{}/watch\\probe", escape_path(&env.home()));
    wait("the failed watch to be published", 20, || {
        folders() == [expected.as_str()]
    });
    assert_eq!(c.status()["unwatched"].0.as_u64(), Some(1));
    assert_eq!(c.status()["unreadable"].0.as_u64(), Some(0));

    // Keep the row in the index so only the bus's new policy can hide it on reply.
    let db = rusqlite::Connection::open(env.db()).unwrap();
    db.execute_batch("BEGIN IMMEDIATE").unwrap();
    // Still listed with the write lock held: the reader resolves it, so an empty list
    // below can only come from the new policy.
    assert_eq!(folders(), [expected.as_str()]);
    c.ok("AddExclude", folder.to_str().unwrap());
    assert!(folders().is_empty());
    db.execute_batch("ROLLBACK").unwrap();
}

#[test]
fn off_leaves_none_of_the_last_index_numbers() {
    let Some(env) = Env::new() else { return };
    let folder = env.t.dir("home/watch");
    env.t.file("home/alpha.txt");
    let mut cmd = env.command();
    busenv::preload(&env.t, "fail_watch.c", &mut cmd);
    let _d = env.spawn_logged(
        "watch.log",
        cmd.arg("daemon").env("VESPER_TEST_UNWATCHED", &folder),
    );
    let c = env.client();
    wait("the daemon's bus name", 20, || c.has_owner(busenv::SERVICE));
    c.wait_match("alpha", "alpha.txt");
    c.wait_state("current");
    // Paused, a queued walk stays queued.
    c.control("Pause").unwrap();
    c.control("Reindex").unwrap();
    let number = |key: &str| c.status()[key].0.as_u64().unwrap();
    wait("a queued walk and an unwatched folder", 20, || {
        number("walks") > 0 && number("unwatched") == 1
    });
    c.ok("SetEnabled", false);
    assert_eq!(c.state(), "off");
    for key in ["walks", "unwatched", "unreadable", "overflows"] {
        assert_eq!(number(key), 0, "{key}");
    }
}

/// Hold a SQLite write transaction so the writer cannot finish the queued reindex
/// or the Off behind it. The bus thread can still answer and read the WAL index.
fn hold_reindex(env: &Env, c: &Client) -> rusqlite::Connection {
    let db =
        rusqlite::Connection::open_with_flags(env.db(), rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE).unwrap();
    db.execute_batch("BEGIN IMMEDIATE").unwrap();
    c.control("Reindex").unwrap();
    db
}

#[test]
fn status_and_unwatched_folders_during_off_leave_the_reader_closed() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    for _ in 0..3 {
        c.wait_state("current");
        assert_eq!(c.names("alpha"), ["alpha.txt"]);
        let held = hold_reindex(&env, &c);
        let off = c.send_control("SetEnabled", |m| m.append1(false));
        let status = c.send_control("Status", |m| m);
        let folders = c.send_control("UnwatchedFolders", |m| m);
        c.replies([status, folders], |serial, msg| {
            if serial == status {
                let s: PropMap = msg.read1().unwrap();
                assert_eq!(s["state"].0.as_str(), Some("deleting"));
                assert_eq!(s["entries"].0.as_i64(), Some(0));
            } else {
                assert!(msg.read1::<Vec<String>>().unwrap().is_empty());
            }
        });
        drop(held);
        c.replies([off], |_, _| assert_index_gone(&env));
        assert_eq!(c.state(), "off");
        assert!(
            c.control("UnwatchedFolders")
                .unwrap()
                .read1::<Vec<String>>()
                .unwrap()
                .is_empty()
        );
        assert!(c.find("alpha").is_empty());
        assert_index_gone(&env);
        c.ok("SetEnabled", true);
    }
}

#[test]
fn on_queued_behind_off_restarts_indexing() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    c.wait_state("current");
    let old = c.id_of("alpha.txt");
    let held = hold_reindex(&env, &c);
    let off = c.send_control("SetEnabled", |m| m.append1(false));
    let on = c.send_control("SetEnabled", |m| m.append1(true));
    // This round trip is behind both edits on the same connection.
    assert_eq!(c.policy()["enabled"].0.as_i64(), Some(1));
    drop(held);
    c.replies([off, on], |_, msg| assert!(msg.get_items().is_empty()));
    c.wait_state("current");
    c.wait_match("alpha", "alpha.txt");
    assert_ne!(c.id_of("alpha.txt"), old);
}

#[test]
fn both_off_calls_reply_after_deletion() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    c.wait_state("current");
    let held = hold_reindex(&env, &c);
    let first = c.send_control("SetEnabled", |m| m.append1(false));
    let second = c.send_control("SetEnabled", |m| m.append1(false));
    let status = c.send_control("Status", |m| m);
    // Either Off reply arriving before this barrier is premature.
    c.replies([status], |_, msg| {
        assert_eq!(
            msg.read1::<PropMap>().unwrap()["state"].0.as_str(),
            Some("deleting")
        );
    });
    drop(held);
    c.replies([first, second], |_, msg| {
        assert_index_gone(&env);
        assert!(msg.get_items().is_empty());
    });
    assert_eq!(c.state(), "off");
}

#[test]
fn off_without_a_reply_still_deletes_the_index() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["alpha.txt"]);
    c.send_control("SetEnabled", |m| {
        let mut m = m.append1(false);
        m.set_no_reply(true);
        m
    });
    c.wait_state("off");
    assert_index_gone(&env);
    assert!(c.find("alpha").is_empty());
}
