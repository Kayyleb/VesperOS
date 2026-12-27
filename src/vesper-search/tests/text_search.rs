//! text_search.rs
//!
//! The search of documents' text beside the search by name: what is shown and how, that a slow or
//! broken one never holds up the names, and that nobody has the text index open once the writer
//! lets go of it.
//!
//! Author: Kayyleb
//! Created: 2026-12-27
//! License: GPL-3.0-or-later

mod common;

use common::TempDir;
use std::fs;
use std::io;
use std::os::fd::OwnedFd;
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};
use vesper_search::content::{DocState, Identity};
use vesper_search::mime::MimeTable;
use vesper_search::never_read::{Choice, NeverRead};
use vesper_search::rules::Rules;
use vesper_search::runner::{self, HIGHEST, Item, LOW};
use vesper_search::store::{Stat, Store};
use vesper_search::text_search::{Gate, REPLY, TextSearch};

struct Index {
    t: TempDir,
    home: PathBuf,
    /// The writer's.
    s: Store,
    texts: TextSearch,
    /// How long the thread is held up at each query, in ms.
    slow: Arc<AtomicU64>,
    chosen: Arc<Choice>,
    snippets: bool,
    root: i64,
    generation: i64,
}

impl Index {
    fn new() -> Index {
        let t = TempDir::new();
        let home = fs::canonicalize(t.dir("home")).unwrap();
        let gate = Gate::new(&t.path("index.sqlite"));
        let slow = Arc::new(AtomicU64::new(0));
        let never = {
            let (home, slow) = (home.clone(), Arc::clone(&slow));
            move |chosen: &Choice| -> io::Result<NeverRead> {
                std::thread::sleep(Duration::from_millis(slow.load(Ordering::Relaxed)));
                Ok(NeverRead::new(&home, &|_| None)?.with(chosen, &Arc::default()))
            }
        };
        let texts = TextSearch::start(Arc::clone(&gate), Box::new(never)).unwrap();
        let s = Store::open(&t.path("index.sqlite")).unwrap();
        s.let_in(gate);
        s.attach_content(&t.path("content.sqlite")).unwrap();
        let generation = s.begin_crawl().unwrap();
        let root = s.upsert_root(&home, generation).unwrap();
        Index {
            t,
            home,
            s,
            texts,
            slow,
            chosen: Arc::default(),
            snippets: true,
            root,
            generation,
        }
    }

    fn doc(&self, name: &str, text: &str) {
        let path = self.home.join(name);
        fs::write(&path, text).unwrap();
        let identity = Identity::of(&path).unwrap();
        let stat = Stat {
            dev: 1,
            is_dir: false,
            size: identity.size,
            mtime: identity.mtime_ns.div_euclid(1_000_000_000),
            ino: identity.ino,
        };
        let put = self.s.put(self.root, name.as_bytes(), &stat, self.generation);
        let stored = self.s.put_text(put.unwrap().id, &identity, "text", 1, text);
        assert_eq!(stored.unwrap(), DocState::Ok);
    }

    /// As the daemon answers `Match`.
    fn find(&self, query: &str) -> Vec<Item> {
        let came = Instant::now();
        let query = runner::asked(query).unwrap();
        let rules = Arc::new(Rules::new(vec![self.home.clone()], Vec::new(), false));
        let most = (runner::MATCHES, self.snippets);
        let asked = self.texts.ask(&query, most, &rules, &self.chosen, came);
        let names = runner::by_name(&self.s, &query, &rules, false).unwrap();
        let shown = asked.merge(names, runner::MATCHES);
        let table = MimeTable::parse(b"50:text/plain:*.txt\n", b"");
        runner::items(&self.s, &query, shown, &table, &self.home).unwrap()
    }

    fn names(&self, query: &str) -> Vec<String> {
        self.find(query).into_iter().map(|i| i.text).collect()
    }

    /// The same, asked until it is so: a busy computer may miss the 30 ms.
    fn wait_for(&self, query: &str, names: &[&str]) -> Vec<Item> {
        let until = Instant::now() + Duration::from_secs(10);
        loop {
            let found = self.find(query);
            let same = found.iter().map(|i| i.text.as_str()).eq(names.iter().copied());
            if same || Instant::now() > until {
                assert!(same, "{query}: {found:?}");
                return found;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    fn content(&self) -> PathBuf {
        self.t.path("content.sqlite")
    }
}

#[test]
fn documents_come_after_the_names_with_the_text_around_the_match() {
    let i = Index::new();
    i.doc("pangolin.txt", "about something else");
    i.doc("animals.txt", "Here is a  Pangolin,\nand there an okapi.");
    i.doc("my pangolin.txt", "A pangolin has scales");
    let found = i.wait_for("pangolin", &["pangolin.txt", "my pangolin.txt", "animals.txt"]);
    assert_eq!(found[0].category_relevance, HIGHEST);
    assert_eq!(found[0].subtext, "~");
    // Found both ways: in its place by name, with the text.
    assert_eq!(found[1].subtext, "\u{201c}A pangolin has scales\u{201d} \u{b7} ~");
    assert_eq!(
        found[2].subtext,
        "\u{201c}Here is a Pangolin, and there an okapi.\u{201d} \u{b7} ~"
    );
    assert_eq!(found[2].category_relevance, LOW);
    assert!(found[2].relevance < 0.56, "below any name");
    assert!(found.windows(2).all(|w| w[0].relevance > w[1].relevance));
    // It opens like any other result.
    let rules = Rules::new(vec![i.home.clone()], Vec::new(), false);
    assert!(!matches!(
        runner::target(&i.s, &found[2].id, &rules).unwrap(),
        Err(runner::Refused::BadId | runner::Refused::Stale | runner::Refused::NotAllowed)
    ));
}

/// KRunner's own window may show the line where Qt takes tags for HTML.
#[test]
fn no_tag_of_a_document_is_shown() {
    let i = Index::new();
    i.doc(
        "page.txt",
        "Look: <img src=\"http://example.invalid/x\"> an okapi",
    );
    let found = i.wait_for("okapi", &["page.txt"]);
    assert!(
        found[0].subtext.contains("\u{2039}img src="),
        "{}",
        found[0].subtext
    );
    assert!(!found[0].subtext.contains('<'));
}

/// However long the text takes: the names are there on time, and what comes late isn't shown for
/// a later query.
#[test]
fn a_slow_search_of_texts_doesnt_hold_up_the_names() {
    let i = Index::new();
    i.doc("okapi.txt", "nothing");
    i.doc("a.txt", "an okapi");
    i.doc("b.txt", "a narwhal");
    i.wait_for("okapi", &["okapi.txt", "a.txt"]);
    i.slow.store(400, Ordering::Relaxed);
    let started = Instant::now();
    assert_eq!(i.names("okapi"), ["okapi.txt"]);
    let took = started.elapsed();
    assert!(
        took >= REPLY - Duration::from_millis(1),
        "it waits a little: {took:?}"
    );
    assert!(took < Duration::from_millis(300), "{took:?}");
    // The thread is still busy with that one.
    assert_eq!(i.names("narwhal"), [""; 0]);
    i.slow.store(0, Ordering::Relaxed);
    i.wait_for("narwhal", &["b.txt"]);
}

/// With nothing to wait for, nothing is waited for.
#[test]
fn a_query_that_has_no_text_to_find_is_answered_at_once() {
    let i = Index::new();
    i.doc("okapi.txt", "nothing");
    i.wait_for("nothing", &["okapi.txt"]);
    i.s.detach_content().unwrap();
    let fastest = (0..20).map(|_| {
        let started = Instant::now();
        assert_eq!(i.names("okapi"), ["okapi.txt"]);
        started.elapsed()
    });
    assert!(fastest.min().unwrap() < REPLY / 2);
}

/// The files are found as before, but nothing says what is in them, and nobody waits for it.
#[test]
fn without_the_matching_text_only_the_names_are_shown() {
    let mut i = Index::new();
    i.doc("a.txt", "a pangolin has scales");
    let shown = i.wait_for("pangolin", &["a.txt"]).remove(0);
    assert!(shown.subtext.contains("scales"), "{shown:?}");
    i.snippets = false;
    let fastest = (0..20).map(|_| {
        let started = Instant::now();
        let hidden = i.wait_for("pangolin", &["a.txt"]).remove(0);
        assert_eq!(hidden.subtext, "~");
        assert_eq!(hidden.relevance, shown.relevance);
        started.elapsed()
    });
    assert!(fastest.min().unwrap() < REPLY / 2);
}

#[test]
fn a_folder_that_was_just_left_out_shows_no_text() {
    let mut i = Index::new();
    i.doc("a.txt", "an okapi");
    i.wait_for("okapi", &["a.txt"]);
    i.chosen = Arc::new(Choice {
        excludes: vec![i.home.clone()],
        types: None,
    });
    for _ in 0..5 {
        assert_eq!(i.names("okapi"), [""; 0]);
    }
    i.chosen = Arc::default();
    i.wait_for("okapi", &["a.txt"]);
}

/// How often this program has the file open.
fn times_open(file: &Path) -> usize {
    let ino = fs::metadata(file).unwrap().ino();
    let is_it = |fd: &i32| {
        // SAFETY: `fstat` only fills `stat`, and says so if there is no such descriptor.
        unsafe {
            let mut stat: libc::stat = std::mem::zeroed();
            libc::fstat(*fd, &mut stat) == 0 && stat.st_ino == ino
        }
    };
    (0..1024).filter(is_it).count()
}

#[test]
fn nobody_has_the_text_index_open_once_the_writer_lets_go() {
    let i = Index::new();
    i.doc("a.txt", "an okapi");
    i.wait_for("okapi", &["a.txt"]);
    assert!(times_open(&i.content()) >= 2, "the writer's and the thread's");
    i.s.detach_content().unwrap();
    assert_eq!(times_open(&i.content()), 0);
    assert_eq!(i.names("okapi"), [""; 0]);
    assert_eq!(times_open(&i.content()), 0, "and it stays closed");

    // Made anew: the thread sees that one.
    i.s.delete_content(&i.content()).unwrap();
    i.s.attach_content(&i.content()).unwrap();
    i.doc("b.txt", "another okapi");
    i.wait_for("okapi", &["b.txt"]);

    // Dropped with its store, whatever the reason.
    let Index { t, s, texts, .. } = i;
    drop(s);
    assert_eq!(times_open(&t.path("content.sqlite")), 0);
    assert_eq!(times_open(&t.path("index.sqlite")), 0);
    drop(texts);
}

/// A detach that fails leaves the index attached, and so the thread may go on.
#[test]
fn the_thread_goes_on_after_a_detach_that_failed() {
    let i = Index::new();
    i.doc("a.txt", "an okapi");
    i.s.begin().unwrap();
    i.doc("b.txt", "a narwhal");
    assert!(i.s.detach_content().is_err());
    i.s.commit().unwrap();
    i.wait_for("okapi", &["a.txt"]);
}

/// A bug would have the log quote what was worked on. Runs this program again, as the message goes
/// to the error output of all of it.
#[test]
fn a_bug_puts_no_text_in_the_log() {
    const NAME: &str = "a_bug_puts_no_text_in_the_log";
    if std::env::var_os("VESPER_TEST_BUG").is_some() {
        vesper_search::name_no_text_in_panics();
        let text = String::from("né secret");
        // In the middle of a letter: the usual message has the whole text.
        std::hint::black_box(&text[std::hint::black_box(2)..]);
        return;
    }
    let again = || {
        let mut cmd = Command::new(std::env::current_exe().unwrap());
        cmd.args(["--exact", NAME, "--nocapture"])
            .env("VESPER_TEST_BUG", "1");
        cmd
    };
    let out = again().output().unwrap();
    let said = String::from_utf8_lossy(&out.stdout) + String::from_utf8_lossy(&out.stderr);
    assert!(
        said.contains("vesper-search: a bug at tests/text_search.rs:"),
        "{said}"
    );
    assert!(!said.contains("secret"), "{said}");
    // Nobody reads the log any more: still one thread that ends, not the whole process.
    let (nobody, log) = UnixStream::pair().unwrap();
    drop(nobody);
    let ended = again()
        .stdout(Stdio::null())
        .stderr(OwnedFd::from(log))
        .status()
        .unwrap();
    assert_eq!(ended.code(), Some(101), "{ended}");
}

/// A bug that ends the thread costs the search that met it, not the names, and can be noticed.
#[test]
fn a_thread_that_ended_is_noticed_and_leaves_the_names() {
    let mut i = Index::new();
    i.doc("okapi.txt", "nothing");
    i.doc("a.txt", "an okapi");
    i.wait_for("okapi", &["okapi.txt", "a.txt"]);
    assert!(!i.texts.has_ended());
    let gate = Gate::new(&i.t.path("index.sqlite"));
    i.texts = TextSearch::start(gate, Box::new(|_| panic!("on purpose"))).unwrap();
    assert_eq!(i.names("okapi"), ["okapi.txt"]);
    let until = Instant::now() + Duration::from_secs(10);
    while !i.texts.has_ended() {
        assert!(Instant::now() < until);
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(i.names("okapi"), ["okapi.txt"]);
}
