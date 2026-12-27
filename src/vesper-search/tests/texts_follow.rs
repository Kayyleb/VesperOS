//! texts_follow.rs
//!
//! A document's text goes when its file changes, is deleted, or gets a name or place where nothing
//! may be read, and stays when only the name changes: with real files, the live engine and events
//! as inotify sends them. And an error of the text index stops none of the names.
//!
//! Author: Kayyleb
//! Created: 2026-12-27
//! License: GPL-3.0-or-later

mod common;

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use common::{Allow, FakeNotify, TempDir, changed, drain, set_mtime};
use vesper_search::content::{Budget, DocState, Identity, search_content};
use vesper_search::live::{Engine, Event};
use vesper_search::mime::MimeTable;
use vesper_search::never_read::NeverRead;
use vesper_search::policy::Policy;
use vesper_search::query::parse;
use vesper_search::store::Store;

struct Home {
    dir: TempDir,
    engine: Engine<FakeNotify>,
    hidden: bool,
}

impl Home {
    /// Each file's text is its name's stem, stored as if it had been read; `hidden` files are
    /// in the names index too.
    fn new(files: &[&str], hidden: bool) -> Home {
        let dir = TempDir::new();
        let home = dir.dir("home");
        for name in files {
            let path = home.join(name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(&path, word(name)).unwrap();
            set_mtime(&path, 1_000_000_000);
        }
        let engine = engine(&dir, "index.sqlite", hidden);
        let mut h = Home { dir, engine, hidden };
        h.attach();
        for name in files {
            h.store(name);
        }
        h.settle();
        h
    }

    fn attach(&mut self) {
        let home = self.path("");
        self.engine.follow_texts(move || NeverRead::new(&home, &|_| None));
        let content = self.dir.path("content.sqlite");
        self.engine.store.attach_content(&content).unwrap();
    }

    fn store(&self, name: &str) {
        let path = self.path(name);
        let id = self.id(name);
        let identity = Identity::of(&path).unwrap();
        let state = self.engine.store.put_text(id, &identity, "text", 1, &word(name));
        assert_eq!(state.unwrap(), DocState::Ok, "{name}");
    }

    fn path(&self, name: &str) -> PathBuf {
        let home = self.dir.path("home");
        if name.is_empty() { home } else { home.join(name) }
    }

    fn id(&self, name: &str) -> i64 {
        self.engine.store.find(&self.path(name)).unwrap().unwrap()
    }

    /// The folder's row and the name in it.
    fn place(&self, name: &str) -> (i64, Vec<u8>) {
        let path = self.path(name);
        let folder = self.engine.store.find(path.parent().unwrap()).unwrap();
        let name = path.file_name().unwrap().as_encoded_bytes().to_vec();
        (folder.unwrap(), name)
    }

    fn events(&mut self, events: Vec<Event>) {
        self.engine.queue(events);
        self.engine.apply().unwrap();
    }

    fn event(&mut self, name: &str) {
        let (dir, name) = self.place(name);
        self.events(vec![changed(dir, &name)]);
    }

    /// Renames, and has the two events of it, not applied yet.
    fn rename(&self, from: &str, to: &str) -> Vec<Event> {
        let ((dir, name), (to_dir, to_name)) = (self.place(from), self.place(to));
        fs::rename(self.path(from), self.path(to)).unwrap();
        vec![
            Event::MovedFrom { dir, name, cookie: 7 },
            Event::MovedTo {
                dir: to_dir,
                name: to_name,
                cookie: 7,
            },
        ]
    }

    fn renamed(&mut self, from: &str, to: &str) {
        let events = self.rename(from, to);
        self.events(events);
        self.settle();
    }

    /// As the daemon does between events, to the end.
    fn settle(&mut self) {
        while let Some(wait) = self.engine.settle() {
            assert!(wait <= Duration::from_secs(1), "{wait:?}");
            std::thread::sleep(wait);
        }
        assert!(self.engine.take_texts_error().is_none());
    }

    fn found(&self, word: &str) -> bool {
        let store = &self.engine.store;
        let hits = search_content(store, &parse(word), 20, &|_| true, Budget::unlimited());
        !hits.unwrap().hits.is_empty()
    }

    fn waiting(&self) -> u64 {
        self.engine.store.content_counts().unwrap().waiting
    }

    /// Whether the word is anywhere in the text index's files, once what is owed was done.
    fn on_disk(&mut self, word: &str) -> bool {
        self.engine.needs_checkpoint = true;
        while self.engine.needs_checkpoint {
            self.engine.flush_deleted().unwrap();
        }
        ["", "-wal"].iter().any(|side| {
            let bytes = fs::read(self.dir.path(&format!("content.sqlite{side}"))).unwrap_or_default();
            bytes.windows(word.len()).any(|w| w == word.as_bytes())
        })
    }
}

fn word(name: &str) -> String {
    let stem = Path::new(name).file_stem().unwrap().to_str().unwrap();
    format!("{stem}xylophone")
}

fn engine(dir: &TempDir, index: &str, hidden: bool) -> Engine<FakeNotify> {
    let table = Arc::new(MimeTable::parse(b"50:text/plain:*.txt\n", b""));
    let store = Store::open_with(&dir.path(index), table).unwrap();
    let mut engine = Engine::start(store, &policy(dir, hidden), FakeNotify::default(), b"", &[]).unwrap();
    drain(&mut engine, &Allow);
    engine
}

fn policy(dir: &TempDir, hidden: bool) -> Policy {
    Policy {
        enabled: true,
        roots: vec![dir.path("home")],
        excludes: vec![],
        hidden,
        remember_opens: false,
        content: true,
        content_max_mb: 1024,
        content_types: None,
        content_snippets: true,
        content_excludes: Vec::new(),
    }
}

#[test]
fn a_new_name_or_place_or_permissions_keep_the_text() {
    use std::os::unix::fs::PermissionsExt;
    let mut h = Home::new(&["okapi.txt", "a/tapir.txt", "b/c/quoll.txt"], false);
    h.renamed("okapi.txt", "a/plan.txt");
    h.renamed("a", "b/a");
    h.renamed("b", "d");
    fs::set_permissions(h.path("d/a/plan.txt"), fs::Permissions::from_mode(0o600)).unwrap();
    h.event("d/a/plan.txt");
    h.settle();
    for word in ["okapixylophone", "tapirxylophone", "quollxylophone"] {
        assert!(h.found(word), "{word}");
    }
    assert_eq!(h.waiting(), 0, "nothing is read again");
}

#[test]
fn a_changed_or_deleted_file_loses_its_text_with_its_event() {
    let mut h = Home::new(&["okapi.txt", "tapir.txt", "quoll.txt"], false);
    fs::write(h.path("okapi.txt"), "something else").unwrap();
    h.event("okapi.txt");
    fs::remove_file(h.path("tapir.txt")).unwrap();
    h.event("tapir.txt");
    // Before anything else is asked of the engine.
    assert!(!h.found("okapixylophone") && !h.found("tapirxylophone") && h.found("quollxylophone"));
    assert_eq!(h.waiting(), 1);
    assert!(!h.on_disk("okapixylophone") && !h.on_disk("tapirxylophone") && h.on_disk("quollxylophone"));
}

#[test]
fn a_name_that_is_never_read_takes_the_text() {
    for (from, to) in [
        ("okapi.txt", "passwords.txt"),
        ("okapi.txt", ".okapi.txt"),
        ("a/okapi.txt", "passwords/okapi.txt"),
        ("a", "passwords-old"),
        ("a", ".a"),
        ("a/b", "a/node_modules"),
    ] {
        let files = [
            "okapi.txt",
            "a/okapi.txt",
            "a/b/okapi.txt",
            "passwords/x.txt",
            "kept.txt",
        ];
        let mut h = Home::new(&files, true);
        // Only the text of what is renamed.
        let count = |h: &Home| h.engine.store.content_counts().unwrap().texts;
        let before = count(&h);
        h.renamed(from, to);
        let gone = if from == "a" { 2 } else { 1 };
        assert_eq!(count(&h), before - gone, "{from} to {to}");
        assert!(h.found("keptxylophone"));
        assert!(
            h.engine.store.find(&h.path(to)).unwrap().is_some(),
            "the name stays"
        );
        assert_eq!(h.waiting(), 0);
    }
}

/// Whoever renames a row: nobody has to say so.
#[test]
fn a_new_name_in_the_names_index_is_enough_to_look() {
    for to in ["passwords.txt", "plan.txt"] {
        let h = Home::new(&["okapi.txt"], false);
        let store = &h.engine.store;
        let (dir, _) = h.place("okapi.txt");
        fs::rename(h.path("okapi.txt"), h.path(to)).unwrap();
        let generation = store.generation().unwrap();
        store
            .move_row(h.id("okapi.txt"), dir, to.as_bytes(), generation)
            .unwrap();
        store.settle_noted().unwrap();
        let never = NeverRead::new(&h.path(""), &|_| None).unwrap();
        let rules = vesper_search::live::rules_for(&policy(&h.dir, false), b"", &[]);
        store
            .settle(&rules, &never, &Identity::of, Duration::ZERO, Duration::MAX)
            .unwrap();
        assert_eq!(h.found("okapixylophone"), to == "plan.txt", "{to}");
    }
}

#[test]
fn a_file_that_marks_a_folder_as_private_takes_the_texts_in_it() {
    let files = ["okapi.txt", "a/tapir.txt", "a/b/quoll.txt"];
    let gone =
        |h: &Home| !h.found("tapirxylophone") && !h.found("quollxylophone") && h.found("okapixylophone");
    for hidden in [false, true] {
        let mut h = Home::new(&files, hidden);
        fs::write(h.path("a/.gpg-id"), "x").unwrap();
        h.event("a/.gpg-id");
        h.settle();
        assert!(gone(&h), "made, {hidden}");

        // It came by a rename.
        let mut h = Home::new(&files, hidden);
        fs::write(h.path("a/new"), "x").unwrap();
        h.event("a/new");
        h.renamed("a/new", "a/.gpg-id");
        assert!(gone(&h), "renamed, {hidden}");
    }
    let mut h = Home::new(&files, false);
    fs::write(
        h.path("a/CACHEDIR.TAG"),
        "Signature: 8a477f597d28d172789f06886806bc55\n",
    )
    .unwrap();
    h.event("a/CACHEDIR.TAG");
    h.settle();
    assert!(gone(&h), "a cache");
}

#[test]
fn what_no_event_told_of_is_found_after_events_were_lost_and_by_a_check() {
    for overflow in [true, false] {
        let mut h = Home::new(&["okapi.txt", "a/tapir.txt"], false);
        fs::write(h.path("a/.gpg-id"), "x").unwrap();
        if overflow {
            h.events(vec![Event::Overflow]);
        } else {
            h.engine.reconcile().unwrap();
            drain(&mut h.engine, &Allow);
        }
        h.settle();
        assert!(
            h.found("okapixylophone") && !h.found("tapirxylophone"),
            "{overflow}"
        );
    }
}

/// `entries` has whole seconds only, so its row says nothing of such an edit.
#[test]
fn an_edit_within_the_second_that_keeps_the_size_is_seen() {
    let mut h = Home::new(&["okapi.txt"], false);
    let path = h.path("okapi.txt");
    fs::write(&path, word("o.txt") + "mnop").unwrap();
    let file = fs::File::options().write(true).open(&path).unwrap();
    let then = std::time::UNIX_EPOCH + Duration::from_secs(1_000_000_000);
    file.set_modified(then + Duration::from_millis(5)).unwrap();
    assert_eq!(fs::metadata(&path).unwrap().len(), word("okapi.txt").len() as u64);
    h.event("okapi.txt");
    h.settle();
    assert_eq!((h.found("okapixylophone"), h.waiting()), (false, 1));
}

#[test]
fn an_edit_under_another_name_of_the_file_is_seen() {
    // The other name is new, and goes again, so the row that says what changed is gone.
    for (new, deleted) in [(true, false), (false, true), (false, false)] {
        let files: &[&str] = if new {
            &["okapi.txt"]
        } else {
            &["okapi.txt", "x.txt"]
        };
        let mut h = Home::new(files, false);
        if !new {
            fs::remove_file(h.path("x.txt")).unwrap();
        }
        fs::hard_link(h.path("okapi.txt"), h.path("x.txt")).unwrap();
        if !new {
            h.event("x.txt");
            h.settle();
            assert!(h.found("okapixylophone"));
        }
        fs::write(h.path("x.txt"), "something else").unwrap();
        let (dir, name) = h.place("x.txt");
        let mut events = vec![changed(dir, &name)];
        if deleted {
            fs::remove_file(h.path("x.txt")).unwrap();
            events.push(changed(dir, &name));
        }
        h.events(events);
        h.settle();
        assert!(!h.found("okapixylophone"), "{new} {deleted}");
    }
}

/// Changes while nothing ran. No walk finds them first: it waits for power.
#[test]
fn texts_are_checked_at_each_start() {
    let mut h = Home::new(&["okapi.txt", "tapir.txt", "quoll.txt", "a/numbat.txt"], false);
    h.engine.store.detach_content().unwrap();
    fs::write(h.path("okapi.txt"), "something else").unwrap();
    fs::remove_file(h.path("tapir.txt")).unwrap();
    fs::write(h.path("a/.gpg-id"), "x").unwrap();
    h.attach();
    h.settle();
    assert!(!h.found("okapixylophone") && !h.found("tapirxylophone") && !h.found("numbatxylophone"));
    assert!(h.found("quollxylophone"));
    assert!(!h.on_disk("numbatxylophone"));
}

/// The names index was made again, so ids and rows are new, while names became private.
#[test]
fn texts_are_checked_after_the_names_were_made_again() {
    let mut h = Home::new(&["okapi.txt", "tapir.txt", "a/quoll.txt"], false);
    h.engine.store.detach_content().unwrap();
    fs::rename(h.path("okapi.txt"), h.path("passwords.txt")).unwrap();
    fs::write(h.path("a/.gpg-id"), "x").unwrap();
    h.engine = engine(&h.dir, "other.sqlite", h.hidden);
    h.attach();
    h.settle();
    h.engine.store.rekey_content().unwrap();
    h.settle();
    assert!(!h.found("okapixylophone") && !h.found("quollxylophone") && h.found("tapirxylophone"));
}

/// A file that was renamed twice, the second event still on its way.
#[test]
fn a_file_that_has_moved_on_keeps_its_text() {
    for (from, first, then) in [("a/okapi.txt", "x.txt", "y.txt"), ("a", "b", "c")] {
        let mut h = Home::new(&["a/okapi.txt", "tapir.txt"], false);
        let one = h.rename(from, first);
        h.events(one);
        let (dir, name) = h.place(first);
        let (to_dir, to_name) = h.place(then);
        fs::rename(h.path(first), h.path(then)).unwrap();
        let wait = h.engine.settle();
        assert!(wait.is_some_and(|w| !w.is_zero()), "{wait:?}: one more look");
        assert!(h.found("okapixylophone"));
        h.events(vec![
            Event::MovedFrom { dir, name, cookie: 9 },
            Event::MovedTo {
                dir: to_dir,
                name: to_name,
                cookie: 9,
            },
        ]);
        h.settle();
        assert!(h.found("okapixylophone"), "{from}");
        assert_eq!(h.waiting(), 0);
    }
}

#[test]
fn a_folder_that_became_a_place_for_keys_loses_its_texts() {
    let mut h = Home::new(&["dotfiles/ssh/okapi.txt", "tapir.txt"], false);
    std::os::unix::fs::symlink(h.path("dotfiles/ssh"), h.path(".ssh")).unwrap();
    // Noticed when any text is looked at.
    h.event("tapir.txt");
    h.settle();
    assert!(!h.found("okapixylophone") && h.found("tapirxylophone"));
}

/// The place was private before, so only the move says that something came there.
#[test]
fn a_folder_moved_to_where_keys_are_kept_below_loses_those_texts() {
    let files = ["dotfiles/ssh/quoll.txt", "x/ssh/okapi.txt", "x/tapir.txt"];
    let mut h = Home::new(&files, false);
    std::os::unix::fs::symlink(h.path("dotfiles/ssh"), h.path(".ssh")).unwrap();
    h.event("x/tapir.txt");
    h.settle();
    assert!(!h.found("quollxylophone") && h.found("okapixylophone"));
    // Together, so that the place is never seen without a folder.
    let mut events = h.rename("dotfiles", "old");
    events.extend(h.rename("x", "dotfiles"));
    h.events(events);
    h.settle();
    assert!(!h.found("okapixylophone") && h.found("tapirxylophone"));
}

/// Damage that shows as a file changes. The names' transaction must not know of it.
#[test]
fn damage_in_the_text_index_stops_no_change_of_a_name() {
    for damage in [
        "DROP TABLE docs",
        "DROP TABLE pending",
        "UPDATE docs SET entry = NULL; UPDATE bodies SET text = CAST(x'ff' AS TEXT)",
        // SQLite can't even detach these as usual.
        "UPDATE sqlite_master SET sql = 'CREATE TABLE garbage((' WHERE name = 'docs'; PRAGMA schema_version=999",
        "UPDATE sqlite_master SET rootpage = 99999 WHERE name = 'docs'; PRAGMA schema_version=999",
    ] {
        let mut h = Home::new(&["okapi.txt", "tapir.txt"], false);
        let db = rusqlite::Connection::open(h.dir.path("content.sqlite")).unwrap();
        db.set_db_config(rusqlite::config::DbConfig::SQLITE_DBCONFIG_DEFENSIVE, false)
            .unwrap();
        db.execute_batch("PRAGMA writable_schema=ON").unwrap();
        db.execute_batch(damage).unwrap();
        drop(db);
        fs::write(h.path("okapi.txt"), "something else").unwrap();
        fs::write(h.path("new.txt"), "x").unwrap();
        fs::remove_file(h.path("tapir.txt")).unwrap();
        let (dir, _) = h.place("new.txt");
        h.events(
            [&b"okapi.txt"[..], b"new.txt", b"tapir.txt"]
                .map(|n| changed(dir, n))
                .to_vec(),
        );
        assert!(h.engine.take_texts_error().is_some(), "{damage}");
        assert!(!h.engine.store.has_content());
        assert!(h.engine.store.find(&h.path("new.txt")).unwrap().is_some());
        assert!(h.engine.store.find(&h.path("tapir.txt")).unwrap().is_none());
        // And from then on as if there were none.
        fs::remove_file(h.path("new.txt")).unwrap();
        h.event("new.txt");
        assert!(h.engine.store.find(&h.path("new.txt")).unwrap().is_none());
        assert!(h.engine.take_texts_error().is_none());
    }
}

/// Somebody else has the text index locked: names don't wait for it.
#[test]
fn a_locked_text_index_does_not_hold_up_the_names() {
    let mut h = Home::new(&["okapi.txt"], false);
    let db = rusqlite::Connection::open(h.dir.path("content.sqlite")).unwrap();
    db.execute_batch("BEGIN IMMEDIATE").unwrap();
    fs::write(h.path("new.txt"), "x").unwrap();
    let started = std::time::Instant::now();
    h.event("new.txt");
    assert!(
        started.elapsed() < Duration::from_secs(2),
        "{:?}",
        started.elapsed()
    );
    assert!(h.engine.store.find(&h.path("new.txt")).unwrap().is_some());
    assert!(
        h.engine.take_texts_error().is_none(),
        "it had nothing to do there"
    );

    // One with a text: that index is left alone until the lock is gone.
    fs::remove_file(h.path("okapi.txt")).unwrap();
    let started = std::time::Instant::now();
    h.event("okapi.txt");
    assert!(
        started.elapsed() < Duration::from_secs(2),
        "{:?}",
        started.elapsed()
    );
    assert!(h.engine.store.find(&h.path("okapi.txt")).unwrap().is_none());
    assert!(h.engine.take_texts_error().is_some());
    drop(db);
    h.attach();
    h.settle();
    assert!(!h.found("okapixylophone"));
}

/// Out of sight for longer than a rename takes, as on a drive that isn't there.
#[test]
fn a_file_that_comes_back_is_queued() {
    let mut h = Home::new(&["a/okapi.txt", "tapir.txt"], false);
    h.engine.store.note_all_texts().unwrap();
    fs::rename(h.path("a"), h.dir.path("away")).unwrap();
    h.settle();
    assert!(!h.found("okapixylophone") && h.found("tapirxylophone"));
    assert_eq!(h.waiting(), 1);
}

/// Other changes, one after the other, don't put off the last look at a file that is gone.
#[test]
fn a_vanished_files_text_goes_however_much_else_changes() {
    let mut h = Home::new(&["okapi.txt", "tapir.txt"], false);
    h.engine.store.note_all_texts().unwrap();
    fs::remove_file(h.path("okapi.txt")).unwrap();
    let started = std::time::Instant::now();
    while h.found("okapixylophone") {
        assert!(started.elapsed() < Duration::from_secs(5), "still there");
        h.event("tapir.txt");
        h.engine.settle();
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(h.found("tapirxylophone"));
}

/// The last look at one file is no last look at another that moves just then.
#[test]
fn each_file_has_its_own_last_look() {
    let mut h = Home::new(&["okapi.txt", "a/tapir.txt", "a/quoll.txt"], false);
    h.engine.store.note_all_texts().unwrap();
    fs::remove_file(h.path("okapi.txt")).unwrap();
    let wait = h.engine.settle().unwrap();
    assert!(wait > Duration::from_millis(500), "{wait:?}");
    std::thread::sleep(wait);
    // Renamed twice; the second event is on its way.
    let one = h.rename("a", "b");
    h.events(one);
    let two = h.rename("b", "c");
    let wait = h.engine.settle().unwrap();
    assert!(!h.found("okapixylophone"));
    assert!(h.found("tapirxylophone") && h.found("quollxylophone") && !wait.is_zero());
    h.events(two);
    h.settle();
    assert!(h.found("tapirxylophone") && h.found("quollxylophone"));
}

/// Before the re-key a row's id is that of another file's text.
#[test]
fn a_change_before_the_rekey_takes_no_other_text() {
    let names: Vec<String> = (0..30).map(|i| format!("n{i}.txt")).collect();
    let names: Vec<&str> = names.iter().map(String::as_str).collect();
    let mut h = Home::new(&names, false);
    let old: Vec<i64> = names.iter().map(|n| h.id(n)).collect();
    h.engine.store.detach_content().unwrap();
    let new: Vec<String> = (0..30).map(|i| format!("new{i}.txt")).collect();
    for name in &new {
        fs::write(h.path(name), "x").unwrap();
    }
    h.engine = engine(&h.dir, "other.sqlite", h.hidden);
    h.attach();
    assert!(new.iter().any(|n| old.contains(&h.id(n))), "an id that is taken");
    for name in &new {
        fs::write(h.path(name), "longer").unwrap();
        h.event(name);
    }
    h.settle();
    h.engine.store.rekey_content().unwrap();
    h.settle();
    for name in names {
        assert!(h.found(&word(name)), "{name}");
    }
}

/// Many files at once: the time is kept, and in the end all are looked at.
#[test]
fn looking_is_done_a_little_at_a_time() {
    let names: Vec<String> = (0..300).map(|i| format!("{i}/n{i}.txt")).collect();
    let names: Vec<&str> = names.iter().map(String::as_str).collect();
    let mut h = Home::new(&names, false);
    h.engine.store.note_all_texts().unwrap();
    fs::rename(h.path("7/n7.txt"), h.path("7/m.txt")).unwrap();
    let mut turns = 0;
    while let Some(wait) = h.engine.settle_for(Duration::ZERO) {
        turns += 1;
        std::thread::sleep(wait);
    }
    // One file each time, as there is no time for more.
    assert!(turns >= 300, "{turns}");
    assert!(!h.found("n7xylophone") && h.found("n8xylophone"));
}
