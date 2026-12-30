//! bus_power.rs
//!
//! When rescans run: UPower's `OnBattery` (a stub on a second private bus, standing in
//! for the system bus), the compositor's idle notice (a stand-in compositor on a socket)
//! and the screen locker (a stub `org.freedesktop.ScreenSaver`).
//!
//! Author: Kayyleb
//! Created: 2026-12-15
//! License: GPL-3.0-or-later
#![cfg(target_os = "linux")]

mod busenv;
mod common;

use busenv::{Answer, Client, Compositor, Daemon, Env, Stub, exited_cleanly, wait, wait_name_free};
use dbus::Message;
use dbus::arg::{PropMap, RefArg, Variant};
use dbus::strings::BusName;
use std::time::{Duration, Instant};

const UPOWER: &str = "org.freedesktop.UPower";

fn flag(c: &Client, key: &str) -> bool {
    c.status()[key].0.as_u64() == Some(1)
}

fn wait_flag(c: &Client, key: &str, want: bool) {
    wait(&format!("{key} to be {want}"), 20, || flag(c, key) == want);
}

/// Checks for a second that `key` stays `want`.
fn stays(c: &Client, key: &str, want: bool) {
    let until = Instant::now() + Duration::from_secs(1);
    while Instant::now() < until {
        assert_eq!(flag(c, key), want, "{key} changed");
        std::thread::sleep(Duration::from_millis(25));
    }
}

/// `m`, sent straight to `to` (past its match rules).
fn to(mut m: Message, to: &str) -> Message {
    m.set_destination(Some(BusName::new(to.to_string()).unwrap()));
    m
}

fn owner_changed(name: &str, old: &str, new: &str) -> Message {
    Message::new_signal(
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "NameOwnerChanged",
    )
    .unwrap()
    .append3(name, old, new)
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

fn locked_changed(locked: bool) -> Message {
    Message::new_signal("/ScreenSaver", "org.freedesktop.ScreenSaver", "ActiveChanged")
        .unwrap()
        .append1(locked)
}

/// Stops the daemon cleanly and waits until its name is free.
fn stop(env: &Env, mut d: Daemon) {
    assert!(exited_cleanly(d.signal(libc::SIGTERM)), "{}", d.logs());
    wait_name_free(&env.bus);
}

/// Starts the daemon with the stand-in compositor and waits for its name.
fn daemon_with(env: &Env, compositor: &Compositor) -> Daemon {
    started(env, compositor, &mut env.command())
}

fn started(env: &Env, compositor: &Compositor, cmd: &mut std::process::Command) -> Daemon {
    let mut d = env.spawn_logged(
        "daemon2.log",
        cmd.arg("daemon").env("WAYLAND_DISPLAY", &compositor.path),
    );
    let client = env.client();
    wait("the daemon's bus name", 20, || {
        d.alive();
        client.has_owner("org.vesper.Search")
    });
    d
}

#[test]
fn changes_made_while_stopped_are_found_only_on_ac_and_away() {
    let Some(env) = Env::new() else { return };
    let (d, c) = env.running(&["first.txt"]);
    c.wait_state("current");
    stop(&env, d);
    // Made while no daemon watched: only a rescan finds it.
    env.t.file("home/made-offline.txt");
    let power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(true));
    let compositor = Compositor::start(&env.t);
    let d = daemon_with(&env, &compositor);
    let (object, timeout, seat) = compositor.wait_asks(1);
    assert_eq!((object, timeout, seat), (6, 5 * 60 * 1000, 5));
    let binds = compositor.binds();
    assert_eq!(binds.len(), 2);
    assert_eq!(
        (
            binds[0].name,
            binds[0].interface.as_str(),
            binds[0].version,
            binds[0].id
        ),
        (9, "ext_idle_notifier_v1", 1, 4)
    );
    assert_eq!(
        (
            binds[1].name,
            binds[1].interface.as_str(),
            binds[1].version,
            binds[1].id
        ),
        (7, "wl_seat", 1, 5)
    );
    // The routine rescan waits, but the index isn't behind: "current", no walks owed.
    c.wait_state("current");
    assert_eq!(c.status()["walks"].0.as_u64(), Some(0));
    assert!(!flag(&c, "on_ac") && !flag(&c, "idle"));
    assert_eq!(power.wait_calls(1)[0].member, "Get");

    // On AC but in use: still waiting.
    power.emit(power_changed(false));
    wait_flag(&c, "on_ac", true);
    assert!(c.find("made-offline").is_empty());

    // Away as well: the rescan runs and finds the file.
    compositor.idled();
    wait_flag(&c, "idle", true);
    c.wait_match("made-offline", "made-offline.txt");
    c.wait_state("current");

    compositor.resumed();
    wait_flag(&c, "idle", false);
    power.emit(power_changed(true));
    wait_flag(&c, "on_ac", false);
    drop(d);
}

/// The index is cleaned of the traces deleted names left (`Store::clean_names`) under the same
/// conditions, and says so without a name.
#[test]
fn the_index_is_cleaned_only_on_ac_and_away() {
    let Some(env) = Env::new() else { return };
    let (d, c) = env.running(&["first.txt", "secret-plan.txt"]);
    c.wait_state("current");
    std::fs::remove_file(env.home().join("secret-plan.txt")).unwrap();
    c.wait_gone("secret-plan", "secret-plan.txt");
    env.wait_unindexed("secret-plan.txt");
    stop(&env, d);
    let due = || {
        vesper_search::store::Store::open(&env.db())
            .unwrap()
            .names_due(vesper_search::store::unix_now())
            .unwrap()
    };
    assert!(due());
    let power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(true));
    let compositor = Compositor::start(&env.t);
    let d = daemon_with(&env, &compositor);
    compositor.wait_asks(1);
    compositor.idled();
    wait_flag(&c, "idle", true);
    c.wait_state("current");
    stays(&c, "on_ac", false);
    let said = "cleaned the index of deleted names";
    assert!(!d.logs().contains(said), "on battery");
    power.emit(power_changed(false));
    // After a minute without a new name (`live::QUIET`).
    wait("the clean-up", 100, || d.logs().contains(said));
    c.wait_state("current");
    d.assert_private(&env, &["secret-plan"]);
    stop(&env, d);
    assert!(!due());
    let bytes = std::fs::read(env.db()).unwrap();
    assert!(!bytes.windows(11).any(|w| w == b"secret-plan"));
}

/// A daemon in the middle of writing the index's file anew, held there until it is woken
/// (`hold_vacuum.c`); then `act`. It stops at once, the index is as it was, and the rest of the
/// clean-up is still to be done.
fn vacuum_stops_when(act: impl FnOnce(&Client, &Stub, &Compositor, Daemon) -> Option<Daemon>) {
    let Some(env) = Env::new() else { return };
    // Enough for VACUUM to ask: SQLite does so every 1,000 steps of one statement.
    let files: Vec<String> = (0..2000).map(|i| format!("file {i}.txt")).collect();
    let mut names: Vec<&str> = files.iter().map(String::as_str).collect();
    names.push("gone.txt");
    let (d, c) = env.running(&names);
    c.wait_state("current");
    std::fs::remove_file(env.home().join("gone.txt")).unwrap();
    c.wait_gone("gone", "gone.txt");
    env.wait_unindexed("gone.txt");
    stop(&env, d);

    let power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let compositor = Compositor::start(&env.t);
    let marker = env.t.path("in-vacuum");
    let mut cmd = env.command();
    busenv::preload(&env.t, "hold_vacuum.c", &mut cmd);
    cmd.env("VESPER_TEST_IN_VACUUM", &marker);
    let mut d = started(&env, &compositor, &mut cmd);
    let log = env.t.path("daemon2.log");
    compositor.wait_asks(1);
    wait_flag(&c, "on_ac", true);
    compositor.idled();
    // After a minute without a new name (`live::QUIET`).
    wait("VACUUM", 100, || {
        d.alive();
        marker.exists()
    });
    let acted = Instant::now();
    let left = act(&c, &power, &compositor, d);
    let said = || std::fs::read_to_string(&log).unwrap();
    wait("VACUUM to stop", 10, || {
        said().contains("cleaning the index was stopped")
    });
    assert!(acted.elapsed() < Duration::from_secs(10));
    assert!(!said().contains("cleaned the index"), "{}", said());
    if let Some(mut d) = left {
        d.alive();
        // The whole name: "file 7" matches 111 names, of which the 20 newest are shown, and
        // "file 7.txt" is an older one when the clock's second changed while they were made.
        c.wait_match("file 7.txt", "file 7.txt");
        stop(&env, d);
    }
    let s = vesper_search::store::Store::open(&env.db()).unwrap();
    assert!(s.rewrite_due().unwrap(), "tried again later");
    let c = rusqlite::Connection::open(env.db()).unwrap();
    let ok: String = c.query_row("PRAGMA integrity_check", [], |r| r.get(0)).unwrap();
    assert_eq!(ok, "ok");
}

#[test]
fn writing_the_index_anew_stops_when_the_user_is_back() {
    vacuum_stops_when(|_, _, compositor, d| {
        compositor.resumed();
        Some(d)
    });
}

#[test]
fn writing_the_index_anew_stops_when_the_power_goes() {
    vacuum_stops_when(|_, power, _, d| {
        power.emit(power_changed(true));
        Some(d)
    });
}

#[test]
fn writing_the_index_anew_stops_for_a_command() {
    vacuum_stops_when(|c, _, _, d| {
        c.control("Pause").unwrap();
        Some(d)
    });
}

#[test]
fn writing_the_index_anew_stops_when_the_daemon_is_stopped() {
    vacuum_stops_when(|_, _, _, mut d| {
        assert!(exited_cleanly(d.signal(libc::SIGTERM)), "{}", d.logs());
        None
    });
}

#[test]
fn away_on_battery_still_waits() {
    let Some(env) = Env::new() else { return };
    let (d, c) = env.running(&["first.txt"]);
    stop(&env, d);
    env.t.file("home/made-offline.txt");
    let _power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(true));
    let compositor = Compositor::start(&env.t);
    let _d = daemon_with(&env, &compositor);
    compositor.wait_asks(1);
    compositor.idled();
    wait_flag(&c, "idle", true);
    c.wait_state("current");
    assert!(!flag(&c, "on_ac"));
    assert!(c.find("made-offline").is_empty());
}

#[test]
fn without_upower_the_machine_counts_as_on_battery_and_a_restart_is_followed() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["first.txt"]);
    assert!(!flag(&c, "on_ac"));
    // UPower appears: the daemon asks it.
    let power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    wait_flag(&c, "on_ac", true);
    // It goes away: unknown again, so battery.
    drop(power);
    wait_flag(&c, "on_ac", false);
    let _again = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    wait_flag(&c, "on_ac", true);
}

#[test]
fn a_locked_screen_counts_as_away_without_a_compositor() {
    let Some(env) = Env::new() else { return };
    let locker = Stub::start(
        &env.bus.address,
        "org.freedesktop.ScreenSaver",
        Answer::Bool(true),
    );
    let (_d, c) = env.running(&["first.txt"]);
    wait_flag(&c, "idle", true);
    let calls = locker.calls();
    assert_eq!(calls.len(), 1);
    assert_eq!(calls[0].member, "GetActive");
    // Unlocked (the signal may come from any sender path; the locker sends it).
    locker.emit(locked_changed(false));
    wait_flag(&c, "idle", false);
    locker.emit(locked_changed(true));
    wait_flag(&c, "idle", true);
}

#[test]
fn without_a_compositor_or_locker_the_session_counts_as_in_use() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["first.txt"]);
    c.wait_state("current");
    assert!(!flag(&c, "idle"));
    assert!(!flag(&c, "on_ac"));
}

#[test]
fn a_compositor_that_goes_away_leaves_the_session_in_use_until_it_is_back() {
    let Some(env) = Env::new() else { return };
    env.t.dir("home");
    env.t.file("home/first.txt");
    let compositor = Compositor::start(&env.t);
    let d = daemon_with(&env, &compositor);
    let c = env.client();
    compositor.wait_asks(1);
    compositor.idled();
    wait_flag(&c, "idle", true);
    compositor.close();
    wait_flag(&c, "idle", false);
    wait("the log line", 20, || {
        d.logs().contains("counting as active until it is back")
    });
    // Connected again (after about 5 s) and asking again.
    compositor.wait_asks(2);
    assert_eq!(compositor.connections(), 2);
    compositor.idled();
    wait_flag(&c, "idle", true);
}

#[test]
fn a_seat_that_goes_away_ends_idle_and_the_daemon_asks_again() {
    let Some(env) = Env::new() else { return };
    env.t.dir("home");
    env.t.file("home/first.txt");
    let compositor = Compositor::start(&env.t);
    let _d = daemon_with(&env, &compositor);
    let c = env.client();
    compositor.wait_asks(1);
    compositor.idled();
    wait_flag(&c, "idle", true);
    // Another global going away changes nothing.
    compositor.remove_global(3);
    compositor.remove_global(7);
    wait_flag(&c, "idle", false);
    compositor.wait_asks(2);
}

#[test]
fn a_lock_signal_from_anyone_but_the_locker_is_ignored() {
    let Some(env) = Env::new() else { return };
    let locker = Stub::start(
        &env.bus.address,
        "org.freedesktop.ScreenSaver",
        Answer::Bool(false),
    );
    let (_d, c) = env.running(&["first.txt"]);
    locker.wait_calls(1);
    // A signal from the test's own connection, then a call from it: the daemon reads
    // them in that order, so the reply shows what the signal did.
    c.conn.channel().send(locked_changed(true)).unwrap();
    assert!(!flag(&c, "idle"));
    locker.emit(locked_changed(true));
    wait_flag(&c, "idle", true);
}

#[test]
fn a_locker_that_exits_while_locked_takes_its_state_and_a_new_one_is_asked() {
    let Some(env) = Env::new() else { return };
    let locker = Stub::start(
        &env.bus.address,
        "org.freedesktop.ScreenSaver",
        Answer::Bool(true),
    );
    let (_d, c) = env.running(&["first.txt"]);
    wait_flag(&c, "idle", true);
    drop(locker);
    wait_flag(&c, "idle", false);
    let again = Stub::start(
        &env.bus.address,
        "org.freedesktop.ScreenSaver",
        Answer::Bool(true),
    );
    wait_flag(&c, "idle", true);
    assert_eq!(again.wait_calls(1)[0].member, "GetActive");
}

#[test]
fn upower_dropping_its_value_counts_as_battery_until_it_answers_again() {
    let Some(env) = Env::new() else { return };
    let power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(false));
    let (_d, c) = env.running(&["first.txt"]);
    wait_flag(&c, "on_ac", true);
    power.set_answer(Answer::Silent);
    power.emit(
        Message::new_signal(
            "/org/freedesktop/UPower",
            "org.freedesktop.DBus.Properties",
            "PropertiesChanged",
        )
        .unwrap()
        .append3(UPOWER, PropMap::new(), vec!["OnBattery".to_string()]),
    );
    wait_flag(&c, "on_ac", false);
    let calls = power.wait_calls(2);
    assert!(calls.iter().all(|c| c.member == "Get"));
}

#[test]
fn power_signals_sent_straight_to_the_daemon_by_others_are_ignored() {
    let Some(env) = Env::new() else { return };
    let power = Stub::start(&env.system.address, UPOWER, Answer::VariantBool(true));
    let (_d, c) = env.running(&["first.txt"]);
    power.wait_calls(1);
    let other = env.system_client();
    let upower = other.owner(UPOWER).unwrap();
    let daemon: Vec<String> = other.others().into_iter().filter(|n| *n != upower).collect();
    assert_eq!(daemon.len(), 1, "{daemon:?}");
    // Not from UPower: "on AC" is ignored.
    other
        .conn
        .channel()
        .send(to(power_changed(false), &daemon[0]))
        .unwrap();
    stays(&c, "on_ac", false);
    power.emit(power_changed(false));
    wait_flag(&c, "on_ac", true);
    // Not from the bus: "UPower is gone" is ignored.
    other
        .conn
        .channel()
        .send(to(owner_changed(UPOWER, &upower, ""), &daemon[0]))
        .unwrap();
    stays(&c, "on_ac", true);
}

#[test]
fn a_locker_name_change_sent_by_a_client_instead_of_the_bus_is_ignored() {
    let Some(env) = Env::new() else { return };
    let (_d, c) = env.running(&["first.txt"]);
    let daemon = c.owner("org.vesper.Search").unwrap();
    let me = c.conn.unique_name().to_string();
    // A client says it now owns the locker's name, then sends "locked".
    c.conn
        .channel()
        .send(to(owner_changed("org.freedesktop.ScreenSaver", "", &me), &daemon))
        .unwrap();
    // The daemon and the bus do one thing after the other. So if the daemon asked the (absent)
    // locker, it did before it answered this, and the bus answers it before it passes on the next.
    assert!(!flag(&c, "idle"));
    c.conn.channel().send(locked_changed(true)).unwrap();
    assert!(!flag(&c, "idle"));
    stays(&c, "idle", false);
}

#[test]
fn a_locked_screen_doesnt_count_when_its_changes_cant_be_followed() {
    // The session bus refuses every match rule, so an unlock would go unseen.
    let Some(env) = Env::with_session_config(r#"<limit name="max_match_rules_per_connection">0</limit>"#)
    else {
        return;
    };
    let locker = Stub::start(
        &env.bus.address,
        "org.freedesktop.ScreenSaver",
        Answer::Bool(true),
    );
    let (d, c) = env.running(&["first.txt"]);
    locker.wait_calls(1);
    wait("the log line", 20, || {
        d.logs().contains("can't follow the screen locker")
    });
    stays(&c, "idle", false);
}

#[test]
fn a_compositor_that_comes_back_without_the_idle_notifier_is_asked_again_later() {
    let Some(env) = Env::new() else { return };
    env.t.dir("home");
    env.t.file("home/first.txt");
    let compositor = Compositor::start(&env.t);
    let _d = daemon_with(&env, &compositor);
    compositor.wait_asks(1);
    // Restarted, and not ready yet when the daemon connects again (after about 5 s).
    compositor.offer(true, false);
    compositor.close();
    compositor.wait_connections(2, 20);
    // Ready: the daemon tries again (about 10 s later) and asks.
    compositor.offer(true, true);
    compositor.wait_asks(2);
}

#[test]
fn a_compositor_without_a_seat_at_first_is_asked_again_later() {
    let Some(env) = Env::new() else { return };
    env.t.dir("home");
    env.t.file("home/first.txt");
    let compositor = Compositor::start(&env.t);
    compositor.offer(false, true);
    let _d = daemon_with(&env, &compositor);
    compositor.wait_connections(1, 20);
    compositor.offer(true, true);
    compositor.wait_asks(1);
}

#[test]
fn a_compositor_that_hangs_up_before_setup_is_tried_less_often_each_time() {
    let Some(env) = Env::new() else { return };
    env.t.dir("home");
    env.t.file("home/first.txt");
    let compositor = Compositor::start(&env.t);
    compositor.hang_up(true);
    let _d = daemon_with(&env, &compositor);
    compositor.wait_connections(1, 20);
    // Tried again after 5 s, then 10 s more: twice in the first 12 s (every 5 s
    // would make three).
    std::thread::sleep(Duration::from_millis(12_500));
    assert_eq!(compositor.connections(), 2);
}

#[test]
fn a_locker_that_doesnt_answer_at_start_is_still_followed() {
    let Some(env) = Env::new() else { return };
    let locker = Stub::start(&env.bus.address, "org.freedesktop.ScreenSaver", Answer::Silent);
    let (_d, c) = env.running(&["first.txt"]);
    locker.wait_calls(1);
    // Its name is known from the bus, so its own signal counts.
    locker.emit(locked_changed(true));
    wait_flag(&c, "idle", true);
}

#[test]
fn upower_that_doesnt_answer_at_start_is_still_followed() {
    let Some(env) = Env::new() else { return };
    let power = Stub::start(&env.system.address, UPOWER, Answer::Silent);
    let (_d, c) = env.running(&["first.txt"]);
    power.wait_calls(1);
    power.emit(power_changed(false));
    wait_flag(&c, "on_ac", true);
}
