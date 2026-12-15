//! When rescans run: UPower's `OnBattery` (a stub on a second private bus, standing in
//! for the system bus), the compositor's idle notice (a stand-in compositor on a socket)
//! and the screen locker (a stub `org.freedesktop.ScreenSaver`).
#![cfg(target_os = "linux")]

mod busenv;
mod common;

use busenv::{Answer, Client, Compositor, Daemon, Env, Stub, exited_cleanly, wait, wait_name_free};
use dbus::Message;
use dbus::arg::{PropMap, RefArg, Variant};

const UPOWER: &str = "org.freedesktop.UPower";

fn flag(c: &Client, key: &str) -> bool {
    c.status()[key].0.as_u64() == Some(1)
}

fn wait_flag(c: &Client, key: &str, want: bool) {
    wait(&format!("{key} to be {want}"), 20, || flag(c, key) == want);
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
    let mut d = env.spawn_logged(
        "daemon2.log",
        env.command()
            .arg("daemon")
            .env("WAYLAND_DISPLAY", &compositor.path),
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
