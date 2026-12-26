//! inotify.rs
//!
//! inotify with a real kernel: who gets which event, moves in and out, and a full queue.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

#![cfg(target_os = "linux")]

mod common;

use common::{Allow, TempDir, changed, drain, wait_for};
use std::fs;
use std::io::{self, Write};
use std::os::fd::AsFd;
use vesper_search::inotify::Inotify;
use vesper_search::live::{Engine, Event, Never, Notify};
use vesper_search::policy::Policy;
use vesper_search::store::Store;
use vesper_search::walk::{Watched, Watcher, open_dir};

fn events_until(notify: &mut Inotify, description: &str, ready: impl Fn(&[Event]) -> bool) -> Vec<Event> {
    let mut events = Vec::new();
    wait_for(description, || {
        events.extend(notify.read());
        ready(&events)
    });
    events
}

fn rename_events(notify: &mut Inotify, from: i64, old: &[u8], to: i64, new: &[u8]) {
    events_until(notify, "paired kernel move events", |events| {
        events.iter().any(|event| match event {
            Event::MovedFrom { dir, name, cookie } if *dir == from && name == old && *cookie != 0 => events
                .contains(&Event::MovedTo {
                    dir: to,
                    name: new.into(),
                    cookie: *cookie,
                }),
            _ => false,
        })
    });
}

#[test]
fn kernel_reports_create_delete_and_moves_with_the_original_watch_owner() {
    let t = TempDir::new();
    let mut notify = Inotify::new().unwrap();
    for (name, id) in [("a", 11), ("b", 22)] {
        let fd = open_dir(&t.dir(name)).unwrap();
        assert_eq!(notify.watch(fd.as_fd(), id), Watched::Yes);
        assert_eq!(notify.watch(fd.as_fd(), id + 100), Watched::Alias);
        notify.unwatch(id + 100);
    }
    assert_eq!(notify.watches(), 2);
    t.file("a/one");
    events_until(&mut notify, "create", |ev| ev.contains(&changed(11, b"one")));
    fs::rename(t.path("a/one"), t.path("a/two")).unwrap();
    rename_events(&mut notify, 11, b"one", 11, b"two");
    fs::rename(t.path("a/two"), t.path("b/three")).unwrap();
    rename_events(&mut notify, 11, b"two", 22, b"three");
    fs::remove_file(t.path("b/three")).unwrap();
    events_until(&mut notify, "delete", |ev| ev.contains(&changed(22, b"three")));
    fs::remove_dir(t.path("b")).unwrap();
    events_until(&mut notify, "watch retired", |ev| ev.contains(&Event::Gone(22)));
    // IN_DELETE_SELF can arrive before IN_IGNORED.
    wait_for("kernel watch removal", || {
        notify.read();
        notify.watches() == 1
    });
}

fn index(t: &TempDir) -> Engine<Inotify> {
    let policy = Policy::default_for(&t.dir("home"), b"");
    let mut e = Engine::start(
        Store::open_in_memory().unwrap(),
        &policy,
        Inotify::new().unwrap(),
        b"",
        &[],
    )
    .unwrap();
    drain(&mut e, &Never);
    e
}

#[test]
fn unpaired_kernel_moves_import_and_remove_the_entire_tree_and_watches() {
    let t = TempDir::new();
    t.file("outside/sub/leaf");
    let mut e = index(&t);
    let root = e.store.find(&t.path("home")).unwrap().unwrap();
    fs::rename(t.path("outside"), t.path("home/incoming")).unwrap();
    let events = events_until(&mut e.notify, "unpaired move in", |ev| {
        ev.iter()
            .any(|v| matches!(v, Event::MovedTo{dir,name,..} if *dir == root && name == b"incoming"))
    });
    e.queue(events);
    e.apply().unwrap();
    drain(&mut e, &Never);
    assert!(e.store.find(&t.path("home/incoming/sub/leaf")).unwrap().is_some());
    assert_eq!(e.notify.watches(), 3);
    fs::rename(t.path("home/incoming"), t.path("departed")).unwrap();
    let events = events_until(&mut e.notify, "unpaired move out", |ev| {
        ev.iter()
            .any(|v| matches!(v, Event::MovedFrom{dir,name,..} if *dir == root && name == b"incoming"))
    });
    e.queue(events);
    e.apply().unwrap();
    assert_eq!(e.store.entry_count().unwrap(), 0);
    assert_eq!(e.notify.watches(), 1);
}

#[test]
fn kernel_rename_during_a_walk_keeps_watches_on_the_renamed_folder() {
    let t = TempDir::new();
    t.file("home/old/one");
    t.file("home/old/two");
    let mut e = index(&t);
    let root = e.store.find(&t.path("home")).unwrap().unwrap();
    let old = e.store.find(&t.path("home/old")).unwrap().unwrap();
    let leaf = e.store.find(&t.path("home/old/two")).unwrap().unwrap();
    e.reconcile().unwrap();
    e.step(&Allow, 1).unwrap();
    e.step(&Allow, 1).unwrap();
    fs::rename(t.path("home/old"), t.path("home/new")).unwrap();
    let events = events_until(&mut e.notify, "rename of folder being read", |ev| {
        ev.iter()
            .any(|v| matches!(v, Event::MovedTo{dir,name,..} if *dir == root && name == b"new"))
    });
    e.queue(events);
    e.apply().unwrap();
    drain(&mut e, &Allow);
    assert_eq!(e.store.find(&t.path("home/new")).unwrap(), Some(old));
    assert_eq!(e.store.find(&t.path("home/new/two")).unwrap(), Some(leaf));
    let late = t.file("home/new/late");
    let events = events_until(&mut e.notify, "change under moved watch", |ev| {
        ev.contains(&changed(old, b"late"))
    });
    e.queue(events);
    e.apply().unwrap();
    assert!(e.store.find(&late).unwrap().is_some());
}

#[test]
fn a_small_kernel_queue_delivers_overflow() {
    const LIMIT: &str = "/proc/sys/fs/inotify/max_queued_events";
    let previous = fs::read_to_string(LIMIT).unwrap();
    let limit = previous.trim().parse::<usize>().unwrap().min(32);
    let write = |value: &[u8]| fs::OpenOptions::new().write(true).open(LIMIT)?.write_all(value);
    if let Err(e) = write(limit.to_string().as_bytes()) {
        if matches!(e.raw_os_error(), Some(libc::EROFS | libc::EPERM | libc::EACCES)) {
            eprintln!("skipping real overflow: {LIMIT} is not writable ({e})");
            return;
        }
        panic!("cannot configure kernel queue: {e}");
    }
    // Linux snapshots the queue size on inotify_init1. Restore it before
    // watching anything or doing assertions, including if init returns an error.
    let queue: io::Result<Inotify> = Inotify::new();
    write(previous.as_bytes()).expect("restore original max_queued_events");
    let mut notify = queue.unwrap();
    let t = TempDir::new();
    let fd = open_dir(&t.0).unwrap();
    assert_eq!(notify.watch(fd.as_fd(), 1), Watched::Yes);
    for i in 0..=limit {
        t.file(&format!("unique-{i}"));
    }
    events_until(&mut notify, "IN_Q_OVERFLOW", |ev| ev.contains(&Event::Overflow));
}

#[test]
fn replacing_a_watch_for_the_same_id_retires_the_old_kernel_watch() {
    let t = TempDir::new();
    let mut notify = Inotify::new().unwrap();
    let fdinfo = format!("/proc/self/fdinfo/{}", notify.raw_fd());
    let kernel_watches = || {
        fs::read_to_string(&fdinfo)
            .unwrap()
            .lines()
            .filter(|line| line.starts_with("inotify wd:"))
            .count()
    };
    for name in ["old", "replacement"] {
        let fd = open_dir(&t.dir(name)).unwrap();
        assert_eq!(notify.watch(fd.as_fd(), 7), Watched::Yes);
        assert_eq!(kernel_watches(), 1, "after watching {name}");
    }
    t.file("replacement/leaf");
    events_until(&mut notify, "replacement is watched", |events| {
        events.contains(&changed(7, b"leaf"))
    });
    notify.unwatch(7);
    assert_eq!(kernel_watches(), 0);
}
